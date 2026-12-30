import Foundation

// The camera of a call, without AVFoundation: which one, which of its formats, and what happens when it does not start. The app has the rest.

/// Which camera, and the short side of its picture.
public struct CameraWish: Equatable, Sendable {
    public var front: Bool
    public var height: Int

    public init(front: Bool, height: Int) {
        self.front = front
        self.height = height
    }
}

/// Something that a camera can deliver.
public struct CameraFormat: Equatable, Sendable {
    public var width: Int
    public var height: Int
    /// Frames a second. What lies between two ranges the camera does not take.
    public var rates: [ClosedRange<Double>]
    /// As it leaves the sensor it is something that the encoder takes: 4:2:0 with 8 bits, no HDR.
    public var isPlain: Bool

    public init(width: Int, height: Int, rates: [ClosedRange<Double>], isPlain: Bool) {
        self.width = width
        self.height = height
        self.rates = rates
        self.isPlain = isPlain
    }

    /// The closest in size that does 30 frames a second, and otherwise the closest that comes near it.
    /// `slowest`: in the dark each frame gets more light when there may be fewer of them; 24 still looks like moving.
    public static func best(_ all: [CameraFormat], height: Int) -> (index: Int, fastest: Double, slowest: Double)? {
        func range(_ format: CameraFormat) -> ClosedRange<Double>? {
            // The slowest one that does it: those for slow motion see less light.
            format.rates.filter { $0.contains(30) }.min { $0.upperBound < $1.upperBound } ?? format.rates.filter { $0.upperBound < 30 }.max { $0.upperBound < $1.upperBound }
        }
        func order(_ format: CameraFormat, _ rates: ClosedRange<Double>) -> (Int, Int, Double) {
            (rates.contains(30) ? 0 : 1, abs(format.width - height * 16 / 9) + abs(format.height - height), rates.upperBound)
        }
        return all.enumerated()
            .compactMap { index, format in format.isPlain ? range(format).map { (index, $0, order(format, $0)) } : nil }
            .min { $0.2 < $1.2 }
            .map { index, rates, _ in
                let fastest = min(30, rates.upperBound)
                return (index, fastest, min(fastest, max(24, rates.lowerBound)))
            }
    }
}

public protocol CameraHardware: AnyObject {
    /// Lets the camera go; it has stopped when this returns.
    func stop()
    /// Another size of the same camera needs no `stop` before.
    func start(_ wish: CameraWish) throws
    /// Pictures come, or iOS has the camera for a while and gives it back by itself.
    var isRunning: Bool { get }
}

/// One change at a time, each after the one before has ended, and only the last wish counts: two quick taps leave everything as it was.
/// When a camera does not start, the one before comes back.
public final class CameraSwitch: @unchecked Sendable {
    private let hardware: any CameraHardware
    private let queue = DispatchQueue(label: "bubble.camera", qos: .userInitiated)
    private let lock = NSLock()
    private var wished: CameraWish?
    /// On `queue` only.
    private var running: CameraWish?
    /// Repairs in a row that did not help.
    private var repairs = 0
    /// After a wish for a camera: what runs now. Nil when none could be had.
    private let changed: @Sendable (CameraWish?) -> Void

    public init(_ hardware: any CameraHardware, changed: @escaping @Sendable (CameraWish?) -> Void) {
        self.hardware = hardware
        self.changed = changed
    }

    /// What is wanted, or what came of it.
    public var wish: CameraWish? { lock.withLock { wished } }

    /// Nil lets the camera go.
    public func want(_ wish: CameraWish?) {
        lock.withLock { wished = wish }
        queue.async {
            self.repairs = 0
            self.settle()
        }
    }

    /// Now and then, and when iOS has given the camera back: one that should run and brings nothing starts anew. After three times in vain it is given up,
    /// and `changed` says so.
    public func check() {
        queue.async {
            guard let wish = self.wish else { return }
            if self.running != nil, self.hardware.isRunning {
                self.repairs = 0
                return
            }
            self.hardware.stop()
            self.running = nil
            self.repairs += 1
            if self.repairs <= 3 {
                self.settle(patient: true)
            } else {
                self.lock.withLock { if self.wished == wish { self.wished = nil } }
                self.changed(nil)
            }
        }
    }

    /// `patient`: a failure is not the end yet, the next `check` tries again.
    private func settle(patient: Bool = false) {
        let wish = self.wish
        guard wish != running else { return }
        let before = running
        if before != nil, wish?.front != before?.front { hardware.stop() }
        running = nil
        guard let wish else { return }
        for next in [wish, before].compactMap({ $0 }) {
            do {
                try hardware.start(next)
                running = next
                break
            } catch {
                Problems.shared.note("Camera", error)
                hardware.stop()
            }
        }
        if patient, running == nil { return }
        // Unless something else is wanted by now, what runs is what was wanted: the next tap goes on from there.
        let settled = running
        lock.withLock { if wished == wish { wished = settled } }
        changed(settled)
    }
}
