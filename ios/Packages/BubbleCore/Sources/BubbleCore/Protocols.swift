import AVFoundation
import Foundation

// The seams between the screens and the engines.

// MARK: - Messages

public struct OutgoingMessage: Sendable {
    public var id: String
    public var text: String
    public var attachments: [Attachment]
    public var replyTo: String?

    public init(id: String = UUID().uuidString.lowercased(), text: String = "", attachments: [Attachment] = [], replyTo: String? = nil) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.replyTo = replyTo
    }
}

/// Local storage of conversations. The real one sits on top of `BubbleTransport`.
public protocol ThreadStore: AnyObject, Sendable {
    /// Newest first, pinned first.
    func threads() -> AsyncStream<[ChatThread]>
    /// Oldest first.
    func messages(in threadID: String) -> AsyncStream<[Message]>
    /// Who is typing right now.
    func typing(in threadID: String) -> AsyncStream<Set<PhoneNumber>>

    /// Finds or makes the conversation with these numbers (more than one = a group).
    func thread(with members: [PhoneNumber], groupName: String?) async throws -> ChatThread
    /// Returns once the message is in the thread as "sending"; progress arrives on `messages(in:)`.
    func send(_ message: OutgoingMessage, in threadID: String) async throws
    func retry(_ messageID: String, in threadID: String) async throws
    func react(_ emoji: String?, to messageID: String, in threadID: String) async throws
    func edit(_ messageID: String, in threadID: String, text: String) async throws
    func unsend(_ messageID: String, in threadID: String) async throws
    /// Removes it from this phone only.
    func deleteMessage(_ messageID: String, in threadID: String) async throws

    func markRead(_ threadID: String, sendReceipt: Bool) async
    func markUnread(_ threadID: String) async
    func setMuted(_ muted: Bool, threadID: String) async
    func setPinned(_ pinned: Bool, threadID: String) async
    func deleteThread(_ threadID: String) async
    func setTyping(_ typing: Bool, in threadID: String) async
    /// Messages whose text contains `query`.
    func search(_ query: String) async -> [Message]

    func renameGroup(_ threadID: String, to name: String) async throws
    func addMembers(_ members: [PhoneNumber], to threadID: String) async throws
    func leaveGroup(_ threadID: String) async throws

    /// Who has several numbers.
    func people() -> AsyncStream<SamePerson>
}

public extension ThreadStore {
    func people() -> AsyncStream<SamePerson> { AsyncStream { $0.yield(SamePerson()) } }
}

// MARK: - Server

/// Where an iPhone can enable: the countries we have a phone in, whose number it calls (CONTRACT.md §4.5). iOS tells no app where a SIM is
/// from, only what country the iPhone is set to. So that one is a good guess, and with any doubt the user says it.
public struct EnablingCountries: Equatable, Sendable {
    /// ISO codes, like `region`.
    public let served: [String]
    public let region: String?
    /// Whose number to call; nil: not known yet.
    public private(set) var chosen: String?

    /// - Parameter chosen: what the user has said before, if it is still served.
    public init(served: [String], region: String?, chosen: String? = nil) {
        self.served = served
        self.region = region
        self.chosen = [chosen, region].compactMap(\.self).first(where: served.contains)
    }

    /// Not when there is only one, and the iPhone is set to it.
    public var asks: Bool { served.count != 1 || served.first != region }

    public mutating func choose(_ country: String) { if served.contains(country) { chosen = country } }

    public static func name(_ country: String) -> String { Locale.current.localizedString(forRegionCode: country) ?? country }
}

/// One try to find this phone's number: it calls `gateway`, and the caller ID is the number.
public struct Detection: Sendable, Equatable {
    public var id: String
    public var gateway: PhoneNumber
    public var expiresIn: TimeInterval

    public init(id: String, gateway: PhoneNumber, expiresIn: TimeInterval) {
        self.id = id
        self.gateway = gateway
        self.expiresIn = expiresIn
    }
}

public enum Registration: Equatable, Sendable {
    case signedOut
    /// Another phone holds this number and is asked whether it may move here. Nothing works until then.
    case waiting(PhoneNumber)
    case registered(Profile)
}

/// Something about the devices of my number that I have to see, kept until I have.
public struct DeviceNotice: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Bubble was enabled for my number on `name`.
        case enabled
        /// `name` wants my number: `answerClaim`.
        case claim
        /// My other phone did not let the number move here.
        case refused
    }

    public var id: String
    public var kind: Kind
    public var name: String

    public init(id: String = UUID().uuidString.lowercased(), kind: Kind, name: String = "") {
        self.id = id
        self.kind = kind
        self.name = name
    }
}

public struct BubbleUser: Hashable, Sendable {
    public var number: PhoneNumber
    public var name: String?

    public init(number: PhoneNumber, name: String? = nil) {
        self.number = number
        self.name = name
    }
}

public enum ReceiptKind: String, Sendable { case delivered, read }

