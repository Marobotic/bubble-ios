import Foundation

/// Conversations held in memory. Sent messages walk through sent → delivered → read and get an answer.
public final class FakeThreadStore: ThreadStore {
    private struct State: Sendable {
        var threads: [String: ChatThread] = [:]
        var messages: [String: [Message]] = [:]
        var typing: [String: Set<PhoneNumber>] = [:]
        var people = SamePerson()

        var list: [ChatThread] {
            threads.values
                .map { stored -> ChatThread in
                    var thread = stored
                    thread.lastMessage = messages[thread.id]?.last
                    thread.lastActivity = thread.lastMessage?.date ?? thread.lastActivity
                    return thread
                }
                .sorted {
                    if $0.pinned != $1.pinned { return $0.pinned }
                    return $0.lastActivity > $1.lastActivity
                }
        }
    }

    private let state: Live<State>
    private let me: PhoneNumber
    private let bubbleNumbers: Set<PhoneNumber>
    /// Pause between the simulated steps; nil turns the simulation off (tests).
    private let pace: Duration?
    private let blocks: FakeBlocks?

    public init(data: SampleData = SampleData(), pace: Duration? = .milliseconds(700), blocks: FakeBlocks? = nil) {
        var initial = State()
        for thread in data.threads { initial.threads[thread.id] = thread }
        initial.messages = data.messages
        state = Live(initial)
        me = data.me
        bubbleNumbers = data.bubbleNumbers
        self.pace = pace
        self.blocks = blocks
    }

    public func threads() -> AsyncStream<[ChatThread]> { state.stream { $0.list } }

    public func messages(in threadID: String) -> AsyncStream<[Message]> {
        state.stream { $0.messages[threadID] ?? [] }
    }

    public func typing(in threadID: String) -> AsyncStream<Set<PhoneNumber>> {
        state.stream { $0.typing[threadID] ?? [] }
    }

    public func thread(with members: [PhoneNumber], groupName: String?) async throws -> ChatThread {
        let others = Array(Set(members)).filter { $0 != me }.sorted { $0.e164 < $1.e164 }
        guard let first = others.first else { throw BubbleError.badNumber }
        let isGroup = others.count > 1
        if isGroup, !others.allSatisfy(bubbleNumbers.contains) { throw BubbleError.notRegistered }
        return state.update { state in
            if isGroup {
                if let existing = state.threads.values.first(where: { $0.isGroup && Set($0.members) == Set(others) && $0.groupName == groupName }) {
                    return existing
                }
            } else if let existing = state.threads[ChatThread.directID(me, first)] {
                return existing
            }
            let thread = ChatThread(
                id: isGroup ? "g:" + UUID().uuidString.lowercased() : ChatThread.directID(me, first),
                members: others, groupName: groupName, isGroup: isGroup,
                bubbleAvailable: isGroup || bubbleNumbers.contains(first))
            state.threads[thread.id] = thread
            return thread
        }
    }

    public func send(_ message: OutgoingMessage, in threadID: String) async throws {
        try state.update { state in
            guard let thread = state.threads[threadID] else { throw BubbleError.notAllowed }
            guard thread.bubbleAvailable else { throw BubbleError.notRegistered }
            guard message.text.count <= 20_000 else { throw BubbleError.tooBig }
            state.messages[threadID, default: []].append(Message(
                id: message.id, threadID: threadID, text: message.text, attachments: message.attachments,
                replyTo: message.replyTo, status: .sending))
        }
        simulateDelivery(of: message.id, in: threadID)
    }

    public func retry(_ messageID: String, in threadID: String) async throws {
        try change(messageID, in: threadID) { $0.status = .sending }
        simulateDelivery(of: messageID, in: threadID)
    }

    public func react(_ emoji: String?, to messageID: String, in threadID: String) async throws {
        try change(messageID, in: threadID) { message in
            message.reactions.removeAll { $0.from == nil }
            if let emoji { message.reactions.append(Reaction(from: nil, emoji: emoji)) }
        }
    }

    public func edit(_ messageID: String, in threadID: String, text: String) async throws {
        try change(messageID, in: threadID) { message in
            guard message.isMine, !message.unsent else { throw BubbleError.notAllowed }
            message.text = text
            message.edited = true
        }
    }

    public func unsend(_ messageID: String, in threadID: String) async throws {
        try change(messageID, in: threadID) { message in
            guard message.isMine else { throw BubbleError.notAllowed }
            message.unsent = true
            message.text = ""
            message.attachments = []
            message.reactions = []
        }
    }

    public func deleteMessage(_ messageID: String, in threadID: String) async throws {
        state.update { $0.messages[threadID]?.removeAll { $0.id == messageID } }
    }

    public func markRead(_ threadID: String, sendReceipt: Bool) async { changeThread(threadID) { $0.unread = 0 } }
    public func markUnread(_ threadID: String) async { changeThread(threadID) { $0.unread = max($0.unread, 1) } }
    public func setMuted(_ muted: Bool, threadID: String) async { changeThread(threadID) { $0.muted = muted } }
    public func setPinned(_ pinned: Bool, threadID: String) async { changeThread(threadID) { $0.pinned = pinned } }

