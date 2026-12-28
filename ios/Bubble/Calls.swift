import BubbleCore
import SwiftUI

struct CallsView: View {
    @Environment(AppModel.self) private var model
    @State private var missedOnly = false
    @State private var path: [Route] = []

    var body: some View {
        let runs = model.callLog.filter { !missedOnly || $0.missed }.runs()
        NavigationStack(path: $path) {
            List {
                if !model.favourites.isEmpty && !missedOnly {
                    FavouritesRow()
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                }
                Section {
                    ForEach(runs) { run in
                        CallRow(run: run) { path.append(.card(CardTarget(number: run.latest.number))) }
                            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 54 }
                            .contextMenu {
                                BlockButtons(model: model, numbers: [run.latest.number], name: model.contacts.displayName(run.latest.number), call: true)
                            }
                    }
                    .onDelete { offsets in
                        let entries = offsets.flatMap { runs[$0].entries }
                        Task { for entry in entries { await model.graph.calls.deleteLogEntry(entry.id) } }
                    }
                } header: {
                    Text(missedOnly ? "Missed" : "Recents")
                        .font(.title3.weight(.semibold))
                        // The header's own style is grey.
                        .foregroundStyle(Color.primary)
                        .textCase(nil)
                }
                .listSectionSeparator(.hidden, edges: .top)
            }
            .listStyle(.plain)
            .overlay {
                if runs.isEmpty { ContentUnavailableView(missedOnly ? "No missed calls" : "No calls yet", systemImage: "phone") }
            }
            .navigationTitle("Calls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .principal) { HalfSwitch(title: "Calls") }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Show", selection: $missedOnly.animation()) {
                            Text("All calls").tag(false)
                            Text("Missed").tag(true)
                        }
                    } label: {
                        Label("Filter", systemImage: "line.3.horizontal.decrease")
                            .foregroundStyle(missedOnly ? Color.bubbleBlue : Color.primary)
                    }
                }
            }
            .navigationDestination(for: Route.self) { RouteView(route: $0) }
            .onAppear { model.sawCalls() }
        }
    }
}

/// Tall cards; a tap calls at once, the way the card says.
private struct FavouritesRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                ForEach(model.favourites) { favourite in
                    let contact = model.contacts.first(with: favourite.number)
                    let name = contact?.givenName ?? Numbers.display(favourite.number)
                    Button {
                        model.call(favourite.number, video: favourite.video)
                    } label: {
                        VStack(spacing: 8) {
                            picture(contact)
                            Label(name, systemImage: favourite.video ? "video.fill" : "phone.fill")
                                .labelStyle(KindAndName())
                        }
                        .frame(width: 81)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(favourite.video ? "Video call" : "Call") \(name)")
                    .contextMenu {
                        Button("Remove from favourites", systemImage: "star.slash", role: .destructive) { model.toggle(favourite) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder private func picture(_ contact: Contact?) -> some View {
        let card = RoundedRectangle(cornerRadius: 22, style: .continuous)
        Group {
            if let photo = contact?.photo, let image = UIImage(data: photo) {
                Color.clear.overlay { Image(uiImage: image).resizable().scaledToFill() }
            } else {
                Avatar(name: contact?.name ?? "", size: 48)
            }
        }
        .frame(width: 81, height: 122)
        .background(Color(.secondarySystemFill), in: card)
        .clipShape(card)
    }

    private struct KindAndName: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 3) {
                configuration.icon.font(.system(size: 9)).foregroundStyle(.secondary)
                configuration.title.font(.caption).lineLimit(1)
            }
        }
    }
}

private struct CallRow: View {
    var run: CallRun
    var onOpen: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let call = run.latest
        let name = model.contacts.displayName(call.number)
        HStack(spacing: 9) {
            Avatar(name: name, photo: model.contacts.first(with: call.number)?.photo, size: 45)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline).lineLimit(1).foregroundStyle(call.missed ? Color.red : Color.primary)
                if typeSize.isAccessibilitySize { date(call) }
                HStack(spacing: 4) {
                    Image(systemName: call.direction == .outgoing ? "arrow.up.right" : "arrow.down.left").font(.caption.weight(.semibold))
                    Text((call.video ? "Bubble Video" : "Bubble Audio") + (run.entries.count > 1 ? " (\(run.entries.count))" : ""))
                        .font(.subheadline)
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if !typeSize.isAccessibilitySize { date(call) }
            Button {
                model.call(call.number, video: call.video)
            } label: {
                Image(systemName: call.video ? "video.fill" : "phone.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(Color.bubbleBlue)
                    .frame(width: 40, height: 40)
                    .background(Color(.secondarySystemFill), in: Circle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(call.video ? "Video call" : "Call")
        }
        .frame(minHeight: 74)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Details", onOpen)
    }

    private func date(_ call: CallLogEntry) -> some View {
        Text(call.date.listLabel).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
    }
}

/// The round search button of the phone half: people, and calls with them.
struct PhoneSearchView: View {
    @Binding var query: String
    @Environment(AppModel.self) private var model
    @State private var path: [Route] = []

    var body: some View {
        let people = query.isEmpty ? [] : model.contacts.matching(query)
        let numbers = Set(people.flatMap { $0.numbers.compactMap(\.number) })
        let calls = query.isEmpty ? [] : model.callLog.filter { numbers.contains($0.number) }.runs()
        NavigationStack(path: $path) {
            List {
                if !people.isEmpty {
                    Section("Contacts") {
                        ForEach(people) { contact in
                            NavigationLink(value: Route.card(CardTarget(contactID: contact.id))) {
                                HStack(spacing: 10) {
                                    Avatar(name: contact.name, photo: contact.photo, size: 40)
                                    Text(contact.name)
                                }
                            }
                        }
                    }
                }
                if !calls.isEmpty {
                    Section("Calls") {
                        ForEach(calls) { run in CallRow(run: run) { path.append(.card(CardTarget(number: run.latest.number))) } }
                    }
                }
            }
            .listStyle(.plain)
            .overlay {
                if query.isEmpty {
                    ContentUnavailableView("Search", systemImage: "magnifyingglass", description: Text("People and calls"))
                } else if people.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Route.self) { RouteView(route: $0) }
        }
    }
}
