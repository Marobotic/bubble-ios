import BubbleCore
import SwiftUI

struct ContactsView: View {
    @Environment(AppModel.self) private var model
    @State private var showingSettings = false
    @State private var adding: Contact?

    var body: some View {
        let sections = model.contacts.sections()
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if let profile = model.profile {
                        Button { showingSettings = true } label: {
                            HStack(spacing: 12) {
                                Avatar(name: profile.name, photo: profile.photo, size: 56)
                                VStack(alignment: .leading) {
                                    Text(profile.name.isEmpty ? "My card" : profile.name).font(.title3.weight(.semibold))
                                    Text(Numbers.display(profile.number)).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                    ForEach(sections) { section in
                        Section(section.letter) {
                            ForEach(section.contacts) { contact in
                                NavigationLink(value: Route.card(CardTarget(contactID: contact.id))) {
                                    HStack(spacing: 10) {
                                        Avatar(name: contact.name, photo: contact.photo, size: 36)
                                        Text(contact.name)
                                    }
                                }
                                .navigationLinkIndicatorVisibility(.hidden)
                                .contextMenu { BlockButtons(model: model, numbers: contact.numbers.compactMap(\.number), name: contact.name) }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .overlay(alignment: .trailing) {
                    IndexBar(letters: sections.map(\.letter)) { letter in
                        if let first = sections.first(where: { $0.letter == letter })?.contacts.first {
                            proxy.scrollTo(first.id, anchor: .top)
                        }
                    }
                }
            }
            .navigationTitle("Contacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { HalfSwitch(title: "Contacts") }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New contact", systemImage: "plus") { adding = Contact(givenName: "") }
                }
            }
            .navigationDestination(for: Route.self) { RouteView(route: $0) }
            .sheet(isPresented: $showingSettings) { SettingsView() }
            .sheet(item: $adding) { new in
                ContactEditor(contact: new) { saved in
                    model.perform { try await model.graph.contacts.save(saved) }
                }
                .ignoresSafeArea()
            }
        }
    }
}

/// The A–Z strip; tap or drag.
private struct IndexBar: View {
    var letters: [String]
    var onPick: (String) -> Void
    @State private var current = ""

    private let step: CGFloat = 16

    var body: some View {
        VStack(spacing: 0) {
            ForEach(letters, id: \.self) { letter in
                Text(letter)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 20, height: step)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            let index = Int(value.location.y / step)
            guard letters.indices.contains(index), letters[index] != current else { return }
            current = letters[index]
            onPick(current)
        }.onEnded { _ in current = "" })
        .sensoryFeedback(.selection, trigger: current)
        .accessibilityHidden(true)
    }
}

/// A person: actions, numbers, and the system editor.
struct ContactCardView: View {
    var target: CardTarget

    @Environment(AppModel.self) private var model
    @State private var editing: Contact?
    @State private var showingPhoto = false
    @Namespace private var photos

    private var contact: Contact? {
        model.contacts.first { $0.id == target.contactID }
            ?? target.number.flatMap { model.contacts.first(with: $0) }
    }

    private var number: PhoneNumber? {
        target.number ?? contact?.numbers.compactMap(\.number).first
    }

    private var numbers: [Contact.LabeledNumber] {
        contact?.numbers ?? target.number.map { [Contact.LabeledNumber(label: "phone", raw: $0.e164)] } ?? []
    }

    var body: some View {
        let name = contact?.name ?? target.number.map { Numbers.display($0) } ?? "Contact"
        List {
            Section {
                VStack(spacing: 8) {
                    Avatar(name: contact?.name ?? "", photo: contact?.photo, size: 120)
                        .zoomSource("portrait", in: photos)
                        .onTapGesture { showingPhoto = contact?.photo != nil }
                    Text(name).font(.title2.bold()).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                if let number {
                    HStack {
                        ActionButton(title: "Message", symbol: "message.fill") { model.openThread(with: [number]) }
                        ActionButton(title: model.isOnBubble(number) ? "Audio" : "Call", symbol: "phone.fill") { model.call(number) }
                        ActionButton(title: "Video", symbol: "video.fill") { model.call(number, video: true) }
                            .disabled(!model.isOnBubble(number))
                    }
                }
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            Section {
                ForEach(numbers, id: \.self) { entry in
                    Button {
                        if let number = entry.number { model.call(number) } else { model.openPhone(entry.address) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(entry.label).font(.footnote).foregroundStyle(.secondary)
                                Text(entry.number.map { Numbers.display($0) } ?? entry.raw).foregroundStyle(.tint)
                            }
                            Spacer()
                            if let number = entry.number, model.isOnBubble(number) {
                                Text("Bubble").font(.caption).foregroundStyle(Color.bubbleBlue)
                            }
                        }
                    }
                }
            }
            if let number, model.isOnBubble(number) {
                Section {
                    favourite(Favourite(number: number), "audio calls")
                    favourite(Favourite(number: number, video: true), "video calls")
                }
            }
            Section {
                Button(contact == nil ? "Create new contact" : "Edit contact") {
                    editing = contact ?? Contact(givenName: "", numbers: numbers)
                }
            }
            Section { BlockButtons(model: model, numbers: numbers.compactMap(\.number), name: name) }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.lookUp(numbers.compactMap(\.number)) }
        .fullScreenCover(isPresented: $showingPhoto) {
            if let photo = contact?.photo { PortraitView(photo: photo).zooms(from: "portrait", in: photos) }
        }
        .sheet(item: $editing) { original in
            ContactEditor(contact: original) { saved in
                model.perform { try await model.graph.contacts.save(saved) }
            }
            .ignoresSafeArea()
        }
    }

    private func favourite(_ entry: Favourite, _ kind: String) -> some View {
        let isOne = model.favourites.contains(entry)
        return Button(isOne ? "Remove from favourites (\(kind))" : "Add to favourites for \(kind)",
                      systemImage: isOne ? "star.slash" : "star") { model.toggle(entry) }
    }
}
