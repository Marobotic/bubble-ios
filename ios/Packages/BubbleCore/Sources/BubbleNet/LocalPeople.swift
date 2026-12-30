import BubbleCore
import Foundation
import GRDB

/// One person with several numbers (contract §5.7).
///
/// `place` says which conversation a number leads to; without a row it is `ChatThread.directID`. When somebody goes on from another
/// number, that one leads to the same conversation. When a number changes hands, the conversation stays with the person, and the number
/// leads to a new one with an id nobody has used: an open screen, a draft or a notification can not end up with the next owner.
extension LocalStore {
    static func people(_ db: Database) throws -> SamePerson {
        let changes = try Row.fetchAll(db, sql: "SELECT * FROM link").compactMap { row -> SamePerson.Change? in
            guard let was = PhoneNumber(e164: row["was"]), let now = PhoneNumber(e164: row["next"]) else { return nil }
            return SamePerson.Change(was: was, now: now, date: Date(timeIntervalSince1970: row["date"]))
        }
        let ends = try Row.fetchAll(db, sql: "SELECT * FROM gone").compactMap { row -> SamePerson.End? in
            guard let number = PhoneNumber(e164: row["number"]) else { return nil }
            let stays: String? = row["stays"]
            return SamePerson.End(number: number, date: Date(timeIntervalSince1970: row["date"]), stays: stays.flatMap { PhoneNumber(e164: $0) })
        }
        return SamePerson(changes: changes, ends: ends)
    }

    public func people() -> SamePerson { (try? read { db in try Self.people(db) }) ?? SamePerson() }

    // MARK: Which conversation

    static func place(of number: PhoneNumber, mine: PhoneNumber, _ db: Database) throws -> String {
        try String.fetchOne(db, sql: "SELECT thread FROM place WHERE number = ?", arguments: [number.e164]) ?? ChatThread.directID(mine, number)
    }

    private static func setPlace(of number: PhoneNumber, _ thread: String, _ db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO place(number, thread) VALUES (?, ?)", arguments: [number.e164, thread])
    }

    /// The other one in `d:<a>,<b>`.
    static func other(in conversation: String, mine: PhoneNumber) -> PhoneNumber? {
        guard conversation.hasPrefix("d:") else { return nil }
        return conversation.dropFirst(2).split(separator: ",").compactMap { PhoneNumber(e164: String($0)) }.first { $0 != mine }
    }

    /// Where something in this conversation of the server belongs here.
    static func place(ofConversation conversation: String, mine: PhoneNumber, _ db: Database) throws -> String {
        guard let other = other(in: conversation, mine: mine) else { return conversation }
        return try place(of: other, mine: mine, db)
    }

    /// What the server calls a conversation of ours: with the number they have now.
    static func conversation(of thread: ChatThread, mine: PhoneNumber) -> String {
        guard !thread.isGroup, let other = thread.members.first else { return thread.id }
        return ChatThread.directID(mine, other)
    }

    // MARK: A number changes

    private static func say(_ text: String, in thread: String, _ date: Date, _ db: Database) throws {
        // The id makes a replayed event write the same line again, not a second one.
        let id = "\(thread)/number/\(Int64((date.timeIntervalSince1970 * 1000).rounded()))"
        try save(Message(id: id, threadID: thread, date: date, text: text, status: .read, isSystem: true), db)
    }

    private static func hasMessages(_ thread: String, _ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM message WHERE thread = ? LIMIT 1", arguments: [thread]) ?? false
    }

