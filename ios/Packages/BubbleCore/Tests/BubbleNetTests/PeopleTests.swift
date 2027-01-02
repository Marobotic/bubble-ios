import BubbleCore
import GRDB
import XCTest
@testable import BubbleNet

/// One person with several numbers, and what the next owner of a number must not get (contract §5.7).
final class PeopleTests: XCTestCase {
    private struct Phone {
        let transport = RecordingTransport()
        let store: LocalStore
        let threads: LocalThreadStore
        let blocks: LocalBlocks
        let ended = Live<[String]>([])

        init(in directory: URL = temporaryDirectory(), contacts: [PhoneNumber: String] = [:]) throws {
            let files = FileStore(keep: directory.appendingPathComponent("keep"), cache: directory.appendingPathComponent("cache"))
            let store = try LocalStore(path: directory.appendingPathComponent("db.sqlite").path)
            self.store = store
            // As in the app: what they call themselves is looked up in the same database.
            threads = LocalThreadStore(store: store, transport: transport, files: files, me: { me }, name: { number in
                contacts[number] ?? (try? store.read { db in try LocalStore.personName(number, db) }) ?? Numbers.display(number)
            }, autoFlush: false)
            blocks = LocalBlocks(store: store, transport: transport, files: files, me: { me }, keepDays: { 90 }, autoSync: false)
            transport.registered = [ada, ben, zed]
            threads.onNumberEnded = { [ended] number, stays in ended.update { $0.append("\(number.e164.suffix(4)) \(stays?.e164.suffix(4) ?? "-")") } }
        }

        func write(_ text: String, from: PhoneNumber, at time: Double, in group: String? = nil) throws {
            try threads.apply(.message(Message(id: text, threadID: group ?? ChatThread.directID(me, from), from: from, date: day(time), text: text)))
        }
        func change(_ was: PhoneNumber, _ now: PhoneNumber, at time: Double, in group: String? = nil) throws {
            try threads.apply(.numberChanged(was: was, now: now, threadID: group, date: day(time)))
        }
        func end(_ number: PhoneNumber, at time: Double) throws { try threads.apply(.numberEnded(number, date: day(time))) }

        func list() async -> [ChatThread] { await first(threads.threads()) ?? [] }
        func messages(_ thread: String) async -> [Message] { await first(threads.messages(in: thread)) ?? [] }
        /// What people said, without the lines about it.
        func said(_ thread: String) async -> [String] { await messages(thread).filter { !$0.isSystem }.map(\.text) }
        func lines(_ thread: String) async -> [String] { await messages(thread).filter(\.isSystem).map(\.text) }
    }

    /// 29 December 2026 and some seconds.
    private static func day(_ time: Double) -> Date { Date(timeIntervalSince1970: 1_798_545_600 + time) }

    private let withAda = ChatThread.directID(me, ada)
    private let withBen = ChatThread.directID(me, ben)

    func testAnotherNumberIsTheSameConversation() async throws {
        let phone = try Phone()
        try phone.write("one", from: ada, at: 1)
        try await phone.threads.send(OutgoingMessage(id: "mine", text: "hello"), in: withAda)
        await phone.threads.flush()
        // Ada and Ben are the same person here, and had written from both before.
        try phone.write("from the other", from: ben, at: 2)
        await phone.threads.setPinned(true, threadID: withBen)
        for _ in 0..<2 { try phone.change(ada, ben, at: 3) }
        try phone.write("two", from: ben, at: 4)

        let list = await phone.list()
        XCTAssertEqual(list.map(\.id), [withAda], "the open screen stays")
        XCTAssertEqual(list.first?.members, [ben], "and leads to the newest number")
        XCTAssertEqual(list.first?.unread, 3)
        XCTAssertEqual(list.first?.pinned, true)
        let lines = await phone.lines(withAda), said = await phone.said(withAda)
        XCTAssertEqual(lines, ["Now writing from \(Numbers.display(ben))"], "once, also when it comes twice")
        XCTAssertEqual(Set(said), ["one", "hello", "from the other", "two"])
        let again = try await phone.threads.thread(with: [ada], groupName: nil)
        XCTAssertEqual([again.id] + again.members.map(\.e164), [withAda, ben.e164], "the old number finds it too")

        // Answers go to the newest; what is about an older message goes to where that is.
        await phone.threads.flush()
        phone.transport.conversations.update { $0 = [] }
        try await phone.threads.send(OutgoingMessage(text: "answer"), in: withAda)
        try await phone.threads.edit("mine", in: withAda, text: "hello there")
        await phone.threads.flush()
        XCTAssertEqual(phone.transport.conversations.value, [withBen, withAda])

        // They change one of the old ones, and react to it: found, whatever number it was.
        try phone.threads.apply(.edited(id: "one", threadID: withAda, text: "one!"))
        try phone.threads.apply(.reaction(messageID: "mine", threadID: withAda, from: ada, emoji: "👍"))
        try phone.threads.apply(.reaction(messageID: "mine", threadID: withAda, from: ben, emoji: "🎉"))
        let messages = await phone.messages(withAda)
        XCTAssertEqual(messages.first { $0.id == "one" }?.text, "one!")
        XCTAssertEqual(messages.first { $0.id == "mine" }?.reactions, [Reaction(from: ben, emoji: "🎉")], "one person, one reaction")

        try phone.change(ben, ada, at: 5)
        let back = await phone.list()
        XCTAssertEqual(back.map(\.members), [[ada]])
    }

