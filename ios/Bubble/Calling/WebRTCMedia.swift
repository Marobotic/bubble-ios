import AVFoundation
import BubbleCore
import BubbleNet
import UIKit
import VideoToolbox
import WebRTC

/// WebRTC can encode H.265 on the video chip, but leaves it out of its own list.
private final class Encoders: RTCDefaultVideoEncoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] { super.supportedCodecs() + [RTCVideoCodecInfo(name: "H265")] }
}

/// One call's peer connection, camera and video views.
@MainActor
final class WebRTCMedia: NSObject, CallMedia {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: Encoders(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    var onCandidate: ((IceCandidate) -> Void)?
    var onState: ((MediaState) -> Void)?
    var onCamera: ((Bool?) -> Void)?

    let localView = RTCMTLVideoView()
    let remoteView = RTCMTLVideoView()

    private var connection: RTCPeerConnection?
    private var audioTrack: RTCAudioTrack?
    private var videoTrack: RTCVideoTrack?
    private var remoteTrack: RTCVideoTrack?
    /// Where frames come in, and what decides which camera they come from.
    private var lens: Camera?
    private var camera: CameraSwitch?
    private var picture: CallPicture?
    /// Their last description has room for 1080p from us.
    private var carries1080 = true
    private var front = true
    private var muted = false
    private var held = false
    private var videoOn = false
    private var limit: VideoLimit?
    private var quick = false
    /// The short side of what the camera delivers.
    private var captured = 720
    private var missing: [String]

    /// Off until two iPhones have shown that it works: in the simulator nothing of it can be decoded. In test builds it is in Settings.
    nonisolated static let hevcKey = "bubble.hevc"
    nonisolated static var usesHEVC: Bool {
        UserDefaults.standard.bool(forKey: hevcKey) && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    }

    /// `missing`: codecs, or profiles of H.264, that are not offered.
    init(missing: [String] = WebRTCMedia.usesHEVC ? [] : ["H265"]) {
        self.missing = missing
        super.init()
    }

    private var plain: RTCMediaConstraints {
        RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    }

    func start(ice: IceServers, video: Bool) async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw BubbleError.server("Allow Bubble to use the microphone in Settings to make calls.")
        }
        if video { _ = await AVCaptureDevice.requestAccess(for: .video) }

