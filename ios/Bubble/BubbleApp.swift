import BubbleCore
import SwiftUI

@main
struct BubbleApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(Runtime.shared.model)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var link: WebLink?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        // Above the app, not over it: a navigation bar does not give way to an inset.
        VStack(spacing: 0) {
            if model.callAway, let call = model.call { CallBar(call: call) }
            content
        }
            .onContinueUserActivity(SystemCallRequest.activities[0]) { Runtime.shared.startCall(from: $0) }
            .onContinueUserActivity(SystemCallRequest.activities[1]) { Runtime.shared.startCall(from: $0) }
            .onContinueUserActivity(SystemCallRequest.activities[2]) { Runtime.shared.startCall(from: $0) }
            .onChange(of: scenePhase, initial: true) { _, phase in Runtime.shared.scene(phase) }
            #if DEBUG && TEST_BUILD
            .overlay { if Tour.lan != nil { LanCheck() } }
            #endif
            .overlay(alignment: .top) { ErrorBanner() }
            .modifier(NoticeAlert())
            .modifier(BlockAlert())
            .animation(.spring(duration: 0.3), value: model.callAway)
            .onChange(of: model.call?.showsVideo, initial: true) { Runtime.shared.updateSleep() }
            .fullScreenCover(isPresented: Binding(get: { model.showsCall && !model.callOnTop }, set: { _ in })) { CallScreen() }
            .onChange(of: model.showsCall && model.callOnTop) { _, shown in CallOnTop.shared.show(shown, model) }
            // Links open inside the app.
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "http" || url.scheme == "https" else { return .systemAction }
                link = WebLink(url: url)
                return .handled
            })
            .sheet(item: $link) { SafariView(url: $0.url).ignoresSafeArea() }
    }

    @ViewBuilder private var content: some View {
        if model.registration == nil || model.settings == nil {
            Color(.systemBackground).ignoresSafeArea()
        } else if case .waiting(let number) = model.registration {
            WaitingView(number: number)
        } else if model.profile == nil || model.settings?.onboarded == false {
            OnboardingView()
        } else {
            MainTabs()
        }
    }
}

struct CallScreen: View {
    var body: some View {
        CallView()
            .overlay(alignment: .top) { ErrorBanner() }
            .modifier(BlockAlert(overCall: true))
    }
}

/// SwiftUI shows one thing at a time: while a sheet is open (the settings, a new message, a picture) the call screen would wait until that is closed, and
/// nobody would see the call that they are in. Then it gets a window of its own, above everything. What is open below is not touched, and what was
/// typed there is still there afterwards.
@MainActor
final class CallOnTop {
    static let shared = CallOnTop()
    private(set) var window: UIWindow?
    private weak var below: UIWindow?

    private static var main: UIWindow? { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first }

    /// Not for a question that is just being answered ("Bubble Audio" on the keypad): that is on its way out, and SwiftUI waits for it by itself.
    static var isNeeded: Bool {
        guard let open = main?.rootViewController?.presentedViewController else { return false }
        return !open.isBeingDismissed && !(open is UIAlertController)
    }

    func show(_ shown: Bool, _ model: AppModel) {
        guard shown else {
            window?.isHidden = true
            window = nil
            below?.makeKey()
            return
        }
        guard window == nil, let main = Self.main, let scene = main.windowScene else { return }
        // The keyboard would stay above it.
        main.endEditing(true)
        let new = UIWindow(windowScene: scene)
        new.windowLevel = .normal + 1
        new.rootViewController = UIHostingController(rootView: CallScreen().environment(model))
        new.makeKeyAndVisible()
        below = main
        window = new
    }
}

/// Back to the call that goes on behind the app.
private struct CallBar: View {
    @Environment(AppModel.self) private var model
    var call: ActiveCall

