import BubbleCore
import Foundation
import Network

/// The server (CONTRACT.md): registration, REST, and the one socket.
public final class BubbleClient: BubbleTransport, @unchecked Sendable {
    private struct Handlers {
        var event: (@Sendable (TransportEvent) async throws -> Void)?
        var signal: (@Sendable (Frame) -> Void)?
        var ready: (@Sendable () async -> Void)?
        var blocksChanged: (@Sendable () async -> Void)?
        var bridge: (@Sendable (Frame) -> Void)?
    }

    private struct Wanted {
        var foreground = false
        var call = false
        var waking = false
        /// A linked browser is connected, or was a moment ago: it reaches this phone only over our socket.
        var browser = false
    }

    private struct PushTokens {
        var apns: String?
        var voip: String?
        var sandbox = false
        var sent = false
        var sending = false
    }

    /// What shows that this is our app on a real iPhone, for one `/verify/start`.
    private struct Claim: Sendable {
        var challenge: String
        var attestation: [String: String]
        var until: Date

        func lasts(_ seconds: TimeInterval) -> Bool { until.timeIntervalSinceNow > seconds }
    }

    private let api: API
    private let store: LocalStore
    private let files: FileStore
    private let tokens: any TokenStore
    private let defaults: UserDefaults
    private let deviceName: String
    private let proof: (any DeviceProof)?
    private let notices: Live<[DeviceNotice]>
    private let state: Live<Registration>
    private let account: Live<PhoneNumber?>
    private let handlers = Live(Handlers())
    private let browsers = Live<[LinkedBrowser]>([])
    /// Runs out some time after the last browser went.
    private let leaving = Live<Task<Void, Never>?>(nil)
    private let browserGrace: Duration
    private let wanted = Live(Wanted())
    private let push = Live(PushTokens())
    private let prepared = Live<Claim?>(nil)
    private let preparing = Live<Task<Date?, Never>?>(nil)
    private let monitor = NWPathMonitor()
    private let lastPath = Live<String?>(nil)
    private let path = Live(NetworkState())
    /// This server is from before `/me/links`. Asked again when the app starts anew.
    private let knowsNoLinks = Live(false)
    private var socket: SocketClient!

    /// My number, once verified.
    public var number: PhoneNumber? { account.value }