    public func deleteThread(_ threadID: String) async {
        state.update { state in
            state.threads[threadID] = nil
            state.messages[threadID] = nil
        }
    }

    public func setTyping(_ typing: Bool, in threadID: String) async {}

    public func search(_ query: String) async -> [Message] {
        guard !query.isEmpty else { return [] }
        return state.value.messages.values.joined()
            .filter { !$0.isSystem && $0.text.localizedCaseInsensitiveContains(query) }
            .sorted { $0.date > $1.date }
    }

    public func renameGroup(_ threadID: String, to name: String) async throws {
        try requireGroup(threadID)
        changeThread(threadID) { $0.groupName = name.isEmpty ? nil : name }
        note(name.isEmpty ? "You removed the group name" : "You named the group “\(name)”", in: threadID)
    }

    public func addMembers(_ members: [PhoneNumber], to threadID: String) async throws {
        try requireGroup(threadID)
        guard members.allSatisfy(bubbleNumbers.contains) else { throw BubbleError.notRegistered }
        changeThread(threadID) { thread in
            let new = members.filter { !thread.members.contains($0) }
            thread.members.append(contentsOf: new)
        }
        note(members.count == 1 ? "You added someone" : "You added \(members.count) people", in: threadID)
    }

    public func leaveGroup(_ threadID: String) async throws {
        try requireGroup(threadID)
        await deleteThread(threadID)
    }

    public func people() -> AsyncStream<SamePerson> { state.stream { $0.people } }

    /// Pretends that somebody goes on from another number.
    public func changeNumber(_ was: PhoneNumber, to now: PhoneNumber, saying text: String) {
        state.update { state in
            guard var thread = state.threads[ChatThread.directID(me, was)] else { return }
            thread.members = [now]
            state.threads[thread.id] = thread
            state.people.changes.append(SamePerson.Change(was: was, now: now, date: .now))
            state.messages[thread.id, default: []] += [
                Message(threadID: thread.id, text: "Now writing from \(Numbers.display(now))", isSystem: true),
                Message(threadID: thread.id, from: now, text: text),
            ]
        }
    }

    // MARK: -

    /// A message that was kept while its sender was blocked.
    func restore(_ message: Message) {
        guard let from = message.from else { return }
        state.update { state in
            if state.threads[message.threadID] == nil {
                state.threads[message.threadID] = ChatThread(id: message.threadID, members: [from], lastActivity: message.date)
            }
            state.messages[message.threadID, default: []].append(message)
            state.messages[message.threadID]?.sort { $0.date < $1.date }
        }
    }

    private func requireGroup(_ threadID: String) throws {
        guard state.value.threads[threadID]?.isGroup == true else { throw BubbleError.notAllowed }
    }

    private func note(_ text: String, in threadID: String) {
        state.update {
            $0.messages[threadID, default: []].append(Message(threadID: threadID, text: text, isSystem: true))
        }
    }

    private func changeThread(_ id: String, _ change: (inout ChatThread) -> Void) {
        state.update { state in
            guard var thread = state.threads[id] else { return }
            change(&thread)
            state.threads[id] = thread
        }
    }

    private func change(_ messageID: String, in threadID: String, _ change: (inout Message) throws -> Void) throws {
        try state.update { state in
            guard let index = state.messages[threadID]?.firstIndex(where: { $0.id == messageID }),
                  var message = state.messages[threadID]?[index] else { throw BubbleError.notAllowed }
            try change(&message)
            state.messages[threadID]?[index] = message
        }
    }

    private func simulateDelivery(of messageID: String, in threadID: String) {
        guard let pace else { return }
        Task { [weak self] in
            for status in [Message.Status.sent, .delivered, .read] {
                try? await Task.sleep(for: pace)
                guard let self else { return }
                let group = self.state.value.threads[threadID]?.isGroup == true
                // A group never shows Read (CONTRACT.md §5.2).
                if status == .read && group { break }
                try? self.change(messageID, in: threadID) {
                    $0.status = status
                    if status == .read { $0.readAt = .now }
                }
            }
            try? await Task.sleep(for: pace)
            guard let self, let who = self.state.value.threads[threadID]?.members.first else { return }
            self.state.update { $0.typing[threadID] = [who] }
            try? await Task.sleep(for: pace * 3)
            self.state.update { state in
                state.typing[threadID] = nil
                guard state.threads[threadID] != nil else { return }
                let answers = ["Sounds good", "Ha, yes!", "Let me check and tell you", "Perfect", "On my way"]
                let count = state.messages[threadID]?.count ?? 0
                let answer = Message(threadID: threadID, from: who, text: answers[count % answers.count])
                if self.blocks?.stop(.message(answer)) == true { return }
                state.messages[threadID, default: []].append(answer)
                state.threads[threadID]?.unread += 1
            }
        }
    }
}
