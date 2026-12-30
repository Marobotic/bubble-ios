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
        XCTAssertEqual(ladder.limit(wifi)?.height, 540, "not known yet what it carries")
        let heights = run(&ladder, wifi, good(8000, 30))
        XCTAssertEqual(heights.last, 1080)
        XCTAssertEqual(heights, heights.sorted(), "never down")
        XCTAssertEqual(Array(heights.prefix(3)), [720, 1080, 1080], "one good look each, while nothing has gone wrong")
        XCTAssertEqual(ladder.limit(wifi)?.kilobits, 4000)
    }

    func testAtHomeItIsGoodAtOnce() {
        let home = Conditions(direct: true)
        var ladder = VideoLadder()
        XCTAssertEqual(ladder.limit(home), VideoLimit(height: 720, framesPerSecond: 30, kilobits: 3000))
        // WebRTC's estimate is still on its way up.
        XCTAssertEqual(run(&ladder, home, good(300, 1) + good(900, 1) + good(2600, 1)), [720, 720, 1080])
        XCTAssertEqual(ladder.limit(home)?.kilobits, 6000)

        // Found out during the call.
        ladder = VideoLadder()
        XCTAssertEqual(run(&ladder, wifi, good(300, 1)), [540])
        XCTAssertEqual(run(&ladder, home, good(300, 1)), [720])

        // Lost packets count from the first moment, and an estimate that stays low after three looks.
        ladder = VideoLadder()
        XCTAssertLessThan(run(&ladder, home, lossy(300, 1))[0], 720)
        ladder = VideoLadder()
        XCTAssertLessThan(run(&ladder, home, good(300, 6)).last ?? 0, 720)

        // Direct through somebody's hotspot is still their mobile data.
        let hotspot = Conditions(network: NetworkState(kind: .wifi, isExpensive: true), direct: true)
        XCTAssertEqual(VideoLadder().limit(hotspot), VideoLimit(height: 360, framesPerSecond: 24, kilobits: 300))
        XCTAssertEqual(VideoLadder().limit(Conditions(theirMaxHeight: 360, direct: true))?.height, 360, "what they want counts more")
    }

    func testAnEstimateIsOnlyStuckWhenNothingIsWrong() {
        let home = Conditions(direct: true)
        XCTAssertTrue(VideoLadder.isStuck(good(348, 1)[0], home))
        XCTAssertTrue(VideoLadder.isStuck(good(1934, 1)[0], home), "enough for 720p, and 1080p would never come")
        XCTAssertFalse(VideoLadder.isStuck(good(2400, 1)[0], home))
        XCTAssertFalse(VideoLadder.isStuck(good(1934, 1)[0], Conditions(canSend1080: false, direct: true)), "720p is the best there is")
        XCTAssertFalse(VideoLadder.isStuck(good(1934, 1)[0], Conditions(theirMaxHeight: 720, direct: true)))
        XCTAssertFalse(VideoLadder.isStuck(good(nil, 1)[0], home), "not known yet")
        XCTAssertFalse(VideoLadder.isStuck(lossy(348, 1)[0], home), "that is the network")
        XCTAssertFalse(VideoLadder.isStuck(LinkSample(roundTrip: 0.5, available: 348), home), "and so is this")
    }

    func testOnMobileDataItIsAsCarefulAsAfterTrouble() {
        var ladder = VideoLadder()
        XCTAssertEqual(ladder.limit(mobile)?.height, 360)
        XCTAssertEqual(run(&ladder, mobile, good(3000, 6)), [360, 360, 540, 540, 540, 720])
    }

    func testAfterTroubleItClimbsCarefully() {
        var ladder = VideoLadder()
        _ = run(&ladder, wifi, good(8000, 5) + lossy(700, 1))
        XCTAssertEqual(ladder.limit(wifi)?.height, 540)
        XCTAssertEqual(run(&ladder, wifi, good(8000, 2)), [540, 540])
    }

    func testWhatTheyAgreeOnDecidesAbout1080() {
        func sdp(_ payloads: String, _ lines: String...) -> String { (["v=0", "m=audio 9 UDP/TLS/RTP/SAVPF 111", "a=rtpmap:111 opus/48000/2", "m=video 9 UDP/TLS/RTP/SAVPF \(payloads)"] + lines).joined(separator: "\r\n") }
        let android = sdp("102 96", "a=rtpmap:96 VP8/90000", "a=rtpmap:102 H264/90000", "a=fmtp:102 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f")
        func carries(_ sdp: String) -> Bool { VideoLine.carries1080(sdp, hevc: false) }
        XCTAssertFalse(carries(android), "level 3.1")
        XCTAssertTrue(carries(android.replacingOccurrences(of: "42e01f", with: "640c28")), "level 4")
        XCTAssertFalse(carries(android.replacingOccurrences(of: "102 96", with: "98 102 96").replacingOccurrences(of: "a=rtpmap:96", with: "a=rtpmap:98 VP9/90000\r\na=rtpmap:96")),
                       "what they like best is not what we send")
        XCTAssertFalse(carries(sdp("96", "a=rtpmap:96 VP8/90000")), "that is for the processor")
        XCTAssertFalse(carries(sdp("102", "a=rtpmap:102 H264/90000")), "nothing said is little")
        XCTAssertFalse(carries("m=audio 9 UDP/TLS/RTP/SAVPF 111"))
        let iPhone = sdp("100 102", "a=rtpmap:100 H265/90000", "a=rtpmap:102 H264/90000", "a=fmtp:102 profile-level-id=42e01f")
        XCTAssertTrue(VideoLine.carries1080(iPhone, hevc: true))
        XCTAssertFalse(VideoLine.carries1080(iPhone, hevc: false), "switched off here")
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
