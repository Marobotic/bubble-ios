import BubbleCore
import Foundation

// CONTRACT.md on the wire. Flat structs: one shape for every frame, one for every durable event.

public struct WireAttachment: Codable, Equatable, Sendable {
    public var id: String
    public var mime: String
    public var size: Int
    public var name: String?
    public var w: Int?
    public var h: Int?
    public var durMs: Int?

    public init(_ attachment: Attachment) {
        id = attachment.id
        mime = attachment.mime
        size = attachment.size
        name = attachment.name
        w = attachment.width
        h = attachment.height
        durMs = attachment.durationMs
    }

    public var model: Attachment {
        Attachment(id: id, mime: mime, size: size, name: name, width: w, height: h, durationMs: durMs)
    }
}

public struct SessionDescription: Codable, Equatable, Sendable {
    public var type: String
    public var sdp: String

    public init(type: String, sdp: String) {
        self.type = type
        self.sdp = sdp
    }
}

public struct IceCandidate: Codable, Equatable, Sendable {
    public var candidate: String
    public var sdpMid: String?
    public var sdpMLineIndex: Int32?

    public init(candidate: String, sdpMid: String?, sdpMLineIndex: Int32?) {
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
    }
}

/// A durable event (§5.2).
public struct WireEvent: Codable, Equatable, Sendable {
    public var k: String
    public var id: String?
    public var conv: String?
    public var from: String?
    /// Of `number.changed`: what `from` wrote from before.
    public var was: String?
    public var ts: Int64?
    public var text: String?
    public var attachments: [WireAttachment]?
    public var replyTo: String?
    public var msg: String?
    public var emoji: String?
    public var kind: String?
    public var upTo: String?
    public var name: String?
    public var members: [String]?
    public var by: String?
    public var change: String?
    public var callId: String?
    public var video: Bool?
    public var number: String?
    public var avatar: String?
    public var claimId: String?
    public var provisional: Bool?
    /// Of `blocked`: what somebody sent whom I have blocked.
    public var ev: Inner?

    /// A struct cannot hold itself.
    public indirect enum Inner: Codable, Equatable, Sendable {
        case event(WireEvent)

        public init(from decoder: any Decoder) throws { self = .event(try WireEvent(from: decoder)) }

        public func encode(to encoder: any Encoder) throws { try event.encode(to: encoder) }

        var event: WireEvent {
            switch self { case .event(let event): return event }
        }
    }
}

/// The `data` of a bridge frame (§5.7): each operation has its own shape.
public enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), int(Int64), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let int = try? value.decode(Int64.self) { self = .int(int) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([JSONValue].self) { self = .array(array) }
        else { self = .object(try value.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .int(let int): try value.encode(int)
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }

    init(_ value: some Encodable) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    func decoded<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

/// A socket frame, either direction (§5).
public struct Frame: Codable, Equatable, Sendable {
    public var t: String
    public var rid: String?
    public var seq: Int?
    public var ev: WireEvent?
    public var id: String?
    public var conv: String?
    public var text: String?
    public var attachments: [WireAttachment]?
    public var replyTo: String?
    public var msg: String?
    public var emoji: String?
    public var kind: String?
    public var upTo: String?
    public var on: Bool?
    public var from: String?
    public var fromDevice: String?
    public var ts: Int64?
    public var code: String?
    public var message: String?
    public var callId: String?
    public var to: String?
    public var video: Bool?
    public var muted: Bool?
    public var sdp: SessionDescription?
    public var candidate: IceCandidate?
    public var reason: String?
    /// In `call.state`: what the sender chose, and the most it can show or afford.
    public var quality: String?
    public var maxHeight: Int?
    /// In `call.state`: the camera is on, but the sender's network carries no picture. Left out when it does.
    public var videoPaused: Bool?
    // The bridge to linked browsers (§5.7): `bridge.req`, `bridge.res`, `bridge.push`, `link.webs`.
    public var reqId: String?
    public var fromWeb: String?
    public var op: String?
    public var ok: Bool?
    public var data: JSONValue?
    public var event: String?
    public var devices: [LinkedBrowser]?

    public init(_ t: String,_ fill: (inout Frame) -> Void = { _ in }) {
        self.t = t
        fill(&self)
    }

    public static func parse(_ text: String) -> Frame? {
        try? JSONDecoder().decode(Frame.self, from: Data(text.utf8))
    }

    public func json() throws -> String {
        var data = try JSONEncoder().encode(self)
        // Removing a reaction is an explicit null; the server refuses an omitted key.
        if t == "react", emoji == nil, var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object["emoji"] = NSNull()
            data = try JSONSerialization.data(withJSONObject: object)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

extension Date {
    init(milliseconds: Int64) { self.init(timeIntervalSince1970: Double(milliseconds) / 1000) }
}

/// What the server calls a group, as the app's thread. `members` includes me on the wire.
func groupThread(conv: String, name: String?, members: [String], ts: Int64, me: PhoneNumber) -> ChatThread {
    let numbers = members.compactMap { PhoneNumber(e164: $0) }
    var thread = ChatThread(id: conv, members: numbers.filter { $0 != me }, groupName: name, isGroup: true,
                            lastActivity: Date(milliseconds: ts))
    thread.left = !numbers.contains(me)
    return thread
}

extension WireEvent {
    /// nil for a kind or a shape this app does not know: it is acknowledged and dropped.
    public func transportEvent(me: PhoneNumber) -> TransportEvent? {
        let sender = from.flatMap { PhoneNumber(e164: $0) }
        let date = Date(milliseconds: ts ?? 0)
        switch k {
        case "msg":
            guard let id, let conv, let sender else { return nil }
            return .message(Message(id: id, threadID: conv, from: sender == me ? nil : sender, date: date,
                                    text: text ?? "", attachments: (attachments ?? []).map(\.model), replyTo: replyTo))
        case "msg.edit":
            guard let id, let conv, let text else { return nil }
            return .edited(id: id, threadID: conv, text: text)
        case "msg.unsend":
            guard let id, let conv else { return nil }
            return .unsent(id: id, threadID: conv)
        case "react":
            guard let msg, let conv, let sender else { return nil }
            return .reaction(messageID: msg, threadID: conv, from: sender, emoji: emoji)
        case "receipt":
            guard let conv, let sender, let upTo, let kind = self.kind.flatMap(ReceiptKind.init(rawValue:)) else { return nil }
            return .receipt(threadID: conv, from: sender, kind: kind, upTo: upTo, date: date)
        case "group":
            guard let conv, let members, let change, let by = self.by.flatMap({ PhoneNumber(e164: $0) }) else { return nil }
            return .group(groupThread(conv: conv, name: name, members: members, ts: ts ?? 0, me: me),
                          change: change, by: by, date: date)
        case "call.missed":
            guard let callId, let sender else { return nil }
            return .missedCall(id: callId, from: sender, video: video ?? false, date: date)
        case "profile":
            guard let number = self.number.flatMap({ PhoneNumber(e164: $0) }) else { return nil }
            return .profile(BubbleUser(number: number, name: name))
        case "number.changed":
            guard let sender, let was = was.flatMap({ PhoneNumber(e164: $0) }), was != sender else { return nil }
            return .numberChanged(was: was, now: sender, threadID: conv, date: date)
        case "number.unlinked":
            guard let number = self.number.flatMap({ PhoneNumber(e164: $0) }) else { return nil }
            return .numberEnded(number, date: date)
        default:
            return nil
        }
    }
}
