import BubbleCore
import XCTest
@testable import BubbleNet

private final class Book: ContactsStore {
    let state = Live<[Contact]>([Contact(id: "c1", givenName: "Ada",
                                         numbers: [.init(label: "mobile", raw: "+14155550101", region: "US")])])
    func contacts() -> AsyncStream<[Contact]> { state.stream() }
    func save(_ contact: Contact) async throws { state.update { $0.append(contact) } }
}

private struct Sync: Decodable {
    var threads: [BridgeThread]
    var contacts: [BridgeContact]
    var callLog: [BridgeCallLog]
    var capabilities: [String: Bool]
}

private struct Page: Decodable {
    var messages: [BridgeMessage]
    var hasMore: Bool
}

private struct Piece: Decodable {
    var size: Int
    var offset: Int
    var data: String
    var eof: Bool
}

final class WebBridgeTests: XCTestCase {
    private let conv = ChatThread.directID(me, ada)
    private let sent = Live<[Frame]>([])

    private func make() throws -> (WebBridge, LocalThreadStore, LocalStore) {
        let directory = temporaryDirectory()
        let transport = RecordingTransport()
        let threads = try makeThreadStore(transport, in: directory)
        let files = FileStore(keep: directory.appendingPathComponent("keep"), cache: directory.appendingPathComponent("cache"))
        let calls = try LocalStore(path: nil)
        let sent = sent
        let bridge = WebBridge(threads: threads, contacts: Book(), attachments: AttachmentStore(files: files, transport: transport),
                               transport: transport, callLog: { calls.callLog() }, settings: { SettingsValues() }, me: { me },
                               name: { $0 == ada ? "Ada" : $0.e164 },
                               send: { frame in sent.update { $0.append(frame) } })
        return (bridge, threads, calls)
    }

    private func receive(_ threads: LocalThreadStore, _ id: String, _ text: String, at time: TimeInterval) throws {
        try threads.apply(.message(Message(id: id, threadID: conv, from: ada, date: Date(timeIntervalSince1970: time), text: text)))
    }

    private func ask(_ bridge: WebBridge, _ op: String, _ data: [String: JSONValue] = [:]) async -> Frame {
        sent.update { $0 = [] }
        await bridge.handle(Frame("bridge.req") {
            $0.reqId = "r1"
            $0.op = op
            $0.data = .object(data)
        })
        return sent.value.last ?? Frame("nothing")
    }

    func testSyncSaysThereIsNoSmsAndGivesWhatThePhoneHas() async throws {
        let (bridge, threads, calls) = try make()
        try receive(threads, "m1", "hi", at: 10)
        try calls.record(CallLogEntry(id: "c1", number: ada, video: true, direction: .incoming, missed: true,
                                      date: Date(timeIntervalSince1970: 20)))

        let reply = await ask(bridge, "sync.init")
        XCTAssertEqual(reply.t, "bridge.res")
        XCTAssertEqual(reply.reqId, "r1")
        XCTAssertEqual(reply.ok, true)
        let sync = try XCTUnwrap(reply.data).decoded(Sync.self)
        XCTAssertEqual(sync.capabilities, ["sms": false, "cellularCalls": false, "bubbleCalls": true, "dualSim": false])
        XCTAssertEqual(sync.threads.map(\.id), [conv])
        XCTAssertEqual(sync.threads.first?.name, "Ada")
        XCTAssertEqual(sync.threads.first?.unreadCount, 1)
        XCTAssertEqual(sync.threads.first?.lastMessage?.status, "received")
        XCTAssertEqual(sync.threads.first?.lastMessage?.ts, 10_000)
        XCTAssertEqual(sync.contacts.first?.phones.first?.onBubble, true)
        XCTAssertEqual(sync.callLog.map(\.direction), ["missed"])
        XCTAssertEqual(sync.callLog.map(\.kind), ["bubble"])
    }

    func testMessagesComeInPagesOldestFirst() async throws {
        let (bridge, threads, _) = try make()
        for number in 1...3 { try receive(threads, "m\(number)", "\(number)", at: TimeInterval(number)) }

        var reply = await ask(bridge, "thread.messages", ["threadId": .string(conv), "limit": .int(2)])
        var page = try XCTUnwrap(reply.data).decoded(Page.self)
        XCTAssertEqual(page.messages.map(\.text), ["2", "3"])
        XCTAssertEqual(page.messages.first?.sender, ada.e164)
        XCTAssertTrue(page.hasMore)

        reply = await ask(bridge, "thread.messages", ["threadId": .string(conv), "before": .int(2000)])
        page = try XCTUnwrap(reply.data).decoded(Page.self)
        XCTAssertEqual(page.messages.map(\.text), ["1"])
        XCTAssertFalse(page.hasMore)
    }

    func testActionsChangeThePhone() async throws {
        let (bridge, threads, _) = try make()
        try receive(threads, "m1", "hi", at: 1)
        let id = JSONValue.string(conv)
        for (op, data) in [("thread.pin", ["threadId": id, "pinned": .bool(true)]),
                           ("thread.mute", ["threadId": id, "muted": .bool(true)]),
                           ("thread.markRead", ["threadId": id])] {
            let reply = await ask(bridge, op, data)
            XCTAssertEqual(reply.ok, true, op)
        }
        let thread = await first(threads.threads())?.first
        XCTAssertEqual(thread?.pinned, true)
        XCTAssertEqual(thread?.muted, true)
        XCTAssertEqual(thread?.unread, 0)

        let reply = await ask(bridge, "msg.action", ["threadId": id, "messageId": .string("m1"), "action": .string("delete")])
        XCTAssertEqual(reply.ok, true)
        let left = await first(threads.messages(in: conv))
        XCTAssertEqual(left?.count, 0)
    }

