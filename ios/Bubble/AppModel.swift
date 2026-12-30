import BubbleCore
import BubbleNet
import Observation
import SwiftUI

/// The one switch between sample data and the real engines.
@MainActor
struct Backend {
    /// SwiftUI previews, a build made with `BUBBLE_SAMPLE_DATA=YES`, or switched on in a test build.
    static let useSampleData = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        || setting("BubbleSampleData") == "YES"
        || isTestBuild && UserDefaults.standard.bool(forKey: sampleKey)
        || Tour.screen != nil

    /// Made with `BUBBLE_TEST_BUILD=YES`: not the one for the store.
    static let isTestBuild = setting("BubbleTestBuild") == "YES"
    private static let sampleKey = "bubble.sampleData"

    /// Everything is built once, at launch, so the app has to start again.
    static func switchSampleData() -> Never {
        UserDefaults.standard.set(!useSampleData, forKey: sampleKey)
        UserDefaults.standard.synchronize()
        exit(0)
    }

    let graph: BubbleGraph
    let engine: BubbleEngine?
    let calls: CallEngine?
    /// CallKit and PushKit. It has to exist from launch: a VoIP push may be why we launched.
    let callSystem: CallKitSystem?

    static func make() -> Backend {
        if useSampleData {
            return Backend(graph: .sample(mediaDirectory: SampleMedia.directory,
                                          // Its own, so that trying it out leaves the real settings alone.
                                          defaults: Tour.screen == nil ? UserDefaults(suiteName: "bubble.sample") ?? .standard : nil),
                           engine: nil, calls: nil, callSystem: nil)
        }
        let server = URL(string: setting("BubbleBaseURL") ?? "") ?? URL(string: "http://localhost:8787")!
        do {
            let engine = try BubbleEngine(baseURL: server, deviceName: UIDevice.current.name)
            let client = engine.client
            let calls = CallEngine(store: engine.store, signalling: client, me: { client.number },
                                   makeMedia: { WebRTCMedia() },
                                   preferred: { engine.settings.current.videoQuality ?? .auto })
            let system = CallKitSystem()
            system.engine = calls
            calls.system = system
            client.setSignalHandler { [weak calls] frame in calls?.receive(frame) }
            return Backend(graph: engine.graph(calls: calls), engine: engine, calls: calls, callSystem: system)
        } catch {
            // Without its database the app can do nothing, and starting empty would look like lost messages.
            fatalError("Cannot open the message database: \(error)")
        }
    }

    private static func setting(_ key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }
}

/// The app has two halves, as the phone has two apps for them.
enum Half: String {
    case messages, phone

    var other: Half { self == .messages ? .phone : .messages }
    var title: String { self == .messages ? "Messages" : "Phone" }
}

/// The tabs of the phone half.
enum AppTab: Hashable { case calls, contacts, keypad, search }

/// Who a contact card is about: a saved contact, a bare number, or both.
struct CardTarget: Hashable {
    var contactID: String?
    var number: PhoneNumber?
}

enum Route: Hashable {
    case thread(String)
    case details(String)
    case card(CardTarget)
}

/// What the screens read. It mirrors the streams of the graph.
@MainActor @Observable
final class AppModel {
    let graph: BubbleGraph

    private(set) var registration: Registration?
    private(set) var settings: SettingsValues?
    private(set) var threads: [ChatThread] = []
    /// With the numbers people write from now.
    private(set) var contacts: [Contact] = []
    private var addressBook: [Contact] = []
    private var people = SamePerson()
    private(set) var callLog: [CallLogEntry] = []
    private(set) var call: ActiveCall?
    /// The call goes on, and the app is on the screen instead: a bar leads back.
    var callAway = false { didSet { if oldValue, !callAway { callOnTop = CallOnTop.isNeeded } } }
    /// Something else is open, see `CallOnTop`.
    var callOnTop = false
    var showsCall: Bool { call != nil && !callAway }
    private(set) var bubbleNumbers: Set<PhoneNumber> = []
    private(set) var blocked: Set<PhoneNumber> = []
    private(set) var kept: [Kept] = []
    /// Before somebody is blocked: `BlockAlert`.
    var asking: BlockQuestion?
    private var notices: [DeviceNotice] = []
    /// Answered just now; the server has not confirmed it yet.
    private var answered: Set<String> = []
    private var errors = ErrorGate()
    /// Bubble on the contact cards of the Phone app. None on sample data.
    private let offers = Backend.useSampleData ? nil : SystemCallOffers()
    /// The address book has been asked about since the start. Before that nobody is on Bubble, and that must not count.
    private var asked = false
    /// The call iOS has been told of.
    private var toldOf: String?

