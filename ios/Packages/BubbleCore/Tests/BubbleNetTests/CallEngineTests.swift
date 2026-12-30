import BubbleCore
import XCTest
@testable import BubbleNet

private final class FakeSignalling: CallSignalling, @unchecked Sendable {
    let sent = Live<[Frame]>([])
    let refusal = Live<BubbleError?>(nil)
    /// The socket is away: nothing goes out.
    let offline = Live(false)
    let connectedWith = Live(NetworkState(kind: .wifi))
    var network: NetworkState { connectedWith.value }

    func send(_ frame: Frame) async throws {
        if offline.value { throw BubbleError.offline }
        sent.update { $0.append(frame) }
    }

    /// So many requests get no answer: the socket took them and broke.
    let unanswered = Live(0)

    func request(_ frame: Frame) async throws -> Frame {
        sent.update { $0.append(frame) }
        if offline.value || unanswered.update({ left in defer { left = max(0, left - 1) }; return left > 0 }) { throw BubbleError.offline }
        if let error = refusal.value { throw error }
        return Frame("ok")
    }

    func iceServers() async throws -> IceServers { IceServers(iceServers: [], ttl: 60) }
    func connectForCall() async -> Bool { true }
    func callFinished() async {}

    /// "call.end busy", "call.sdp offer", …
    var lines: [String] {
        sent.value.map { frame in
            [frame.t, frame.reason ?? frame.sdp?.type].compactMap { $0 }.joined(separator: " ")
        }
    }
}

@MainActor
private final class FakeMedia: CallMedia {
    var onCandidate: ((IceCandidate) -> Void)?
    var onState: ((MediaState) -> Void)?
    var onCamera: ((Bool?) -> Void)?
    var expected: [Int] = []
    func expect(kilobits: Int) { expected.append(kilobits) }
    var log: [String] = []

    func start(ice: IceServers, video: Bool) async throws { log.append("start") }
    func offer(restart: Bool) async throws -> String {
        log.append(restart ? "restart" : "offer")
        return "o"
    }
    func answer(to offer: String) async throws -> String {
        log.append("answer")
        return "a"
    }
    func apply(answer: String) async throws { log.append("apply") }
    func add(_ candidate: IceCandidate) { log.append("ice \(candidate.candidate)") }
    func setMuted(_ muted: Bool) {}
    func setVideo(_ on: Bool) {}
    func setHeld(_ held: Bool) {}
    /// They called without a picture.
    var pictureLeftOut = false
    var speaker: [Bool] = []
    func setSpeaker(_ on: Bool) { speaker.append(on) }
    func flipCamera() {}
    func setQuick(_ on: Bool) { log.append(on ? "quick" : "usual") }
    var first: [Bool] = []
    func setFirst(_ on: Bool) { first.append(on) }
    var path: MediaPath?
    var near = false
    var soundLost = 0
    /// Heights; 0 = no video.
    var limits: [Int] = []
    func limitVideo(_ limit: VideoLimit?) { limits.append(limit?.height ?? 0) }
    var canSend1080 = true
    var hasHeadset = false
    var hevc = true
    func dropHEVC() -> Bool {
        defer { hevc = false }
        return hevc
    }
    /// H.265 that arrives and cannot be decoded.
    var badHEVC = false
    /// Grows with each look; `loss` is what they report.
    var numbers = MediaStats()
    var loss = 0.0
    var estimate = 9000
    var frames = 30
    /// How fast 1080p comes out of the video chip.
    var fullSpeed = 30
    func stats() async -> MediaStats? {
        numbers.packetsReceived += 100
        numbers.framesReceived += frames
        numbers.framesDecoded += badHEVC && hevc ? 0 : frames
        numbers.pictureBytes += frames * 100
        numbers.theirLoss = loss
        numbers.roundTrip = 0.05
        numbers.available = loss > 0 ? 40 : estimate
        numbers.bytes += 1000
        numbers.path = path
        numbers.near = near
        numbers.pathRoundTrip = 0.008
        numbers.soundReceived += 100
        numbers.soundLost += soundLost
        numbers.sending = CallQuality.Picture(height: limits.last ?? 0, framesPerSecond: limits.last == 1080 ? fullSpeed : 30, codec: "H265", hardware: true)
        numbers.receiving = CallQuality.Picture(height: 720, framesPerSecond: 30, codec: "H265", hardware: true)
        return numbers
    }
    func close() { log.append("close") }
}

@MainActor
private final class FakeSystem: CallSystem {
    var log: [String] = []
    var isOnOtherCall = false
    /// Focus or Do Not Disturb.
    var refuses = false

    func reportIncoming(_ call: ActiveCall) async -> Bool {
        log.append("incoming")
        return !refuses
    }
    func reportOutgoing(_ call: ActiveCall) { log.append("outgoing") }
    func reportConnected(_ id: String, outgoing: Bool) { log.append("connected") }
    func reportEnded(_ id: String, reason: String) { log.append("ended \(reason)") }
    var finishing = 0
    func finishing(_ telling: Task<Void, Never>) { finishing += 1 }
    func requestAnswer(_ id: String) async -> Bool { false }
    func requestEnd(_ id: String) async -> Bool { false }
    func requestMuted(_ id: String, muted: Bool) async -> Bool { false }
}

@MainActor
private final class Rig {
    let signalling = FakeSignalling()
    let system = FakeSystem()
    var media: [FakeMedia] = []
    let store: LocalStore
    var engine: CallEngine!