    func testEachNumberHearsThatItWasRead() async throws {
        let phone = try Phone()
        try phone.write("one", from: ada, at: 1)
        try phone.write("two", from: ada, at: 2)
        try phone.change(ada, ben, at: 3)
        try phone.write("three", from: ben, at: 4)
        await phone.threads.flush()
        XCTAssertEqual(phone.transport.log.value, ["delivered two", "delivered three"])
        await phone.threads.markRead(withAda, sendReceipt: true)
        await phone.threads.markRead(withAda, sendReceipt: true)
        await phone.threads.flush()
        XCTAssertEqual(Set(phone.transport.log.value.dropFirst(2)), ["read two", "read three"])
        XCTAssertEqual(phone.transport.log.value.count, 4)
        XCTAssertEqual(Set(phone.transport.conversations.value.suffix(2)), [withAda, withBen])
    }

    func testAMessageThatWasSentOnIsFoundAgain() async throws {
        let phone = try Phone()
        let thread = try await phone.threads.thread(with: [ada], groupName: nil)
        // The server knows it already, and this phone does not yet.
        phone.transport.newest.update { $0[withAda] = withBen }
        try await phone.threads.send(OutgoingMessage(id: "m", text: "hi"), in: thread.id)
        await phone.threads.flush()
        try phone.change(ada, ben, at: 1)
        try phone.threads.apply(.receipt(threadID: withAda, from: ben, kind: .read, upTo: "m", date: .now))
        let status = await phone.messages(thread.id).first { $0.id == "m" }?.status
        XCTAssertEqual(status, .read)
        try await phone.threads.unsend("m", in: thread.id)
        try phone.threads.apply(.unsent(id: "m", threadID: withBen))
        let unsent = await phone.messages(thread.id).first { $0.id == "m" }?.unsent
        XCTAssertEqual(unsent, true)
    }

