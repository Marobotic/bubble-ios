import AVFoundation
import BubbleCore
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers

/// Conversations on the phone, fed by the server's events and emptied into it by an outbox
/// that survives relaunch and keeps each conversation in order.
public final class LocalThreadStore: ThreadStore, @unchecked Sendable {
    private static let maxAttachment = 100 * 1024 * 1024
    private static let pending = "local-"

    private let store: LocalStore
    private let transport: any BubbleTransport
    private let files: FileStore
    private let me: @Sendable () -> PhoneNumber?
    private let name: @Sendable (PhoneNumber) -> String
    /// false in tests, which call `flush()` themselves.
    private let autoFlush: Bool
    private let typingNow = Live<[String: Set<PhoneNumber>]>([:])
    private let typingTurn = Live<[String: Int]>([:])
    private let typingSent = Live<[String: Date]>([:])
    private let drains = OneAtATime()
    private let backoff = Live<(scheduled: Bool, delay: Double)>((false, 2))

    /// Called for each new message from somebody else (for notifications).
    public var onIncoming: (@Sendable (Message, ChatThread) -> Void)?
    /// Called for each message from somebody blocked, which is kept and not shown.
    public var onKept: (@Sendable (Message) -> Void)?

    public init(store: LocalStore, transport: any BubbleTransport, files: FileStore,
                me: @escaping @Sendable () -> PhoneNumber?,
                name: @escaping @Sendable (PhoneNumber) -> String = { Numbers.display($0) },
                autoFlush: Bool = true) {
        self.store = store
        self.transport = transport
        self.files = files
        self.me = me
        self.name = name
        self.autoFlush = autoFlush
    }

    // MARK: Reading

    public func threads() -> AsyncStream<[ChatThread]> {
        store.observe { db in try LocalStore.threads(db) }
    }

    public func messages(in threadID: String) -> AsyncStream<[Message]> {
        store.observe { db in try LocalStore.messages(in: threadID, db) }
    }

    public func typing(in threadID: String) -> AsyncStream<Set<PhoneNumber>> {
        typingNow.stream { $0[threadID] ?? [] }
    }

    public func search(_ query: String) async -> [Message] {
        guard !query.isEmpty else { return [] }
        return (try? store.read { db in try LocalStore.search(query, db) }) ?? []
    }

    private func existing(_ id: String) throws -> ChatThread {
        guard let thread = try store.read({ db in try LocalStore.thread(id, db) }) else { throw BubbleError.notAllowed }
        return thread
    }

    private func myNumber() throws -> PhoneNumber {
        guard let number = me() else { throw BubbleError.signedOut }
        return number
    }

    // MARK: Conversations

    public func thread(with members: [PhoneNumber], groupName: String?) async throws -> ChatThread {
        let mine = try myNumber()
        let others = Array(Set(members)).filter { $0 != mine }.sorted { $0.e164 < $1.e164 }
        guard let first = others.first else { throw BubbleError.badNumber }
        if others.count == 1 {
            let id = ChatThread.directID(mine, first)
            // Offline and never looked up: assume yes, the server says so if not.
            let found = try? await transport.lookup([first])
            return try store.write { db in
                if let found { try LocalStore.savePerson(first, onBubble: !found.isEmpty, db) }
                var thread = try LocalStore.thread(id, db) ?? ChatThread(id: id, members: [first], lastActivity: .now)
                thread.bubbleAvailable = try LocalStore.onBubble(first, db) ?? true
                try LocalStore.save(thread, db)
                return thread
            }
        }
        let same = try store.read { db in
            try LocalStore.threads(db).first { $0.isGroup && !$0.left && Set($0.members) == Set(others) && $0.groupName == groupName }
        }
        if let same { return same }
        var thread = try await transport.createGroup(id: UUID().uuidString.lowercased(), name: groupName, members: others)
        thread.lastActivity = .now
        let created = thread
        try store.write { db in try LocalStore.save(created, db) }
        return created
    }

