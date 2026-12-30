import BubbleCore
import Foundation
import GRDB

struct OutboxEntry: Equatable {
    enum Kind: String { case send, edit, unsend, react, delivered, read }
    var seq: Int64
    var thread: String
    var kind: Kind
    /// The message the entry is about (for receipts: "up to").
    var target: String
    var value: String?
}

/// What is kept on the phone. Models are stored as JSON next to the columns that are searched.
public final class LocalStore: Sendable {
    private let queue: DatabaseQueue

    /// `path` nil = in memory (tests).
    public init(path: String?) throws {
        if let path {
            queue = try DatabaseQueue(path: path)
        } else {
            queue = try DatabaseQueue()
        }
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE thread(id TEXT PRIMARY KEY, json BLOB NOT NULL);
                CREATE TABLE message(id TEXT PRIMARY KEY, thread TEXT NOT NULL, date DOUBLE NOT NULL, text TEXT NOT NULL, json BLOB NOT NULL);
                CREATE INDEX message_thread ON message(thread, date);
                CREATE TABLE outbox(seq INTEGER PRIMARY KEY AUTOINCREMENT, thread TEXT NOT NULL, kind TEXT NOT NULL, target TEXT NOT NULL, value TEXT);
                CREATE TABLE person(number TEXT PRIMARY KEY, name TEXT, onBubble INTEGER);
                CREATE TABLE call(id TEXT PRIMARY KEY, date DOUBLE NOT NULL, json BLOB NOT NULL);
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                """)
        }
        migrator.registerMigration("v2") { db in
            try db.execute(sql: """
                CREATE TABLE block(number TEXT PRIMARY KEY, state TEXT NOT NULL);
                CREATE TABLE kept(id TEXT PRIMARY KEY, number TEXT NOT NULL, date DOUBLE NOT NULL, json BLOB NOT NULL);
                CREATE TABLE report(number TEXT PRIMARY KEY, call INTEGER NOT NULL, text TEXT);
                """)
        }
        // One person with several numbers: see LocalPeople.
        migrator.registerMigration("v3") { db in
            try db.execute(sql: """
                CREATE TABLE link(was TEXT NOT NULL, next TEXT NOT NULL, date DOUBLE NOT NULL, PRIMARY KEY(was, next));
                CREATE TABLE gone(number TEXT PRIMARY KEY, date DOUBLE NOT NULL, stays TEXT);
                CREATE TABLE place(number TEXT PRIMARY KEY, thread TEXT NOT NULL);
                """)
        }
        try migrator.migrate(queue)
    }

    /// One transaction: everything in it is on disk when this returns.
    func write<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }
    /// Also from inside `write`: what to call somebody is looked up while a line about them is written.
    func read<T>(_ body: (Database) throws -> T) throws -> T { try queue.unsafeReentrantRead(body) }

    /// The current result of `fetch`, then a new one after every change to what it read.
    func observe<T: Sendable>(_ fetch: @escaping @Sendable (Database) throws -> T) -> AsyncStream<T> {
        let queue = queue
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    for try await value in ValueObservation.tracking(fetch).values(in: queue) {
                        continuation.yield(value)
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Another number's history never carries over.
    public func setOwner(_ number: PhoneNumber) throws {
        try write { db in
            if let old = try Self.meta("owner", db) {
                if old != number.e164 { try Self.wipe(db) } else { try Self.forgetLinks(mine: number, db) }
            }
            try Self.setMeta("owner", number.e164, db)
            // The server forgets the list when the number leaves Bubble: it is told again.
            try db.execute(sql: "UPDATE block SET state = 'add' WHERE state = 'on'")
        }
    }

    public func wipe() throws {
        try write { db in try Self.wipe(db) }
    }

    private static func wipe(_ db: Database) throws {
        for table in ["thread", "message", "outbox", "person", "call", "meta", "block", "kept", "report", "link", "gone", "place"] {
            try db.execute(sql: "DELETE FROM \(table)")
        }
    }

    static func meta(_ key: String, _ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key])
    }

    static func setMeta(_ key: String, _ value: String, _ db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", arguments: [key, value])
    }

    // MARK: Threads

    static func thread(_ id: String, _ db: Database) throws -> ChatThread? {
        let json = try Data.fetchOne(db, sql: "SELECT json FROM thread WHERE id = ?", arguments: [id])
        return try json.map { try JSONDecoder().decode(ChatThread.self, from: $0) }
    }

    static func save(_ thread: ChatThread, _ db: Database) throws {
        var stored = thread
        stored.lastMessage = nil
        let json = try JSONEncoder().encode(stored)
        try db.execute(sql: "INSERT OR REPLACE INTO thread(id, json) VALUES (?, ?)", arguments: [thread.id, json])
    }

    static func change(thread id: String, _ db: Database, _ change: (inout ChatThread) -> Void) throws {
        guard var thread = try thread(id, db) else { return }
        change(&thread)
        try save(thread, db)
    }

    /// Pinned first, then newest, each with its last message.
    static func threads(_ db: Database) throws -> [ChatThread] {
        let rows = try Data.fetchAll(db, sql: "SELECT json FROM thread")
        var list: [ChatThread] = []
        for json in rows {
            var thread = try JSONDecoder().decode(ChatThread.self, from: json)
            if thread.hiddenBy != nil { continue }
            let last = try Data.fetchOne(db, sql: "SELECT json FROM message WHERE thread = ? ORDER BY date DESC, rowid DESC LIMIT 1",
                                         arguments: [thread.id])
            thread.lastMessage = try last.map { try JSONDecoder().decode(Message.self, from: $0) }
            thread.lastActivity = thread.lastMessage?.date ?? thread.lastActivity
            if !thread.isGroup, let other = thread.members.first {
                thread.bubbleAvailable = try onBubble(other, db) ?? true
            }
            list.append(thread)
        }
        return list.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.lastActivity > $1.lastActivity
        }
    }

    /// Where a message belongs: its conversation, or a new one.
    static func home(of message: Message, mine: PhoneNumber, _ db: Database) throws -> ChatThread {
        if var found = try thread(message.threadID, db) {
            found.hiddenBy = nil
            return found
        }
        if message.threadID.hasPrefix("d:") {
            var them = message.from
            if them == nil, let number = Self.other(in: message.conversation ?? message.threadID, mine: mine) {
                them = try Self.people(db).newest(number)
            }
            if let them { try sayNewOwner(of: them, in: message.threadID, db) }
            return ChatThread(id: message.threadID, members: them.map { [$0] } ?? [], lastActivity: message.date)
        }
        return ChatThread(id: message.threadID, members: message.from.map { [$0] } ?? [], isGroup: true, lastActivity: message.date)
    }

    static func deleteThread(_ id: String, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM thread WHERE id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM message WHERE thread = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM outbox WHERE thread = ?", arguments: [id])
    }

    // MARK: Messages

    static func message(_ id: String, _ db: Database) throws -> Message? {
        let json = try Data.fetchOne(db, sql: "SELECT json FROM message WHERE id = ?", arguments: [id])
        return try json.map { try JSONDecoder().decode(Message.self, from: $0) }
    }

    static func messages(in thread: String, _ db: Database) throws -> [Message] {
        try Data.fetchAll(db, sql: "SELECT json FROM message WHERE thread = ? ORDER BY date, rowid", arguments: [thread])
            .map { try JSONDecoder().decode(Message.self, from: $0) }
    }

    static func save(_ message: Message, _ db: Database) throws {
        var stored = message
        // Paths change between installs; files are found again by attachment id.
        for index in stored.attachments.indices { stored.attachments[index].url = nil }
        let json = try JSONEncoder().encode(stored)
        try db.execute(sql: """
            INSERT INTO message(id, thread, date, text, json) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET date = excluded.date, text = excluded.text, json = excluded.json
            """, arguments: [message.id, message.threadID, message.date.timeIntervalSince1970, message.text, json])
    }

    static func change(message id: String, _ db: Database, _ change: (inout Message) -> Void) throws {
        guard var message = try message(id, db) else { return }
        change(&message)
        try save(message, db)
    }

    static func search(_ query: String, _ db: Database) throws -> [Message] {
        let escaped = query.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return try Data.fetchAll(db, sql: "SELECT json FROM message WHERE text LIKE ? ESCAPE '\\' ORDER BY date DESC LIMIT 100",
                                 arguments: ["%\(escaped)%"])
            .map { try JSONDecoder().decode(Message.self, from: $0) }
            .filter { !$0.isSystem }
    }

    // MARK: Outbox

    static func enqueue(_ kind: OutboxEntry.Kind, thread: String, target: String, value: String? = nil, _ db: Database) throws {
        if kind == .delivered || kind == .read {
            // A newer "up to here" covers the older one, for the same number of theirs (`value`: the server's conversation).
            try db.execute(sql: "DELETE FROM outbox WHERE thread = ? AND kind = ? AND value IS ?", arguments: [thread, kind.rawValue, value])
        }
        try db.execute(sql: "INSERT INTO outbox(thread, kind, target, value) VALUES (?, ?, ?, ?)",
                       arguments: [thread, kind.rawValue, target, value])
    }

    static func nextEntry(thread: String, _ db: Database) throws -> OutboxEntry? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM outbox WHERE thread = ? ORDER BY seq LIMIT 1", arguments: [thread]),
              let kind = OutboxEntry.Kind(rawValue: row["kind"]) else { return nil }
        return OutboxEntry(seq: row["seq"], thread: row["thread"], kind: kind, target: row["target"], value: row["value"])
    }

    static func remove(_ entry: OutboxEntry, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM outbox WHERE seq = ?", arguments: [entry.seq])
    }

    static func waitingThreads(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT DISTINCT thread FROM outbox")
    }

    // MARK: People (profiles, and who is on Bubble)

    /// `replaceName`: the server told us the whole profile, so no name means no name.
    static func savePerson(_ number: PhoneNumber, name: String? = nil, onBubble: Bool? = nil, replaceName: Bool = false,
                           _ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO person(number, name, onBubble) VALUES (?, ?, ?)
            ON CONFLICT(number) DO UPDATE SET name = COALESCE(excluded.name, name), onBubble = COALESCE(excluded.onBubble, onBubble)
            """, arguments: [number.e164, name, onBubble])
        if replaceName {
            try db.execute(sql: "UPDATE person SET name = ? WHERE number = ?", arguments: [name, number.e164])
        }
    }

    static func onBubble(_ number: PhoneNumber, _ db: Database) throws -> Bool? {
        try Bool.fetchOne(db, sql: "SELECT onBubble FROM person WHERE number = ?", arguments: [number.e164])
    }

    static func personName(_ number: PhoneNumber, _ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT name FROM person WHERE number = ?", arguments: [number.e164])
    }

    // MARK: Call log

    static func save(_ entry: CallLogEntry, _ db: Database) throws {
        let json = try JSONEncoder().encode(entry)
        try db.execute(sql: "INSERT OR REPLACE INTO call(id, date, json) VALUES (?, ?, ?)",
                       arguments: [entry.id, entry.date.timeIntervalSince1970, json])
    }

    static func calls(_ db: Database) throws -> [CallLogEntry] {
        try Data.fetchAll(db, sql: "SELECT json FROM call ORDER BY date DESC LIMIT 500")
            .map { try JSONDecoder().decode(CallLogEntry.self, from: $0) }
    }

    public func callLog() -> AsyncStream<[CallLogEntry]> {
        observe { db in
            // Whoever has another number now is called back there.
            let people = try Self.people(db)
            return try Self.calls(db).map { entry in
                var entry = entry
                entry.number = people.reach(entry.number, at: entry.date)
                return entry
            }
        }
    }

    public func record(_ entry: CallLogEntry) throws {
        try write { db in try Self.save(entry, db) }
    }

    /// At the start of the app no call goes on: what still says so ended with the app. How many did.
    @discardableResult
    public func closeCalls() throws -> Int {
        try write { db in
            let open = try Self.calls(db).filter { $0.isOpen == true }
            for var entry in open {
                entry.isOpen = nil
                try Self.save(entry, db)
            }
            return open.count
        }
    }

    public func deleteCall(_ id: String) throws {
        try write { db in try db.execute(sql: "DELETE FROM call WHERE id = ?", arguments: [id]) }
    }
}
