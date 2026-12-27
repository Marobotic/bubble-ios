import BubbleCore
import XCTest
@testable import BubbleNet

final class SocketTests: XCTestCase {
    private let event = #"{"t":"ev","seq":7,"ev":{"k":"profile","number":"+14155550101"}}"#

    func testAnEventIsStoredThenAcknowledged() async {
        let connection = FakeConnection()
        let socket = SocketClient(connect: { connection }, onFrame: { _ in connection.log.update { $0.append("stored") } })
        await socket.start()
        connection.arrive(event)
        let acked = await eventually { connection.log.value.count >= 2 }
        XCTAssertTrue(acked)
        XCTAssertEqual(connection.log.value.first, "stored")
        XCTAssertEqual(Frame.parse(connection.log.value[1])?.t, "ack")
        XCTAssertEqual(Frame.parse(connection.log.value[1])?.seq, 7)
        await socket.stop()
    }

    func testNoAckWhenStoringFails() async {
        let connection = FakeConnection()
        let socket = SocketClient(connect: { connection }, onFrame: { _ in throw BubbleError.unavailable })
        await socket.start()
        connection.arrive(event)
        let closed = await eventually { connection.log.value.contains("closed") }
        XCTAssertTrue(closed)
        XCTAssertFalse(connection.log.value.contains { $0.contains(#""ack""#) })
        await socket.stop()
    }

    func testAnswersAreMatchedByRid() async throws {
        let connection = FakeConnection()
        let socket = SocketClient(connect: { connection }, onFrame: { _ in })
        await socket.start()
        connection.arrive(#"{"t":"ready"}"#)
        let ready = await socket.waitUntilReady()
        XCTAssertTrue(ready)

        let first = Task { try await socket.request(Frame("msg.send") { $0.id = "1" }) }
        let firstSent = await eventually { connection.log.value.count == 1 }
        XCTAssertTrue(firstSent)
        let second = Task { try await socket.request(Frame("msg.send") { $0.id = "2" }) }
        let secondSent = await eventually { connection.log.value.count == 2 }
        XCTAssertTrue(secondSent)
        let rids = connection.log.value.compactMap { Frame.parse($0)?.rid }
        connection.arrive(#"{"t":"err","rid":"\#(rids[1])","code":"not_registered","message":"no"}"#)
        connection.arrive(#"{"t":"ok","rid":"\#(rids[0])","ts":5}"#)

        let answer = try await first.value
        XCTAssertEqual(answer.ts, 5)
        do {
            _ = try await second.value
            XCTFail("an err frame must throw")
        } catch {
            XCTAssertEqual(error as? BubbleError, .notRegistered)
        }
        await socket.stop()
    }

    /// Finding 7: "replaced by a newer connection" must not turn into a tight loop, even though
    /// every connection gets as far as `ready`.
    func testBeingReplacedBacksOff() async throws {
        let opened = Live(0)
        let socket = SocketClient(connect: {
            opened.update { $0 += 1 }
            let connection = FakeConnection(isReplaced: true)
            connection.arrive(#"{"t":"ready"}"#)
            connection.lose()
            return connection
        }, onFrame: { _ in }, backoffUnit: .milliseconds(30))
        await socket.start()
        try await Task.sleep(for: .milliseconds(500))
        await socket.stop()
        // Waits of 60, 120, 240 ms: four connections. Without doubling there would be a dozen.
        XCTAssertGreaterThanOrEqual(opened.value, 2)
        XCTAssertLessThanOrEqual(opened.value, 5)
    }

    func testRequestsFailAtOnceWhenOffline() async {
        let socket = SocketClient(connect: { nil }, onFrame: { _ in })
        do {
            _ = try await socket.request(Frame("msg.send"))
            XCTFail("sent without a connection")
        } catch {
            XCTAssertEqual(error as? BubbleError, .offline)
        }
    }
}
