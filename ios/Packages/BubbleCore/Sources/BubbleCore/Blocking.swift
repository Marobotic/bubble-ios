import Foundation

/// Something from a blocked number that was stopped: kept where only the owner looks, and never announced.
public enum Kept: Identifiable, Hashable, Codable, Sendable {
    case message(Message), call(CallLogEntry)

    public var id: String {
        switch self {
        case .message(let message): return message.id
        case .call(let call): return call.id
        }
    }

    /// nil only for a message of my own, which is never stopped.
    public var from: PhoneNumber? {
        switch self {
        case .message(let message): return message.from
        case .call(let call): return call.number
        }
    }

    public var date: Date {
        switch self {
        case .message(let message): return message.date
        case .call(let call): return call.date
        }
    }
}

public struct SpamReport: Hashable, Sendable {
    public var number: PhoneNumber
    /// It called; otherwise it wrote.
    public var call: Bool
    /// The message, only when the user agreed to send it.
    public var text: String?

    public init(number: PhoneNumber, call: Bool, text: String? = nil) {
        self.number = number
        self.call = call
        self.text = text
    }
}

/// One block for messages and calls. It works on this phone at once; the server follows, so that nothing even gets here.
public protocol BlockList: AnyObject, Sendable {
    func blocked() -> AsyncStream<Set<PhoneNumber>>
    /// Newest first.
    func kept() -> AsyncStream<[Kept]>
    func block(_ numbers: [PhoneNumber]) async throws
    /// What was kept of them goes back where it belongs, without a word.
    func unblock(_ numbers: [PhoneNumber]) async throws
    /// Blocks the number, and tells the server that it sends spam.
    func report(_ report: SpamReport) async throws
    func delete(_ kept: [Kept]) async throws
    /// Forgets what is older than the user wants (`SettingsValues.keepBlockedDays`).
    func clean() async
}