        let configuration = RTCConfiguration()
        configuration.iceServers = ice.iceServers.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
        }
        configuration.sdpSemantics = .unifiedPlan
        configuration.bundlePolicy = .maxBundle
        configuration.continualGatheringPolicy = .gatherContinually
        // After a hiccup the sound that has piled up is played faster, until there is no more waiting than before.
        configuration.audioJitterBufferFastAccelerate = true
        // Allows marking; what is marked, and when, is in `setFirst`.
        configuration.enableDscp = true
        guard let connection = Self.factory.peerConnection(with: configuration, constraints: plain, delegate: self) else {
            throw BubbleError.unavailable
        }
        self.connection = connection

        // Echo cancellation and noise suppression are WebRTC's defaults.
        let audio = Self.factory.audioTrack(with: Self.factory.audioSource(with: nil), trackId: "audio")
        connection.add(audio, streamIds: ["bubble"])
        audioTrack = audio

        // There is always a video line, so the camera can be turned on later.
        let source = Self.factory.videoSource()
        let picture = Self.factory.videoTrack(with: source, trackId: "video")
        connection.add(picture, streamIds: ["bubble"])
        videoTrack = picture
        preferHardware(connection)
        let lens = Camera(delegate: source)
        let camera = CameraSwitch(lens) { [weak self] running in Task { @MainActor in self?.cameraChanged(running) } }
        lens.onInterruption = { [weak camera] in camera?.check() }
        lens.watch()
        self.lens = lens
        self.camera = camera
        localView.videoContentMode = .scaleAspectFill
        remoteView.videoContentMode = .scaleAspectFill
        picture.add(localView)
        videoOn = video
        picture.isEnabled = video
        if video { capture() }
    }

    /// H.265 first, then H.264: both run on the video chip of every iPhone this app supports, and H.265 needs
    /// fewer bits. If the other phone has no H.265, WebRTC settles on the next one both know. VP9 and AV1 are not even offered: an Android phone
    /// puts them first in its answer, and then the iPhone works them out in its processor. VP8 stays for a phone that has nothing else.
    private func preferHardware(_ connection: RTCPeerConnection) {
        guard let line = connection.transceivers.first(where: { $0.mediaType == .video }) else { return }
        func rank(_ codec: RTCRtpCodecCapability) -> Int {
            switch codec.name.uppercased() {
            case "H265": return 0
            case "H264": return 1
            default: return 2
            }
        }
        // WebRTC takes a preference only for what it can receive.
        let all = Self.factory.rtpReceiverCapabilities(forKind: kRTCMediaStreamTrackKindVideo).codecs
            .filter { codec in !["VP9", "AV1"].contains(codec.name.uppercased()) && !missing.contains { codec.name.uppercased() == $0 || codec.parameters["profile-level-id"]?.hasPrefix($0) == true } }
        guard !all.isEmpty else { return }
        // Within a rank the order stays as WebRTC has it.
        line.codecPreferences = all.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    func dropHEVC() -> Bool {
        guard let connection, !missing.contains("H265") else { return false }
        missing.append("H265")
        preferHardware(connection)
        return true
    }

    func offer(restart: Bool) async throws -> String {
        guard let connection else { throw BubbleError.unavailable }
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: restart ? [kRTCMediaConstraintsIceRestart: kRTCMediaConstraintsValueTrue] : nil,
            optionalConstraints: nil)
        let offer = try await connection.offer(for: constraints)
        try await connection.setLocalDescription(offer)
        return SoundRequest.apply(offer.sdp, quick: quick)
    }

    func answer(to offer: String) async throws -> String {
        guard let connection else { throw BubbleError.unavailable }
        if connection.signalingState == .haveLocalOffer {
            try await connection.setLocalDescription(RTCSessionDescription(type: .rollback, sdp: ""))
        }
        try await connection.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer))
        carries1080 = VideoLine.carries1080(offer, hevc: !missing.contains("H265"))
        let answer = try await connection.answer(for: plain)
        try await connection.setLocalDescription(answer)
        showRemote()
        return SoundRequest.apply(answer.sdp, quick: quick)
    }

    func apply(answer: String) async throws {
        guard let connection else { throw BubbleError.unavailable }
        try await connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
        carries1080 = VideoLine.carries1080(answer, hevc: !missing.contains("H265"))
        showRemote()
    }

    private func showRemote() {
        guard remoteTrack == nil,
              let track = connection?.transceivers.first(where: { $0.mediaType == .video })?.receiver.track as? RTCVideoTrack
        else { return }
        remoteTrack = track
        track.add(remoteView)
        picture = CallPicture(track: track, source: remoteView)
    }

    func add(_ candidate: IceCandidate) {
        let ice = RTCIceCandidate(sdp: candidate.candidate, sdpMLineIndex: candidate.sdpMLineIndex ?? 0,
                                  sdpMid: candidate.sdpMid)
        connection?.add(ice) { _ in }
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        audioTrack?.isEnabled = !muted && !held
    }

    func setVideo(_ on: Bool) {
        videoOn = on
        videoTrack?.isEnabled = on && !held
        if on {
            Task {
                if await AVCaptureDevice.requestAccess(for: .video), videoOn { capture() }
            }
        } else {
            camera?.want(nil)
        }
    }

    /// The line for pictures is there from the start and always goes both ways, also on hold. But an answer has only the lines of the offer.
    var pictureLeftOut: Bool {
        guard videoTrack?.isEnabled == true, let line = connection?.transceivers.first(where: { $0.mediaType == .video }) else { return false }
        let mid: String? = line.mid
        return (mid ?? "").isEmpty
    }

    func setHeld(_ held: Bool) {
        self.held = held
        audioTrack?.isEnabled = !muted && !held
        videoTrack?.isEnabled = videoOn && !held
    }

    func setSpeaker(_ on: Bool) {
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
    }

    func flipCamera() {
        front.toggle()
        if videoOn { capture() }
    }

    // MARK: Quality

    func setQuick(_ on: Bool) { quick = on }

    func setFirst(_ on: Bool) {
        for line in connection?.transceivers ?? [] {
            let parameters = line.sender.parameters
            for encoding in parameters.encodings { encoding.networkPriority = !on ? .low : line.mediaType == .audio ? .high : .medium }
            line.sender.parameters = parameters
        }
    }

    func expect(kilobits: Int) {
        _ = connection?.setBweMinBitrateBps(nil, currentBitrateBps: NSNumber(value: kilobits * 1000), maxBitrateBps: nil)
    }

    var canSend1080: Bool {
        guard carries1080 else { return false }
        // A hot phone slows down and dims its screen; 720p is a lot less work.
        let heat = ProcessInfo.processInfo.thermalState
        return heat != .serious && heat != .critical
    }

    var hasHeadset: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio, .usbAudio].contains($0.portType)
        }
    }

    func limitVideo(_ limit: VideoLimit?) {
        self.limit = limit
        // The camera only does the work of 1080p when it is sent.
        let wanted = limit?.height == 1080 ? 1080 : 720
        if videoOn, wanted != captured { capture() }
        guard let sender = connection?.transceivers.first(where: { $0.mediaType == .video })?.sender else { return }
        let parameters = sender.parameters
        for encoding in parameters.encodings {
            encoding.isActive = limit != nil
            guard let limit else { continue }
            encoding.maxBitrateBps = NSNumber(value: limit.kilobits * 1000)
            encoding.maxFramerate = NSNumber(value: limit.framesPerSecond)
            encoding.scaleResolutionDownBy = NSNumber(value: max(1, Double(captured) / Double(limit.height)))
        }
        // Within a step WebRTC gives up some frames and some sharpness, not all of one.
        parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.balanced.rawValue)
        sender.parameters = parameters
    }

    func stats() async -> MediaStats? {
        guard let connection else { return nil }
        // In the background there is no camera, and that is all right.
        if UIApplication.shared.applicationState == .active { camera?.check() }
        return await withCheckedContinuation { continuation in
            connection.statistics { report in continuation.resume(returning: MediaStats(report)) }
        }
    }

    #if DEBUG
    /// A camera's frame, for the check in the simulator, which has no camera.
    func feed(_ picture: CVPixelBuffer) {
        guard let lens else { return }
        videoTrack?.isEnabled = true
        captured = min(CVPixelBufferGetWidth(picture), CVPixelBufferGetHeight(picture))
        let now = Int64(CACurrentMediaTime() * Double(NSEC_PER_SEC))
        lens.delegate?.capturer(lens, didCapture: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: picture),
                                                                        rotation: ._90, timeStampNs: now))
    }
    #endif

    /// 720p, or 1080p when that is sent.
    private func capture() {
        captured = limit?.height == 1080 ? 1080 : 720
        camera?.want(CameraWish(front: front, height: captured))
    }

    private func cameraChanged(_ running: CameraWish?) {
        // Something else is wanted by now.
        guard let camera, camera.wish == running else { return }
        if let running {
            front = running.front
            localView.transform = CGAffineTransform(scaleX: front ? -1 : 1, y: 1)
            if captured != running.height {
                captured = running.height
                limitVideo(limit)
            }
        }
        onCamera?(running?.front)
    }

    func close() {
        camera?.want(nil)
        lens?.unwatch()
        lens = nil
        camera = nil
        picture?.close()
        picture = nil
        videoTrack?.remove(localView)
        remoteTrack?.remove(remoteView)
        connection?.close()
        connection = nil
        audioTrack = nil
        videoTrack = nil
        remoteTrack = nil
    }
}

