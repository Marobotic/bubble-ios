#if TEST_BUILD
import AVFoundation
import BubbleCore
import BubbleNet
import SwiftUI

// Not compiled into the store's app.

/// Signing in on a server for development, which believes any number. For a phone that cannot enable the real way: signed
/// without App Attest, or on a server without a phone to call.
struct TestSignInView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = "+"
    @State private var busy = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var number: PhoneNumber? { text.filter(\.isNumber).count >= 7 ? Numbers.normalize(text) : nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("+1 415 555 0100", text: $text)
                        .keyboardType(.phonePad)
                        .focused($focused)
                        .disabled(busy)
                } header: {
                    Text("Number")
                } footer: {
                    Text("With the country code. The test server believes any number, so take one that no other phone uses there. Not the one of the phone you want to call.")
                }
                Section {
                    Button(action: signIn) {
                        HStack {
                            Text(number.map { "Sign in as \(Numbers.display($0, region: nil))" } ?? "Sign in")
                            Spacer()
                            if busy { ProgressView() }
                        }
                    }
                    .disabled(number == nil || busy)
                } footer: {
                    if let problem { Text(problem).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Test server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear { focused = true }
        }
    }

    private func signIn() {
        guard let number, let client = Runtime.shared.testClient else { return }
        busy = true
        problem = nil
        Task {
            // Asked now, and not over the first call that rings.
            _ = await AVAudioApplication.requestRecordPermission()
            _ = await AVCaptureDevice.requestAccess(for: .video)
            do {
                try await client.signInForTesting(number)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
            busy = false
        }
    }
}

/// What is going on, for somebody without Xcode.
struct DiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    private struct Row: Identifiable {
        let id: String
        let value: String
    }

    @State private var rows: [Row] = []
    @State private var problems: [Problems.Entry] = []

    private var text: String {
        (rows.map { "\($0.id): \($0.value)" } + ["Problems, newest first:"] + problems.map(line)).joined(separator: "\n")
    }

    private func line(_ entry: Problems.Entry) -> String {
        "\(entry.last.formatted(date: .omitted, time: .standard)) \(entry.what)" + (entry.count > 1 ? " (\(entry.count) times)" : "")
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.id).font(.footnote).foregroundStyle(.secondary)
                            Text(row.value).textSelection(.enabled)
                        }
                    }
                } footer: {
                    Text("Without a push token nothing arrives while Bubble is closed or the iPhone is locked. While it is open, the screen stays on. If the server does not answer: same Wi-Fi? And Settings, Privacy & Security, Local Network, Bubble on?")
                }
                Section("Problems, newest first") {
                    if problems.isEmpty { Text("None").foregroundStyle(.secondary) }
                    ForEach(problems, id: \.what) { Text(line($0)).font(.footnote).textSelection(.enabled) }
                }
            }
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Copy") { UIPasteboard.general.string = text } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                while !Task.isCancelled {
                    rows = await Runtime.shared.diagnostics().map { Row(id: $0.key, value: $0.value) }
                    problems = Problems.shared.list
                    #if DEBUG
                    if Tour.lan != nil { try? text.write(toFile: NSTemporaryDirectory() + "lan.txt", atomically: true, encoding: .utf8) }
                    #endif
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
    }
}

/// The ways in that a test build has besides the real one.
struct TestBuildButtons: View {
    var signsIn = false
    @State private var signingIn = false
    @State private var showing = false

    var body: some View {
        if signsIn && !Backend.useSampleData { Button("Sign in on a test server") { signingIn = true }.sheet(isPresented: $signingIn) { TestSignInView() } }
        Button("Diagnostics") { showing = true }.sheet(isPresented: $showing) { DiagnosticsView() }
    }
}

#if DEBUG
/// The build signs in on a small server of its own, over plain http by address: `simctl launch booted dev.marobotic.bubble -lan 14155550100`.
struct LanCheck: View {
    var body: some View {
        DiagnosticsView().task {
            guard let number = Tour.lan.flatMap({ PhoneNumber(e164: "+" + $0) }), let client = Runtime.shared.testClient else { return }
            // On a build machine the first requests of a new simulator can take longer than they may.
            for _ in 0..<5 where client.number == nil {
                do { try await client.signInForTesting(number) } catch { Problems.shared.note("Test sign-in", error) }
            }
        }
    }
}
#endif
#endif
