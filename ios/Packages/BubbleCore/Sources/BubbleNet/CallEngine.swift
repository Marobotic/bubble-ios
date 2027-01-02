import BubbleCore
import Foundation

// Bubble calls, CONTRACT.md §5.4 and §5.5, for both roles. No WebRTC or CallKit in here: they sit
// behind `CallMedia` and `CallSystem`, so the whole state machine runs in package tests.

/// The server, as a call needs it.
public protocol CallSignalling: Sendable {
    func send(_ frame: Frame) async throws
    /// A frame whose `err` matters.
    func request(_ frame: Frame) async throws -> Frame
    func iceServers() async throws -> IceServers
    /// Keeps the socket up for a call and waits for it; false if there is no connection.
    func connectForCall() async -> Bool
    func callFinished() async
    /// What the phone is connected with now.
    var network: NetworkState { get }
}

extension BubbleClient: CallSignalling {
    public func send(_ frame: Frame) async throws { try await signal(frame) }

    public func connectForCall() async -> Bool {
        await setCallActive(true)
        return await waitUntilConnected()
    }

    public func callFinished() async { await setCallActive(false) }
}

public enum MediaState: Sendable { case connected, disconnected, failed }

/// One peer connection (WebRTC in the app).
@MainActor
public protocol CallMedia: AnyObject {
    var onCandidate: ((IceCandidate) -> Void)? { get set }
    var onState: ((MediaState) -> Void)? { get set }
    /// After every change of the camera: whether the front one runs now. Nil when none could be had.
    var onCamera: ((_ front: Bool?) -> Void)? { get set }
    /// Asks for the microphone (and camera) and sets up the tracks.
    func start(ice: IceServers, video: Bool) async throws
    /// Our offer, already set as the local description. `restart` starts ICE over.
    func offer(restart: Bool) async throws -> String
    /// Takes their offer and gives our answer, dropping an offer of our own that crossed it.
    func answer(to offer: String) async throws -> String
    func apply(answer: String) async throws
    func add(_ candidate: IceCandidate)
    func setMuted(_ muted: Bool)
    func setVideo(_ on: Bool)
    /// My camera is on, and what was agreed on has no place for its picture: they called without one. Only an offer of ours makes it.
    var pictureLeftOut: Bool { get }
    func setHeld(_ held: Bool)
    func setSpeaker(_ on: Bool)
    func flipCamera()
    /// Our next descriptions ask for quick sound, or for the usual one. See `Pace`.
    func setQuick(_ on: Bool)
    /// Marked for the router to go first (DSCP). Only inside one network: further out some lose what is marked.
    func setFirst(_ on: Bool)
    /// The most the video may be; nil sends none.
    func limitVideo(_ limit: VideoLimit?)
    /// The network surely carries this much: do not begin with a trickle.
    func expect(kilobits: Int)
    /// The camera and the phone are up to 1080p now, and it is agreed on.
    var canSend1080: Bool { get }
    /// From the next offer on without H.265. False when there was none.
    func dropHEVC() -> Bool
    /// Something in or on an ear, or a car: sound must not jump to the speaker.
    var hasHeadset: Bool { get }
    func stats() async -> MediaStats?
    func close()
}

/// The phone's own call handling (CallKit in the app).
@MainActor
public protocol CallSystem: AnyObject {
    /// Shows the incoming-call screen; harmless if a push already did. False if the system will not
    /// let the phone ring (Focus, Do Not Disturb, a blocked caller).
    func reportIncoming(_ call: ActiveCall) async -> Bool
    func reportOutgoing(_ call: ActiveCall)
    func reportConnected(_ id: String, outgoing: Bool)
    func reportEnded(_ id: String, reason: String)
    /// Each returns false if the system did not take the request; the engine then acts itself.
    /// When true, the system calls back `perform…`.
    func requestAnswer(_ id: String) async -> Bool
    func requestEnd(_ id: String) async -> Bool
    func requestMuted(_ id: String, muted: Bool) async -> Bool
    /// A phone call (or another app's) is up.
    var isOnOtherCall: Bool { get }
    /// The call is over here, and the server still has to hear it: the app must not be put to sleep before that.
    func finishing(_ telling: Task<Void, Never>)
}

