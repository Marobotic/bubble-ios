import AVFoundation
import BubbleCore
import BubbleNet
import CallKit
import PushKit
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
            Task { @MainActor in done(error) }
        }
    }

    /// Ringing was refused (Do Not Disturb, a blocked number), not merely already shown.
    private static func refusal(_ error: (any Error)?) -> Bool {
        guard let error else { return false }
        return (error as? CXErrorCodeIncomingCallError)?.code != .callUUIDAlreadyExists
    }

    func reportIncoming(_ call: ActiveCall) async -> Bool {
        // Already shown means a push was first; its own refusal is reported from there.
        guard let uuid = UUID(uuidString: call.id), !ours.contains(uuid) else { return true }
        return await withCheckedContinuation { continuation in
            show(uuid, number: call.peer.e164, video: call.videoOn) { error in
                continuation.resume(returning: !Self.refusal(error))
            }
        }
    }

    func reportOutgoing(_ call: ActiveCall) {
        guard let uuid = UUID(uuidString: call.id) else { return }
        ours.insert(uuid)
        let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .phoneNumber, value: call.peer.e164))
        action.isVideo = call.videoOn
        controller.request(CXTransaction(action: action)) { _ in }
    }

    func reportConnected(_ id: String, outgoing: Bool) {
        guard outgoing, let uuid = UUID(uuidString: id) else { return }
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    func reportEnded(_ id: String, reason: String) {
        guard let uuid = UUID(uuidString: id), ours.remove(uuid) != nil else { return }
        let why: CXCallEndedReason
        switch reason {
        case "failed": why = .failed
        case "no_answer", "busy": why = .unanswered
        case "answered_elsewhere": why = .answeredElsewhere
        default: why = .remoteEnded
        }
        provider.reportCall(with: uuid, endedAt: nil, reason: why)
    }

    private func request(_ action: CXAction) async -> Bool {
        do {
            try await controller.request(CXTransaction(action: action))
            return true
        } catch {
            return false
        }
    }

    func requestAnswer(_ id: String) async -> Bool {
        guard let uuid = UUID(uuidString: id) else { return false }
        if await request(CXAnswerCallAction(call: uuid)) { return true }
        // A call reported a moment ago may not be known yet (both people calling at once).
        try? await Task.sleep(for: .milliseconds(500))
        return await request(CXAnswerCallAction(call: uuid))
    }

    func requestEnd(_ id: String) async -> Bool {
        guard let uuid = UUID(uuidString: id) else { return false }
        return await request(CXEndCallAction(call: uuid))
    }

    func requestMuted(_ id: String, muted: Bool) async -> Bool {
        guard let uuid = UUID(uuidString: id) else { return false }
        return await request(CXSetMutedCallAction(call: uuid, muted: muted))
    }

    private func prepareAudio(video: Bool) {
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: video ? .videoChat : .voiceChat,
                                                         options: [.allowBluetooth, .allowBluetoothA2DP])
    }

    private func pushArrived(_ payload: [AnyHashable: Any], done: @escaping () -> Void) {
        let id = payload["callId"] as? String
        let from = payload["from"] as? String ?? ""
        let video = payload["video"] as? Bool ?? (payload["video"] as? String == "true")
        let uuid = id.flatMap { UUID(uuidString: $0) } ?? UUID()
        // Apple's rule: every VoIP push shows a call, before anything else happens.
        show(uuid, number: from, video: video) { [weak self] error in
            if Self.refusal(error), let id { self?.engine?.refused(id) }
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
