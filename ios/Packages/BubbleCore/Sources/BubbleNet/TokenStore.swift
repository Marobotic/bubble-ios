import BubbleCore
import Foundation
import Security

public protocol TokenStore: Sendable {
    var token: String? { get }
    func set(_ token: String?)
    /// Made once and kept with the token: never copied to another phone, so two can't share it.
    var deviceID: String { get }
}

public struct KeychainTokenStore: TokenStore {
    /// What the Keychain did not take, until the app closes: without it every look at `deviceID` would make a new one, and nobody could sign in.
    private let refused = Live<[String: String]>([:])
    private let add: @Sendable (CFDictionary) -> OSStatus

    public static let shared = KeychainTokenStore()

    public init() { self.init(add: { SecItemAdd($0, nil) }) }

    init(add: @escaping @Sendable (CFDictionary) -> OSStatus) { self.add = add }

    /// False when the app forgets its sign-in as soon as it closes.
    public var isKept: Bool { refused.value.isEmpty }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.marobotic.bubble",
         kSecAttrAccount as String: account]
    }

    /// Readable after the first unlock (a push can wake the app while locked), and left out of
    /// backups and device-to-device transfers.
    func attributes(_ account: String, value: String) -> [String: Any] {
        var item = query(account)
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return item
    }

    private func read(_ account: String) -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return refused.value[account] }
        return String(decoding: data, as: UTF8.self)
    }

    private func write(_ account: String, _ value: String?) {
        SecItemDelete(query(account) as CFDictionary)
        refused.update { $0[account] = nil }
        guard let value else { return }
        let status = add(attributes(account, value: value) as CFDictionary)
        guard status != errSecSuccess else { return }
        Problems.shared.note("Keychain: refused with \(status)")
        refused.update { $0[account] = value }
    }

    public var token: String? { read("token") }
    public func set(_ token: String?) { write("token", token) }

    public var deviceID: String {
        if let id = read("device") { return id }
        let id = UUID().uuidString.lowercased()
        write("device", id)
        return id
    }
}

/// For tests.
public final class MemoryTokenStore: TokenStore, @unchecked Sendable {
    private let value: Live<String?>
    public let deviceID = UUID().uuidString.lowercased()
    public init(_ token: String? = nil) { value = Live(token) }
    public var token: String? { value.value }
    public func set(_ token: String?) { value.update { $0 = token } }
}
