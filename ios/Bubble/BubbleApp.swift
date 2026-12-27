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
        content
            .onContinueUserActivity("INStartCallIntent") { Runtime.shared.startCall(from: $0) }
            .onChange(of: scenePhase, initial: true) { _, phase in Runtime.shared.scene(phase) }
            .overlay(alignment: .top) { ErrorBanner() }
            .modifier(NoticeAlert())
            .fullScreenCover(isPresented: Binding(get: { model.call != nil }, set: { _ in })) {
                CallView()
                    .overlay(alignment: .top) { ErrorBanner() }
            }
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
                Button("Move it") { model.answer(notice, allow: true) }
                Button("Don't move", role: .cancel) { model.answer(notice, allow: false) }
            } else {
                Button("OK", role: .cancel) { model.dismiss(notice) }
            }
        } message: { notice in
            switch notice.kind {
            case .claim: Text("Move it there? Bubble then turns off on this iPhone. If this isn't you, don't move it.")
            case .enabled: Text("If that wasn't you, someone else may be using your number.")
            case .refused: Text("Your number stays there.")
            }
        }
    }

    private var title: String {
        guard let notice = model.notice else { return "" }
        switch notice.kind {
        case .claim: return "Your number is being enabled on \(notice.name)"
        case .enabled: return "Your number was enabled on \(notice.name)"
        case .refused: return "Your other phone said no"
        }
    }
}

struct MainTabs: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.tab) {
            MessagesView()
                .tabItem { Label("Messages", systemImage: "message.fill") }
                .badge(model.unreadCount)
                .tag(AppTab.messages)
            CallsView()
                .tabItem { Label("Calls", systemImage: "clock.fill") }
                .tag(AppTab.calls)
            ContactsView()
                .tabItem { Label("Contacts", systemImage: "person.crop.circle.fill") }
                .tag(AppTab.contacts)
            KeypadView()
                .tabItem { Label("Keypad", systemImage: "circle.grid.3x3.fill") }
                .tag(AppTab.keypad)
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
