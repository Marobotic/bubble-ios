import Foundation

/// Which numbers are one person, as far as this phone was told (contract §5.7).
public struct SamePerson: Equatable, Sendable {
    /// Whoever wrote from `was` writes from `now`.
    public struct Change: Equatable, Sendable {
        public var was: PhoneNumber
        public var now: PhoneNumber
        public var date: Date

        public init(was: PhoneNumber, now: PhoneNumber, date: Date) {
            self.was = was
            self.now = now
            self.date = date
        }
    }

    /// The number has left its owner: from `date` on it is somebody else's.
    public struct End: Equatable, Sendable {
        public var number: PhoneNumber
        public var date: Date
        /// The newest number the person still has.
        public var stays: PhoneNumber?

        public init(number: PhoneNumber, date: Date, stays: PhoneNumber?) {
            self.number = number
            self.date = date
            self.stays = stays
        }
    }

    public var changes: [Change]
    public var ends: [End]

    public init(changes: [Change] = [], ends: [End] = []) {
        self.changes = changes
        self.ends = ends
    }

    /// All that this person is known by, `one` among them.
    public func numbers(of one: PhoneNumber) -> Set<PhoneNumber> {
        var found: Set = [one]
        while let next = changes.first(where: { found.contains($0.was) != found.contains($0.now) }) {
            found.formUnion([next.was, next.now])
        }
        return found
    }

    /// Where answers and calls go, as our server sends them.
    public func newest(_ one: PhoneNumber) -> PhoneNumber {
        guard !changes.isEmpty else { return one }
        let all = numbers(of: one)
        return changes.filter { all.contains($0.was) }.max { $0.date < $1.date }?.now ?? one
    }

    /// Whom to call back for something of `date`.
    public func reach(_ number: PhoneNumber, at date: Date) -> PhoneNumber {
        if let end = ends.first(where: { $0.number == number }), date <= end.date { return newest(end.stays ?? number) }
        return newest(number)
    }
}

public extension Contact {
    /// Somebody who writes from another number now is found by that one too, and it comes first. The address book itself stays as it
    /// is, so that a number that changes hands takes no name with it.
    func with(_ people: SamePerson) -> Contact {
        var lent: [LabeledNumber] = []
        for entry in numbers {
            guard let old = entry.number, case let new = people.newest(old),
                  !(numbers + lent).contains(where: { $0.number == new }) else { continue }
            var number = LabeledNumber(label: entry.label, raw: new.e164)
            number.isLent = true
            lent.append(number)
        }
        var contact = self
        contact.numbers = lent + numbers
        return contact
    }
}