@MainActor
public final class CallEngine: CallController {
    private final class Session {
        var info: ActiveCall
        /// Incoming: I answered. Outgoing: they did.
        var accepted = false
        /// The server has told us about it (a push can be first).
        var confirmed: Bool
        var connectedAt: Date?
        let started = Date.now
        var media: (any CallMedia)?
        var mediaTask: Task<Void, any Error>?
        /// Whether sound and picture are flowing right now.
        var mediaUp = false
        var waitingOffer: String?
        /// Candidates that came before the remote description.
        var held: [IceCandidate] = []
        var hasRemote = false
        /// Our offer is out and not yet answered.
        var offering = false
        var repeating: Task<Void, Never>?
        var restarted = false
        var recovery: Task<Void, Never>?
        /// Accepted calls must have media by this.
        var deadline: Task<Void, Never>?
        /// Our `call.invite` reached the server.
        var invited = false
        /// The speaker came on with the camera, so it goes off with it.
        var autoSpeaker = false
        var ladder = VideoLadder()
        var pace = Pace()
        var homing = Homing()
        var trips = RoundTrips()
        var first = false
        /// Through one network, as far as we have seen.
        var direct = false
        /// How often a stuck estimate was set again since my camera went on.
        var lifts = 0
        /// When the entry in the log was last brought up to date.
        var logged: Date?
        var network: CallQuality.Network?
        var watching: Task<Void, Never>?
        /// What the media was last told; the outer nil = nothing yet.
        var limit: VideoLimit??
        var theirMaxHeight = VideoLadder.unknownHeight
        /// Looks in a row in which 1080p came out slowly or not at all.
        var slowAt1080 = 0
        var no1080 = false
        var toldMaxHeight: Int?
        /// Whether our last word was that my picture is paused, and theirs that theirs is.
        var toldPaused = false
        var theyPaused = false
        /// Calls crossing ours that get `busy` once our invite is there.
        var busyOwed: [String] = []

        init(info: ActiveCall, confirmed: Bool) {
            self.info = info
            self.confirmed = confirmed
        }

        var isOver: Bool {
            if case .ended = info.state { return true }
            return false
        }
    }

    public struct Timing: Sendable {
        /// How long a lost connection may recover by itself before ICE is restarted.
        public var disconnected: Duration = .seconds(5)
        /// How long a restart gets before the call has failed.
        public var recovery: Duration = .seconds(20)
        /// An unanswered offer is sent again this often (the server does not keep it).
        public var offerRepeat: Duration = .seconds(6)
        /// An accepted call without media has failed after this.
        public var connect: Duration = .seconds(30)
        /// After connecting for a push: how long the invite may take to follow.
        public var invite: Duration = .seconds(5)
        /// Ringing, either way, stops after this even if the server cannot tell us.
        public var ringing: Duration = .seconds(60)
        /// How often the quality is looked at.
        public var measure: Duration = .seconds(2)
        /// The end of a call is said again after this, until the server has it, for so long at most.
        public var endRepeat: Duration = .seconds(1)
        public var endLimit: Duration = .seconds(60)
        /// How long "Call ended" stays on screen.
        public var linger: Duration = .seconds(1)

        public init() {}
    }

    private nonisolated let published = Live<ActiveCall?>(nil)
    private nonisolated let store: LocalStore
    private let signalling: any CallSignalling
    private let me: () -> PhoneNumber?
    private let makeMedia: () -> any CallMedia
    /// What a new call starts with.
    private let preferred: () -> VideoQuality
    private let timing: Timing
    private var session: Session?
    private var finished: [String] = []
    private nonisolated let frames: AsyncStream<Frame>.Continuation

    public weak var system: (any CallSystem)?
    /// For failures nobody is waiting on (answering, a lost call).
    public var onError: ((any Error) -> Void)?

    public init(store: LocalStore, signalling: any CallSignalling, me: @escaping () -> PhoneNumber?,
                makeMedia: @escaping () -> any CallMedia, preferred: @escaping () -> VideoQuality = { .auto },
                timing: Timing = Timing()) {
        self.store = store
        self.signalling = signalling
        self.me = me
        self.makeMedia = makeMedia
        self.preferred = preferred
        self.timing = timing
        // Also when iOS ended it without a report, for the memory it used for one.
        if let cut = try? store.closeCalls(), cut > 0 { Problems.shared.note("The app ended during a call") }
        let (stream, continuation) = AsyncStream<Frame>.makeStream()
        frames = continuation
        // One at a time: an answer must not overtake the offer before it.
        Task { [weak self] in
            for await frame in stream { await self?.handle(frame) }
        }
    }

    /// Call frames from the socket, in the order they came.
    public nonisolated func receive(_ frame: Frame) { frames.yield(frame) }

    /// The media of the current call, for the video views.
    public var media: (any CallMedia)? { session?.media }

    private var live: Session? {
        guard let session, !session.isOver else { return nil }
        return session
    }

    private func current(_ id: String?) -> Session? {
        guard let live, live.info.id == id else { return nil }
        return live
    }

    private func publish() { published.update { $0 = session?.info } }

    // MARK: CallController

    public nonisolated func activeCall() -> AsyncStream<ActiveCall?> { published.stream() }
    public nonisolated func log() -> AsyncStream<[CallLogEntry]> { store.callLog() }
    public func deleteLogEntry(_ id: String) async { try? store.deleteCall(id) }

