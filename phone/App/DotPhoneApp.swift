import SwiftUI
import UIKit

@main
struct DotPhoneApp: App {
    @UIApplicationDelegateAdaptor(DotAppDelegate.self) private var delegate

    @Environment(\.scenePhase) private var scenePhase
    /// A tap on the card is on its way to Dot: draw nothing of our own while passing through.
    @State private var forwarding = false

    var body: some Scene {
        WindowGroup {
            ZStack {
                if forwarding { Color.black.ignoresSafeArea() } else { ContentView() }
            }
            .onOpenURL { url in
                if DotLinks.open(url) { pass() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { forwarding = false }
            }
        }
    }

    /// Black for as long as the hand-over takes; if nothing took the link, the home screen.
    private func pass() {
        forwarding = true
        Task {
            try? await Task.sleep(for: .seconds(3))
            forwarding = false
        }
    }
}

/// The card can only open this app, so what a tap on it means arrives here as a URL and the
/// app at once goes on to the real destination:
/// - "dotphone://link?note=<id>": the link Dot offered (http or https only). The address is
///   taken from what this app stored, never from the incoming URL.
/// - "dotphone://dot?note=<id>": my Dot in the ChatGPT app, to follow up there. With
///   "&from=button" it is the card's button; without, a tap on the island itself, which only
///   goes on when the "Tapping the island opens Dot" setting is on.
@MainActor
enum DotLinks {
    /// True when the tap is being passed on to another app.
    @discardableResult
    static func open(_ incoming: URL) -> Bool {
        let query = URLComponents(url: incoming, resolvingAgainstBaseURL: false)?.queryItems
        guard incoming.scheme == "dotphone", ["link", "dot"].contains(incoming.host ?? ""),
              let note = DotScreenshot.cleanNoteID(query?.first { $0.name == "note" }?.value) else {
            DotLog.line("link.ignored", "reason=notACardLink scheme=\(incoming.scheme ?? "none")")
            return false
        }
        if incoming.host == "dot" {
            let button = query?.contains { $0.name == "from" && $0.value == "button" } == true
            guard button || DotSettings.islandOpensDot else {
                DotLog.line("dot.open.skipped", "note=\(note) from=island (the setting is off: staying in Dot Phone)")
                return false
            }
            openDot(noteID: note, from: button ? "button" : "island")
            // Gone to read it in Dot: a finished card has nothing left to say.
            Task { await DotRecorder.shared.wentToDot(noteID: note) }
            return true
        }
        let stored = DotReal.job(note)?.linkURL
            ?? DotActivities.cards().first { $0.noteID == note }?.state.linkURL
        guard let target = DotLink.safe(stored) else {
            DotLog.line("link.ignored", "note=\(note) reason=\(stored == nil ? "noLinkOnRecord" : "notAWebLink")")
            return false
        }
        open(target, note: note, from: "card")
        return true
    }

    static func open(_ target: URL, note: String, from: String) {
        DotLog.sensitive("link.open", "note=\(note) from=\(from) scheme=\(target.scheme ?? "") host=\(target.host ?? "") "
            + "length=\(target.absoluteString.count)", content: "url=\(target.absoluteString)")
        Task { @MainActor in
            let opened = await attempt(target, universalOnly: false)
            DotLog.line("link.opened", "note=\(note) ok=\(opened)")
        }
    }

    /// Opens my Dot in the ChatGPT app: at the answer's message if there is one, else the Dot,
    /// else the list of Dots, else the app. Each is tried as a universal link only (so it can
    /// never land in Safari) and the first that opens wins; if none does, the Dots page is
    /// opened the ordinary way.
    static func openDot(noteID: String?, from: String, message known: String? = nil) {
        let dot = DotService.dotID
        let message = known ?? noteID.flatMap { DotReal.job($0)?.answer }
        func dots(_ items: [URLQueryItem]) -> URL? {
            var parts = URLComponents(string: "https://chatgpt.com/dots")
            parts?.queryItems = items.isEmpty ? nil : items
            return parts?.url
        }
        var candidates: [(String, URL?)] = []
        if let dot {
            let id = URLQueryItem(name: "id", value: dot)
            if let message { candidates.append(("dot+message", dots([id, URLQueryItem(name: "message_id", value: message)]))) }
            candidates.append(("dot", dots([id])))
        }
        candidates.append(("dots", dots([])))
        candidates.append(("native", URL(string: "https://chatgpt.com/#native")))
        DotLog.line("dot.open", "note=\(noteID ?? "none") from=\(from) dotIdLength=\(dot?.count ?? 0) "
            + "messageIdLength=\(message?.count ?? 0) candidates=\(candidates.count)")
        Task { @MainActor in
            for (name, url) in candidates {
                guard let url else { continue }
                let opened = await attempt(url, universalOnly: true)
                DotLog.line("dot.open.try", "note=\(noteID ?? "none") candidate=\(name) universalOnly=true ok=\(opened)")
                if opened { return }
            }
            guard let last = dots([]) else { return }
            let opened = await attempt(last, universalOnly: false)
            DotLog.line("dot.open.try", "note=\(noteID ?? "none") candidate=dots universalOnly=false ok=\(opened) "
                + "(no universal link was taken: is the ChatGPT app installed?)")
        }
    }

