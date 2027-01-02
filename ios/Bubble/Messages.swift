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
    private enum Filter: String, CaseIterable {
        case all = "All messages", unread = "Unread", unknown = "Unknown senders"
    }

    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var found: [Message] = []
    @State private var filter = Filter.all
    @State private var editMode = EditMode.inactive
    @State private var selected: Set<String> = []
    @State private var composing = false
    @State private var showingSettings = false

    private var isEditing: Bool { editMode == .active }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.messagesPath) {
            List(selection: Binding(get: { selected }, set: { if isEditing { selected = $0 } })) {
                if query.isEmpty {
                    if !pinned.isEmpty && !isEditing {
                        PinnedRow(threads: pinned, menu: menu)
                    }
                    ForEach(isEditing ? shown : shown.filter { !$0.pinned || filter != .all }) { row($0) }
                } else {
                    results
                }
            }
            .listStyle(.plain)
            .overlay { if query.isEmpty && shown.isEmpty { empty } }
            .environment(\.editMode, $editMode)
            .navigationTitle("Messages")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search")
            .task(id: query) { found = await model.graph.threads.search(query) }
            .toolbar { toolbar }
            .navigationDestination(for: Route.self) { RouteView(route: $0) }
            .sheet(isPresented: $showingSettings) { SettingsView() }
            .sheet(isPresented: $composing) {
                RecipientPicker(title: "New message", actionTitle: "Chat", asksGroupName: true) { numbers, name in
                    model.openThread(with: numbers, groupName: name)
                }
            }
            .onAppear {
                if let screen = Tour.screen, ["settings", "blocked", "kept", "kept-from", "linked"].contains(screen) { showingSettings = true }
                if Tour.shows("compose") { composing = true }
            }
        }
    }

    // MARK: What is shown

    private var conversations: [ChatThread] {
        model.threads.filter { $0.isGroup || $0.lastMessage != nil }
    }

    private var pinned: [ChatThread] { filter == .all ? conversations.filter(\.pinned) : [] }

    private var shown: [ChatThread] {
        switch filter {
        case .all: return conversations
        case .unread: return conversations.filter { $0.unread > 0 }
        case .unknown:
            return conversations.filter { thread in
                !thread.isGroup && thread.members.allSatisfy { model.contacts.first(with: $0) == nil }
            }
        }
    }

    @ViewBuilder private var empty: some View {
        switch filter {
        case .all: ContentUnavailableView("No messages", systemImage: "bubble.left.and.bubble.right")
        case .unread: ContentUnavailableView("Nothing unread", systemImage: "checkmark.message")
        case .unknown: ContentUnavailableView("No unknown senders", systemImage: "person.crop.circle.badge.questionmark")
        }
    }

    @ViewBuilder private var results: some View {
        let matches = conversations.filter { model.contacts.title(of: $0).localizedCaseInsensitiveContains(query) }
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

    // MARK: Controls

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(isEditing ? "Done" : "Edit") {
                withAnimation(.spring(duration: 0.3)) {
                    selected = []
                    editMode = isEditing ? .inactive : .active
                }
            }
        }
        ToolbarItem(placement: .principal) { HalfSwitch(title: "Messages") }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("Show", selection: $filter.animation()) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue) }
                }
                Divider()
                Button("Settings", systemImage: "gearshape") { showingSettings = true }
            } label: {
                Label("Filter", systemImage: "line.3.horizontal.decrease")
                    .foregroundStyle(filter == .all ? Color.primary : Color.bubbleBlue)
            }
        }
        if isEditing {
            ToolbarItemGroup(placement: .bottomBar) {
                Button(selected.isEmpty ? "Read all" : "Read") { markSelectedRead() }
                Spacer()
                Button("Delete", role: .destructive) { deleteSelected() }.disabled(selected.isEmpty)
            }
        } else if #available(iOS 26.0, *) {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(.fixed, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) { composeButton }
        } else {
            ToolbarItem(placement: .topBarTrailing) { composeButton }
        }
    }

    private var composeButton: some View {
        Button("New message", systemImage: "square.and.pencil") { composing = true }
    }

    private func markSelectedRead() {
        let ids = selected.isEmpty ? conversations.filter { $0.unread > 0 }.map(\.id) : Array(selected)
        Task {
            for id in ids { await model.graph.threads.markRead(id, sendReceipt: model.settings?.sendReadReceipts == true) }
            withAnimation { editMode = .inactive }
        }
    }

    private func deleteSelected() {
        let ids = selected
        Task {
            for id in ids { await model.graph.threads.deleteThread(id) }
            withAnimation { editMode = .inactive }
        }
    }

    // MARK: Rows

    private func row(_ thread: ChatThread) -> some View {
        NavigationLink(value: Route.thread(thread.id)) {
            ThreadRow(thread: thread)
        }
        .navigationLinkIndicatorVisibility(.hidden)
        .tag(thread.id)
        .listRowInsets(EdgeInsets(top: 14, leading: 8, bottom: 14, trailing: 16))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 72 }
        .contextMenu { menu(thread) }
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
            readButton(thread).tint(.blue)
            pinButton(thread).tint(.orange)
        }
    }

    private func readButton(_ thread: ChatThread) -> some View {
        Button(thread.unread > 0 ? "Read" : "Unread", systemImage: thread.unread > 0 ? "message" : "message.badge") {
            Task {
                if thread.unread > 0 {
                    await model.graph.threads.markRead(thread.id, sendReceipt: model.settings?.sendReadReceipts == true)
                } else {
                    await model.graph.threads.markUnread(thread.id)
                }
            }
        }
    }

    private func pinButton(_ thread: ChatThread) -> some View {
        Button(thread.pinned ? "Unpin" : "Pin", systemImage: thread.pinned ? "pin.slash" : "pin") {
            Task { await model.graph.threads.setPinned(!thread.pinned, threadID: thread.id) }
        }
    }

    private func menu(_ thread: ChatThread) -> AnyView {
        AnyView(Group {
            readButton(thread)
            pinButton(thread)
            Button(thread.muted ? "Unmute" : "Mute", systemImage: thread.muted ? "bell" : "bell.slash") {
                Task { await model.graph.threads.setMuted(!thread.muted, threadID: thread.id) }
            }
            if !thread.isGroup { BlockButtons(model: model, numbers: thread.members, name: model.contacts.title(of: thread)) }
            Button("Delete", systemImage: "trash", role: .destructive) {
                Task { await model.graph.threads.deleteThread(thread.id) }
            }
        })
    }
}