    public func start(_ number: PhoneNumber, video: Bool) async throws {
        guard live == nil else { throw BubbleError.server("You're already on a call.") }
        let call = Session(info: ActiveCall(peer: number, speaker: video, videoOn: video, remoteVideoOn: video), confirmed: true)
        prefer(call)
        session = call
        publish()
        system?.reportOutgoing(call.info)
        log(call)
        limitRinging(call)
        do {
            guard await signalling.connectForCall() else { throw BubbleError.offline }
            guard current(call.info.id) != nil else { return }
            let info = call.info
            _ = try await signalling.request(Frame("call.invite") {
                $0.callId = info.id
                $0.to = number.e164
                $0.video = video
            })
            call.invited = true
            for other in call.busyOwed { tellEnd(other, "busy") }
            guard current(info.id) != nil else { return }
            // The camera preview shows while it rings.
            try await prepareMedia(call).value
        } catch {
            guard current(call.info.id) != nil else { return }
            finish(call, "failed", tell: true)
            throw error
        }
    }

    public func answer() async {
        guard let call = live, call.info.direction == .incoming, !call.accepted else { return }
        if await system?.requestAnswer(call.info.id) == true { return }
        await performAnswer(call.info.id)
    }

    public func end() async {
        guard let call = live else { return }
        if await system?.requestEnd(call.info.id) == true { return }
        performEnd(call.info.id)
    }

    public func setMuted(_ muted: Bool) async {
        guard let call = live else { return }
        if await system?.requestMuted(call.info.id, muted: muted) == true { return }
        performMute(call.info.id, muted: muted)
    }

    public func setSpeaker(_ speaker: Bool) async {
        guard let call = live else { return }
        call.autoSpeaker = false
        call.info.speaker = speaker
        call.media?.setSpeaker(speaker)
        publish()
    }

    public func setVideo(_ on: Bool) async {
        guard let call = live, call.info.videoOn != on else { return }
        call.info.videoOn = on
        // Nobody holds a camera to the ear. Off again, the sound goes back to where it was.
        if on, !call.info.speaker, call.media?.hasHeadset != true {
            call.info.speaker = true
            call.autoSpeaker = true
            call.media?.setSpeaker(true)
        }
        leaveSpeaker(call)
        // Whatever stopped it before was about the picture of then.
        call.ladder = VideoLadder()
        call.lifts = 0
        call.media?.setVideo(on)
        limitVideo(call)
        publish()
        await tellState(call)
        await renegotiate(call, restart: false)
    }

    /// With the last picture gone the phone goes back to the ear, unless the speaker was chosen by hand.
    private func leaveSpeaker(_ call: Session) {
        guard call.autoSpeaker, !call.info.showsVideo else { return }
        call.info.speaker = false
        call.autoSpeaker = false
        call.media?.setSpeaker(false)
    }

    public func setQuality(_ quality: VideoQuality) async {
        guard let call = live, call.info.videoQuality != quality else { return }
        call.info.videoQuality = quality
        limitVideo(call)
        publish()
        await tellState(call)
    }

    public func flipCamera() async {
        guard let call = live else { return }
        call.info.frontCamera.toggle()
        call.media?.flipCamera()
        publish()
    }

    // MARK: What the user did on the system's call screen

    public func audioActivated() {
        guard let call = live else { return }
        call.media?.setSpeaker(call.info.speaker)
    }

    public func performAnswer(_ id: String) async {
        guard let call = current(id), call.info.direction == .incoming, !call.accepted else { return }
        call.accepted = true
        call.info.state = .connecting
        publish()
        log(call)
        limitConnecting(call)
        do {
            guard await signalling.connectForCall() else { throw BubbleError.offline }
            // Ready before we say yes: their offer follows at once.
            try await prepareMedia(call).value
            guard current(id) != nil else { return }
            try await signalling.send(Frame("call.accept") { $0.callId = id })
            if let offer = call.waitingOffer {
                call.waitingOffer = nil
                await respond(call, to: offer)
            }
        } catch {
            guard current(id) != nil else { return }
            onError?(error)
            finish(call, "failed", tell: true)
        }
    }

    public func performEnd(_ id: String) {
        guard let call = current(id) else { return }
        let reason = call.accepted ? "hangup" : call.info.direction == .incoming ? "declined" : "cancelled"
        finish(call, reason, tell: true)
    }

    public func performMute(_ id: String, muted: Bool) {
        guard let call = current(id) else { return }
        call.info.muted = muted
        call.media?.setMuted(muted)
        publish()
        Task { await tellState(call) }
    }