    init(offerRepeat: Duration = .seconds(6), connect: Duration = .seconds(30), ringing: Duration = .seconds(60),
         measure: Duration = .seconds(2), headset: Bool = false) throws {
        store = try LocalStore(path: nil)
        var timing = CallEngine.Timing()
        timing.offerRepeat = offerRepeat
        timing.connect = connect
        timing.ringing = ringing
        timing.measure = measure
        timing.disconnected = .zero
        timing.recovery = .milliseconds(300)
        timing.invite = .milliseconds(100)
        timing.linger = .milliseconds(20)
        timing.endRepeat = .milliseconds(20)
        timing.endLimit = .milliseconds(400)
        engine = CallEngine(store: store, signalling: signalling, me: { me }, makeMedia: { [unowned self] in
            let new = FakeMedia()
            new.hasHeadset = headset
            media.append(new)
            return new
        }, timing: timing)
        engine.system = system
    }

    func call() async -> ActiveCall? { await first(engine.activeCall()) ?? nil }
    func history() async -> [CallLogEntry] { await first(engine.log()) ?? [] }

    func frame(_ t: String, _ id: String, _ fill: (inout Frame) -> Void = { _ in }) async {
        var frame = Frame(t)
        frame.callId = id
        fill(&frame)
        await engine.handle(frame)
    }

    func invite(_ id: String, from: PhoneNumber = ada, video: Bool = false) async {
        await frame("call.invite", id) {
            $0.from = from.e164
            $0.video = video
        }
    }

    func sdp(_ id: String, _ type: String) async {
        await frame("call.sdp", id) { $0.sdp = SessionDescription(type: type, sdp: "x") }
    }

    func ice(_ id: String, _ name: String) async {
        await frame("call.ice", id) { $0.candidate = IceCandidate(candidate: name, sdpMid: "0", sdpMLineIndex: 0) }
    }

    /// Calls Ada and gets as far as a connection.
    func connectedOutgoing() async throws -> String {
        try await engine.start(ada, video: false)
        let id = await call()?.id ?? ""
        await frame("call.accept", id)
        await sdp(id, "answer")
        media[0].onState?(.connected)
        await connectedSaid()
        return id
    }

    func connectedIncoming() async {
        await invite("c1")
        await engine.answer()
        await sdp("c1", "offer")
        media[0].onState?(.connected)
        await connectedSaid()
    }

    /// The `call.state` sent on connecting goes out on its own task.
    private func connectedSaid() async {
        _ = await eventually { signalling.lines.contains("call.state") }
    }
}

@MainActor
private extension CallEngine {
    /// A video call that connects through one network. The usual pace: the second look comes only after a second.
    func startConnected(_ rig: Rig) async throws -> String {
        try await start(ada, video: true)
        let id = await rig.call()?.id ?? ""
        rig.media[0].path = MediaPath(local: "host", remote: "host", transport: "udp", direct: true)
        await rig.frame("call.accept", id)
        await rig.sdp(id, "answer")
        rig.media[0].onState?(.connected)
        return id
    }
}

@MainActor
final class CallEngineTests: XCTestCase {
    func testOutgoingCall() async throws {
        let rig = try Rig()
        try await rig.engine.start(ada, video: false)
        var call = await rig.call()
        let id = try XCTUnwrap(call?.id)
        XCTAssertEqual(call?.state, .dialing)
        XCTAssertEqual(rig.signalling.lines, ["call.invite"])

        await rig.frame("call.ringing", id)
        call = await rig.call()
        XCTAssertEqual(call?.state, .ringing)

        await rig.ice(id, "early")
        await rig.frame("call.accept", id)
        XCTAssertEqual(rig.signalling.lines.last, "call.sdp offer")
        await rig.sdp(id, "answer")
        await rig.ice(id, "late")
        XCTAssertEqual(rig.media[0].log, ["start", "offer", "apply", "ice early", "ice late"])

        rig.media[0].onState?(.connected)
        call = await rig.call()
        guard case .connected? = call?.state else { return XCTFail("not connected") }

        await rig.engine.end()
        let told = await eventually { rig.signalling.lines.contains("call.end hangup") }
        XCTAssertTrue(told)
        let history = await rig.history()
        XCTAssertEqual(history.map(\.id), [id])
        XCTAssertEqual(history.first?.missed, false)
        XCTAssertEqual(rig.system.log, ["outgoing", "connected", "ended hangup"])
        try await Task.sleep(for: .milliseconds(100))
        let after = await rig.call()
        XCTAssertNil(after)
    }

    func testIncomingCall() async throws {
        let rig = try Rig()
        await rig.invite("c1", video: true)
        var call = await rig.call()
        XCTAssertEqual(call?.state, .ringing)
        XCTAssertEqual(rig.signalling.lines, ["call.ringing"])
        XCTAssertEqual(rig.system.log, ["incoming"])

        await rig.ice("c1", "early")
        await rig.engine.answer()
        XCTAssertEqual(rig.signalling.lines.last, "call.accept")
        await rig.sdp("c1", "offer")
        XCTAssertEqual(rig.signalling.lines.last, "call.sdp answer")
        XCTAssertEqual(rig.media[0].log, ["start", "answer", "ice early"])

        rig.media[0].onCandidate?(IceCandidate(candidate: "mine", sdpMid: "0", sdpMLineIndex: 0))
        let sent = await eventually { rig.signalling.lines.last == "call.ice" }
        XCTAssertTrue(sent)
        call = await rig.call()
        XCTAssertEqual(call?.state, .connecting)
    }

