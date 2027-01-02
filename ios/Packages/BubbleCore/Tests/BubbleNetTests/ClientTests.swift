import BubbleCore
import Security
import XCTest
@testable import BubbleNet

private final class Stub: URLProtocol {
    /// path → (status, body)
    static let answers = Live<[String: (Int, String)]>([:])
    static let requests = Live<[String]>([])
    /// path → the bodies that were sent, oldest first
    static let bodies = Live<[String: [String]]>([:])
    /// Answers that count once and go before `answers`.
    static let next = Live<[String: [(Int, String)]]>([:])

    static func reset(_ answers: [String: (Int, String)]) {
        requests.update { $0 = [] }
        bodies.update { $0 = [:] }
        next.update { $0 = [:] }
        self.answers.update { $0 = answers }
    }

    /// URLSession hands the body over as a stream.
    private static func body(of request: URLRequest) -> String {
        guard let stream = request.httpBodyStream else { return String(decoding: request.httpBody ?? Data(), as: UTF8.self) }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return String(decoding: data, as: UTF8.self) }
            data.append(contentsOf: buffer[..<count])
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.requests.update { $0.append("\(request.httpMethod ?? "") \(path)") }
        let sent = Self.body(of: request)
        Self.bodies.update { $0[path, default: []].append(sent) }
        let once = Self.next.update { next -> (Int, String)? in
            guard let first = next[path]?.first else { return nil }
            next[path]?.removeFirst()
            return first
        }
        let (status, body) = once ?? Self.answers.value[path] ?? (404, "{}")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class ClientTests: XCTestCase {
    private func makeClient(_ tokens: MemoryTokenStore,
                            defaults: UserDefaults = UserDefaults(suiteName: UUID().uuidString)!,
                            proof: (any DeviceProof)? = nil,
                            browserGrace: Duration = .seconds(60),
                            socket: (@Sendable (URLRequest) -> any SocketConnection)? = nil) throws -> BubbleClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        let directory = temporaryDirectory()
        return BubbleClient(
            baseURL: URL(string: "http://bubble.test")!,
            store: try LocalStore(path: nil),
            files: FileStore(keep: directory.appendingPathComponent("keep"), cache: directory.appendingPathComponent("cache")),
            tokens: tokens,
            defaults: defaults,
            deviceName: "test",
            proof: proof,
            session: URLSession(configuration: configuration),
            browserGrace: browserGrace,
            makeSocket: socket)
    }

    private static let signedIn = #"{"token":"t1","number":"+14155550100","deviceId":"d","state":"provisional"}"#
    private static let started = #"{"verifyId":"v1","method":"detect","gateway":{"number":"+14155550199"},"hangUpAfter":10,"expiresIn":25}"#
    private let detection = Detection(id: "v1", gateway: zed, expiresIn: 25)

    // MARK: Enabling

    private func enabling(_ methods: String) async throws -> [String] {
        Stub.reset(["/api/v1/verify/methods": (200, methods)])
        return try await makeClient(MemoryTokenStore()).enablingCountries()
    }

