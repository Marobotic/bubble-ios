import AVFoundation
import BubbleNet
import UIKit
import WebRTC

/// The phone's camera for a call. WebRTC has one of its own (`RTCCameraVideoCapturer`), but that puts the second camera beside the first when
/// they are switched: AVFoundation throws, on a queue where nobody can catch it, and the app is gone. See `CaptureGuard`.
final class Camera: RTCVideoCapturer, CameraHardware, @unchecked Sendable {
    /// Of `CameraSwitch`'s queue.
    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private let frames = DispatchQueue(label: "bubble.camera.frames", qos: .userInteractive)
    private let lock = NSLock()
    private var orientation = UIInterfaceOrientation.portrait
    private var lastFrame = Date.distantPast
    /// iOS has the camera: in the background, or for another app.
    private var isTaken = false
    private var watchers: [any NSObjectProtocol] = []
    private var restarted = Date.distantPast
    /// It should run and may not: `CameraSwitch.check`.
    @MainActor var onInterruption: (() -> Void)?

    private struct Missing: LocalizedError {
        var errorDescription: String? { "This camera is not there, or has no format for a call" }
    }

    @MainActor func watch() {
        guard watchers.isEmpty else { return }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        turned()
        func on(_ name: Notification.Name, _ act: @escaping @MainActor (Camera) -> Void) {
            watchers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { act(self) } }
            })
        }
        on(UIDevice.orientationDidChangeNotification) { $0.turned() }
        // iOS takes the camera away in the background and for other apps, and mostly gives it back by itself.
        // When it does not, `check` notices after some seconds without a picture.
        on(AVCaptureSession.wasInterruptedNotification) { $0.taken(true) }
        on(AVCaptureSession.interruptionEndedNotification) { $0.taken(false) }
        on(UIApplication.didBecomeActiveNotification) { $0.taken(false) }
        on(AVCaptureSession.runtimeErrorNotification) { camera in
            // Not again and again when it does not help.
            guard UIApplication.shared.applicationState == .active, Date.now.timeIntervalSince(camera.restarted) > 3 else { return }
            camera.restarted = .now
            camera.onInterruption?()
        }
    }

    @MainActor func unwatch() {
        guard !watchers.isEmpty else { return }
        for watcher in watchers { NotificationCenter.default.removeObserver(watcher) }
        watchers = []
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    @MainActor private func taken(_ taken: Bool) {
        if taken { Problems.shared.note("Camera: iOS has taken it for a while") }
        lock.withLock {
            isTaken = taken
            lastFrame = .now
        }
    }

    @MainActor private func turned() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let now = scene?.interfaceOrientation ?? .portrait
        lock.withLock { orientation = now == .unknown ? .portrait : now }
    }

    // MARK: CameraHardware

    /// A session can run and bring nothing. So it is the pictures that count.
    var isRunning: Bool { lock.withLock { isTaken || Date.now.timeIntervalSince(lastFrame) < 3 } }

    func stop() {
        guard let session else { return }
        do { try CaptureGuard.stop(session) } catch { Problems.shared.note("Camera, stopping", error) }
        // After trouble nothing of it is trusted, and a new one costs little.
        self.session = nil
        output = nil
    }

    func start(_ wish: CameraWish) throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: wish.front ? .front : .back),
              let choice = CameraFormat.best(device.formats.map(CameraFormat.init), height: wish.height) else { throw Missing() }
        if session == nil {
            let new = AVCaptureVideoDataOutput()
            new.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            new.setSampleBufferDelegate(self, queue: frames)
            session = try CaptureGuard.session(output: new)
            output = new
        }
        guard let session else { throw Missing() }
        try CaptureGuard.use(device, format: device.formats[choice.index],
                             fastest: CMTime(seconds: 1 / choice.fastest, preferredTimescale: 60_000),
                             slowest: CMTime(seconds: 1 / choice.slowest, preferredTimescale: 60_000), session: session)
        try CaptureGuard.start(session)
        lock.withLock { lastFrame = .now }
    }
}

extension Camera: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let picture = CMSampleBufferGetImageBuffer(sample) else { return }
        lock.withLock { lastFrame = .now }
        let front = (connection.inputPorts.first?.input as? AVCaptureDeviceInput)?.device.position == .front
        let rotation: RTCVideoRotation
        switch lock.withLock({ orientation }) {
        case .landscapeLeft: rotation = front ? ._0 : ._180
        case .landscapeRight: rotation = front ? ._180 : ._0
        case .portraitUpsideDown: rotation = ._270
        default: rotation = ._90
        }
        let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) * Double(NSEC_PER_SEC)
        delegate?.capturer(self, didCapture: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: picture), rotation: rotation, timeStampNs: Int64(time)))
    }
}

private extension CameraFormat {
    init(_ format: AVCaptureDevice.Format) {
        let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let kind = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        self.init(width: Int(size.width), height: Int(size.height),
                  rates: format.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate },
                  isPlain: kind == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || kind == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }
}
