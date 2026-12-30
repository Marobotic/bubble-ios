import BubbleCore

/// The network a call runs over.
public struct NetworkState: Equatable, Sendable {
    public var kind: CallQuality.Network
    /// Mobile data, or somebody's hotspot.
    public var isExpensive: Bool
    /// Low Data Mode.
    public var isConstrained: Bool

    public init(kind: CallQuality.Network = .other, isExpensive: Bool = false, isConstrained: Bool = false) {
        self.kind = kind
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }
}

/// The most our video may be.
public struct VideoLimit: Equatable, Sendable {
    /// The short side.
    public var height: Int
    public var framesPerSecond: Int
    public var kilobits: Int

    public init(height: Int, framesPerSecond: Int, kilobits: Int) {
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.kilobits = kilobits
    }
}

/// Our direction of the call over the last interval.
public struct LinkSample: Equatable, Sendable {
    /// 0…1
    public var loss: Double
    /// Seconds.
    public var roundTrip: Double
    /// Seconds.
    public var jitter: Double
    /// What WebRTC thinks it can send, kbit/s; nil while it does not know.
    public var available: Int?

    public init(loss: Double = 0, roundTrip: Double = 0, jitter: Double = 0, available: Int? = nil) {
        self.loss = loss
        self.roundTrip = roundTrip
        self.jitter = jitter
        self.available = available
    }

    public var level: CallQuality.Level {
        if loss > 0.1 || roundTrip > 0.6 || jitter > 0.1 { return .poor }
        if loss > 0.03 || roundTrip > 0.3 || jitter > 0.04 { return .fair }
        return .good
    }
}

/// Decides how good the video may be. WebRTC adapts within a step by itself; the ladder keeps it from
/// wanting too much, climbs back carefully, and stops the video when only the sound still fits.
public struct VideoLadder: Sendable {
    public struct Conditions: Equatable, Sendable {
        public var choice: VideoQuality
        public var network: NetworkState
        /// The largest picture the other side wants.
        public var theirMaxHeight: Int
        /// This phone can make 1080p right now (camera, video chip, not too hot).
        public var canSend1080: Bool
        /// Never leaves the network both phones are in, see `MediaPath`.
        public var direct: Bool

        public init(choice: VideoQuality = .auto, network: NetworkState = NetworkState(kind: .wifi),
                    theirMaxHeight: Int = 1080, canSend1080: Bool = true, direct: Bool = false) {
            self.choice = choice
            self.network = network
            self.theirMaxHeight = theirMaxHeight
            self.canSend1080 = canSend1080
            self.direct = direct
        }

        /// Nothing between the phones but one router, and it costs nobody anything.
        var isHome: Bool { direct && !isMobile && !network.isConstrained }
        var isMobile: Bool { network.kind == .cellular || network.isExpensive }

        /// The largest picture we want, in either direction; for `call.state`. The same steps as on Android, except
        /// roaming: iOS does not tell apps about it.
        public var myMaxHeight: Int {
            if choice == .saver || network.isConstrained { return VideoLadder.saverHeight }
            if !isMobile { return 1080 }
            // Somebody's hotspot is mobile data twice.
            return network.kind == .cellular || choice == .best ? 720 : 540
        }
    }

    public static let saverHeight = 360
    /// For somebody who does not say what they want: an older build.
    public static let unknownHeight = 720

    private struct Rung {
        let limit: VideoLimit
        /// Below this much bandwidth the step does not hold.
        let needs: Int
    }

    // `needs` of a step stays under what WebRTC can find out while it sends the step below.
    private static let rungs = [
        Rung(limit: VideoLimit(height: 180, framesPerSecond: 15, kilobits: 150), needs: 60),
        Rung(limit: VideoLimit(height: 360, framesPerSecond: 24, kilobits: 500), needs: 200),
        Rung(limit: VideoLimit(height: 540, framesPerSecond: 30, kilobits: 1000), needs: 600),
        Rung(limit: VideoLimit(height: 720, framesPerSecond: 30, kilobits: 2000), needs: 1200),
        Rung(limit: VideoLimit(height: 1080, framesPerSecond: 30, kilobits: 4000), needs: 2400)
    ]