    /// Where the app was left is where it opens.
    var half = Half(rawValue: UserDefaults.standard.string(forKey: "bubble.half") ?? "") ?? .messages {
        didSet { UserDefaults.standard.set(half.rawValue, forKey: "bubble.half") }
    }
    var tab = AppTab.calls
    var messagesPath: [Route] = []
    /// The conversation on screen (no notification for it).
    var visibleThread: String?

    init(graph: BubbleGraph) {
        self.graph = graph
        Task { for await value in graph.transport.registration() { registration = value; await lookUpContacts(); offerCalls() } }
        Task { for await value in graph.settings.values() { settings = value } }
        Task { for await value in graph.transport.deviceNotices() { notices = value } }
        Task { for await value in graph.threads.threads() { threads = value } }
        Task { for await value in graph.contacts.contacts() { addressBook = value; await showContacts() } }
        Task { for await value in graph.threads.people() { people = value; await showContacts() } }
        Task { for await value in graph.calls.log() { callLog = value } }
        Task { for await value in graph.calls.activeCall() {
            if value?.id != call?.id { callAway = false }
            if value != nil, call == nil { callOnTop = CallOnTop.isNeeded }
            call = value
            if let value { tell(of: value) }
        } }
        Task { for await value in graph.blocks.blocked() { blocked = value; offerCalls() } }
        Task { for await value in graph.blocks.kept() { kept = value } }
        Tour.start(self)
    }

    var profile: Profile? {
        if case .registered(let profile) = registration { return profile }
        return nil
    }

    // MARK: Other devices of my number

    /// The next thing to say or ask.
    var notice: DeviceNotice? { notices.first { !answered.contains($0.id) } }

    func dismiss(_ notice: DeviceNotice) {
        answered.insert(notice.id)
        graph.transport.dismissNotice(notice.id)
    }

    func answer(_ notice: DeviceNotice, allow: Bool) {
        answered.insert(notice.id)
        perform { [self] in
            do {
                try await graph.transport.answerClaim(notice.id, allow: allow)
            } catch BubbleError.server(let message) {
                // Settled in another way meanwhile: asking again would not help.
                dismiss(notice)
                throw BubbleError.server(message)
            } catch {
                answered.remove(notice.id)
                throw error
            }
        }
    }

    // MARK: Calls

    var favourites: [Favourite] { settings?.favourites ?? [] }

    func toggle(_ favourite: Favourite) {
        Task {
            await graph.settings.update { values in
                var list = values.favourites ?? []
                if let index = list.firstIndex(of: favourite) { list.remove(at: index) } else { list.append(favourite) }
                values.favourites = list
            }
        }
    }

    var newMissedCalls: Int {
        let seen = settings?.callsSeen ?? .distantPast
        return callLog.prefix { $0.date > seen }.filter(\.missed).count
    }

    func sawCalls() {
        guard newMissedCalls > 0 else { return }
        Task { await graph.settings.update { $0.callsSeen = .now } }
    }

    var unreadCount: Int { threads.reduce(0) { $0 + $1.unread } }

    func thread(_ id: String) -> ChatThread? { threads.first { $0.id == id } }

    func photo(of thread: ChatThread) -> Data? {
        thread.isGroup ? nil : thread.members.first.flatMap { contacts.first(with: $0)?.photo }
    }

    // MARK: Blocking

    func isBlocked(_ numbers: [PhoneNumber]) -> Bool { !numbers.isEmpty && numbers.allSatisfy(blocked.contains) }

    func block(_ question: BlockQuestion, sendText: Bool = false) {
        perform { [self] in
            try await graph.blocks.block(question.numbers)
            if question.isReport {
                for number in question.numbers {
                    try await graph.blocks.report(SpamReport(number: number, call: question.call, text: sendText ? question.text : nil))
                }
            }
            if let call, question.numbers.contains(call.peer) { await graph.calls.end() }
        }
    }

    func unblock(_ numbers: [PhoneNumber]) { perform { [self] in try await graph.blocks.unblock(numbers) } }

    // MARK: Errors

    var errorMessage: String? { errors.current }
    func report(_ error: any Error) { errors.report(error.localizedDescription) }
    func dismissError() { errors.dismiss() }

