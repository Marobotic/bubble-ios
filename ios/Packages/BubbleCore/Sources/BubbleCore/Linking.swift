import Foundation

// Bubble Web: a browser linked to this phone (CONTRACT.md §5.7).

public struct LinkedBrowser: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var name: String
    /// Milliseconds since 1970; only the list has it.
    public var lastSeen: Int64?
    public var online: Bool?

    public init(id: String, name: String, lastSeen: Int64? = nil, online: Bool? = nil) {
        self.id = id
        self.name = name
        self.lastSeen = lastSeen
        self.online = online
    }
}

/// What the browser shows: a QR code, or the short code under it.
public enum LinkCode: Hashable, Identifiable, Sendable {
    case qr(linkID: String, code: String)
    case manual(String)

    public var id: Self { self }

    /// `bubble-link:v1:<linkId>:<code>`; nil for any other QR code.
    public init?(qr text: String) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == "bubble-link", parts[1] == "v1", UUID(uuidString: parts[2]) != nil,
              parts[3].range(of: "^[A-Za-z0-9_-]{1,100}$", options: .regularExpression) != nil else { return nil }
        self = .qr(linkID: parts[2], code: parts[3])
    }

    /// `XXXX-XXXX` however it was typed. The server's alphabet has no 0, O, 1 or I.
    public init?(typed text: String) {
        let code = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard code.range(of: "^[A-HJ-NP-Z2-9]{8}$", options: .regularExpression) != nil else { return nil }
        self = .manual("\(code.prefix(4))-\(code.suffix(4))")
    }
}
