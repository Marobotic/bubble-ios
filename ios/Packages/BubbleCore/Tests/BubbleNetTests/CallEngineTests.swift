import BubbleCore
import XCTest
@testable import BubbleNet

private final class FakeSignalling: CallSignalling, @unchecked Sendable {
    let sent = Live<[Frame]>([])
    let refusal = Live<BubbleError?>(nil)
    /// The socket is away: nothing goes out.
    let offline = Live(false)

    func send(_ frame: Frame) async throws {
        if offline.value { throw BubbleError.offline }
        sent.update { $0.append(frame) }
    }

    func request(_ frame: Frame) async throws -> Frame {
        sent.update { $0.append(frame) }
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
    func setSpeaker(_ on: Bool) {}
    func flipCamera() {}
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

    init(offerRepeat: Duration = .seconds(6), connect: Duration = .seconds(30), ringing: Duration = .seconds(60)) throws {
        store = try LocalStore(path: nil)
        var timing = CallEngine.Timing()
        timing.offerRepeat = offerRepeat
        timing.connect = connect
        timing.ringing = ringing
        timing.disconnected = .zero
        timing.recovery = .milliseconds(300)
        timing.invite = .milliseconds(100)
        timing.linger = .milliseconds(20)
        engine = CallEngine(store: store, signalling: signalling, me: { me }, makeMedia: { [unowned self] in
            let new = FakeMedia()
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
        XCTAssertEqual(rig.signalling.sent.value.last?.callId, "c2")
        XCTAssertEqual(rig.signalling.lines.last, "call.end busy")
        let call = await rig.call()
        XCTAssertEqual(call?.id, "c1")
        // Finding 10: turned away, but not forgotten.
        let history = await rig.history()
        XCTAssertEqual(history.map(\.id), ["c2"])
        XCTAssertEqual(history.first?.missed, true)

        let other = try Rig()
        other.system.isOnOtherCall = true
        await other.invite("c3")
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

    /// Finding 4, §5.5: the lower number's call wins and no missed call comes of it.
    func testGlareTheLowerNumbersCallWins() async throws {
        // Mine (…0100) is lower than Ada's (…0101): theirs is answered busy.
        let winner = try Rig()
        try await winner.engine.start(ada, video: false)
        await winner.invite("theirs")
        XCTAssertEqual(winner.signalling.lines, ["call.invite", "call.end busy"])
        XCTAssertEqual(winner.signalling.sent.value.last?.callId, "theirs")
        let mine = await winner.call()
        XCTAssertEqual(mine?.direction, .outgoing)
        let kept = await winner.history()
        XCTAssertTrue(kept.isEmpty)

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
        XCTAssertTrue(history.isEmpty)
    }

    /// Finding 1.
    func testACallMissedStopsTheRinging() async throws {
        let rig = try Rig()
        await rig.invite("c1")
        await rig.frame("call.missed", "c1")
        let call = await rig.call()
        XCTAssertEqual(call?.state, .ended(reason: "cancelled"))
        let history = await rig.history()
        XCTAssertEqual(history.first?.missed, true)
    }

    /// Finding 1.
    func testRingingOutStops() async throws {
        let rig = try Rig(ringing: .milliseconds(100))
        try await rig.engine.start(ada, video: false)
        let stopped = await eventually { rig.signalling.lines.contains("call.end cancelled") }
        XCTAssertTrue(stopped)
        XCTAssertTrue(rig.system.log.contains("ended no_answer"))
    }

    /// Finding 1: the server sends `call.end` again after a reconnect.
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

    /// Finding 2.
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

    /// Finding 2.
    func testAnAcceptedCallWithoutMediaFails() async throws {
        let rig = try Rig(connect: .milliseconds(150))
        await rig.invite("c1")
        await rig.engine.answer()
        let failed = await eventually { rig.signalling.lines.contains("call.end failed") }
        XCTAssertTrue(failed)
    }

    /// Finding 3: an offer that cannot be sent must not end a call whose media works.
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

    /// Finding 5: Focus or Do Not Disturb speaks for this phone only.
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

    /// Finding 11.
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
}