    public func markRead(_ threadID: String, sendReceipt: Bool) async {
        try? store.write { db in
            try LocalStore.change(thread: threadID, db) { $0.unread = 0 }
            guard sendReceipt,
                  let newest = try LocalStore.messages(in: threadID, db).last(where: { !$0.isMine && !$0.isSystem }),
                  try LocalStore.meta("read:\(threadID)", db) != newest.id else { return }
            try LocalStore.setMeta("read:\(threadID)", newest.id, db)
            try LocalStore.enqueue(.read, thread: threadID, target: newest.id, db)
        }
        kick(threadID)
    }

    public func markUnread(_ threadID: String) async { change(threadID) { $0.unread = max($0.unread, 1) } }
    public func setMuted(_ muted: Bool, threadID: String) async { change(threadID) { $0.muted = muted } }
    public func setPinned(_ pinned: Bool, threadID: String) async { change(threadID) { $0.pinned = pinned } }

    private func change(_ threadID: String, _ change: (inout ChatThread) -> Void) {
        try? store.write { db in try LocalStore.change(thread: threadID, db, change) }
    }

    public func deleteThread(_ threadID: String) async {
        try? store.write { db in try LocalStore.deleteThread(threadID, db) }
    }

    /// Called on every keystroke: says "typing" at most every 4 s, and "stopped" once.
    public func setTyping(_ typing: Bool, in threadID: String) async {
        let send = typingSent.update { sent -> Bool in
            if typing {
                if let last = sent[threadID], Date.now.timeIntervalSince(last) < 4 { return false }
                sent[threadID] = .now
                return true
            }
            return sent.removeValue(forKey: threadID) != nil
        }
        if send { await transport.typing(typing, conversation: threadID) }
    }

    // MARK: Messages

    public func send(_ message: OutgoingMessage, in threadID: String) async throws {
        let thread = try existing(threadID)
        guard !thread.left else { throw BubbleError.notAllowed }
        if !thread.isGroup, let other = thread.members.first,
           try store.read({ db in try LocalStore.onBubble(other, db) }) == false {
            throw BubbleError.notRegistered
        }
        guard message.text.utf16.count <= 20_000 else { throw BubbleError.tooBig }

        var attachments: [Attachment] = []
        for picked in message.attachments {
            guard let source = picked.url else { throw BubbleError.notAllowed }
            var attachment = await Self.measured(picked)
            guard attachment.size <= Self.maxAttachment else { throw BubbleError.tooBig }
            attachment.id = Self.pending + UUID().uuidString.lowercased()
            try files.keepCopy(of: source, as: attachment)
            attachment.url = nil
            attachments.append(attachment)
        }
        let stored = Message(id: message.id, threadID: threadID, text: message.text, attachments: attachments,
                             replyTo: message.replyTo, status: .sending)
        try store.write { db in
            try LocalStore.save(stored, db)
            try LocalStore.enqueue(.send, thread: threadID, target: stored.id, db)
        }
        kick(threadID)
    }

    public func retry(_ messageID: String, in threadID: String) async throws {
        try store.write { db in
            guard var message = try LocalStore.message(messageID, db), message.status == .failed else { return }
            message.status = .sending
            message.date = .now
            try LocalStore.save(message, db)
            try LocalStore.enqueue(.send, thread: threadID, target: messageID, db)
        }
        kick(threadID)
    }

    public func react(_ emoji: String?, to messageID: String, in threadID: String) async throws {
        try store.write { db in
            try LocalStore.change(message: messageID, db) { message in
                message.reactions.removeAll { $0.from == nil }
                if let emoji { message.reactions.append(Reaction(from: nil, emoji: emoji)) }
            }
            try LocalStore.enqueue(.react, thread: threadID, target: messageID, value: emoji, db)
        }
        kick(threadID)
    }

