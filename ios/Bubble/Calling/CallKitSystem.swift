import AudioToolbox
import AVFoundation
import BubbleCore
import BubbleNet
import CallKit
import PushKit
import UIKit
import WebRTC

/// CallKit (the system's call screens, audio session, hold, Recents) and the VoIP push.
/// Everything here runs on the main queue.
@MainActor
final class CallKitSystem: NSObject, CallSystem {
    weak var engine: CallEngine?
    var onVoipToken: ((String) -> Void)?

    private let provider: CXProvider
    private let controller = CXCallController()
    private let observer = CXCallObserver()
    private let registry = PKPushRegistry(queue: .main)
    /// Calls of ours that CallKit knows about.
    private var ours: Set<UUID> = []
    /// Those that CallKit failed to take, for no reason of the user's. The open app then rings and has the sound by itself.
    private var alone: Set<UUID> = []
    private var ringing: UUID?
    /// Before a call takes the sound, and when it has given it back.
    var onSound: (@MainActor (_ taken: Bool) -> Void)?

    override init() {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = true
        // Room to show a second call: it is turned away here, not by an error that looks like Focus.
        configuration.maximumCallGroups = 2
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.phoneNumber]
        configuration.includesCallsInRecents = true
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: nil)
        // WebRTC must not touch audio until CallKit says the session is ours.
        RTCAudioSession.sharedInstance().useManualAudio = true
        Self.tellWebRTC(video: false)
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
    }

    var isOnOtherCall: Bool {
        observer.calls.contains { !$0.hasEnded && !ours.contains($0.uuid) }
    }

    private func show(_ uuid: UUID, number: String, video: Bool, done: @escaping @MainActor ((any Error)?) -> Void) {
        ours.insert(uuid)
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .phoneNumber, value: number)
        update.hasVideo = video
        update.supportsHolding = true
        update.supportsDTMF = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            // Focus and blocked callers too: the only trace of a call that did not ring.
            if let error, (error as? CXErrorCodeIncomingCallError)?.code != .callUUIDAlreadyExists { Problems.shared.note("CallKit, incoming call", error) }
            Task { @MainActor in done(error) }
        }
    }

    /// Ringing was refused (Do Not Disturb, a blocked number), not merely already shown.
    private nonisolated static func refusal(_ error: (any Error)?) -> Bool {
        guard let code = (error as? CXErrorCodeIncomingCallError)?.code else { return false }
        return ![.unknown, .unentitled, .callUUIDAlreadyExists].contains(code)
    }

    /// Neither shown nor refused.
    private static func failed(_ error: (any Error)?) -> Bool {
        guard let error else { return false }
        return !refusal(error) && (error as? CXErrorCodeIncomingCallError)?.code != .callUUIDAlreadyExists
    }

    private enum Outcome { case shown, refused, failed }

    func reportIncoming(_ call: ActiveCall) async -> Bool {
        // Already shown means a push was first; its own refusal is reported from there.
        guard let uuid = UUID(uuidString: call.id), !ours.contains(uuid) else { return true }
        #if targetEnvironment(simulator)
        // From iOS 26 on CallKit takes the call there and ends it at once.
        ours.insert(uuid)
        let outcome = Outcome.failed
        #else
        let outcome: Outcome = await withCheckedContinuation { continuation in
            show(uuid, number: call.peer.e164, video: call.videoOn) { error in
                continuation.resume(returning: Self.refusal(error) ? .refused : Self.failed(error) ? .failed : .shown)
            }
        }
        #endif
        // Over meanwhile, or nobody is looking: then there is no screen of ours to ring on.
        guard outcome == .failed, ours.contains(uuid), UIApplication.shared.applicationState == .active else { return outcome == .shown }
        alone.insert(uuid)
        ringing = uuid
        Task {
            while ringing == uuid {
                AudioServicesPlayAlertSound(1005)
                try? await Task.sleep(for: .seconds(3))
            }
        }
        return true
    }

    private func startSound(video: Bool) {
        prepareAudio(video: video)
        try? AVAudioSession.sharedInstance().setActive(true)
        RTCAudioSession.sharedInstance().audioSessionDidActivate(AVAudioSession.sharedInstance())
        RTCAudioSession.sharedInstance().isAudioEnabled = true
        engine?.audioActivated()
    }

    private func stopSound() {
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(AVAudioSession.sharedInstance())
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        onSound?(false)
    }

    func reportOutgoing(_ call: ActiveCall) {
        guard let uuid = UUID(uuidString: call.id) else { return }
        ours.insert(uuid)
        let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .phoneNumber, value: call.peer.e164))
        action.isVideo = call.videoOn
        let video = call.videoOn
        controller.request(CXTransaction(action: action)) { error in
            guard let error else { return }
            Problems.shared.note("CallKit, outgoing call", error)
            Task { @MainActor in
                guard self.ours.contains(uuid) else { return }
                self.alone.insert(uuid)
                self.startSound(video: video)
            }
        }
    }

    func reportConnected(_ id: String, outgoing: Bool) {
        guard outgoing, let uuid = UUID(uuidString: id), !alone.contains(uuid) else { return }
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    func reportEnded(_ id: String, reason: String) {
        guard let uuid = UUID(uuidString: id), ours.remove(uuid) != nil else { return }
        if alone.remove(uuid) != nil {
            ringing = nil
            return stopSound()
        }
        let why: CXCallEndedReason
        switch reason {
        case "failed": why = .failed
        case "no_answer", "busy": why = .unanswered
        case "answered_elsewhere": why = .answeredElsewhere
        default: why = .remoteEnded
        }
        provider.reportCall(with: uuid, endedAt: nil, reason: why)
    }

    func finishing(_ telling: Task<Void, Never>) {
        var task = UIBackgroundTaskIdentifier.invalid
        func done() {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { done() } }
        Task {
            await telling.value
            done()
        }
    }

    private func request(_ action: CXAction) async -> Bool {
        do {
            try await controller.request(CXTransaction(action: action))
            return true
        } catch {
            Problems.shared.note("CallKit, \(type(of: action))", error)
            return false
        }
    }

    func requestAnswer(_ id: String) async -> Bool {
        guard let uuid = UUID(uuidString: id) else { return false }
        if alone.contains(uuid) {
            ringing = nil
            startSound(video: false)
            return false
        }
        if await request(CXAnswerCallAction(call: uuid)) { return true }
        // A call reported a moment ago may not be known yet (both people calling at once).
        try? await Task.sleep(for: .milliseconds(500))
        return await request(CXAnswerCallAction(call: uuid))
    }

    func requestEnd(_ id: String) async -> Bool {
        guard let uuid = UUID(uuidString: id), !alone.contains(uuid) else { return false }
        return await request(CXEndCallAction(call: uuid))
    }

    func requestMuted(_ id: String, muted: Bool) async -> Bool {
        guard let uuid = UUID(uuidString: id), !alone.contains(uuid) else { return false }
        return await request(CXSetMutedCallAction(call: uuid, muted: muted))
    }

    private static let soundOptions: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP]

    /// WebRTC puts its own settings over ours when the sound starts. What it does not hear from us it takes from the app as it was at the first touch:
    /// one that only plays. Then iOS gives it no microphone, and the ring switch silences the call.
    private static func tellWebRTC(video: Bool) {
        let audio = RTCAudioSessionConfiguration.webRTC()
        audio.category = AVAudioSession.Category.playAndRecord.rawValue
        audio.mode = (video ? AVAudioSession.Mode.videoChat : .voiceChat).rawValue
        audio.categoryOptions = soundOptions
        // The microphone and the loudspeaker in pieces of 10 ms, as WebRTC works; its own wish is 20. iOS takes more when it has to.
        audio.ioBufferDuration = 0.01
        RTCAudioSessionConfiguration.setWebRTC(audio)
    }

    private func prepareAudio(video: Bool) {
        onSound?(true)
        Self.tellWebRTC(video: video)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: video ? .videoChat : .voiceChat, options: Self.soundOptions)
        } catch { Problems.shared.note("Sound of a call", error) }
    }

    private func pushArrived(_ payload: [AnyHashable: Any], done: @escaping () -> Void) {
        let id = payload["callId"] as? String
        let from = payload["from"] as? String ?? ""
        let video = payload["video"] as? Bool ?? (payload["video"] as? String == "true")
        let uuid = id.flatMap { UUID(uuidString: $0) } ?? UUID()
        // Apple's rule: every VoIP push shows a call, before anything else happens.
        show(uuid, number: from, video: video) { [weak self] error in
            if Self.refusal(error) || Self.failed(error), let id { self?.engine?.refused(id) }
            done()
        }
        guard let id, let number = PhoneNumber(e164: from), let engine else {
            ours.remove(uuid)
            provider.reportCall(with: uuid, endedAt: nil, reason: .failed)
            return
        }
        Task { await engine.pushed(id: id, from: number, video: video) }
    }
}

