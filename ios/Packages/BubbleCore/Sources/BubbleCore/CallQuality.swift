import Foundation

/// What the user wants from video: a setting, and a choice during a call.
public enum VideoQuality: String, Codable, Sendable, CaseIterable, Identifiable {
    /// As good as the network allows.
    case auto
    /// 360p at most.
    case saver
    /// The same, but mobile data is treated like Wi-Fi.
    case best

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .auto: return "Auto"
        case .saver: return "Data saver"
        case .best: return "Best"
        }
    }
}

/// How a call is doing right now, for the call screen.
public struct CallQuality: Hashable, Sendable {
    public enum Level: Int, Hashable, Sendable, Comparable {
        case poor, fair, good
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    public enum Network: String, Hashable, Sendable {
        case wifi = "Wi-Fi", cellular = "Mobile data", other = "Network"
    }

    /// One direction of the video.
    public struct Picture: Hashable, Sendable {
        /// The short side, as in "720p".
        public var height: Int
        public var framesPerSecond: Int
        /// "H265", "H264", …
        public var codec: String
        /// Done by the phone's video chip, not its processor; nil when unknown.
        public var hardware: Bool?

        public init(height: Int, framesPerSecond: Int, codec: String, hardware: Bool? = nil) {
            self.height = height
            self.framesPerSecond = framesPerSecond
            self.codec = codec
            self.hardware = hardware
        }

        /// "720p, 30 fps, H265"
        public var summary: String {
            "\(height)p, \(framesPerSecond) fps, \(codec)" + (hardware == false ? " (software)" : "")
        }
    }

    public var level: Level
    public var sending: Picture?
    public var receiving: Picture?
    public var network: Network
    /// Both directions, since the call connected.
    public var bytes: Int

    public init(level: Level = .good, sending: Picture? = nil, receiving: Picture? = nil,
                network: Network = .other, bytes: Int = 0) {
        self.level = level
        self.sending = sending
        self.receiving = receiving
        self.network = network
        self.bytes = bytes
    }
}
