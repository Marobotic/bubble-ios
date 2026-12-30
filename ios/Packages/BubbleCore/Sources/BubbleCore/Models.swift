import Foundation

public struct Contact: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var givenName: String
    public var familyName: String
    public var numbers: [LabeledNumber]
    public var photo: Data?

    public struct LabeledNumber: Hashable, Codable, Sendable {
        public var label: String
        /// As saved in the address book.
        public var raw: String
        /// nil when the raw string is not a full phone number.
        public var number: PhoneNumber?
        /// Not in the address book: see `Contact.with(_:)`.
        public var isLent = false
        /// Equal for two spellings of the same number, also a short or local one. This is what gets dialled.
        public var address: String { number?.e164 ?? Numbers.address(raw) }

        public init(label: String, raw: String, region: String = Numbers.deviceRegion) {
            self.label = label
            self.raw = raw
            self.number = Numbers.normalize(raw, region: region)
        }
    }

    public init(id: String = UUID().uuidString.lowercased(), givenName: String, familyName: String = "",
                numbers: [LabeledNumber] = [], photo: Data? = nil) {
        self.id = id
        self.givenName = givenName
        self.familyName = familyName
        self.numbers = numbers
        self.photo = photo
    }

    public var name: String {
        let full = [givenName, familyName].filter { !$0.isEmpty }.joined(separator: " ")
        return full.isEmpty ? (numbers.first?.raw ?? "No name") : full
    }
}

public struct Attachment: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case photo, video, audio, file }

    public var id: String
    public var mime: String
    public var size: Int
    public var name: String?
    public var width: Int?
    public var height: Int?
    public var durationMs: Int?
    /// Local file, or a remote URL the viewer streams from (never wait for the whole download).
    public var url: URL?

    public init(id: String = UUID().uuidString.lowercased(), mime: String, size: Int = 0, name: String? = nil,
                width: Int? = nil, height: Int? = nil, durationMs: Int? = nil, url: URL? = nil) {
        self.id = id
        self.mime = mime
        self.size = size
        self.name = name
        self.width = width
        self.height = height
        self.durationMs = durationMs
        self.url = url
    }

    public var kind: Kind {
        if mime.hasPrefix("image/") { return .photo }
        if mime.hasPrefix("video/") { return .video }
        if mime.hasPrefix("audio/") { return .audio }
        return .file
    }
}

/// One per person per message.
public struct Reaction: Hashable, Codable, Sendable {
    /// nil = me.
    public var from: PhoneNumber?
    public var emoji: String

    public init(from: PhoneNumber?, emoji: String) {
        self.from = from
        self.emoji = emoji
    }
}

public struct Message: Identifiable, Hashable, Codable, Sendable {
    public enum Status: String, Codable, Sendable { case sending, sent, delivered, read, failed }

    public var id: String
    public var threadID: String
    /// nil = me.
    public var from: PhoneNumber?
    public var date: Date
    public var text: String
    public var attachments: [Attachment]
    public var reactions: [Reaction]
    public var replyTo: String?
    public var status: Status
    public var readAt: Date?
    public var edited: Bool
    public var unsent: Bool
    /// Set for "Alex left" style group lines; `text` holds the sentence.
    public var isSystem: Bool
    /// 0…1 while attachments are going up.
    public var uploadProgress: Double?
    /// The conversation it is in on the server. nil: `threadID`. Another one once somebody has changed numbers.
    public var conversation: String?

    public init(id: String = UUID().uuidString.lowercased(), threadID: String, from: PhoneNumber? = nil,
                date: Date = .now, text: String = "", attachments: [Attachment] = [], reactions: [Reaction] = [],
                replyTo: String? = nil, status: Status = .sent, readAt: Date? = nil, edited: Bool = false,
                unsent: Bool = false, isSystem: Bool = false) {
        self.id = id
        self.threadID = threadID
        self.from = from
        self.date = date
        self.text = text
        self.attachments = attachments
        self.reactions = reactions
        self.replyTo = replyTo
        self.status = status
        self.readAt = readAt
        self.edited = edited
        self.unsent = unsent
        self.isSystem = isSystem
    }

    public var isMine: Bool { from == nil }

    /// One line for the thread list and quoted bubbles.
    public var preview: String {
        if unsent { return "Unsent message" }
        if !text.isEmpty { return text }
        switch attachments.first?.kind {
        case .photo: return attachments.count > 1 ? "\(attachments.count) photos" : "Photo"
        case .video: return "Video"
        case .audio: return "Audio message"
        case .file: return attachments.first?.name ?? "File"
        case nil: return ""
        }
    }
}