    func testTheNextOwnerIsAStranger() async throws {
        let directory = temporaryDirectory()
        let phone = try Phone(in: directory)
        try phone.write("one", from: ada, at: 1)
        try phone.change(ada, ben, at: 2)
        try phone.write("two", from: ben, at: 3)
        await phone.threads.setMuted(true, threadID: withAda)
        phone.transport.failure.update { $0 = .offline }
        try await phone.threads.send(OutgoingMessage(id: "secret", text: "secret"), in: withAda)
        await phone.threads.flush()
        phone.transport.failure.update { $0 = nil }
        try phone.threads.apply(.profile(BubbleUser(number: ben, name: "Nadia")))

        // Ben's number is gone, and somebody else writes from it.
        for _ in 0..<2 { try phone.end(ben, at: 10) }
        try phone.write("who is this?", from: ben, at: 11)
        XCTAssertEqual(phone.ended.value, ["0102 0101", "0102 0101"])

        let list = await phone.list()
        XCTAssertEqual(list.count, 2)
        let stranger = try XCTUnwrap(list.first { $0.members == [ben] }), old = try XCTUnwrap(list.first { $0.members == [ada] })
        XCTAssertEqual(old.id, withAda)
        XCTAssertNotEqual(stranger.id, withBen, "an id that nothing old can lead to")
        XCTAssertFalse(stranger.muted)
        XCTAssertEqual(stranger.unread, 1)
        let theirs = await phone.said(stranger.id), lines = await phone.lines(stranger.id)
        XCTAssertEqual(theirs, ["who is this?"])
        XCTAssertEqual(lines, ["\(Numbers.display(ben)) may belong to somebody else now"])
        let name = try phone.store.read { db in try LocalStore.personName(ben, db) }
        XCTAssertNil(name)

        let kept = await phone.messages(old.id)
        XCTAssertEqual(kept.filter { !$0.isSystem }.map(\.text), ["one", "two", "secret"])
        XCTAssertEqual(kept.last(where: \.isSystem)?.text, "\(Numbers.display(ben)) is not their number any more")
        XCTAssertEqual(Set(kept.compactMap(\.from)), [ada], "nothing of it looks like the stranger's")

        // What still waited goes to the number that is left.
        phone.transport.conversations.update { $0 = [] }
        await phone.threads.flush()
        XCTAssertTrue(phone.transport.log.value.contains("send 0101 secret "), "\(phone.transport.log.value)")
        XCTAssertFalse(phone.transport.log.value.contains { $0.hasPrefix("send 0102") })

        // Answering the stranger reaches the stranger, also after a new start.
        let later = try Phone(in: directory)
        try await later.threads.send(OutgoingMessage(text: "Ben"), in: stranger.id)
        await later.threads.flush()
        XCTAssertEqual(later.transport.log.value.last, "send 0102 Ben ")
        let found = try await later.threads.thread(with: [ben], groupName: nil)
        XCTAssertEqual(found.id, stranger.id)
        let after = await later.said(withAda)
        XCTAssertEqual(after, ["one", "two", "secret"])
    }

    func testWithoutAnotherNumberItCanOnlyBeRead() async throws {
        let phone = try Phone()
        try phone.write("one", from: ada, at: 1)
        phone.transport.failure.update { $0 = .offline }
        try await phone.threads.send(OutgoingMessage(id: "secret", text: "secret"), in: withAda)
        await phone.threads.flush()
        phone.transport.failure.update { $0 = nil }
        try phone.end(ada, at: 10)
        await phone.threads.flush()

        let list = await phone.list()
        XCTAssertEqual(list.map(\.id), [withAda])
        XCTAssertEqual(list.first?.members, [])
        XCTAssertEqual(list.first?.left, true)
        XCTAssertEqual(list.first?.groupName, "\(Numbers.display(ada)) until 29 Dec 2026")
        let secret = await phone.messages(withAda).first { $0.id == "secret" }
        XCTAssertEqual(secret?.status, .failed)
        try await phone.threads.retry("secret", in: withAda)
        await phone.threads.flush()
        XCTAssertFalse(phone.transport.log.value.contains { $0.hasPrefix("send") }, "nothing goes to the next owner")
        do {
            try await phone.threads.send(OutgoingMessage(text: "more"), in: withAda)
            XCTFail("it was taken")
        } catch {
            XCTAssertEqual(error as? BubbleError, .notAllowed)
        }
        let new = try await phone.threads.thread(with: [ada], groupName: nil)
        XCTAssertNotEqual(new.id, withAda)
    }

    func testInAGroupTheNewNumberHasTheOldPlace() async throws {
        let phone = try Phone(contacts: [ada: "Ada"])
        let id = "g:trip"
        let group = ChatThread(id: id, members: [ada, zed], groupName: "Trip", isGroup: true)
        // Zed is in no address book: what to call them is looked up while the line is written.
        try phone.threads.apply(.group(group, change: "create", by: zed, date: Self.day(1)))
        try phone.change(ada, ben, at: 2, in: id)
        try phone.write("me again", from: ben, at: 3, in: id)
        let list = await phone.list(), lines = await phone.lines(id)
        XCTAssertEqual(list.map(\.members), [[ben, zed]])
        XCTAssertEqual(lines, ["\(Numbers.display(zed)) created the group", "Ada now writes from \(Numbers.display(ben))"])
    }

    func testMyOwnOtherNumberInAGroup() async throws {
        let phone = try Phone()
        try phone.threads.apply(.group(ChatThread(id: "g:a", members: [zed], isGroup: true), change: "create", by: zed, date: Self.day(1)))
        // Another phone of mine has both numbers.
        try phone.change(me, ben, at: 2, in: "g:a")
        try phone.change(me, ben, at: 2, in: withAda)
        var list = await phone.list()
        XCTAssertEqual(list.map(\.left), [true])
        phone.transport.known.update { $0 = [ChatThread(id: "g:a", members: [zed], isGroup: true)] }
        try phone.change(ben, me, at: 3, in: "g:a")
        let store = phone.store
        let back = await eventually { (try? store.read { db in try LocalStore.thread("g:a", db)?.left }) == false }
        XCTAssertTrue(back)
        list = await phone.list()
        XCTAssertEqual(list.count, 1, "nobody else is in it")
    }

