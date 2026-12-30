import BubbleCore
import Foundation

// How long a word takes to the other phone, and what can be done about it while a call runs. The same as `Delay.kt` on Android.

/// The way the packets go. Types as in ICE: host, srflx and prflx (through a router), relay.
public struct MediaPath: Hashable, Sendable {
    public var local: String
    public var remote: String
    public var transport: String
    /// Never leaves the network both phones are in.
    public var direct: Bool

    public init(local: String, remote: String, transport: String, direct: Bool) {
        self.local = local
        self.remote = remote
        self.transport = transport
        self.direct = direct
    }

    public var words: String { "\(local) to \(remote) over \(transport)" + (direct ? ", direct" : "") }
}

/// Two addresses in one home network, as far as that can be told: the same /24 of the private ones, or the same /64.
public func sameNetwork(_ a: String, _ b: String) -> Bool {
    func four(_ text: String) -> [UInt8]? {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }
    func six(_ text: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, String(text.prefix { $0 != "%" }), &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }
    if let x = four(a), let y = four(b) {
        let home = x[0] == 10 || x[0] == 192 && x[1] == 168 || x[0] == 172 && (16...31).contains(x[1])
        return home && x.prefix(3) == y.prefix(3)
    }
    guard let x = six(a), let y = six(b), !(x[0] == 0xFE && x[1] & 0xC0 == 0x80) else { return false }
    return x.prefix(8) == y.prefix(8)
}

/// The round trips of a call so far, in ms.
struct RoundTrips {
    private(set) var min = 0
    private(set) var max = 0
    private var sum = 0
    private var count = 0
    var average: Int { count == 0 ? 0 : sum / count }

    mutating func add(_ ms: Int) {
        min = count == 0 ? ms : Swift.min(min, ms)
        max = Swift.max(max, ms)
        sum += ms
        count += 1
    }
}

/// Whether we ask them for quick sound: a packet every 10 ms instead of 20, which is there 10 ms sooner. Twice as many packets, so only on the
/// direct way through one network and while that carries them well. It is for the direction we hear, because what arrives is what we can judge.
struct Pace {
    private(set) var quick = false
    private var good = 0
    private var bad = 0
    private var wait: TimeInterval = 60
    private var notBefore = Date.distantPast

    /// `loss` 0…1 and `jitter` in seconds, of the sound since the last look. True when it has changed: that has to be said in a new offer.
    mutating func step(direct: Bool, loss: Double, jitter: Double, roundTrip: Double, now: Date) -> Bool {
        good = direct && loss < 0.01 && jitter < 0.02 && roundTrip < 0.15 ? good + 1 : 0
        bad = loss >= 0.03 || jitter >= 0.04 ? bad + 1 : 0
        if quick && (!direct || bad >= 2) {
            quick = false
            // Not to and fro: what went wrong once gets a longer rest each time.
            if direct {
                notBefore = now + wait
                wait = min(wait * 2, 480)
            }
            return true
        }
        guard !quick, good >= 3, now >= notBefore else { return false }
        quick = true
        return true
    }
}

/// Both phones are in one network and the call goes through the router's outside or a relay all the same. WebRTC takes the direct way by itself
/// whenever that works, but it stops trying after some seconds, and the direct way can open later: iOS asks first whether Bubble may reach the
/// local network. So a few times, further and further apart, all ways are tried anew; the call goes on meanwhile.
struct Homing {
    static let waits: [TimeInterval] = [8, 20, 60]
    private var since: Date?
    private var tries = 0

    mutating func due(near: Bool, direct: Bool, now: Date) -> Bool {
        guard near, !direct else {
            since = nil
            return false
        }
        let from = since ?? now
        since = from
        guard tries < Self.waits.count, now.timeIntervalSince(from) >= Self.waits[tries] else { return false }
        tries += 1
        since = now
        return true
    }

    /// Another network: everything is new.
    mutating func moved() { self = Homing() }
}

/// What a description of the other side says about pictures.
public enum VideoLine {
    /// Whether we may send 1080p at 30. With H.264, which is what we send unless both have H.265, that is level 4. An Android phone says 3.1, which
    /// is 720p, and Apple's encoder then gives 13 frames a second. Their order says nothing: they may put first what we do not have.
    /// Without either it is VP8, and that is worked out in the processor.
    public static func carries1080(_ sdp: String, hevc: Bool) -> Bool {
        let lines = sdp.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard let start = lines.firstIndex(where: { $0.hasPrefix("m=video") }) else { return false }
        let mine = lines[(start + 1)...].prefix { !$0.hasPrefix("m=") }
        func payload(_ codec: String) -> Substring? {
            mine.first { $0.hasPrefix("a=rtpmap:") && $0.uppercased().contains(" \(codec)/") }?.dropFirst("a=rtpmap:".count).prefix { $0 != " " }
        }
        if hevc, payload("H265") != nil { return true }
        guard let number = payload("H264"), let format = mine.first(where: { $0.hasPrefix("a=fmtp:\(number) ") })?.lowercased(),
              let id = format.range(of: "profile-level-id=") else { return false }
        return Int(format[id.upperBound...].prefix(6).suffix(2), radix: 16) ?? 0 >= 0x28
    }
}

/// What a description says about the sound we want to get.
public enum SoundRequest {
    /// `quick`: a packet every 10 ms. Without a word it is 20.
    public static func apply(_ sdp: String, quick: Bool) -> String {
        var lines = sdp.components(separatedBy: "\r\n").filter { $0 != "a=ptime:10" }
        guard quick, let map = lines.firstIndex(where: { $0.hasPrefix("a=rtpmap:") && $0.lowercased().contains(" opus/48000") }) else {
            return lines.joined(separator: "\r\n")
        }
        let payload = lines[map].dropFirst("a=rtpmap:".count).prefix { $0 != " " }
        let last = lines.lastIndex { $0.hasPrefix("a=fmtp:\(payload) ") } ?? map
        lines.insert("a=ptime:10", at: last + 1)
        return lines.joined(separator: "\r\n")
    }
}