    /// Whoever wrote from `was` writes from `now`: one conversation, with a line that says so.
    static func change(_ was: PhoneNumber, to now: PhoneNumber, in conversation: String?, _ date: Date, mine: PhoneNumber,
                       name: (PhoneNumber) -> String, _ db: Database) throws {
        // One of them has left its owner since: this says nothing about whoever has it now.
        if try Bool.fetchOne(db, sql: "SELECT 1 FROM gone WHERE number IN (?, ?) AND date >= ?",
                             arguments: [was.e164, now.e164, date.timeIntervalSince1970]) != nil { return }
        // Heard before, or a newer one like it.
        if try Bool.fetchOne(db, sql: "SELECT 1 FROM link WHERE was = ? AND next = ? AND date >= ?",
                             arguments: [was.e164, now.e164, date.timeIntervalSince1970]) != nil { return }
        let quiet = try isBlocked(was, db) || isBlocked(now, db)
        try db.execute(sql: "INSERT OR REPLACE INTO link(was, next, date) VALUES (?, ?, ?)",
                       arguments: [was.e164, now.e164, date.timeIntervalSince1970])
        let people = try Self.people(db)
        let newest = people.newest(now)
        let numbers = [was, now] + people.numbers(of: now).subtracting([was, now])
        let places = try numbers.map { try place(of: $0, mine: mine, db) }
        // A screen can be open with an id; the ones with an ending are younger.
        let there = try places.filter { try thread($0, db) != nil }
        let home = there.first { !$0.contains("#") } ?? there.first ?? places[0]
        for (number, place) in zip(numbers, places) {
            if place != home { try merge(place, into: home, db) }
            try setPlace(of: number, home, db)
        }
        try change(thread: home, db) { $0.members = [newest] }
        try savePerson(now, onBubble: true, db)
        if let conversation, var group = try thread(conversation, db), group.isGroup, group.members.contains(was) {
            // In the group it happened in, the new number has the place of the old one.
            group.members = group.members.filter { $0 != now }.map { $0 == was ? now : $0 }
            try save(group, db)
            if !quiet { try say("\(name(was)) now writes from \(Numbers.display(now))", in: group.id, date, db) }
        }
        if !quiet, try hasMessages(home, db) { try say("Now writing from \(Numbers.display(now))", in: home, date, db) }
    }

    /// They had written from both before anybody said that they are one.
    private static func merge(_ from: String, into home: String, _ db: Database) throws {
        guard let old = try thread(from, db) else { return }
        for var message in try messages(in: from, db) {
            message.conversation = message.conversation ?? from
            message.threadID = home
            try save(message, db)
        }
        try db.execute(sql: "UPDATE message SET thread = ? WHERE thread = ?", arguments: [home, from])
        try db.execute(sql: "UPDATE outbox SET thread = ? WHERE thread = ?", arguments: [home, from])
        try change(thread: home, db) {
            $0.unread += old.unread
            $0.pinned = $0.pinned || old.pinned
            $0.muted = $0.muted || old.muted
        }
        try db.execute(sql: "DELETE FROM thread WHERE id = ?", arguments: [from])
    }

    /// The number has left its owner. What was said stays with the person, under a number they still have; without one it can only be
    /// read. Whoever has the number next is a stranger. Returns the number that stays.
    static func end(_ number: PhoneNumber, _ date: Date, mine: PhoneNumber, _ db: Database) throws -> PhoneNumber? {
        let people = try Self.people(db)
        // The same event again: what follows from it outside of the database may not have happened yet.
        if let known = people.ends.first(where: { $0.number == number }), known.date >= date { return known.stays }
        let others = people.numbers(of: number).subtracting([number])
        let blocked = try isBlocked(number, db)
        let home = try place(of: number, mine: mine, db)
        try db.execute(sql: "DELETE FROM link WHERE was = ? OR next = ?", arguments: [number.e164, number.e164])
        var stays: PhoneNumber? = people.newest(number)
        if stays == number {
            // The newest is the one that is gone: back to what they had before it.
            let before = people.changes.filter { $0.now == number }.max { $0.date < $1.date }?.was ?? others.first
            stays = try before.map { try Self.people(db).newest($0) }
        }
        try db.execute(sql: "INSERT OR REPLACE INTO gone(number, date, stays) VALUES (?, ?, ?)",
                       arguments: [number.e164, date.timeIntervalSince1970, stays?.e164])
        let next = "\(ChatThread.directID(mine, number))#\(Int64((date.timeIntervalSince1970 * 1000).rounded()))"
        try setPlace(of: number, next, db)
        try takeOut(number, from: home, to: next, since: date, mine: mine, db)
        try db.execute(sql: "DELETE FROM person WHERE number = ?", arguments: [number.e164])
        if blocked {
            // Still the same person.
            for other in others { try db.execute(sql: "INSERT OR IGNORE INTO block(number, state) VALUES (?, 'add')", arguments: [other.e164]) }
        }

        let gone = ChatThread.directID(mine, number)
        for var message in try messages(in: home, db) where message.isMine && [.sending, .failed].contains(message.status) {
            // What has not gone out goes to the number that stays, or nowhere.
            if (message.conversation ?? gone) == gone { message.conversation = nil }
            if stays == nil { message.status = .failed }
            try save(message, db)
        }
        let shown = Numbers.display(number)
        if let stays {
            try rename(number, to: stays, until: date, db)
            try change(thread: home, db) { $0.members = [stays] }
        } else {
            try db.execute(sql: "DELETE FROM outbox WHERE thread = ?", arguments: [home])
            try change(thread: home, db) {
                $0.members = []
                $0.left = true
                $0.unread = 0
                $0.groupName = "\(shown) until \(date.formatted(.dateTime.day().month(.abbreviated).year().locale(Locale(identifier: "en_GB"))))"
            }
        }
        if try hasMessages(home, db) { try say("\(shown) is not their number any more", in: home, date, db) }
        return stays
    }

