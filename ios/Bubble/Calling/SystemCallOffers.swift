import BubbleCore
import BubbleNet
import CoreSpotlight
import Intents
import UniformTypeIdentifiers

/// Bubble under the call and video buttons of a contact card, in the Phone and Contacts apps. iOS learns whom an app can call from the
/// calls it donates, and looks for that only at outgoing ones. Everything stays on this iPhone; names and pictures are not even told to iOS,
/// which has the contact.
///
/// Apple means donations for what the user has done. Those of `update` are for people who can be called and have not been yet: without them
/// the card would only show Bubble after the first call from inside the app.
@MainActor
final class SystemCallOffers {
    private static let key = "bubble.callOffers"
    private let defaults: UserDefaults
    /// What iOS has been told, over the starts of the app.
    private var told: Set<CallOffer>
    /// One after the other: a deletion must not overtake what it deletes.
    private var work: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        told = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Set<CallOffer>.self, from: $0) } ?? []
    }

    /// `wanted` is everybody who may be offered now.
    func update(_ wanted: Set<CallOffer>) {
        then { offers in
            for offer in offers.told.subtracting(wanted) {
                do { try await INInteraction.delete(with: Self.group(offer)) } catch { return offers.note(error) }
                offers.told.remove(offer)
                offers.keep()
            }
            for offer in wanted.subtracting(offers.told) {
                do {
                    for video in [false, true] {
                        try await Self.interaction(offer, video: video, direction: .outgoing, id: video ? "video" : "audio").donate()
                    }
                } catch { return offers.note(error) }
                offers.told.insert(offer)
                offers.keep()
            }
        }
    }

    /// A call that really was. `offer` goes away with the rest of it.
    func called(_ offer: CallOffer, video: Bool, incoming: Bool, id: String) {
        then { offers in
            do {
                try await Self.interaction(offer, video: video, direction: incoming ? .incoming : .outgoing, id: id).donate()
            } catch { offers.note(error) }
        }
    }

    /// Bubble is off on this iPhone.
    func clear() {
        then { offers in
            do { try await INInteraction.deleteAll() } catch { return offers.note(error) }
            offers.told = []
            offers.keep()
        }
    }

    private func then(_ next: @escaping @MainActor (SystemCallOffers) async -> Void) {
        let before = work
        work = Task {
            await before?.value
            await next(self)
        }
    }

    private func keep() { defaults.set(try? JSONEncoder().encode(told), forKey: Self.key) }

    /// Tried again with the next change. The error says nothing about whom it was for.
    private func note(_ error: any Error) {
        let error = error as NSError
        Problems.shared.note("Bubble in the Phone app: \(error.domain) \(error.code)")
    }

    private static func group(_ offer: CallOffer) -> String { "call/\(offer.number.e164)/\(offer.contactID)" }

    private static func interaction(_ offer: CallOffer, video: Bool, direction: INInteractionDirection, id: String) -> INInteraction {
        let person = INPerson(personHandle: INPersonHandle(value: offer.number.e164, type: .phoneNumber), nameComponents: nil, displayName: nil,
                              image: nil, contactIdentifier: offer.contactID, customIdentifier: nil)
        let intent = INStartCallIntent(callRecordFilter: nil, callRecordToCallBack: nil, audioRoute: .unknown, destinationType: .normal,
                                       contacts: [person], callCapability: video ? .videoCall : .audioCall)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = direction
        interaction.groupIdentifier = group(offer)
        interaction.identifier = "\(group(offer))/\(id)"
        return interaction
    }

    #if DEBUG
    /// For the build: does iOS take a donation from this app as it is signed, without the Siri capability? nil = yes.
    /// Donations are kept by Spotlight, which a simulator that just started may not reach yet, so that error alone is tried again. If it stays,
    /// an ordinary entry shows whether it is Spotlight that is missing or only our donation that is refused.
    static func problem() async -> String? {
        let offer = CallOffer(number: SampleData.number(1), contactID: "none")
        func bare(_ contact: String?) -> INPerson {
            INPerson(personHandle: INPersonHandle(value: offer.number.e164, type: .phoneNumber), nameComponents: nil, displayName: "Sample",
                     image: nil, contactIdentifier: contact, customIdentifier: nil)
        }
        func call(_ people: [INPerson]?) -> INInteraction {
            INInteraction(intent: INStartCallIntent(callRecordFilter: nil, callRecordToCallBack: nil, audioRoute: .unknown, destinationType: .normal,
                                                    contacts: people, callCapability: .audioCall), response: nil)
        }
        let message = INSendMessageIntent(recipients: [bare(nil)], outgoingMessageType: .outgoingMessageText, content: "x", speakableGroupName: nil,
                                          conversationIdentifier: "x", serviceName: nil, sender: nil, attachments: nil)
        let kinds: [(String, INInteraction)] = [
            ("ours", interaction(offer, video: false, direction: .outgoing, id: "audio")),
            ("call, no contact id", call([bare(nil)])),
            ("call, nobody", call(nil)),
            ("message", INInteraction(intent: message, response: nil)),
        ]
        for (name, kind) in kinds {
            do { try await kind.donate(); print("offers: \(name): taken") } catch { print("offers: \(name): \(error)") }
        }
        do { try await INInteraction.delete(with: group(offer)); print("offers: delete: taken") } catch { print("offers: delete: \(error)") }
        do {
            let item = CSSearchableItem(uniqueIdentifier: "check", domainIdentifier: nil, attributeSet: CSSearchableItemAttributeSet(contentType: .text))
            try await CSSearchableIndex.default().indexSearchableItems([item]); print("offers: plain: taken")
        } catch { print("offers: plain: \(error)") }
        return nil
    }
    #endif
}

/// What was tapped in the Phone or Contacts app, or asked of Siri.
struct SystemCallRequest {
    var number: PhoneNumber?
    var contactID: String?
    /// nil: iOS does not say.
    var video: Bool?

    /// iOS starts the app with one of these. The last two are those of before iOS 13, which contact cards were made for.
    static let activities = ["INStartCallIntent", "INStartAudioCallIntent", "INStartVideoCallIntent"]

    init?(_ activity: NSUserActivity) {
        let person: INPerson?
        switch activity.interaction?.intent {
        case let intent as INStartCallIntent:
            person = intent.contacts?.first
            video = intent.callCapability == .unknown ? nil : intent.callCapability == .videoCall
        case let intent as INStartAudioCallIntent:
            person = intent.contacts?.first
            video = false
        case let intent as INStartVideoCallIntent:
            person = intent.contacts?.first
            video = true
        default:
            return nil
        }
        number = person?.personHandle?.value.flatMap { PhoneNumber(e164: $0) ?? Numbers.normalize($0) }
        contactID = person?.contactIdentifier
        if number == nil && contactID == nil { return nil }
    }
}