/// Durable events (CONTRACT.md §5.2) plus typing.
public enum TransportEvent: Sendable {
    case message(Message)
    case edited(id: String, threadID: String, text: String)
    case unsent(id: String, threadID: String)
    case reaction(messageID: String, threadID: String, from: PhoneNumber, emoji: String?)
    case receipt(threadID: String, from: PhoneNumber, kind: ReceiptKind, upTo: String, date: Date)
    /// `members` are the others; `left` is set when I am not among them any more.
    case group(ChatThread, change: String, by: PhoneNumber, date: Date)
    case missedCall(id: String, from: PhoneNumber, video: Bool, date: Date)
    case profile(BubbleUser)
    case typing(threadID: String, from: PhoneNumber, on: Bool)
    /// The same person writes from `now` instead of `was`. `threadID` when it is about a group, or about a number of mine.
    case numberChanged(was: PhoneNumber, now: PhoneNumber, threadID: String?, date: Date)
    /// The number has left its owner.
    case numberEnded(PhoneNumber, date: Date)
    /// Several of the two above at once, oldest first: nothing goes out before all of them are known.
    case links([TransportEvent])
}

/// The server has a message.
public struct Accepted: Sendable, Equatable {
    /// The server's time for it.
    public var date: Date
    /// Where it went, when that is not where it was sent: to the number they write from now.
    public var conversation: String?

    public init(date: Date, conversation: String? = nil) {
        self.date = date
        self.conversation = conversation
    }
}

public enum BubbleError: LocalizedError, Equatable {
    case badNumber, slowDown, signedOut, offline, notRegistered, notAllowed, tooBig
    /// No iPhone can be enabled on this server now, and nothing about this one is the reason.
    case cannotEnable(Missing)
    /// The server wants to be shown again that this is a real iPhone.
    case notChecked
    /// My other phone said no.
    case refused
    /// The call came without a caller ID.
    case hiddenNumber
    /// iOS had asked whether to call, and nobody answered while the server listened.
    case tooLate
    /// No SIM, no signal, or Airplane Mode: apps are not told which.
    case noMobileNetwork
    /// The server is up but failing; worth another try later.
    case unavailable
    /// A server error code this app does not know: show the server's own message.
    case server(String)

    /// What the server lacks.
    public enum Missing: Sendable, CaseIterable {
        /// A phone that sees who is calling.
        case gateway
        /// What it takes to check that an iPhone is a real one.
        case iPhoneCheck
        /// The whole way of finding a number by a call: an older server.
        case detection
    }

    public var errorDescription: String? {
        switch self {
        case .badNumber: return "That doesn't look like a phone number."
        case .slowDown: return "Too many tries. Wait a while, then try again."
        case .signedOut: return "Bubble is off for this number. Enable it again."
        case .offline: return "No connection. Try again when you're online."
        case .notRegistered: return "This number is not on Bubble."
        case .notAllowed: return "You can't do that."
        case .tooBig: return "That's too large to send."
        case .cannotEnable(.gateway):
            return "Nothing is wrong with your iPhone, but the server has no phone connected that could see your call."
        case .cannotEnable(.iPhoneCheck): return "Nothing is wrong with your iPhone, but this server isn't set up to check iPhones yet."
        case .cannotEnable(.detection): return "Nothing is wrong with your iPhone, but this server can't find the number of one."
        case .notChecked: return "This iPhone could not be checked. Try again."
        case .refused: return "Your other phone said no."
        case .hiddenNumber: return "Your number was hidden: turn on Show My Caller ID in the Phone settings, then try again."
        case .tooLate: return "That took too long: try again, and tap Call as soon as your iPhone asks."
        case .noMobileNetwork: return "Your iPhone can't call now: check that it has a SIM and that Airplane Mode is off."
        case .unavailable: return "Bubble is having trouble. Try again in a moment."
        case .server(let message): return message
        }
    }
}

