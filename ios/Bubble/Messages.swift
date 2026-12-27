import BubbleCore
import SwiftUI

/// Where any tab's navigation can go.
struct RouteView: View {
    var route: Route

    var body: some View {
        switch route {
        case .thread(let id): ThreadView(threadID: id)
        case .details(let id): DetailsView(threadID: id)
        case .card(let target): ContactCardView(target: target)
        }
    }
}

struct MessagesView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var found: [Message] = []
    @State private var composing = false
    @State private var showingSettings = false

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.messagesPath) {
            List {
                if query.isEmpty {
                    ForEach(conversations) { row($0) }
                } else {
                    let matches = conversations.filter {
                        model.contacts.title(of: $0).localizedCaseInsensitiveContains(query)
                    }
                    if !matches.isEmpty {
                        Section("Conversations") { ForEach(matches) { row($0) } }
                    }
                    Section("Messages") {
                        ForEach(found) { message in
                            if let thread = model.thread(message.threadID) {
                                NavigationLink(value: Route.thread(thread.id)) {
                                    VStack(alignment: .leading) {
                                        Text(model.contacts.title(of: thread)).font(.headline)
                                        Text(message.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Messages")
            .searchable(text: $query)
            .task(id: query) { found = await model.graph.threads.search(query) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New message", systemImage: "square.and.pencil") { composing = true }
                }
            }
            .navigationDestination(for: Route.self) { RouteView(route: $0) }
            .sheet(isPresented: $showingSettings) { SettingsView() }
            .sheet(isPresented: $composing) {
                RecipientPicker(title: "New message", actionTitle: "Chat", asksGroupName: true) { numbers, name in
                    model.openThread(with: numbers, groupName: name)
                }
            }
        }
    }

    private var conversations: [ChatThread] {
        model.threads.filter { $0.isGroup || $0.lastMessage != nil }
    }

    private func row(_ thread: ChatThread) -> some View {
        NavigationLink(value: Route.thread(thread.id)) {
            ThreadRow(thread: thread)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Delete", systemImage: "trash", role: .destructive) {
                Task { await model.graph.threads.deleteThread(thread.id) }
            }
            Button(thread.muted ? "Unmute" : "Mute", systemImage: thread.muted ? "bell" : "bell.slash") {
                Task { await model.graph.threads.setMuted(!thread.muted, threadID: thread.id) }
            }
            .tint(.indigo)
        }
        .swipeActions(edge: .leading) {
            Button(thread.unread > 0 ? "Read" : "Unread", systemImage: thread.unread > 0 ? "message" : "message.badge") {
                Task {
                    if thread.unread > 0 {
                        await model.graph.threads.markRead(thread.id, sendReceipt: model.settings?.sendReadReceipts == true)
                    } else {
                        await model.graph.threads.markUnread(thread.id)
                    }
                }
            }
            .tint(.blue)
            Button(thread.pinned ? "Unpin" : "Pin", systemImage: thread.pinned ? "pin.slash" : "pin") {
                Task { await model.graph.threads.setPinned(!thread.pinned, threadID: thread.id) }
            }
            .tint(.orange)
        }
    }
}

private struct ThreadRow: View {
    var thread: ChatThread
    @Environment(AppModel.self) private var model

    var body: some View {
        let title = model.contacts.title(of: thread)
        HStack(spacing: 10) {
            Circle()
                .fill(thread.unread > 0 ? Color.bubbleBlue : .clear)
                .frame(width: 10, height: 10)
                .accessibilityLabel(thread.unread > 0 ? "Unread" : "")
            Avatar(name: title, photo: thread.isGroup ? nil : thread.members.first.flatMap { model.contacts.first(with: $0)?.photo },
                   size: 48, isGroup: thread.isGroup)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(title).font(.headline).lineLimit(1)
                    Spacer()
                    if thread.pinned { Image(systemName: "pin.fill").font(.caption2) }
                    if thread.muted { Image(systemName: "bell.slash.fill").font(.caption2) }
                    Text(thread.lastActivity.listLabel).font(.subheadline)
                }
                .foregroundStyle(.primary, .secondary)
                Text(thread.lastMessage?.preview ?? "No messages yet")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}

/// The "To:" screen: new message, new group, and adding people to a group.
struct RecipientPicker: View {
    var title: String
    var actionTitle: String
    var asksGroupName = false
    /// Only people on Bubble can be picked (group members).
    var bubbleOnly = false
    var exclude: [PhoneNumber] = []
    var onDone: ([PhoneNumber], String?) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: [PhoneNumber] = []
    @State private var query = ""
    @State private var groupName = ""
    @FocusState private var focused: Bool

    private struct Suggestion: Identifiable {
        var name: String
        var photo: Data?
        var number: PhoneNumber
        var id: String { name + number.e164 }
    }

    private var suggestions: [Suggestion] {
        var list = model.contacts.matching(query).flatMap { contact in
            contact.numbers.compactMap { entry in entry.number.map { Suggestion(name: contact.name, photo: contact.photo, number: $0) } }
        }
        if let typed, !list.contains(where: { $0.number == typed }) {
            list.insert(Suggestion(name: Numbers.display(typed), number: typed), at: 0)
        }
        return list.filter { !chosen.contains($0.number) && !exclude.contains($0.number) }
    }

    /// A full number typed into the field.
    private var typed: PhoneNumber? {
        query.filter(\.isNumber).count >= 7 ? Numbers.normalize(query) : nil
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        Text("To:").foregroundStyle(.secondary)
                        ForEach(chosen) { number in
                            Button {
                                chosen.removeAll { $0 == number }
                            } label: {
                                Label(model.contacts.displayName(number), systemImage: "xmark")
                                    .labelStyle(.titleAndIcon)
                                    .font(.subheadline)
                            }
                            .buttonStyle(.bordered)
                        }
                        TextField("Name or number", text: $query)
                            .focused($focused)
                            .autocorrectionDisabled()
                            .frame(minWidth: 180)
                    }
                    .padding(.horizontal)
                }
                .padding(.vertical, 8)
                Divider()
                if asksGroupName && chosen.count > 1 {
                    TextField("Group name (optional)", text: $groupName)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                    Divider()
                }
                List(suggestions) { suggestion in
                    let onBubble = model.isOnBubble(suggestion.number)
                    Button {
                        chosen.append(suggestion.number)
                        query = ""
                    } label: {
                        HStack {
                            Avatar(name: suggestion.name, photo: suggestion.photo, size: 36)
                            VStack(alignment: .leading) {
                                Text(suggestion.name)
                                Text(Numbers.display(suggestion.number)).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(onBubble ? "Bubble" : "Not on Bubble")
                                .font(.caption)
                                .foregroundStyle(onBubble ? Color.bubbleBlue : .secondary)
                        }
                    }
                    .foregroundStyle(.primary)
                    .disabled(!canAdd(suggestion.number))
                }
                .listStyle(.plain)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle) {
                        let name = groupName.trimmingCharacters(in: .whitespaces)
                        onDone(chosen, chosen.count > 1 && !name.isEmpty ? name : nil)
                        dismiss()
                    }
                    .disabled(chosen.isEmpty)
                }
            }
            .task(id: typed) {
                if let typed { await model.lookUp([typed]) }
            }
            .onAppear { focused = true }
        }
        .presentationDragIndicator(.visible)
    }

    /// Groups are Bubble only; a lone non-Bubble number gets its own thread.
    private func canAdd(_ number: PhoneNumber) -> Bool {
        if bubbleOnly || !chosen.isEmpty {
            return model.isOnBubble(number) && chosen.allSatisfy(model.isOnBubble)
        }
        return true
    }
}