    /// A phone call came in: the system parks ours.
    public func performHold(_ id: String, held: Bool) {
        guard let call = current(id) else { return }
        call.info.onHold = held
        call.media?.setHeld(held)
        publish()
        Task { await tellState(call) }
    }

    /// The system would not let the phone ring. Only this phone stays quiet: nothing is sent, so
    /// my other devices keep ringing and the server's `call.missed` still comes (§5.5).
    public func refused(_ id: String) {
        remember(id)
        guard let call = current(id), call.info.direction == .incoming, !call.accepted else { return }
        finish(call, "refused", tell: false, record: false)
    }

    // MARK: Pushes and frames

    /// A VoIP push, which the system has already been told about.
    public func pushed(id: String, from: PhoneNumber, video: Bool) async {
        if current(id) != nil { return }
        // A push that outlived the registration, or a call already dealt with.
        if me() == nil || finished.contains(id) || store.isBlocked(from) {
            system?.reportEnded(id, reason: me() == nil ? "failed" : "cancelled")
            return
        }
        if let mine = live, mine.info.direction == .outgoing, mine.info.peer == from {
            await crossed(mine, id: id, from: from, video: video, confirmed: false)
            return
        }
        if live != nil || system?.isOnOtherCall == true {
            system?.reportEnded(id, reason: "busy")
            await busy(id, from: from, video: video)
            return
        }
        guard await ring(id: id, from: from, video: video, confirmed: false), let call = current(id) else { return }
        let connected = await signalling.connectForCall()
        if connected { try? await Task.sleep(for: timing.invite) }
        // The server sends a ringing call's invite right after connecting; none means it is over.
        if connected, current(id) === call, !call.confirmed, !call.accepted {
            finish(call, "cancelled", tell: false)
        }
    }

    func handle(_ frame: Frame) async {
        switch frame.t {
        case "call.invite":
            await invited(frame)

        case "call.ringing":
            guard let call = current(frame.callId), call.info.direction == .outgoing, !call.accepted else { return }
            call.info.state = .ringing
            publish()

        case "call.accept":
            guard let call = current(frame.callId), call.info.direction == .outgoing, !call.accepted else { return }
            call.accepted = true
            call.info.state = .connecting
            publish()
            limitConnecting(call)
            do {
                try await prepareMedia(call).value
                await renegotiate(call, restart: false, first: true)
            } catch {
                guard current(frame.callId) != nil else { return }
                onError?(error)
                finish(call, "failed", tell: true)
            }

        case "call.sdp":
            guard let call = current(frame.callId), let sdp = frame.sdp else { return }
            if sdp.type == "offer" {
                if call.media == nil || !call.accepted {
                    call.waitingOffer = sdp.sdp
                } else {
                    await respond(call, to: sdp.sdp)
                }
            } else {
                // Not gated on `offering`: a repeat may have gone out just as the answer came, and its
                // answer must still be taken. A second answer to the same offer throws and is ignored.
                guard let media = call.media else { return }
                do {
                    try await media.apply(answer: sdp.sdp)
                    stopOffering(call)
                    remoteDescribed(call)
                } catch {
                    // Still unanswered: the repeat sends a fresh offer.
                }
            }

        case "call.ice":
            guard let call = current(frame.callId), let candidate = frame.candidate else { return }
            if call.hasRemote, let media = call.media {
                media.add(candidate)
            } else {
                call.held.append(candidate)
            }

        case "call.state":
            guard let call = current(frame.callId) else { return }
            call.info.remoteVideoOn = frame.video ?? false
            call.info.remoteMuted = frame.muted ?? false
            call.theyPaused = call.info.remoteVideoOn && frame.videoPaused == true
            // Said is shown at once; that it is over, when a picture comes.
            call.info.remoteVideoPaused = call.info.remoteVideoOn && (call.theyPaused || call.info.remoteVideoPaused)
            leaveSpeaker(call)
            call.theirMaxHeight = frame.maxHeight
                ?? (frame.quality == VideoQuality.saver.rawValue ? VideoLadder.saverHeight : VideoLadder.unknownHeight)
            limitVideo(call)
            publish()

        case "call.end":
            // Also repeated by the server after `ready`; a call already over is not found.
            guard let call = current(frame.callId) else { return }
            finish(call, frame.reason ?? "hangup", tell: false)

        case "call.missed":
            // The end of a ringing call, when `call.end` could not reach us.
            if let call = current(frame.callId), call.info.direction == .incoming, !call.accepted {
                finish(call, "cancelled", tell: false)
            } else if let id = frame.callId, current(id) == nil {
                remember(id)
            }

        case "ready":
            // The socket is back: what was relayed meanwhile is gone.
            guard let call = live, call.accepted else { return }
            if call.offering { await renegotiate(call, restart: !call.mediaUp) }
            await tellState(call)

        default:
            break
        }
    }