private extension MediaStats {
    /// Names as in the W3C's list of WebRTC statistics.
    init(_ report: RTCStatisticsReport) {
        self.init()
        let all = report.statistics
        func number(_ item: RTCStatistics, _ key: String) -> Double? { (item.values[key] as? NSNumber)?.doubleValue }
        func text(_ item: RTCStatistics, _ key: String) -> String? { item.values[key] as? String }
        func picture(_ item: RTCStatistics, _ chip: String, _ maker: String) -> CallQuality.Picture? {
            guard let width = number(item, "frameWidth"), let height = number(item, "frameHeight") else { return nil }
            let codec = text(item, "codecId").flatMap { all[$0] }.flatMap { text($0, "mimeType") } ?? ""
            let hardware = (item.values[chip] as? NSNumber)?.boolValue ?? text(item, maker).map { $0.contains("VideoToolbox") }
            return CallQuality.Picture(height: Int(min(width, height)), framesPerSecond: Int(number(item, "framesPerSecond") ?? 0),
                                       codec: codec.components(separatedBy: "/").last ?? "", hardware: hardware)
        }
        for item in all.values {
            switch item.type {
            case "inbound-rtp":
                packetsReceived += Int(number(item, "packetsReceived") ?? 0)
                packetsLost += Int(number(item, "packetsLost") ?? 0)
                jitter = max(jitter ?? 0, number(item, "jitter") ?? 0)
                if text(item, "kind") == "audio" {
                    soundReceived += Int(number(item, "packetsReceived") ?? 0)
                    soundLost += Int(number(item, "packetsLost") ?? 0)
                    soundJitter = max(soundJitter, number(item, "jitter") ?? 0)
                    soundWaited += number(item, "jitterBufferDelay") ?? 0
                    soundPlayed += Int(number(item, "jitterBufferEmittedCount") ?? 0)
                }
                if text(item, "kind") == "video" {
                    framesReceived = Int(number(item, "framesReceived") ?? 0)
                    framesDecoded = Int(number(item, "framesDecoded") ?? 0)
                    pictureBytes = Int(number(item, "bytesReceived") ?? 0)
                    receiving = picture(item, "powerEfficientDecoder", "decoderImplementation")
                }
            case "outbound-rtp" where text(item, "kind") == "video":
                sending = picture(item, "powerEfficientEncoder", "encoderImplementation")
            case "remote-inbound-rtp":
                theirLoss = max(theirLoss ?? 0, number(item, "fractionLost") ?? 0)
                if let time = number(item, "roundTripTime") { roundTrip = max(roundTrip ?? 0, time) }
            case "transport":
                guard let pair = text(item, "selectedCandidatePairId").flatMap({ all[$0] }) else { continue }
                available = number(pair, "availableOutgoingBitrate").map { Int($0 / 1000) }
                bytes += Int(number(pair, "bytesSent") ?? 0) + Int(number(pair, "bytesReceived") ?? 0)
                if roundTrip == nil { roundTrip = number(pair, "currentRoundTripTime") }
                pathRoundTrip = number(pair, "currentRoundTripTime")
                func address(_ item: RTCStatistics) -> String { text(item, "address") ?? text(item, "ip") ?? "" }
                func hosts(_ type: String) -> [String] { all.values.filter { $0.type == type && text($0, "candidateType") == "host" }.map(address) }
                near = hosts("remote-candidate").contains { theirs in hosts("local-candidate").contains { sameNetwork($0, theirs) } }
                guard let mine = text(pair, "localCandidateId").flatMap({ all[$0] }), let theirs = text(pair, "remoteCandidateId").flatMap({ all[$0] }) else { continue }
                let kinds = [mine, theirs].map { text($0, "candidateType") ?? "" }
                path = MediaPath(local: kinds[0], remote: kinds[1],
                                 transport: (text(mine, "relayProtocol") ?? text(mine, "protocol") ?? "") + (address(mine).contains(":") ? ", IPv6" : ""),
                                 direct: !kinds.contains("relay") && sameNetwork(address(mine), address(theirs)))
            default:
                break
            }
        }
    }
}

extension WebRTCMedia: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let ice = IceCandidate(candidate: candidate.sdp, sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex)
        Task { @MainActor in self.onCandidate?(ice) }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        let state: MediaState
        switch newState {
        case .connected: state = .connected
        case .disconnected: state = .disconnected
        case .failed: state = .failed
        default: return
        }
        Task { @MainActor in self.onState?(state) }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
