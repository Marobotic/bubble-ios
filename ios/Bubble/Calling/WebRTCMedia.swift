import AVFoundation
import BubbleCore
import BubbleNet
import UIKit
import WebRTC

/// One call's peer connection, camera and video views.
@MainActor
final class WebRTCMedia: NSObject, CallMedia {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    var onCandidate: ((IceCandidate) -> Void)?
    var onState: ((MediaState) -> Void)?

    let localView = RTCMTLVideoView()
    let remoteView = RTCMTLVideoView()

    private var connection: RTCPeerConnection?
    private var audioTrack: RTCAudioTrack?
    private var videoTrack: RTCVideoTrack?
    private var remoteTrack: RTCVideoTrack?
    private var capturer: RTCCameraVideoCapturer?
    private var front = true
    private var muted = false
    private var held = false
    private var videoOn = false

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
        source.adaptOutputFormat(toWidth: 1280, height: 720, fps: 30)
        let picture = Self.factory.videoTrack(with: source, trackId: "video")
        connection.add(picture, streamIds: ["bubble"])
        videoTrack = picture
        capturer = RTCCameraVideoCapturer(delegate: source)
        localView.videoContentMode = .scaleAspectFill
        remoteView.videoContentMode = .scaleAspectFill
        picture.add(localView)
        videoOn = video
        picture.isEnabled = video
        if video { capture() }
    }

    func offer(restart: Bool) async throws -> String {
        guard let connection else { throw BubbleError.unavailable }
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: restart ? [kRTCMediaConstraintsIceRestart: kRTCMediaConstraintsValueTrue] : nil,
            optionalConstraints: nil)
        let offer = try await connection.offer(for: constraints)
        try await connection.setLocalDescription(offer)
        return offer.sdp
    }

    func answer(to offer: String) async throws -> String {
        guard let connection else { throw BubbleError.unavailable }
        if connection.signalingState == .haveLocalOffer {
            try await connection.setLocalDescription(RTCSessionDescription(type: .rollback, sdp: ""))
        }
        try await connection.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer))
        let answer = try await connection.answer(for: plain)
        try await connection.setLocalDescription(answer)
        showRemote()
        return answer.sdp
    }

    func apply(answer: String) async throws {
        guard let connection else { throw BubbleError.unavailable }
        try await connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
        showRemote()
    }

    private func showRemote() {
        guard remoteTrack == nil,
              let track = connection?.transceivers.first(where: { $0.mediaType == .video })?.receiver.track as? RTCVideoTrack
        else { return }
        remoteTrack = track
        track.add(remoteView)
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
            capturer?.stopCapture()
        }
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

    /// The camera format closest to 720p, at up to 30 frames a second.
    private func capture() {
        let position: AVCaptureDevice.Position = front ? .front : .back
        func distance(_ format: AVCaptureDevice.Format) -> Int32 {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return abs(size.width - 1280) + abs(size.height - 720)
        }
        guard let device = RTCCameraVideoCapturer.captureDevices().first(where: { $0.position == position }),
              let format = RTCCameraVideoCapturer.supportedFormats(for: device).min(by: { distance($0) < distance($1) })
        else { return }
        let fastest = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        capturer?.startCapture(with: device, format: format, fps: Int(min(fastest, 30)))
        localView.transform = CGAffineTransform(scaleX: front ? -1 : 1, y: 1)
    }

    func close() {
        capturer?.stopCapture()
        capturer = nil
        videoTrack?.remove(localView)
        remoteTrack?.remove(remoteView)
        connection?.close()
        connection = nil
        audioTrack = nil
        videoTrack = nil
        remoteTrack = nil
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