    private func invited(_ frame: Frame) async {
        guard let id = frame.callId, let from = frame.from.flatMap({ PhoneNumber(e164: $0) }) else { return }
        let video = frame.video ?? false
        if let call = current(id) {
            // Twice is normal (socket and push). The first from the server gets "ringing".
            if !call.confirmed {
                call.confirmed = true
                try? await signalling.send(Frame("call.ringing") { $0.callId = id })
            }
            return
        }
        // Somebody blocked: nothing rings, nothing is said, and the server tells them "no answer".
        if finished.contains(id) || store.isBlocked(from) { return }
        if let mine = live, mine.info.direction == .outgoing, mine.info.peer == from {
            await crossed(mine, id: id, from: from, video: video, confirmed: true)
            return
        }
        if live != nil || system?.isOnOtherCall == true {
            await busy(id, from: from, video: video)
            return
        }
        guard await ring(id: id, from: from, video: video, confirmed: true) else { return }
        try? await signalling.send(Frame("call.ringing") { $0.callId = id })
    }

    /// Both called each other (§5.5): the call from the lower number wins. The lower number answers
    /// `busy` to the other call; the higher one takes it and drops its own without a word (the
    /// server ends it, and `cancelled` would leave a false missed call).
    private func crossed(_ mine: Session, id: String, from: PhoneNumber, video: Bool, confirmed: Bool) async {
        guard let me = me() else { return }
        if me.e164 < from.e164 || mine.accepted {
            remember(id)
            system?.reportEnded(id, reason: "busy")
            if mine.invited {
                tellEnd(id, "busy")
            } else {
                mine.busyOwed.append(id)
            }
            return
        }
        finish(mine, "superseded", tell: false, record: false)
        guard await ring(id: id, from: from, video: video, confirmed: confirmed) else { return }
        // Both wanted to talk: no second ring (through the system, so its screen stops too).
        await answer()
    }

    /// A call that arrives while busy is turned away and kept as missed.
    private func busy(_ id: String, from: PhoneNumber, video: Bool) async {
        remember(id)
        try? store.record(CallLogEntry(id: id, number: from, video: video, direction: .incoming, missed: true))
        tellEnd(id, "busy")
    }

    /// False if it is not ringing after all.
    private func ring(id: String, from: PhoneNumber, video: Bool, confirmed: Bool) async -> Bool {
        let call = Session(info: ActiveCall(id: id, peer: from, direction: .incoming, state: .ringing,
                                            speaker: video, videoOn: video, remoteVideoOn: video), confirmed: confirmed)
        prefer(call)
        session = call
        publish()
        limitRinging(call)
        let shown = await system?.reportIncoming(call.info) ?? true
        guard current(id) === call else { return false }
        if !shown { refused(id) }
        return shown
    }

    private func prefer(_ call: Session) {
        call.info.videoQuality = preferred()
        call.autoSpeaker = call.info.speaker
    }