    func testAPushThenTheInviteRingsOnce() async throws {
        let rig = try Rig()
        let push = Task { await rig.engine.pushed(id: "c1", from: ada, video: false) }
        let ringing = await eventually { rig.system.log.contains("incoming") }
        XCTAssertTrue(ringing)
        await rig.invite("c1")
        await rig.invite("c1")
        await push.value
        let call = await rig.call()
        XCTAssertEqual(call?.state, .ringing)
        XCTAssertEqual(rig.signalling.lines, ["call.ringing"])
    }

    func testAPushForACallThatIsOver() async throws {
        let rig = try Rig()
        await rig.engine.pushed(id: "c1", from: ada, video: false)
        XCTAssertEqual(rig.system.log, ["incoming", "ended cancelled"])
        let history = await rig.history()
        XCTAssertEqual(history.first?.missed, true)
    }

    func testBusy() async throws {
        let rig = try Rig()
        await rig.invite("c1")
        await rig.invite("c2", from: ben)
        let told = await eventually { rig.signalling.lines.last == "call.end busy" }
        XCTAssertTrue(told)
        XCTAssertEqual(rig.signalling.sent.value.last?.callId, "c2")
        let call = await rig.call()
        XCTAssertEqual(call?.id, "c1")
        // turned away, but not forgotten.
        let history = await rig.history()
        XCTAssertEqual(history.map(\.id), ["c2"])
        XCTAssertEqual(history.first?.missed, true)

        let other = try Rig()
        other.system.isOnOtherCall = true
        await other.invite("c3")
        _ = await eventually { !other.signalling.lines.isEmpty }
        XCTAssertEqual(other.signalling.lines, ["call.end busy"])
        let none = await other.call()
        XCTAssertNil(none)
    }

    func testDeclinedIsNotMissed() async throws {
        let rig = try Rig()
        await rig.invite("c1")
        await rig.engine.end()
        let told = await eventually { rig.signalling.lines.contains("call.end declined") }
        XCTAssertTrue(told)
        let history = await rig.history()
        XCTAssertEqual(history.first?.missed, false)
    }