    /// One `open`, made only once the app is active: a tap on the card delivers its URL while
    /// the app is still coming forward, and an `open` made then is refused. A refusal within
    /// the first moments is tried once more.
    private static func attempt(_ url: URL, universalOnly: Bool) async -> Bool {
        let began = DotLog.nowMs()
        while UIApplication.shared.applicationState != .active, DotLog.nowMs() - began < 2000 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let options: [UIApplication.OpenExternalURLOptionsKey: Any] = universalOnly ? [.universalLinksOnly: true] : [:]
        if await UIApplication.shared.open(url, options: options) { return true }
        guard DotLog.nowMs() - began < 1000, UIApplication.shared.applicationState == .active else { return false }
        try? await Task.sleep(for: .milliseconds(300))
        return await UIApplication.shared.open(url, options: options)
    }
}

/// Logs every lifecycle transition, so the log can show whether the app ever came to the front.
///
/// Foreground evidence: app.willEnterForeground, app.didBecomeActive, scene.willEnterForeground
/// and scene.didActivate. scene.willConnect is context only: iOS may connect a scene to a
/// process it launched in the background without ever showing it. These lines only describe
/// Dot Phone; they cannot show Shortcuts or another app coming forward.
final class DotAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        DotSettings.registerDefaults()
        let state = application.applicationState
        let prewarm = ProcessInfo.processInfo.environment["ActivePrewarm"] == "1"
        DotLog.milestone("process.launch", "launchedInBackground=\(state == .background) processAgeMs=\(DotLog.processAgeMs) "
            + "\(DotRecorder.appContext()) prewarm=\(prewarm) "
            + "protectedDataAvailable=\(application.isProtectedDataAvailable) "
            + "launchOptions=\(launchOptions?.keys.map(\.rawValue).sorted().joined(separator: ",") ?? "none") "
            + "recordingLeftByLastProcess=\(DotSettings.recordingInProgress?.noteID ?? "none") "
            + "settings[\(DotSettings.summary)]")
        observeLifecycle()
        return true
    }

    private func observeLifecycle() {
        let foreground = "  <-- FOREGROUND EVIDENCE"
        let events: [(Notification.Name, String)] = [
            (UIApplication.didBecomeActiveNotification, "app.didBecomeActive" + foreground),
            (UIApplication.willResignActiveNotification, "app.willResignActive"),
            (UIApplication.willEnterForegroundNotification, "app.willEnterForeground" + foreground),
            (UIApplication.didEnterBackgroundNotification, "app.didEnterBackground"),
            (UIApplication.willTerminateNotification, "app.willTerminate"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "app.protectedDataAvailable"),
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "app.protectedDataUnavailable"),
            (UIScene.willConnectNotification, "scene.willConnect  (context only, not foreground evidence)"),
            (UIScene.didActivateNotification, "scene.didActivate" + foreground),
            (UIScene.willDeactivateNotification, "scene.willDeactivate"),
            (UIScene.willEnterForegroundNotification, "scene.willEnterForeground" + foreground),
            (UIScene.didEnterBackgroundNotification, "scene.didEnterBackground"),
            (UIScene.didDisconnectNotification, "scene.didDisconnect"),
        ]
        for (name, label) in events {
            // UIKit posts these on the main thread; `queue: .main` keeps that explicit.
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                // Delivered on the main queue, so reading the scene here is safe.
                nonisolated(unsafe) let object = note.object
                let scene = MainActor.assumeIsolated { Self.sceneText(object) }
                DotLog.line(label, scene)
            }
        }
    }

    @MainActor
    private static func sceneText(_ object: Any?) -> String {
        guard let scene = object as? UIScene else { return "" }
        let activation = switch scene.activationState {
        case .unattached: "unattached"
        case .foregroundActive: "foregroundActive"
        case .foregroundInactive: "foregroundInactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        return "session=\(scene.session.persistentIdentifier) role=\(scene.session.role.rawValue) activation=\(activation)"
    }
}