    func testBlockingOneBlocksTheOther() async throws {
        let phone = try Phone()
        try phone.write("one", from: ada, at: 1)
        try await phone.blocks.block([ada])
        try phone.change(ada, ben, at: 2)
        try phone.write("two", from: ben, at: 3)
        try phone.threads.apply(.missedCall(id: "call", from: ben, video: false, date: Self.day(4)))
        var said = await phone.said(withAda)
        XCTAssertEqual(said, ["one"])
        let lines = await phone.lines(withAda), blocked = await first(phone.blocks.blocked())
        XCTAssertEqual(lines, [], "somebody blocked has nothing to say")
        XCTAssertEqual(blocked, [ada, ben])
        XCTAssertTrue(phone.store.isBlocked(ben))

        // The number is gone. The person stays blocked, and the next owner is not.
        try phone.end(ben, at: 5)
        try phone.write("new here", from: ben, at: 6)
        XCTAssertTrue(phone.store.isBlocked(ada))
        XCTAssertFalse(phone.store.isBlocked(ben))
        let list = await phone.list()
        XCTAssertEqual(list.first { $0.members == [ben] }?.unread, 1)

        try phone.change(ada, zed, at: 7)
        try await phone.blocks.unblock([zed])
        XCTAssertFalse(phone.store.isBlocked(ada), "unblocking one unblocks the other")
        said = await phone.said(withAda)
        XCTAssertEqual(said, ["one"], "what came from the number that is gone is not anybody's now")
    }

    func testTheCallListCallsTheNewestNumber() async throws {
        let phone = try Phone()
        for (id, number, time) in [("a", ada, 1.0), ("b", ben, 3.0), ("c", ben, 20.0)] {
            try phone.store.record(CallLogEntry(id: id, number: number, direction: .incoming, date: Self.day(time)))
        }
        func log() async -> [String: PhoneNumber] {
            Dictionary(uniqueKeysWithValues: (await first(phone.store.callLog()) ?? []).map { ($0.id, $0.number) })
        }
        try phone.change(ada, ben, at: 2)
        var numbers = await log()
        XCTAssertEqual(numbers, ["a": ben, "b": ben, "c": ben])
        try phone.end(ben, at: 10)
        numbers = await log()
        XCTAssertEqual(numbers, ["a": ada, "b": ada, "c": ben], "the last one is from the next owner")
    }

    /// Away from Bubble the server forgets what it told us, and does not say when a number changes hands meanwhile.
    func testSigningInAgainTrustsNoOldLink() async throws {
        let phone = try Phone()
        try phone.store.setOwner(me)
        try phone.write("one", from: ada, at: 1)
        try phone.change(ada, ben, at: 2)
        try phone.store.setOwner(me)
        try phone.write("somebody", from: ada, at: 3)
        var said = await phone.said(withAda)
        XCTAssertEqual(said, ["one"])
        let list = await phone.list()
        XCTAssertEqual(Set(list.map(\.members)), [[ada], [ben]])
        // The server says it again, so it is true.
        try phone.change(ada, ben, at: 2)
        said = await phone.said(withAda)
        XCTAssertEqual(Set(said), ["one", "somebody"])
    }

    func testAStoreOfTheVersionBeforeLosesNothing() async throws {
        let directory = temporaryDirectory()
        var phone: Phone? = try Phone(in: directory)
        try phone?.write("one", from: ada, at: 1)
        await phone?.threads.flush()
        try await phone?.blocks.block([zed])
        try phone?.store.write { db in
            // As it was: no tables for this, and messages that do not say where they are on the server.
            try db.execute(sql: """
                DROP TABLE link; DROP TABLE gone; DROP TABLE place;
                DELETE FROM grdb_migrations WHERE identifier = 'v3';
                UPDATE message SET json = CAST(json_remove(CAST(json AS TEXT), '$.conversation') AS BLOB);
                """)
        }
        phone = nil
        let now = try Phone(in: directory)
        XCTAssertTrue(now.store.isBlocked(zed))
        try now.change(ada, ben, at: 2)
        try now.write("two", from: ben, at: 3)
        let said = await now.said(withAda)
        XCTAssertEqual(said, ["one", "two"])
        await now.threads.markRead(withAda, sendReceipt: true)
        await now.threads.flush()
        XCTAssertEqual(Set(now.transport.conversations.value), [withAda, withBen])
    }

