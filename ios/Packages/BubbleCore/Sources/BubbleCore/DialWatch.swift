import Foundation

/// Whether the user took iOS's question "Call …?". iOS does not tell the app, but what happens to the app does: the question covers it,
/// the call puts it to the back, and after Cancel it is simply in front again.
public struct DialWatch: Sendable {
    public enum App: Sendable { case inFront, covered, away }
    public enum Verdict: Sendable { case undecided, called, cancelled }

    /// Between the question and the call the app may be in front for a moment.
    public static let grace: TimeInterval = 1.5

    /// The question was there.
    private var wasAsked = false
    private var backSince: Date?

    public init() {}

    /// Looked at again and again until it is decided. `calling`: the phone has an outgoing call.
    public mutating func look(_ app: App, calling: Bool, at now: Date) -> Verdict {
        if calling || app == .away { return .called }
        guard app == .inFront else {
            wasAsked = true
            backSince = nil
            return .undecided
        }
        guard wasAsked else { return .undecided }
        let since = backSince ?? now
        backSince = since
        return now.timeIntervalSince(since) >= Self.grace ? .cancelled : .undecided
    }
}
