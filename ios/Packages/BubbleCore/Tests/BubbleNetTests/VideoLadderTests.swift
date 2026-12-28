import BubbleCore
import XCTest
@testable import BubbleNet

final class VideoLadderTests: XCTestCase {
    private typealias Conditions = VideoLadder.Conditions
    private let wifi = Conditions()
    private let mobile = Conditions(network: NetworkState(kind: .cellular, isExpensive: true))

    /// One sample every two seconds; what the video was allowed after each. 0 = paused.
    private func run(_ ladder: inout VideoLadder, _ conditions: Conditions, _ trace: [LinkSample]) -> [Int] {
        trace.map { sample in
            ladder.update(sample, conditions)
            return ladder.limit(conditions)?.height ?? 0
        }
    }

    private func good(_ available: Int?, _ count: Int) -> [LinkSample] {
        Array(repeating: LinkSample(loss: 0.001, roundTrip: 0.04, jitter: 0.005, available: available), count: count)
    }

    private func lossy(_ available: Int?, _ count: Int) -> [LinkSample] {
        Array(repeating: LinkSample(loss: 0.18, roundTrip: 0.3, jitter: 0.05, available: available), count: count)
    }

    func testGoodWiFiClimbsStepByStepAndStaysThere() {
        var ladder = VideoLadder()
        XCTAssertEqual(ladder.limit(wifi)?.height, 360, "starts carefully")
        let heights = run(&ladder, wifi, good(8000, 30))
        XCTAssertEqual(heights.last, 1080)
        XCTAssertEqual(heights, heights.sorted(), "never down")
        XCTAssertEqual(Set(heights), [360, 540, 720, 1080], "no step left out")
        XCTAssertEqual(ladder.limit(wifi)?.kilobits, 4000)
    }

    func testDoesNotWantMoreThanTheNetworkGives() {
        var ladder = VideoLadder()
        XCTAssertEqual(run(&ladder, wifi, good(900, 30)).last, 540)
        XCTAssertEqual(run(&ladder, wifi, good(nil, 30)).last, 1080, "without an estimate loss alone decides")
    }

    func testLossyMobileGoesDownToWhatFitsAndSettles() {
        var ladder = VideoLadder()
        XCTAssertEqual(run(&ladder, mobile, good(3000, 30)).last, 720, "never 1080 on mobile data")
        XCTAssertEqual(ladder.limit(mobile)?.kilobits, 1200)
        let down = run(&ladder, mobile, lossy(300, 1))
        XCTAssertEqual(down, [360], "at once, and not one step at a time")
        // It gets worse each time it climbs: the tries become rare.
        var climbs = 0, height = 360
        for _ in 0..<12 {
            for next in run(&ladder, mobile, good(700, 5) + lossy(300, 1)) {
                if next > height { climbs += 1 }
                height = next
            }
        }
        XCTAssertLessThanOrEqual(climbs, 5)
    }

    func testATunnelPausesTheVideoAndItComesBackByItself() {
        var ladder = VideoLadder()
        _ = run(&ladder, wifi, good(8000, 20))
        let tunnel = run(&ladder, wifi, Array(repeating: LinkSample(loss: 1, available: 50), count: 8))
        XCTAssertEqual(tunnel.first, 180)
        XCTAssertEqual(tunnel.last, 0)
        XCTAssertTrue(ladder.isPaused)
        let back = run(&ladder, wifi, good(8000, 40))
        XCTAssertEqual(back.prefix(4), [0, 0, 0, 0], "not at the first good moment")
        XCTAssertEqual(back.first { $0 > 0 }, 180)
        XCTAssertEqual(back.last, 1080)
    }

    func testAPausedVideoThatFailsAgainWaitsLonger() {
        var ladder = VideoLadder()
        var waits: [Int] = []
        for _ in 0..<5 {
            _ = run(&ladder, wifi, lossy(40, 6))
            XCTAssertTrue(ladder.isPaused)
            // Good until it is back, then straight into trouble once more.
            var count = 1
            while run(&ladder, wifi, good(100, 1)) == [0], count < 100 { count += 1 }
            waits.append(count)
        }
        XCTAssertEqual(waits, [5, 10, 20, 30, 30], "longer each time, but never for good")
    }