extension CallKitSystem: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated {
            for uuid in ours { engine?.performEnd(uuid.uuidString.lowercased()) }
            ours = []
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        MainActor.assumeIsolated {
            prepareAudio(video: action.isVideo)
            action.fulfill()
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: nil)
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        MainActor.assumeIsolated {
            prepareAudio(video: false)
            let id = action.callUUID.uuidString.lowercased()
            let engine = engine
            action.fulfill()
            Task { await engine?.performAnswer(id) }
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated {
            action.fulfill()
            engine?.performEnd(action.callUUID.uuidString.lowercased())
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated {
            engine?.performMute(action.callUUID.uuidString.lowercased(), muted: action.isMuted)
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        MainActor.assumeIsolated {
            engine?.performHold(action.callUUID.uuidString.lowercased(), held: action.isOnHold)
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
        RTCAudioSession.sharedInstance().isAudioEnabled = true
        // The speaker can only be chosen once the session is live.
        MainActor.assumeIsolated { engine?.audioActivated() }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        MainActor.assumeIsolated { onSound?(false) }
    }
}

extension CallKitSystem: PKPushRegistryDelegate {
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        MainActor.assumeIsolated { onVoipToken?(token) }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                                  for type: PKPushType, completion: @escaping () -> Void) {
        MainActor.assumeIsolated { pushArrived(payload.dictionaryPayload, done: completion) }
    }
}
