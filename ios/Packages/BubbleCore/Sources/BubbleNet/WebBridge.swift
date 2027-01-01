import BubbleCore
import Foundation

// CONTRACT.md §5.7: what linked browsers see of this phone. It is relayed, never stored on the server.

struct BridgeAttachment: Codable, Equatable {
    var id: String
    var mime: String
    var name: String?
    var size: Int
    var w: Int?
    var h: Int?
    var durMs: Int?
    /// "local": only this phone has it so far.
    var source: String
}

struct BridgeReaction: Codable, Equatable {
    var emoji: String
    var from: String
}

struct BridgeMessage: Codable, Equatable {
    var id: String
    var threadId: String
    var conv: String
    var text: String
    var ts: Int64
    var direction: String
    var transport = "bubble"
    var status: String
    var sender: String?
    var senderName: String?
    var replyTo: String?
    var reactions: [BridgeReaction]?
    var edited: Bool?
    var unsent: Bool?
    var attachments: [BridgeAttachment]?
}

struct BridgeThread: Codable, Equatable {
    struct Participant: Codable, Equatable {
        var address: String
        var e164: String
        var name: String
        var onBubble: Bool
    }

    struct Last: Codable, Equatable {
        var id: String
        var text: String
        var ts: Int64
        var direction: String
        var transport = "bubble"
        var status: String
        var hasMedia: Bool
    }

    var id: String
    var conv: String
    var isGroup: Bool
    var name: String
    var participants: [Participant]
    var lastMessage: Last?
    var unreadCount: Int
    var pinned: Bool
    var muted: Bool
    var transport = "bubble"
}

struct BridgeContact: Codable, Equatable {
    struct Phone: Codable, Equatable {
        var raw: String
        var e164: String?
        var label: String
        var onBubble: Bool
    }

    var id: String
    var name: String
    var favourite: Bool
    var phones: [Phone]
}

struct BridgeCallLog: Codable, Equatable {
    var id: String
    var address: String
    var e164: String
    var name: String
    var direction: String
    var kind = "bubble"
    var video: Bool
    var ts: Int64
    var durationSec: Int
}

/// The `data` of every operation: one flat shape, as for frames.
private struct BridgeArgs: Decodable {
    var threadId: String?
    var address: String?
    var addresses: [String]?
    var before: Int64?
    var limit: Int?
    var pinned: Bool?
    var muted: Bool?
    var msgId: String?
    var messageId: String?
    var action: String?
    var emoji: String?
    var text: String?
    var attachmentId: String?
    var offset: Int?

    var targetMessageId: String? { msgId ?? messageId }
    var targetAddress: String? { address ?? addresses?.first }
}

private struct BridgeFailure: Error {
    var code: String
    var message: String

    static let badRequest = BridgeFailure(code: "bad_request", message: "The request is not complete")
    static let notFound = BridgeFailure(code: "not_found", message: "That is no longer on your iPhone")
    static let notSupported = BridgeFailure(code: "not_supported", message: "An iPhone can't do this for a browser")
}

/// Answers `bridge.req` from the linked browsers, and pushes what changes while one is connected.
public final class WebBridge: Sendable {
    private static let maxThreads = 2000
    private static let maxContacts = 10_000
    // The server closes a socket that sends more than 8 MB at once: everything here stays well under it.
    private static let maxPage = 2_000_000
    static let chunk = 1 << 20

    private let threads: any ThreadStore
    private let contacts: any ContactsStore
    private let attachments: any AttachmentSource
    private let transport: any BubbleTransport
    private let callLog: @Sendable () -> AsyncStream<[CallLogEntry]>
    private let settings: @Sendable () -> SettingsValues
    private let me: @Sendable () -> PhoneNumber?
    private let name: @Sendable (PhoneNumber) -> String
    private let send: @Sendable (Frame) async throws -> Void

    public init(threads: any ThreadStore, contacts: any ContactsStore, attachments: any AttachmentSource,
                transport: any BubbleTransport, callLog: @escaping @Sendable () -> AsyncStream<[CallLogEntry]>,
                settings: @escaping @Sendable () -> SettingsValues, me: @escaping @Sendable () -> PhoneNumber?,
                name: @escaping @Sendable (PhoneNumber) -> String,
                send: @escaping @Sendable (Frame) async throws -> Void) {
        self.threads = threads
        self.contacts = contacts
        self.attachments = attachments
        self.transport = transport
        self.callLog = callLog
        self.settings = settings
        self.me = me
        self.name = name
        self.send = send
    }

