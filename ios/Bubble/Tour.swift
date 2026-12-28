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

    static func start(_ model: AppModel) {
        guard let screen else { return }
        if screen == "enable" { return ready() }
        if screen == "enable-missing" {
            (model.graph.transport as? FakeBubbleTransport)?.missing.update { $0 = .iPhoneCheck }
            return ready()
        }
        #if DEBUG
        if screen == "codecs" {
            Task {
                setvbuf(stdout, nil, _IONBF, 0)
                RTCSetMinDebugLogLevel(.info)
                print("codecs:", await problemWithCodecs() ?? "ok")
                exit(0)
            }
            return
        }
        #endif
        Task {
            let graph = model.graph
            if let detection = try? await graph.transport.startDetection() { try? await graph.transport.finishDetection(detection) }
            await graph.settings.update { $0.onboarded = true }
            // Until the sample threads are in.
            while model.threads.isEmpty || model.contacts.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            let ada = SampleData.number(1)
            model.half = .messages
            let thread = model.threads.first { !$0.isGroup && $0.members == [ada] }
            let group = model.threads.first { $0.isGroup }
            switch screen {
            case "thread", "actions": if let thread { model.show(thread: thread.id) }
            case "group": if let group { model.show(thread: group.id) }
            case "sms": if let sms = model.threads.first(where: { !$0.bubbleAvailable }) { model.show(thread: sms.id) }
            case "details": if let group { model.messagesPath = [.thread(group.id), .details(group.id)] }
            case "calls", "contacts", "keypad", "search":
                model.half = .phone
                model.tab = ["contacts": .contacts, "keypad": .keypad, "search": .search][screen] ?? .calls
            case "block": model.asking = BlockQuestion(numbers: [ada], name: "Ada Moreno")
            case "report": model.asking = BlockQuestion(numbers: [ada], name: "Ada Moreno", isReport: true, text: "You in?")
            case "card": model.messagesPath = [.card(CardTarget(number: ada))]
            case "call-audio": model.call(ada)
            case "call-video": model.call(ada, video: true)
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
                guard offered.contains("H265") == from else { return "H.265 is not where it should be" }
                guard answered.first == expected else { return "not \(expected) first" }
                for _ in 0..<100 where up < 2 {
                    for (end, candidate) in held { end.add(candidate) }
                    held = []
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard up == 2 else { return "no connection" }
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
