import BubbleCore
import QuickLook
import SwiftUI

struct ThreadView: View {
    let threadID: String

    @Environment(AppModel.self) private var model
    @State private var messages: [Message] = []
    @State private var typing: Set<PhoneNumber> = []
    @State private var draft = ""
    @State private var pending: [Attachment] = []
    @State private var replyTo: Message?
    @State private var editing: String?
    @State private var editText = ""
    @State private var lifted: Message?
    @State private var viewing: Attachment?
    @State private var file: URL?
    @State private var visible = false
    @State private var lastRead: String?
    @State private var atBottom = true
    @State private var unseen = 0
    @State private var sent = 0
    @State private var reacted = 0
    @Namespace private var photos

    private var thread: ChatThread? { model.thread(threadID) }

    var body: some View {
        GeometryReader { geometry in
            transcript(maxBubble: geometry.size.width * 0.75)
        }
        .environment(\.photoSpace, photos)
        .overlay { actions }
        .onChange(of: messages.isEmpty) { _, empty in
            if !empty, Tour.shows("actions") { lifted = messages.last { !$0.isSystem && !$0.text.isEmpty } }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .sensoryFeedback(.impact(weight: .light), trigger: sent)
        .sensoryFeedback(.impact, trigger: lifted?.id) { _, new in new != nil }
        .sensoryFeedback(.impact(weight: .light), trigger: reacted)
        .fullScreenCover(item: $viewing) { start in
            MediaViewer(items: messages.flatMap(\.attachments).filter { $0.kind == .photo || $0.kind == .video },
                        selection: start.id, space: photos)
        }
        .quickLookPreview($file)
        .task(id: threadID) {
            for await value in model.graph.threads.messages(in: threadID) {
                // The first load just appears.
                let isNew = !messages.isEmpty && value.count > messages.count
                withAnimation(isNew ? .spring(duration: 0.3, bounce: 0.25) : nil) { messages = value }
                markRead()
            }
        }
        .task(id: threadID) {
            for await value in model.graph.threads.typing(in: threadID) { typing = value }
        }
        .onAppear {
            model.visibleThread = threadID
            visible = true
            lastRead = nil
            markRead()
        }
        .onDisappear {
            if model.visibleThread == threadID { model.visibleThread = nil }
            visible = false
            Task { await model.graph.threads.setTyping(false, in: threadID) }
        }
        .onChange(of: draft) { _, text in
            Task { await model.graph.threads.setTyping(!text.isEmpty, in: threadID) }
        }
        .onChange(of: thread == nil) { _, gone in
            if gone { model.messagesPath = [] }
        }
    }

    /// Once per newest message, and only while the conversation is on screen.
    private func markRead() {
        guard visible, let newest = messages.last?.id, newest != lastRead else { return }
        lastRead = newest
        Task { await model.graph.threads.markRead(threadID, sendReceipt: model.settings?.sendReadReceipts == true) }
    }

    // MARK: Transcript

    private func transcript(maxBubble: CGFloat) -> some View {
        let statusID = Transcript.statusMessageID(messages)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Transcript.rows(messages)) { row in
                        MessageRow(
                            row: row,
                            quoted: row.message.replyTo.flatMap { id in messages.first { $0.id == id } },
                            sender: thread?.isGroup == true && row.startsRun
                                ? row.message.from.map { model.contacts.displayName($0) } : nil,
                            showsStatus: row.id == statusID,
                            isGroup: thread?.isGroup == true,
                            maxWidth: maxBubble,
                            editText: editing == row.id ? $editText : nil,
                            onHold: { withAnimation(.easeOut(duration: 0.2)) { lifted = row.message } },
                            onOpen: open,
                            onQuoteTap: { id in withAnimation { proxy.scrollTo(id, anchor: .center) } },
                            onRetry: { model.perform { try await model.graph.threads.retry(row.id, in: threadID) } },
                            onEditDone: finishEdit)
                        .id(row.id)
                    }
                    if !typing.isEmpty { TypingBubble() }
                    Color.clear
                        .frame(height: 8)
                        .id("bottom")
                        .onAppear {
                            atBottom = true
                            unseen = 0
                        }
                        .onDisappear { atBottom = false }
                }
                .padding(.horizontal, 14)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { old, new in
                guard new > old else { return }
                if atBottom || messages.last?.isMine == true {
                    withAnimation(.spring(duration: 0.3)) { proxy.scrollTo("bottom", anchor: .bottom) }
                } else {
                    unseen += messages.suffix(new - old).filter { !$0.isMine }.count
                }
            }
            .onChange(of: typing) {
                if atBottom { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    Button {
                        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.down")
                            if unseen > 0 { Text("\(unseen)") }
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 40)
                        .glass()
                    }
                    .buttonStyle(.plain)
                    .padding(14)
                    .accessibilityLabel(unseen > 0 ? "\(unseen) new, scroll to bottom" : "Scroll to bottom")
                }
            }
            .floatingTop { floatingHeader }
            .floatingBottom { composer }
        }
    }

    @ViewBuilder private var composer: some View {
        if thread?.left == true {
            Text(thread?.isGroup == true ? "You're no longer in this group." : "You can't reply to this sender")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding()
        } else if let thread, !thread.bubbleAvailable, let number = thread.members.first {
            TextMessageBar(name: model.contacts.displayName(number), text: $draft) {
                model.openTextMessage(to: number, body: draft)
            }
        } else {
            ComposeBar(text: $draft, attachments: $pending, replyingTo: replyTo?.preview,
                       onCancelReply: { replyTo = nil }, onSend: send)
        }
    }

    // MARK: Who

    /// From iOS 26 on there is no bar at the top, so the picture and the name float between the buttons.
    private static var headerFloats: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// The kind of message is always in sight: SMS costs money.
    private func kind(_ thread: ChatThread) -> String {
        if thread.isGroup { return "\(thread.members.count + 1) people" }
        return thread.bubbleAvailable ? "Bubble" : "SMS"
    }

    @ViewBuilder private var floatingHeader: some View {
        if Self.headerFloats, let thread {
            let title = model.contacts.title(of: thread)
            NavigationLink(value: Route.details(threadID)) {
                VStack(spacing: -7) {
                    Avatar(name: title, photo: model.photo(of: thread), size: 50, isGroup: thread.isGroup)
                        .zIndex(1)
                    VStack(spacing: 0) {
                        Text(title).font(.footnote.weight(.semibold)).lineLimit(1)
                        Text(kind(thread))
                            .font(.caption2)
                            .foregroundStyle(thread.isGroup || thread.bubbleAvailable ? Color.bubbleBlue : .green)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 9)
                    .padding(.bottom, 5)
                    .glass()
                }
                .frame(maxWidth: 200)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(kind(thread)). Details")
            // Up between the back button and the call buttons.
            .padding(.top, -46)
            .padding(.bottom, 4)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if let thread {
            if !Self.headerFloats {
                let title = model.contacts.title(of: thread)
                ToolbarItem(placement: .principal) {
                    NavigationLink(value: Route.details(threadID)) {
                        HStack(spacing: 6) {
                            Avatar(name: title, photo: model.photo(of: thread), size: 30, isGroup: thread.isGroup)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(kind(thread)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }
            if !thread.isGroup, thread.bubbleAvailable, let number = thread.members.first {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Audio call", systemImage: "phone") { model.call(number) }
                    Button("Video call", systemImage: "video") { model.call(number, video: true) }
                }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder private var actions: some View {
        if let message = lifted {
            MessageActions(
                message: message,
                onReact: { emoji in
                    reacted += 1
                    model.perform { try await model.graph.threads.react(emoji, to: message.id, in: threadID) }
                },
                onReply: { replyTo = message },
                onEdit: {
                    editText = message.text
                    editing = message.id
                },
                onUnsend: { model.perform { try await model.graph.threads.unsend(message.id, in: threadID) } },
                onDelete: { model.perform { try await model.graph.threads.deleteMessage(message.id, in: threadID) } },
                onReport: {
                    guard let from = message.from else { return }
                    model.asking = BlockQuestion(numbers: [from], name: model.contacts.displayName(from), isReport: true,
                                                 text: message.text.isEmpty ? nil : message.text)
                },
                onClose: { withAnimation(.easeOut(duration: 0.2)) { lifted = nil } })
                .transition(.opacity)
        }
    }

    private func open(_ attachment: Attachment) {
        switch attachment.kind {
        case .photo, .video: viewing = attachment
        case .audio, .file: model.perform { file = try await model.graph.attachments.file(for: attachment) }
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !pending.isEmpty else { return }
        let message = OutgoingMessage(text: text, attachments: pending, replyTo: replyTo?.id)
        let quoted = replyTo
        draft = ""
        pending = []
        replyTo = nil
        sent += 1
        model.perform {
            do {
                try await model.graph.threads.send(message, in: threadID)
            } catch {
                // Nothing typed or picked is lost.
                draft = text
                pending = message.attachments
                replyTo = quoted
                throw error
            }
        }
    }

    /// `save` false = cancelled.
    private func finishEdit(save: Bool) {
        guard let id = editing else { return }
        let text = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        editing = nil
        guard save, !text.isEmpty, text != messages.first(where: { $0.id == id })?.text else { return }
        model.perform { try await model.graph.threads.edit(id, in: threadID, text: text) }
    }
}