    // MARK: Requests

    public func handle(_ frame: Frame) async {
        guard frame.t == "bridge.req", let reqId = frame.reqId, let op = frame.op else { return }
        var reply = Frame("bridge.res") { $0.reqId = reqId }
        do {
            guard let mine = me() else { throw BubbleError.signedOut }
            let args: BridgeArgs
            do {
                args = try (frame.data ?? .object([:])).decoded(BridgeArgs.self)
            } catch {
                throw BridgeFailure.badRequest
            }
            reply.data = try await perform(op, args, mine: mine)
            reply.ok = true
        } catch {
            let failure = Self.failure(error)
            reply.ok = false
            reply.code = failure.code
            reply.message = String(failure.message.prefix(300))
        }
        // No connection: the server has told the browser already.
        try? await send(reply)
    }

    private static func failure(_ error: any Error) -> BridgeFailure {
        if let failure = error as? BridgeFailure { return failure }
        let code: String
        switch error as? BubbleError {
        case .notRegistered: code = "not_registered"
        case .notAllowed: code = "not_allowed"
        case .tooBig: code = "too_big"
        case .badNumber: code = "bad_number"
        default: code = "failed"
        }
        return BridgeFailure(code: code, message: error.localizedDescription)
    }

    private struct SyncInit: Encodable {
        var threads: [BridgeThread]
        var contacts: [BridgeContact]
        var callLog: [BridgeCallLog]
        var calls: [String] = []
        var sims: [String] = []
        var capabilities = ["sms": false, "cellularCalls": false, "bubbleCalls": true, "dualSim": false]
    }

    private struct Page: Encodable {
        var threadId: String
        var messages: [BridgeMessage]
        var hasMore: Bool
    }

    private struct Opened: Encodable { var thread: BridgeThread }

    private struct Media: Encodable {
        var id: String
        var mime: String
        var name: String?
        var size: Int
        var offset: Int
        var data: String
        var eof: Bool
    }

