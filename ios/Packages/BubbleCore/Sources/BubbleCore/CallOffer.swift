import Foundation

/// The Phone and Contacts apps may offer a Bubble call on this contact's card.
public struct CallOffer: Hashable, Codable, Sendable {
    /// As it is in the address book. Which number is really called is decided at the tap.
    public var number: PhoneNumber
    /// The address book's own id. No name and no picture: the system has those.
    public var contactID: String

    public init(number: PhoneNumber, contactID: String) {
        self.number = number
        self.contactID = contactID
    }
}

public extension Array where Element == Contact {
    /// For everybody who can be called over Bubble. Not for a number that has left its owner: the card still says the old name, and somebody
    /// else would answer.
    func callOffers(onBubble: Set<PhoneNumber>, blocked: Set<PhoneNumber>, people: SamePerson = SamePerson()) -> Set<CallOffer> {
        var offers: Set<CallOffer> = []
        for contact in self {
            for case let number? in contact.numbers.map(\.number) {
                let known = [number, people.newest(number)]
                guard known.contains(where: onBubble.contains), !known.contains(where: blocked.contains),
                      !people.ends.contains(where: { $0.number == number }) else { continue }
                offers.insert(CallOffer(number: number, contactID: contact.id))
            }
        }
        return offers
    }
}