    public init(baseURL: URL, store: LocalStore, files: FileStore, tokens: any TokenStore, defaults: UserDefaults,
                deviceName: String, proof: (any DeviceProof)? = nil, session: URLSession = .shared,
                browserGrace: Duration = .seconds(30 * 60),
                makeSocket: (@Sendable (URLRequest) -> any SocketConnection)? = nil) {
        let api = API(base: baseURL, session: session)
        self.api = api
        self.store = store
        self.files = files
        self.tokens = tokens
        self.defaults = defaults
        self.deviceName = deviceName
        self.proof = proof
        self.browserGrace = browserGrace
        notices = Live(defaults.data(forKey: "bubble.notices")
            .flatMap { try? JSONDecoder().decode([DeviceNotice].self, from: $0) } ?? [])
        let saved = tokens.token == nil ? nil : defaults.string(forKey: "bubble.number").flatMap { PhoneNumber(e164: $0) }
        account = Live(saved)
        let waiting = defaults.bool(forKey: "bubble.waiting")
        state = Live(saved.map {
            waiting ? .waiting($0)
                : .registered(Profile(number: $0, name: defaults.string(forKey: "bubble.name") ?? "",
                                      photo: defaults.data(forKey: "bubble.photo"),
                                      confirmed: defaults.bool(forKey: "bubble.confirmed")))
        } ?? .signedOut)
        if let saved { Numbers.setHomeRegion(Numbers.region(of: saved)) }

        let open = makeSocket ?? { request in URLSessionSocket(session: session, request: request) }
        socket = SocketClient(
            connect: { [tokens] in
                guard let token = tokens.token else { return nil }
                var request = URLRequest(url: api.socketURL)
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                return open(request)
            },
            onFrame: { [weak self] frame in try await self?.received(frame) },
            onReady: { [weak self] in
                // If a browser is there, `link.webs` comes right after this; if none is, nothing says so.
                self?.browsersAre([])
                Task { await self?.ready() }
            },
            onSignedOut: { [weak self] reason in
                if reason == "claim_refused" { self?.add(DeviceNotice(kind: .refused)) }
                self?.signedOut(wipe: false)
            })

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied else { return }
            self.path.update {
                $0 = NetworkState(kind: path.usesInterfaceType(.wifi) ? .wifi : path.usesInterfaceType(.cellular) ? .cellular : .other,
                                  isExpensive: path.isExpensive, isConstrained: path.isConstrained)
            }
            let now = path.availableInterfaces.map(\.name).joined(separator: ",")
            let changed = self.lastPath.update { last -> Bool in
                defer { last = now }
                return last != nil && last != now
            }
            if changed { Task { await self.socket.kick() } }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    // MARK: Staying connected

    private func refreshSocket() async {
        let want = wanted.value
        if number != nil && (want.foreground || want.call || want.waking || want.browser) {
            await socket.start()
        } else {
            await socket.stop()
            // Without a socket nobody hears us; the server says who is there after the next `ready`.
            leaving.update { task in
                task?.cancel()
                task = nil
                wanted.update { $0.browser = false }
                browsers.update { $0 = [] }
            }
        }
    }

    /// Whether a browser needs this phone: then the app must go on running in the background too, no push could wake it in time.
    public func browserNeedsPhone() -> AsyncStream<Bool> { wanted.stream { $0.browser } }

    /// A page that is loaded again, or a computer that sleeps for a while, must still find the phone afterwards: so the last one is not gone at once.
    private func browsersAre(_ now: [LinkedBrowser]) {
        leaving.update { task in
            browsers.update { $0 = now }
            if !now.isEmpty {
                task?.cancel()
                task = nil
                wanted.update { $0.browser = true }
            } else if task == nil, wanted.value.browser {
                task = Task { [weak self, browserGrace] in
                    try? await Task.sleep(for: browserGrace)
                    await self?.browsersLeft()
                }
            }
        }
    }

    private func browsersLeft() async {
        let over = leaving.update { task -> Bool in
            // Cancelled under this same lock: one came back in time.
            guard !Task.isCancelled else { return false }
            task = nil
            wanted.update { $0.browser = false }
            return true
        }
        if over { await refreshSocket() }
    }

    public func setForeground(_ foreground: Bool) async {
        wanted.update { $0.foreground = foreground }
        await refreshSocket()
        // A socket that sat through a suspension may be dead without knowing it.
        if foreground { await socket.freshen() }
    }

    /// The socket stays while a call is up, whatever the app is doing.
    public func setCallActive(_ active: Bool) async {
        wanted.update { $0.call = active }
        await refreshSocket()
        if active { await socket.hurry() }
    }

    /// For a background push or a notification action: connect, take what is waiting, send what is queued.
    @discardableResult
    public func wake() async -> Bool {
        wanted.update { $0.waking = true }
        await refreshSocket()
        await socket.hurry()
        let ready = await socket.waitUntilReady(timeout: .seconds(20))
        if ready, case .registered = state.value {
            await fetchLinksIfNeeded()
            await handlers.value.ready?()
        }
        wanted.update { $0.waking = false }
        await refreshSocket()
        return ready
    }

    public func waitUntilConnected() async -> Bool { await socket.waitUntilReady(timeout: .seconds(10)) }

    private func ready() async {
        // A call in progress repeats what may have been lost while the socket was away.
        handlers.value.signal?(Frame("ready"))
        await registerPush()
        // While another phone holds the number the server answers nothing else.
        if case .waiting = state.value { return }
        await fetchGroupsIfNeeded()
        await handlers.value.ready?()
    }

    private func received(_ frame: Frame) async throws {
        let current = handlers.value
        switch frame.t {
        case "ev" where frame.ev?.k == "device":
            deviceEvent(frame.ev!)
        case "ev":
            // Without somewhere to store it, it must not be acknowledged.
            guard let handler = current.event, let me = number else { throw BubbleError.unavailable }
            var given = frame.ev
            if given?.k == "blocked" {
                // The server says that I have blocked them. If this phone does not know, another one did it, or I have changed my mind.
                if let from = given?.from.flatMap({ PhoneNumber(e164: $0) }), !store.isBlocked(from) { await current.blocksChanged?() }
                given = given?.ev?.event
            }
            if let event = given?.transportEvent(me: me) { try await handler(event) }
            // A ringing phone stops on this too.
            if given?.k == "call.missed", let id = given?.callId {
                current.signal?(Frame("call.missed") { $0.callId = id })
            }
        case "typing":
            guard let conv = frame.conv, let from = frame.from.flatMap({ PhoneNumber(e164: $0) }) else { return }
            try? await current.event?(.typing(threadID: conv, from: from, on: frame.on ?? false))
        case "link.webs":
            browsersAre(frame.devices ?? [])
        case "bridge.req":
            // Not awaited: answering may take as long as a download, and the socket must go on reading.
            current.bridge?(frame)
        default:
            if frame.t.hasPrefix("call.") { current.signal?(frame) }
        }
    }

    public func setEventHandler(_ handler: @escaping @Sendable (TransportEvent) async throws -> Void) {
        handlers.update { $0.event = handler }
    }

    public func setReadyHandler(_ handler: @escaping @Sendable () async -> Void) {
        handlers.update { $0.ready = handler }
    }

    /// Something came from somebody blocked whom this phone does not know as blocked.
    public func setBlocksHandler(_ handler: @escaping @Sendable () async -> Void) {
        handlers.update { $0.blocksChanged = handler }
    }

    // MARK: Bubble Web (contract §5.7)

    /// An iPhone shares no SMS and no phone calls: iOS gives no app either.
    private static let webCapabilities = ["sms": false, "cellularCalls": false, "bubbleCalls": true, "dualSim": false]

    /// Where `bridge.req` goes. The answer is sent with `signal`.
    public func setBridgeHandler(_ handler: @escaping @Sendable (Frame) -> Void) {
        handlers.update { $0.bridge = handler }
    }

    public func onlineBrowsers() -> AsyncStream<[LinkedBrowser]> { browsers.stream() }

    public func linkBrowser(_ code: LinkCode) async throws -> LinkedBrowser {
        var body: [String: Any?] = ["capabilities": Self.webCapabilities]
        switch code {
        case .qr(let linkID, let secret):
            body["linkId"] = linkID
            body["code"] = secret
        case .manual(let typed):
            body["manualCode"] = typed
        }
        return try await authorized(LinkAnswer.self, "POST", "link/approve", json: body).device
    }

    public func linkedBrowsers() async throws -> [LinkedBrowser] {
        try await authorized(LinkedAnswer.self, "GET", "link/devices").devices
    }

    public func unlinkBrowser(_ id: String) async throws {
        _ = try await authorized(Empty.self, "DELETE", "link/devices/\(id)")
    }

    // MARK: Call signalling (contract §5.4)

    public var network: NetworkState { path.value }

    public func setSignalHandler(_ handler: @escaping @Sendable (Frame) -> Void) {
        handlers.update { $0.signal = handler }
    }

    public func signal(_ frame: Frame) async throws { try await socket.send(frame) }

    /// A call frame whose `err` matters (`call.invite`).
    public func request(_ frame: Frame) async throws -> Frame { try await socket.request(frame) }

    public func iceServers() async throws -> IceServers {
        try await authorized(IceServers.self, "GET", "turn")
    }

    // MARK: Registration

    public func registration() -> AsyncStream<Registration> { state.stream() }

    /// An iPhone can only be found by its call: no app may read its number.
    public func enablingCountries() async throws -> [String] {
        let answer = try await api.call(MethodsAnswer.self, api.request("GET", "verify/methods", token: nil))
        guard answer.methods.contains("detect") else { throw BubbleError.cannotEnable(.detection) }
        if let problem = answer.problems?.ios { throw BubbleError(code: problem.code, message: problem.message) }
        let countries = (answer.gateways ?? [answer.gateway].compactMap(\.self)).compactMap { gateway in
            gateway.country ?? PhoneNumber(e164: gateway.number).flatMap(Numbers.region)
        }
        guard !countries.isEmpty else { throw BubbleError.cannotEnable(.gateway) }
        return countries
    }

    /// Long enough for Apple to be done with the next one before this one runs out.
    public static let renewal: TimeInterval = 50

    public func prepareDetection() async -> Date? {
        if let ready = prepared.value, ready.lasts(Self.renewal) { return ready.until }
        // One at a time. Whoever asked may go away meanwhile (the screen went off): it is finished all the same.
        let task = preparing.update { current -> Task<Date?, Never> in
            if let current { return current }
            let task = Task {
                let claim = await self.claim()
                if let claim { self.prepared.update { $0 = claim } }
                self.preparing.update { $0 = nil }
                return claim?.until
            }
            current = task
            return task
        }
        return await task.value
    }

    /// The prepared one, for one use.
    private func takeClaim() async throws -> Claim? {
        if prepared.value?.lasts(5) != true { _ = await prepareDetection() }
        // Given up while Apple was busy: then it is there for the next try.
        try Task.checkCancellation()
        return prepared.update { ready in
            defer { ready = nil }
            return ready?.lasts(0) == true ? ready : nil
        }
    }

    public func startDetection(in country: String?) async throws -> Detection {
        try await giveUpOldSignIn()
        let claim = try await takeClaim()
        let answer: DetectAnswer
        do {
            answer = try await detect(claim: claim, country: country)
        } catch BubbleError.notChecked where claim != nil {
            // The server does not know our key (any more): show it a new one, once.
            await proof?.forget()
            answer = try await detect(claim: await self.claim(), country: country)
        } catch BubbleError.badNumber {
            // We never send a number: this server does not know a claim without one (App Attest) yet.
            answer = try await detect(claim: nil, country: country)
        }
        guard let gateway = PhoneNumber(e164: answer.gateway.number) else { throw BubbleError.unavailable }
        return Detection(id: answer.verifyId, gateway: gateway, expiresIn: TimeInterval(answer.expiresIn))
    }

    /// Bubble was deleted and installed again. The Keychain kept the old sign-in, and on the server that device would hold the
    /// number against this one.
    private func giveUpOldSignIn() async throws {
        guard number == nil, let old = tokens.token else { return }
        do {
            _ = try await api.call(Empty.self, api.request("DELETE", "me/device", token: old))
        } catch BubbleError.signedOut {
            // Gone already.
        }
        tokens.set(nil)
    }

    private var device: [String: String] {
        ["id": tokens.deviceID, "platform": "ios", "name": String(deviceName.prefix(100))]
    }

    private func detect(claim: Claim?, country: String?) async throws -> DetectAnswer {
        var body: [String: Any?] = ["platform": "ios", "method": "detect", "canProve": false, "device": device]
        if let country { body["country"] = country }
        if let claim { body["claim"] = ["challenge": claim.challenge, "attestation": claim.attestation] as [String: Any] }
        let answer = try await api.call(DetectAnswer.self, api.request("POST", "verify/start", token: nil, json: body))
        // The server has the key from here on, whatever becomes of the call.
        if let key = claim?.attestation["keyId"] { await proof?.accepted(key) }
        return answer
    }

    /// Without it the server decides whether that is good enough.
    private func claim() async -> Claim? {
        let asked = Date.now
        let ask = try? api.request("POST", "verify/challenge", token: nil, json: ["device": ["id": tokens.deviceID]])
        guard let proof, let ask, let answer = try? await api.call(ChallengeAnswer.self, ask) else { return nil }
        let text = ["bubble-claim", answer.challenge, tokens.deviceID, "", "call"].joined(separator: "\n")
        guard let attestation = await proof.make(for: text) else { return nil }
        return Claim(challenge: answer.challenge, attestation: attestation, until: asked.addingTimeInterval(TimeInterval(answer.expiresIn)))
    }

    public func finishDetection(_ detection: Detection) async throws {
        // The server keeps its answer for a minute, for a phone that lost the connection during the call.
        let deadline = Date.now.addingTimeInterval(detection.expiresIn + 60)
        var request = try api.request("GET", "verify/wait", token: nil, query: ["verifyId": detection.id])
        // It is held for up to 25 s.
        request.timeoutInterval = 40
        while true {
            try Task.checkCancellation()
            let asked = Date.now
            do {
                let answer = try await api.call(WaitAnswer.self, request)
                if let token = answer.token, let number = answer.number.flatMap({ PhoneNumber(e164: $0) }) {
                    return try await signIn(number, token: token, confirmed: answer.state == "proven", waiting: answer.waiting == true)
                }
            } catch let error as BubbleError where error.isTransient && asked < deadline {
                // The phone call may take the data connection away for a moment. And iOS may have put the app to sleep behind it:
                // however long that was, the server is asked once more.
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    #if TEST_BUILD
    /// Not in the store's app. A server for development (`VERIFY_SMS=dev`, `OTP_PROVIDER=dev`) hands its code to whoever asks, so this
    /// says nothing about whose number it is. Every other server refuses.
    /// - Parameter evenIfTaken: shut out the phone that has this number on that server.
    public func signInForTesting(_ number: PhoneNumber, evenIfTaken: Bool = false) async throws {
        try await giveUpOldSignIn()
        let started = try await api.call(TestCodeAnswer.self, api.request("POST", "verify/start", token: nil,
                                                                          json: ["number": number.e164, "platform": "ios"]))
        guard let code = started.devCode else { throw BubbleError.server("This server does not hand out test codes.") }
        let answer = try await api.call(TestSignInAnswer.self, api.request("POST", "verify/check", token: nil,
                                                                           json: ["verifyId": started.verifyId, "code": code, "device": device]))
        if let other = answer.otherDevices.first, !evenIfTaken {
            // A code counts more than what a phone says about itself: the other one is out from this moment, until we let go.
            _ = try await api.call(Empty.self, api.request("DELETE", "me/device", token: answer.token))
            throw BubbleError.server("\(Numbers.display(number)) is already used by \(other.name) on this server, and would stop working there. Take another number.")
        }
        try await signIn(number, token: answer.token, confirmed: true, waiting: false)
    }
    #endif

    // MARK: Diagnostics

    public var server: URL { api.base }
    public var hasPushToken: Bool { push.value.apns != nil }
    public var hasVoIPToken: Bool { push.value.voip != nil }
    public var isConnected: Bool { get async { await socket.isReady } }

    /// Whether the server answers at all, asked now.
    public func health() async -> String {
        do {
            let answer = try await api.call(HealthAnswer.self, api.request("GET", "health", token: nil))
            return "Yes, version \(answer.version ?? "?"), attestation \(answer.attestation == false ? "off" : "on")"
        } catch {
            return "No"
        }
    }

    private func signIn(_ number: PhoneNumber, token: String, confirmed: Bool, waiting: Bool) async throws {
        try store.setOwner(number)
        tokens.set(token)
        defaults.set(number.e164, forKey: "bubble.number")
        defaults.set(waiting, forKey: "bubble.waiting")
        defaults.set(confirmed, forKey: "bubble.confirmed")
        account.update { $0 = number }
        Numbers.setHomeRegion(Numbers.region(of: number))
        push.update { $0.sent = false }
        if waiting {
            state.update { $0 = .waiting(number) }
        } else {
            await arrive(number)
        }
        await refreshSocket()
        // Not only with the socket: the phone call may still be in front of the app, and then there is none.
        await registerPush()
    }

    /// The number is this phone's. Name, picture and groups are nice to have: a failure must not undo the sign-in.
    private func arrive(_ number: PhoneNumber) async {
        defaults.set(false, forKey: "bubble.waiting")
        var profile = Profile(number: number, confirmed: defaults.bool(forKey: "bubble.confirmed"))
        if let me = try? await authorized(ProfileAnswer.self, "GET", "me") {
            profile.name = me.name ?? ""
            if let avatar = me.avatar, let request = try? attachmentRequest(id: avatar),
               let download = try? await URLSession.shared.data(for: request),
               (download.1 as? HTTPURLResponse)?.statusCode == 200 {
                profile.photo = download.0
            }
        }
        // Turned off, or refused, while this was on its way.
        guard self.number == number else { return }
        defaults.set(false, forKey: "bubble.groupsFetched")
        defaults.set(false, forKey: "bubble.linksFetched")
        remember(profile)
        await fetchGroupsIfNeeded()
    }

    // MARK: Other devices of my number

    public func deviceNotices() -> AsyncStream<[DeviceNotice]> { notices.stream() }

    private func add(_ notice: DeviceNotice) {
        change { list in
            list.removeAll { $0.id == notice.id }
            list = Array((list + [notice]).suffix(10))
        }
    }

    private func change(_ change: (inout [DeviceNotice]) -> Void) {
        let list = notices.update { list in
            change(&list)
            return list
        }
        defaults.set(try? JSONEncoder().encode(list), forKey: "bubble.notices")
    }

    public func dismissNotice(_ id: String) { change { $0.removeAll { $0.id == id } } }

    private func deviceEvent(_ event: WireEvent) {
        let name = event.name.flatMap { $0.isEmpty ? nil : $0 } ?? "another phone"
        switch event.change {
        case "claim":
            if let id = event.claimId { add(DeviceNotice(id: id, kind: .claim, name: name)) }
        case "moved" where event.id == tokens.deviceID, "proven" where event.id == tokens.deviceID:
            guard let number else { return }
            if event.change == "proven" { defaults.set(true, forKey: "bubble.confirmed") }
            // Not here: the socket waits for this to return.
            Task {
                await self.arrive(number)
                await self.handlers.value.ready?()
            }
        case "added", "renewed":
            if event.id != tokens.deviceID {
                add(DeviceNotice(id: "\(event.id ?? "")/\(event.ts ?? 0)", kind: .enabled, name: name))
            }
        default:
            break
        }
    }

    public func answerClaim(_ id: String, allow: Bool) async throws {
        var body: [String: Any?] = ["allow": allow]
        // A copied token must not be able to give the number away.
        if let signed = await proof?.sign(["bubble-answer", id, allow ? "true" : "false"].joined(separator: "\n")) {
            body["attestation"] = signed
        }
        _ = try await authorized(Empty.self, "POST", "me/claims/\(id)", json: body)
        dismissNotice(id)
    }

    /// What this number was told about those of others, and an app from before §5.7 took no notice of. Asked once after signing in, and
    /// before anything waiting goes out: what was written to the last owner of a number must not reach the next one.
    private func fetchLinksIfNeeded() async {
        guard !defaults.bool(forKey: "bubble.linksFetched"), !knowsNoLinks.value, let me = number, let handler = handlers.value.event else { return }
        do {
            let events = try await authorized(LinksAnswer.self, "GET", "me/links").events
            guard number == me else { return }
            try await handler(.links(events.filter { ["number.changed", "number.unlinked"].contains($0.k) }.compactMap { $0.transportEvent(me: me) }))
            // Who is in the groups now.
            if !events.isEmpty { defaults.set(false, forKey: "bubble.groupsFetched") }
            defaults.set(true, forKey: "bubble.linksFetched")
        } catch BubbleError.server {
            knowsNoLinks.update { $0 = true }
        } catch {
            // Tried again on the next connection.
        }
    }

    /// A new or reinstalled phone asks for its groups until it has them once (§4).
    func fetchGroupsIfNeeded() async {
        await fetchLinksIfNeeded()
        guard !defaults.bool(forKey: "bubble.groupsFetched"), let me = number, let handler = handlers.value.event else { return }
        do {
            for group in try await groups() {
                try await handler(.group(group, change: "sync", by: me, date: .now))
            }
            defaults.set(true, forKey: "bubble.groupsFetched")
        } catch {
            // Tried again on the next connection.
        }
    }

    private func remember(_ profile: Profile) {
        defaults.set(profile.name, forKey: "bubble.name")
        defaults.set(profile.photo, forKey: "bubble.photo")
        state.update { $0 = .registered(profile) }
    }

    public func turnOff() async throws {
        do {
            _ = try await authorized(Empty.self, "DELETE", "me/device")
        } catch BubbleError.signedOut {
            // Already gone on the server.
        }
        signedOut(wipe: true)
        await refreshSocket()
    }

    /// A dead token keeps the history (the same number may sign in again); turning off removes it.
    private func signedOut(wipe: Bool) {
        tokens.set(nil)
        // Questions about a number that is no longer here are settled; "your other phone said no" is still news.
        change { $0.removeAll { $0.kind != .refused } }
        for key in ["bubble.number", "bubble.name", "bubble.photo", "bubble.groupsFetched", "bubble.linksFetched", "bubble.waiting", "bubble.confirmed"] {
            defaults.removeObject(forKey: key)
        }
        account.update { $0 = nil }
        browsers.update { $0 = [] }
        state.update { $0 = .signedOut }
        if wipe {
            try? store.wipe()
            files.wipe()
        }
        Task { await self.refreshSocket() }
    }

    private func authorized<T: Decodable>(_ type: T.Type, _ method: String, _ path: String,
                                          json: [String: Any?]? = nil) async throws -> T {
        guard let token = tokens.token else { throw BubbleError.signedOut }
        let request = try api.request(method, path, token: token, json: json)
        do {
            return try await api.call(type, request)
        } catch BubbleError.signedOut {
            // Only if nobody signed in again while this was on its way.
            if tokens.token == token { signedOut(wipe: false) }
            throw BubbleError.signedOut
        } catch BubbleError.refused {
            if tokens.token == token {
                add(DeviceNotice(kind: .refused))
                signedOut(wipe: false)
            }
            throw BubbleError.refused
        }
    }

    // MARK: Profile, contacts, push

    public func updateProfile(name: String, photo: Data?) async throws {
        guard case .registered(var profile) = state.value else { throw BubbleError.signedOut }
        var body: [String: Any?] = ["name": name]
        if photo != profile.photo {
            if let photo {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
                try photo.write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }
                let uploaded = try await upload(file, mime: "image/jpeg", name: nil, progress: { _ in })
                body.updateValue(uploaded.id, forKey: "avatar")
            } else {
                body.updateValue(nil, forKey: "avatar")
            }
        }
        _ = try await authorized(ProfileAnswer.self, "PUT", "me", json: body)
        profile.name = name
        profile.photo = photo
        remember(profile)
    }

    public func lookup(_ numbers: [PhoneNumber]) async throws -> [BubbleUser] {
        let all = Array(Set(numbers))
        var found: [BubbleUser] = []
        do {
            for start in stride(from: 0, to: all.count, by: 2000) {
                let chunk = Array(all[start..<min(start + 2000, all.count)])
                let answer = try await authorized(LookupAnswer.self, "POST", "contacts/lookup",
                                                  json: ["numbers": chunk.map(\.e164)])
                let users = answer.registered.compactMap { user in
                    PhoneNumber(e164: user.number).map { BubbleUser(number: $0, name: user.name) }
                }
                let registered = Set(users.map(\.number))
                try store.write { db in
                    for number in chunk {
                        try LocalStore.savePerson(number, name: users.first { $0.number == number }?.name,
                                                  onBubble: registered.contains(number),
                                                  replaceName: registered.contains(number), db)
                    }
                }
                found += users
            }
            return found
        } catch let error as BubbleError where error.isTransient {
            // Offline: what was learned before, if it covers the question.
            let cached: [BubbleUser] = try store.read { db in
                var known: [BubbleUser] = []
                for number in all {
                    guard let on = try LocalStore.onBubble(number, db) else { throw error }
                    if on { known.append(BubbleUser(number: number, name: try LocalStore.personName(number, db))) }
                }
                return known
            }
            return cached
        }
    }

    public func setPushTokens(apns: String? = nil, voip: String? = nil, sandbox: Bool) async {
        push.update { tokens in
            if let apns, apns != tokens.apns { tokens.apns = apns; tokens.sent = false }
            if let voip, voip != tokens.voip { tokens.voip = voip; tokens.sent = false }
            tokens.sandbox = sandbox
        }
        await registerPush()
    }

    /// The two tokens come at almost the same moment, and the server keeps what it hears last: so one request at a time, until it has both.
    private func registerPush() async {
        while number != nil, let account = tokens.token, let current = push.update({ push -> PushTokens? in
            guard !push.sending, !push.sent, push.apns != nil || push.voip != nil else { return nil }
            push.sending = true
            return push
        }) {
            let body: [String: Any?] = ["kind": "apns", "token": current.apns, "voipToken": current.voip, "sandbox": current.sandbox]
            let done = (try? await authorized(Empty.self, "POST", "me/push", json: body)) != nil
            push.update {
                $0.sending = false
                if done, $0.apns == current.apns, $0.voip == current.voip, tokens.token == account { $0.sent = true }
            }
            // Failing is fine: tried again on the next connection.
            if !done { return }
        }
    }

    // MARK: Messages

    public func send(_ message: OutgoingMessage, conversation: String) async throws -> Accepted {
        let answer = try await socket.request(Frame("msg.send") {
            $0.id = message.id
            $0.conv = conversation
            $0.text = message.text.isEmpty ? nil : message.text
            $0.attachments = message.attachments.isEmpty ? nil : message.attachments.map { WireAttachment($0) }
            $0.replyTo = message.replyTo
        })
        return Accepted(date: answer.ts.map { Date(milliseconds: $0) } ?? .now, conversation: answer.conv)
    }

    public func edit(_ messageID: String, conversation: String, text: String) async throws {
        _ = try await socket.request(Frame("msg.edit") { $0.id = messageID; $0.conv = conversation; $0.text = text })
    }

    public func unsend(_ messageID: String, conversation: String) async throws {
        _ = try await socket.request(Frame("msg.unsend") { $0.id = messageID; $0.conv = conversation })
    }

    public func react(_ emoji: String?, to messageID: String, conversation: String) async throws {
        _ = try await socket.request(Frame("react") { $0.msg = messageID; $0.conv = conversation; $0.emoji = emoji })
    }

    public func receipt(_ kind: ReceiptKind, conversation: String, upTo messageID: String) async throws {
        _ = try await socket.request(Frame("receipt") { $0.conv = conversation; $0.kind = kind.rawValue; $0.upTo = messageID })
    }

    public func typing(_ on: Bool, conversation: String) async {
        try? await socket.send(Frame("typing") { $0.conv = conversation; $0.on = on })
    }

    // MARK: Blocks and spam

    public func changeBlocks(add: [PhoneNumber], remove: [PhoneNumber]) async throws -> [PhoneNumber] {
        try await authorized(NumbersAnswer.self, "POST", "me/blocks", json: ["add": add.map(\.e164), "remove": remove.map(\.e164)])
            .numbers.compactMap { PhoneNumber(e164: $0) }
    }

    public func reportSpam(_ report: SpamReport) async throws {
        var body: [String: Any?] = ["number": report.number.e164, "kind": report.call ? "call" : "text", "spam": true]
        if let text = report.text { body["text"] = text }
        _ = try await authorized(Empty.self, "POST", "spam/report", json: body)
    }

    // MARK: Groups

    private func thread(_ answer: GroupAnswer) throws -> ChatThread {
        guard let me = number else { throw BubbleError.signedOut }
        return groupThread(conv: answer.conv, name: answer.name, members: answer.members, ts: answer.ts, me: me)
    }

    public func groups() async throws -> [ChatThread] {
        try await authorized(GroupsAnswer.self, "GET", "groups").groups.map { try thread($0) }
    }

    public func createGroup(id: String, name: String?, members: [PhoneNumber]) async throws -> ChatThread {
        var body: [String: Any?] = ["id": id, "members": members.map(\.e164)]
        if let name { body["name"] = name }
        return try thread(try await authorized(GroupAnswer.self, "POST", "groups", json: body))
    }

    public func updateGroup(_ conversation: String, name: String?, add: [PhoneNumber], remove: [PhoneNumber]) async throws -> ChatThread {
        // An omitted name stays as it is; an empty one removes it.
        var body: [String: Any?] = [:]
        if let name { body["name"] = name }
        if !add.isEmpty { body["add"] = add.map(\.e164) }
        if !remove.isEmpty { body["remove"] = remove.map(\.e164) }
        let id = String(conversation.dropFirst(2))
        return try thread(try await authorized(GroupAnswer.self, "PATCH", "groups/\(id)", json: body))
    }

    // MARK: Attachments

    public func upload(_ file: URL, mime: String, name: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> Attachment {
        guard let token = tokens.token else { throw BubbleError.signedOut }
        var request = try api.request("POST", "attachments", token: token)
        request.setValue(mime, forHTTPHeaderField: "Content-Type")
        if let encoded = name?.prefix(120).addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            request.setValue(encoded, forHTTPHeaderField: "X-Name")
        }
        request.timeoutInterval = 120
        let data: Data, response: URLResponse
        do {
            (data, response) = try await api.session.upload(for: request, fromFile: file, delegate: UploadProgress(progress))
        } catch {
            throw BubbleError.offline
        }
        do {
            let answer = try api.answer(UploadAnswer.self, data, response)
            return Attachment(id: answer.id, mime: answer.mime, size: answer.size, name: name)
        } catch BubbleError.signedOut {
            if tokens.token == token { signedOut(wipe: false) }
            throw BubbleError.signedOut
        }
    }

    public func attachmentRequest(id: String) throws -> URLRequest {
        guard let token = tokens.token else { throw BubbleError.signedOut }
        return try api.request("GET", "attachments/\(id)", token: token)
    }
}

private final class UploadProgress: NSObject, URLSessionTaskDelegate {
    private let report: @Sendable (Double) -> Void

    init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        report(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}