    private func perform(_ op: String, _ args: BridgeArgs, mine: PhoneNumber) async throws -> JSONValue {
        let done = JSONValue.object([:])
        switch op {
        case "sync.init":
            let conversations = await now(threads.threads()) ?? []
            let people = await now(contacts.contacts()) ?? []
            let calls = await now(callLog()) ?? []
            let shown = await bridged(people)
            return try JSONValue(SyncInit(threads: bridged(conversations), contacts: shown, callLog: bridged(calls)))

        case "thread.messages":
            let id = try await thread(args).id
            var all = (await now(threads.messages(in: id)) ?? []).filter { !$0.isSystem }
            if let before = args.before { all = all.filter { Self.milliseconds($0.date) < before } }
            let limit = min(max(args.limit ?? 50, 1), 200)
            var page: [BridgeMessage] = []
            var size = 0
            for message in all.suffix(limit).reversed() {
                let next = bridged(message, mine: mine)
                size += try JSONEncoder().encode(next).count
                if size > Self.maxPage && !page.isEmpty { break }
                page.append(next)
            }
            return try JSONValue(Page(threadId: id, messages: page.reversed(), hasMore: all.count > page.count))

        case "thread.open":
            if args.threadId != nil { return try JSONValue(Opened(thread: bridged(try await thread(args)))) }
            guard let number = args.targetAddress.flatMap({ PhoneNumber(e164: $0) }) else { throw BubbleError.badNumber }
            guard try await !transport.lookup([number]).isEmpty else { throw BubbleError.notRegistered }
            return try JSONValue(Opened(thread: bridged(try await threads.thread(with: [number], groupName: nil))))

        case "thread.markRead":
            await threads.markRead(try await thread(args).id, sendReceipt: settings().sendReadReceipts)
            return done

        case "thread.pin":
            guard let pinned = args.pinned else { throw BridgeFailure.badRequest }
            await threads.setPinned(pinned, threadID: try await thread(args).id)
            return done

        case "thread.mute":
            guard let muted = args.muted else { throw BridgeFailure.badRequest }
            await threads.setMuted(muted, threadID: try await thread(args).id)
            return done

        case "thread.delete":
            await threads.deleteThread(try await thread(args).id)
            return done

        case "msg.action":
            let target = try await message(args)
            let (id, thread) = (target.id, target.threadID)
            switch args.action {
            case "delete": try await threads.deleteMessage(id, in: thread)
            case "retry": try await threads.retry(id, in: thread)
            case "unsend": try await threads.unsend(id, in: thread)
            case "react":
                // No emoji takes the reaction away.
                guard (args.emoji?.count ?? 1) == 1 else { throw BridgeFailure.badRequest }
                try await threads.react(args.emoji, to: id, in: thread)
            case "edit":
                guard let text = args.text, !text.isEmpty else { throw BridgeFailure.badRequest }
                try await threads.edit(id, in: thread, text: text)
            default: throw BridgeFailure.notSupported
            }
            return done

        case "media.get":
            // Only what hangs on a message that is shown: an id alone opens nothing.
            guard let attachment = try await message(args).attachments.first(where: { $0.id == args.attachmentId }) else {
                throw BridgeFailure.notFound
            }
            let file = try FileHandle(forReadingFrom: try await attachments.file(for: attachment))
            defer { try? file.close() }
            let size = Int(try file.seekToEnd())
            let offset = args.offset ?? 0
            guard offset >= 0, offset <= size else { throw BridgeFailure.badRequest }
            try file.seek(toOffset: UInt64(offset))
            let part = try file.read(upToCount: Self.chunk) ?? Data()
            return try JSONValue(Media(id: attachment.id, mime: attachment.mime, name: attachment.name, size: size,
                                       offset: offset, data: part.base64EncodedString(), eof: offset + part.count >= size))

        default:
            // `sms.send` and `call.action` too: they are about SMS and phone calls.
            throw BridgeFailure.notSupported
        }
    }

    private func now<T>(_ stream: AsyncStream<T>) async -> T? {
        var values = stream.makeAsyncIterator()
        return await values.next()
    }

    private func thread(_ args: BridgeArgs) async throws -> ChatThread {
        guard let id = args.threadId else { throw BridgeFailure.badRequest }
        guard let thread = await now(threads.threads())?.first(where: { $0.id == id }) else { throw BridgeFailure.notFound }
        return thread
    }

    private func message(_ args: BridgeArgs) async throws -> Message {
        let id = try await thread(args).id
        guard let wanted = args.targetMessageId,
              let message = await now(threads.messages(in: id))?.first(where: { $0.id == wanted && !$0.isSystem }) else {
            throw BridgeFailure.notFound
        }
        return message
    }

    // MARK: Pushes

    /// Pushes only while a browser is there (the contract's rule).
    public func watch(_ browsers: AsyncStream<[LinkedBrowser]>) async {
        var pushing: Task<Void, Never>?
        for await list in browsers {
            if list.isEmpty {
                pushing?.cancel()
                pushing = nil
            } else if pushing == nil {
                pushing = Task { await self.pushChanges() }
            }
        }
        pushing?.cancel()
    }

    private func pushChanges() async {
        async let conversations: Void = changes(threads.threads()) { [self] before, after in
            guard let mine = me() else { return }
            let old = Dictionary(uniqueKeysWithValues: before.compactMap { thread in thread.lastMessage.map { (thread.id, $0) } })
            for thread in after {
                guard let last = thread.lastMessage, !last.isSystem else { continue }
                let message = bridged(last, mine: mine)
                if old[thread.id].map({ bridged($0, mine: mine) }) != message {
                    await push("message.upsert", Upsert(threadId: thread.id, message: message))
                }
            }
            let list = bridged(after)
            if list != bridged(before) { await push("threads.changed", ["threads": list]) }
        }
        async let people: Void = changes(contacts.contacts()) { [self] _, after in
            await push("contacts.changed", ["contacts": await bridged(after)])
        }
        async let calls: Void = changes(callLog()) { [self] _, after in
            await push("callLog.changed", ["callLog": bridged(after)])
        }
        _ = await (conversations, people, calls)
    }

