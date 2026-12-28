import Foundation

/// Experiment switches, persisted in UserDefaults and logged with every run.
enum DotSettings {
    enum AfterStop: String, CaseIterable, Identifiable {
        /// (a) release the mic, fake answer after 2 s.
        case quick
        /// (b) release the mic, fake answer after `answerDelay` under beginBackgroundTask only.
        /// The real test of what a free account gets once the microphone is released.
        case backgroundTask
        /// (c) keep the recording session and engine running (samples discarded) until the answer.
        /// A different experiment: the microphone is still active, so it says nothing about (b).
        case keepSession
        /// (d) release the mic, then keep the process alive with coarse background location.
        case location
        /// (e) release the mic, then keep the process alive by looping silence on a playback session.
        case silentPlayback
        /// (f) release the mic, then rely on self-scheduled local notifications: a Shortcuts
        /// automation the owner sets up once turns each one into a run of "Check Dot Replies".
        case notificationWake

        var id: String { rawValue }
        var label: String {
            switch self {
            case .quick: "a) Release mic, answer in 2 s"
            case .backgroundTask: "b) Release mic, wait on background task only (the real free-account test)"
            case .keepSession: "c) Mic STILL ACTIVE until answer (orange dot stays)"
            case .location: "d) Release mic, keep alive with background location"
            case .silentPlayback: "e) Release mic, keep alive with silent playback"
            case .notificationWake: "f) Release mic, wake by own notifications (needs the Shortcuts automation)"
            }
        }

        /// For the settings screen: what the mode does and what it costs, without jargon.
        var plain: String {
            switch self {
            case .quick: "Release the microphone and wait for as long as iOS lets the app run (about 30 s). No indicator. (a)"
            case .backgroundTask: "The same wait as above; with fake answers it uses the long delay. No indicator. (b)"
            case .keepSession: "Keep the microphone open until Dot answers. Most reliable; the orange dot stays on. (c)"
            case .location: "Keep the app running with background location. Needs location permission; shows the location arrow. (d)"
            case .silentPlayback: "Keep the app running by playing silence. No indicator. (e)"
            case .notificationWake: "Nothing stays on. The app wakes itself with silent notifications; needs the Shortcuts automation in the README. (f)"
            }
        }
        var short: String {
            switch self {
            case .quick: "Just wait"
            case .backgroundTask: "Just wait (long fake delay)"
            case .keepSession: "Keep the microphone open"
            case .location: "Background location"
            case .silentPlayback: "Silent audio"
            case .notificationWake: "Wake by notifications"
            }
        }

        /// Shown on the waiting card and in every wait log line.
        var cardLabel: String {
            switch self {
            case .quick: ""
            case .backgroundTask: "Background task only"
            case .keepSession: "Mic still active"
            case .location: "Kept alive by location"
            case .silentPlayback: "Kept alive by silent audio"
            case .notificationWake: "Woken by notifications"
            }
        }
    }

    /// When a note gets a screenshot. Switchable in the app; the Shortcuts stay the same.
    enum ScreenshotMode: String, CaseIterable, Identifiable {
        /// The Action Button Shortcut takes one at every start press.
        case every
        /// Notes start voice-only; a double Back Tap while recording adds one.
        case onDemand
        /// How the phone is held at the start press decides.
        case tilt

        var id: String { rawValue }
        var label: String {
            switch self {
            case .every: "Every note"
            case .onDemand: "On demand"
            case .tilt: "Tilt decides"
            }
        }
        var plain: String {
            switch self {
            case .every: "A screenshot is taken at every start press."
            case .onDemand: "Notes start voice-only. Double-tap the back of the phone while recording to add a screenshot."
            case .tilt: "How you hold the phone at the start press decides. A double-tap on the back still adds one later."
            }
        }
    }