    func testLimits() {
        var ladder = VideoLadder()
        _ = run(&ladder, wifi, good(9000, 40))
        XCTAssertEqual(ladder.limit(Conditions(choice: .saver))?.height, 360)
        XCTAssertEqual(ladder.limit(Conditions(network: NetworkState(kind: .wifi, isConstrained: true)))?.height, 360, "Low Data Mode")
        XCTAssertEqual(ladder.limit(Conditions(canSend1080: false))?.height, 720)
        XCTAssertEqual(ladder.limit(Conditions(theirMaxHeight: 540))?.height, 540)
        XCTAssertEqual(ladder.limit(Conditions(theirMaxHeight: 100))?.height, 180, "the least there is")
        let hotspot = NetworkState(kind: .wifi, isExpensive: true)
        XCTAssertEqual(ladder.limit(Conditions(network: hotspot))?.height, 540, "Wi-Fi from somebody's phone")
        XCTAssertEqual(Conditions(choice: .best, network: hotspot).myMaxHeight, 720)
        XCTAssertEqual(Conditions(network: NetworkState(kind: .cellular)).myMaxHeight, 720, "also when it costs nothing")
        XCTAssertEqual(Conditions(choice: .best, network: NetworkState(kind: .cellular, isConstrained: true)).myMaxHeight, 360,
                       "Low Data Mode counts more")
        var best = mobile
        best.choice = .best
        XCTAssertEqual(ladder.limit(best), VideoLimit(height: 720, framesPerSecond: 30, kilobits: 2000), "all the bits, still 720")
        XCTAssertEqual(wifi.myMaxHeight, 1080)
        XCTAssertEqual(mobile.myMaxHeight, 720)
        XCTAssertEqual(Conditions(choice: .saver).myMaxHeight, 360)
    }

    func testFromWiFiToMobileDataAndBack() {
        var ladder = VideoLadder()
        _ = run(&ladder, wifi, good(9000, 30))
        XCTAssertEqual(run(&ladder, mobile, good(3000, 3)), [720, 720, 720])
        XCTAssertEqual(run(&ladder, wifi, good(9000, 10)).last, 1080)
    }

    // MARK: The meter

    private func stats(_ received: Int, _ lost: Int = 0, frames: Int = 0, theirLoss: Double? = 0) -> MediaStats {
        var stats = MediaStats()
        stats.packetsReceived = received
        stats.packetsLost = lost
        stats.framesReceived = frames
        stats.theirLoss = theirLoss
        stats.roundTrip = 0.05
        return stats
    }

    func testTheMeterLooksAtTheLastIntervalOnly() {
        var meter = CallMeter()
        XCTAssertEqual(meter.read(stats(1000, 500)).level, .poor)
        XCTAssertEqual(meter.read(stats(1100, 500)).level, .good, "old losses are over")
        let theirs = meter.read(stats(1180, 520))
        XCTAssertEqual(theirs.level, .poor, "we hear them badly")
        XCTAssertEqual(theirs.sample.level, .good, "but our own video is fine")
        let ours = meter.read(stats(1280, 520, theirLoss: 0.05))
        XCTAssertEqual(ours.level, .fair)
        XCTAssertEqual(ours.sample.loss, 0.05)
    }

    func testNothingAtAllIsATunnel() {
        var meter = CallMeter()
        _ = meter.read(stats(1000))
        let tunnel = meter.read(stats(1000))
        XCTAssertEqual(tunnel.sample.loss, 1)
        XCTAssertEqual(tunnel.level, .poor)
    }

    func testTheirPictureStopped() {
        var meter = CallMeter()
        for (packets, frames) in [(100, 10), (200, 20), (300, 20)] { _ = meter.read(stats(packets, frames: frames)) }
        XCTAssertFalse(meter.theirPictureStopped, "one still moment is nothing")
        _ = meter.read(stats(400, frames: 20))
        XCTAssertTrue(meter.theirPictureStopped)
        _ = meter.read(stats(500, frames: 21))
        XCTAssertFalse(meter.theirPictureStopped)
    }
}
