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
    public let blocks: LocalBlocks
    private let web: WebBridge

    public init(baseURL: URL, deviceName: String, defaults: UserDefaults = .standard,
                tokens: any TokenStore = KeychainTokenStore.shared) throws {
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
        let name: @Sendable (PhoneNumber) -> String = { number in Self.name(of: number, contacts, store) }
        let threads = LocalThreadStore(
            store: store, transport: client, files: files,
            me: { [weak client] in client?.number },
            name: name)
        client.setEventHandler { [weak threads] event in try threads?.apply(event) }
        let settings = StoredSettings(defaults: defaults)
        let blocks = LocalBlocks(store: store, transport: client, files: files, me: { [weak client] in client?.number },
                                 keepDays: { settings.current.keepBlockedDays ?? 90 })
        threads.onNumberEnded = { number, stays in
            // One tap must not call the next owner.
            Task {
                await settings.update { values in
                    values.favourites = values.favourites?.compactMap { favourite -> Favourite? in
                        favourite.number != number ? favourite : stays.map { Favourite(number: $0, video: favourite.video) }
                    }
                }
            }
        }
        client.setReadyHandler { [weak threads, weak blocks] in
            let blocks = blocks
            async let list: Void? = blocks?.sync()
            await threads?.flush()
            _ = await list
        }
        client.setBlocksHandler { [weak blocks] in await blocks?.sync() }
        let attachments = AttachmentStore(files: files, transport: client)
        // The server forgets files after a while; a large one is not worth the data.
        threads.onKept = { [weak attachments] message in
            guard let attachments else { return }
            for attachment in message.attachments where attachment.size <= 10_000_000 {
                Task { try? await attachments.file(for: attachment) }
            }
        }

        let web = WebBridge(
            threads: threads, contacts: contacts, attachments: attachments, transport: client,
            callLog: { store.callLog() }, settings: { settings.current }, me: { [weak client] in client?.number },
            name: name,
            send: { [weak client] frame in try await client?.signal(frame) })
        client.setBridgeHandler { [weak web] frame in Task { await web?.handle(frame) } }
        let browsers = client.onlineBrowsers()
        Task { await web.watch(browsers) }

        self.web = web
        self.store = store
        self.client = client
        self.threads = threads
        self.contacts = contacts
        self.attachments = attachments
        self.settings = settings
        self.blocks = blocks
    }

    /// What to call a number: the contact, else their Bubble name, else the number.
    public func name(of number: PhoneNumber) -> String {
        Self.name(of: number, contacts, store)
    }

    private static func name(of number: PhoneNumber, _ contacts: DeviceContactsStore, _ store: LocalStore) -> String {
        // The user may know them by a number they had before.
        let numbers = [number] + store.people().numbers(of: number).subtracting([number])
        return numbers.lazy.compactMap { contacts.current.first(with: $0)?.name }.first
            ?? numbers.lazy.compactMap { number in try? store.read { db in try LocalStore.personName(number, db) } }.first
            ?? Numbers.display(number)
    }

    public func graph(calls: any CallController) -> BubbleGraph {
        BubbleGraph(threads: threads, transport: client, contacts: contacts, calls: calls,
                    settings: settings, attachments: attachments, blocks: blocks)
    }
}
