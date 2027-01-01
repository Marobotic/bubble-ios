import BubbleCore
import SwiftUI

/// Rounded rectangle, with the tail on the last bubble of a run.
struct BubbleShape: Shape {
    var mine: Bool
    var tail: Bool

    func path(in rect: CGRect) -> Path {
        let body = Path(roundedRect: rect, cornerRadius: min(18, rect.height / 2))
        guard tail else { return body }
        let edge = mine ? rect.maxX : rect.minX
        let out: CGFloat = mine ? 1 : -1
        var point = Path()
        point.move(to: CGPoint(x: edge - out * 16, y: rect.maxY))
        point.addQuadCurve(to: CGPoint(x: edge + out * 6, y: rect.maxY),
                           control: CGPoint(x: edge - out * 3, y: rect.maxY + 1))
        point.addQuadCurve(to: CGPoint(x: edge, y: rect.maxY - 16),
                           control: CGPoint(x: edge, y: rect.maxY - 3))
        point.closeSubpath()
        return body.union(point)
    }
}

/// The bubble itself: text, emoji, or attachments.
struct BubbleBody: View {
    var message: Message
    var tail: Bool
    var onOpen: (Attachment) -> Void = { _ in }

    private var media: [Attachment] { message.attachments.filter { $0.kind == .photo || $0.kind == .video } }
    private var files: [Attachment] { message.attachments.filter { $0.kind == .audio || $0.kind == .file } }

    var body: some View {
        VStack(alignment: message.isMine ? .trailing : .leading, spacing: 2) {
            if !media.isEmpty { MediaGrid(items: media, onOpen: onOpen) }
            ForEach(files) { file in
                Button { onOpen(file) } label: {
                    HStack {
                        Image(systemName: file.kind == .audio ? "waveform" : "doc.fill").font(.title2)
                        VStack(alignment: .leading) {
                            Text(file.name ?? "File").lineLimit(1)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)).font(.caption)
                        }
                    }
                    .modifier(Filled(mine: message.isMine, tail: tail && message.text.isEmpty))
                }
                .buttonStyle(.plain)
            }
            if !message.text.isEmpty {
                if message.text.isEmojiOnly && message.attachments.isEmpty {
                    Text(message.text).font(.system(size: 48))
                } else {
                    Text(Self.linked(message.text))
                        .tint(message.isMine ? .white : .blue)
                        .modifier(Filled(mine: message.isMine, tail: tail))
                }
            }
        }
    }

    private static func linked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return result }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, let found = Range(match.range, in: text),
                  let range = Range(found, in: result) else { continue }
            result[range].link = url
            result[range].underlineStyle = Text.LineStyle.single
        }
        return result
    }
}

private struct Filled: ViewModifier {
    var mine: Bool
    var tail: Bool

    func body(content: Content) -> some View {
        content
            .foregroundStyle(mine ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(mine ? Color.bubbleBlue : Color.incomingBubble, in: BubbleShape(mine: mine, tail: tail))
    }
}

struct MessageRow: View {
    var row: TranscriptRow
    var quoted: Message?
    /// Shown above the run in a group.
    var sender: String?
    var showsStatus: Bool
    var isGroup: Bool
    var maxWidth: CGFloat
    /// Non-nil while this message is being edited in place.
    var editText: Binding<String>?
    var onHold: () -> Void
    var onOpen: (Attachment) -> Void
    var onQuoteTap: (String) -> Void
    var onRetry: () -> Void
    var onEditDone: (Bool) -> Void

    private var message: Message { row.message }
    private var side: Alignment { message.isMine ? .trailing : .leading }

    var body: some View {
        VStack(spacing: 2) {
            if row.showsTime {
                Text(message.date.headerLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            if message.isSystem {
                Text(message.text).font(.footnote).foregroundStyle(.secondary)
            } else {
                VStack(alignment: message.isMine ? .trailing : .leading, spacing: 2) {
                    if let sender {
                        Text(sender).font(.caption).foregroundStyle(.secondary).padding(.leading, 12)
                    }
                    if let quoted { quote(quoted) }
                    bubble.frame(maxWidth: maxWidth, alignment: side)
                    if message.edited && !message.unsent {
                        Text("Edited").font(.caption2).foregroundStyle(.secondary)
                    }
                    status
                }
                .frame(maxWidth: .infinity, alignment: side)
            }
        }
        .padding(.top, row.startsRun ? 8 : 2)
        // A new one pops in from its side of the compose bar.
        .transition(.scale(scale: 0.5, anchor: message.isMine ? .bottomTrailing : .bottomLeading).combined(with: .opacity))
    }

    @ViewBuilder private var bubble: some View {
        if message.unsent {
            Text(message.isMine ? "You unsent a message" : "Message unsent")
                .font(.footnote.italic())
                .foregroundStyle(.secondary)
        } else if let editText {
            HStack(spacing: 8) {
                Button("Cancel edit", systemImage: "xmark.circle.fill") { onEditDone(false) }
                    .foregroundStyle(.secondary)
                TextField("Message", text: editText, axis: .vertical)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.bubbleBlue))
                Button("Save edit", systemImage: "checkmark.circle.fill") { onEditDone(true) }
                    .foregroundStyle(Color.bubbleBlue)
            }
            .labelStyle(.iconOnly)
            .font(.title2)
            .imageScale(.medium)
        } else {
            BubbleBody(message: message, tail: row.endsRun, onOpen: onOpen)
                .onLongPressGesture(minimumDuration: 0.35, perform: onHold)
                .overlay(alignment: message.isMine ? .topLeading : .topTrailing) { reactions }
                .padding(.top, message.reactions.isEmpty ? 0 : 16)
                .animation(.spring(duration: 0.3, bounce: 0.4), value: message.reactions)
                .accessibilityAction(named: "Message actions", onHold)
        }
    }

