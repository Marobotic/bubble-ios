import AVFoundation
import BubbleCore
import SwiftUI

// Settings → Linked devices: browsers that use Bubble through this iPhone (contract §5.7).

struct LinkedDevicesView: View {
    @Environment(AppModel.self) private var model
    /// nil until the server has answered.
    @State private var browsers: [LinkedBrowser]?
    @State private var problem: String?
    @State private var typed = ""
    @State private var scanning = false
    /// Scanned, and asked about once the camera page is gone.
    @State private var scanned: LinkCode?
    @State private var asking: LinkCode?
    @State private var unlinking: LinkedBrowser?

    var body: some View {
        List {
            Section {
                Button("Scan QR code", systemImage: "qrcode.viewfinder") { scanning = true }
            } footer: {
                Text("Open Bubble Web on a computer and scan the code it shows. Bubble stays connected while you use it there, also with this iPhone locked, which takes some battery. Don’t swipe Bubble away. SMS and phone calls stay on the iPhone.")
            }
            Section("Or type the code under it") {
                TextField("XXXX-XXXX", text: $typed)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                    .onSubmit { asking = LinkCode(typed: typed) }
                Button("Continue") { asking = LinkCode(typed: typed) }
                    .disabled(LinkCode(typed: typed) == nil)
            }
            Section("Linked browsers") {
                if let browsers {
                    if browsers.isEmpty { Text("None").foregroundStyle(.secondary) }
                    ForEach(browsers) { browser in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(browser.name)
                                Text(lastSeen(browser)).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Unlink", role: .destructive) { unlinking = browser }.buttonStyle(.borderless)
                        }
                    }
                } else if let problem {
                    Text(problem).foregroundStyle(.secondary)
                    Button("Try again") { Task { await load() } }
                } else {
                    ProgressView()
                }
            }
        }
        .navigationTitle("Linked devices")
        .navigationBarTitleDisplayMode(.inline)
        .backButton()
        .refreshable { await load() }
        // The first value comes at once, then one whenever a browser connects or goes.
        .task {
            for await _ in model.graph.transport.onlineBrowsers() { await load() }
        }
        .fullScreenCover(isPresented: $scanning, onDismiss: {
            asking = scanned
            scanned = nil
        }) {
            ScanPage { scanned = $0 }
        }
        .sheet(item: $asking) { code in
            LinkConfirmation(code: code) {
                typed = ""
                Task { await load() }
            }
        }
        .confirmationDialog("Unlink \(unlinking?.name ?? "")?", isPresented: Binding(get: { unlinking != nil }, set: { if !$0 { unlinking = nil } }),
                            titleVisibility: .visible, presenting: unlinking) { browser in
            Button("Unlink", role: .destructive) {
                model.perform {
                    try await model.graph.transport.unlinkBrowser(browser.id)
                    await load()
                }
            }
        } message: { _ in
            Text("Bubble is signed out in that browser.")
        }
    }

    private func load() async {
        do {
            browsers = try await model.graph.transport.linkedBrowsers()
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func lastSeen(_ browser: LinkedBrowser) -> String {
        if browser.online == true { return "Connected" }
        guard let seen = browser.lastSeen else { return "Not connected" }
        return "Last used \(Date(timeIntervalSince1970: Double(seen) / 1000).listLabel)"
    }
}

/// Nothing is linked before this is confirmed: a code alone does not say whose browser it is.
private struct LinkConfirmation: View {
    var code: LinkCode
    var linked: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "laptopcomputer").font(.system(size: 48)).foregroundStyle(Color.bubbleBlue)
                    .accessibilityHidden(true)
                Text("Link this browser?").font(.title2.bold())
                Text("It can read and send your Bubble messages, make Bubble calls as you, and see your contacts and recent calls, until you unlink it. Only link your own computer, or one you trust.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                if let problem { Text(problem).multilineTextAlignment(.center).foregroundStyle(.red) }
                Button(action: link) {
                    Group {
                        if busy { ProgressView() } else { Text("Link device") }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(busy)
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
            }
            .padding(24)
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(busy)
    }

    private func link() {
        busy = true
        problem = nil
        Task {
            do {
                _ = try await model.graph.transport.linkBrowser(code)
                linked()
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
            busy = false
        }
    }
}

/// The camera, looking for the code on the computer's screen.
private struct ScanPage: View {
    var found: (LinkCode) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    /// nil while iOS is asking.
    @State private var allowed: Bool?
    @State private var wrong = false

    var body: some View {
        NavigationStack {
            Group {
                if allowed == true {
                    QRScanner { text in
                        guard let code = LinkCode(qr: text) else {
                            wrong = true
                            return false
                        }
                        found(code)
                        dismiss()
                        return true
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .accessibilityLabel("Camera, looking for the QR code")
                    .overlay(alignment: .bottom) {
                        Text(wrong ? "That isn't a Bubble Web code." : "Point the camera at the code on your computer.")
                            .padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .padding()
                    }
                } else if allowed == false {
                    ContentUnavailableView {
                        Label("No camera access", systemImage: "camera.fill")
                    } description: {
                        Text("Allow the camera for Bubble in Settings, or go back and type the code.")
                    } actions: {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                } else {
                    Color.clear
                }
            }
            .navigationTitle("Scan QR code")
            .navigationBarTitleDisplayMode(.inline)
            .backButton()
            .task { allowed = await AVCaptureDevice.requestAccess(for: .video) }
        }
    }
}

private struct QRScanner: UIViewRepresentable {
    /// True when the text was what we look for: nothing more is read after that.
    var read: (String) -> Bool

    final class Viewfinder: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        var read: (String) -> Bool
        let session = AVCaptureSession()
        /// Starting and stopping block the thread they run on.
        private let queue = DispatchQueue(label: "bubble.scanner")
        private var done = false

        init(read: @escaping (String) -> Bool) { self.read = read }

        func start() {
            queue.async { [session] in
                session.beginConfiguration()
                let output = AVCaptureMetadataOutput()
                if let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
                   session.canAddInput(input), session.canAddOutput(output) {
                    session.addInput(input)
                    session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    output.metadataObjectTypes = [.qr]
                }
                session.commitConfiguration()
                session.startRunning()
            }
        }

        func stop() {
            queue.async { [session] in session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !done, let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            done = read(text)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(read: read) }

    func makeUIView(context: Context) -> Viewfinder {
        let view = Viewfinder()
        if let layer = view.layer as? AVCaptureVideoPreviewLayer {
            layer.session = context.coordinator.session
            layer.videoGravity = .resizeAspectFill
        }
        context.coordinator.start()
        return view
    }

    func updateUIView(_ view: Viewfinder, context: Context) { context.coordinator.read = read }

    static func dismantleUIView(_ view: Viewfinder, coordinator: Coordinator) { coordinator.stop() }
}

private extension View {
    /// "← Back" at the top left; Escape on a keyboard does the same.
    func backButton() -> some View { modifier(BackButton()) }
}

private struct BackButton: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        Label("Back", systemImage: "arrow.left").labelStyle(.titleAndIcon)
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
    }
}
