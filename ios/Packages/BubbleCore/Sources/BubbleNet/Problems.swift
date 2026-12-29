import BubbleCore
import Foundation

/// What went wrong lately, in the system's own words, for the diagnostics of a test build. The app itself says it in ours.
public final class Problems: Sendable {
    public struct Entry: Equatable, Sendable {
        public var what: String
        public var count: Int
        public var last: Date
    }

    public static let shared = Problems()

    private let entries = Live<[Entry]>([])

    /// Newest first.
    public var list: [Entry] { entries.value }

    /// The same thing again only counts up: a server that is away is one line, not thousands.
    public func note(_ what: String) {
        entries.update { entries in
            let before = entries.firstIndex { $0.what == what }.map { entries.remove(at: $0).count } ?? 0
            entries.insert(Entry(what: what, count: before + 1, last: .now), at: 0)
            if entries.count > 12 { entries.removeLast() }
        }
    }

    public func note(_ place: String, _ error: any Error) {
        // We gave up ourselves.
        if error is CancellationError { return }
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        note("\(place): \(error.localizedDescription) (\(error.domain) \(error.code))")
    }
}
