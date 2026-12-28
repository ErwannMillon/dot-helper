import Foundation
import UserNotifications

/// Experiment mode f: the app wakes ITSELF after the stop press, with no push and no background
/// mode. On the stop press it schedules a ladder of silent local notifications. A Shortcuts
/// personal automation the owner sets up once ("When I receive a notification from Dot Phone",
/// iOS 27) runs `CheckDotRepliesIntent` in the background for each one, whether the process is
/// suspended or gone.
///
/// Nothing here is known to work on a phone. Every arm, fire and disarm is logged, with how late
/// each rung was, so `./build.sh log` shows which rungs ran.
///
/// The state lives in UserDefaults, not in memory: the process that handles a wake is usually
/// not the one that armed the ladder.
@MainActor
enum DotWake {
    /// The automation filters on this title.
    static let title = "DotWake"
    /// Seconds after the stop press. Twelve requests, far below the limit of 64 pending ones.
    static let ladder: [TimeInterval] = [20, 45, 75, 120, 180, 300, 480, 720, 1200, 1800, 2700, 3600]
    /// "Near-continuous wake": each run schedules one more wake this far ahead ...
    static let chainSeconds: TimeInterval = 25
    /// ... for this long after the stop press.
    static let chainWindow: TimeInterval = 300

    private enum Key {
        static let noteID = "wake.noteID"
        static let stopAt = "wake.stopAt"
        static let armedAt = "wake.armedAt"
        static let delay = "wake.delay"
        static let chain = "wake.chain"
    }

    /// What was armed, as the stop press left it.
    struct Armed {
        let noteID: String
        let stopAt: Date
        let armedAt: Date
        /// The answer delay that was configured at the stop press.
        let delay: Double
    }

    /// One delivered DotWake notification, in plain values.
    struct Fired: Sendable {
        let identifier: String
        let rung: String
        let delivered: Date
        /// When it was meant to fire; nil if the notification does not say.
        let due: Date?
    }

    /// Bumped by every arm and disarm. An arm that is still adding requests when a disarm (or a
    /// newer arm) arrives sees the change and takes its own requests back.
    private static var epoch = 0

    private static var center: UNUserNotificationCenter { .current() }
    private static var defaults: UserDefaults { .standard }

    static var armed: Armed? {
        guard let noteID = defaults.string(forKey: Key.noteID), !noteID.isEmpty,
              let stopAt = defaults.object(forKey: Key.stopAt) as? Date else { return nil }
        return Armed(noteID: noteID, stopAt: stopAt,
                     armedAt: defaults.object(forKey: Key.armedAt) as? Date ?? stopAt,
                     delay: defaults.double(forKey: Key.delay))
    }

    // MARK: Permission (asked from the app's main screen only, never from an intent)

