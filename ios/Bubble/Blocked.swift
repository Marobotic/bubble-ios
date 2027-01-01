import BubbleCore
import SwiftUI

/// What is asked before somebody is blocked, or blocked and reported.
struct BlockQuestion {
    var numbers: [PhoneNumber]
    var name: String
    var isReport = false
    /// It is about a call; otherwise about messages.
    var call = false
    /// The message it is about: it only goes along when the user says so.
    var text: String?
}

/// "Block" and "Report spam", or "Unblock", for menus and lists. (The model is handed in: menus do not always get the environment.)
struct BlockButtons: View {
    var model: AppModel
    var numbers: [PhoneNumber]
    var name: String
    var call = false

    var body: some View {
        if !numbers.isEmpty {
            if model.isBlocked(numbers) {
                Button("Unblock", systemImage: "hand.raised.slash") { model.unblock(numbers) }
            } else {
                Button("Block", systemImage: "hand.raised", role: .destructive) {
                    model.asking = BlockQuestion(numbers: numbers, name: name, call: call)
                }
                .tint(.red)
                Button("Report spam", systemImage: "exclamationmark.bubble", role: .destructive) {
                    model.asking = BlockQuestion(numbers: numbers, name: name, isReport: true, call: call)
                }
                .tint(.red)
            }
        }
    }
}

/// Once over the app, and once over the call screen, which covers the app.
struct BlockAlert: ViewModifier {
    var overCall = false
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.alert(
            model.asking.map { $0.isReport ? "Report spam?" : "Block \($0.name)?" } ?? "",
            isPresented: Binding(get: { model.asking != nil && (model.call != nil) == overCall }, set: { if !$0 { model.asking = nil } }),
            presenting: model.asking
        ) { question in
            Button(question.isReport ? "Report" : "Block", role: .destructive) { model.block(question) }
            if question.isReport && question.text != nil {
                Button("Report and send this message", role: .destructive) { model.block(question, sendText: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { question in
            if !question.isReport {
                Text(Wording.blocking)
            } else {
                Text(Wording.reporting + (question.text == nil ? " Only the number is sent." : " Only the number is sent, unless you send the message too."))
            }
        }
    }
}

// MARK: - Settings → Privacy → Blocked

enum PrivacyPage: Hashable {
    case blocked, kept, from(PhoneNumber), linked

    @MainActor @ViewBuilder var screen: some View {
        switch self {
        case .linked: LinkedDevicesView()
        case .blocked: BlockedView()
        case .kept: KeptView()
        case .from(let number): KeptFromView(number: number)
        }
    }
}

private struct BlockedView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let people = model.blocked.sorted {
            model.contacts.displayName($0).localizedCaseInsensitiveCompare(model.contacts.displayName($1)) == .orderedAscending
        }
        List {
            Section {
                ForEach(people) { number in
                    HStack {
                        Text(model.contacts.displayName(number))
                        Spacer()
                        Button("Unblock") { model.unblock([number]) }.buttonStyle(.borderless)
                    }
                }
            } footer: {
                Text(people.isEmpty
                     ? "Nobody is blocked. Hold a conversation or a call to block a number."
                     : "They can't write to you or call you on Bubble, and are not told. Phone calls and SMS are blocked in the iPhone's own settings.")
            }
            Section { NavigationLink("Blocked calls and messages", value: PrivacyPage.kept) }
        }
        .navigationTitle("Blocked")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// What was stopped, by number. Nothing in here is new, unread or counted.
private struct KeptView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // Newest first, so the first one says where its number stands.
        let numbers = model.kept.compactMap(\.from).reduce(into: [PhoneNumber]()) { if !$0.contains($1) { $0.append($1) } }
        List {
            Section {
                ForEach(numbers) { number in
                    let items = model.kept.filter { $0.from == number }
                    NavigationLink(value: PrivacyPage.from(number)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.contacts.displayName(number))
                            Text(items.keptSummary).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .badge(items.first?.date.listLabel)
                    }
                }
            } footer: {
                if numbers.isEmpty { Text("Nothing was stopped. Messages and calls from blocked numbers are kept here.") }
            }
            Section {
                Picker("Keep for", selection: Binding(
                    get: { model.settings?.keepBlockedDays ?? 90 },
                    set: { days in
                        Task {
                            await model.graph.settings.update { $0.keepBlockedDays = days }
                            await model.graph.blocks.clean()
                        }
                    })) {
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("Forever").tag(0)
                }
            }
        }
        .navigationTitle("Blocked calls and messages")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct KeptFromView: View {
    var number: PhoneNumber
    @Environment(AppModel.self) private var model
    @State private var deleting = false

    var body: some View {
        let items = model.kept.filter { $0.from == number }
        List {
            if !items.isEmpty {
                Section {
                    Button("Unblock") { model.unblock([number]) }
                    Button("Delete", role: .destructive) { deleting = true }
                } footer: {
                    Text("Unblocking moves everything back into Messages and Calls.")
                }
                ForEach(items) { item in Section { row(item) } }
            }
        }
        .overlay {
            if items.isEmpty {
                ContentUnavailableView("Nothing here any more", systemImage: "tray", description: Text("It was moved back or deleted."))
            }
        }
        .navigationTitle(model.contacts.displayName(number))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete all of it?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.perform { try await model.graph.blocks.delete(items) } }
        } message: {
            Text("It cannot be brought back.")
        }
    }

    private func row(_ item: Kept) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch item {
            case .call(let call):
                Text(call.video ? "Bubble video call" : "Bubble audio call")
            case .message(let message):
                if !message.text.isEmpty { Text(message.text).textSelection(.enabled) }
                ForEach(message.attachments) { attachment in
                    if attachment.kind == .photo || attachment.kind == .video {
                        MediaThumbnail(attachment: attachment)
                            .frame(width: 160, height: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .accessibilityLabel(attachment.kind == .video ? "Video" : "Photo")
                    } else {
                        Label(attachment.kind == .audio ? "Audio message" : attachment.name ?? "File", systemImage: attachment.kind == .audio ? "waveform" : "doc")
                    }
                }
            }
            Text(item.date.headerLabel).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

private extension [Kept] {
    /// "2 messages, 1 call"
    var keptSummary: String {
        let messages = filter { if case .message = $0 { return true } else { return false } }.count
        func words(_ count: Int, _ what: String) -> String? { count == 0 ? nil : count == 1 ? "1 \(what)" : "\(count) \(what)s" }
        return [words(messages, "message"), words(count - messages, "call")].compactMap { $0 }.joined(separator: ", ")
    }
}
