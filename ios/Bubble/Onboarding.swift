import BubbleCore
import Contacts
import SwiftUI
import UserNotifications

/// Enabling → contacts → notifications.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var askNotifications = false

    var body: some View {
        if model.profile == nil {
            EnableStep()
        } else if askNotifications {
            PermissionStep(
                symbol: "bell.badge.fill", title: "Turn on notifications",
                text: "So you know when a message or a call arrives.",
                skippable: true
            ) { allowed in
                if allowed {
                    _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
                }
                await model.graph.settings.update {
                    $0.notifications = allowed
                    $0.onboarded = true
                }
            }
        } else {
            PermissionStep(
                symbol: "person.crop.circle.fill", title: "Find your people",
                text: "Bubble uses your contacts to show names and who is on Bubble. Only phone numbers are sent to check, and they are not kept.",
                skippable: false
            ) { _ in
                _ = try? await CNContactStore().requestAccess(for: .contacts)
                await model.graph.contacts.refresh()
                askNotifications = true
            }
        }
    }
}

/// One button. No app may read an iPhone's number, so the phone calls Bubble once and the network tells the number.
/// Nobody types a number or a code.
private struct EnableStep: View {
    private enum Phase: Equatable { case checking, ready, calling, unavailable(BubbleError.Missing), unreachable }

    private struct NotPlaced: LocalizedError {
        var errorDescription: String? { "The call was not placed." }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var phase = Phase.checking
    @State private var problem: String?
    @State private var attempt: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "bubble.left.and.text.bubble.right.fill")
                .font(.system(size: 72))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            // No button: it could not work. Coming back to the app looks again.
            if case .unavailable(let missing) = phase {
                Text("Bubble can't be enabled yet")
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                Text(BubbleError.cannotEnable(missing).localizedDescription)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                Text("Enable Bubble").font(.largeTitle.bold())
                Text(phase == .calling
                     ? "When your iPhone asks, tap Call. Hang up after a few seconds and come back here."
                     : "Your iPhone makes one short call, and Bubble sees your number. Nobody answers, so it costs nothing.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                if let problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                Spacer()
                button
            }
            // Without a server there is no way to Settings.
            if Backend.isTestBuild, phase != .calling {
                #if TEST_BUILD
                TestBuildButtons(signsIn: true).font(.footnote)
                #endif
                SampleDataSwitch().font(.footnote)
            }
        }
        .padding(24)
        .animation(.spring(duration: 0.3), value: phase)
        .sensoryFeedback(.error, trigger: problem) { _, new in new != nil }
        // Also when coming back to the app: the gateway may be there by now.
        .task(id: scenePhase) {
            if scenePhase == .active, phase != .calling { await check() }
        }
    }

    @ViewBuilder private var button: some View {
        if phase == .calling {
            ProgressView("Finding your number…").padding(.vertical, 8)
            Button("Cancel") { attempt?.cancel() }
        } else {
            Button {
                if phase == .unreachable { Task { await check() } } else { enable() }
            } label: {
                Group {
                    if phase == .checking { ProgressView() } else { Text(phase == .unreachable ? "Try again" : "Enable").bold() }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(phase == .checking)
            Text("With two SIMs, your default line for calls is used.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func check() async {
        do {
            _ = try await model.graph.transport.enablingNumber()
            if phase == .unreachable { problem = nil }
            phase = .ready
        } catch BubbleError.cannotEnable(let missing) {
            problem = nil
            phase = .unavailable(missing)
        } catch {
            guard !Task.isCancelled else { return }
            problem = error.localizedDescription
            phase = .unreachable
        }
    }

    private func enable() {
        problem = nil
        phase = .calling
        attempt = Task {
            // The phone app comes to the front during the call; this keeps us waiting for the answer behind it.
            let time = BackgroundTime()
            defer { time.end() }
            do {
                try await detect()
            } catch is CancellationError {
                phase = .ready
            } catch BubbleError.cannotEnable(let missing) {
                phase = .unavailable(missing)
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
                phase = .ready
            }
        }
    }

    private func detect() async throws {
        let transport = model.graph.transport
        let detection = try await transport.startDetection()
        let finishing = Task { try await transport.finishDetection(detection) }
        try await withTaskCancellationHandler {
            // iOS asks before it calls. Codes such as *31# cannot be put in front: iOS refuses such links.
            if !Backend.useSampleData, let url = URL(string: "tel:\(detection.gateway.e164)"),
               await !UIApplication.shared.open(url) {
                finishing.cancel()
                throw NotPlaced()
            }
            try await finishing.value
        } onCancel: {
            finishing.cancel()
        }
    }
}

/// Asks iOS for the time it gives an app that goes to the back.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// My number is on another phone, which is asked whether it may move here.
struct WaitingView: View {
    var number: PhoneNumber
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView().controlSize(.large)
            Text("Waiting for your other phone").font(.title.bold()).multilineTextAlignment(.center)
            Text(Numbers.display(number, region: nil)).font(.title3)
            Text("Bubble is on for this number on another phone. Say yes there, and the number moves to this iPhone. Until then nothing arrives here.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Stop waiting", role: .destructive) { model.turnOff() }
        }
        .padding(24)
    }
}

private struct PermissionStep: View {
    var symbol: String
    var title: String
    var text: String
    var skippable: Bool
    var onDone: (Bool) async -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: symbol).font(.system(size: 72)).foregroundStyle(.tint)
            Text(title).font(.title.bold()).multilineTextAlignment(.center)
            Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary)
            Spacer()
            Button {
                Task { await onDone(true) }
            } label: {
                Text("Continue").bold().frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            if skippable {
                Button("Not now") { Task { await onDone(false) } }
            }
        }
        .padding(24)
    }
}
