import Foundation

// Screen logic with no UI in it, so it can be tested.

public struct TranscriptRow: Identifiable, Hashable, Sendable {
    public var message: Message
    /// A centred time line goes above this message.
    public var showsTime: Bool
    public var startsRun: Bool
    /// The last bubble of a run gets the tail.
    public var endsRun: Bool
    public var id: String { message.id }
}

public enum Transcript {
    static let timeGap: TimeInterval = 15 * 60
    static let runGap: TimeInterval = 60

    public static func rows(_ messages: [Message], calendar: Calendar = .current) -> [TranscriptRow] {
        let timed = messages.indices.map { index -> Bool in
            guard index > 0 else { return true }
            let previous = messages[index - 1].date, date = messages[index].date
            return date.timeIntervalSince(previous) > timeGap || !calendar.isDate(date, inSameDayAs: previous)
        }
        func joined(_ a: Int, _ b: Int) -> Bool {
            !timed[b] && !messages[a].isSystem && !messages[b].isSystem
                && messages[a].from == messages[b].from
                && messages[b].date.timeIntervalSince(messages[a].date) <= runGap
        }
        return messages.indices.map { index in
            TranscriptRow(
                message: messages[index],
                showsTime: timed[index],
                startsRun: index == 0 || !joined(index - 1, index),
                endsRun: index == messages.count - 1 || !joined(index, index + 1))
        }
    }

    /// The id of the message that carries the Delivered / Read line: my newest one.
    public static func statusMessageID(_ messages: [Message]) -> String? {
        messages.last { $0.isMine && !$0.unsent && !$0.isSystem }?.id
    }
}

public extension String {
    /// One to three emoji and nothing else: shown large, without a bubble.
    var isEmojiOnly: Bool {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 3 else { return false }
        return trimmed.allSatisfy { character in
            guard let first = character.unicodeScalars.first, first.properties.isEmoji else { return false }
            // Digits, # and * are "emoji" too until a variation selector says so.
            return first.properties.isEmojiPresentation || character.unicodeScalars.count > 1
        }
    }
}

public struct ContactSection: Identifiable, Hashable, Sendable {
    public var letter: String
    public var contacts: [Contact]
    public var id: String { letter }
}

public extension Array where Element == Contact {
    /// A–Z by family name (given name when there is none); everything else under "#".
    func sections() -> [ContactSection] {
        func key(_ contact: Contact) -> String {
            contact.familyName.isEmpty ? contact.name : contact.familyName + " " + contact.givenName
        }
        let grouped = Dictionary(grouping: self) { contact -> String in
            guard let first = key(contact).folding(options: .diacriticInsensitive, locale: nil).first, first.isLetter else { return "#" }
            return String(first).uppercased()
        }
        return grouped
            .map { letter, contacts in
                ContactSection(letter: letter, contacts: contacts.sorted {
                    key($0).localizedCaseInsensitiveCompare(key($1)) == .orderedAscending
                })
            }
            .sorted { ($0.letter == "#" ? "~" : $0.letter) < ($1.letter == "#" ? "~" : $1.letter) }
    }

    func matching(_ query: String) -> [Contact] {
        let query = query.trimmingCharacters(in: .whitespaces)
        if query.isEmpty { return self }
        let digits = query.filter(\.isNumber)
        return filter { contact in
            contact.name.localizedCaseInsensitiveContains(query)
                || (digits.count >= 3 && contact.numbers.contains { ($0.number?.e164 ?? $0.raw).filter(\.isNumber).contains(digits) })
        }
    }

    func first(with number: PhoneNumber) -> Contact? {
        first { contact in contact.numbers.contains { $0.number == number } }
    }

    /// The contact the keypad shows while digits are typed.
    func dialMatch(_ typed: String) -> Contact? {
        let digits = typed.filter(\.isNumber)
        guard digits.count >= 3 else { return nil }
        return first { contact in
            contact.numbers.contains { ($0.number?.e164 ?? $0.raw).filter(\.isNumber).contains(digits) }
        }
    }

    /// Name for a number: the contact's, else the formatted number.
    func displayName(_ number: PhoneNumber) -> String {
        first(with: number)?.name ?? Numbers.display(number)
    }

    func title(of thread: ChatThread) -> String {
        if let name = thread.groupName, !name.isEmpty { return name }
        if thread.members.count == 1 { return displayName(thread.members[0]) }
        return thread.members
            .map { first(with: $0)?.givenName ?? Numbers.display($0) }
            .joined(separator: ", ")
    }
}

/// One row in the call list: calls in a row with the same person, of the same kind.
public struct CallRun: Identifiable, Hashable, Sendable {
    /// Newest first, never empty.
    public var entries: [CallLogEntry]
    public var latest: CallLogEntry { entries[0] }
    public var id: String { latest.id }
}

public extension Array where Element == CallLogEntry {
    /// The number I called last, whether anybody answered or not. Newest first is how the log comes.
    var lastCalled: PhoneNumber? { first { $0.direction == .outgoing }?.number }

    func runs() -> [CallRun] {
        reduce(into: []) { runs, entry in
            if let last = runs.last?.latest, last.number == entry.number, last.video == entry.video,
               last.missed == entry.missed, last.direction == entry.direction {
                runs[runs.count - 1].entries.append(entry)
            } else {
                runs.append(CallRun(entries: [entry]))
            }
        }
    }
}

/// An error is shown once: the same message is not repeated while it is on screen or just after.
public struct ErrorGate: Sendable {
    public private(set) var current: String?
    private var lastShown: [String: Date] = [:]
    private let quiet: TimeInterval

    public init(quiet: TimeInterval = 30) { self.quiet = quiet }

    public mutating func report(_ message: String, now: Date = .now) {
        if message == current { return }
        if let last = lastShown[message], now.timeIntervalSince(last) < quiet { return }
        current = message
        lastShown[message] = now
    }

    public mutating func dismiss(now: Date = .now) {
        if let current { lastShown[current] = now }
        current = nil
    }
}