    func testTheCountriesWithANumberToCall() async throws {
        let gateway = #""gateway":{"number":"+201000000000"}"#
        let several = try await enabling(#"{"methods":["detect"],\#(gateway),"gateways":[{"country":"DE","number":"+491710000000"},{"country":"EG","number":"+201000000000"}]}"#)
        XCTAssertEqual(several, ["DE", "EG"])
        // An older server has one number, and does not say where.
        let older = try await enabling(#"{"methods":["detect"],\#(gateway)}"#)
        XCTAssertEqual(older, ["EG"])
    }

    func testTheServerHearsTheCountryAndSaysWhyItRefuses() async throws {
        Stub.reset(["/api/v1/verify/start": (200, Self.started)])
        let client = try makeClient(MemoryTokenStore())
        _ = try await client.startDetection(in: "EG")
        _ = try await client.startDetection(in: nil)
        let sent = try XCTUnwrap(Stub.bodies.value["/api/v1/verify/start"]).map {
            (try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["country"] as? String
        }
        XCTAssertEqual(sent, ["EG", nil])
        Stub.reset(["/api/v1/verify/start": (403, #"{"error":{"code":"country_not_served","message":"Bubble is not available in this country yet"}}"#)])
        do {
            _ = try await client.startDetection(in: "DE")
            XCTFail("no number there")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Bubble is not available in this country yet")
        }
    }

    func testTheServerSaysBeforehandWhatIsMissing() async throws {
        let gateway = #""gateway":{"number":"+14155550199"}"#
        let countries = try await enabling(#"{"methods":["detect"],\#(gateway)}"#)
        XCTAssertEqual(countries, ["US"])
        // Not our concern.
        let same = try await enabling(#"{"methods":["detect"],\#(gateway),"problems":{"android":{"code":"try_again","message":"Later"}}}"#)
        XCTAssertEqual(same, ["US"])
        let notSetUp = #""problems":{"ios":{"code":"iphone_check_not_set_up","message":"This server cannot check iPhones yet"}}"#
        for (methods, expected) in [
            (#"{"methods":["detect"]}"#, BubbleError.cannotEnable(.gateway)),
            (#"{"methods":["detect"],\#(gateway),\#(notSetUp)}"#, .cannotEnable(.iPhoneCheck)),
            (#"{"methods":["detect"],\#(notSetUp)}"#, .cannotEnable(.iPhoneCheck)),
            // An older server: only codes, which this app does not know.
            (#"{"methods":["sms"],\#(gateway)}"#, .cannotEnable(.detection)),
            // A newer one.
            (#"{"methods":["detect"],\#(gateway),"problems":{"ios":{"code":"something_new","message":"Not today"}}}"#, .server("Not today"))
        ] {
            do {
                _ = try await enabling(methods)
                XCTFail(methods)
            } catch {
                XCTAssertEqual(error as? BubbleError, expected, methods)
            }
        }
    }

    /// Only the server's own word for it may put the blame on the phone.
    func testAServerThatCannotCheckDoesNotBlameThePhone() async throws {
        for (status, code, message, expected) in [
            (503, "iphone_check_not_set_up", "This server cannot check iPhones yet", BubbleError.cannotEnable(.iPhoneCheck)),
            (503, "gateway_offline", "No gateway", .cannotEnable(.gateway)),
            (403, "app_not_accepted", "This server does not accept this copy of the app", .server("This server does not accept this copy of the app")),
            (403, "device_not_trusted", "Bubble needs an unmodified phone", .server("Bubble needs an unmodified phone"))
        ] {
            Stub.reset([
                "/api/v1/verify/challenge": (200, #"{"challenge":"c1","expiresIn":120}"#),
                "/api/v1/verify/start": (status, #"{"error":{"code":"\#(code)","message":"\#(message)"}}"#)
            ])
            do {
                _ = try await makeClient(MemoryTokenStore(), proof: FakeProof()).startDetection(in: nil)
                XCTFail(code)
            } catch {
                XCTAssertEqual(error as? BubbleError, expected, code)
                XCTAssertEqual(error.localizedDescription.contains("modified"), code == "device_not_trusted", code)
            }
            XCTAssertEqual(Stub.bodies.value["/api/v1/verify/start"]?.count, 1, "asked once: \(code)")
        }
        for missing in BubbleError.Missing.allCases {
            XCTAssertTrue(BubbleError.cannotEnable(missing).localizedDescription.contains("Nothing is wrong with your iPhone"))
        }
    }

    func testDetectionSendsNoNumberAndSignsInWhenTheCallArrives() async throws {
        Stub.reset([
            "/api/v1/verify/challenge": (200, #"{"challenge":"c1","expiresIn":120}"#),
            "/api/v1/verify/start": (200, Self.started),
            "/api/v1/verify/wait": (200, Self.signedIn),
            "/api/v1/me": (200, #"{"number":"+14155550100","name":"Me","state":"provisional","devices":[]}"#),
            "/api/v1/groups": (200, #"{"groups":[]}"#)
        ])
        Stub.next.update { $0["/api/v1/verify/wait"] = [(200, #"{"state":"waiting"}"#)] }
        let tokens = MemoryTokenStore(), proof = FakeProof()
        let client = try makeClient(tokens, proof: proof)
        let started = try await client.startDetection(in: nil)
        XCTAssertEqual(started, detection)

        let sent = try XCTUnwrap(Stub.bodies.value["/api/v1/verify/start"]?.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
        XCTAssertEqual(body["method"] as? String, "detect")
        XCTAssertEqual(body["canProve"] as? Bool, false)
        XCTAssertNil(body["number"])
        let claim = try XCTUnwrap(body["claim"] as? [String: Any])
        XCTAssertNil(claim["number"])
        XCTAssertEqual(claim["challenge"] as? String, "c1")
        XCTAssertEqual(claim["attestation"] as? [String: String], ["kind": "appattest", "keyId": "key1", "attestation": "a"])
        let made = await proof.made
        XCTAssertEqual(made, ["bubble-claim\nc1\n\(tokens.deviceID)\n\ncall"])
        // Whatever becomes of the call.
        let accepted = await proof.isAccepted
        XCTAssertTrue(accepted)

        try await client.finishDetection(started)
        XCTAssertEqual(tokens.token, "t1")
        let registration = await first(client.registration())
        XCTAssertEqual(registration, .registered(Profile(number: me, name: "Me")))
    }

    // MARK: What is ready before the tap

    private func ready(expiresIn: Int = 120) {
        Stub.reset([
            "/api/v1/verify/challenge": (200, #"{"challenge":"c1","expiresIn":\#(expiresIn)}"#),
            "/api/v1/verify/start": (200, Self.started)
        ])
    }

    private var asked: [String] { Stub.requests.value.map { String($0.split(separator: "/").last!) } }

    func testATapThatWasPreparedAsksForNothingMore() async throws {
        ready()
        let proof = FakeProof()
        let client = try makeClient(MemoryTokenStore(), proof: proof)
        let until = await client.prepareDetection()
        XCTAssertEqual(try XCTUnwrap(until).timeIntervalSinceNow, 120, accuracy: 5)
        // Still good: Apple is not asked again.
        let same = await client.prepareDetection()
        XCTAssertEqual(same, until)
        XCTAssertEqual(asked, ["challenge"])
        _ = try await client.startDetection(in: nil)
        XCTAssertEqual(asked, ["challenge", "start"])
    }

    func testItIsDoneAnewBeforeTheChallengeRunsOut() async throws {
        ready(expiresIn: Int(BubbleClient.renewal))
        let client = try makeClient(MemoryTokenStore(), proof: FakeProof())
        _ = await client.prepareDetection()
        _ = await client.prepareDetection()
        XCTAssertEqual(asked, ["challenge", "challenge"])
        // And what has run out is not sent.
        ready(expiresIn: 0)
        _ = await client.prepareDetection()
        _ = try await client.startDetection(in: nil)
        XCTAssertEqual(asked, ["challenge", "challenge", "start"])
        XCTAssertEqual(Stub.bodies.value["/api/v1/verify/start"]?.first?.contains("claim"), false)
    }

    /// A tap while Apple is busy waits for the same answer; given up meanwhile, it calls nobody, and the answer is there for the next one.
    func testATapDuringThePreparationJoinsIt() async throws {
        ready()
        let proof = FakeProof()
        await proof.hold()
        let client = try makeClient(MemoryTokenStore(), proof: proof)
        let preparing = Task { await client.prepareDetection() }
        let first = Task { try await client.startDetection(in: nil) }
        for _ in 0..<300 {
            if await !proof.made.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        first.cancel()
        await proof.answer()
        do {
            _ = try await first.value
            XCTFail("was given up")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        _ = await preparing.value
        XCTAssertEqual(asked, ["challenge"])
        _ = try await client.startDetection(in: nil)
        XCTAssertEqual(asked, ["challenge", "start"])
        let made = await proof.made
        XCTAssertEqual(made.count, 1)
    }

    func testAfterABrokenOffCallTheNextTryOnlySigns() async throws {
        ready()
        let proof = FakeProof()
        let client = try makeClient(MemoryTokenStore(), proof: proof)
        _ = try await client.startDetection(in: nil)
        // The call was cancelled: nobody asks how it went.
        _ = try await client.startDetection(in: nil)
        let made = await proof.made, signed = await proof.signed
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(signed.count, 1)
        let sent = try XCTUnwrap(Stub.bodies.value["/api/v1/verify/start"]?.last)
        XCTAssertTrue(sent.contains(#""assertion":"s""#) && !sent.contains(#""attestation":"a""#), sent)
    }

    // MARK: Push

    /// They come at almost the same moment, and the server keeps the last request it hears.
    func testBothPushTokensArriveTogetherAndTheServerEndsUpWithBoth() async throws {
        Stub.reset(["/api/v1/me/push": (200, #"{"ok":true}"#)])
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(me.e164, forKey: "bubble.number")
        let client = try makeClient(MemoryTokenStore("t"), defaults: defaults)
        async let one: Void = client.setPushTokens(apns: "aa", sandbox: true)
        async let two: Void = client.setPushTokens(voip: "bb", sandbox: true)
        _ = await (one, two)
        let last = try XCTUnwrap(Stub.bodies.value["/api/v1/me/push"]?.last)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
        XCTAssertEqual(body["kind"] as? String, "apns")
        XCTAssertEqual(body["token"] as? String, "aa")
        XCTAssertEqual(body["voipToken"] as? String, "bb")
        XCTAssertEqual(body["sandbox"] as? Bool, true)
        // Nothing new, nothing sent.
        let count = Stub.requests.value.count
        await client.setPushTokens(apns: "aa", voip: "bb", sandbox: true)
        XCTAssertEqual(Stub.requests.value.count, count)
    }

    /// The Phone app is in front when the number is found, so there is no socket yet; the next call may come before the app is opened.
    func testThePushTokensGoWithTheSignIn() async throws {
        Stub.reset([
            "/api/v1/verify/wait": (200, Self.signedIn),
            "/api/v1/me": (200, #"{"number":"+14155550100","devices":[]}"#),
            "/api/v1/groups": (200, #"{"groups":[]}"#),
            "/api/v1/me/push": (200, #"{"ok":true}"#)
        ])
        let client = try makeClient(MemoryTokenStore())
        await client.setPushTokens(apns: "aa", voip: "bb", sandbox: false)
        XCTAssertEqual(Stub.requests.value, [])
        try await client.finishDetection(detection)
        XCTAssertEqual(Stub.bodies.value["/api/v1/me/push"]?.count, 1)
    }

    /// iOS put the app to sleep behind the call for longer than the server listens.
    func testAfterALongSleepTheServerIsAskedOnceMore() async throws {
        Stub.reset(["/api/v1/verify/wait": (409, #"{"error":{"code":"try_again","message":"This took too long, try again"}}"#)])
        Stub.next.update { $0["/api/v1/verify/wait"] = [(503, "{}")] }
        do {
            try await makeClient(MemoryTokenStore()).finishDetection(Detection(id: "v1", gateway: zed, expiresIn: -59.9))
            XCTFail("must fail")
        } catch {
            XCTAssertEqual(error as? BubbleError, .server("This took too long, try again"))
        }
        XCTAssertEqual(Stub.requests.value.count, 2)
    }

    #if TEST_BUILD
    private static let code = #"{"verifyId":"v1","expiresIn":600,"channel":"sms","devCode":"123456"}"#

    func testATestServerSignsInWithItsOwnCode() async throws {
        Stub.reset([
            "/api/v1/verify/start": (200, Self.code),
            "/api/v1/verify/check": (200, #"{"token":"t1","number":"+14155550100","deviceId":"d","otherDevices":[]}"#),
            "/api/v1/me": (200, #"{"number":"+14155550100","name":"Me","state":"proven","devices":[]}"#),
            "/api/v1/groups": (200, #"{"groups":[]}"#)
        ])
        let tokens = MemoryTokenStore()
        // As on a phone signed by a free team: nothing to show for it.
        let client = try makeClient(tokens, proof: nil)
        try await client.signInForTesting(me)
        XCTAssertEqual(tokens.token, "t1")
        let registration = await first(client.registration())
        XCTAssertEqual(registration, .registered(Profile(number: me, name: "Me", confirmed: true)))
        let sent = try XCTUnwrap(Stub.bodies.value["/api/v1/verify/check"]?.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
        XCTAssertEqual(body["code"] as? String, "123456")
        XCTAssertEqual((body["device"] as? [String: String])?["platform"], "ios")
        XCTAssertEqual((body["device"] as? [String: String])?["id"], tokens.deviceID)
    }

    /// On the server the other phone is out as soon as the code is taken, so this one lets go again at once.
    func testTheNumberOfAnotherPhoneIsGivenBack() async throws {
        Stub.reset([
            "/api/v1/verify/start": (200, Self.code),
            "/api/v1/verify/check": (200, #"{"token":"t1","number":"+14155550100","deviceId":"d","otherDevices":[{"id":"x","name":"Galaxy","lastSeen":1}]}"#),
            "/api/v1/me/device": (200, #"{"ok":true}"#)
        ])
        let tokens = MemoryTokenStore()
        let client = try makeClient(tokens)
        do {
            try await client.signInForTesting(me)
            XCTFail("must not take it")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Galaxy"), error.localizedDescription)
        }
        XCTAssertEqual(Stub.requests.value.last, "DELETE /api/v1/me/device")
        XCTAssertNil(tokens.token)
        XCTAssertNil(client.number)
    }

    func testARealServerHandsOutNoCode() async throws {
        Stub.reset(["/api/v1/verify/start": (403, #"{"error":{"code":"not_offered","message":"Bubble finds the number by itself"}}"#)])
        let client = try makeClient(MemoryTokenStore())
        do {
            try await client.signInForTesting(me)
            XCTFail("must fail")
        } catch {
            XCTAssertEqual(error as? BubbleError, .server("Bubble finds the number by itself"))
        }
        XCTAssertEqual(Stub.requests.value, ["POST /api/v1/verify/start"])
        XCTAssertTrue(Problems.shared.list.contains { $0.what == "POST /api/v1/verify/start: 403 not_offered" })
    }
    #endif

    func testAServerThatForgotOurKeyGetsANewOneOnce() async throws {
        Stub.reset([
            "/api/v1/verify/challenge": (200, #"{"challenge":"c1","expiresIn":120}"#),
            "/api/v1/verify/start": (403, #"{"error":{"code":"attestation_needed","message":"no"}}"#)
        ])
        let client = try makeClient(MemoryTokenStore(), proof: FakeProof())
        do {
            _ = try await client.startDetection(in: nil)
            XCTFail("must give up")
        } catch {
            XCTAssertEqual(error as? BubbleError, .notChecked)
        }
        XCTAssertEqual(Stub.bodies.value["/api/v1/verify/start"]?.count, 2)
    }

    /// The Keychain survives deleting the app; the old device would hold the number for a week.
    func testAReinstalledAppLetsGoOfItsOldSignInFirst() async throws {
        Stub.reset(["/api/v1/me/device": (200, #"{"ok":true}"#), "/api/v1/verify/start": (200, Self.started)])
        let tokens = MemoryTokenStore("old")
        let client = try makeClient(tokens)
        _ = try await client.startDetection(in: nil)
        XCTAssertEqual(Stub.requests.value.first, "DELETE /api/v1/me/device")
        XCTAssertNil(tokens.token)
    }

    func testDetectionFailuresSayWhatToDo() async throws {
        let client = try makeClient(MemoryTokenStore())
        for (status, code, expected) in [
            (400, "no_caller_id", "Your number was hidden: turn on Show My Caller ID in the Phone settings, then try again."),
            (409, "try_again", "Your call did not reach us, try again"),
            (503, "gateway_offline", "Nothing is wrong with your iPhone, but the server has no phone connected that could see your call."),
            (403, "wrong_country", "Your call did not reach us, try again"),
            (403, "device_not_trusted", "Your call did not reach us, try again")
        ] {
            Stub.reset(["/api/v1/verify/wait": (status, #"{"error":{"code":"\#(code)","message":"Your call did not reach us, try again"}}"#)])
            do {
                try await client.finishDetection(detection)
                XCTFail(code)
            } catch {
                XCTAssertEqual(error.localizedDescription, expected, code)
            }
        }
    }

    // MARK: A number another phone holds

    private func waitingClient(_ connection: FakeConnection, _ tokens: MemoryTokenStore, defaults: UserDefaults) async throws -> BubbleClient {
        Stub.reset([
            "/api/v1/verify/wait": (200, #"{"token":"t1","number":"+14155550100","deviceId":"d","state":"provisional","waiting":true}"#),
            "/api/v1/me": (200, #"{"number":"+14155550100","devices":[]}"#),
            "/api/v1/groups": (200, #"{"groups":[]}"#)
        ])
        let client = try makeClient(tokens, defaults: defaults, socket: { _ in connection })
        client.setEventHandler { _ in }
        try await client.finishDetection(detection)
        return client
    }

    func testWaitsForTheOtherPhoneAndThenMoves() async throws {
        let connection = FakeConnection(), tokens = MemoryTokenStore()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let client = try await waitingClient(connection, tokens, defaults: defaults)
        var registration = await first(client.registration())
        XCTAssertEqual(registration, .waiting(me))
        XCTAssertFalse(Stub.requests.value.contains { $0.hasSuffix("/groups") })
        // The same after a restart of the app.
        registration = await first(try makeClient(tokens, defaults: defaults).registration())
        XCTAssertEqual(registration, .waiting(me))

        await client.setCallActive(true)
        connection.arrive(#"{"t":"ev","seq":1,"ev":{"k":"device","change":"moved","id":"\#(tokens.deviceID)","name":"test","ts":1}}"#)
        let groups = await eventually { Stub.requests.value.contains { $0.hasSuffix("/groups") } }
        XCTAssertTrue(groups)
        registration = await first(client.registration())
        XCTAssertEqual(registration, .registered(Profile(number: me)))
        await client.setCallActive(false)
    }

    func testTheOtherPhoneSaysNo() async throws {
        let connection = FakeConnection(), tokens = MemoryTokenStore()
        let client = try await waitingClient(connection, tokens, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        await client.setCallActive(true)
        connection.signOut("claim_refused")
        let out = await eventually { tokens.token == nil }
        XCTAssertTrue(out)
        let registration = await first(client.registration())
        XCTAssertEqual(registration, .signedOut)
        let notices = await first(client.deviceNotices())
        XCTAssertEqual(notices?.map(\.kind), [.refused])
        await client.setCallActive(false)
    }

    func testAskedToGiveTheNumberAway() async throws {
        Stub.reset(["/api/v1/groups": (200, #"{"groups":[]}"#), "/api/v1/me/claims/q1": (200, #"{"ok":true}"#)])
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(me.e164, forKey: "bubble.number")
        let connection = FakeConnection(), proof = FakeProof(), tokens = MemoryTokenStore("t")
        await proof.accepted("key0")
        let client = try makeClient(tokens, defaults: defaults, proof: proof, socket: { _ in connection })
        await client.setCallActive(true)
        let claim = #"{"t":"ev","seq":1,"ev":{"k":"device","change":"claim","claimId":"q1","name":"Pixel","ts":1}}"#
        connection.arrive(claim)
        connection.arrive(claim) // events can come twice
        connection.arrive(#"{"t":"ev","seq":2,"ev":{"k":"device","change":"added","id":"other","name":"Tablet","provisional":true,"ts":2}}"#)
        let stored = await eventually { connection.log.value.contains { $0.contains("\"seq\":2") } }
        XCTAssertTrue(stored)
        // Kept until answered, also over a restart.
        let kept = await first(try makeClient(tokens, defaults: defaults).deviceNotices())
        XCTAssertEqual(kept?.map(\.kind), [.claim, .enabled])
        XCTAssertEqual(kept?.map(\.name), ["Pixel", "Tablet"])

        try await client.answerClaim("q1", allow: true)
        let sent = try XCTUnwrap(Stub.bodies.value["/api/v1/me/claims/q1"]?.first)
        XCTAssertTrue(sent.contains(#""allow":true"#))
        XCTAssertTrue(sent.contains(#""assertion":"s""#))
        let signed = await proof.signed
        XCTAssertEqual(signed, ["bubble-answer\nq1\ntrue"])
        let left = await first(client.deviceNotices())
        XCTAssertEqual(left?.map(\.kind), [.enabled])
        await client.setCallActive(false)
    }

    /// Signed in a way that gives the app no Keychain: one device id all the time, and signed in until the app closes.
    func testWithoutAKeychainThePhoneStaysTheSameOne() {
        let store = KeychainTokenStore(add: { _ in errSecMissingEntitlement })
        XCTAssertTrue(store.isKept)
        XCTAssertEqual(store.deviceID, store.deviceID)
        store.set("t")
        XCTAssertEqual(store.token, "t")
        XCTAssertFalse(store.isKept)
        store.set(nil)
        XCTAssertNil(store.token)
        XCTAssertTrue(Problems.shared.list.contains { $0.what.hasPrefix("Keychain") })
    }

    func testTheSameProblemIsOneLine() {
        let problems = Problems()
        for _ in 0..<1000 { problems.note("Socket", URLError(.cannotConnectToHost)) }
        problems.note("Push: no")
        problems.note("Socket", URLError(.cancelled))
        XCTAssertEqual(problems.list.map(\.count), [1, 1000])
        for number in 0..<50 { problems.note("\(number)") }
        XCTAssertEqual(problems.list.count, 12)
    }

    func testKeychainItemsStayOnThisDevice() {
        let item = KeychainTokenStore().attributes("token", value: "t")
        XCTAssertEqual(item[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    func testGroupsAreAskedForAgainUntilTheyArrive() async throws {
        Stub.requests.update { $0 = [] }
        Stub.answers.update {
            $0 = [
                "/api/v1/verify/wait": (200, Self.signedIn),
                "/api/v1/me": (200, #"{"number":"+14155550100","devices":[]}"#),
                "/api/v1/groups": (500, #"{"error":{"code":"internal","message":"no"}}"#)
            ]
        }
        let client = try makeClient(MemoryTokenStore())
        let arrived = Live<[String]>([])
        client.setEventHandler { event in
            if case .group(let thread, _, _, _) = event { arrived.update { $0.append(thread.id) } }
        }
        try await client.finishDetection(detection)
        XCTAssertTrue(arrived.value.isEmpty)

        Stub.answers.update {
            $0["/api/v1/groups"] = (200, #"{"groups":[{"conv":"g:1","name":null,"members":["+14155550100","+14155550101"],"ts":1}]}"#)
        }
        await client.fetchGroupsIfNeeded()
        await client.fetchGroupsIfNeeded()
        XCTAssertEqual(arrived.value, ["g:1"])
        XCTAssertEqual(Stub.requests.value.filter { $0.hasSuffix("/groups") }.count, 2)
    }

    /// The answer is one of our server's own, from its test.
    func testWhatWasToldBeforeIsAskedForOnceAfterAnUpdate() async throws {
        Stub.reset(["/api/v1/groups": (200, #"{"groups":[]}"#),
                    "/api/v1/me/links": (404, #"{"error":{"code":"not_found","message":"No such endpoint"}}"#)])
        // Signed in by the version before, which had its groups.
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(me.e164, forKey: "bubble.number")
        defaults.set(true, forKey: "bubble.groupsFetched")
        let told = Live<[String]>([])
        func start() throws -> BubbleClient {
            let client = try makeClient(MemoryTokenStore("t"), defaults: defaults)
            client.setEventHandler { event in
                guard case .links(let events) = event else { return }
                told.update { told in
                    for event in events {
                        if case .numberChanged(let was, let now, _, let date) = event { told.append("\(was.e164.suffix(4)) \(now.e164.suffix(4)) \(Int64((date.timeIntervalSince1970 * 1000).rounded()))") }
                        if case .numberEnded(let number, _) = event { told.append("\(number.e164.suffix(4)) ended") }
                    }
                }
            }
            return client
        }
        func asked() -> [String] { Stub.requests.value.map { $0.replacingOccurrences(of: "/api/v1", with: "") } }
        let old = try start()
        await old.fetchGroupsIfNeeded()
        await old.fetchGroupsIfNeeded()
        XCTAssertEqual(asked(), ["GET /me/links"], "an older server: nothing happens, and it is not asked at every connection")
        XCTAssertEqual(told.value, [])

        Stub.answers.update { $0["/api/v1/me/links"] = (200, #"{"events":[{"k":"number.changed","from":"+14155550102","was":"+14155550101","ts":1798589352093},{"k":"number.changed","from":"+14155550101","was":"+14155550102","ts":1798589352095},{"k":"number.unlinked","number":"+14155550199","ts":1798589352118}]}"#) }
        let new = try start()
        await new.fetchGroupsIfNeeded()
        await new.fetchGroupsIfNeeded()
        XCTAssertEqual(asked(), ["GET /me/links", "GET /me/links", "GET /groups"], "once, and then who is in the groups")
        XCTAssertEqual(told.value, ["0101 0102 1798589352093", "0102 0101 1798589352095", "0199 ended"])
    }

    /// The call engine hears about a missed call and about the socket coming back.
    func testMissedCallAndReadyReachTheCalls() async throws {
        Stub.answers.update { $0 = ["/api/v1/groups": (200, #"{"groups":[]}"#)] }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(me.e164, forKey: "bubble.number")
        let connection = FakeConnection()
        let client = try makeClient(MemoryTokenStore("t"), defaults: defaults, socket: { _ in connection })
        let signals = Live<[String]>([])
        client.setEventHandler { _ in }
        client.setSignalHandler { frame in signals.update { $0.append("\(frame.t) \(frame.callId ?? "")") } }
        await client.setCallActive(true)
        connection.arrive(#"{"t":"ev","seq":1,"ev":{"k":"call.missed","callId":"c1","from":"+14155550101","video":false,"ts":1}}"#)
        connection.arrive(#"{"t":"ready"}"#)
        let heard = await eventually { signals.value.count == 2 }
        XCTAssertTrue(heard)
        XCTAssertEqual(signals.value.sorted(), ["call.missed c1", "ready "])
        await client.setCallActive(false)
    }

    /// What the server wraps as `blocked` is the event inside; the list is asked for when this phone did not know.
    func testBlockedEventsAndTheListOnTheServer() async throws {
        Stub.reset([
            "/api/v1/groups": (200, #"{"groups":[]}"#),
            "/api/v1/me/blocks": (200, #"{"numbers":["+14155550101"]}"#),
            "/api/v1/spam/report": (200, #"{"ok":true}"#)
        ])
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(me.e164, forKey: "bubble.number")
        let connection = FakeConnection()
        let client = try makeClient(MemoryTokenStore("t"), defaults: defaults, socket: { _ in connection })
        let heard = Live<[String]>([])
        client.setBlocksHandler { heard.update { $0.append("list") } }
        client.setEventHandler { event in
            if case .message(let message) = event { heard.update { $0.append(message.text) } }
            if case .missedCall(let id, _, _, _) = event { heard.update { $0.append(id) } }
        }
        await client.setCallActive(true)
        connection.arrive(#"{"t":"ev","seq":1,"ev":{"k":"blocked","from":"+14155550101","ev":{"k":"msg","id":"m1","conv":"d:+14155550100,+14155550101","from":"+14155550101","ts":1,"text":"hi"}}}"#)
        connection.arrive(#"{"t":"ev","seq":2,"ev":{"k":"blocked","from":"+14155550101","ev":{"k":"call.missed","callId":"c1","from":"+14155550101","video":true,"ts":1}}}"#)
        let done = await eventually { heard.value.count == 4 }
        XCTAssertTrue(done)
        XCTAssertEqual(heard.value, ["list", "hi", "list", "c1"])
        await client.setCallActive(false)

        let numbers = try await client.changeBlocks(add: [ada], remove: [ben])
        XCTAssertEqual(numbers, [ada])
        try await client.reportSpam(SpamReport(number: ada, call: false))
        try await client.reportSpam(SpamReport(number: ada, call: true, text: "x"))
        let list = try XCTUnwrap(Stub.bodies.value["/api/v1/me/blocks"]?.first)
        XCTAssertTrue(list.contains(#""add":["+14155550101"]"#) && list.contains(#""remove":["+14155550102"]"#), list)
        let reports = Stub.bodies.value["/api/v1/spam/report"] ?? []
        XCTAssertEqual(reports.map { $0.contains(#""text":"#) }, [false, true], "the message goes only when it is given")
        XCTAssertEqual(reports.map { $0.contains(#""kind":"call""#) }, [false, true])
    }

    // MARK: Bubble Web

    func testLinkingABrowser() async throws {
        let browser = #"{"id":"w1","name":"Firefox","platform":"web","lastSeen":1,"online":true}"#
        Stub.reset([
            "/api/v1/link/approve": (200, #"{"ok":true,"device":\#(browser)}"#),
            "/api/v1/link/devices": (200, #"{"devices":[\#(browser)]}"#),
            "/api/v1/link/devices/w1": (200, #"{"ok":true}"#)
        ])
        let client = try makeClient(MemoryTokenStore("t"))
        let linked = try await client.linkBrowser(.qr(linkID: "l1", code: "c1"))
        XCTAssertEqual(linked, LinkedBrowser(id: "w1", name: "Firefox", lastSeen: 1, online: true))
        _ = try await client.linkBrowser(.manual("ABCD-EFGH"))
        let bodies = try (Stub.bodies.value["/api/v1/link/approve"] ?? []).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(bodies.map { $0["linkId"] as? String }, ["l1", nil])
        XCTAssertEqual(bodies.map { $0["code"] as? String }, ["c1", nil])
        XCTAssertEqual(bodies.map { $0["manualCode"] as? String }, [nil, "ABCD-EFGH"])
        XCTAssertEqual(bodies.first?["capabilities"] as? [String: Bool],
                       ["sms": false, "cellularCalls": false, "bubbleCalls": true, "dualSim": false])

        let list = try await client.linkedBrowsers()
        XCTAssertEqual(list, [linked])
        try await client.unlinkBrowser("w1")
        XCTAssertEqual(Stub.requests.value.last, "DELETE /api/v1/link/devices/w1")
    }

    func testLinkedBrowsersAndTheirRequestsArrive() async throws {
        Stub.reset(["/api/v1/groups": (200, #"{"groups":[]}"#)])
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(me.e164, forKey: "bubble.number")
        let connection = FakeConnection()
        let client = try makeClient(MemoryTokenStore("t"), defaults: defaults, socket: { _ in connection })
        let asked = Live<[Frame]>([])
        client.setEventHandler { _ in }
        client.setBridgeHandler { frame in asked.update { $0.append(frame) } }
        await client.setCallActive(true)
        connection.arrive(#"{"t":"link.webs","count":1,"devices":[{"id":"w1","name":"Firefox"}]}"#)
        connection.arrive(#"{"t":"bridge.req","reqId":"r1","fromWeb":"w1","op":"thread.messages","data":{"threadId":"x","limit":5,"all":true}}"#)
        let heard = await eventually { asked.value.count == 1 }
        XCTAssertTrue(heard)
        XCTAssertEqual(asked.value.first?.op, "thread.messages")
        XCTAssertEqual(asked.value.first?.data, .object(["threadId": .string("x"), "limit": .int(5), "all": .bool(true)]))
        let browsers = await first(client.onlineBrowsers())
        XCTAssertEqual(browsers?.map(\.name), ["Firefox"])
    }

    private func linkedClient(_ connection: FakeConnection, grace: Duration) async throws -> BubbleClient {
        Stub.reset(["/api/v1/groups": (200, #"{"groups":[]}"#)])
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(me.e164, forKey: "bubble.number")
        let client = try makeClient(MemoryTokenStore("t"), defaults: defaults, browserGrace: grace, socket: { _ in connection })
        client.setEventHandler { _ in }
        // Not `setForeground`: that begins with a new connection, and the fake is only good for one.
        await client.setCallActive(true)
        connection.arrive(#"{"t":"ready"}"#)
        return client
    }

    private let firefox = #"{"t":"link.webs","count":1,"devices":[{"id":"w1","name":"Firefox"}]}"#
    private let nobody = #"{"t":"link.webs","count":0,"devices":[]}"#

    func testTheConnectionStaysInTheBackgroundForABrowser() async throws {
        let connection = FakeConnection()
        let client = try await linkedClient(connection, grace: .milliseconds(300))
        connection.arrive(firefox)
        let needed = await client.waitUntilConnected()
        XCTAssertTrue(needed)
        for await wanted in client.browserNeedsPhone() where wanted { break }
        // Locked, unlocked, locked: the same connection all along.
        await client.setCallActive(false)
        await client.setForeground(true)
        await client.setForeground(false)
        XCTAssertFalse(connection.log.value.contains("closed"))
        // The page is loaded again: gone and back before the time is over.
        connection.arrive(nobody)
        connection.arrive(firefox)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(connection.log.value.contains("closed"))
        // Gone for good: the phone may sleep.
        connection.arrive(nobody)
        let closed = await eventually { connection.log.value.contains("closed") }
        XCTAssertTrue(closed)
        let still = await first(client.browserNeedsPhone())
        XCTAssertEqual(still, false)
    }

    func testWithoutABrowserTheConnectionGoesInTheBackground() async throws {
        let connection = FakeConnection()
        let client = try await linkedClient(connection, grace: .seconds(60))
        let up = await client.waitUntilConnected()
        XCTAssertTrue(up)
        await client.setCallActive(false)
        XCTAssertTrue(connection.log.value.contains("closed"))
        let browsers = await first(client.onlineBrowsers())
        XCTAssertEqual(browsers, [])
    }

    func testTooManyRequests() {
        XCTAssertEqual(BubbleError(code: "slow_down", message: "x", status: 429), .slowDown)
    }

    func testSignInLookupAndADeadToken() async throws {
        Stub.requests.update { $0 = [] }
        Stub.answers.update {
            $0 = [
                "/api/v1/verify/wait": (200, Self.signedIn),
                "/api/v1/me": (200, #"{"number":"+14155550100","name":"Me","devices":[]}"#),
                "/api/v1/groups": (200, #"{"groups":[]}"#),
                "/api/v1/contacts/lookup": (200, #"{"registered":[{"number":"+14155550101","name":"Ada"}]}"#)
            ]
        }
        let tokens = MemoryTokenStore()
        let client = try makeClient(tokens)
        try await client.finishDetection(detection)
        XCTAssertEqual(tokens.token, "t1")
        var registration = await first(client.registration())
        XCTAssertEqual(registration, .registered(Profile(number: me, name: "Me")))

        // 2500 numbers are two calls.
        let many = (0..<2500).compactMap { PhoneNumber(e164: "+1415600\(String(format: "%04d", $0))") }
        _ = try await client.lookup(many)
        XCTAssertEqual(Stub.requests.value.filter { $0.hasSuffix("contacts/lookup") }.count, 2)

        Stub.answers.update { $0["/api/v1/contacts/lookup"] = (401, #"{"error":{"code":"unauthorized","message":"Sign in again"}}"#) }
        do {
            _ = try await client.lookup([ada])
            XCTFail("a 401 must throw")
        } catch {
            XCTAssertEqual(error as? BubbleError, .signedOut)
        }
        XCTAssertNil(tokens.token)
        registration = await first(client.registration())
        XCTAssertEqual(registration, .signedOut)
    }
}