    @ViewBuilder private var reactions: some View {
        if !message.reactions.isEmpty {
            let emoji = message.reactions.map(\.emoji).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            HStack(spacing: 2) {
                ForEach(emoji, id: \.self) { Text($0) }
                if message.reactions.count > emoji.count { Text("\(message.reactions.count)").font(.caption) }
            }
            .font(.subheadline)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color(.secondarySystemBackground), in: Capsule())
            .overlay(Capsule().stroke(Color(.systemBackground), lineWidth: 2))
            .fixedSize()
            .offset(x: message.isMine ? -12 : 12, y: -16)
            .transition(.scale.combined(with: .opacity))
        }
    }

    /// The quoted message, faded, joined to the reply by a thin curve.
    private func quote(_ original: Message) -> some View {
        VStack(alignment: message.isMine ? .trailing : .leading, spacing: 0) {
            Text(original.preview)
                .font(.footnote)
                .lineLimit(2)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.5)))
                .opacity(0.7)
                .onTapGesture { onQuoteTap(original.id) }
            ReplyLine(mine: message.isMine)
                .stroke(Color.secondary.opacity(0.4), lineWidth: 1.5)
                .frame(width: 24, height: 14)
                .padding(.horizontal, 16)
        }
        .frame(maxWidth: maxWidth, alignment: side)
    }

    @ViewBuilder private var status: some View {
        if message.isMine && message.status == .failed {
            Button(action: onRetry) {
                Label("Not Delivered", systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } else if showsStatus, let text = statusText {
            Text(text).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        }
    }

    private var statusText: String? {
        switch message.status {
        case .sending: return message.uploadProgress.map { "Sending \(Int($0 * 100))%" } ?? "Sending…"
        case .sent: return "Sent"
        case .delivered: return "Delivered"
        case .read:
            // A group only ever says Delivered.
            if isGroup { return "Delivered" }
            return message.readAt.map { "Read \($0.formatted(date: .omitted, time: .shortened))" } ?? "Read"
        case .failed: return nil
        }
    }
}

private struct ReplyLine: Shape {
    var mine: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: mine ? rect.maxX : rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: mine ? rect.minX : rect.maxX, y: rect.maxY),
                          control: CGPoint(x: mine ? rect.maxX : rect.minX, y: rect.maxY))
        return path
    }
}

struct TypingBubble: View {
    var body: some View {
        HStack {
            Image(systemName: "ellipsis")
                .font(.title)
                .foregroundStyle(.secondary)
                .symbolEffect(.variableColor.iterative)
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(Color.incomingBubble, in: BubbleShape(mine: false, tail: true))
                .accessibilityLabel("Typing")
            Spacer()
        }
        .padding(.top, 8)
    }
}

/// Long press: the message lifts, the rest dims, reactions above and actions below.
struct MessageActions: View {
    var message: Message
    var onReact: (String?) -> Void
    var onReply: () -> Void
    var onEdit: () -> Void
    var onUnsend: () -> Void
    var onDelete: () -> Void
    var onReport: () -> Void
    var onClose: () -> Void
    @State private var lifted = false

    private var side: UnitPoint { message.isMine ? .trailing : .leading }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.2))
                .ignoresSafeArea()
                .onTapGesture(perform: onClose)
            VStack(alignment: message.isMine ? .trailing : .leading, spacing: 10) {
                HStack(spacing: 4) {
                    ForEach(["❤️", "👍", "👎", "😂", "‼️", "❓"], id: \.self) { emoji in
                        let mine = message.reactions.contains { $0.from == nil && $0.emoji == emoji }
                        Button {
                            onReact(mine ? nil : emoji)
                            onClose()
                        } label: {
                            Text(emoji)
                                .font(.title)
                                .padding(5)
                                .background(mine ? Color.bubbleBlue : .clear, in: Circle())
                        }
                    }
                }
                .padding(6)
                .glass()
                .scaleEffect(lifted ? 1 : 0.4, anchor: message.isMine ? .bottomTrailing : .bottomLeading)

                BubbleBody(message: message, tail: true)
                    .frame(maxHeight: 280)
                    // As tall as the message, not as tall as it may be.
                    .fixedSize(horizontal: false, vertical: true)
                    .clipped()
                    .allowsHitTesting(false)
                    .environment(\.photoSpace, nil)
                    .scaleEffect(lifted ? 1.04 : 0.96, anchor: side)
                    .shadow(color: .black.opacity(lifted ? 0.25 : 0), radius: 12, y: 4)

                VStack(spacing: 0) {
                    item("Reply", "arrowshape.turn.up.left", action: onReply)
                    if !message.text.isEmpty {
                        item("Copy", "doc.on.doc") { UIPasteboard.general.string = message.text }
                        if message.isMine { item("Edit", "pencil", action: onEdit) }
                    }
                    if message.isMine { item("Unsend", "arrow.uturn.backward", action: onUnsend) }
                    item("Delete", "trash", role: .destructive, action: onDelete)
                    if !message.isMine { item("Report spam", "exclamationmark.bubble", role: .destructive, action: onReport) }
                }
                .frame(width: 230)
                .glass(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .scaleEffect(lifted ? 1 : 0.4, anchor: message.isMine ? .topTrailing : .topLeading)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: message.isMine ? .trailing : .leading)
        }
        .onAppear { withAnimation(.spring(duration: 0.3, bounce: 0.3)) { lifted = true } }
        .accessibilityAddTraits(.isModal)
    }

    private func item(_ title: String, _ symbol: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role) {
            action()
            onClose()
        } label: {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: symbol)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .foregroundStyle(role == .destructive ? Color.red : Color.primary)
    }
}
