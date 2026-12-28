import CryptoKit
import DeviceCheck
import Foundation

/// Shows the server that a request comes from this app on a real iPhone. README, "App Attest".
public protocol DeviceProof: Sendable {
    /// For enabling. nil: this phone cannot do it (a simulator), or Apple does not answer now.
    func make(for text: String) async -> [String: String]?
    /// With a key the server knows already; nil when there is none.
    func sign(_ text: String) async -> [String: String]?
    /// The server took the last `make`: from now on its key signs.
    func accepted() async
    /// The server does not know the key.
    func forget() async
}

public actor AppAttest: DeviceProof {
    private static let kept = "bubble.attestKey"

    private let service = DCAppAttestService.shared
    /// Not the Keychain: like the key itself, this has to go when the app is deleted.
    private let defaults: UserDefaults
    private var latest: String?

    public init(defaults: UserDefaults) { self.defaults = defaults }

    /// What the phone says. Apple can still refuse, for instance an app signed by a free team.
    public static var isSupported: Bool { DCAppAttestService.shared.isSupported }

    private static func hash(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

    public func sign(_ text: String) async -> [String: String]? {
        guard service.isSupported, let key = defaults.string(forKey: Self.kept) else { return nil }
        do {
            let assertion = try await service.generateAssertion(key, clientDataHash: Self.hash(text))
            return ["kind": "appattest", "keyId": key, "assertion": assertion.base64EncodedString()]
        } catch DCError.serverUnavailable {
            return nil
        } catch {
            forget() // the key is gone
            return nil
        }
    }

    public func make(for text: String) async -> [String: String]? {
        guard service.isSupported else { return nil }
        if let signed = await sign(text) { return signed }
        do {
            // Apple asks to try the same key again when its server was busy.
            let key: String
            if let latest { key = latest } else { key = try await service.generateKey() }
            latest = key
            let attestation = try await service.attestKey(key, clientDataHash: Self.hash(text))
            return ["kind": "appattest", "keyId": key, "attestation": attestation.base64EncodedString()]
        } catch DCError.serverUnavailable {
            Problems.shared.note("App Attest: Apple does not answer")
            return nil
        } catch {
            Problems.shared.note("App Attest", error)
            latest = nil
            return nil
        }
    }

    public func accepted() {
        if let latest { defaults.set(latest, forKey: Self.kept) }
        latest = nil
    }

    public func forget() {
        defaults.removeObject(forKey: Self.kept)
        latest = nil
    }
}
