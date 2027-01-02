import AVFoundation
import BubbleCore
import BubbleNet
import CoreVideo
import SwiftUI
import WebRTC

/// Opens one screen on sample data, for the pictures the build takes in the simulator:
/// `simctl launch booted dev.marobotic.bubble -screen thread`. Not in the app that goes to phones.
@MainActor
enum Tour {
    #if DEBUG
    static let screen = UserDefaults.standard.string(forKey: "screen")
    #else
    static let screen: String? = nil
    #endif

    #if DEBUG
    /// See `LanCheck`.
    static let lan = UserDefaults.standard.string(forKey: "lan")
    #endif

    static func shows(_ name: String) -> Bool { screen == name }

    /// A slow simulator takes the picture after they would have gone.
    static var keepsCallButtons: Bool { screen != nil && !shows("call-video-hidden") }

    static func start(_ model: AppModel) {
        guard let screen else { return }
        if screen.hasPrefix("enable") {
            let fake = model.graph.transport as? FakeBubbleTransport
            if screen == "enable-missing" { fake?.missing.update { $0 = .iPhoneCheck } }
            if screen == "enable-elsewhere" { fake?.served.update { $0 = ["DE", "EG"] } }
            if screen == "enable-countries" { fake?.served.update { $0 += ["DE", "EG"] } }
            return ready()
        }
        #if DEBUG
        if screen == "offers" {
            Task {
                setvbuf(stdout, nil, _IONBF, 0)
                print("offers:", await SystemCallOffers.problem() ?? "ok")
                exit(0)
            }
            return
        }
        if screen == "codecs" {
            Task {
                setvbuf(stdout, nil, _IONBF, 0)
                RTCSetMinDebugLogLevel(.info)
                let screen = await problemWithTheScreen(model)
                print("codecs: the call screen,", screen ?? "fine")
                let codecs = await problemWithCodecs()
                print("codecs:", screen ?? codecs ?? "ok")
                exit(0)
            }
            return
        }
        #endif
        Task {
            let graph = model.graph
            if let detection = try? await graph.transport.startDetection(in: nil) { try? await graph.transport.finishDetection(detection) }
            await graph.settings.update { $0.onboarded = true }
            // Until the sample threads are in.
            while model.threads.isEmpty || model.contacts.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            let ada = SampleData.number(1)
            model.half = .messages
            let thread = model.threads.first { !$0.isGroup && $0.members == [ada] }
            let group = model.threads.first { $0.isGroup }
            switch screen {
            case "thread", "actions": if let thread { model.show(thread: thread.id) }
            case "number":
                (graph.threads as? FakeThreadStore)?.changeNumber(ada, to: SampleData.number(88), saying: "New SIM, same me")
                if let thread { model.show(thread: thread.id) }
            case "claim": (graph.transport as? FakeBubbleTransport)?.ask("Galaxy A07")
            case "group": if let group { model.show(thread: group.id) }
            case "sms": if let sms = model.threads.first(where: { !$0.bubbleAvailable }) { model.show(thread: sms.id) }
            case "details": if let group { model.messagesPath = [.thread(group.id), .details(group.id)] }
            case "calls", "contacts", "keypad", "search":
                model.half = .phone
                model.tab = ["contacts": .contacts, "keypad": .keypad, "search": .search][screen] ?? .calls
            case "block": model.asking = BlockQuestion(numbers: [ada], name: "Ada Moreno")
            case "report": model.asking = BlockQuestion(numbers: [ada], name: "Ada Moreno", isReport: true, text: "You in?")
            case "card": model.messagesPath = [.card(CardTarget(number: ada))]
            case "call-away":
                model.call(ada)
                while model.call == nil { try? await Task.sleep(for: .milliseconds(100)) }
                model.callAway = true
            case "call-audio": model.call(ada)
            case "call-video", "call-video-hidden", "call-video-tile": model.call(ada, video: true)
            case "call-video-side":
                model.call(ada, video: true)
                while !AppDelegate.turns { try? await Task.sleep(for: .milliseconds(100)) }
                for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
                }
            case "call-incoming": (graph.calls as? FakeCallController)?.ring(ada, video: true)
            default: break
            }
            ready()
        }
    }

    /// Whoever takes the pictures waits for this file.
    private static func ready() { FileManager.default.createFile(atPath: NSTemporaryDirectory() + "tour", contents: nil) }

    #if DEBUG
    /// Two real WebRTC ends in one app, one of them like an Android phone, call each other both ways. (That one has no H.265, and only the
    /// basic H.264: the better one needs a video chip, which a simulator does not have.)
    private static func problemWithCodecs() async -> String? {
        do {
            let ice = try JSONDecoder().decode(IceServers.self, from: Data(#"{"iceServers":[],"ttl":60}"#.utf8))
            if let problem = problemWithExceptions() { return problem }
            if let problem = try await problemWithACallWithoutPicture(ice) { return problem }
            for (from, to, expected) in [(true, false, "H264"), (false, true, "H264"), (true, true, "H265")] {
                let android = ["H265", "640c"]
                let caller = WebRTCMedia(missing: from ? [] : android), callee = WebRTCMedia(missing: to ? [] : android)
                defer { caller.close(); callee.close() }
                var up = 0
                var held: [(WebRTCMedia, IceCandidate)] = []
                for (one, other) in [(caller, callee), (callee, caller)] {
                    one.onCandidate = { held.append((other, $0)) }
                    one.onState = { if $0 == .connected { up += 1 } }
                    try await one.start(ice: ice, video: false)
                }
                // Android agrees on H.264 for level 3.1 only.
                func leveled(_ sdp: String) -> String {
                    from && to ? sdp : sdp.replacingOccurrences(of: "(?<=profile-level-id=[0-9a-f]{4})[0-9a-f]{2}", with: "1f", options: .regularExpression)
                }
                let offer = leveled(try await caller.offer(restart: false))
                let answer = leveled(try await callee.answer(to: offer))
                try await caller.apply(answer: answer)
                let offered = videoCodecs(offer), answered = videoCodecs(answer)
                print("H.265 \(from) to \(to): offer \(offered), answer \(answered)")
                guard offered.contains("H264"), answered.contains("H264") else { return "no H.264" }
                guard !(offered + answered).contains(where: { ["VP9", "AV1"].contains($0) }) else { return "a codec for the processor" }
                guard offered.contains("H265") == from else { return "H.265 is not where it should be" }
                guard answered.first == expected else { return "not \(expected) first" }
                for _ in 0..<100 where up < 2 {
                    for (end, candidate) in held { end.add(candidate) }
                    held = []
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard up == 2 else { return "no connection" }
                if from && !to { await printStart(caller, callee) }
                // They change something while I hold the call: my picture still has to come back, which the sizes below show.
                caller.setHeld(true)
                let meanwhile = leveled(try await callee.offer(restart: false))
                try await callee.apply(answer: leveled(try await caller.answer(to: meanwhile)))
                caller.setHeld(false)
                if from && to, let problem = await problemWithSizes(caller, callee, expected) {
                    // Not every machine has a working encoder for H.265. Then the call has to go on without it, as `CallEngine` does.
                    print("H.265 true: \(problem); going on without it")
                    guard callee.dropHEVC() else { return "H.265 was not there" }
                    let again = try await callee.offer(restart: false)
                    let without = try await caller.answer(to: again)
                    try await callee.apply(answer: without)
                    guard !videoCodecs(again).contains("H265"), !videoCodecs(without).contains("H265") else { return "H.265 does not go away" }
                    if let problem = await problemWithSizes(caller, callee, "H264") { return problem }
                } else if !to, let problem = await problemWithSizes(caller, callee, "H264") {
                    return problem
                }
            }
            return nil
        } catch {
            return "\(error)"
        }
    }

    /// What looks like a crash and is none: the screen goes off during a call with pictures, or the call is behind something else.
    private static func problemWithTheScreen(_ model: AppModel) async -> String? {
        func until(_ there: () -> Bool) async -> Bool {
            for _ in 0..<100 where !there() { try? await Task.sleep(for: .milliseconds(100)) }
            return there()
        }
        func root() -> UIViewController? { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController }
        guard await until({ root() != nil && UIApplication.shared.applicationState == .active }), let fake = model.graph.calls as? FakeCallController else { return "no window" }
        // With only the sound the screen may go off.
        fake.ring(SampleData.number(1), video: false)
        await fake.answer()
        guard await until({ model.call != nil && root()?.presentedViewController != nil }) else { return "a call is not shown" }
        guard !UIApplication.shared.isIdleTimerDisabled else { return "the screen stays on without a picture" }
        await fake.setSpeaker(true)
        await fake.setVideo(true)
        guard await until({ UIApplication.shared.isIdleTimerDisabled }) else { return "the screen may go off during a video call" }
        Runtime.shared.scene(.active)
        guard UIApplication.shared.isIdleTimerDisabled else { return "it may go off after coming to the front" }
        await fake.end()
        guard await until({ model.call == nil && root()?.presentedViewController == nil && !UIApplication.shared.isIdleTimerDisabled }) else { return "it stays on after the call" }

        // Something is open already.
        let app = root(), sheet = UIViewController()
        app?.present(sheet, animated: false)
        fake.ring(SampleData.number(1), video: false)
        guard await until({ CallOnTop.shared.window?.isKeyWindow == true }) else { return "the call is behind a sheet" }
        await fake.end()
        guard await until({ model.call == nil && CallOnTop.shared.window == nil }) else { return "the call screen stays" }
        guard app?.presentedViewController === sheet, root() === app else { return "the sheet is gone as well" }
        sheet.dismiss(animated: false)
        guard await until({ app?.presentedViewController == nil }) else { return "the sheet stays" }
        // And without one it is as always.
        fake.ring(SampleData.number(1), video: false)
        guard await until({ app?.presentedViewController != nil }), CallOnTop.shared.window == nil else { return "a call after that is not shown" }
        await fake.end()
        return await until({ model.call == nil }) ? nil : "a call does not end"
    }

    /// AVFoundation throws at what a camera switch does wrong as well. The app has to survive it. (Without a camera this is what a simulator can throw.)
    private static func problemWithExceptions() -> String? {
        guard let session = try? CaptureGuard.session(output: AVCaptureVideoDataOutput()) else { return "no session" }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        do {
            try CaptureGuard.start(session)
            return "starting in the middle of a change went through"
        } catch {
            print("H.265 false: caught: \(error.localizedDescription)")
            return nil
        }
    }

    /// As `CallEngine` does at home.
    private static func helpOut(_ end: WebRTCMedia, _ stats: MediaStats?) {
        guard VideoLadder.isStuck(LinkSample(available: stats?.available), VideoLadder.Conditions(canSend1080: end.canSend1080, direct: true)) else { return }
        end.expect(kilobits: VideoLadder.homeKilobits)
    }

    /// How soon the picture is good when both are at home: with what `CallEngine` asks for there. Two ends in one machine, so this is WebRTC's and
    /// the encoder's part, not the network's.
    private static func printStart(_ from: WebRTCMedia, _ to: WebRTCMedia) async {
        from.expect(kilobits: VideoLadder.homeKilobits)
        from.feed(picture(720, 0))
        from.limitVideo(VideoLimit(height: 720, framesPerSecond: 30, kilobits: 3000))
        let start = Date.now
        var next = 0
        for look in [1.0, 2, 3, 5, 10] {
            while Date.now.timeIntervalSince(start) < look {
                next += 1
                from.feed(picture(720, next))
                try? await Task.sleep(for: .milliseconds(33))
            }
            let mine = await from.stats(), theirs = await to.stats()
            helpOut(from, mine)
            print("codecs: after \(Int(look)) s: \(theirs?.receiving?.summary ?? "nothing"), estimate \(mine?.available ?? 0) kbit/s")
        }
    }

    /// An Android phone that calls without a picture offers no line for one. Whoever answers with the camera on has to offer it.
    private static func problemWithACallWithoutPicture(_ ice: IceServers) async throws -> String? {
        let caller = WebRTCMedia(missing: ["H265"]), callee = WebRTCMedia(missing: ["H265"])
        defer { caller.close(); callee.close() }
        for end in [caller, callee] { try await end.start(ice: ice, video: false) }
        callee.feed(picture(720, 0))
        let parts = try await caller.offer(restart: false).components(separatedBy: "m=")
        let sound = parts.filter { !$0.hasPrefix("video") }.joined(separator: "m=")
            .replacingOccurrences(of: "(?m)^a=group:BUNDLE .*$", with: "a=group:BUNDLE 0", options: .regularExpression)
        guard !(try await callee.answer(to: sound)).contains("m=video") else { return "an answer with a line that was not offered" }
        guard callee.pictureLeftOut else { return "nobody notices that the picture has no place" }
        guard try await callee.offer(restart: false).contains("m=video"), !callee.pictureLeftOut else { return "our own offer has no picture" }
        print("H.265 false: a call without a picture, answered with one: ok")
        return nil
    }

    /// What comes out of the other side's decoder must have the size that the ladder asked for.
    private static func problemWithSizes(_ from: WebRTCMedia, _ to: WebRTCMedia, _ codec: String) async -> String? {
        for limit in [VideoLimit(height: 360, framesPerSecond: 24, kilobits: 500), VideoLimit(height: 720, framesPerSecond: 30, kilobits: 2000),
                      VideoLimit(height: 180, framesPerSecond: 15, kilobits: 150), VideoLimit(height: 540, framesPerSecond: 30, kilobits: 1000),
                      nil, VideoLimit(height: 1080, framesPerSecond: 30, kilobits: 4000), VideoLimit(height: 360, framesPerSecond: 24, kilobits: 500)] {
            // As the real camera: 1080p only when it is sent.
            let source = limit?.height == 1080 ? 1080 : 720
            from.feed(picture(source, 0))
            from.limitVideo(limit)
            var arrived: CallQuality.Picture?, frames = 0, right = false
            for frame in 1...600 where !right {
                from.feed(picture(source, frame))
                try? await Task.sleep(for: .milliseconds(33))
                guard frame % 30 == 0, let stats = await to.stats() else { continue }
                if (limit?.height ?? 0) >= 720 { helpOut(from, await from.stats()) }
                let new = stats.framesReceived - frames
                (arrived, frames) = (stats.receiving, stats.framesReceived)
                right = limit == nil ? new == 0 : new > 0 && new < 90 && arrived?.height == limit?.height
            }
            print("H.265 \(codec == "H265"): asked for \(limit?.height ?? 0)p, \(right && limit == nil ? "nothing" : arrived?.summary ?? "nothing") arrived")
            // Above what H.264 is agreed on for; the engine goes back to 720p when little or nothing comes.
            guard right || codec == "H264" && limit?.height == 1080 else { return "wrong size" }
            // Agreed on is agreed on; but a simulator does not have every encoder, and then WebRTC takes the next one.
            if limit != nil, right, arrived?.codec != codec { print("H.265 \(codec == "H265"): no \(codec) encoder on this machine") }
        }
        return nil
    }

    /// Something that moves.
    private static func picture(_ height: Int, _ frame: Int) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, height * 16 / 9, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let picture = buffer!
        CVPixelBufferLockBaseAddress(picture, [])
        for plane in 0..<2 {
            let row = CVPixelBufferGetBytesPerRowOfPlane(picture, plane)
            for line in 0..<CVPixelBufferGetHeightOfPlane(picture, plane) {
                memset(CVPixelBufferGetBaseAddressOfPlane(picture, plane)! + line * row, plane == 0 ? Int32((line / 8 + frame) % 200 + 20) : 128, row)
            }
        }
        CVPixelBufferUnlockBaseAddress(picture, [])
        return picture
    }

    /// Of the video line, the preferred one first.
    private static func videoCodecs(_ sdp: String) -> [String] {
        let lines = sdp.components(separatedBy: "\r\n")
        let payloads = lines.first { $0.hasPrefix("m=video") }?.split(separator: " ").dropFirst(3) ?? []
        return payloads.compactMap { payload in
            lines.first { $0.hasPrefix("a=rtpmap:\(payload) ") }?.split(separator: " ")[1].split(separator: "/").first.map(String.init)
        }
    }
    #endif
}
