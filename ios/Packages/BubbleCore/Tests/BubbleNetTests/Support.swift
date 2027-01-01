import BubbleCore
import Foundation
@testable import BubbleNet

func first<T>(_ stream: AsyncStream<T>) async -> T? {
    var iterator = stream.makeAsyncIterator()
    return await iterator.next()
}

/// Polls for something that happens on another task, on the caller's actor.
func eventually(isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool) async -> Bool {
    for _ in 0..<300 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

let me = PhoneNumber(e164: "+14155550100")!
let ada = PhoneNumber(e164: "+14155550101")!
let ben = PhoneNumber(e164: "+14155550102")!
let zed = PhoneNumber(e164: "+14155550199")!

/// The server as the thread store sees it; records what it was asked to do.
final class RecordingTransport: BubbleTransport, @unchecked Sendable {
    let log = Live<[String]>([])
    /// Thrown by the next calls while set.
    let failure = Live<BubbleError?>(nil)
    /// Texts the server refuses for good, with the reason.
    let refusals = Live<[String: BubbleError]>([:])
    var registered: Set<PhoneNumber> = [ada, ben]
    /// The time the server stamps on a message; nil = now.
    let serverTime = Live<Date?>(nil)

    private func record(_ line: String) throws {
        if let error = failure.value { throw error }
        log.update { $0.append(line) }
    }

    func registration() -> AsyncStream<Registration> { AsyncStream { $0.finish() } }
    func enablingCountries() async throws -> [String] { throw BubbleError.cannotEnable(.gateway) }
    func prepareDetection() async -> Date? { nil }
    func startDetection(in country: String?) async throws -> Detection { throw BubbleError.cannotEnable(.gateway) }
    func finishDetection(_ detection: Detection) async throws {}
    func deviceNotices() -> AsyncStream<[DeviceNotice]> { AsyncStream { $0.finish() } }
    func answerClaim(_ id: String, allow: Bool) async throws {}
    func dismissNotice(_ id: String) {}
    func linkBrowser(_ code: LinkCode) async throws -> LinkedBrowser { LinkedBrowser(id: "w1", name: "Browser") }
    func linkedBrowsers() async throws -> [LinkedBrowser] { [] }
    func unlinkBrowser(_ id: String) async throws {}
    func onlineBrowsers() -> AsyncStream<[LinkedBrowser]> { AsyncStream { $0.finish() } }
    func turnOff() async throws {}
    func updateProfile(name: String, photo: Data?) async throws {}

    func lookup(_ numbers: [PhoneNumber]) async throws -> [BubbleUser] {
        if let error = failure.value { throw error }
        return numbers.filter(registered.contains).map { BubbleUser(number: $0) }
    }

    /// The number they write from now, and what the server sends on to it.
    let newest = Live<[String: String]>([:])
    /// Every conversation that something was sent to, in order.
    let conversations = Live<[String]>([])

    func send(_ message: OutgoingMessage, conversation: String) async throws -> Accepted {
        if let refusal = refusals.value[message.text] { throw refusal }
        try record("send \(conversation.suffix(4)) \(message.text) \(message.attachments.map(\.id).joined())")
        conversations.update { $0.append(conversation) }
        return Accepted(date: serverTime.value ?? .now, conversation: newest.value[conversation])
    }

    func edit(_ messageID: String, conversation: String, text: String) async throws {
        try record("edit \(text)")
        conversations.update { $0.append(conversation) }
    }
    func unsend(_ messageID: String, conversation: String) async throws { try record("unsend") }
    func react(_ emoji: String?, to messageID: String, conversation: String) async throws { try record("react \(emoji ?? "-")") }
    func receipt(_ kind: ReceiptKind, conversation: String, upTo messageID: String) async throws {
        try record("\(kind.rawValue) \(messageID)")
        conversations.update { $0.append(conversation) }
    }
    func typing(_ on: Bool, conversation: String) async { log.update { $0.append("typing \(on)") } }
    /// What another phone with my number has blocked, and ours.
    let blocks = Live<Set<PhoneNumber>>([])
    func changeBlocks(add: [PhoneNumber], remove: [PhoneNumber]) async throws -> [PhoneNumber] {
        try record("blocks +\(add.map { $0.e164.suffix(4) }.joined(separator: ",")) -\(remove.map { $0.e164.suffix(4) }.joined(separator: ","))")
        return blocks.update { all in
            all.formUnion(add)
            all.subtract(remove)
            return Array(all)
        }
    }
    func reportSpam(_ report: SpamReport) async throws {
        if let refusal = refusals.value["report"] { throw refusal }
        try record("report \(report.number.e164.suffix(4)) \(report.call ? "call" : "text") \(report.text ?? "-")")
    }
    let known = Live<[ChatThread]>([])
    func groups() async throws -> [ChatThread] { known.value }
    func createGroup(id: String, name: String?, members: [PhoneNumber]) async throws -> ChatThread {
        ChatThread(id: "g:" + id, members: members, groupName: name, isGroup: true)
    }
    func updateGroup(_ conversation: String, name: String?, add: [PhoneNumber], remove: [PhoneNumber]) async throws -> ChatThread {
        ChatThread(id: conversation, members: add, groupName: name, isGroup: true)
    }
    func upload(_ file: URL, mime: String, name: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> Attachment {
        log.update { $0.append("upload") }
        progress(1)
        return Attachment(id: "server-id", mime: mime, size: 3, name: name)
    }
    func attachmentRequest(id: String) throws -> URLRequest { URLRequest(url: URL(string: "http://localhost/\(id)")!) }
    func setEventHandler(_ handler: @escaping @Sendable (TransportEvent) async throws -> Void) {}
}

final class FakeConnection: SocketConnection, @unchecked Sendable {
    let log = Live<[String]>([])
    private let ended = Live<String?>(nil)
    var isSignedOut: Bool { ended.value != nil }
    var closeReason: String? { ended.value }
    let isReplaced: Bool
    private let continuation: AsyncThrowingStream<String, any Error>.Continuation
    private var iterator: AsyncThrowingStream<String, any Error>.AsyncIterator

    init(isReplaced: Bool = false) {
        self.isReplaced = isReplaced
        let (stream, continuation) = AsyncThrowingStream<String, any Error>.makeStream()
        self.continuation = continuation
        iterator = stream.makeAsyncIterator()
    }

    func send(_ text: String) async throws { log.update { $0.append(text) } }

    func receive() async throws -> String {
        guard let text = try await iterator.next() else { throw CancellationError() }
        return text
    }

    func close() {
        log.update { $0.append("closed") }
        continuation.finish(throwing: CancellationError())
    }

    func arrive(_ text: String) { continuation.yield(text) }
    /// The server closes it with 4001.
    func signOut(_ reason: String) {
        ended.update { $0 = reason }
        lose()
    }
    /// The server closes it.
    func lose() { continuation.finish(throwing: CancellationError()) }
}

/// Apple's service, pretended.
actor FakeProof: DeviceProof {
    private(set) var made: [String] = []
    private(set) var signed: [String] = []
    private(set) var keys = 0
    private(set) var isAccepted = false
    /// Apple is busy until `answer()`.
    private var held: [CheckedContinuation<Void, Never>]?

    func hold() { held = [] }
    func answer() {
        held?.forEach { $0.resume() }
        held = nil
    }

    func make(for text: String) async -> [String: String]? {
        if let signed = sign(text) { return signed }
        made.append(text)
        if held != nil { await withCheckedContinuation { held?.append($0) } }
        keys += 1
        return ["kind": "appattest", "keyId": "key\(keys)", "attestation": "a"]
    }

    func sign(_ text: String) -> [String: String]? {
        guard isAccepted else { return nil }
        signed.append(text)
        return ["kind": "appattest", "keyId": "key\(keys)", "assertion": "s"]
    }

    func accepted(_ key: String) { isAccepted = key == "key\(keys)" }
    func forget() { isAccepted = false }
}

func temporaryDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

func makeThreadStore(_ transport: RecordingTransport, in directory: URL = temporaryDirectory()) throws -> LocalThreadStore {
    LocalThreadStore(
        store: try LocalStore(path: directory.appendingPathComponent("db.sqlite").path),
        transport: transport,
        files: FileStore(keep: directory.appendingPathComponent("keep"), cache: directory.appendingPathComponent("cache")),
        me: { me }, autoFlush: false)
}
