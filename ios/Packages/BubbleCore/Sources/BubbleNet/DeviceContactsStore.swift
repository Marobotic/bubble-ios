import BubbleCore
import Contacts
import Foundation

/// The phone's address book. It stays on the phone; only normalised numbers are looked up.
public final class DeviceContactsStore: ContactsStore, @unchecked Sendable {
    private static var keys: [CNKeyDescriptor] {
        [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey,
         CNContactPhoneNumbersKey, CNContactThumbnailImageDataKey] as [CNKeyDescriptor]
    }

    private let store = CNContactStore()
    private let state = Live<[Contact]>([])
    private var observer: (any NSObjectProtocol)?

    public init() {
        observer = NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: nil) { [weak self] _ in
            Task { await self?.refresh() }
        }
        Task { await refresh() }
    }

    public var current: [Contact] { state.value }

    public func contacts() -> AsyncStream<[Contact]> { state.stream() }

    public func refresh() async {
        // Never ask from here: onboarding does the asking.
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status != .notDetermined, status != .denied, status != .restricted else { return }
        let contacts = await Task.detached { [store] in Self.read(store) }.value
        state.update { $0 = contacts }
    }

    private static func read(_ store: CNContactStore) -> [Contact] {
        var result: [Contact] = []
        let request = CNContactFetchRequest(keysToFetch: keys)
        let region = Numbers.deviceRegion
        try? store.enumerateContacts(with: request) { card, _ in
            let numbers = card.phoneNumbers.map { entry in
                Contact.LabeledNumber(
                    label: entry.label.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? "phone",
                    raw: entry.value.stringValue, region: region)
            }
            let person = !card.givenName.isEmpty || !card.familyName.isEmpty
            result.append(Contact(id: card.identifier, givenName: person ? card.givenName : card.organizationName,
                                  familyName: card.familyName, numbers: numbers, photo: card.thumbnailImageData))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func save(_ contact: Contact) async throws {
        let request = CNSaveRequest()
        let existing = try? store.unifiedContact(withIdentifier: contact.id, keysToFetch: Self.keys)
        let card = existing?.mutableCopy() as? CNMutableContact ?? CNMutableContact()
        card.givenName = contact.givenName
        card.familyName = contact.familyName
        card.phoneNumbers = contact.numbers.map {
            CNLabeledValue(label: $0.label, value: CNPhoneNumber(stringValue: $0.raw))
        }
        if existing == nil { request.add(card, toContainerWithIdentifier: nil) } else { request.update(card) }
        try store.execute(request)
        await refresh()
    }
}
