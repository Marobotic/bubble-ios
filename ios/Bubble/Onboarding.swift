import AudioToolbox
import BubbleCore
import BubbleNet
import CallKit
import Contacts
import CoreTelephony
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
                LocalNetwork.ask()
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
                let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                guard status != .notDetermined else { return askNotifications = true }
                // Answered before the call.
                LocalNetwork.ask()
                await model.graph.settings.update {
                    $0.notifications = status != .denied
                    $0.onboarded = true
                }
            }
        }
    }
}

/// One button. No app may read an iPhone's number, so the phone calls Bubble once and the network tells the number.
/// Nobody types a number or a code.
private struct EnableStep: View {
    private enum Phase: Equatable {
        case checking, ready, unavailable(BubbleError.Missing), unreachable
        /// Tapped, and Apple has not said yet that this is a real iPhone.
        case proving
        /// iOS asks, or the call is up.
        case calling

        var isTrying: Bool { self == .proving || self == .calling }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var countries: EnablingCountries?
    @State private var phase = Tour.shows("enable-proving") ? Phase.proving : Tour.shows("enable-calling") ? .calling : .checking
    /// Whether a notification can say how it went.
    @State private var tells = true
    /// Until when Apple's answer counts that is here already.
    @State private var proven: Date?
    @State private var problem: String?
    @State private var attempt: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 16) {
            // Without a server there is no way to Settings. Up here, away from the buttons: one of them closes Bubble.
            if Backend.isTestBuild {
                VStack(spacing: 12) {
                    #if TEST_BUILD
                    TestBuildButtons(signsIn: true)
                    #endif
                    SampleDataSwitch()
                }
                .font(.footnote)
                .opacity(phase.isTrying ? 0 : 1)
                .disabled(phase.isTrying)
            }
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
                Text(words)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                if let countries, countries.asks, !phase.isTrying { choice(countries) }
                if let problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                Spacer()
                // Without a country there is no number to call.
                if phase != .ready || countries?.chosen != nil { button }
            }
        }
        .padding(24)
        .animation(.spring(duration: 0.3), value: phase)
        .sensoryFeedback(.error, trigger: problem) { _, new in new != nil }
        // Also when coming back to the app: the gateway, or the country, may be there by now.
        .task(id: scenePhase) {
            if scenePhase == .active, !phase.isTrying { await check() }
        }
        .task(id: canPrepare) {
            if canPrepare { await prepare() }
        }
    }

    private var canPrepare: Bool { scenePhase == .active && phase == .ready && countries?.chosen != nil }

    private func choice(_ countries: EnablingCountries) -> some View {
        let rows = VStack(spacing: 0) {
            ForEach(countries.served, id: \.self) { country in
                let isChosen = country == countries.chosen
                Button { self.countries?.choose(country) } label: {
                    HStack {
                        Text(EnablingCountries.name(country)).foregroundStyle(Color.primary)
                        Spacer()
                        if isChosen { Image(systemName: "checkmark").bold() }
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(isChosen ? .isSelected : [])
                if country != countries.served.last { Divider().padding(.leading, 16) }
            }
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Which country is your SIM from?")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
            ViewThatFits(in: .vertical) {
                rows
                ScrollView { rows }
            }
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var words: String {
        switch phase {
        case .proving: "Checking this iPhone with Apple… This takes up to a minute, and only the first time."
        case .calling: "When your iPhone asks, tap Call. Nobody answers. " + (tells ? "Bubble tells you when you can hang up." : "Hang up after a few seconds and come back here.")
        case .ready where countries?.chosen == nil:
            if let region = countries?.region { "Bubble is not available on iPhone in \(EnablingCountries.name(region)) yet." } else { "Your iPhone makes one short call, and Bubble sees your number." }
        default: "Your iPhone makes one short call, and Bubble sees your number. Nobody answers, so it costs nothing. A notification tells you when to hang up."
        }
    }

    @ViewBuilder private var button: some View {
        // Both looks have the same two rows, so that a second tap on Cancel meets only words.
        if phase.isTrying {
            ProgressView(phase == .proving ? "Checking this iPhone…" : "Finding your number…").frame(minHeight: 50)
            Button("Cancel") {
                attempt?.cancel()
                phase = .ready
            }
            .frame(minHeight: 50)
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
            .frame(minHeight: 50)
            .disabled(phase == .checking)
            Text("With two lines your iPhone asks which one to call from. That line's number becomes your Bubble number.")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(minHeight: 50)
        }
    }

    private func check() async {
        do {
            let served = try await model.graph.transport.enablingCountries()
            guard !phase.isTrying else { return }
            countries = EnablingCountries(served: served, region: Locale.current.region?.identifier, chosen: countries?.chosen)
            if phase == .unreachable { problem = nil }
            phase = .ready
        } catch BubbleError.cannotEnable(let missing) {
            guard !phase.isTrying else { return }
            problem = nil
            phase = .unavailable(missing)
        } catch {
            guard !Task.isCancelled, !phase.isTrying else { return }
            problem = error.localizedDescription
            phase = .unreachable
        }
    }

    /// Apple's answer is there before the tap, and stays fresh while the screen is open.
    private func prepare() async {
        // shortcut: five times, about six minutes: a phone that lies here with its screen on must not ask Apple for ever. After that the tap waits.
        for _ in 0..<5 {
            let until = await model.graph.transport.prepareDetection()
            guard let until, !Task.isCancelled else { return }
            proven = until
            do { try await Task.sleep(for: .seconds(max(1, until.timeIntervalSinceNow - BubbleClient.renewal))) } catch { return }
        }
    }

    private func enable() {
        problem = nil
        phase = proven.map { $0 > .now } == true ? .calling : .proving
        proven = nil
        attempt = Task {
            // The phone app comes to the front during the call; this keeps us waiting for the answer behind it.
            let time = BackgroundTime()
            defer { time.end() }
            let transport = model.graph.transport
            do {
                // Before the call: the news that it can end comes while the Phone app is in front.
                tells = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) ?? false
                try await detect(transport)
                await tell("Number found", await isWaiting(transport)
                           ? "You can hang up. Your other phone is asked whether the number may move here." : "You can hang up.")
            } catch {
                // Cancelled here: the screen is back already, and another try may be running.
                guard !Task.isCancelled else { return }
                phase = .ready
                // Cancelled in iOS's question.
                if error is CancellationError { return }
                if case BubbleError.cannotEnable(let missing) = error { phase = .unavailable(missing) } else { problem = error.localizedDescription }
                if UIApplication.shared.applicationState != .active { await tell("Your number was not found", error.localizedDescription) }
            }
        }
    }

    private func detect(_ transport: any BubbleTransport) async throws {
        let detection = try await transport.startDetection(in: countries?.chosen)
        try Task.checkCancellation()
        phase = .calling
        // iOS asks before it calls. Codes such as *31# cannot be put in front: iOS refuses such links.
        guard !Backend.useSampleData, let url = URL(string: "tel:\(detection.gateway.e164)") else {
            return try await transport.finishDetection(detection)
        }
        let finishing = Task { try await transport.finishDetection(detection) }
        let call = OutgoingCall()
        let watching = Task { if await !call.isPlaced(url) { finishing.cancel() } }
        defer { watching.cancel() }
        do {
            try await withTaskCancellationHandler { try await finishing.value } onCancel: { finishing.cancel() }
        } catch {
            // Either no call came, or the user did not want one. Everything else says itself what it is.
            var noCall = error is CancellationError
            if case BubbleError.server = error { noCall = true }
            guard noCall, !Task.isCancelled else { throw error }
            if call.verdict == .undecided { throw BubbleError.tooLate }
            throw call.hasNetwork ? error : BubbleError.noMobileNetwork
        }
    }

    /// Nobody answers the call and nobody ends it, so whoever holds the phone to their ear has to hear how it went.
    private func tell(_ title: String, _ text: String) async {
        guard UIApplication.shared.applicationState != .active else { return UINotificationFeedbackGenerator().notificationOccurred(.success) }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.sound = .default
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Runtime.enabling, content: content, trigger: nil))
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
    }

    private func isWaiting(_ transport: any BubbleTransport) async -> Bool {
        for await registration in transport.registration() {
            if case .waiting = registration { return true }
            break
        }
        return false
    }
}

