import AVFoundation
import BubbleCore
import BubbleNet
import SwiftUI
import UIKit
import UserNotifications
import WebRTC

/// What outlives any view: the backend, the model, the connection's lifecycle, push and notifications.
@MainActor
final class Runtime: NSObject {
    static let shared = Runtime()
    /// The notification that says how the call for enabling went.
    static let enabling = "enabling"

    let model: AppModel
    private let engine: BubbleEngine?
    private let calls: CallEngine?
    private let callSystem: CallKitSystem?
    private let stay = BackgroundStay()

    override init() {
        if Backend.useSampleData { SampleMedia.prepare() }
        let backend = Backend.make()
        engine = backend.engine
        calls = backend.calls
        callSystem = backend.callSystem
        model = AppModel(graph: backend.graph)
        super.init()
        callSystem?.onSound = { [stay] taken in stay.callHasSound(taken) }
        calls?.onError = { [weak model] error in model?.report(error) }
        if let client = engine?.client {
            callSystem?.onVoipToken = { token in
                Task { await client.setPushTokens(voip: token, sandbox: Runtime.sandbox) }
            }
        }
    }

    /// A test build that no push can wake is only reached while it is open: then the screen must not go off by itself.
    static var staysAwake: Bool {
        #if TEST_BUILD
        return shared.engine.map { !$0.client.hasVoIPToken } ?? false
        #else
        return false
        #endif
    }

    /// The one place that decides whether the screen may go off by itself: never during a call with pictures. The camera would go with it, and nobody
    /// would know why. Coming to the front used to switch it back on.
    func updateSleep() { UIApplication.shared.isIdleTimerDisabled = model.call?.showsVideo == true || Self.staysAwake }

    #if TEST_BUILD
    /// How the last call went, for the diagnostics.
    private var lastCall = "none"

    private func followCalls() {
        guard let calls else { return }
        Task {
            for await call in calls.activeCall() {
                guard let call else { continue }
                let picture = call.quality.map { ", sent \($0.sending?.summary ?? "no picture"), received \($0.receiving?.summary ?? "no picture"); \($0.delay?.summary ?? "")" } ?? ""
                lastCall = "\(call.direction == .incoming ? "in" : "out"), \(call.state)\(picture)"
            }
        }
    }

    /// For `DiagnosticsView`.
    func diagnostics() async -> KeyValuePairs<String, String> {
        guard let engine else { return ["Server": "none, sample data"] }
        func word(_ yes: Bool) -> String { yes ? "yes" : "no" }
        let client = engine.client
        let sound = AVAudioApplication.shared.recordPermission == .granted
        let camera = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        return [
            "Server": client.server.absoluteString,
            "Answers": await client.health(),
            "Signed in": client.number.map { Numbers.display($0) } ?? "no",
            "Connected": word(await client.isConnected),
            "Sign-in is kept": KeychainTokenStore.shared.isKept ? "yes" : "no, only until the app closes",
            "Push token": word(client.hasPushToken),
            "Push token for calls": word(client.hasVoIPToken),
            "Background, for a browser": stay.summary,
            "App Attest supported": word(AppAttest.isSupported),
            "Microphone, camera": "\(word(sound)), \(word(camera))",
            "Sound of calls": RTCAudioSessionConfiguration.webRTC().category == AVAudioSession.Category.playAndRecord.rawValue ? "both ways" : "only plays",
            "Last call": lastCall,
            "App": "\(Bundle.main.bundleIdentifier ?? "") on iOS \(UIDevice.current.systemVersion)"
        ]
    }

    var testClient: BubbleClient? { engine?.client }
    #endif

    /// The video views of the call that is up.
    var media: WebRTCMedia? { calls?.media as? WebRTCMedia }

    /// Tapped on a contact card or in the system's Recents.
    func startCall(from activity: NSUserActivity) {
        if let request = SystemCallRequest(activity) { model.call(request) }
    }

    func launch() {
        guard let engine else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        #if TEST_BUILD
        followCalls()
        #endif
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply")
        let read = UNNotificationAction(identifier: "read", title: "Mark as read")
        center.setNotificationCategories([UNNotificationCategory(identifier: "message", actions: [reply, read], intentIdentifiers: [])])
        engine.threads.onIncoming = { [weak self] message, thread in
            Task { @MainActor in self?.notify(message, in: thread) }
        }
        Task {
            for await needed in engine.client.browserNeedsPhone() { stay.needed = needed }
        }
        if let calls {
            Task {
                for await call in calls.activeCall() where call == nil { stay.callEnded() }
            }
        }
        // For silent pushes; showing alerts is asked separately, during first run.
        UIApplication.shared.registerForRemoteNotifications()
        Task {
            for await threads in engine.threads.threads() { await tidyNotifications(threads) }
        }
        Task {
            var known: Set<String>?
            for await notices in engine.client.deviceNotices() {
                // Those from before this start have been announced.
                if let known {
                    for notice in notices where !known.contains(notice.id) { announce(notice) }
                }
                let now = Set(notices.map(\.id))
                center.removeDeliveredNotifications(withIdentifiers: Array((known ?? []).subtracting(now)))
                known = now
            }
        }
    }

