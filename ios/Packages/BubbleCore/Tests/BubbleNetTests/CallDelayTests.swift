import XCTest
@testable import BubbleNet

final class CallDelayTests: XCTestCase {
    func testOneHomeNetworkOrNot() {
        for (a, b, same) in [
            ("10.1.0.5", "10.1.0.77", true), ("10.1.0.5", "10.1.4.5", false), ("10.0.0.2", "10.0.0.9", true), ("172.16.1.2", "172.16.1.3", true),
            ("203.0.113.5", "203.0.113.9", false), ("2001:db8:1:2::5", "2001:db8:1:2:aaaa::1", true), ("2001:db8:1:2::5", "2001:db8:1:3::5", false),
            ("fe80::1", "fe80::2", false), ("10.1.0.5", "2001:db8:1:2::5", false), ("6f1c-22.local", "10.1.0.5", false), ("", "", false)
        ] { XCTAssertEqual(sameNetwork(a, b), same, "\(a) \(b)") }
    }

    func testQuickSoundOnlyWhereItGetsThrough() {
        var pace = Pace(), now = Date.now
        func look(_ direct: Bool = true, loss: Double = 0, jitter: Double = 0.004) -> Bool {
            now += 2
            return pace.step(direct: direct, loss: loss, jitter: jitter, roundTrip: 0.01, now: now)
        }
        XCTAssertEqual((0..<3).map { _ in look() }, [false, false, true])
        XCTAssertFalse(look(loss: 0.05), "one bad look is not enough")
        XCTAssertTrue(look(jitter: 0.05))
        XCTAssertFalse(pace.quick)
        XCTAssertEqual((0..<29).filter { _ in look() }.count, 0, "not at once again")
        XCTAssertEqual((0..<3).filter { _ in look() }.count, 1)
        XCTAssertTrue(look(false), "another way: at once")
        XCTAssertFalse(pace.quick)
    }

    func testTheDirectWayIsLookedForAFewTimes() {
        var homing = Homing()
        let start = Date.now
        let tries = stride(from: 0.0, to: 400, by: 2).filter { homing.due(near: true, direct: false, now: start + $0) }
        XCTAssertEqual(tries, [8, 28, 88])
        homing.moved()
        XCTAssertFalse(homing.due(near: true, direct: false, now: start + 500))
        XCTAssertTrue(homing.due(near: true, direct: false, now: start + 508))
        XCTAssertFalse(homing.due(near: true, direct: true, now: start + 600))
    }

    func testTheDescriptionAsksForIt() {
        let sdp = "m=audio 9 UDP/TLS/RTP/SAVPF 111 63\r\na=rtpmap:111 opus/48000/2\r\na=fmtp:111 minptime=10;useinbandfec=1\r\na=rtpmap:63 red/48000/2\r\n"
        let quick = SoundRequest.apply(sdp, quick: true)
        XCTAssertTrue(quick.contains("useinbandfec=1\r\na=ptime:10\r\na=rtpmap:63"))
        XCTAssertEqual(SoundRequest.apply(quick, quick: true), quick)
        XCTAssertEqual(SoundRequest.apply(quick, quick: false), sdp)
        XCTAssertEqual(SoundRequest.apply("v=0\r\n", quick: true), "v=0\r\n")
    }
}
