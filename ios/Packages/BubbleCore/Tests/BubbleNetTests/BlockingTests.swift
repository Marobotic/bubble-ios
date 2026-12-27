import BubbleCore
import XCTest
@testable import BubbleNet

final class BlockingTests: XCTestCase {
    private struct Phone {
        let transport = RecordingTransport()
        let store: LocalStore
        let threads: LocalThreadStore
        let blocks: LocalBlocks
        let days = Live(90)
        /// Texts of the notifications.
        let announced = Live<[String]>([])

        init() throws {
            let directory = temporaryDirectory()
            let files = FileStore(keep: directory.appendingPathComponent("keep"), cache: directory.appendingPathComponent("cache"))
            store = try LocalStore(path: nil)
            threads = LocalThreadStore(store: store, transport: transport, files: files, me: { me }, autoFlush: false)
            blocks = LocalBlocks(store: store, transport: transport, files: files, me: { me }, keepDays: { [days] in days.value }, autoSync: false)
            threads.onIncoming = { [announced] message, _ in announced.update { $0.append(message.text) } }
        }

        func write(_ text: String, from: PhoneNumber = ada, in thread: String? = nil, date: Date = .now) throws {
            try threads.apply(.message(Message(id: text, threadID: thread ?? ChatThread.directID(me, from), from: from, date: date, text: text)))
        }
        func list() async -> [ChatThread] { await first(threads.threads()) ?? [] }
        func texts(_ thread: String) async -> [String] { await first(threads.messages(in: thread))?.map(\.text) ?? [] }
        func kept() async -> [String] { await first(blocks.kept())?.map(\.id) ?? [] }
        func blocked() async -> Set<PhoneNumber> { await first(blocks.blocked()) ?? [] }
        func calls() async -> [CallLogEntry] { await first(store.callLog()) ?? [] }
    }

    private let direct = ChatThread.directID(me, ada)

    func testStoppedMeansSilentAndUnblockingBringsItBack() async throws {
        let phone = try Phone()
        try phone.write("before", date: .now.addingTimeInterval(-60))
        await phone.threads.flush()
        try await phone.blocks.block([ada])
        var list = await phone.list()
        XCTAssertEqual(list.first?.unread, 0, "no badge for somebody blocked")

        try phone.write("one", date: .now.addingTimeInterval(-30))
        try phone.write("one", date: .now.addingTimeInterval(-30))
        try phone.write("before")
        for video in [false, true] {
            try phone.threads.apply(.missedCall(id: "call \(video)", from: ada, video: video, date: .now.addingTimeInterval(video ? -10 : -20)))
        }
        try phone.threads.apply(.typing(threadID: direct, from: ada, on: true))
        try phone.threads.apply(.reaction(messageID: "before", threadID: direct, from: ada, emoji: "👎"))
        await phone.threads.flush()

        XCTAssertEqual(phone.announced.value, ["before"], "no notification")
        XCTAssertEqual(phone.transport.log.value, ["delivered before"], "no receipt")
        var texts = await phone.texts(direct), calls = await phone.calls(), kept = await phone.kept()
        let typing = await first(phone.threads.typing(in: direct))
        XCTAssertEqual(texts, ["before"])
        XCTAssertEqual(calls, [])
        XCTAssertEqual(typing, [])
        XCTAssertEqual(kept, ["call true", "call false", "one"], "newest first, each once")

        try await phone.blocks.unblock([ada])
        texts = await phone.texts(direct)
        calls = await phone.calls()
        kept = await phone.kept()
        list = await phone.list()
        XCTAssertEqual(texts, ["before", "one"])
        XCTAssertEqual(calls.map(\.id), ["call true", "call false"])
        XCTAssertEqual(kept, [])
        XCTAssertEqual(list.first?.unread, 0)
        XCTAssertEqual(phone.announced.value, ["before"], "it is not news")
        try phone.write("two")
        XCTAssertEqual(phone.announced.value, ["before", "two"])
    }

    func testAStrangerWhoIsUnblockedGetsAConversation() async throws {
        let phone = try Phone()
        try await phone.blocks.block([ada])
        try phone.write("hi")
        var list = await phone.list()
        XCTAssertEqual(list, [])
        try await phone.blocks.unblock([ada])
        list = await phone.list()
        XCTAssertEqual(list.map(\.members), [[ada]])
        XCTAssertEqual(list.first?.lastMessage?.status, .delivered)
    }