    private func limitRinging(_ call: Session) {
        let id = call.info.id
        let limit = timing.ringing
        Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard let self, self.current(id) === call, !call.accepted else { return }
            self.finish(call, "no_answer", tell: call.info.direction == .outgoing)
        }
    }

    private func limitConnecting(_ call: Session) {
        let id = call.info.id
        let limit = timing.connect
        call.deadline = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self, self.current(id) === call, call.connectedAt == nil else { return }
            self.onError?(BubbleError.server("The call could not connect."))
            self.finish(call, "failed", tell: true)
        }
    }

    // MARK: Negotiation
    private func prepareMedia(_ call: Session) -> Task<Void, any Error> {
        if let task = call.mediaTask { return task }
        let task = Task { [weak self] in
            guard let self else { return }
            // Without TURN a call on an easy network still works.
            let ice = (try? await self.signalling.iceServers()) ?? IceServers(iceServers: [], ttl: 0)
            guard self.current(call.info.id) != nil else { throw CancellationError() }
            let media = self.makeMedia()
            let id = call.info.id
            media.onCandidate = { [weak self] candidate in self?.found(candidate, for: id) }
            media.onState = { [weak self] state in self?.changed(state, for: id) }
            media.onCamera = { [weak self] front in self?.camera(front, for: id) }
            try await media.start(ice: ice, video: call.info.videoOn)
            guard self.current(id) != nil else {
                media.close()
                throw CancellationError()
            }
            if call.autoSpeaker, media.hasHeadset {
                call.info.speaker = false
                call.autoSpeaker = false
            }
            media.setMuted(call.info.muted)
            media.setSpeaker(call.info.speaker)
            call.media = media
            call.info.mediaReady = true
            if !self.conditions(call).isMobile { media.expect(kilobits: VideoLadder.wifiKilobits) }
            self.limitVideo(call)
            self.publish()
        }
        call.mediaTask = task
        return task
    }

    /// Sends an offer (the first one, a camera change, an ICE restart) and repeats it until answered.
    private func renegotiate(_ call: Session, restart: Bool, first: Bool = false) async {
        guard current(call.info.id) != nil, call.accepted, call.media != nil,
              first || call.hasRemote || call.offering else { return }
        call.offering = true
        repeatOffer(call)
        await sendOffer(call, restart: restart)
    }

    private func sendOffer(_ call: Session, restart: Bool) async {
        let id = call.info.id
        guard let media = call.media else { return }
        do {
            let offer = try await media.offer(restart: restart)
            guard current(id) != nil else { return }
            try await signalling.send(Frame("call.sdp") {
                $0.callId = id
                $0.sdp = SessionDescription(type: "offer", sdp: offer)
            })
        } catch {
            // No socket, or a bad moment: the repeat tries again. Media that works is left alone.
        }
    }

    private func repeatOffer(_ call: Session) {
        call.repeating?.cancel()
        let id = call.info.id
        let wait = timing.offerRepeat
        call.repeating = Task { [weak self] in
            while true {
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, let self, self.current(id) === call, call.offering else { return }
                await self.sendOffer(call, restart: !call.mediaUp)
            }
        }
    }

    private func stopOffering(_ call: Session) {
        call.offering = false
        call.repeating?.cancel()
        call.repeating = nil
    }

    private func respond(_ call: Session, to offer: String) async {
        // Offers crossed: the caller's counts. The callee gives way, the caller keeps its own.
        if call.offering && call.info.direction == .outgoing { return }
        let gaveWay = call.offering, first = !call.hasRemote
        stopOffering(call)
        do {
            guard let media = call.media else { return }
            let answer = try await media.answer(to: offer)
            let id = call.info.id
            guard current(id) != nil else { return }
            remoteDescribed(call)
            try await signalling.send(Frame("call.sdp") {
                $0.callId = id
                $0.sdp = SessionDescription(type: "answer", sdp: answer)
            })
            // What we wanted to change is still to do. So is my picture, when I answered a call without one with my camera on.
            if gaveWay || first && media.pictureLeftOut { await renegotiate(call, restart: false) }
        } catch {
            // Their repeat brings the offer again.
        }
    }

    private func remoteDescribed(_ call: Session) {
        call.hasRemote = true
        for candidate in call.held { call.media?.add(candidate) }
        call.held = []
    }

    private func found(_ candidate: IceCandidate, for id: String) {
        guard current(id) != nil else { return }
        Task {
            try? await signalling.send(Frame("call.ice") {
                $0.callId = id
                $0.candidate = candidate
            })
        }
    }

    private func changed(_ state: MediaState, for id: String) {
        guard let call = current(id) else { return }
        switch state {
        case .connected:
            call.mediaUp = true
            call.deadline?.cancel()
            call.recovery?.cancel()
            call.recovery = nil
            call.restarted = false
            let since = call.connectedAt ?? .now
            if call.connectedAt == nil {
                call.connectedAt = since
                system?.reportConnected(id, outgoing: call.info.direction == .outgoing)
                Task { await tellState(call) }
            }
            call.info.state = .connected(since: since)
            publish()
            watch(call)
        case .disconnected:
            call.mediaUp = false
            lost(call, after: timing.disconnected)
        case .failed:
            call.mediaUp = false
            lost(call, after: .zero)
        }
    }

    /// The other camera did not start, and the one before is back; or there is none at all, and the call goes on without my picture.
    private func camera(_ front: Bool?, for id: String) {
        guard let call = current(id), call.info.videoOn else { return }
        guard let front else {
            onError?(BubbleError.server("The camera can't be used right now."))
            Task { await setVideo(false) }
            return
        }
        guard call.info.frontCamera != front else { return }
        call.info.frontCamera = front
        publish()
    }

    /// The media path is gone: wait, restart ICE (the caller does, so offers do not cross), then give up.
    private func lost(_ call: Session, after delay: Duration) {
        // A countdown only starts when the media is really down.
        guard current(call.info.id) != nil, !call.mediaUp, call.recovery == nil else { return }
        let id = call.info.id
        let recovery = timing.recovery
        call.recovery = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.current(id) != nil else { return }
            if call.info.direction == .outgoing && !call.restarted {
                call.restarted = true
                call.info.state = .connecting
                self.publish()
                await self.renegotiate(call, restart: true)
            }
            try? await Task.sleep(for: recovery)
            guard !Task.isCancelled, self.current(id) != nil else { return }
            self.finish(call, "failed", tell: true)
        }
    }

    // MARK: Quality

    private func conditions(_ call: Session) -> VideoLadder.Conditions {
        VideoLadder.Conditions(choice: call.info.videoQuality, network: signalling.network,
                               theirMaxHeight: call.theirMaxHeight, canSend1080: !call.no1080 && call.media?.canSend1080 ?? false,
                               direct: call.direct)
    }

    /// Passes on what the ladder allows, if that has changed.
    private func limitVideo(_ call: Session) {
        guard let media = call.media else { return }
        call.info.videoPaused = call.info.videoOn && call.ladder.isPaused
        let limit = call.info.videoOn ? call.ladder.limit(conditions(call)) : nil
        guard call.limit != .some(limit) else { return }
        call.limit = .some(limit)
        media.limitVideo(limit)
    }

    /// Looks at the numbers for as long as the call is connected.
    private func watch(_ call: Session) {
        guard call.watching == nil else { return }
        let id = call.info.id
        let interval = timing.measure
        call.watching = Task { [weak self] in
            var meter = CallMeter()
            // The picture should be good at once: the first look is right away, and on Wi-Fi the next ones come twice as often.
            var careful = false
            for look in 0... {
                if look > 0 { try? await Task.sleep(for: look <= 10 && !careful ? interval / 2 : interval) }
                guard !Task.isCancelled, let self, self.current(id) === call else { return }
                careful = self.conditions(call).isMobile
                guard let stats = await call.media?.stats(), self.current(id) === call else { continue }
                let seen = meter.read(stats)
                let direct = stats.path?.direct == true
                // A few times after my camera went on, also when that is later: until then only the sound was sent, and the estimate has seen no more.
                // While the looks come every second only at every other one, so that it has time to show.
                let stuck = call.info.videoOn && !call.info.onHold && call.lifts < 6 && (look > 10 || look.isMultiple(of: 2)) && VideoLadder.isStuck(seen.sample, self.conditions(call))
                if direct, !call.direct || stuck {
                    if call.direct { call.lifts += 1 }
                    call.media?.expect(kilobits: VideoLadder.homeKilobits)
                }
                call.direct = direct
                if (call.logged ?? .distantPast).timeIntervalSinceNow < -30 { self.log(call) }
                // With Android H.264 is agreed on for 720p (level 3.1): there 1080p gets 13 frames a second, or none. 720p is better then.
                let slow = call.info.videoOn && !call.info.onHold && call.limit??.height == 1080 && (stats.sending?.framesPerSecond ?? 0) < 20
                call.slowAt1080 = slow ? call.slowAt1080 + 1 : 0
                if call.slowAt1080 >= 3 { call.no1080 = true }
                await self.measured(call, stats, seen.sample, seen.level, theirPictureStopped: look >= 5 && meter.theirPictureStopped, buffer: meter.buffer)
                // Not while everything is still finding its way.
                if look >= 3 { await self.hurry(call, stats, soundLoss: meter.soundLoss) }
                // Both sides have H.265, and it does not work after all: our offer without it changes both directions.
                if meter.undecoded >= 2, self.current(id) === call, call.media?.dropHEVC() == true {
                    await self.renegotiate(call, restart: false)
                }
            }
        }
    }

    private func measured(_ call: Session, _ stats: MediaStats, _ sample: LinkSample, _ level: CallQuality.Level,
                          theirPictureStopped: Bool, buffer: Int?) async {
        let conditions = conditions(call)
        // Without a picture there is nothing to learn, and on hold it is still for another reason.
        if call.info.videoOn && !call.info.onHold { call.ladder.update(sample, conditions) }
        limitVideo(call)
        call.info.remoteVideoPaused = call.info.remoteVideoOn && (theirPictureStopped || call.theyPaused)
        call.info.quality = CallQuality(level: level, sending: call.info.videoOn && !call.info.videoPaused ? stats.sending : nil,
                                        receiving: call.info.remoteVideoOn ? stats.receiving : nil,
                                        network: conditions.network.kind, bytes: stats.bytes, delay: delay(call, stats, buffer: buffer))
        publish()
        // From Wi-Fi to mobile data: they should send less. And they should know why no picture comes.
        if call.toldMaxHeight != conditions.myMaxHeight || call.toldPaused != pausedHere(call) { await tellState(call) }
    }

    private func delay(_ call: Session, _ stats: MediaStats, buffer: Int?) -> CallQuality.Delay {
        let now = Int(((stats.pathRoundTrip ?? stats.roundTrip ?? 0) * 1000).rounded())
        if stats.pathRoundTrip != nil { call.trips.add(now) }
        return CallQuality.Delay(path: stats.path?.words, roundTrip: now, least: call.trips.min, average: call.trips.average, most: call.trips.max,
                                 buffer: buffer, quick: call.pace.quick)
    }

    /// The shortest way, and the quickest sound it carries.
    private func hurry(_ call: Session, _ stats: MediaStats, soundLoss: Double) async {
        guard let media = call.media, call.mediaUp else { return }
        let network = signalling.network.kind
        if let before = call.network, before != network { call.homing.moved() }
        call.network = network
        let direct = stats.path?.direct == true
        if direct != call.first {
            call.first = direct
            media.setFirst(direct)
        }
        if call.pace.step(direct: direct && network != .cellular, loss: soundLoss, jitter: stats.soundJitter, roundTrip: stats.pathRoundTrip ?? 0, now: .now) {
            media.setQuick(call.pace.quick)
            await renegotiate(call, restart: false)
        }
        // One of the two is enough.
        if call.info.direction == .outgoing, stats.path != nil, call.homing.due(near: stats.near, direct: direct, now: .now) {
            await renegotiate(call, restart: true)
        }
    }

    /// My camera is on and the network carries no picture.
    private func pausedHere(_ call: Session) -> Bool { call.info.videoPaused && !call.info.onHold }

    private func tellState(_ call: Session) async {
        guard current(call.info.id) != nil, call.accepted else { return }
        let info = call.info
        let height = conditions(call).myMaxHeight
        let paused = pausedHere(call)
        call.toldMaxHeight = height
        call.toldPaused = paused
        try? await signalling.send(Frame("call.state") {
            $0.callId = info.id
            $0.video = info.videoOn && !info.onHold
            $0.muted = info.muted || info.onHold
            $0.quality = info.videoQuality.rawValue
            $0.maxHeight = height
            $0.videoPaused = paused ? true : nil
        })
    }

    /// A connection that is just breaking still takes a frame and says nothing, and the other phone would ring on. So this waits for the server's
    /// ok, and says it again without one; the server takes it twice.
    @discardableResult
    private func tellEnd(_ id: String, _ reason: String) -> Task<Void, Never> {
        let frame = Frame("call.end") {
            $0.callId = id
            $0.reason = reason
        }
        let signalling = signalling, wait = timing.endRepeat, limit = ContinuousClock.now + timing.endLimit
        let telling = Task {
            while true {
                // Declining a call that a push announced may come before the socket is up.
                if await signalling.connectForCall() {
                    do {
                        _ = try await signalling.request(frame)
                        return
                    } catch BubbleError.offline {
                        // No answer.
                    } catch {
                        return // It has heard it, and knows better.
                    }
                }
                guard ContinuousClock.now < limit else { return }
                try? await Task.sleep(for: wait)
            }
        }
        system?.finishing(telling)
        return telling
    }

    // MARK: Ending

    /// `tell`: the other side does not know yet.
    private func finish(_ call: Session, _ reason: String, tell: Bool, record: Bool = true) {
        guard !call.isOver else { return }
        let id = call.info.id
        call.recovery?.cancel()
        call.deadline?.cancel()
        call.watching?.cancel()
        stopOffering(call)
        call.media?.close()
        call.media = nil
        remember(id)
        call.info.state = .ended(reason: reason)
        call.info.mediaReady = false
        publish()
        system?.reportEnded(id, reason: reason)
        // Another of my devices took it: that one keeps the record.
        if record && reason != "answered_elsewhere" { log(call, reason) } else if call.logged != nil { try? store.deleteCall(id) }
        // Giving up on an unanswered call of my own is a cancel; anything else unknown to the wire failed.
        let ringingOut = call.info.direction == .outgoing && !call.accepted && reason == "no_answer"
        let wire = ringingOut ? "cancelled" : ["hangup", "declined", "busy", "cancelled"].contains(reason) ? reason : "failed"
        let telling = tell ? tellEnd(id, wire) : nil
        let linger = timing.linger
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: linger)
            if self.session === call {
                self.session = nil
                self.publish()
            }
            // Only then may the connection go.
            await telling?.value
            if self.live == nil { await self.signalling.callFinished() }
        }
    }

    private func remember(_ id: String) {
        finished = Array((finished.filter { $0 != id } + [id]).suffix(20))
    }

    /// With a `reason` it is over. Before that the entry is there all the same, so that a call that dies with the app is not lost.
    private func log(_ call: Session, _ reason: String? = nil) {
        call.logged = .now
        let missed = call.info.direction == .incoming && !call.accepted && reason != "declined" && reason != "busy"
        let duration = call.connectedAt.map { Date.now.timeIntervalSince($0) } ?? 0
        try? store.record(CallLogEntry(id: call.info.id, number: call.info.peer, video: call.info.videoOn,
                                       direction: call.info.direction, missed: missed, date: call.started,
                                       duration: duration, isOpen: reason == nil ? true : nil))
    }
}