    func testCancelledIsMissedAndNothingIsSentBack() async throws {
        let rig = try Rig()
        await rig.invite("c1")
        await rig.frame("call.end", "c1") { $0.reason = "cancelled" }
        let history = await rig.history()
        XCTAssertEqual(history.first?.missed, true)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rig.signalling.lines, ["call.ringing"])
        // The same id again is stale.
        await rig.invite("c1")
        XCTAssertEqual(rig.signalling.lines, ["call.ringing"])
    }

    func testAnsweredElsewhereLeavesNoRecordHere() async throws {
        let rig = try Rig()
        await rig.invite("c1")
        await rig.frame("call.end", "c1") { $0.reason = "answered_elsewhere" }
        let history = await rig.history()
        XCTAssertTrue(history.isEmpty)
    }

    func testNoAnswer() async throws {
        let rig = try Rig()
        try await rig.engine.start(ada, video: false)
        let id = await rig.call()?.id ?? ""
        await rig.frame("call.end", id) { $0.reason = "no_answer" }
        let call = await rig.call()
        XCTAssertEqual(call?.state, .ended(reason: "no_answer"))
        XCTAssertEqual(rig.media[0].log.last, "close")
    }

    func testCallingSomeoneWithoutBubble() async throws {
        let rig = try Rig()
        rig.signalling.refusal.update { $0 = .notRegistered }
        do {
            try await rig.engine.start(zed, video: false)
            XCTFail("called a number without Bubble")
        } catch {
            XCTAssertEqual(error as? BubbleError, .notRegistered)
        }
        let call = await rig.call()
        XCTAssertEqual(call?.state, .ended(reason: "failed"))
    }

    /// §5.5: the lower number's call wins and no missed call comes of it.
    func testGlareTheLowerNumbersCallWins() async throws {
        // Mine (…0100) is lower than Ada's (…0101): theirs is answered busy.
        let winner = try Rig()
        try await winner.engine.start(ada, video: false)
        await winner.invite("theirs")
        _ = await eventually { winner.signalling.lines.count > 1 }
        XCTAssertEqual(winner.signalling.lines, ["call.invite", "call.end busy"])
        XCTAssertEqual(winner.signalling.sent.value.last?.callId, "theirs")
        let mine = await winner.call()
        XCTAssertEqual(mine?.direction, .outgoing)
        let kept = await winner.history()
        XCTAssertEqual(kept.map(\.id), [mine?.id], "the call that goes on, and theirs is not missed")

        // A lower number calls while I call it: mine is dropped without a word and theirs answered.
        let low = PhoneNumber(e164: "+14155550001")!
        let loser = try Rig()
        try await loser.engine.start(low, video: false)
        await loser.invite("theirs", from: low)
        let told = await eventually { loser.signalling.lines.contains("call.accept") }
        XCTAssertTrue(told)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(loser.signalling.lines.contains { $0.hasPrefix("call.end") })
        let call = await loser.call()
        XCTAssertEqual(call?.id, "theirs")
        XCTAssertEqual(call?.state, .connecting)
        let history = await loser.history()
        XCTAssertEqual(history.map(\.id), ["theirs"], "mine was dropped without a trace")
        XCTAssertEqual(history.first?.missed, false)
    }

    func testACallMissedStopsTheRinging() async throws {
        let rig = try Rig()
        await rig.invite("c1")
        await rig.frame("call.missed", "c1")
        let call = await rig.call()
        XCTAssertEqual(call?.state, .ended(reason: "cancelled"))
        let history = await rig.history()
        XCTAssertEqual(history.first?.missed, true)
    }

    func testRingingOutStops() async throws {
        let rig = try Rig(ringing: .milliseconds(100))
        try await rig.engine.start(ada, video: false)
        let stopped = await eventually { rig.signalling.lines.contains("call.end cancelled") }
        XCTAssertTrue(stopped)
        XCTAssertTrue(rig.system.log.contains("ended no_answer"))
    }

    /// the server sends `call.end` again after a reconnect.
    func testARepeatedEndChangesNothing() async throws {
        let rig = try Rig()
        let id = try await rig.connectedOutgoing()
        await rig.frame("call.end", id) { $0.reason = "hangup" }
        let sent = rig.signalling.lines.count
        await rig.frame("call.end", id) { $0.reason = "hangup" }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rig.signalling.lines.count, sent)
        let history = await rig.history()
        XCTAssertEqual(history.count, 1)
    }

    func testAnOfferIsRepeatedUntilAnswered() async throws {
        let rig = try Rig(offerRepeat: .milliseconds(50))
        try await rig.engine.start(ada, video: false)
        let id = await rig.call()?.id ?? ""
        await rig.frame("call.accept", id)
        let repeated = await eventually { rig.signalling.lines.filter { $0 == "call.sdp offer" }.count >= 3 }
        XCTAssertTrue(repeated)
        XCTAssertTrue(rig.media[0].log.contains("restart"))
        await rig.sdp(id, "answer")
        try await Task.sleep(for: .milliseconds(20))
        let count = rig.signalling.lines.count
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(rig.signalling.lines.count, count)
    }

    func testAnAcceptedCallWithoutMediaFails() async throws {
        let rig = try Rig(connect: .milliseconds(150))
        await rig.invite("c1")
        await rig.engine.answer()
        let failed = await eventually { rig.signalling.lines.contains("call.end failed") }
        XCTAssertTrue(failed)
    }

    /// an offer that cannot be sent must not end a call whose media works.
    func testAWorkingCallSurvivesAnAwaySocket() async throws {
        let rig = try Rig()
        _ = try await rig.connectedOutgoing()
        rig.signalling.offline.update { $0 = true }
        await rig.engine.setVideo(true)
        // Longer than every countdown in the rig.
        try await Task.sleep(for: .milliseconds(600))
        var call = await rig.call()
        guard case .connected? = call?.state else { return XCTFail("the call was dropped") }
        let offers = rig.signalling.lines.filter { $0 == "call.sdp offer" }.count

        rig.signalling.offline.update { $0 = false }
        await rig.engine.handle(Frame("ready"))
        XCTAssertEqual(rig.signalling.lines.filter { $0 == "call.sdp offer" }.count, offers + 1)
        XCTAssertTrue(rig.signalling.lines.contains("call.state"))
        call = await rig.call()
        guard case .connected? = call?.state else { return XCTFail("the call was dropped") }
    }

    /// Focus or Do Not Disturb speaks for this phone only.
    func testARefusedRingSendsNothing() async throws {
        let rig = try Rig()
        rig.system.refuses = true
        await rig.invite("c1")
        await rig.invite("c1")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(rig.signalling.lines.isEmpty)
        XCTAssertEqual(rig.system.log, ["incoming", "ended refused"])
        let history = await rig.history()
        XCTAssertTrue(history.isEmpty)

        // The same when a push was refused before the engine saw it.
        let pushed = try Rig()
        pushed.engine.refused("c2")
        await pushed.engine.pushed(id: "c2", from: ada, video: false)
        XCTAssertTrue(pushed.signalling.lines.isEmpty)
        let call = await pushed.call()
        XCTAssertNil(call)
    }

    func testTheOtherSidesMuteIsKept() async throws {
        let rig = try Rig()
        let id = try await rig.connectedOutgoing()
        await rig.frame("call.state", id) {
            $0.video = false
            $0.muted = true
        }
        let call = await rig.call()
        XCTAssertEqual(call?.remoteMuted, true)
    }

    func testCameraOnRenegotiatesAndTheCalleeGivesWay() async throws {
        let rig = try Rig()
        await rig.connectedIncoming()
        await rig.engine.setVideo(true)
        XCTAssertEqual(rig.signalling.lines.suffix(2), ["call.state", "call.sdp offer"])
        // Their offer crosses ours: answer it, then offer again.
        await rig.sdp("c1", "offer")
        XCTAssertEqual(rig.signalling.lines.suffix(2), ["call.sdp answer", "call.sdp offer"])
    }

    func testACallWithoutAPictureAnsweredWithOne() async throws {
        let rig = try Rig()
        await rig.invite("c1", video: false)
        await rig.engine.setVideo(true)
        await rig.engine.answer()
        rig.media[0].pictureLeftOut = true
        await rig.sdp("c1", "offer")
        XCTAssertEqual(rig.signalling.lines.suffix(2), ["call.sdp answer", "call.sdp offer"], "their offer had no place for my picture")
        await rig.sdp("c1", "answer")
        await rig.sdp("c1", "offer")
        XCTAssertEqual(rig.signalling.lines.last, "call.sdp answer", "once is enough")
    }

    func testTheCallerKeepsItsOfferWhenTheyCross() async throws {
        let rig = try Rig()
        let id = try await rig.connectedOutgoing()
        await rig.engine.setVideo(true)
        let before = rig.signalling.lines.count
        await rig.sdp(id, "offer")
        XCTAssertEqual(rig.signalling.lines.count, before)
    }

    func testALostConnectionRestartsIceThenFails() async throws {
        let rig = try Rig()
        _ = try await rig.connectedOutgoing()
        rig.media[0].onState?(.failed)
        let restarted = await eventually { rig.media[0].log.contains("restart") }
        XCTAssertTrue(restarted)
        let failed = await eventually { rig.signalling.lines.contains("call.end failed") }
        XCTAssertTrue(failed)
    }

    func testARestartThatWorksKeepsTheCall() async throws {
        let rig = try Rig()
        _ = try await rig.connectedOutgoing()
        rig.media[0].onState?(.disconnected)
        let restarted = await eventually { rig.media[0].log.contains("restart") }
        XCTAssertTrue(restarted)
        rig.media[0].onState?(.connected)
        try await Task.sleep(for: .milliseconds(500))
        let call = await rig.call()
        guard case .connected? = call?.state else { return XCTFail("the call was dropped") }
    }

    func testHoldIsToldToTheOtherSide() async throws {
        let rig = try Rig()
        _ = try await rig.connectedOutgoing()
        rig.engine.performHold(await rig.call()?.id ?? "", held: true)
        let told = await eventually { rig.signalling.sent.value.last?.muted == true }
        XCTAssertTrue(told)
        let call = await rig.call()
        XCTAssertEqual(call?.onHold, true)
    }

    // MARK: Either way, any time

    /// Everything the camera and the speaker do, seen from both sides.
    func testTheCameraBringsTheSpeakerAndTakesItAway() async throws {
        let rig = try Rig()
        let id = try await rig.connectedOutgoing()
        await rig.engine.setVideo(true)
        var call = await rig.call()
        XCTAssertEqual(call?.speaker, true)
        await rig.engine.setVideo(false)
        call = await rig.call()
        XCTAssertEqual(call?.speaker, false)
        XCTAssertEqual(call?.videoOn, false)

        // Not while theirs is still to be seen.
        await rig.engine.setVideo(true)
        await rig.frame("call.state", id) { $0.video = true }
        await rig.engine.setVideo(false)
        call = await rig.call()
        XCTAssertEqual(call?.speaker, true)
        await rig.frame("call.state", id) { $0.video = false }
        call = await rig.call()
        XCTAssertEqual(call?.speaker, false)

        // Chosen by hand it stays.
        await rig.engine.setSpeaker(true)
        await rig.engine.setVideo(true)
        await rig.engine.setVideo(false)
        call = await rig.call()
        XCTAssertEqual(call?.speaker, true)
    }

    func testAHeadsetKeepsTheSound() async throws {
        let rig = try Rig(headset: true)
        try await rig.engine.start(ada, video: true)
        var call = await rig.call()
        XCTAssertEqual(call?.speaker, false)
        XCTAssertEqual(rig.media[0].speaker, [false])
        await rig.engine.setVideo(false)
        await rig.engine.setVideo(true)
        call = await rig.call()
        XCTAssertEqual(call?.speaker, false)
    }

    func testOnlyOneCameraIsANormalCall() async throws {
        let rig = try Rig()
        let id = try await rig.connectedOutgoing()
        await rig.frame("call.state", id) { $0.video = true }
        var call = await rig.call()
        XCTAssertEqual(call?.remoteVideoOn, true)
        XCTAssertEqual(call?.videoOn, false)
        XCTAssertEqual(call?.showsVideo, true)
        XCTAssertEqual(rig.media[0].limits.last, 0, "we send nothing")
        await rig.engine.setVideo(true)
        await rig.frame("call.state", id) { $0.video = false }
        call = await rig.call()
        XCTAssertEqual(call?.showsVideo, true)
        XCTAssertEqual(rig.media[0].limits.last, 540, "ours starts carefully")
        await rig.engine.setVideo(false)
        call = await rig.call()
        XCTAssertEqual(call?.showsVideo, false)
        XCTAssertEqual(rig.media[0].limits.last, 0)
    }

    // MARK: Blocked

    func testABlockedCallerHearsAndLeavesNothing() async throws {
        let rig = try Rig()
        let files = FileStore(keep: temporaryDirectory(), cache: temporaryDirectory())
        try await LocalBlocks(store: rig.store, transport: RecordingTransport(), files: files, me: { me }, keepDays: { 90 }, autoSync: false).block([ada])
        for video in [false, true] { await rig.invite("c\(video)", video: video) }
        // A server that does not know of the block yet sends a push, and the system has shown it already.
        await rig.engine.pushed(id: "c3", from: ada, video: false)
        XCTAssertEqual(rig.system.log, ["ended cancelled"], "nothing rings, and what a push has shown goes away")
        XCTAssertEqual(rig.signalling.lines, [], "nothing is said")
        let call = await rig.call(), history = await rig.history()
        XCTAssertNil(call)
        XCTAssertEqual(history, [])

        await rig.invite("c4", from: ben)
        XCTAssertEqual(rig.system.log.last, "incoming", "others get through")
    }

    // MARK: Hanging up

    func testHangingUpIsSaidUntilTheServerHasIt() async throws {
        let rig = try Rig()
        _ = try await rig.connectedOutgoing()
        rig.signalling.unanswered.update { $0 = 3 }
        await rig.engine.end()
        func ends() -> Int { rig.signalling.lines.filter { $0 == "call.end hangup" }.count }
        let heard = await eventually { ends() == 4 }
        XCTAssertTrue(heard, "\(ends())")
        XCTAssertEqual(rig.system.finishing, 1, "the app stays awake for it")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(ends(), 4, "and then no more")
        let call = await rig.call()
        XCTAssertNil(call, "the screen does not wait for that")
    }

    func testHangingUpWithoutAConnectionDoesNotGoOnForEver() async throws {
        let rig = try Rig()
        await rig.invite("c1")
        rig.signalling.offline.update { $0 = true }
        await rig.engine.end()
        func ends() -> Int { rig.signalling.lines.filter { $0 == "call.end declined" }.count }
        let again = await eventually { ends() > 2 }
        XCTAssertTrue(again)
        try await Task.sleep(for: .milliseconds(600))
        let count = ends()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(ends(), count, "it gives up")
    }

    // MARK: History

    func testACallIsInTheLogFromItsStart() async throws {
        let rig = try Rig()
        try await rig.engine.start(ada, video: true)
        var log = await rig.history()
        XCTAssertEqual(log.map(\.number), [ada])
        XCTAssertEqual(log.first?.isOpen, true)
        XCTAssertEqual(log.first?.direction, .outgoing)
        let id = log[0].id
        await rig.frame("call.accept", id)
        await rig.sdp(id, "answer")
        rig.media[0].onState?(.connected)
        await rig.engine.end()
        log = await rig.history()
        XCTAssertEqual(log.map(\.id), [id], "the same entry, finished")
        XCTAssertNil(log[0].isOpen)
        XCTAssertFalse(log[0].missed)
    }

    func testAnOutgoingCallThatNobodyAnswersIsInTheLog() async throws {
        let rig = try Rig(ringing: .milliseconds(50))
        try await rig.engine.start(ada, video: false)
        let over = await eventually { rig.system.log.last == "ended no_answer" }
        XCTAssertTrue(over)
        let log = await rig.history()
        XCTAssertEqual(log.map(\.number), [ada])
        XCTAssertEqual(log[0].duration, 0)
        XCTAssertNil(log[0].isOpen)
        XCTAssertFalse(log[0].missed, "only who is called misses one")
        XCTAssertEqual(log.lastCalled, ada)
    }

    func testAnIncomingCallIsInTheLogWhenItIsAnswered() async throws {
        let rig = try Rig()
        await rig.invite("c1")
        var log = await rig.history()
        XCTAssertTrue(log.isEmpty, "it may still be missed, or answered elsewhere")
        await rig.engine.answer()
        log = await rig.history()
        XCTAssertEqual(log.map(\.isOpen), [true])
        await rig.frame("call.end", "c1") { $0.reason = "answered_elsewhere" }
        log = await rig.history()
        XCTAssertTrue(log.isEmpty, "the other device has it")
    }

    func testACallThatDiedWithTheAppIsFinishedAtTheNextStart() async throws {
        let store = try LocalStore(path: nil)
        let cut = CallLogEntry(id: "cut", number: ada, video: true, direction: .outgoing, date: .now.addingTimeInterval(-60), duration: 40, isOpen: true)
        try store.record(cut)
        try store.record(CallLogEntry(id: "newer", number: ben, direction: .incoming, missed: true))
        let engine = CallEngine(store: store, signalling: FakeSignalling(), me: { me }, makeMedia: { FakeMedia() })
        let log = await first(engine.log()) ?? []
        XCTAssertEqual(log.map(\.id), ["newer", "cut"])
        XCTAssertNil(log[1].isOpen)
        XCTAssertEqual(log[1].duration, 40, "as far as it is known")
        XCTAssertTrue(Problems.shared.list.contains { $0.what == "The app ended during a call" }, "the diagnostics say so")
        XCTAssertEqual(log.lastCalled, ada, "not who called me last")
    }

    // MARK: The camera

    func testTheCallGoesOnWhenACameraDoesNotStart() async throws {
        let rig = try Rig()
        _ = try await rig.connectedOutgoing()
        var said: String?
        rig.engine.onError = { said = $0.localizedDescription }
        await rig.engine.setVideo(true)
        await rig.engine.flipCamera()
        var call = await rig.call()
        XCTAssertEqual(call?.frontCamera, false)
        rig.media[0].onCamera?(true)
        call = await rig.call()
        XCTAssertEqual(call?.frontCamera, true, "the old one is back, and the screen knows")
        XCTAssertNil(said)
        rig.media[0].onCamera?(nil)
        let off = await eventually { rig.signalling.sent.value.last { $0.t == "call.state" }?.video == false }
        XCTAssertTrue(off)
        XCTAssertNotNil(said)
        call = await rig.call()
        XCTAssertEqual(call?.videoOn, false)
        guard case .connected? = call?.state else { return XCTFail("the call was dropped") }
    }

    // MARK: Quality

    func testAtHomeThePictureIsGoodFromTheFirstLook() async throws {
        let rig = try Rig()
        let id = try await rig.engine.startConnected(rig)
        let good = await eventually { rig.media[0].limits.last == 720 && rig.media[0].expected == [1500, 3000] }
        XCTAssertTrue(good, "\(rig.media[0].limits)")
        XCTAssertFalse(id.isEmpty)
    }

    func testAnEstimateThatIsStuckAtHomeIsSetAgain() async throws {
        let rig = try Rig(measure: .milliseconds(20))
        _ = try await rig.connectedOutgoing()
        rig.media[0].estimate = 348
        rig.media[0].path = MediaPath(local: "host", remote: "host", transport: "udp", direct: true)
        func set() -> Int { rig.media[0].expected.filter { $0 == 3000 }.count }
        // Long after the first looks there was only sound.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(set(), 1, "without a picture once is enough")
        await rig.engine.setVideo(true)
        let again = await eventually { set() == 7 }
        XCTAssertTrue(again, "\(set())")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(set(), 7, "not for ever")

        await rig.engine.setVideo(false)
        await rig.engine.setVideo(true)
        let next = await eventually { set() > 7 }
        XCTAssertTrue(next, "the camera went on once more")
        rig.media[0].estimate = 3000
        try await Task.sleep(for: .milliseconds(60))
        let count = set()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(set(), count, "it has helped")
    }

    func testAnEstimateBetween720And1080IsSetAgainWhenBothCanDo1080() async throws {
        let rig = try Rig(measure: .milliseconds(20))
        let id = try await rig.connectedOutgoing()
        rig.media[0].estimate = 1934
        rig.media[0].path = MediaPath(local: "host", remote: "host", transport: "udp", direct: true)
        func set() -> Int { rig.media[0].expected.filter { $0 == 3000 }.count }
        await rig.frame("call.state", id) { $0.maxHeight = 720 }
        await rig.engine.setVideo(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(set(), 1, "they want no more than 720p")
        XCTAssertEqual(rig.media[0].limits.last, 720)

        await rig.frame("call.state", id) { $0.maxHeight = 1080 }
        let again = await eventually { set() > 1 }
        XCTAssertTrue(again)
        rig.media[0].estimate = 3000
        let climbed = await eventually { rig.media[0].limits.last == 1080 }
        XCTAssertTrue(climbed)
    }

    func testVideoClimbsAndTheScreenIsTold() async throws {
        let rig = try Rig(measure: .milliseconds(5))
        let id = try await rig.connectedOutgoing()
        await rig.frame("call.state", id) { $0.maxHeight = 1080 }
        await rig.engine.setVideo(true)
        let climbed = await eventually { rig.media[0].limits.last == 1080 }
        XCTAssertTrue(climbed)
        let call = await rig.call()
        XCTAssertEqual(call?.quality?.level, .good)
        XCTAssertEqual(call?.quality?.network, .wifi)
        XCTAssertEqual(call?.quality?.sending?.codec, "H265")
        XCTAssertNil(call?.quality?.receiving, "their camera is off")
        XCTAssertGreaterThan(call?.quality?.bytes ?? 0, 0)
    }

    func testABadNetworkPausesTheVideoAndKeepsTheCall() async throws {
        let rig = try Rig(measure: .milliseconds(5))
        _ = try await rig.connectedOutgoing()
        await rig.engine.setVideo(true)
        rig.media[0].loss = 0.4
        let paused = await eventually { rig.media[0].limits.last == 0 }
        XCTAssertTrue(paused)
        var call = await rig.call()
        XCTAssertEqual(call?.videoPaused, true)
        XCTAssertEqual(call?.videoOn, true, "the camera is still on")
        func said() -> [Bool] { rig.signalling.sent.value.filter { $0.t == "call.state" }.map { $0.videoPaused == true } }
        let told = await eventually { said().last == true }
        XCTAssertTrue(told)
        guard case .connected? = call?.state else { return XCTFail("the call was dropped") }
        rig.media[0].loss = 0
        let back = await eventually { rig.media[0].limits.last ?? 0 > 0 }
        XCTAssertTrue(back)
        call = await rig.call()
        XCTAssertEqual(call?.videoPaused, false)
        let takenBack = await eventually { said().last == false }
        XCTAssertTrue(takenBack)
        XCTAssertEqual(said().filter { $0 }.count, 1, "said once")
    }

    func testBothSidesSayWhatTheyCanAfford() async throws {
        let rig = try Rig(measure: .milliseconds(5))
        let id = try await rig.connectedOutgoing()
        XCTAssertEqual(rig.signalling.sent.value.last { $0.t == "call.state" }?.maxHeight, 1080)
        XCTAssertEqual(rig.signalling.sent.value.last { $0.t == "call.state" }?.quality, "auto")

        await rig.engine.setVideo(true)
        _ = await eventually { rig.media[0].limits.last == 720 }
        await rig.frame("call.state", id) {
            $0.video = true
            $0.quality = "saver"
            $0.maxHeight = 360
        }
        XCTAssertEqual(rig.media[0].limits.last, 360, "at once")

        await rig.engine.setQuality(.saver)
        var said = rig.signalling.sent.value.last { $0.t == "call.state" }
        XCTAssertEqual(said?.quality, "saver")
        XCTAssertEqual(said?.maxHeight, 360)

        // Out of the house: nobody has to touch anything.
        await rig.engine.setQuality(.auto)
        rig.signalling.connectedWith.update { $0 = NetworkState(kind: .cellular, isExpensive: true) }
        let told = await eventually { rig.signalling.sent.value.last { $0.t == "call.state" }?.maxHeight == 720 }
        XCTAssertTrue(told)
        said = rig.signalling.sent.value.last { $0.t == "call.state" }
        XCTAssertEqual(said?.video, true)
    }

    func testAnOlderBuildGets720() async throws {
        let rig = try Rig(measure: .milliseconds(5))
        let id = try await rig.connectedOutgoing()
        await rig.frame("call.state", id) { $0.video = true }
        await rig.engine.setVideo(true)
        let climbed = await eventually { rig.media[0].limits.last == 720 }
        XCTAssertTrue(climbed)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(rig.media[0].limits.max(), 720)
        await rig.frame("call.state", id) {
            $0.video = true
            $0.quality = "something new"
        }
        XCTAssertEqual(rig.media[0].limits.last, 720, "a word from the future changes nothing")
        // The setting alone says enough.
        await rig.frame("call.state", id) {
            $0.video = true
            $0.quality = "saver"
        }
        XCTAssertEqual(rig.media[0].limits.last, 360)
    }

    func testAPictureThatCannotBeDecodedGoesOnWithoutHEVC() async throws {
        let rig = try Rig(measure: .milliseconds(5))
        _ = try await rig.connectedOutgoing()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(rig.media[0].hevc, "not without a reason")
        let offers = rig.signalling.lines.filter { $0 == "call.sdp offer" }.count
        rig.media[0].badHEVC = true
        let dropped = await eventually { rig.signalling.lines.filter { $0 == "call.sdp offer" }.count == offers + 1 }
        XCTAssertTrue(dropped)
        XCTAssertFalse(rig.media[0].hevc)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(rig.signalling.lines.filter { $0 == "call.sdp offer" }.count, offers + 1, "once is enough")
    }

    func testASlow1080GoesBackTo720() async throws {
        let rig = try Rig(measure: .milliseconds(5))
        let id = try await rig.connectedOutgoing()
        rig.media[0].fullSpeed = 13
        await rig.frame("call.state", id) { $0.maxHeight = 1080 }
        await rig.engine.setVideo(true)
        let back = await eventually { rig.media[0].limits.contains(1080) && rig.media[0].limits.last == 720 }
        XCTAssertTrue(back)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(rig.media[0].limits.filter { $0 == 1080 }.count, 1, "and does not try again")
    }

    func testTheirPausedPictureIsSaid() async throws {
        let rig = try Rig(measure: .milliseconds(5))
        let id = try await rig.connectedOutgoing()
        await rig.frame("call.state", id) { $0.video = true }
        rig.media[0].frames = 0
        var paused = false
        for _ in 0..<300 where !paused {
            try await Task.sleep(for: .milliseconds(5))
            paused = await rig.call()?.remoteVideoPaused == true
        }
        XCTAssertTrue(paused)
        await rig.frame("call.state", id) { $0.video = false }
        let call = await rig.call()
        XCTAssertEqual(call?.remoteVideoPaused, false)
    }

    func testDirectlyThroughOneNetworkTheSoundIsQuickUntilItGetsLost() async throws {
        let rig = try Rig(measure: .milliseconds(5))
        _ = try await rig.connectedOutgoing()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(rig.media[0].log.contains("quick"), "not outside")
        let offers = rig.signalling.lines.filter { $0 == "call.sdp offer" }.count
        rig.media[0].path = MediaPath(local: "host", remote: "host", transport: "udp", direct: true)
        let quick = await eventually { rig.media[0].log.contains("quick") && rig.signalling.lines.filter { $0 == "call.sdp offer" }.count == offers + 1 }
        XCTAssertTrue(quick, "and it is said")
        XCTAssertEqual(rig.media[0].first, [true])
        let call = await rig.call()
        XCTAssertEqual(call?.quality?.delay?.path, "host to host over udp, direct")
        XCTAssertEqual(call?.quality?.delay?.most, 8)
        rig.media[0].soundLost = 10
        let usual = await eventually { rig.media[0].log.contains("usual") }
        XCTAssertTrue(usual)
        rig.media[0].path = MediaPath(local: "relay", remote: "host", transport: "udp", direct: false)
        let last = await eventually { rig.media[0].first == [true, false] }
        XCTAssertTrue(last)
    }

    func testTheyPauseTheirPictureAndSaySo() async throws {
        let rig = try Rig(measure: .milliseconds(20))
        let id = try await rig.connectedOutgoing()
        await rig.frame("call.state", id) {
            $0.video = true
            $0.videoPaused = true
        }
        var call = await rig.call()
        XCTAssertEqual(call?.remoteVideoPaused, true, "at once, without waiting for frames that do not come")
        await rig.frame("call.state", id) { $0.video = true }
        var shown = false
        for _ in 0..<200 where !shown {
            try await Task.sleep(for: .milliseconds(5))
            shown = await rig.call()?.remoteVideoPaused == false
        }
        XCTAssertTrue(shown)
        await rig.frame("call.state", id) {
            $0.video = false
            $0.videoPaused = true
        }
        call = await rig.call()
        XCTAssertEqual(call?.remoteVideoPaused, false, "a camera that is off is not paused")
    }
}