    func testInAGroupOnlyTheBlockedOneIsStopped() async throws {
        let phone = try Phone()
        try await phone.blocks.block([ada])
        // Being put into a group is a way around the block: it shows when somebody else writes.
        let group = ChatThread(id: "g:1", members: [ada, ben], groupName: "x", isGroup: true)
        try phone.threads.apply(.group(group, change: "create", by: ada, date: .now))
        try phone.write("from ada", in: "g:1")
        var list = await phone.list()
        XCTAssertEqual(list, [])
        try phone.write("from ben", from: ben, in: "g:1")
        list = await phone.list()
        XCTAssertEqual(list.map(\.id), ["g:1"])
        XCTAssertEqual(list.first?.unread, 1)
        let kept = await phone.kept()
        XCTAssertEqual(kept, ["from ada"])
    }

    func testTheServerFollows() async throws {
        let phone = try Phone()
        phone.transport.failure.update { $0 = .offline }
        try await phone.blocks.block([ada, ben, me])
        await phone.blocks.sync()
        var blocked = await phone.blocked()
        XCTAssertEqual(blocked, [ada, ben], "at once, also without a connection, and never myself")
        phone.transport.failure.update { $0 = nil }
        await phone.blocks.sync()
        await phone.blocks.sync()
        XCTAssertEqual(phone.transport.log.value, ["blocks +0101,0102 -", "blocks + -"], "each change is told once")

        // Another phone with my number.
        try phone.write("kept")
        phone.transport.blocks.update { $0 = [ben, zed] }
        await phone.blocks.sync()
        blocked = await phone.blocked()
        XCTAssertEqual(blocked, [ben, zed])
        let texts = await phone.texts(direct)
        XCTAssertEqual(texts, ["kept"], "unblocked there, so it is back here")

        try await phone.blocks.unblock([ben])
        await phone.blocks.sync()
        XCTAssertEqual(phone.transport.blocks.value, [zed])

        // The number left Bubble, and the server forgot everything. Signing in again must not unblock anybody.
        phone.transport.blocks.update { $0 = [] }
        try phone.store.setOwner(me)
        await phone.blocks.sync()
        blocked = await phone.blocked()
        XCTAssertEqual(blocked, [zed])
        XCTAssertEqual(phone.transport.blocks.value, [zed])
    }

    func testReportsBlockAndWaitUntilTheyCanGo() async throws {
        let phone = try Phone()
        phone.transport.refusals.update { $0["report"] = .notChecked }
        try await phone.blocks.report(SpamReport(number: ada, call: false, text: "you won"))
        let blocked = await phone.blocked()
        XCTAssertEqual(blocked, [ada])
        await phone.blocks.sync()
        XCTAssertFalse(phone.transport.log.value.contains { $0.hasPrefix("report") })
        phone.transport.refusals.update { $0 = [:] }
        await phone.blocks.sync()
        await phone.blocks.sync()
        XCTAssertEqual(phone.transport.log.value.filter { $0.hasPrefix("report") }, ["report 0101 text you won"])

        phone.transport.refusals.update { $0["report"] = .badNumber }
        try await phone.blocks.report(SpamReport(number: ben, call: true))
        await phone.blocks.sync()
        phone.transport.refusals.update { $0 = [:] }
        await phone.blocks.sync()
        XCTAssertEqual(phone.transport.log.value.filter { $0.hasPrefix("report") }.count, 1, "refused for good is not repeated")
    }

    func testKeptForAsLongAsTheUserWants() async throws {
        let phone = try Phone()
        try await phone.blocks.block([ada])
        for days in [10.0, 40, 100] { try phone.write("\(Int(days))", date: .now.addingTimeInterval(-days * 86_400)) }
        phone.days.update { $0 = 0 }
        await phone.blocks.clean()
        var kept = await phone.kept()
        XCTAssertEqual(kept, ["10", "40", "100"])
        phone.days.update { $0 = 90 }
        await phone.blocks.clean()
        kept = await phone.kept()
        XCTAssertEqual(kept, ["10", "40"])
        phone.days.update { $0 = 30 }
        await phone.blocks.clean()
        kept = await phone.kept()
        XCTAssertEqual(kept, ["10"])
    }
}