    func scene(_ phase: ScenePhase) {
        if phase == .active { updateSleep() }
        if phase == .background, let call = model.call { Problems.shared.note("In the background during a call\(call.showsVideo ? " with pictures" : "")") }
        guard let engine else { return }
        switch phase {
        case .active:
            stay.inBackground = false
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.enabling])
            Task {
                await engine.client.setForeground(true)
                await engine.contacts.refresh()
            }
        case .background:
            stay.inBackground = true
            // Finish sending, then close the socket so the server knows to push; not while a linked browser needs it.
            var task = UIBackgroundTaskIdentifier.invalid
            let finish = {
                guard task != .invalid else { return }
                UIApplication.shared.endBackgroundTask(task)
                task = .invalid
            }
            task = UIApplication.shared.beginBackgroundTask { finish() }
            Task {
                await engine.threads.flush()
                await engine.client.setForeground(false)
                finish()
            }
        default:
            break
        }
    }

    // MARK: Push

    func registered(apnsToken: Data) {
        guard let engine else { return }
        let token = apnsToken.map { String(format: "%02x", $0) }.joined()
        Task { await engine.client.setPushTokens(apns: token, sandbox: Self.sandbox) }
    }

    /// Development-signed builds talk to the APNs sandbox.
    static var sandbox: Bool {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let key = text.range(of: "<key>aps-environment</key>") else { return false }
        return text[key.upperBound...].prefix(60).contains("development")
    }

    /// A `wake` push: connect, take what is waiting (each new message notifies), disconnect.
    func wake() async -> UIBackgroundFetchResult {
        guard let engine else { return .noData }
        return await engine.client.wake() ? .newData : .failed
    }

    // MARK: Notifications

    private func notify(_ message: Message, in thread: ChatThread) {
        guard let engine, let from = message.from, !thread.muted, model.settings?.notifications != false else { return }
        if UIApplication.shared.applicationState == .active && model.visibleThread == thread.id { return }
        let sender = engine.name(of: from)
        let content = UNMutableNotificationContent()
        if thread.isGroup {
            content.title = thread.groupName ?? thread.members.map { engine.name(of: $0) }.joined(separator: ", ")
            content.subtitle = sender
        } else {
            content.title = sender
        }
        content.body = message.preview
        content.sound = .default
        content.threadIdentifier = thread.id
        content.categoryIdentifier = "message"
        content.userInfo = ["thread": thread.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: message.id, content: content, trigger: nil))
    }

    /// Somebody enables my number elsewhere: not only for whoever opens the app.
    private func announce(_ notice: DeviceNotice) {
        guard UIApplication.shared.applicationState != .active, notice.kind != .refused else { return }
        let content = UNMutableNotificationContent()
        content.title = notice.kind == .claim ? "Is \(notice.name) your new phone?" : "Your number was enabled on \(notice.name)"
        content.body = notice.kind == .claim ? "It asks for your number. Tap to answer." : "Was that you?"
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil))
    }

    /// Badge = unread; a conversation read here or on another device loses its notifications.
    private func tidyNotifications(_ threads: [ChatThread]) async {
        let center = UNUserNotificationCenter.current()
        try? await center.setBadgeCount(threads.reduce(0) { $0 + $1.unread })
        let unread = Set(threads.filter { $0.unread > 0 }.map(\.id))
        let stale = await center.deliveredNotifications()
            .filter { $0.request.content.categoryIdentifier == "message" && !unread.contains($0.request.content.threadIdentifier) }
            .map(\.request.identifier)
        center.removeDeliveredNotifications(withIdentifiers: stale)
    }

    fileprivate func act(_ action: String, thread: String, text: String?) async {
        guard let engine else { return }
        switch action {
        case "reply":
            guard let text, !text.isEmpty else { return }
            do {
                try await engine.threads.send(OutgoingMessage(text: text), in: thread)
                await engine.threads.markRead(thread, sendReceipt: model.settings?.sendReadReceipts != false)
            } catch {
                model.report(error)
            }
            await engine.client.wake()
        case "read":
            await engine.threads.markRead(thread, sendReceipt: model.settings?.sendReadReceipts != false)
            await engine.client.wake()
        default:
            model.show(thread: thread)
        }
    }
}

extension Runtime: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let thread = notification.request.content.threadIdentifier
        let visible = await model.visibleThread
        return visible == thread ? [] : [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard let thread = response.notification.request.content.userInfo["thread"] as? String else { return }
        await act(response.actionIdentifier, thread: thread, text: (response as? UNTextInputNotificationResponse)?.userText)
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Everything stands upright, except a call with pictures: that may be held sideways.
    static var turns = false {
        didSet {
            guard turns != oldValue else { return }
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                var controller = scene.keyWindow?.rootViewController
                while let shown = controller {
                    shown.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = shown.presentedViewController
                }
            }
        }
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.turns ? .allButUpsideDown : .portrait
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Runtime.shared.launch()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Runtime.shared.registered(apnsToken: deviceToken)
    }

    /// Signed without Push Notifications (a free team), or no way to Apple. Everything else works while the app is open.
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Problems.shared.note("Push", error)
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        await Runtime.shared.wake()
    }
}
