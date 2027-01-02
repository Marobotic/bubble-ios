import BubbleCore
import Foundation
import GRDB

extension LocalStore {
    /// `block.state`: on = the server knows; add, remove = it has to be told.
    /// Whoever is blocked is blocked with all their numbers.
    static func isBlocked(_ number: PhoneNumber, _ db: Database) throws -> Bool {
        try people(db).numbers(of: number).contains {
            try Bool.fetchOne(db, sql: "SELECT 1 FROM block WHERE number = ? AND state != 'remove'", arguments: [$0.e164]) ?? false
        }
    }

    public func isBlocked(_ number: PhoneNumber) -> Bool {
        (try? read { db in try Self.isBlocked(number, db) }) ?? false
    }

    static func numbers(_ states: [String], _ db: Database) throws -> [PhoneNumber] {
        try states.flatMap { try String.fetchAll(db, sql: "SELECT number FROM block WHERE state = ?", arguments: [$0]) }
            .compactMap { PhoneNumber(e164: $0) }
    }

    static func kept(_ db: Database) throws -> [Kept] {
        try Data.fetchAll(db, sql: "SELECT json FROM kept ORDER BY date DESC, rowid DESC").map { try JSONDecoder().decode(Kept.self, from: $0) }
    }

    /// True when it comes from somebody blocked: it is kept now, and must go nowhere else.
    static func stop(_ item: Kept, _ db: Database) throws -> Bool {
        guard let from = item.from, try isBlocked(from, db) else { return false }
        // Events can arrive twice, also once before and once after the block.
        if try message(item.id, db) == nil {
            try db.execute(sql: "INSERT OR IGNORE INTO kept(id, number, date, json) VALUES (?, ?, ?, ?)",
                           arguments: [item.id, from.e164, item.date.timeIntervalSince1970, JSONEncoder().encode(item)])
        }
        return true
    }

    /// No longer blocked: what was stopped goes where it would have gone. Nothing of it is new or unread.
    static func release(_ number: PhoneNumber, mine: PhoneNumber, _ db: Database) throws {
        // What the last owner of a number sent is not the next one's: it stays where it is.
        let gone = try people(db).ends.first { $0.number == number }?.date ?? .distantPast
        for item in try kept(db).reversed() where item.from == number && item.date > gone {
            switch item {
            case .call(let call):
                try save(call, db)
            case .message(var message):
                message.status = .delivered
                try save(home(of: message, mine: mine, db), db)
                try save(message, db)
            }
        }
        try db.execute(sql: "DELETE FROM kept WHERE number = ? AND date > ?", arguments: [number.e164, gone.timeIntervalSince1970])
        for json in try Data.fetchAll(db, sql: "SELECT json FROM thread") {
            var thread = try JSONDecoder().decode(ChatThread.self, from: json)
            guard thread.hiddenBy == number else { continue }
            thread.hiddenBy = nil
            try save(thread, db)
        }
    }
}

/// The blocked numbers of this phone, the same list on the server, and what was stopped.
public final class LocalBlocks: BlockList, @unchecked Sendable {
    private let store: LocalStore
    private let transport: any BubbleTransport
    private let files: FileStore
    private let me: @Sendable () -> PhoneNumber?
    private let keepDays: @Sendable () -> Int
    /// false in tests, which call `sync()` themselves.
    private let autoSync: Bool
    private let syncing = OneAtATime()

    /// `keepDays` 0 = for ever.
    public init(store: LocalStore, transport: any BubbleTransport, files: FileStore, me: @escaping @Sendable () -> PhoneNumber?,
                keepDays: @escaping @Sendable () -> Int, autoSync: Bool = true) {
        self.store = store
        self.transport = transport
        self.files = files
        self.me = me
        self.keepDays = keepDays
        self.autoSync = autoSync
    }

    public func blocked() -> AsyncStream<Set<PhoneNumber>> {
        store.observe { db in
            let people = try LocalStore.people(db)
            return try LocalStore.numbers(["on", "add"], db).reduce(into: []) { $0.formUnion(people.numbers(of: $1)) }
        }
    }

    public func kept() -> AsyncStream<[Kept]> { store.observe { db in try LocalStore.kept(db) } }

    public func block(_ numbers: [PhoneNumber]) async throws {
        try store.write { db in try block(numbers, db) }
        kick()
    }