/// The call that iOS places for us, as far as an app can see it.
@MainActor
private final class OutgoingCall {
    private(set) var verdict = DialWatch.Verdict.undecided
    private let observer = CXCallObserver()

    /// Apps are not told about SIM or Airplane Mode, only that there is no network. (With Wi-Fi calling there may be none either, so
    /// this explains a failure and prevents no try.)
    var hasNetwork: Bool { CTTelephonyNetworkInfo().serviceCurrentRadioAccessTechnology?.isEmpty == false }

    /// Asks iOS to call, and returns once that is clear. False: the user said no, or iOS cannot call.
    func isPlaced(_ url: URL) async -> Bool {
        // It may only return after the user's answer, and that answer is not reliable: so look at the same time.
        Task { if await !UIApplication.shared.open(url), verdict == .undecided { verdict = .cancelled } }
        var watch = DialWatch()
        while verdict == .undecided, !Task.isCancelled {
            let app: DialWatch.App = switch UIApplication.shared.applicationState {
            case .active: .inFront
            case .background: .away
            default: .covered
            }
            verdict = watch.look(app, calling: observer.calls.contains { $0.isOutgoing && !$0.hasEnded }, at: .now)
            try? await Task.sleep(for: .milliseconds(100))
        }
        return verdict == .called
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
