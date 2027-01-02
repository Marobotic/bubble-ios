import BubbleCore
import Foundation

extension BubbleError {
    /// The server's error code (contract §4) as the app's error.
    init(code: String, message: String?, status: Int = 400) {
        switch code {
        case "not_registered": self = .notRegistered
        case "not_member", "not_author": self = .notAllowed
        case "too_big": self = .tooBig
        case "unauthorized": self = .signedOut
        case "slow_down": self = .slowDown
        case "gateway_offline": self = .cannotEnable(.gateway)
        case "iphone_check_not_set_up": self = .cannotEnable(.iPhoneCheck)
        case "attestation_needed", "bad_challenge": self = .notChecked
        case "claim_refused": self = .refused
        case "no_caller_id": self = .hiddenNumber
        case "try_again": self = .server(message.flatMap { $0.isEmpty ? nil : $0 } ?? "That didn't work. Try again.")
        case "bad_number": self = .badNumber
        case "internal": self = .unavailable
        default:
            if status == 401 { self = .signedOut }
            else if status == 429 { self = .slowDown }
            else if status >= 500 && status != 502 { self = .unavailable }
            else if let message, !message.isEmpty { self = .server(message) }
            else { self = .unavailable }
        }
    }

    /// Worth trying again later without telling anyone.
    var isTransient: Bool { self == .offline || self == .unavailable }
}

struct Empty: Decodable {}

struct ErrorAnswer: Decodable {
    struct Body: Decodable { let code: String; let message: String? }
    let error: Body
}

struct MethodsAnswer: Decodable {
    struct Gateway: Decodable { let number: String; let country: String? }
    /// Which phones cannot enable there now, whatever they show.
    struct Problems: Decodable { let ios: ErrorAnswer.Body? }
    let methods: [String]
    let gateway: Gateway?
    /// One for each country. Missing from an older server, which has only the one above.
    let gateways: [Gateway]?
    let problems: Problems?
}
struct ChallengeAnswer: Decodable { let challenge: String; let expiresIn: Int }
struct DetectAnswer: Decodable { let verifyId: String; let gateway: MethodsAnswer.Gateway; let expiresIn: Int }
/// `GET /verify/wait`: only a `state` ("waiting") while the call has not arrived.
struct WaitAnswer: Decodable { let token: String?; let number: String?; let state: String?; let waiting: Bool? }
/// `state` is mine, "provisional" or "proven"; only in `GET /me`.
struct ProfileAnswer: Decodable { let number: String; let name: String?; let avatar: String?; let state: String? }
struct LookupAnswer: Decodable { let registered: [ProfileAnswer] }
struct GroupAnswer: Decodable { let conv: String; let name: String?; let members: [String]; let ts: Int64 }
struct GroupsAnswer: Decodable { let groups: [GroupAnswer] }
struct NumbersAnswer: Decodable { let numbers: [String] }
struct LinkAnswer: Decodable { let device: LinkedBrowser }
struct LinkedAnswer: Decodable { let devices: [LinkedBrowser] }
struct LinksAnswer: Decodable { let events: [WireEvent] }
struct HealthAnswer: Decodable { let version: String?; let attestation: Bool? }
#if TEST_BUILD
struct TestCodeAnswer: Decodable { let verifyId: String; let devCode: String? }
struct TestSignInAnswer: Decodable {
    struct Other: Decodable { let name: String }
    let token: String
    let otherDevices: [Other]
}
#endif
struct UploadAnswer: Decodable { let id: String; let mime: String; let size: Int }

/// `GET /turn`.
public struct IceServers: Codable, Equatable, Sendable {
    public struct Server: Codable, Equatable, Sendable {
        public var urls: [String]
        public var username: String?
        public var credential: String?
    }

    public var iceServers: [Server]
    public var ttl: Int
}

struct API: Sendable {
    /// `https://host`, without `/api/v1`.
    let base: URL
    let session: URLSession

    func request(_ method: String, _ path: String, token: String?, query: [String: String] = [:],
                 json: [String: Any?]? = nil) throws -> URLRequest {
        var url = base.appendingPathComponent("api/v1/\(path)")
        if !query.isEmpty { url.append(queryItems: query.map { URLQueryItem(name: $0.key, value: $0.value) }) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            // A nil value is sent as null (that is how an avatar is removed).
            request.httpBody = try JSONSerialization.data(withJSONObject: json.mapValues { value -> Any in value ?? NSNull() })
        }
        return request
    }

    var socketURL: URL {
        var parts = URLComponents(url: base.appendingPathComponent("api/v1/ws"), resolvingAgainstBaseURL: false)!
        parts.scheme = parts.scheme == "http" ? "ws" : "wss"
        return parts.url!
    }

    func answer<T: Decodable>(_ type: T.Type, _ data: Data, _ response: URLResponse) throws -> T {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let failure = try? JSONDecoder().decode(ErrorAnswer.self, from: data)
            throw BubbleError(code: failure?.error.code ?? "", message: failure?.error.message, status: status)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw BubbleError.unavailable
        }
    }

    /// Without the query: it can hold an id that signs somebody in.
    private static func place(_ request: URLRequest) -> String { "\(request.httpMethod ?? "") \(request.url?.path ?? "")" }

    func call<T: Decodable>(_ type: T.Type, _ request: URLRequest) async throws -> T {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            Problems.shared.note(Self.place(request), error)
            throw BubbleError.offline
        }
        do {
            return try answer(type, data, response)
        } catch {
            let failure = try? JSONDecoder().decode(ErrorAnswer.self, from: data)
            Problems.shared.note("\(Self.place(request)): \((response as? HTTPURLResponse)?.statusCode ?? 0) \(failure?.error.code ?? "")")
            throw error
        }
    }
}
