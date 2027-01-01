import BubbleCore
import PhotosUI
import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var picked: PhotosPickerItem?
    @State private var confirmingOff = false
    @AppStorage(WebRTCMedia.hevcKey) private var hevc = false
    @State private var path: [PrivacyPage] = Tour.shows("blocked") ? [.blocked] : Tour.shows("kept") ? [.blocked, .kept]
        : Tour.shows("kept-from") ? [.blocked, .kept, .from(SampleData.number(18))] : Tour.shows("linked") ? [.linked] : []

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    HStack(spacing: 12) {
                        PhotosPicker(selection: $picked, matching: .images) {
                            Avatar(name: name, photo: model.profile?.photo, size: 64)
                        }
                        .accessibilityLabel("Change my photo")
                        TextField("My name", text: $name)
                            .textContentType(.name)
                            .submitLabel(.done)
                            .onSubmit(saveName)
                    }
                }
                if let profile = model.profile {
                    Section {
                        LabeledContent(Numbers.display(profile.number), value: profile.confirmed ? "Confirmed" : "Not confirmed")
                        Button("Turn off Bubble for this number", role: .destructive) { confirmingOff = true }
                    } header: {
                        Text("My number")
                    } footer: {
                        if !profile.confirmed {
                            Text("Everything works. But an iPhone can't confirm a number by itself, because apps don't see its incoming calls. If another phone confirms this number, Bubble turns off here.")
                        }
                    }
                }
                Section {
                    Toggle("Send read receipts", isOn: Binding(
                        get: { model.settings?.sendReadReceipts ?? true },
                        set: { on in Task { await model.graph.settings.update { $0.sendReadReceipts = on } } }))
                    Toggle("Notifications", isOn: Binding(
                        get: { model.settings?.notifications ?? true },
                        set: { setNotifications($0) }))
                }
                Section("Privacy") {
                    NavigationLink(value: PrivacyPage.blocked) {
                        LabeledContent("Blocked", value: model.blocked.isEmpty ? "" : "\(model.blocked.count)")
                    }
                    if model.profile != nil {
                        NavigationLink("Linked devices", value: PrivacyPage.linked)
                    }
                }
                Section {
                    Picker("Video quality", selection: Binding(
                        get: { model.settings?.videoQuality ?? .auto },
                        set: { quality in Task { await model.graph.settings.update { $0.videoQuality = quality } } })) {
                        ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
                    }
                } header: {
                    Text("Calls")
                } footer: {
                    Text("Auto follows the network and saves mobile data. You can also change it during a call.")
                }
                if Backend.isTestBuild {
                    Section {
                        #if TEST_BUILD
                        TestBuildButtons()
                        #endif
                        SampleDataSwitch()
                        Toggle("Try H.265 in calls", isOn: $hevc)
                    } footer: {
                        Text("Only in test builds. Sample data shows the app with made-up people, without a server. H.265 needs this switch on both iPhones, from the next call on.")
                    }
                }
                Section {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                } header: {
                    Text("About")
                } footer: {
                    Text(Backend.useSampleData
                         ? "Running on sample data: nothing leaves this phone."
                         : "Messages and calls go between phones that have Bubble.")
                }
            }
            .navigationDestination(for: PrivacyPage.self) { $0.screen }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear { name = model.profile?.name ?? "" }
            .onDisappear(perform: saveName)
            .onChange(of: picked) { _, item in
                guard let item else { return }
                model.perform {
                    guard let data = try await item.loadTransferable(type: Data.self),
                          let image = UIImage(data: data) else { return }
                    // An avatar does not need more than 512 points.
                    let scale = min(1, 512 / max(image.size.width, image.size.height, 1))
                    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                    let small = await image.byPreparingThumbnail(ofSize: size)?.jpegData(compressionQuality: 0.8)
                    try await model.graph.transport.updateProfile(name: name, photo: small ?? data)
                }
            }
            .confirmationDialog("Turn off Bubble?", isPresented: $confirmingOff, titleVisibility: .visible) {
                Button("Turn off", role: .destructive) {
                    dismiss()
                    model.turnOff()
                }
            } message: {
                Text("People can no longer reach this number on Bubble.")
            }
        }
        .presentationDragIndicator(.visible)
    }

    private func saveName() {
        let new = name.trimmingCharacters(in: .whitespaces)
        guard let profile = model.profile, new != profile.name else { return }
        model.perform { try await model.graph.transport.updateProfile(name: new, photo: profile.photo) }
    }

    private func setNotifications(_ on: Bool) {
        Task {
            if on {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
            }
            await model.graph.settings.update { $0.notifications = on }
        }
    }
}

/// Test builds only.
struct SampleDataSwitch: View {
    @State private var confirming = false

    var body: some View {
        Button(Backend.useSampleData ? "Leave sample data" : "Look around with sample data") { confirming = true }
            .confirmationDialog("Bubble closes. Open it again to go on.", isPresented: $confirming, titleVisibility: .visible) {
                Button("Close Bubble") { Backend.switchSampleData() }
            }
    }
}