/// A conversation (not called `Thread`: that is taken by Foundation). One per person or group.
public struct ChatThread: Identifiable, Hashable, Codable, Sendable {
    /// Conversation id from CONTRACT.md §3: `d:<a>,<b>` or `g:<uuid>`. It stays when somebody goes on from another number; whoever has
    /// a number after them gets one with an ending, `d:<a>,<b>#<time>`.
    public var id: String
    /// Everyone except me; for one person the number they have now. Nobody when that is gone and they have no other.
    public var members: [PhoneNumber]
    public var groupName: String?
    public var isGroup: Bool
    /// False: the other number has no Bubble; the UI offers a text message instead.
    public var bubbleAvailable: Bool
    public var lastMessage: Message?
    public var lastActivity: Date
    public var unread: Int
    public var muted: Bool
    public var pinned: Bool
    /// A group I am no longer in, or somebody whose number is gone: history stays, nothing can be sent.
    public var left = false
    /// A group that somebody blocked has put me in: out of sight until somebody else writes there.
    public var hiddenBy: PhoneNumber?

    public init(id: String, members: [PhoneNumber], groupName: String? = nil, isGroup: Bool = false,
                bubbleAvailable: Bool = true, lastMessage: Message? = nil, lastActivity: Date = .now,
                unread: Int = 0, muted: Bool = false, pinned: Bool = false) {
        self.id = id
        self.members = members
        self.groupName = groupName
        self.isGroup = isGroup
        self.bubbleAvailable = bubbleAvailable
        self.lastMessage = lastMessage
        self.lastActivity = lastActivity
        self.unread = unread
        self.muted = muted
        self.pinned = pinned
    }

    public static func directID(_ a: PhoneNumber, _ b: PhoneNumber) -> String {
        "d:" + [a.e164, b.e164].sorted().joined(separator: ",")
    }
}

public struct CallLogEntry: Identifiable, Hashable, Codable, Sendable {
    public enum Direction: String, Codable, Sendable { case incoming, outgoing }

    public var id: String
    public var number: PhoneNumber
    public var video: Bool
    public var direction: Direction
    public var missed: Bool
    public var date: Date
    public var duration: TimeInterval
    /// The call goes on. An entry that still says so when the app starts was cut off: `duration` is as far as it is known.
    public var isOpen: Bool?

    public init(id: String = UUID().uuidString.lowercased(), number: PhoneNumber, video: Bool = false,
                direction: Direction, missed: Bool = false, date: Date = .now, duration: TimeInterval = 0, isOpen: Bool? = nil) {
        self.id = id
        self.number = number
        self.video = video
        self.direction = direction
        self.missed = missed
        self.date = date
        self.duration = duration
        self.isOpen = isOpen
    }
}

public struct ActiveCall: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case dialing, ringing, connecting
        case connected(since: Date)
        case ended(reason: String)
    }

    public var id: String
    public var peer: PhoneNumber
    public var direction: CallLogEntry.Direction
    public var state: State
    public var muted: Bool
    public var speaker: Bool
    public var videoOn: Bool
    public var frontCamera: Bool
    public var remoteVideoOn: Bool
    /// They are muted, or have put the call on hold.
    public var remoteMuted = false
    /// CallKit holds a Bubble call when a phone call comes in.
    public var onHold = false
    /// The camera and the video views exist.
    public var mediaReady = false
    /// nil until the first measurement.
    public var quality: CallQuality?
    /// What I chose for this call.
    public var videoQuality = VideoQuality.auto
    /// My picture is not sent because the network only carries the sound. It comes back by itself.
    public var videoPaused = false
    /// The same on their side: the camera is on, but no picture arrives.
    public var remoteVideoPaused = false

    /// A picture is on the screen, theirs or mine.
    public var showsVideo: Bool { videoOn || remoteVideoOn }

    public init(id: String = UUID().uuidString.lowercased(), peer: PhoneNumber, direction: CallLogEntry.Direction = .outgoing,
                state: State = .dialing, muted: Bool = false, speaker: Bool = false, videoOn: Bool = false,
                frontCamera: Bool = true, remoteVideoOn: Bool = false) {
        self.id = id
        self.peer = peer
        self.direction = direction
        self.state = state
        self.muted = muted
        self.speaker = speaker
        self.videoOn = videoOn
        self.frontCamera = frontCamera
        self.remoteVideoOn = remoteVideoOn
    }
}

public struct Profile: Hashable, Sendable {
    public var number: PhoneNumber
    public var name: String
    public var photo: Data?
    /// The network has proven the number. An iPhone cannot do that by itself: it does not see its incoming calls.
    public var confirmed: Bool

    public init(number: PhoneNumber, name: String = "", photo: Data? = nil, confirmed: Bool = false) {
        self.number = number
        self.name = name
        self.photo = photo
        self.confirmed = confirmed
    }
}
