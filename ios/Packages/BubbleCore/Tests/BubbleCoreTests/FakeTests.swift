import XCTest
@testable import BubbleCore

final class FakeTests: XCTestCase {
    private let data = SampleData()

    private func first<T>(_ stream: AsyncStream<T>) async -> T? {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    func testUnblockingInTheSamplePutsThingsBack() async throws {
        let graph = BubbleGraph.sample(mediaDirectory: FileManager.default.temporaryDirectory)
        let stranger = SampleData.number(18)
        try await graph.blocks.unblock([stranger])
        var kept = graph.blocks.kept().makeAsyncIterator(), threads = graph.threads.threads().makeAsyncIterator()
        var calls = graph.calls.log().makeAsyncIterator()
        let left = await kept.next(), all = await threads.next(), log = await calls.next()
        XCTAssertEqual(left, [])
        XCTAssertEqual(all?.first { $0.members == [stranger] }?.lastMessage?.text.hasPrefix("You have won"), true)
        XCTAssertEqual(log?.filter { $0.number == stranger }.count, 2)
    }

    func testSampleDataIsBelievable() async {
        let store = FakeThreadStore(data: data, pace: nil)
        let threads = await first(store.threads()) ?? []
        XCTAssertGreaterThanOrEqual(threads.count, 12)
        XCTAssertTrue(threads.first?.pinned == true)
        XCTAssertTrue(threads.contains { $0.isGroup })
        XCTAssertTrue(threads.contains { !$0.bubbleAvailable })
    }

    func testSendReactEditUnsend() async throws {
        let store = FakeThreadStore(data: data, pace: nil)
        let thread = try await store.thread(with: [SampleData.number(3)], groupName: nil)
        XCTAssertEqual(thread.id, "d:+14155550100,+14155550103")

        try await store.send(OutgoingMessage(id: "m1", text: "hi"), in: thread.id)
        try await store.react("👍", to: "m1", in: thread.id)
        try await store.react("❤️", to: "m1", in: thread.id)
        try await store.edit("m1", in: thread.id, text: "hello")
        var message = await first(store.messages(in: thread.id))?.last
        XCTAssertEqual(message?.text, "hello")
        XCTAssertEqual(message?.reactions.map(\.emoji), ["❤️"])
        XCTAssertEqual(message?.edited, true)

        try await store.unsend("m1", in: thread.id)
        message = await first(store.messages(in: thread.id))?.last
        XCTAssertEqual(message?.preview, "Unsent message")
    }

    func testNumberWithoutBubbleCannotBeSentTo() async throws {
        let store = FakeThreadStore(data: data, pace: nil)
        let thread = try await store.thread(with: [SampleData.number(6)], groupName: nil)
        XCTAssertFalse(thread.bubbleAvailable)
        do {
            try await store.send(OutgoingMessage(text: "hi"), in: thread.id)
            XCTFail("sent to a number without Bubble")
        } catch {
            XCTAssertEqual(error as? BubbleError, .notRegistered)
        }
    }

    func testWhichCountryIsCalled() {
        // The only one, and the iPhone is set to it: nothing to ask.
        let home = EnablingCountries(served: ["EG"], region: "EG")
        XCTAssertEqual(home.chosen, "EG")
        XCTAssertFalse(home.asks)
        // Somewhere else: nothing to call until the user says that the SIM is from there.
        for region in ["US", nil] {
            var away = EnablingCountries(served: ["EG"], region: region)
            XCTAssertNil(away.chosen)
            XCTAssertTrue(away.asks)
            away.choose("DE")
            XCTAssertNil(away.chosen, "not served")
            away.choose("EG")
            XCTAssertEqual(away.chosen, "EG")
        }
        // Several: the likely one is chosen, and can be changed.
        var several = EnablingCountries(served: ["DE", "EG"], region: "EG")
        XCTAssertEqual(several.chosen, "EG")
        XCTAssertTrue(several.asks)
        several.choose("DE")
        // Looked again.
        XCTAssertEqual(EnablingCountries(served: ["DE", "EG"], region: "EG", chosen: several.chosen).chosen, "DE")
        XCTAssertEqual(EnablingCountries(served: ["EG"], region: "EG", chosen: several.chosen).chosen, "EG")
        XCTAssertNil(EnablingCountries(served: ["FR"], region: "EG", chosen: several.chosen).chosen)
    }

    func testEnabling() async throws {
        let transport = FakeBubbleTransport(data: data)
        let countries = try await transport.enablingCountries()
        XCTAssertFalse(countries.isEmpty)
        try await transport.finishDetection(try await transport.startDetection(in: countries.first))
        let registration = await first(transport.registration())
        XCTAssertEqual(registration, .registered(Profile(number: data.me)))
    }

    func testIncomingCallCanBeAnswered() async {
        let calls = FakeCallController(data: data, pace: nil)
        calls.ring(SampleData.number(1), video: true)
        await calls.answer()
        let active = await first(calls.activeCall())
        XCTAssertEqual(active??.remoteVideoOn, true)
        XCTAssertEqual(active??.direction, .incoming)
    }

    func testCallIsLogged() async throws {
        let calls = FakeCallController(data: data, pace: nil)
        try await calls.start(SampleData.number(1), video: false)
        await calls.end()
        let active = await first(calls.activeCall())
        XCTAssertEqual(active, ActiveCall?.none)
        let log = await first(calls.log())
        XCTAssertEqual(log?.first?.number, SampleData.number(1))
        XCTAssertEqual(log?.count, data.callLog.count + 1)
    }
}