    var body: some View {
        Button { model.callAway = false } label: {
            HStack(spacing: 6) {
                Image(systemName: call.showsVideo ? "video.fill" : "phone.fill")
                Text("Return to call")
                if case .connected(let since) = call.state {
                    TimelineView(.periodic(from: since, by: 1)) { context in Text(context.date.timeIntervalSince(since).clock).monospacedDigit() }
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.green.ignoresSafeArea(edges: .top))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// What happened to my number on another phone, or a question about it. One at a time.
private struct NoticeAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.alert(
            title,
            isPresented: Binding(get: { model.notice != nil }, set: { _ in }),
            presenting: model.notice
        ) { notice in
            if notice.kind == .claim {
                Button("Yes, It's Mine") { model.answer(notice, allow: true) }
                Button("No", role: .cancel) { model.answer(notice, allow: false) }
            } else {
                Button("OK", role: .cancel) { model.dismiss(notice) }
            }
        } message: { notice in
            switch notice.kind {
            case .claim: Text("""
                It asks for your number. If it is not your phone, say no.

                A yes gives \(notice.name) your number with your groups, name and blocked numbers. Bubble then stops on this phone.
                """)
            case .enabled: Text("If that wasn't you, someone else may be using your number.")
            case .refused: Text("Your number stays there.")
            }
        }
    }

    private var title: String {
        guard let notice = model.notice else { return "" }
        switch notice.kind {
        case .claim: return "Is \(notice.name) your new phone?"
        case .enabled: return "Your number was enabled on \(notice.name)"
        case .refused: return "Your other phone said no"
        }
    }
}

/// Messages has no tab bar; Phone has one. The title on either side leads to the other.
struct MainTabs: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            switch model.half {
            case .messages: MessagesView().transition(.opacity)
            case .phone: PhoneTabs().transition(.opacity)
            }
        }
        .animation(.spring(duration: 0.3), value: model.half)
        .sensoryFeedback(.selection, trigger: model.half)
    }
}

struct PhoneTabs: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    var body: some View {
        @Bindable var model = model
        if #available(iOS 18.0, *) {
            TabView(selection: $model.tab) {
                Tab("Calls", systemImage: "clock.fill", value: AppTab.calls) { CallsView() }
                    .badge(model.tab == .calls ? 0 : model.newMissedCalls)
                Tab("Contacts", systemImage: "person.crop.circle.fill", value: AppTab.contacts) { ContactsView() }
                Tab("Keypad", systemImage: "circle.grid.3x3.fill", value: AppTab.keypad) { KeypadView() }
                // The system sets this one apart as a round button and lets it grow into the search field.
                // The field belongs to this tab only, or every tab gets one at its top.
                Tab(value: AppTab.search, role: .search) { PhoneSearchView(query: $query).searchable(text: $query, prompt: "Names and numbers") }
            }
            .modifier(SearchInTabBar())
        } else {
            TabView(selection: $model.tab) {
                CallsView().tabItem { Label("Calls", systemImage: "clock.fill") }
                    .badge(model.tab == .calls ? 0 : model.newMissedCalls).tag(AppTab.calls)
                ContactsView().tabItem { Label("Contacts", systemImage: "person.crop.circle.fill") }.tag(AppTab.contacts)
                KeypadView().tabItem { Label("Keypad", systemImage: "circle.grid.3x3.fill") }.tag(AppTab.keypad)
                PhoneSearchView(query: $query).searchable(text: $query, prompt: "Names and numbers").tabItem { Label("Search", systemImage: "magnifyingglass") }.tag(AppTab.search)
            }
        }
    }
}

/// The search button of the tab bar turns into the field. (From iOS 27 on it only stands apart when it does that.)
@available(iOS 18.0, *)
private struct SearchInTabBar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabViewSearchActivation(.searchTabSelection)
        } else {
            content
        }
    }
}

/// One banner, one message; tap or wait to clear it.
struct ErrorBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        banner.animation(.spring(duration: 0.3), value: model.errorMessage)
    }

    @ViewBuilder private var banner: some View {
        if let message = model.errorMessage {
            Label(message, systemImage: "exclamationmark.circle.fill")
                .font(.subheadline)
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal)
                .onTapGesture { model.dismissError() }
                .task(id: message) {
                    do {
                        try await Task.sleep(for: .seconds(5))
                        model.dismissError()
                    } catch {}
                }
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
