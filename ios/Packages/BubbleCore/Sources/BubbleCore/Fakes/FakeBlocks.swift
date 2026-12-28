import Foundation

/// Blocked numbers held in memory.
public final class FakeBlocks: BlockList, @unchecked Sendable {
    private let numbers: Live<Set<PhoneNumber>>
    private let items: Live<[Kept]>
    /// Where released things go, oldest first.
    var onRelease: (@Sendable (Kept) -> Void)?

    public init(data: SampleData = SampleData()) {
        numbers = Live(data.blocked)
        items = Live(data.kept)
    }

    public func blocked() -> AsyncStream<Set<PhoneNumber>> { numbers.stream() }
    public func kept() -> AsyncStream<[Kept]> { items.stream() }
    public func block(_ numbers: [PhoneNumber]) async throws { self.numbers.update { $0.formUnion(numbers) } }

    public func unblock(_ numbers: [PhoneNumber]) async throws {
        self.numbers.update { $0.subtract(numbers) }
        let released = items.update { items in
            let released = items.filter { $0.from.map(numbers.contains) == true }
            items.removeAll(where: released.contains)
            return released
        }
        for item in released.reversed() { onRelease?(item) }
    }

    public func report(_ report: SpamReport) async throws { try await block([report.number]) }
    public func delete(_ kept: [Kept]) async throws { items.update { $0.removeAll(where: kept.contains) } }
    public func clean() async {}

    /// True when it was from somebody blocked, and is kept now.
    func stop(_ item: Kept) -> Bool {
        guard let from = item.from, numbers.value.contains(from) else { return false }
        items.update { $0.insert(item, at: 0) }
        return true
    }
}
