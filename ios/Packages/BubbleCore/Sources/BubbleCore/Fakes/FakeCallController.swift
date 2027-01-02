import Foundation

/// Drives a pretend call through dialing → ringing → connecting → connected, and keeps the log.
public final class FakeCallController: CallController {
    private let call = Live<ActiveCall?>(nil)
    private let entries: Live<[CallLogEntry]>
    private let bubbleNumbers: Set<PhoneNumber>
    private let pace: Duration?

    public init(data: SampleData = SampleData(), pace: Duration? = .milliseconds(900)) {
        entries = Live(data.callLog)
        bubbleNumbers = data.bubbleNumbers
        self.pace = pace
    }

    public func activeCall() -> AsyncStream<ActiveCall?> { call.stream() }
    public func log() -> AsyncStream<[CallLogEntry]> { entries.stream() }

    public func start(_ number: PhoneNumber, video: Bool) async throws {
        guard bubbleNumbers.contains(number) else { throw BubbleError.notRegistered }
        let new = ActiveCall(peer: number, speaker: video, videoOn: video)
        try call.update { current in
            guard current == nil else { throw BubbleError.notAllowed }
            current = new
        }
        guard let pace else { return }
        Task { [weak self] in
            for state in [ActiveCall.State.ringing, .connecting, .connected(since: .distantPast)] {
                try? await Task.sleep(for: pace)
                self?.call.update { current in
                    guard current?.id == new.id, !Self.isEnded(current) else { return }
                    if case .connected = state {
                        current?.state = .connected(since: .now)
                        current?.remoteVideoOn = video
                        current?.quality = Self.quality(video: video)
                    } else {
                        current?.state = state
                    }
                }
            }
        }
    }

    /// A call that was kept while its number was blocked.
    func restore(_ entry: CallLogEntry) {
        entries.update { entries in
            entries.append(entry)
            entries.sort { $0.date > $1.date }
        }
    }

    /// Sample data and tests only: somebody is calling.
    public func ring(_ number: PhoneNumber, video: Bool) {
        call.update { $0 = ActiveCall(peer: number, direction: .incoming, state: .ringing, speaker: video, videoOn: video) }
    }

    public func answer() async {
        call.update { current in
            guard current?.direction == .incoming, current?.state == .ringing else { return }
            current?.state = .connected(since: .now)
            let video = current?.videoOn == true
            current?.remoteVideoOn = video
            current?.quality = Self.quality(video: video)
        }
    }

    private static func quality(video: Bool) -> CallQuality {
        let picture = CallQuality.Picture(height: 720, framesPerSecond: 30, codec: "H265", hardware: true)
        return CallQuality(level: .good, sending: video ? picture : nil, receiving: video ? picture : nil, network: .wifi, bytes: 12_400_000)
    }

    public func end() async {
        let ended = call.update { current -> ActiveCall? in
            guard let active = current, !Self.isEnded(active) else { return nil }
            current?.state = .ended(reason: "hangup")
            return active
        }
        guard let ended else { return }
        var duration: TimeInterval = 0
        if case .connected(let since) = ended.state { duration = Date.now.timeIntervalSince(since) }
        let missed = ended.direction == .incoming && duration == 0
        entries.update {
            $0.insert(CallLogEntry(number: ended.peer, video: ended.videoOn, direction: ended.direction,
                                   missed: missed, duration: duration), at: 0)
        }
        if let pace { try? await Task.sleep(for: pace) }
        call.update { current in
            if current?.id == ended.id { current = nil }
        }
    }

    public func setMuted(_ muted: Bool) async { call.update { $0?.muted = muted } }
    public func setSpeaker(_ speaker: Bool) async { call.update { $0?.speaker = speaker } }
    public func setVideo(_ on: Bool) async { call.update { $0?.videoOn = on } }
    public func setQuality(_ quality: VideoQuality) async { call.update { $0?.videoQuality = quality } }
    public func flipCamera() async { call.update { $0?.frontCamera.toggle() } }

    public func deleteLogEntry(_ id: String) async {
        entries.update { $0.removeAll { $0.id == id } }
    }

    private static func isEnded(_ call: ActiveCall?) -> Bool {
        if case .ended? = call?.state { return true }
        return false
    }
}

public extension BubbleGraph {
    /// Everything on sample data.
    static func sample(mediaDirectory: URL, defaults: UserDefaults? = nil) -> BubbleGraph {
        let data = SampleData(mediaDirectory: mediaDirectory)
        var settings = SettingsValues()
        settings.favourites = [Favourite(number: SampleData.number(1)), Favourite(number: SampleData.number(13)),
                               Favourite(number: SampleData.number(3), video: true), Favourite(number: SampleData.number(9), video: true)]
        let blocks = FakeBlocks(data: data)
        let threads = FakeThreadStore(data: data, blocks: blocks)
        let calls = FakeCallController(data: data)
        blocks.onRelease = { [weak threads, weak calls] item in
            switch item {
            case .message(let message): threads?.restore(message)
            case .call(let call): calls?.restore(call)
            }
        }
        return BubbleGraph(
            threads: threads,
            transport: FakeBubbleTransport(data: data, defaults: defaults),
            contacts: FakeContactsStore(data: data),
            calls: calls,
            settings: StoredSettings(defaults: defaults, initial: settings),
            attachments: FakeAttachments(),
            blocks: blocks)
    }
}
