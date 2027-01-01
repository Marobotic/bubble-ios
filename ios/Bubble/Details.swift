import BubbleCore
import SwiftUI

/// Conversation details: who, call buttons, mute, shared photos, group management.
struct DetailsView: View {
    let threadID: String

    @Environment(AppModel.self) private var model
    @State private var messages: [Message] = []
    @State private var name = ""
    @State private var adding = false
    @State private var confirmingLeave = false
    @State private var viewing: Attachment?
    @Namespace private var photos

    private var media: [Attachment] {
        messages.flatMap(\.attachments).filter { $0.kind == .photo || $0.kind == .video }
    }

    var body: some View {
        List {
            if let thread = model.thread(threadID) {
                header(thread)
                if thread.isGroup {
                    if !thread.left { group(thread) }
                } else if let number = thread.members.first {
                    NavigationLink("Contact card", value: Route.card(CardTarget(number: number)))
                }
                Section {
                    Toggle("Mute", isOn: Binding(
                        get: { thread.muted },
                        set: { muted in Task { await model.graph.threads.setMuted(muted, threadID: threadID) } }))
                }
                if !thread.isGroup {
                    Section { BlockButtons(model: model, numbers: thread.members, name: model.contacts.title(of: thread)) }
                }
                if !media.isEmpty {
                    Section("Photos") {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                            ForEach(media) { item in
                                MediaThumbnail(attachment: item)
                                    .aspectRatio(1, contentMode: .fit)
                                    .contentShape(Rectangle())
                                    .onTapGesture { viewing = item }
                                    .zoomSource(item.id, in: photos)
                            }
                        }
                        .listRowInsets(EdgeInsets())
                    }
                }
            }
        }
        .navigationTitle("Details")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { name = model.thread(threadID)?.groupName ?? "" }
        .task {
            for await value in model.graph.threads.messages(in: threadID) { messages = value }
        }
        .fullScreenCover(item: $viewing) { MediaViewer(items: media, selection: $0.id, space: photos) }
        .sheet(isPresented: $adding) {
            RecipientPicker(title: "Add people", actionTitle: "Add", bubbleOnly: true,
                            exclude: model.thread(threadID)?.members ?? []) { numbers, _ in
                model.perform { try await model.graph.threads.addMembers(numbers, to: threadID) }
            }
        }
        .confirmationDialog("Leave this group?", isPresented: $confirmingLeave, titleVisibility: .visible) {
            Button("Leave group", role: .destructive) {
                model.perform {
                    try await model.graph.threads.leaveGroup(threadID)
                    model.messagesPath = []
                }
            }
        }
    }

    private func header(_ thread: ChatThread) -> some View {
        let title = model.contacts.title(of: thread)
        return Section {
            VStack(spacing: 8) {
                Avatar(name: title, photo: model.photo(of: thread), size: 112, isGroup: thread.isGroup)
                Text(title).font(.title2.bold()).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            if !thread.isGroup, let number = thread.members.first {
                HStack {
                    ActionButton(title: thread.bubbleAvailable ? "Audio" : "Call", symbol: "phone.fill") { model.call(number) }
                    if thread.bubbleAvailable {
                        ActionButton(title: "Video", symbol: "video.fill") { model.call(number, video: true) }
                    }
                }
            }
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder private func group(_ thread: ChatThread) -> some View {
        Section("Group name") {
            TextField("Name", text: $name)
                .submitLabel(.done)
                .onSubmit {
                    model.perform { try await model.graph.threads.renameGroup(threadID, to: name.trimmingCharacters(in: .whitespaces)) }
                }
        }
        Section("\(thread.members.count + 1) people") {
            Text("You")
            ForEach(thread.members) { number in
                NavigationLink(value: Route.card(CardTarget(number: number))) {
                    HStack {
                        Avatar(name: model.contacts.displayName(number), photo: model.contacts.first(with: number)?.photo, size: 32)
                        Text(model.contacts.displayName(number))
                    }
                }
            }
            Button("Add people", systemImage: "person.badge.plus") { adding = true }
            Button("Leave group", role: .destructive) { confirmingLeave = true }
        }
    }
}