    /// Runs a user action; a failure is shown once.
    func perform(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await work() } catch { report(error) }
        }
    }

    // MARK: Who is on Bubble

    func isOnBubble(_ number: PhoneNumber) -> Bool { bubbleNumbers.contains(number) }

    @discardableResult
    func lookUp(_ numbers: [PhoneNumber]) async -> Bool {
        guard profile != nil, !numbers.isEmpty else { return false }
        do {
            let found = try await graph.transport.lookup(numbers)
            bubbleNumbers.subtract(numbers)
            bubbleNumbers.formUnion(found.map(\.number))
            return true
        } catch BubbleError.offline, BubbleError.unavailable {
            // Nobody asked for this; it is tried again when the app comes back.
        } catch {
            report(error)
        }
        return false
    }

    private func showContacts() async {
        contacts = people.changes.isEmpty ? addressBook : addressBook.map { $0.with(people) }
        await lookUpContacts()
    }

    private func lookUpContacts() async {
        if await lookUp(contacts.flatMap { $0.numbers.compactMap(\.number) }) { asked = true }
        offerCalls()
    }

    // MARK: The system's Phone and Contacts apps

    /// Whoever is on Bubble can be called with it from there.
    private func offerCalls() {
        switch registration {
        case nil: return
        case .registered: if asked { offers?.update(addressBook.callOffers(onBubble: bubbleNumbers, blocked: blocked, people: people)) }
        default:
            asked = false
            offers?.clear()
        }
    }

    /// Once for each call: mine when it starts, theirs when I have taken it.
    private func tell(of call: ActiveCall) {
        guard toldOf != call.id else { return }
        let incoming = call.direction == .incoming
        if incoming { guard case .connected = call.state else { return } }
        toldOf = call.id
        let numbers = people.numbers(of: call.peer)
        guard let contact = addressBook.first(where: { $0.numbers.contains { $0.number.map(numbers.contains) == true } }),
              let number = contact.numbers.compactMap(\.number).first(where: numbers.contains) else { return }
        offers?.called(CallOffer(number: number, contactID: contact.id), video: call.showsVideo, incoming: incoming, id: call.id)
    }

    /// Tapped there: over Bubble, or not at all. A phone call costs money, and is not what was asked for.
    func call(_ request: SystemCallRequest) {
        perform { [self] in
            // The app may have been started by this tap: nothing below is known yet to the screens.
            guard case .registered? = await now(graph.transport.registration()) else { throw BubbleError.signedOut }
            var number = request.number
            if number == nil {
                if let contact = addressBook.first(where: { $0.id == request.contactID }) {
                    let numbers = contact.numbers.compactMap(\.number)
                    number = numbers.first(where: isOnBubble) ?? numbers.first
                }
            }
            guard let asked = number else { return }
            let newest = (await now(graph.threads.people()) ?? people).newest(asked)
            var video = request.video
            // iOS does not say which kind it was: the same as the last time.
            if video == nil { video = await now(graph.calls.log())?.first { $0.number == newest }?.video }
            do {
                try await graph.calls.start(newest, video: video ?? false)
            } catch BubbleError.notRegistered {
                bubbleNumbers.subtract([asked, newest])
                offerCalls()
                throw BubbleError.notRegistered
            }
        }
    }

    private func now<Value>(_ stream: AsyncStream<Value>) async -> Value? {
        for await value in stream { return value }
        return nil
    }

    // MARK: Actions shared by several screens

    func show(thread id: String) {
        half = .messages
        messagesPath = [.thread(id)]
    }

    func openThread(with numbers: [PhoneNumber], groupName: String? = nil) {
        perform { [self] in
            let thread = try await graph.threads.thread(with: numbers, groupName: groupName)
            show(thread: thread.id)
        }
    }

    /// A Bubble call when the number has Bubble, otherwise the phone app.
    func call(_ asked: PhoneNumber, video: Bool = false) {
        perform { [self] in
            let number = people.newest(asked)
            if !isOnBubble(number) { await lookUp([number]) }
            guard isOnBubble(number) else { return openPhone(number.e164) }
            try await graph.calls.start(number, video: video)
        }
    }

    func openPhone(_ raw: String) {
        let dialable = raw.filter { "0123456789+*#".contains($0) }
        guard let encoded = dialable.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(.init(charactersIn: "#"))),
              let url = URL(string: "tel:\(encoded)") else { return }
        UIApplication.shared.open(url)
    }

    func openTextMessage(to number: PhoneNumber, body: String) {
        let allowed = CharacterSet.alphanumerics
        let encoded = body.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        // "?&body=" is the spelling every iOS version accepts.
        guard let url = URL(string: "sms:\(number.e164)?&body=\(encoded)") else { return }
        UIApplication.shared.open(url)
    }

    func turnOff() {
        perform { [self] in
            try await graph.transport.turnOff()
            await graph.settings.update { $0.onboarded = false }
            half = .messages
            messagesPath = []
        }
    }
}
