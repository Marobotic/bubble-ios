import BubbleCore
import Foundation

/// One WebSocket connection.
public protocol SocketConnection: AnyObject, Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    /// After `receive` threw: the server says this token is no good.
    var isSignedOut: Bool { get }
    /// After `receive` threw: why the server closed it, in one word, if it said so.
    var closeReason: String? { get }
    /// After `receive` threw: a newer connection of this device took over (close code 4000).
    var isReplaced: Bool { get }
    func close()
}

final class URLSessionSocket: SocketConnection, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(session: URLSession, request: URLRequest) {
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 4 * 1024 * 1024
        task.resume()
    }

    func send(_ text: String) async throws { try await task.send(.string(text)) }

    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: return ""
        }
    }

    var isSignedOut: Bool {
        (task.response as? HTTPURLResponse)?.statusCode == 401 || task.closeCode.rawValue == 4001
    }

    var closeReason: String? { task.closeReason.map { String(decoding: $0, as: UTF8.self) } }

    var isReplaced: Bool { task.closeCode.rawValue == 4000 }

    func close() { task.cancel(with: .goingAway, reason: nil) }
}

/// Keeps one socket up: ping, `rid` matching, store-then-ack, reconnect with backoff.
public actor SocketClient {
    private let connect: @Sendable () -> (any SocketConnection)?
    /// Events, typing and call frames. Must not wait for a `request` answer: the read loop is waiting for it.
    private let onFrame: @Sendable (Frame) async throws -> Void
    private let onReady: @Sendable () -> Void
    private let onSignedOut: @Sendable (_ reason: String?) -> Void
    private let pingInterval: Duration
    private let requestTimeout: Duration

    private var connection: (any SocketConnection)?
    private var running = false
    private var generation = 0
    private var sleeper: Task<Void, Error>?
    private var pending: [String: CheckedContinuation<Frame, any Error>] = [:]
    private var lastHeard = Date.now
    private var attempt = 0
    /// Times in a row we were replaced; a connection that lasts a minute forgives them.
    private var replaced = 0
    private let backoffUnit: Duration
    public private(set) var isReady = false

    public init(connect: @escaping @Sendable () -> (any SocketConnection)?,
                onFrame: @escaping @Sendable (Frame) async throws -> Void,
                onReady: @escaping @Sendable () -> Void = {},
                onSignedOut: @escaping @Sendable (_ reason: String?) -> Void = { _ in },
                pingInterval: Duration = .seconds(30),
                requestTimeout: Duration = .seconds(20),
                backoffUnit: Duration = .seconds(1)) {
        self.connect = connect
        self.onFrame = onFrame
        self.onReady = onReady
        self.onSignedOut = onSignedOut
        self.pingInterval = pingInterval
        self.requestTimeout = requestTimeout
        self.backoffUnit = backoffUnit
    }

    public func start() {
        guard !running else { return }
        running = true
        generation += 1
        attempt = 0
        let mine = generation
        Task { await self.run(mine) }
    }

    public func stop() {
        running = false
        generation += 1
        sleeper?.cancel()
        drop()
    }

    /// The network changed or the app came back: reconnect now.
    public func kick() {
        attempt = 0
        sleeper?.cancel()
        drop()
    }

    /// The app came back. A connection that was heard from just now stays: a linked browser would lose its phone for a moment.
    public func freshen() {
        if isReady, Date.now.timeIntervalSince(lastHeard) < Double(pingInterval.components.seconds) * 1.5 { return }
        kick()
    }

    /// Something is waiting for the connection: skip the rest of the backoff.
    public func hurry() {
        attempt = 0
        sleeper?.cancel()
    }

    /// Waits for the replay to finish. False if it did not within `timeout`.
    public func waitUntilReady(timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !isReady {
            guard running, ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// Sends with a `rid` and returns the matching `ok`; an `err` becomes a `BubbleError`.
    public func request(_ frame: Frame) async throws -> Frame {
        guard isReady, let connection else { throw BubbleError.offline }
        var frame = frame
        let rid = UUID().uuidString.lowercased()
        frame.rid = rid
        let text = try frame.json()
        let timeout = requestTimeout
        let answer: Frame = try await withCheckedThrowingContinuation { continuation in
            pending[rid] = continuation
            Task {
                do { try await connection.send(text) } catch { await self.fail(rid) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                await self.fail(rid)
            }
        }
        if answer.t == "err" { throw BubbleError(code: answer.code ?? "", message: answer.message) }
        return answer
    }

    /// Sends and forgets (typing, call signalling).
    public func send(_ frame: Frame) async throws {
        guard isReady, let connection else { throw BubbleError.offline }
        try await connection.send(try frame.json())
    }

    // MARK: -

    private func fail(_ rid: String) {
        pending.removeValue(forKey: rid)?.resume(throwing: BubbleError.offline)
    }

    private func drop() {
        connection?.close()
        connection = nil
        isReady = false
        let waiting = pending
        pending = [:]
        for continuation in waiting.values { continuation.resume(throwing: BubbleError.offline) }
    }

    private func run(_ mine: Int) async {
        while mine == generation {
            guard let socket = connect() else { break }
            connection = socket
            lastHeard = .now
            let opened = Date.now
            let heartbeat = Task { await self.beat(socket) }
            do {
                while mine == generation {
                    let text = try await socket.receive()
                    lastHeard = .now
                    try await handle(text, from: socket)
                }
            } catch {
                // Lost, closed, or an event could not be stored: reconnect and have it replayed.
                if mine == generation, connection != nil { Problems.shared.note("Socket", error) }
            }
            heartbeat.cancel()
            let signedOut = socket.isSignedOut
            let reason = socket.closeReason
            let wasReplaced = socket.isReplaced
            if Date.now.timeIntervalSince(opened) >= 60 { replaced = 0 }
            socket.close()
            guard mine == generation else { return }
            drop()
            if signedOut {
                running = false
                onSignedOut(reason)
                return
            }
            let delay: Duration
            if wasReplaced {
                // Doubles up to 60 s and is not reset by getting `ready`: never a tight loop.
                replaced += 1
                delay = backoffUnit * min(60, 1 << min(replaced, 6))
            } else {
                attempt += 1
                delay = backoffUnit * min(30, 1 << (min(attempt, 6) - 1)) + backoffUnit * Int.random(in: 0...100) / 100
            }
            let pause = Task { try await Task.sleep(for: delay) }
            sleeper = pause
            _ = await pause.result
        }
        if mine == generation { running = false }
    }

    private func handle(_ text: String, from socket: any SocketConnection) async throws {
        guard let frame = Frame.parse(text) else { return }
        switch frame.t {
        case "ready":
            isReady = true
            attempt = 0
            onReady()
        case "pong":
            break
        case "ok", "err":
            if let rid = frame.rid { pending.removeValue(forKey: rid)?.resume(returning: frame) }
        case "ev":
            try await onFrame(frame)
            if let seq = frame.seq {
                try await socket.send(try Frame("ack") { $0.seq = seq }.json())
            }
        default:
            try await onFrame(frame)
        }
    }

    /// Ping every 30 s; a side that hears nothing for two and a half pings closes.
    private func beat(_ socket: any SocketConnection) async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: pingInterval) } catch { return }
            if Date.now.timeIntervalSince(lastHeard) > Double(pingInterval.components.seconds) * 2.5 {
                socket.close()
                return
            }
            try? await socket.send(try Frame("ping").json())
        }
    }
}
