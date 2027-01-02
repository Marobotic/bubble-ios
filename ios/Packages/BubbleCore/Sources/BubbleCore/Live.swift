import Foundation

/// A value plus everyone listening to it. `stream()` yields the current value, then every change.
public final class Live<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    private var listeners: [UUID: (Value) -> Void] = [:]

    public init(_ value: Value) { stored = value }

    public var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    @discardableResult
    public func update<Result>(_ change: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        let result = try change(&stored)
        for listener in listeners.values { listener(stored) }
        return result
    }

    public func stream() -> AsyncStream<Value> { stream { $0 } }

    /// The same, showing only a part of the value.
    public func stream<Part: Sendable>(_ part: @escaping @Sendable (Value) -> Part) -> AsyncStream<Part> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            lock.lock()
            listeners[id] = { continuation.yield(part($0)) }
            continuation.yield(part(stored))
            lock.unlock()
            continuation.onTermination = { [weak self] _ in self?.remove(id) }
        }
    }

    private func remove(_ id: UUID) {
        lock.lock()
        listeners[id] = nil
        lock.unlock()
    }
}