    static func requestPermission() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert])
            DotLog.line("setup.notifications", "granted=\(granted) \(await settingsText())")
        } catch {
            DotLog.line("setup.notifications", "FAILED \(DotLog.describe(error))")
        }
    }

    /// For the setup screen and the arm line. "center" is the Notification Center list: the one
    /// place the owner is asked to leave on.
    static func settingsText() async -> String {
        let settings = await center.notificationSettings()
        let authorization = switch settings.authorizationStatus {
        case .notDetermined: "not asked yet"
        case .denied: "denied"
        case .authorized: "allowed"
        case .provisional: "provisional"
        case .ephemeral: "ephemeral"
        @unknown default: "unknown"
        }
        func on(_ setting: UNNotificationSetting) -> String {
            switch setting {
            case .enabled: "on"
            case .disabled: "off"
            case .notSupported: "n/a"
            @unknown default: "?"
            }
        }
        let banner = switch settings.alertStyle {
        case .none: "off"
        case .banner: "on"
        case .alert: "persistent"
        @unknown default: "?"
        }
        return "\(authorization) center=\(on(settings.notificationCenterSetting)) banner=\(banner) "
            + "lockScreen=\(on(settings.lockScreenSetting)) sound=\(on(settings.soundSetting))"
    }

    private static func isAuthorized() async -> Bool {
        let status = await center.notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional
    }

    // MARK: Arm and disarm

    /// Called on the stop press, while the intent still runs. Returns false when nothing could
    /// be scheduled (the card then says so).
    static func arm(noteID: String, stopAt: Date, delay: Double) async -> Bool {
        let began = DotLog.nowMs()
        epoch += 1
        let mine = epoch
        center.removeAllPendingNotificationRequests()
        let settings = await settingsText()
        guard await isAuthorized() else {
            clearState()
            DotLog.milestone("wake.arm.skipped", "note=\(noteID) NOT_AUTHORIZED notifications[\(settings)] "
                + "(open Dot Phone and tap “Request notification permission”)")
            return false
        }
        guard epoch == mine else { return false }
        let armedAt = Date()
        defaults.set(noteID, forKey: Key.noteID)
        defaults.set(stopAt, forKey: Key.stopAt)
        defaults.set(armedAt, forKey: Key.armedAt)
        defaults.set(delay, forKey: Key.delay)
        defaults.set(0, forKey: Key.chain)

        var scheduled = 0
        var failures: [String] = []
        for (index, offset) in ladder.enumerated() {
            // Rungs are measured from the stop press, not from this call.
            let wait = stopAt.addingTimeInterval(offset).timeIntervalSince(armedAt)
            guard wait >= 1 else { continue }
            let rung = "\(index + 1)of\(ladder.count)"
            if let failure = await schedule(identifier: "dotwake-\(index + 1)", noteID: noteID, rung: rung, after: wait) {
                failures.append("\(rung):\(failure)")
            } else {
                scheduled += 1
            }
            guard epoch == mine else {
                // Disarmed (or armed again) while this loop was running.
                if armed == nil { center.removeAllPendingNotificationRequests() }
                DotLog.line("wake.arm.abandoned", "note=\(noteID) afterRung=\(rung) (disarmed or re-armed meanwhile)")
                return false
            }
        }
        let offsets = ladder.map { String(Int($0)) }.joined(separator: ",")
        DotLog.milestone("wake.arm", "note=\(noteID) scheduled=\(scheduled)/\(ladder.count) offsetsS=[\(offsets)] "
            + "answerDueInS=\(Int(delay)) chain=\(DotSettings.wakeChain) failures=[\(failures.joined(separator: " "))] "
            + "notifications[\(settings)] ms=\(Int(DotLog.nowMs() - began))")
        if scheduled == 0 { clearState() }
        return scheduled > 0
    }

    /// Called on answer, dismiss, cancel, failure and a new note. Cheap when nothing is armed.
    /// With `ifNote`, only when the ladder belongs to that note.
    static func disarm(why: String, ifNote: String? = nil) {
        guard let armed else { return }
        if let ifNote, ifNote != armed.noteID { return }
        epoch += 1
        clearState()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        DotLog.line("wake.disarm", "why=\(why) note=\(armed.noteID) sinceStopS=\(seconds(since: armed.stopAt)) "
            + "(pending and delivered notifications removed)")
    }

    private static func clearState() {
        for key in [Key.noteID, Key.stopAt, Key.armedAt, Key.delay, Key.chain] {
            defaults.removeObject(forKey: key)
        }
    }

    /// Returns nil on success, or the error text.
    private static func schedule(identifier: String, noteID: String, rung: String, after: TimeInterval) async -> String? {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = noteID
        content.sound = nil
        content.userInfo = ["due": Date().addingTimeInterval(after).timeIntervalSince1970, "rung": rung]
        let request = UNNotificationRequest(
            identifier: identifier, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, after), repeats: false))
        do {
            try await center.add(request)
            return nil
        } catch {
            return DotLog.describe(error)
        }
    }

    // MARK: A wake (one run of CheckDotRepliesIntent)

    /// The work of one "Check Dot Replies" run. Never throws: a failed automation run makes
    /// Shortcuts pause automations for a while. Returns true when an answer was delivered.
    static func check(invocation: String, source: String) async -> Bool {
        let began = DotLog.nowMs()
        let state = armed

        // Which notifications are sitting delivered tells which rungs fired. More than one
        // means an earlier rung fired without its automation run ever reaching the app.
        let fired = await delivered()
        if !fired.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: fired.map(\.identifier))
        }
        let now = Date()
        let firedText = fired.map { item -> String in
            let late = item.due.map { String(format: "%+.1f", item.delivered.timeIntervalSince($0)) } ?? "?"
            let ago = String(format: "%.1f", now.timeIntervalSince(item.delivered))
            return "\(item.rung):firedLateS=\(late):runAfterS=\(ago)"
        }.joined(separator: " ")
        let pending = await pendingCount()
        DotLog.milestone("wake.fire", "inv=\(invocation) source=\(source) armedNote=\(state?.noteID ?? "none") "
            + "sinceStopS=\(state.map { seconds(since: $0.stopAt) } ?? "n/a") "
            + "delivered=\(fired.count)[\(firedText)]\(fired.count > 1 ? " EARLIER_RUNG_DID_NOT_RUN" : "") "
            + "pendingLeft=\(pending) lookupMs=\(Int(DotLog.nowMs() - began))")

        // The fake Dot's stand-in for "has Dot replied yet?": the answer exists once the configured
        // delay since the stop press has passed. Only a note that armed a ladder is held back;
        // any other waiting note is answered at once, as before. A note sent to the real Dot is
        // never held: every run asks Dot.
        var hold: String?
        if let state, DotReal.job(state.noteID) == nil {
            let remaining = state.delay - now.timeIntervalSince(state.stopAt)
            if remaining > 0 {
                hold = state.noteID
                DotLog.line("check.notDue", "inv=\(invocation) note=\(state.noteID) answerDueInS=\(String(format: "%.1f", remaining))")
            }
        }
        let outcome = await DotRecorder.shared.checkAllReplies(invocation: invocation, holding: hold)

        if let state, armed?.noteID == state.noteID {
            if !outcome.waitingNotes.contains(state.noteID) {
                // Its card is gone, failed or already answered: no reason to keep waking.
                disarm(why: "noWaitingCard", ifNote: state.noteID)
            } else if hold != nil || outcome.unanswered.contains(state.noteID) {
                await chainNext(state, invocation: invocation)
            }
        }
        return outcome.delivered > 0
    }

    /// Optional: one more wake 25 s out, so the gaps between the early rungs are covered too.
    private static func chainNext(_ state: Armed, invocation: String) async {
        guard DotSettings.wakeChain else { return }
        let sinceStop = Date().timeIntervalSince(state.stopAt)
        guard sinceStop + chainSeconds <= chainWindow else {
            DotLog.line("wake.chain.ended", "inv=\(invocation) note=\(state.noteID) sinceStopS=\(Int(sinceStop)) "
                + "(past the first \(Int(chainWindow)) s; the ladder carries on)")
            return
        }
        let mine = epoch
        let count = defaults.integer(forKey: Key.chain) + 1
        defaults.set(count, forKey: Key.chain)
        // One identifier: a newer chained wake replaces an older one that has not fired yet.
        let failure = await schedule(identifier: "dotwake-chain", noteID: state.noteID, rung: "chain\(count)", after: chainSeconds)
        if epoch != mine, armed == nil { center.removeAllPendingNotificationRequests() }
        DotLog.line("wake.chain.scheduled", "inv=\(invocation) note=\(state.noteID) rung=chain\(count) inS=\(Int(chainSeconds)) "
            + "result=\(failure ?? "ok")")
    }

    private static func delivered() async -> [Fired] {
        await center.deliveredNotifications().compactMap { notification -> Fired? in
            let content = notification.request.content
            guard content.title == title else { return nil }
            let due = (content.userInfo["due"] as? Double).map { Date(timeIntervalSince1970: $0) }
            return Fired(identifier: notification.request.identifier,
                         rung: content.userInfo["rung"] as? String ?? notification.request.identifier,
                         delivered: notification.date, due: due)
        }.sorted { $0.delivered < $1.delivered }
    }

    private static func pendingCount() async -> Int {
        await center.pendingNotificationRequests().count
    }

    private static func seconds(since date: Date) -> String {
        String(format: "%.1f", Date().timeIntervalSince(date))
    }
}