/// The wire (CONTRACT.md).
public protocol BubbleTransport: AnyObject, Sendable {
    func registration() -> AsyncStream<Registration>
    /// The countries whose SIMs can enable now, never none. Throws `cannotEnable` when a try would lead nowhere.
    func enablingCountries() async throws -> [String]
    /// Does ahead what makes `startDetection` slow: Apple takes half a minute to check an iPhone. Returns until when that counts,
    /// nil when it did not work (then `startDetection` tries again). Asked again shortly before, it is done anew.
    func prepareDetection() async -> Date?
    /// - Parameter country: where the SIM is from; nil: the server decides which number to call.
    func startDetection(in country: String?) async throws -> Detection
    /// Returns as soon as the call has reached the other side and this phone is signed in.
    func finishDetection(_ detection: Detection) async throws
    func deviceNotices() -> AsyncStream<[DeviceNotice]>
    func answerClaim(_ id: String, allow: Bool) async throws
    func dismissNotice(_ id: String)
    /// `POST /link/approve`: lets the browser that shows this code in.
    func linkBrowser(_ code: LinkCode) async throws -> LinkedBrowser
    /// `GET /link/devices`.
    func linkedBrowsers() async throws -> [LinkedBrowser]
    /// `DELETE /link/devices/:id`.
    func unlinkBrowser(_ id: String) async throws
    /// The linked browsers that are connected now.
    func onlineBrowsers() -> AsyncStream<[LinkedBrowser]>
    /// `DELETE /me/device`.
    func turnOff() async throws
    func updateProfile(name: String, photo: Data?) async throws
    /// Which of these have Bubble. The server does not keep the list.
    func lookup(_ numbers: [PhoneNumber]) async throws -> [BubbleUser]
    func send(_ message: OutgoingMessage, conversation: String) async throws -> Accepted
    func edit(_ messageID: String, conversation: String, text: String) async throws
    func unsend(_ messageID: String, conversation: String) async throws
    func react(_ emoji: String?, to messageID: String, conversation: String) async throws
    func receipt(_ kind: ReceiptKind, conversation: String, upTo messageID: String) async throws
    func typing(_ on: Bool, conversation: String) async
    /// Changes who is blocked on the server, and returns everybody who is.
    func changeBlocks(add: [PhoneNumber], remove: [PhoneNumber]) async throws -> [PhoneNumber]
    func reportSpam(_ report: SpamReport) async throws
    /// Every group this number is in; asked once on a new or reinstalled phone.
    func groups() async throws -> [ChatThread]
    func createGroup(id: String, name: String?, members: [PhoneNumber]) async throws -> ChatThread
    func updateGroup(_ conversation: String, name: String?, add: [PhoneNumber], remove: [PhoneNumber]) async throws -> ChatThread
    /// Returns the attachment with its server id. `progress` runs from 0 to 1.
    func upload(_ file: URL, mime: String, name: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> Attachment
    /// Request with the auth header, for streaming / Range downloads.
    func attachmentRequest(id: String) throws -> URLRequest
    /// Where durable events and typing go. An event is acknowledged to the server only after
    /// the handler returns, so the handler must have stored it; throwing means "send it again".
    func setEventHandler(_ handler: @escaping @Sendable (TransportEvent) async throws -> Void)
}

// MARK: - Contacts

public protocol ContactsStore: AnyObject, Sendable {
    /// Sorted by name.
    func contacts() -> AsyncStream<[Contact]>
    func save(_ contact: Contact) async throws
    /// Read the address book again (after permission was given, or on return to the app).
    func refresh() async
}

public extension ContactsStore {
    func refresh() async {}
}

// MARK: - Attachments

public protocol AttachmentSource: AnyObject, Sendable {
    /// A local file, downloading it first if needed.
    func file(for attachment: Attachment) async throws -> URL
    /// Playable at once: the local file, or a stream that downloads as it plays.
    func asset(for attachment: Attachment) -> AVURLAsset?
}

// MARK: - Calls

public protocol CallController: AnyObject, Sendable {
    /// nil when there is no call.
    func activeCall() -> AsyncStream<ActiveCall?>
    /// Newest first.
    func log() -> AsyncStream<[CallLogEntry]>
    func start(_ number: PhoneNumber, video: Bool) async throws
    /// Takes a ringing incoming call. `end()` declines it.
    func answer() async
    func end() async
    func setMuted(_ muted: Bool) async
    func setSpeaker(_ speaker: Bool) async
    /// The camera, at any time, without asking the other side.
    func setVideo(_ on: Bool) async
    /// For this call.
    func setQuality(_ quality: VideoQuality) async
    func flipCamera() async
    func deleteLogEntry(_ id: String) async
}

// MARK: - Settings

/// Somebody to call with one tap, and how.
public struct Favourite: Hashable, Codable, Sendable, Identifiable {
    public var number: PhoneNumber
    public var video: Bool
    public var id: String { number.e164 + (video ? "/video" : "/audio") }

    public init(number: PhoneNumber, video: Bool = false) {
        self.number = number
        self.video = video
    }
}

public struct SettingsValues: Equatable, Codable, Sendable {
    public var sendReadReceipts = true
    public var notifications = true
    /// What a new call starts with; nil = auto.
    public var videoQuality: VideoQuality?
    /// nil = none yet. (Optional, so that settings saved by an older build can still be read.)
    public var favourites: [Favourite]?
    /// Missed calls up to here have been seen.
    public var callsSeen: Date?
    /// How long blocked messages and calls are kept; 0 = for ever, nil = 90.
    public var keepBlockedDays: Int?
    /// First-run screens (enabling, contacts, notifications) are done.
    public var onboarded = false

    public init() {}
}

public protocol AppSettings: AnyObject, Sendable {
    func values() -> AsyncStream<SettingsValues>
    func update(_ change: @Sendable (inout SettingsValues) -> Void) async
}

// MARK: - Wiring

public struct BubbleGraph: Sendable {
    public var threads: any ThreadStore
    public var transport: any BubbleTransport
    public var contacts: any ContactsStore
    public var calls: any CallController
    public var settings: any AppSettings
    public var attachments: any AttachmentSource
    public var blocks: any BlockList

    public init(threads: any ThreadStore, transport: any BubbleTransport, contacts: any ContactsStore,
                calls: any CallController, settings: any AppSettings, attachments: any AttachmentSource,
                blocks: any BlockList) {
        self.threads = threads
        self.transport = transport
        self.contacts = contacts
        self.calls = calls
        self.settings = settings
        self.attachments = attachments
        self.blocks = blocks
    }
}
