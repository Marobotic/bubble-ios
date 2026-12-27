import BubbleCore
import XCTest
@testable import BubbleNet

final class ThreadStoreTests: XCTestCase {
    private func messages(_ store: LocalThreadStore, _ id: String) async -> [Message] {
        await first(store.messages(in: id)) ?? []
    }

    private func incoming(_ id: String, _ text: String, thread: String = ChatThread.directID(me, ada)) -> TransportEvent {
        .message(Message(id: id, threadID: thread, from: ada, text: text))
    }

    func testEachConversationGoesOutInOrder() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        let a = try await store.thread(with: [ada], groupName: nil)
        let b = try await store.thread(with: [ben], groupName: nil)
        for text in ["one", "two", "three"] { try await store.send(OutgoingMessage(text: text), in: a.id) }
        try await store.send(OutgoingMessage(text: "other"), in: b.id)
        await store.flush()

        let toAda = transport.log.value.filter { $0.hasPrefix("send 0101") }
        XCTAssertEqual(toAda, ["send 0101 one ", "send 0101 two ", "send 0101 three "])
        XCTAssertEqual(transport.log.value.count, 4)
        let statuses = await messages(store, a.id).map(\.status)
        XCTAssertEqual(statuses, [.sent, .sent, .sent])
    }

    func testQueueSurvivesRelaunch() async throws {
        let directory = temporaryDirectory()
        let offline = RecordingTransport()
        let before = try makeThreadStore(offline, in: directory)
        let thread = try await before.thread(with: [ada], groupName: nil)
        offline.failure.update { $0 = .offline }
        try await before.send(OutgoingMessage(text: "one"), in: thread.id)
        try await before.send(OutgoingMessage(text: "two"), in: thread.id)
        await before.flush()
        XCTAssertTrue(offline.log.value.isEmpty)
        let waiting = await messages(before, thread.id).map(\.status)
        XCTAssertEqual(waiting, [.sending, .sending])

        let online = RecordingTransport()
        let after = try makeThreadStore(online, in: directory)
        await after.flush()
        XCTAssertEqual(online.log.value, ["send 0101 one ", "send 0101 two "])
        await after.flush()
        XCTAssertEqual(online.log.value.count, 2)
    }

    func testARefusedMessageFailsAndTheNextStillGoes() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        let thread = try await store.thread(with: [ada], groupName: nil)
        transport.refusals.update { $0["bad"] = .tooBig }
        try await store.send(OutgoingMessage(id: "m1", text: "bad"), in: thread.id)
        try await store.send(OutgoingMessage(id: "m2", text: "good"), in: thread.id)
        await store.flush()
        var statuses = await messages(store, thread.id).map(\.status)
        XCTAssertEqual(statuses, [.failed, .sent])

        transport.refusals.update { $0 = [:] }
        try await store.retry("m1", in: thread.id)
        await store.flush()
        statuses = await messages(store, thread.id).map(\.status)
        XCTAssertEqual(statuses, [.sent, .sent])
    }

    func testNotRegisteredTurnsBubbleOff() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        let thread = try await store.thread(with: [ada], groupName: nil)
        transport.refusals.update { $0["hi"] = .notRegistered }
        try await store.send(OutgoingMessage(text: "hi"), in: thread.id)
        await store.flush()
        let threads = await first(store.threads()) ?? []
        XCTAssertEqual(threads.first?.bubbleAvailable, false)
    }

    func testAMessageThatArrivesTwiceIsStoredOnce() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        try store.apply(incoming("m1", "hello"))
        try store.apply(incoming("m1", "hello"))
        try store.apply(incoming("m2", "again"))
        await store.flush()

        let thread = ChatThread.directID(me, ada)
        let stored = await messages(store, thread)
        XCTAssertEqual(stored.map(\.id), ["m1", "m2"])
        let threads = await first(store.threads()) ?? []
        XCTAssertEqual(threads.first?.unread, 2)
        // One receipt covers both.
        XCTAssertEqual(transport.log.value, ["delivered m2"])
    }

    func testReadReceiptOnlyWhenAsked() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        let thread = ChatThread.directID(me, ada)
        try store.apply(incoming("m1", "hello"))
        await store.markRead(thread, sendReceipt: false)
        await store.flush()
        XCTAssertEqual(transport.log.value, ["delivered m1"])
        await store.markRead(thread, sendReceipt: true)
        await store.markRead(thread, sendReceipt: true)
        await store.flush()
        XCTAssertEqual(transport.log.value, ["delivered m1", "read m1"])
    }

    func testReceiptsOnlyMoveForward() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        let thread = try await store.thread(with: [ada], groupName: nil)
        try await store.send(OutgoingMessage(id: "m1", text: "hi"), in: thread.id)
        await store.flush()
        try store.apply(.receipt(threadID: thread.id, from: ada, kind: .read, upTo: "m1", date: .now))
        try store.apply(.receipt(threadID: thread.id, from: ada, kind: .delivered, upTo: "m1", date: .now))
        let status = await messages(store, thread.id).first?.status
        XCTAssertEqual(status, .read)
    }

    func testOneReactionPerPerson() async throws {
        let store = try makeThreadStore(RecordingTransport())
        let thread = ChatThread.directID(me, ada)
        try store.apply(incoming("m1", "hello"))
        try store.apply(.reaction(messageID: "m1", threadID: thread, from: ada, emoji: "👍"))
        try store.apply(.reaction(messageID: "m1", threadID: thread, from: ada, emoji: "❤️"))
        try await store.react("😂", to: "m1", in: thread)
        var reactions = await messages(store, thread).first?.reactions
        XCTAssertEqual(reactions, [Reaction(from: ada, emoji: "❤️"), Reaction(from: nil, emoji: "😂")])
        try store.apply(.reaction(messageID: "m1", threadID: thread, from: ada, emoji: nil))
        reactions = await messages(store, thread).first?.reactions
        XCTAssertEqual(reactions, [Reaction(from: nil, emoji: "😂")])
    }

    func testEditedBeforeSendingGoesOutEdited() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        let thread = try await store.thread(with: [ada], groupName: nil)
        try await store.send(OutgoingMessage(id: "m1", text: "teh"), in: thread.id)
        try await store.edit("m1", in: thread.id, text: "the")
        await store.flush()
        XCTAssertEqual(transport.log.value, ["send 0101 the ", "edit the"])
    }

    func testAttachmentIsUploadedOnce() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        let thread = try await store.thread(with: [ada], groupName: nil)
        let file = temporaryDirectory().appendingPathComponent("a.txt")
        try Data("abc".utf8).write(to: file)
        transport.refusals.update { $0["file"] = .offline }
        try await store.send(OutgoingMessage(text: "file", attachments: [Attachment(mime: "text/plain", name: "a.txt", url: file)]),
                             in: thread.id)
        await store.flush()
        transport.refusals.update { $0 = [:] }
        await store.flush()
        XCTAssertEqual(transport.log.value, ["upload", "send 0101 file server-id"])
    }

    func testAReplayedGroupEventWritesOneLine() async throws {
        let store = try makeThreadStore(RecordingTransport())
        let group = ChatThread(id: "g:1", members: [ada, ben], groupName: "Trip", isGroup: true)
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        try store.apply(.group(group, change: "create", by: ada, date: when))
        try store.apply(.group(group, change: "create", by: ada, date: when))
        let lines = await messages(store, "g:1")
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].isSystem)
        try store.apply(.group(group, change: "leave", by: me, date: when))
        let threads = await first(store.threads()) ?? []
        XCTAssertTrue(threads.isEmpty)
    }

    /// Finding 13: the phone's clock is behind the server's.
    func testAReceiptDoesNotMarkAMessageStillGoingOut() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        let thread = try await store.thread(with: [ada], groupName: nil)
        transport.serverTime.update { $0 = Date.now.addingTimeInterval(3600) }
        try await store.send(OutgoingMessage(id: "m1", text: "one"), in: thread.id)
        await store.flush()
        transport.failure.update { $0 = .offline }
        try await store.send(OutgoingMessage(id: "m2", text: "two"), in: thread.id)
        await store.flush()
        try store.apply(.receipt(threadID: thread.id, from: ada, kind: .delivered, upTo: "m1", date: .now))
        var statuses = Dictionary(uniqueKeysWithValues: await messages(store, thread.id).map { ($0.id, $0.status) })
        XCTAssertEqual(statuses["m1"], .delivered)
        XCTAssertEqual(statuses["m2"], .sending)
        // Unless the receipt names it: then the server has it.
        try store.apply(.receipt(threadID: thread.id, from: ada, kind: .delivered, upTo: "m2", date: .now))
        statuses = Dictionary(uniqueKeysWithValues: await messages(store, thread.id).map { ($0.id, $0.status) })
        XCTAssertEqual(statuses["m2"], .delivered)
    }

    /// Finding 14.
    func testReadingElsewhereLeavesNewerMessagesUnread() async throws {
        let store = try makeThreadStore(RecordingTransport())
        let thread = ChatThread.directID(me, ada)
        for (index, id) in ["m1", "m2", "m3"].enumerated() {
            try store.apply(.message(Message(id: id, threadID: thread, from: ada,
                                             date: Date(timeIntervalSince1970: Double(1000 + index)), text: id)))
        }
        try store.apply(.receipt(threadID: thread, from: me, kind: .read, upTo: "m1", date: .now))
        var threads = await first(store.threads()) ?? []
        XCTAssertEqual(threads.first?.unread, 2)
        try store.apply(.receipt(threadID: thread, from: me, kind: .read, upTo: "m3", date: .now))
        threads = await first(store.threads()) ?? []
        XCTAssertEqual(threads.first?.unread, 0)
    }

    /// Finding 12: a removed name is removed here too.
    func testAProfileWithoutANameClearsIt() throws {
        let local = try LocalStore(path: nil)
        let directory = temporaryDirectory()
        let store = LocalThreadStore(
            store: local, transport: RecordingTransport(),
            files: FileStore(keep: directory.appendingPathComponent("keep"), cache: directory.appendingPathComponent("cache")),
            me: { me }, autoFlush: false)
        try store.apply(.profile(BubbleUser(number: ada, name: "Ada")))
        XCTAssertEqual(try local.read { db in try LocalStore.personName(ada, db) }, "Ada")
        try store.apply(.profile(BubbleUser(number: ada, name: nil)))
        XCTAssertNil(try local.read { db in try LocalStore.personName(ada, db) })
    }

    func testTypingIsSaidOnceAndStoppedOnce() async throws {
        let transport = RecordingTransport()
        let store = try makeThreadStore(transport)
        for _ in 0..<5 { await store.setTyping(true, in: "d") }
        await store.setTyping(false, in: "d")
        await store.setTyping(false, in: "d")
        XCTAssertEqual(transport.log.value, ["typing true", "typing false"])
    }
}
