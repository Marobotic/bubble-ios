import AVFoundation
import Foundation

/// The server, pretended. It "finds" the sample number; nothing is called.
public final class FakeBubbleTransport: BubbleTransport, @unchecked Sendable {
    private let me: PhoneNumber
    private let notices = Live<[DeviceNotice]>([])
    private let state: Live<Registration>
    private let bubbleNumbers: Set<PhoneNumber>
    private let names: [PhoneNumber: String]
    private let defaults: UserDefaults?

    /// `defaults` keeps the sample registration across launches; nil in tests.
    public init(data: SampleData = SampleData(), defaults: UserDefaults? = nil) {
        me = data.me
        bubbleNumbers = data.bubbleNumbers
        var names: [PhoneNumber: String] = [:]
        for contact in data.contacts {
            for case let number? in contact.numbers.map(\.number) { names[number] = contact.name }
        }
        self.names = names
        self.defaults = defaults
        if let e164 = defaults?.string(forKey: "fake.number"), let number = PhoneNumber(e164: e164) {
            state = Live(.registered(Profile(number: number, name: defaults?.string(forKey: "fake.name") ?? "",
                                             photo: defaults?.data(forKey: "fake.photo"))))
        } else {
            state = Live(.signedOut)
        }
    }

    public func registration() -> AsyncStream<Registration> { state.stream() }

    /// For the picture of a server that cannot enable an iPhone.
    public let missing = Live<BubbleError.Missing?>(nil)

    /// Sample data works everywhere.
    public let served = Live<[String]>([Locale.current.region?.identifier ?? "US"])

    public func enablingCountries() async throws -> [String] {
        if let missing = missing.value { throw BubbleError.cannotEnable(missing) }
        return served.value
    }

    public func prepareDetection() async -> Date? { nil }

    public func startDetection(in country: String?) async throws -> Detection {
        Detection(id: UUID().uuidString.lowercased(), gateway: SampleData.number(99), expiresIn: 30)
    }

    public func finishDetection(_ detection: Detection) async throws {
        // Long enough to see the screen; not in tests.
        if defaults != nil { try await Task.sleep(for: .seconds(2)) }
        defaults?.set(me.e164, forKey: "fake.number")
        state.update { $0 = .registered(Profile(number: me)) }
    }

    public func deviceNotices() -> AsyncStream<[DeviceNotice]> { notices.stream() }
    public func answerClaim(_ id: String, allow: Bool) async throws { dismissNotice(id) }
    /// Pretends that another phone asks for the number.
    public func ask(_ phone: String) { notices.update { $0.append(DeviceNotice(kind: .claim, name: phone)) } }
    public func dismissNotice(_ id: String) { notices.update { $0.removeAll { $0.id == id } } }

    private let browsers = Live<[LinkedBrowser]>([])

    public func linkBrowser(_ code: LinkCode) async throws -> LinkedBrowser {
        let browser = LinkedBrowser(id: UUID().uuidString.lowercased(), name: "Sample browser",
                                    lastSeen: Int64(Date.now.timeIntervalSince1970 * 1000), online: true)
        browsers.update { $0.append(browser) }
        return browser
    }

    public func linkedBrowsers() async throws -> [LinkedBrowser] { browsers.value }
    public func unlinkBrowser(_ id: String) async throws { browsers.update { $0.removeAll { $0.id == id } } }
    public func onlineBrowsers() -> AsyncStream<[LinkedBrowser]> { browsers.stream() }

    public func turnOff() async throws {
        for key in ["fake.number", "fake.name", "fake.photo"] { defaults?.removeObject(forKey: key) }
        state.update { $0 = .signedOut }
    }

    public func updateProfile(name: String, photo: Data?) async throws {
        try state.update { state in
            guard case .registered(var profile) = state else { throw BubbleError.signedOut }
            profile.name = name
            profile.photo = photo
            state = .registered(profile)
        }
        defaults?.set(name, forKey: "fake.name")
        defaults?.set(photo, forKey: "fake.photo")
    }

    public func lookup(_ numbers: [PhoneNumber]) async throws -> [BubbleUser] {
        numbers.filter(bubbleNumbers.contains).map { BubbleUser(number: $0, name: names[$0]) }
    }

    public func send(_ message: OutgoingMessage, conversation: String) async throws -> Accepted { Accepted(date: .now) }
    public func edit(_ messageID: String, conversation: String, text: String) async throws {}
    public func unsend(_ messageID: String, conversation: String) async throws {}
    public func react(_ emoji: String?, to messageID: String, conversation: String) async throws {}
    public func receipt(_ kind: ReceiptKind, conversation: String, upTo messageID: String) async throws {}
    public func typing(_ on: Bool, conversation: String) async {}

    public func changeBlocks(add: [PhoneNumber], remove: [PhoneNumber]) async throws -> [PhoneNumber] { add }
    public func reportSpam(_ report: SpamReport) async throws {}

    public func groups() async throws -> [ChatThread] { [] }

    public func createGroup(id: String, name: String?, members: [PhoneNumber]) async throws -> ChatThread {
        guard members.allSatisfy(bubbleNumbers.contains) else { throw BubbleError.notRegistered }
        return ChatThread(id: "g:" + id, members: members, groupName: name, isGroup: true)
    }

    public func updateGroup(_ conversation: String, name: String?, add: [PhoneNumber], remove: [PhoneNumber]) async throws -> ChatThread {
        ChatThread(id: conversation, members: add.filter { !remove.contains($0) }, groupName: name, isGroup: true)
    }

    public func upload(_ file: URL, mime: String, name: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> Attachment {
        Attachment(mime: mime, name: name, url: file)
    }

    public func attachmentRequest(id: String) throws -> URLRequest {
        URLRequest(url: URL(string: "http://localhost:8787/api/v1/attachments/\(id)")!)
    }

    public func setEventHandler(_ handler: @escaping @Sendable (TransportEvent) async throws -> Void) {}
}

public final class FakeContactsStore: ContactsStore {
    private let state: Live<[Contact]>

    public init(data: SampleData = SampleData()) { state = Live(data.contacts) }

    public func contacts() -> AsyncStream<[Contact]> { state.stream() }

    public func save(_ contact: Contact) async throws {
        state.update { contacts in
            contacts.removeAll { $0.id == contact.id }
            contacts.append(contact)
            contacts.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }
}

public final class FakeAttachments: AttachmentSource {
    public init() {}

    public func file(for attachment: Attachment) async throws -> URL {
        guard let url = attachment.url else { throw BubbleError.unavailable }
        return url
    }

    public func asset(for attachment: Attachment) -> AVURLAsset? {
        attachment.url.map { AVURLAsset(url: $0) }
    }
}
