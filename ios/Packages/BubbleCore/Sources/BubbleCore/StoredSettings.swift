import Foundation

/// Settings in UserDefaults; in memory only when `defaults` is nil.
public final class StoredSettings: AppSettings, @unchecked Sendable {
    private let state: Live<SettingsValues>
    private let defaults: UserDefaults?

    public init(defaults: UserDefaults? = nil, initial: SettingsValues = SettingsValues()) {
        self.defaults = defaults
        let saved = defaults?.data(forKey: "bubble.settings")
            .flatMap { try? JSONDecoder().decode(SettingsValues.self, from: $0) }
        state = Live(saved ?? initial)
    }

    public var current: SettingsValues { state.value }

    public func values() -> AsyncStream<SettingsValues> { state.stream() }

    public func update(_ change: @Sendable (inout SettingsValues) -> Void) async {
        let values = state.update { values in
            change(&values)
            return values
        }
        defaults?.set(try? JSONEncoder().encode(values), forKey: "bubble.settings")
    }
}