    /// Good samples in a row before a step up.
    private static let climbAfter = 3
    /// The same before a paused video is tried again.
    private static let resumeAfter = 5

    /// Nil until the first look: it starts with what the network lets hope for.
    private var chosen: Int?
    public private(set) var isPaused = false
    private var good = 0
    private var bad = 0
    private var sinceUp = 0
    /// It has not fallen yet: on Wi-Fi a step up needs one good look then, not three.
    private var opening = true
    private var looks = 0
    // Each failed try doubles its wait.
    private var climbWait = climbAfter
    private var resumeWait = resumeAfter

    public init() {}

    /// Mobile data gets 60 % of the bits, unless the user wants the best.
    private static func share(_ conditions: Conditions) -> Double {
        conditions.isMobile && conditions.choice != .best ? 0.6 : 1
    }

    /// 720p at home, 540p on other Wi-Fi, 360p on mobile data.
    private static func first(_ conditions: Conditions) -> Int { conditions.isHome ? 3 : conditions.isMobile ? 1 : 2 }

    /// One router carries more than the usual share: noise in a dark room costs bits.
    private static func bits(_ conditions: Conditions) -> Double { conditions.isHome ? 1.5 : share(conditions) }

    /// What WebRTC's estimate begins with, in kbit/s: on Wi-Fi, and when the way has turned out to be a direct one. By itself it would be 300. The same on Android.
    public static let wifiKilobits = 1500, homeKilobits = 3000

    /// Too little for the best picture that both sides could have, although all is well: then the estimate has seen how little was sent, not what the network carries. WebRTC does not find
    /// out by itself and keeps the picture small. At home it is simply told again.
    public static func isStuck(_ sample: LinkSample, _ conditions: Conditions) -> Bool {
        sample.level == .good && sample.loss < 0.01 && sample.available.map { $0 < rungs[ceiling(conditions)].needs } == true
    }

    private static func ceiling(_ conditions: Conditions) -> Int {
        var height = min(conditions.myMaxHeight, conditions.theirMaxHeight)
        if !conditions.canSend1080 { height = min(height, 720) }
        // At least something, also when the other side asks for less than we have.
        return rungs.lastIndex { $0.limit.height <= height } ?? 0
    }

    /// nil while the video is paused.
    public func limit(_ conditions: Conditions) -> VideoLimit? {
        guard !isPaused else { return nil }
        var limit = Self.rungs[min(chosen ?? Self.first(conditions), Self.ceiling(conditions))].limit
        limit.kilobits = Int(Double(limit.kilobits) * Self.bits(conditions))
        return limit
    }

    /// Once per interval, with what happened in it.
    public mutating func update(_ sample: LinkSample, _ conditions: Conditions) {
        let share = Self.share(conditions)
        func holds(_ index: Int) -> Bool {
            sample.available.map { Double($0) >= Double(Self.rungs[index].needs) * share } ?? true
        }
        let ceiling = Self.ceiling(conditions)
        var rung = min(chosen ?? Self.first(conditions), ceiling)
        // The way has turned out to be a direct one.
        if opening && conditions.isHome { rung = max(rung, min(Self.first(conditions), ceiling)) }
        defer { chosen = rung }
        looks += 1
        // The estimate is still on its way up then; packets that get lost count all the same.
        let early = conditions.isHome && looks <= 3
        sinceUp += 1
        good = sample.level == .good ? good + 1 : 0

        if isPaused {
            guard good >= resumeWait else { return }
            isPaused = false
            rung = 0
            (good, bad, sinceUp) = (0, 0, 0)
            resumeWait = min(resumeWait * 2, 30)
            return
        }

        if sample.level == .poor || !holds(rung) && !early {
            good = 0
            bad += 1
            if rung == 0 {
                opening = false
                if bad >= 3 { isPaused = true }
            } else if sample.level == .poor || bad >= 2 {
                // Right down to what fits.
                opening = false
                rung = (0..<rung).last(where: holds) ?? 0
                if sinceUp <= 5 { climbWait = min(climbWait * 2, 24) }
                bad = 0
            }
            return
        }
        bad = 0
        if sinceUp > 15 { (climbWait, resumeWait) = (Self.climbAfter, Self.resumeAfter) }
        if good >= (opening && !conditions.isMobile && sample.available != nil ? 1 : climbWait), rung < ceiling, holds(rung + 1) {
            rung += 1
            (good, sinceUp) = (0, 0)
        }
    }
}