    /// An app from before §5.7 took no notice, and hears of it after its update, as the server tells it once more.
    func testHeardLateItIsTheSame() async throws {
        let phone = try Phone()
        try phone.write("one", from: ada, at: 1)
        await phone.threads.markRead(withAda, sendReceipt: false)
        try phone.write("two", from: ben, at: 11)
        try phone.write("three", from: ada, at: 21)
        let apart = await phone.list()
        XCTAssertEqual(Set(apart.map(\.id)), [withAda, withBen])
        for _ in 0..<2 {
            try phone.threads.apply(.links([.numberChanged(was: ada, now: ben, threadID: nil, date: Self.day(10)),
                                            .numberChanged(was: ben, now: ada, threadID: nil, date: Self.day(20))]))
            let list = await phone.list()
            XCTAssertEqual(list.map(\.id), [withAda])
            XCTAssertEqual(list.first?.members, [ada])
            XCTAssertEqual(list.first?.unread, 2, "the first was read")
            let texts = await phone.messages(withAda).map(\.text)
            XCTAssertEqual(texts, ["one", "Now writing from \(Numbers.display(ben))", "two", "Now writing from \(Numbers.display(ada))", "three"])
        }
    }

    func testAnEndHeardLateTakesTheNextOwnerOut() async throws {
        let phone = try Phone()
        try phone.write("one", from: ada, at: 1)
        await phone.threads.markRead(withAda, sendReceipt: false)
        try phone.write("two", from: ada, at: 2)
        phone.transport.failure.update { $0 = .offline }
        try await phone.threads.send(OutgoingMessage(id: "secret", text: "secret"), in: withAda)
        await phone.threads.flush()
        phone.transport.failure.update { $0 = nil }
        try phone.write("who is this?", from: ada, at: 11)
        try phone.write("only new", from: zed, at: 12)
        for _ in 0..<2 {
            try phone.threads.apply(.links([.numberEnded(ada, date: Self.day(10)), .numberEnded(zed, date: Self.day(10))]))
        }
        await phone.threads.flush()
        XCTAssertFalse(phone.transport.log.value.contains { $0.hasPrefix("send") }, "a secret stays one")

        let list = await phone.list()
        let stranger = try XCTUnwrap(list.first { $0.members == [ada] })
        XCTAssertEqual(stranger.unread, 1)
        let theirs = await phone.messages(stranger.id).map(\.text), kept = await phone.said(withAda)
        XCTAssertEqual(theirs, ["\(Numbers.display(ada)) may belong to somebody else now", "who is this?"])
        XCTAssertEqual(Set(kept), ["one", "two", "secret"])
        XCTAssertEqual(list.first { $0.id == withAda }?.left, true)
        XCTAssertEqual(list.count, 3, "nothing is left of a conversation that was only with the next owner")

        // An answer that was on its way while the number left says nothing about whoever has it now.
        try phone.change(ada, ben, at: 5)
        let people = phone.store.people()
        XCTAssertEqual(people.changes, [])
        try phone.write("me again", from: ada, at: 13)
        let after = await phone.said(stranger.id)
        XCTAssertEqual(after, ["who is this?", "me again"])
    }

    func testOnTheWire() throws {
        func event(_ json: String) throws -> TransportEvent? { try JSONDecoder().decode(WireEvent.self, from: Data(json.utf8)).transportEvent(me: me) }
        guard case .numberChanged(let was, let now, let group, let date)? = try event(#"{"k":"number.changed","from":"+14155550102","was":"+14155550101","conv":"g:a","ts":5000}"#)
        else { return XCTFail() }
        XCTAssertEqual([was, now], [ada, ben])
        XCTAssertEqual(group, "g:a")
        XCTAssertEqual(date, Date(timeIntervalSince1970: 5))
        guard case .numberEnded(let gone, _)? = try event(#"{"k":"number.unlinked","number":"+14155550101","ts":5000}"#) else { return XCTFail() }
        XCTAssertEqual(gone, ada)
        XCTAssertNil(try event(#"{"k":"number.changed","from":"+14155550102","ts":5000}"#))
    }
}