    private struct Upsert: Encodable {
        var threadId: String
        var message: BridgeMessage
    }

    /// Calls `changed` for every value that differs from the one before. The first is what `sync.init` gives.
    private func changes<T: Equatable>(_ stream: AsyncStream<T>, _ changed: (T, T) async -> Void) async {
        var last: T?
        for await value in stream {
            if let last, last != value { await changed(last, value) }
            last = value
        }
    }

    private func push(_ event: String, _ data: some Encodable) async {
        guard let value = try? JSONValue(data) else { return }
        try? await send(Frame("bridge.push") {
            $0.event = event
            $0.data = value
        })
    }

    // MARK: The shapes

    private static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    private static func status(_ message: Message) -> String { message.isMine ? message.status.rawValue : "received" }

    private func bridged(_ list: [ChatThread]) -> [BridgeThread] { list.prefix(Self.maxThreads).map { bridged($0) } }

    private func bridged(_ thread: ChatThread) -> BridgeThread {
        let people = thread.members.map {
            BridgeThread.Participant(address: $0.e164, e164: $0.e164, name: name($0),
                                     onBubble: thread.isGroup || thread.bubbleAvailable)
        }
        let last = thread.lastMessage.map {
            // A preview: the whole text comes with `thread.messages`.
            BridgeThread.Last(id: $0.id, text: String($0.text.prefix(200)), ts: Self.milliseconds($0.date),
                              direction: $0.isMine ? "out" : "in", status: Self.status($0), hasMedia: !$0.attachments.isEmpty)
        }
        return BridgeThread(id: thread.id, conv: thread.id, isGroup: thread.isGroup,
                            name: thread.groupName ?? people.map(\.name).joined(separator: ", "), participants: people,
                            lastMessage: last, unreadCount: thread.unread, pinned: thread.pinned, muted: thread.muted)
    }

    private func bridged(_ message: Message, mine: PhoneNumber) -> BridgeMessage {
        let reactions = message.reactions.map { BridgeReaction(emoji: $0.emoji, from: ($0.from ?? mine).e164) }
        let files = message.attachments.map {
            BridgeAttachment(id: $0.id, mime: $0.mime, name: $0.name, size: $0.size, w: $0.width, h: $0.height,
                             durMs: $0.durationMs, source: $0.id.hasPrefix("local-") ? "local" : "bubble")
        }
        return BridgeMessage(
            id: message.id, threadId: message.threadID, conv: message.threadID, text: message.text,
            ts: Self.milliseconds(message.date), direction: message.isMine ? "out" : "in", status: Self.status(message),
            sender: message.from?.e164, senderName: message.from.map { name($0) }, replyTo: message.replyTo,
            reactions: reactions.isEmpty ? nil : reactions,
            edited: message.edited ? true : nil, unsent: message.unsent ? true : nil,
            attachments: files.isEmpty ? nil : files)
    }

    private func bridged(_ list: [Contact]) async -> [BridgeContact] {
        let shown = list.prefix(Self.maxContacts)
        let numbers = shown.flatMap { $0.numbers.compactMap(\.number) }
        // Offline the client answers from what it learned before.
        let onBubble = Set(((try? await transport.lookup(numbers)) ?? []).map(\.number))
        let favourites = Set((settings().favourites ?? []).map(\.number))
        return shown.map { contact in
            BridgeContact(
                id: contact.id, name: contact.name,
                favourite: contact.numbers.contains { $0.number.map(favourites.contains) ?? false },
                phones: contact.numbers.map {
                    BridgeContact.Phone(raw: $0.raw, e164: $0.number?.e164, label: $0.label,
                                        onBubble: $0.number.map(onBubble.contains) ?? false)
                })
        }
    }

    private func bridged(_ log: [CallLogEntry]) -> [BridgeCallLog] {
        log.map {
            BridgeCallLog(id: $0.id, address: $0.number.e164, e164: $0.number.e164, name: name($0.number),
                          direction: $0.missed && $0.direction == .incoming ? "missed" : $0.direction == .incoming ? "in" : "out",
                          video: $0.video, ts: Self.milliseconds($0.date), durationSec: Int($0.duration))
        }
    }
}