/// WebRTC's counters at one moment.
public struct MediaStats: Equatable, Sendable {
    // Received by us, sound and picture together, since the start.
    public var packetsReceived = 0
    public var packetsLost = 0
    public var framesReceived = 0
    public var framesDecoded = 0
    /// Of their picture alone.
    public var pictureBytes = 0
    /// Of what we sent, as the other side last reported: 0…1.
    public var theirLoss: Double?
    public var roundTrip: Double?
    public var jitter: Double?
    public var available: Int?
    /// Both directions.
    public var bytes = 0
    public var sending: CallQuality.Picture?
    public var receiving: CallQuality.Picture?
    /// The way it goes; nil while that is not known.
    public var path: MediaPath?
    /// They have an address in one of our networks.
    public var near = false
    /// Of the way itself, in seconds.
    public var pathRoundTrip: Double?
    // Of the sound alone, since the start; the jitter is now.
    public var soundReceived = 0
    public var soundLost = 0
    public var soundJitter = 0.0
    /// Seconds that all of it together has waited, and how much that was.
    public var soundWaited = 0.0
    public var soundPlayed = 0

    public init() {}
}

/// Turns counters into what happened since the last look.
public struct CallMeter: Sendable {
    private var last: MediaStats?
    private var stillFrames = 0
    /// Of the sound since the look before: 0…1, and ms.
    public private(set) var soundLoss = 0.0
    public private(set) var buffer: Int?
    /// Looks in a row in which their picture came, and could not be decoded.
    public private(set) var undecoded = 0

    public init() {}

    /// Their picture has stopped, although packets come: they paused it, or it does not get through.
    public var theirPictureStopped: Bool { stillFrames >= 2 }

    /// Our direction for the ladder, and the level of the whole call for the screen.
    public mutating func read(_ stats: MediaStats) -> (sample: LinkSample, level: CallQuality.Level) {
        defer { last = stats }
        let received = stats.packetsReceived - (last?.packetsReceived ?? 0)
        let lost = max(0, stats.packetsLost - (last?.packetsLost ?? 0))
        // Sound never stops, so an interval without a single packet is a tunnel. What the other side last
        // reported is old then.
        let silent = last != nil && received <= 0
        stillFrames = last != nil && stats.framesReceived == last?.framesReceived ? stillFrames + 1 : 0
        let came = stats.pictureBytes > (last?.pictureBytes ?? .max)
        undecoded = came && stats.framesDecoded == last?.framesDecoded ? undecoded + 1 : 0

        let heard = stats.soundReceived - (last?.soundReceived ?? 0), missed = max(0, stats.soundLost - (last?.soundLost ?? 0))
        soundLoss = heard + missed > 0 ? Double(missed) / Double(heard + missed) : 0
        let played = stats.soundPlayed - (last?.soundPlayed ?? 0)
        buffer = played > 0 ? Int(((stats.soundWaited - (last?.soundWaited ?? 0)) * 1000 / Double(played)).rounded()) : nil

        let ours = LinkSample(loss: silent ? 1 : stats.theirLoss ?? 0, roundTrip: stats.roundTrip ?? 0,
                              jitter: stats.jitter ?? 0, available: stats.available)
        let total = received + lost
        let theirs = LinkSample(loss: total > 0 ? Double(lost) / Double(total) : 0)
        return (ours, min(ours.level, theirs.level))
    }
}