    public func edit(_ messageID: String, in threadID: String, text: String) async throws {
        guard text.utf16.count <= 20_000 else { throw BubbleError.tooBig }
        try store.write { db in
            guard var message = try LocalStore.message(messageID, db), message.isMine, !message.unsent else {
                throw BubbleError.notAllowed
            }
            message.text = text
            message.edited = true
            try LocalStore.save(message, db)
            // A message still waiting goes out with the new text; the edit that follows is harmless.
            try LocalStore.enqueue(.edit, thread: threadID, target: messageID, value: text, db)
        }
        kick(threadID)
    }

    public func unsend(_ messageID: String, in threadID: String) async throws {
        try store.write { db in
            guard var message = try LocalStore.message(messageID, db), message.isMine else { throw BubbleError.notAllowed }
            Self.retract(&message)
            try LocalStore.save(message, db)
            try LocalStore.enqueue(.unsend, thread: threadID, target: messageID, db)
        }
        kick(threadID)
    }

    private static func retract(_ message: inout Message) {
        message.unsent = true
        message.text = ""
        message.attachments = []
        message.reactions = []
    }

    public func deleteMessage(_ messageID: String, in threadID: String) async throws {
        try store.write { db in
            try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [messageID])
            try db.execute(sql: "DELETE FROM outbox WHERE target = ? AND kind = 'send'", arguments: [messageID])
        }
    }

    // MARK: Groups (these need the server now; they are not queued)

    public func renameGroup(_ threadID: String, to newName: String) async throws {
        _ = try await update(threadID, name: newName, add: [], remove: [])
        try note(newName.isEmpty ? "You removed the group name" : "You named the group “\(newName)”", in: threadID)
    }

    public func addMembers(_ members: [PhoneNumber], to threadID: String) async throws {
        _ = try await update(threadID, name: nil, add: members, remove: [])
        try note("You added \(members.map(name).joined(separator: ", "))", in: threadID)
    }

    public func leaveGroup(_ threadID: String) async throws {
        let mine = try myNumber()
        _ = try await transport.updateGroup(threadID, name: nil, add: [], remove: [mine])
        await deleteThread(threadID)
    }

    private func update(_ threadID: String, name: String?, add: [PhoneNumber], remove: [PhoneNumber]) async throws -> ChatThread {
        guard try existing(threadID).isGroup else { throw BubbleError.notAllowed }
        let new = try await transport.updateGroup(threadID, name: name, add: add, remove: remove)
        try store.write { db in try Self.merge(new, db) }
        return new
    }

    /// The server's view of a group, keeping what only this phone knows.
    private static func merge(_ new: ChatThread, _ db: Database) throws {
        var thread = try LocalStore.thread(new.id, db) ?? new
        thread.members = new.members
        thread.groupName = new.groupName
        thread.isGroup = true
        thread.left = new.left
        try LocalStore.save(thread, db)
    }

    private func note(_ text: String, in threadID: String) throws {
        try store.write { db in
            try LocalStore.save(Message(threadID: threadID, text: text, status: .read, isSystem: true), db)
        }
    }

    // MARK: Events from the server

    /// Stores one event. Returning means it is on disk and may be acknowledged.
    public func apply(_ event: TransportEvent) throws {
        let mine = try myNumber()
        switch event {
        case .message(let message):
            if try store.write({ db in try LocalStore.stop(.message(message), db) }) {
                onKept?(message)
            } else {
                try receive(message, mine: mine)
            }

        case .edited(let id, let threadID, let text):
            try store.write { db in
                try LocalStore.change(message: id, db) { message in
                    guard message.threadID == threadID, !message.unsent else { return }
                    message.text = text
                    message.edited = true
                }
            }

        case .unsent(let id, let threadID):
            try store.write { db in
                try LocalStore.change(message: id, db) { message in
                    if message.threadID == threadID { Self.retract(&message) }
                }
            }

        case .reaction(let messageID, let threadID, let from, let emoji):
            let who = from == mine ? nil : from
            try store.write { db in
                if let who, try LocalStore.isBlocked(who, db) { return }
                try LocalStore.change(message: messageID, db) { message in
                    guard message.threadID == threadID, !message.unsent else { return }
                    message.reactions.removeAll { $0.from == who }
                    if let emoji { message.reactions.append(Reaction(from: who, emoji: emoji)) }
                }
            }

        case .receipt(let threadID, let from, let kind, let upTo, let date):
            try store.write { db in
                if from == mine {
                    // I read it on another device: what came after `upTo` is still unread.
                    guard kind == .read else { return }
                    let limit = try LocalStore.message(upTo, db)?.date ?? date
                    let newer = try LocalStore.messages(in: threadID, db)
                        .filter { !$0.isMine && !$0.isSystem && $0.date > limit }.count
                    try LocalStore.change(thread: threadID, db) { $0.unread = min($0.unread, newer) }
                    return
                }
                let limit = try LocalStore.message(upTo, db)?.date ?? date
                let isGroup = try LocalStore.thread(threadID, db)?.isGroup == true
                for var message in try LocalStore.messages(in: threadID, db)
                where message.isMine && !message.isSystem && message.date <= limit
                    && message.status != .failed && message.status != .read
                    // A message still going out has this phone's clock; only the receipt that names it counts.
                    && (message.status != .sending || message.id == upTo) {
                    // A group only ever shows Delivered.
                    if kind == .read && !isGroup {
                        message.status = .read
                        message.readAt = date
                    } else if message.status != .delivered {
                        message.status = .delivered
                    } else {
                        continue
                    }
                    try LocalStore.save(message, db)
                }
            }

        case .group(let group, let change, let by, let date):
            try store.write { db in
                if change == "leave" && by == mine {
                    try LocalStore.deleteThread(group.id, db)
                    return
                }
                let before = try LocalStore.thread(group.id, db)
                if before == nil {
                    var new = group
                    if try LocalStore.isBlocked(by, db) { new.hiddenBy = by }
                    try LocalStore.save(new, db)
                }
                try Self.merge(group, db)
                guard let line = self.line(for: change, by: by, before: before, after: group, mine: mine) else { return }
                // The id makes a replayed event write the same line again, not a second one.
                let id = "\(group.id)/\(Int64((date.timeIntervalSince1970 * 1000).rounded()))/\(change)"
                try LocalStore.save(Message(id: id, threadID: group.id, date: date, text: line, status: .read, isSystem: true), db)
            }

        case .missedCall(let id, let from, let video, let date):
            let call = CallLogEntry(id: id, number: from, video: video, direction: .incoming, missed: true, date: date)
            try store.write { db in
                if try !LocalStore.stop(.call(call), db) { try LocalStore.save(call, db) }
            }

        case .profile(let user):
            try store.write { db in
                try LocalStore.savePerson(user.number, name: user.name, onBubble: true, replaceName: true, db)
            }

        case .typing(let threadID, let from, let on):
            setTyping(from, on: on && !store.isBlocked(from), in: threadID)
        }
    }

    private func line(for change: String, by: PhoneNumber, before: ChatThread?, after: ChatThread, mine: PhoneNumber) -> String? {
        let actor = by == mine ? "You" : name(by)
        let old = Set(before?.members ?? [])
        let new = Set(after.members)
        func list(_ numbers: Set<PhoneNumber>) -> String {
            numbers.map { name($0) }.sorted().joined(separator: ", ")
        }
        switch change {
        case "create": return "\(actor) created the group"
        case "rename":
            return after.groupName.map { "\(actor) named the group “\($0)”" } ?? "\(actor) removed the group name"
        case "add":
            let added = new.subtracting(old)
            return added.isEmpty ? "\(actor) added someone" : "\(actor) added \(list(added))"
        case "remove":
            if after.left { return "\(actor) removed you" }
            let gone = old.subtracting(new)
            return gone.isEmpty ? "\(actor) removed someone" : "\(actor) removed \(list(gone))"
        case "leave": return "\(actor) left"
        default: return nil
        }
    }

    private func receive(_ incoming: Message, mine: PhoneNumber) throws {
        var message = incoming
        message.status = message.isMine ? .sent : .delivered
        let stored = message
        let new: ChatThread? = try store.write { db in
            // Events can arrive twice.
            if try LocalStore.message(stored.id, db) != nil { return nil }
            var thread = try LocalStore.home(of: stored, mine: mine, db)
            try LocalStore.save(stored, db)
            if let from = stored.from {
                thread.unread += 1
                try LocalStore.savePerson(from, onBubble: true, db)
                try LocalStore.enqueue(.delivered, thread: thread.id, target: stored.id, db)
            }
            try LocalStore.save(thread, db)
            return stored.isMine ? nil : thread
        }
        if let from = stored.from { setTyping(from, on: false, in: stored.threadID) }
        if let new { onIncoming?(stored, new) }
        kick(stored.threadID)
    }

    /// Groups this number is already in (a new or reinstalled phone).
    public func adopt(_ groups: [ChatThread]) throws {
        try store.write { db in
            for group in groups { try Self.merge(group, db) }
        }
    }

    /// Typing expires 8 s after the last "on".
    private func setTyping(_ who: PhoneNumber, on: Bool, in threadID: String) {
        let key = "\(threadID)|\(who.e164)"
        let turn = typingTurn.update { turns -> Int in
            turns[key, default: 0] += 1
            return turns[key] ?? 0
        }
        typingNow.update { typing in
            if on {
                typing[threadID, default: []].insert(who)
            } else {
                typing[threadID]?.remove(who)
            }
        }
        guard on else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.typingTurn.value[key] == turn else { return }
            self.typingNow.update { $0[threadID]?.remove(who) }
        }
    }

    // MARK: Outbox

    private func kick(_ threadID: String) {
        guard autoFlush else { return }
        Task { await self.drain(threadID) }
    }

    /// Sends everything that is waiting: conversations side by side, each in order.
    public func flush() async {
        let threads = (try? store.read { db in try LocalStore.waitingThreads(db) }) ?? []
        await withTaskGroup(of: Void.self) { group in
            for thread in threads {
                group.addTask { await self.drain(thread) }
            }
        }
    }

    private func drain(_ threadID: String) async {
        await drains.run(threadID) { [self] in
            while let entry = try? store.read({ db in try LocalStore.nextEntry(thread: threadID, db) }) {
                do {
                    try await perform(entry)
                    backoff.update { $0.delay = 2 }
                } catch let error as BubbleError where error.isTransient || error == .signedOut {
                    // Stays queued; a lost connection is not worth a word.
                    if error.isTransient { scheduleRetry() }
                    return
                } catch {
                    refused(entry, error)
                }
                do {
                    try store.write { db in try LocalStore.remove(entry, db) }
                } catch {
                    return
                }
            }
        }
    }

    private func scheduleRetry() {
        guard autoFlush else { return }
        let wait = backoff.update { state -> Double? in
            guard !state.scheduled else { return nil }
            state.scheduled = true
            defer { state.delay = min(state.delay * 2, 60) }
            return state.delay
        }
        guard let wait else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            self?.backoff.update { $0.scheduled = false }
            await self?.flush()
        }
    }

    /// The server said no for good.
    private func refused(_ entry: OutboxEntry, _ error: any Error) {
        guard entry.kind == .send else { return }
        try? store.write { db in
            try LocalStore.change(message: entry.target, db) {
                $0.status = .failed
                $0.uploadProgress = nil
            }
            if error as? BubbleError == .notRegistered, let other = try LocalStore.thread(entry.thread, db)?.members.first {
                try LocalStore.savePerson(other, onBubble: false, db)
            }
        }
    }

    private func perform(_ entry: OutboxEntry) async throws {
        switch entry.kind {
        case .send:
            try await deliver(entry.target, conversation: entry.thread)
        case .edit:
            try await transport.edit(entry.target, conversation: entry.thread, text: entry.value ?? "")
        case .unsend:
            try await transport.unsend(entry.target, conversation: entry.thread)
        case .react:
            try await transport.react(entry.value, to: entry.target, conversation: entry.thread)
        case .delivered, .read:
            try await transport.receipt(entry.kind == .read ? .read : .delivered,
                                        conversation: entry.thread, upTo: entry.target)
        }
    }

    private func deliver(_ messageID: String, conversation: String) async throws {
        guard var message = try store.read({ db in try LocalStore.message(messageID, db) }), !message.unsent else { return }
        for index in message.attachments.indices where message.attachments[index].id.hasPrefix(Self.pending) {
            let local = message.attachments[index]
            guard let file = files.existing(local) else { throw BubbleError.server("The attachment is gone.") }
            let uploaded = try await transport.upload(file, mime: local.mime, name: local.name, progress: progress(for: messageID))
            var done = local
            done.id = uploaded.id
            done.size = uploaded.size
            files.rename(local, to: done)
            message.attachments[index] = done
            // Stored at once: a retry does not upload it again.
            let kept = message.attachments
            try store.write { db in try LocalStore.change(message: messageID, db) { $0.attachments = kept } }
        }
        let out = OutgoingMessage(id: message.id, text: message.text, attachments: message.attachments, replyTo: message.replyTo)
        let time = try await transport.send(out, conversation: conversation)
        try store.write { db in
            try LocalStore.change(message: messageID, db) {
                if $0.status == .sending || $0.status == .failed { $0.status = .sent }
                $0.date = time
                $0.uploadProgress = nil
            }
        }
    }

    /// Writes upload progress in steps of 5 %.
    private func progress(for messageID: String) -> @Sendable (Double) -> Void {
        let last = Live(0.0)
        let store = store
        return { fraction in
            let step = last.update { last -> Bool in
                guard fraction - last >= 0.05 else { return false }
                last = fraction
                return true
            }
            guard step else { return }
            try? store.write { db in
                try LocalStore.change(message: messageID, db) {
                    if $0.status == .sending { $0.uploadProgress = fraction }
                }
            }
        }
    }

    /// Size, and for pictures and videos the shape (so bubbles keep their place while loading).
    private static func measured(_ attachment: Attachment) async -> Attachment {
        var result = attachment
        guard let url = attachment.url else { return result }
        result.size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? attachment.size
        if attachment.kind == .photo, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int {
            // Orientations 5…8 are turned on their side.
            let turned = (info[kCGImagePropertyOrientation] as? Int ?? 1) > 4
            result.width = turned ? height : width
            result.height = turned ? width : height
        }
        if attachment.kind == .video {
            let asset = AVURLAsset(url: url)
            if let duration = try? await asset.load(.duration) { result.durationMs = Int(duration.seconds * 1000) }
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let shape = try? await track.load(.naturalSize, .preferredTransform) {
                let shown = shape.0.applying(shape.1)
                result.width = Int(abs(shown.width))
                result.height = Int(abs(shown.height))
            }
        }
        return result
    }
}

/// Runs the work for one key at a time; asking again while it runs makes it run once more.
actor OneAtATime {
    private var running: Set<String> = []
    private var again: Set<String> = []

    func run(_ key: String, _ work: @Sendable () async -> Void) async {
        if running.contains(key) {
            again.insert(key)
            return
        }
        running.insert(key)
        repeat {
            again.remove(key)
            await work()
        } while again.contains(key)
        running.remove(key)
    }
}