    enum Key {
        static let screenshotMode = "screenshotMode"
        static let tiltFlatScreenshot = "tiltFlatScreenshot"
        static let lastTimeline = "lastTimeline"
        static let islandOpensDot = "islandOpensDot"
        static let plainCompact = "plainCompact"
        static let clearDoneAfter = "clearDoneAfter"
        static let lastReply = "lastReply"
        static let lastLinkLabel = "lastLinkLabel"
        static let lastLinkURL = "lastLinkURL"
        static let afterStop = "afterStop"
        static let answerDelay = "answerDelay"
        static let heartbeatSeconds = "heartbeatSeconds"
        static let alertOnAnswer = "alertOnAnswer"
        static let optionCount = "optionCount"
        static let longHeadline = "longHeadline"
        static let exitAfterAnswer = "exitAfterAnswer"
        static let defaultToSpeaker = "defaultToSpeaker"
        static let startHaptic = "startHaptic"
        static let actionButtonStop = "actionButtonStop"
        static let volumeStop = "volumeStop"
        static let wakeChain = "wakeChain"
        static let debugCard = "debugCard"
        static let realDot = "realDot"
        static let terms = "terms"
        static let liveTranscription = "liveTranscription"
        static let recordingNoteID = "recording.noteID"
        static let recordingStarted = "recording.started"
    }

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            Key.afterStop: AfterStop.quick.rawValue,
            Key.answerDelay: 90.0,
            Key.heartbeatSeconds: 30,
            Key.alertOnAnswer: true,
            Key.optionCount: 2,
            Key.longHeadline: false,
            Key.exitAfterAnswer: false,
            Key.defaultToSpeaker: true,
            Key.startHaptic: true,
            Key.actionButtonStop: false,
            Key.volumeStop: false,
            Key.wakeChain: false,
            Key.realDot: true,
            Key.terms: "",
            Key.liveTranscription: false,
            Key.screenshotMode: ScreenshotMode.every.rawValue,
            Key.tiltFlatScreenshot: false,
            Key.islandOpensDot: true,
            Key.clearDoneAfter: 120,
        ])
    }

    /// Registers the defaults on first use, so an intent that runs before the app delegate
    /// (or without it) still reads the documented default values.
    private static let registered: Bool = {
        registerDefaults()
        return true
    }()
    private static var defaults: UserDefaults {
        _ = registered
        return UserDefaults.standard
    }

    static var afterStop: AfterStop {
        AfterStop(rawValue: defaults.string(forKey: Key.afterStop) ?? "") ?? .quick
    }
    static var answerDelay: Double { max(2, defaults.double(forKey: Key.answerDelay)) }
    /// Seconds between card updates while waiting: 5, 30, or 0 for "answer only" (no heartbeats).
    static var heartbeatSeconds: Int {
        let value = defaults.integer(forKey: Key.heartbeatSeconds)
        return [0, 5, 30].contains(value) ? value : 30
    }
    static var alertOnAnswer: Bool { defaults.bool(forKey: Key.alertOnAnswer) }
    static var optionCount: Int {
        let value = defaults.integer(forKey: Key.optionCount)
        return (2...5).contains(value) ? value : 2
    }
    static var longHeadline: Bool { defaults.bool(forKey: Key.longHeadline) }
    /// Start every press from a fresh process if a second start fails with 'what'.
    /// Leave off for the main experiment; it is a separate diagnostic.
    static var exitAfterAnswer: Bool { defaults.bool(forKey: Key.exitAfterAnswer) }
    /// Adds .defaultToSpeaker to the recording session, so other apps' sound stays on the
    /// loudspeaker instead of moving to the earpiece. Does not apply to Bluetooth or wired output.
    static var defaultToSpeaker: Bool { defaults.bool(forKey: Key.defaultToSpeaker) }
    static var startHaptic: Bool { defaults.bool(forKey: Key.startHaptic) }
    /// Experiment: return the start result with `actionButtonIntent:` so iOS might send the next
    /// Action Button press straight to the stop intent, skipping Shortcuts.
    static var actionButtonStop: Bool { defaults.bool(forKey: Key.actionButtonStop) }
    /// Experiment: two volume-button presses within 0.4 s stop the note.
    static var volumeStop: Bool { defaults.bool(forKey: Key.volumeStop) }
    /// Mode f, "near-continuous wake": every wake that finds no answer yet schedules one more
    /// wake 25 s ahead, for the first 5 minutes after the stop press.
    static var wakeChain: Bool { defaults.bool(forKey: Key.wakeChain) }
    /// Draw the keep-alive mode and the heartbeat count ("update N") on the card. Off by default
    /// (not registered = false); the same information is always in the log.
    static var debugCard: Bool { defaults.bool(forKey: Key.debugCard) }

    /// Send notes to the real Dot. Only takes effect once signed in with an OpenAI key stored
    /// (see `DotReal.enabled`); otherwise the fake answer below is used.
    static var realDot: Bool { defaults.bool(forKey: Key.realDot) }

    /// "Names and terms": words the transcription should get right (contacts, apps, products),
    /// one per line or separated by commas. Sent as keyword hints; none are sent when empty.
    static var keywords: [String] {
        var seen = Set<String>()
        return (defaults.string(forKey: Key.terms) ?? "")
            .split(whereSeparator: { $0.isNewline || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.contains("<") && !$0.contains(">") && seen.insert($0.lowercased()).inserted }
            .prefix(200).map { String($0.prefix(80)) }
    }
    /// Experiment: transcribe over a live socket while recording (see DotLive). The file upload
    /// stays the fallback.
    static var liveTranscription: Bool { defaults.bool(forKey: Key.liveTranscription) }

    static var screenshotMode: ScreenshotMode {
        ScreenshotMode(rawValue: defaults.string(forKey: Key.screenshotMode) ?? "") ?? .every
    }
    /// "Tilt decides": false (default) = held flat means voice only and held upright means with
    /// a screenshot; true = the other way round.
    static var tiltFlatScreenshot: Bool { defaults.bool(forKey: Key.tiltFlatScreenshot) }
    /// A tap on the small island, once Dot has answered, goes on to Dot in the ChatGPT app.
    /// Off: it opens Dot Phone, as a tap on any Live Activity does.
    static var islandOpensDot: Bool { defaults.bool(forKey: Key.islandOpensDot) }
    /// Experiment: the compact island shows only the red microphone while recording, no timer.
    static var plainCompact: Bool { defaults.bool(forKey: Key.plainCompact) }
    /// Seconds after which a plain finished answer's card is removed (0 = never). Best effort:
    /// only while the app's process is still running.
    static var clearDoneAfter: Int {
        let value = defaults.integer(forKey: Key.clearDoneAfter)
        return [0, 30, 120].contains(value) ? value : 120
    }
    /// One plain line about the last note sent to Dot, for the app's status section.
    static var lastTimeline: String {
        get { defaults.string(forKey: Key.lastTimeline) ?? "" }
        set { defaults.set(newValue, forKey: Key.lastTimeline) }
    }

    /// Dot's last reply in full (Markdown) and its link, for the app's status section.
    static var lastReply: (text: String, linkLabel: String, linkURL: String) {
        get { (defaults.string(forKey: Key.lastReply) ?? "", defaults.string(forKey: Key.lastLinkLabel) ?? "",
               defaults.string(forKey: Key.lastLinkURL) ?? "") }
        set {
            defaults.set(newValue.text, forKey: Key.lastReply)
            defaults.set(newValue.linkLabel, forKey: Key.lastLinkLabel)
            defaults.set(newValue.linkURL, forKey: Key.lastLinkURL)
        }
    }

    static var summary: String {
        "afterStop=\(afterStop.rawValue) delay=\(Int(answerDelay))s heartbeat=\(heartbeatSeconds)s "
            + "alert=\(alertOnAnswer) options=\(optionCount) longHeadline=\(longHeadline) "
            + "exitAfterAnswer=\(exitAfterAnswer) defaultToSpeaker=\(defaultToSpeaker) haptic=\(startHaptic) "
            + "actionButtonStop=\(actionButtonStop) volumeStop=\(volumeStop) wakeChain=\(wakeChain) realDot=\(realDot) live=\(liveTranscription) keywords=\(keywords.count) "
            + "screenshot=\(screenshotMode.rawValue) tiltFlatScreenshot=\(tiltFlatScreenshot) debugCard=\(debugCard) islandOpensDot=\(islandOpensDot) plainCompact=\(plainCompact) clearDoneAfter=\(clearDoneAfter)s"
    }

    // MARK: The recording in progress, remembered across process death

    /// Set while a microphone recording is running, cleared when it stops for any reason this
    /// process knows about. Still set in a fresh process = the previous process died recording.
    static var recordingInProgress: (noteID: String, started: Date)? {
        guard let id = defaults.string(forKey: Key.recordingNoteID), !id.isEmpty else { return nil }
        return (id, defaults.object(forKey: Key.recordingStarted) as? Date ?? .distantPast)
    }

    static func markRecording(_ noteID: String?) {
        if let noteID {
            defaults.set(noteID, forKey: Key.recordingNoteID)
            defaults.set(Date(), forKey: Key.recordingStarted)
        } else {
            defaults.removeObject(forKey: Key.recordingNoteID)
            defaults.removeObject(forKey: Key.recordingStarted)
        }
    }
}
