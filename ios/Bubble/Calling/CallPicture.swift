import AVKit
import UIKit
import WebRTC

/// Their picture in a small window over other apps. It opens by itself when Bubble is left while they are on the screen, and goes when Bubble is back.
@MainActor
final class CallPicture: NSObject {
    private let track: RTCVideoTrack
    private let screen = PictureScreen(view: PictureScreen.View())
    private let content = AVPictureInPictureVideoCallViewController()
    private var controller: AVPictureInPictureController?
    private var watcher: (any NSObjectProtocol)?

    /// `source`: where their picture is in the app.
    init?(track: RTCVideoTrack, source: UIView) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return nil }
        self.track = track
        super.init()
        content.preferredContentSize = CGSize(width: 9, height: 16)
        screen.view.frame = content.view.bounds
        screen.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        content.view.addSubview(screen.view)
        screen.onSize = { [weak self] size in self?.content.preferredContentSize = size }
        let controller = AVPictureInPictureController(contentSource: .init(activeVideoCallSourceView: source, contentViewController: content))
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        self.controller = controller
        watcher = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.controller?.stopPictureInPicture() }
        }
    }

    func close() {
        track.remove(screen)
        controller?.stopPictureInPicture()
        controller = nil
        if let watcher { NotificationCenter.default.removeObserver(watcher) }
        watcher = nil
    }
}

extension CallPicture: AVPictureInPictureControllerDelegate {
    // It only costs something while it is there.
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { track.add(screen) }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { track.remove(screen) }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: any Error) {
        MainActor.assumeIsolated { track.remove(screen) }
    }

    /// The call screen is still there.
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        done(true)
    }
}

/// WebRTC's own view draws with Metal, which stops in the background. This one hands the frames to the system.
private final class PictureScreen: NSObject, RTCVideoRenderer, @unchecked Sendable {
    final class View: UIView {
        let picture = AVSampleBufferDisplayLayer()
        var turn = CGFloat.zero { didSet { setNeedsLayout() } }

        override init(frame: CGRect) {
            super.init(frame: frame)
            picture.videoGravity = .resizeAspectFill
            layer.addSublayer(picture)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let lies = abs(sin(turn)) > 0.5
            picture.bounds = CGRect(origin: .zero, size: lies ? CGSize(width: bounds.height, height: bounds.width) : bounds.size)
            picture.position = CGPoint(x: bounds.midX, y: bounds.midY)
            picture.setAffineTransform(CGAffineTransform(rotationAngle: turn))
            CATransaction.commit()
        }
    }

    let view: View
    @MainActor var onSize: ((CGSize) -> Void)?
    /// Of the thread that brings the frames.
    private var shown = CGSize.zero
    private var rotation = RTCVideoRotation._0

    init(view: View) {
        self.view = view
        super.init()
    }

    func setSize(_ size: CGSize) {}

    // shortcut: only frames of the video chip (H.264, H.265). VP8, which is left when a phone has no H.264, stays black here; it would have to be converted.
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let pixels = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return }
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let notes = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            notes.first?[kCMSampleAttachmentKey_DisplayImmediately as String] = true
        }
        let turned = frame.rotation, lies = turned == ._90 || turned == ._270
        let size = lies ? CGSize(width: CGFloat(frame.height), height: CGFloat(frame.width)) : CGSize(width: CGFloat(frame.width), height: CGFloat(frame.height))
        let isNew = size != shown || turned != rotation
        (shown, rotation) = (size, turned)
        DispatchQueue.main.async { [self] in
            if isNew {
                view.turn = CGFloat(turned.rawValue) * .pi / 180
                onSize?(size)
            }
            if view.picture.status == .failed { view.picture.flush() }
            view.picture.enqueue(sample)
        }
    }
}