/// Pinned conversations: large pictures, centred, with the name under them.
private struct PinnedRow: View {
    var threads: [ChatThread]
    var menu: (ChatThread) -> AnyView
    @Environment(AppModel.self) private var model

    var body: some View {
        let columns = min(threads.count, 3)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns), spacing: 18) {
            ForEach(threads) { thread in
                let title = model.contacts.title(of: thread)
                Button {
                    model.messagesPath.append(.thread(thread.id))
                } label: {
                    VStack(spacing: 8) {
                        Avatar(name: title, photo: model.photo(of: thread), size: 95, isGroup: thread.isGroup)
                            .overlay(alignment: .topTrailing) {
                                if thread.unread > 0 {
                                    Circle().fill(Color.bubbleBlue).frame(width: 18, height: 18)
                                        .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 3))
                                }
                            }
                        Text(title).font(.footnote).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { menu(thread) }
                .accessibilityLabel(title + (thread.unread > 0 ? ", unread" : ""))
            }
        }
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }
}

private struct ThreadRow: View {
    var thread: ChatThread
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let title = model.contacts.title(of: thread)
        HStack(spacing: 9) {
            Circle()
                .fill(thread.unread > 0 ? Color.bubbleBlue : .clear)
                .frame(width: 9, height: 9)
                .accessibilityLabel(thread.unread > 0 ? "Unread" : "")
            Avatar(name: title, photo: model.photo(of: thread), size: 45, isGroup: thread.isGroup)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title).font(.headline).lineLimit(1)
                    if thread.muted { Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.secondary) }
                    if thread.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
                    if !thread.isGroup && model.isBlocked(thread.members) {
                        Image(systemName: "hand.raised.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Blocked")
                    }
                    Spacer(minLength: 8)
                    if !typeSize.isAccessibilitySize {
                        Text(thread.lastActivity.listLabel).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }
                if typeSize.isAccessibilitySize {
                    Text(thread.lastActivity.listLabel).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(thread.lastMessage?.preview ?? "No messages yet")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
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
