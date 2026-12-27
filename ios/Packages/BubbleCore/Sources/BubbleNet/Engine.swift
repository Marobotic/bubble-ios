import BubbleCore
import Foundation

/// The real implementations, wired together.
public final class BubbleEngine: Sendable {
    public let store: LocalStore
    public let client: BubbleClient
    public let threads: LocalThreadStore
    public let contacts: DeviceContactsStore
    public let attachments: AttachmentStore
    public let settings: StoredSettings

    public init(baseURL: URL, deviceName: String, defaults: UserDefaults = .standard,
                tokens: any TokenStore = KeychainTokenStore()) throws {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Bubble", isDirectory: true)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Bubble", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let store = try LocalStore(path: support.appendingPathComponent("bubble.sqlite").path)
        let files = FileStore(keep: support.appendingPathComponent("files", isDirectory: true),
                              cache: caches.appendingPathComponent("attachments", isDirectory: true))
        let client = BubbleClient(baseURL: baseURL, store: store, files: files, tokens: tokens,
                                  defaults: defaults, deviceName: deviceName, proof: AppAttest(defaults: defaults))
        let contacts = DeviceContactsStore()
        let threads = LocalThreadStore(
            store: store, transport: client, files: files,
            me: { [weak client] in client?.number },
            name: { number in
                contacts.current.first(with: number)?.name
                    ?? (try? store.read { db in try LocalStore.personName(number, db) })
                    ?? Numbers.display(number)
            })
        client.setEventHandler { [weak threads] event in try threads?.apply(event) }
        client.setReadyHandler { [weak threads] in await threads?.flush() }

        self.store = store
        self.client = client
        self.threads = threads
        self.contacts = contacts
        attachments = AttachmentStore(files: files, transport: client)
        settings = StoredSettings(defaults: defaults)
    }

    /// What to call a number: the contact, else their Bubble name, else the number.
    public func name(of number: PhoneNumber) -> String {
        contacts.current.first(with: number)?.name
            ?? (try? store.read { db in try LocalStore.personName(number, db) })
            ?? Numbers.display(number)
    }

    public func graph(calls: any CallController) -> BubbleGraph {
        BubbleGraph(threads: threads, transport: client, contacts: contacts, calls: calls,
                    settings: settings, attachments: attachments)
    }
}