    func testWhatIsNotThereOrNotPossibleIsRefused() async throws {
        let (bridge, threads, _) = try make()
        try receive(threads, "m1", "hi", at: 1)
        let id = JSONValue.string(conv), message = JSONValue.string("m1")
        let cases: [(String, [String: JSONValue], String)] = [
            ("sms.send", ["text": .string("hi")], "not_supported"),
            ("call.action", [:], "not_supported"),
            ("something.new", [:], "not_supported"),
            ("thread.pin", ["threadId": .string("d:nobody"), "pinned": .bool(true)], "not_found"),
            ("thread.pin", ["threadId": id], "bad_request"),
            ("thread.messages", ["threadId": .int(5)], "bad_request"),
            ("msg.action", ["threadId": id, "messageId": .string("other"), "action": .string("delete")], "not_found"),
            ("msg.action", ["threadId": id, "messageId": message, "action": .string("unsend")], "not_allowed"),
            ("msg.action", ["threadId": id, "messageId": message, "action": .string("react"), "emoji": .string("ab")], "bad_request"),
            ("media.get", ["threadId": id, "messageId": message, "attachmentId": .string("a")], "not_found"),
            ("thread.open", ["address": .string("nonsense")], "bad_number"),
            ("thread.open", ["address": .string(zed.e164)], "not_registered")
        ]
        for (op, data, code) in cases {
            let reply = await ask(bridge, op, data)
            XCTAssertEqual(reply.ok, false, op)
            XCTAssertEqual(reply.code, code, op)
        }
    }

    func testAnAttachmentComesInPieces() async throws {
        let (bridge, threads, _) = try make()
        try receive(threads, "m1", "hi", at: 1)
        let file = temporaryDirectory().appendingPathComponent("big.bin")
        let bytes = Data((0..<(WebBridge.chunk + 10)).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: file)
        try await threads.send(OutgoingMessage(id: "m2", attachments: [Attachment(mime: "application/octet-stream", url: file)]), in: conv)
        let messages = await first(threads.messages(in: conv))
        let attachment = try XCTUnwrap(messages?.first { $0.id == "m2" }?.attachments.first)

        var data = Data()
        for end in [false, true] {
            let reply = await ask(bridge, "media.get", ["threadId": .string(conv), "messageId": .string("m2"),
                                                        "attachmentId": .string(attachment.id), "offset": .int(Int64(data.count))])
            let piece = try XCTUnwrap(reply.data).decoded(Piece.self)
            XCTAssertEqual(piece.size, bytes.count)
            XCTAssertEqual(piece.offset, data.count)
            XCTAssertEqual(piece.eof, end)
            data.append(try XCTUnwrap(Data(base64Encoded: piece.data)))
        }
        XCTAssertEqual(data, bytes)
    }

    func testChangesArePushedOnlyWhileABrowserIsThere() async throws {
        let (bridge, threads, _) = try make()
        try receive(threads, "m1", "hi", at: 1)
        let browsers = Live<[LinkedBrowser]>([])
        let stream = browsers.stream()
        let watching = Task { await bridge.watch(stream) }
        defer { watching.cancel() }

        browsers.update { $0 = [LinkedBrowser(id: "w1", name: "Firefox")] }
        // Long enough for the first look, which is not pushed.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(sent.value.isEmpty)

        await threads.setMuted(true, threadID: conv)
        let changed = await eventually { sent.value.contains { $0.event == "threads.changed" } }
        XCTAssertTrue(changed)
        XCTAssertFalse(sent.value.contains { $0.event == "message.upsert" }, "no message has changed")

        try receive(threads, "m2", "again", at: 2)
        let upserted = await eventually { sent.value.contains { $0.event == "message.upsert" } }
        XCTAssertTrue(upserted)

        browsers.update { $0 = [] }
        try await Task.sleep(for: .milliseconds(300))
        sent.update { $0 = [] }
        await threads.setPinned(true, threadID: conv)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(sent.value.isEmpty)
    }

    func testOnlyBubbleWebsCodesAreTaken() {
        let id = "0b7c6a52-1d2e-4f3a-9b8c-7d6e5f4a3b2c"
        XCTAssertEqual(LinkCode(qr: "bubble-link:v1:\(id):Ab_-9"), .qr(linkID: id, code: "Ab_-9"))
        for text in ["https://example.com", "bubble-link:v2:\(id):abc", "bubble-link:v1:nope:abc", "bubble-link:v1:\(id):",
                     "bubble-link:v1:\(id):a b", "bubble-link:v1:\(id):abc:def"] {
            XCTAssertNil(LinkCode(qr: text), text)
        }
        XCTAssertEqual(LinkCode(typed: " abcd efgh "), .manual("ABCD-EFGH"))
        XCTAssertEqual(LinkCode(typed: "WXYZ-2349"), .manual("WXYZ-2349"))
        for text in ["", "ABCD-EFG", "ABCD-EFGHJ", "ABCD-EFG0", "ABCD-EFGI"] {
            XCTAssertNil(LinkCode(typed: text), text)
        }
    }
}