    private func block(_ numbers: [PhoneNumber], _ db: Database) throws {
        guard let mine = me() else { throw BubbleError.signedOut }
        for number in numbers where number != mine {
            try db.execute(sql: """
                INSERT INTO block(number, state) VALUES (?, 'add')
                ON CONFLICT(number) DO UPDATE SET state = 'add' WHERE state = 'remove'
                """, arguments: [number.e164])
            // Nothing of them calls for attention any more.
            try LocalStore.change(thread: LocalStore.place(of: number, mine: mine, db), db) { $0.unread = 0 }
        }
    }

    public func unblock(_ numbers: [PhoneNumber]) async throws {
        guard let mine = me() else { throw BubbleError.signedOut }
        try store.write { db in
            let people = try LocalStore.people(db)
            for number in Set(numbers.flatMap { people.numbers(of: $0) }) {
                try db.execute(sql: "UPDATE block SET state = 'remove' WHERE number = ?", arguments: [number.e164])
                try LocalStore.release(number, mine: mine, db)
            }
        }
        kick()
    }

    public func report(_ report: SpamReport) async throws {
        try store.write { db in
            try block([report.number], db)
            try db.execute(sql: "INSERT OR REPLACE INTO report(number, call, text) VALUES (?, ?, ?)",
                           arguments: [report.number.e164, report.call, report.text])
        }
        kick()
    }

    public func delete(_ kept: [Kept]) async throws {
        try store.write { db in
            for item in kept { try db.execute(sql: "DELETE FROM kept WHERE id = ?", arguments: [item.id]) }
        }
        for case .message(let message) in kept {
            for file in message.attachments.compactMap(files.existing) { try? FileManager.default.removeItem(at: file) }
        }
    }

    public func clean() async {
        let days = keepDays()
        guard days > 0, let all = try? store.read({ db in try LocalStore.kept(db) }) else { return }
        let limit = Date.now.addingTimeInterval(-Double(days) * 86_400)
        try? await delete(all.filter { $0.date < limit })
    }

    // MARK: The server

    private func kick() {
        guard autoSync else { return }
        Task { await sync() }
    }

    /// After every change and on every connection. A failure is nobody's concern: this phone stops them by itself, and the next
    /// connection tries again.
    public func sync() async {
        await clean()
        await syncing.run("blocks") { [self] in
            do {
                try await exchange()
                try await sendReports()
            } catch {}
        }
    }

    /// Our changes go there, the whole list comes back: another phone with this number may have changed it too.
    private func exchange() async throws {
        let (add, remove) = try store.read { db in
            // The server takes 2000 at a time; the rest goes with the next connection.
            (Array(try LocalStore.numbers(["add"], db).prefix(2000)), Array(try LocalStore.numbers(["remove"], db).prefix(2000)))
        }
        let theirs = Set(try await transport.changeBlocks(add: add, remove: remove))
        guard let mine = me() else { return }
        try store.write { db in
            // Only what has not been changed again meanwhile.
            for number in add { try db.execute(sql: "UPDATE block SET state = 'on' WHERE number = ? AND state = 'add'", arguments: [number.e164]) }
            for number in remove { try db.execute(sql: "DELETE FROM block WHERE number = ? AND state = 'remove'", arguments: [number.e164]) }
            for number in theirs { try db.execute(sql: "INSERT OR IGNORE INTO block(number, state) VALUES (?, 'on')", arguments: [number.e164]) }
            for number in try LocalStore.numbers(["on"], db) where !theirs.contains(number) {
                try db.execute(sql: "DELETE FROM block WHERE number = ?", arguments: [number.e164])
                try LocalStore.release(number, mine: mine, db)
            }
        }
    }

    private func sendReports() async throws {
        let waiting: [SpamReport] = try store.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM report").compactMap { row in
                PhoneNumber(e164: row["number"]).map { SpamReport(number: $0, call: row["call"], text: row["text"]) }
            }
        }
        for report in waiting {
            do {
                try await transport.reportSpam(report)
            } catch let error as BubbleError where error.isTransient || [BubbleError.signedOut, .slowDown, .notChecked].contains(error) {
                // `notChecked`: the server takes reports only from phones it has checked, and may do that later.
                throw error
            } catch {
                // Refused for good.
            }
            try store.write { db in try db.execute(sql: "DELETE FROM report WHERE number = ?", arguments: [report.number.e164]) }
        }
    }
}