    /// Told late, after an app that took no notice when it happened: what came since is between me and the next owner already.
    private static func takeOut(_ number: PhoneNumber, from home: String, to next: String, since date: Date, mine: PhoneNumber,
                                _ db: Database) throws {
        let own = ChatThread.directID(mine, number)
        let all = try messages(in: home, db)
        let later = all.filter { message in
            // What still waits has a time of this phone, and was written before we heard.
            !message.isSystem && message.date > date && (message.conversation ?? home) == own
                && !(message.isMine && [.sending, .failed].contains(message.status))
        }
        guard !later.isEmpty, let old = try thread(home, db) else { return }
        let ids = Set(later.map(\.id))
        let unread = all.filter { !$0.isMine && !$0.isSystem }.suffix(old.unread).filter { ids.contains($0.id) }.count
        try sayNewOwner(of: number, in: next, db)
        try save(ChatThread(id: next, members: [number], lastActivity: date, unread: unread), db)
        for var message in later {
            message.conversation = own
            message.threadID = next
            try save(message, db)
            try db.execute(sql: "UPDATE message SET thread = ? WHERE id = ?", arguments: [next, message.id])
            try db.execute(sql: "UPDATE outbox SET thread = ? WHERE target = ?", arguments: [next, message.id])
        }
        // Nothing of the last owner was left here.
        if all.allSatisfy({ $0.isSystem || ids.contains($0.id) }) { return try deleteThread(home, db) }
        try change(thread: home, db) { $0.unread -= unread }
    }

    /// Nothing the last owner has said may look like the next one's.
    private static func rename(_ old: PhoneNumber, to new: PhoneNumber, until date: Date, _ db: Database) throws {
        for json in try Data.fetchAll(db, sql: "SELECT json FROM message WHERE date <= ? AND instr(CAST(json AS TEXT), ?)",
                                      arguments: [date.timeIntervalSince1970, String(old.e164.dropFirst())]) {
            var message = try JSONDecoder().decode(Message.self, from: json)
            if message.from == old { message.from = new }
            for index in message.reactions.indices where message.reactions[index].from == old { message.reactions[index].from = new }
            try save(message, db)
        }
    }

    /// The first thing in the conversation with whoever has a number now.
    static func sayNewOwner(of number: PhoneNumber, in thread: String, _ db: Database) throws {
        guard let since = thread.split(separator: "#").dropFirst().first.flatMap({ Int64($0) }) else { return }
        try say("\(Numbers.display(number)) may belong to somebody else now", in: thread, Date(milliseconds: since), db)
    }

    /// Our own number was away. The server forgot what it had told us, and would not say any more when one of these changes hands: they
    /// are separate again until it does.
    static func forgetLinks(mine: PhoneNumber, _ db: Database) throws {
        let people = try Self.people(db)
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        for number in Set(people.changes.flatMap { [$0.was, $0.now] }) where people.newest(number) != number {
            try setPlace(of: number, "\(ChatThread.directID(mine, number))#\(now)", db)
        }
        try db.execute(sql: "DELETE FROM link")
    }
}
