import AVFoundation
import BubbleNet
import UIKit

/// Keeps the app running in the background while a linked browser needs this phone (contract §5.7). iOS lets an app run there only for a reason, and the
/// one we have without push is sound: silence, mixed with whatever else is playing. The App Store would not take that; there it has to be push.
@MainActor
final class BackgroundStay {
    var needed = false { didSet { if needed != oldValue { update() } } }
    var inBackground = false { didSet { if inBackground != oldValue { update() } } }
    /// A call has the sound to itself: what we set would be in the way of its microphone.
    private var inCall = false

    private var player: AVAudioPlayer?
    private var watch: Task<Void, Never>?
    private var task = UIBackgroundTaskIdentifier.invalid
    private var starts = 0

    /// For the diagnostics.
    var summary: String { "\(needed ? "needed" : "not needed"), started \(starts) times" }

    func callHasSound(_ taken: Bool) {
        inCall = taken
        // CallKit switched the sound off for the whole app, ours too if it was on again already.
        if !taken { player = nil }
        update()
    }

    /// A call can end before it ever had sound, and then nobody gives it back. Otherwise CallKit gets the time to do so.
    func callEnded() {
        guard inCall else { return }
        Task {
            try? await Task.sleep(for: .seconds(3))
            if inCall, Runtime.shared.model.call == nil { callHasSound(false) }
        }
    }

    private func update() {
        guard needed, inBackground, !inCall else { return stop() }
        guard watch == nil else { return play() }
        play()
        // Phone calls, alarms and WebRTC stop the sound, and not each of them says when it is over.
        watch = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(player?.isPlaying == true ? 10 : 2))
                if !Task.isCancelled { play() }
            }
        }
    }

    private func play() {
        guard player?.isPlaying != true else { return release() }
        // Until there is sound iOS gives us half a minute.
        if task == .invalid {
            task = UIApplication.shared.beginBackgroundTask { [weak self] in MainActor.assumeIsolated { self?.release() } }
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.silence)
            player.numberOfLoops = -1
            guard player.play() else { return }
            self.player = player
            starts += 1
            release()
        } catch {
            Problems.shared.note("Staying on for a browser", error)
        }
    }

    private func stop() {
        watch?.cancel()
        watch = nil
        release()
        guard let player else { return }
        player.stop()
        self.player = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        // As the app is without us; a call sets its own right after this.
        try? session.setCategory(.soloAmbient)
    }

    private func release() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }

    /// Ten seconds of nothing, as a WAV file: 8000 samples of 16 bits a second, one channel.
    private static let silence: Data = {
        let size: UInt32 = 160_000
        var data = Data()
        func add(_ text: String) { data.append(contentsOf: text.utf8) }
        func add<Number: FixedWidthInteger>(_ number: Number) { withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) } }
        add("RIFF"); add(size + 36); add("WAVEfmt "); add(UInt32(16)); add(UInt16(1)); add(UInt16(1))
        add(UInt32(8000)); add(UInt32(16_000)); add(UInt16(2)); add(UInt16(16)); add("data"); add(size)
        data.append(Data(count: Int(size)))
        return data
    }()
}
