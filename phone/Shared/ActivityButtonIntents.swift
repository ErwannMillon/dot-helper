// Member of BOTH targets. The extension needs these TYPES to build Button(intent:); the WORK
// only exists in the app build (DOT_APP). In the extension every perform() only logs an error,
// so even if the system ever ran one there, it could not touch the microphone. The recording
// intent (ToggleDotNoteIntent) is not in this file and is not compiled into the extension.
//
// All are LiveActivityIntent: the system runs them in the app's process, in the background.
// None may ever foreground the app: supportedModes = .background, no openAppWhenRun.
//
// Every button carries the noteID of the card it was drawn on and acts on that note only, so a
// late tap on an old card can never stop, answer or remove a newer note.
import AppIntents
import os

enum DotButtonLog {
    #if DOT_APP
    /// One line per intent run: unique invocation id and entry time (the log line's timestamp).
    static func enter(_ name: String, noteID: String, extra: String = "") -> String {
        let invocation = DotLog.newInvocation()
        DotLog.line("intent.enter", "\(name) inv=\(invocation) note=\(noteID)\(extra.isEmpty ? "" : " " + extra)")
        return invocation
    }
    #else
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "DotPhone", category: "app")

    /// These intents are pinned to the app process. Running here means that failed, and the
    /// button did nothing; say so loudly instead of reporting success in silence.
    static func unexpected(_ name: String, noteID: String) {
        logger.error("UNEXPECTED EXTENSION INVOCATION of \(name, privacy: .public) note=\(noteID, privacy: .public): ran in the Live Activity extension, not the app; nothing was done")
    }
    #endif
}

struct AnswerDotIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer Dot"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Note") var noteID: String
    @Parameter(title: "Choice") var choice: String
    /// Which answer the button was drawn on and which of its choices it is, so a tap can never
    /// be applied to a different answer or a different option with the same label.
    @Parameter(title: "Answer") var answerID: String?
    @Parameter(title: "Index") var index: Int?
    init() {}
    init(noteID: String, choice: String, answerID: String? = nil, index: Int? = nil) {
        self.noteID = noteID
        self.choice = choice
        self.answerID = answerID
        self.index = index
    }

    func perform() async throws -> some IntentResult {
        #if DOT_APP
        let invocation = DotButtonLog.enter("AnswerDot", noteID: noteID, extra: "index=\(index.map(String.init) ?? "none") choiceChars=\(choice.count)")
        await DotRecorder.shared.answer(noteID: noteID, choice: choice, answerID: answerID, index: index, invocation: invocation)
        #else
        DotButtonLog.unexpected("AnswerDotIntent", noteID: noteID)
        #endif
        return .result()
    }
}

/// The control's action (see DotNoteControl in the Live Activity extension): the same toggle as
/// the Shortcut's "Toggle Dot Note", reached without Shortcuts. A type of its own, so the
/// Shortcut's intent (parameters, result) stays exactly as the Shortcut files expect.
/// AudioRecordingIntent + LiveActivityIntent: runs in the app's process in the background, may
/// record there, and must keep a Live Activity up (the recorder shows it before the microphone).
struct ToggleDotNoteControlIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Dot Note"
    static let description: IntentDescription? = "Starts a voice note for Dot, or stops and sends the one in progress."
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background        // never foreground the app
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if DOT_APP
        let enterMs = DotLog.nowMs()
        let invocation = DotLog.newInvocation()
        DotLog.quick("intent.enter", "ToggleDotNoteControl inv=\(invocation) processAgeMs=\(DotLog.processAgeMs) "
            + "recorderPhase=\(DotRecorder.shared.phase.rawValue) " + DotRecorder.appContext())
        let outcome = await DotRecorder.shared.toggle(invocation: invocation, enterMs: enterMs, source: "control")
        DotLog.milestone("intent.return", "ToggleDotNoteControl inv=\(invocation) outcome=\(outcome.text) "
            + "ms=\(Int(DotLog.nowMs() - enterMs))")
        #else
        DotButtonLog.unexpected("ToggleDotNoteControlIntent", noteID: "none")
        #endif
        return .result()
    }
}

struct StopDotNoteIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop and Send Dot Note"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Note") var noteID: String
    /// "card" for the Stop & Send button; "actionButton" when iOS ran this for an Action Button
    /// press (the `actionButtonIntent` experiment), so the log shows which path a stop took.
    @Parameter(title: "Source") var source: String
    init() {}
    init(noteID: String, source: String = "card") {
        self.noteID = noteID
        self.source = source
    }

    func perform() async throws -> some IntentResult {
        #if DOT_APP
        let invocation = DotButtonLog.enter("StopDotNote", noteID: noteID, extra: "source=\(source)")
        await DotRecorder.shared.stopFromButton(noteID: noteID, source: source, invocation: invocation)
        #else
        DotButtonLog.unexpected("StopDotNoteIntent", noteID: noteID)
        #endif
        return .result()
    }
}

/// On a card that lost contact: wakes the app in the background and asks it to deliver the
/// answer now. The manual fallback if no keep-alive survives the wait.
struct CheckDotReplyIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Check Dot Reply"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Note") var noteID: String
    init() {}
    init(noteID: String) { self.noteID = noteID }

    func perform() async throws -> some IntentResult {
        #if DOT_APP
        let invocation = DotButtonLog.enter("CheckDotReply", noteID: noteID)
        await DotRecorder.shared.checkReply(noteID: noteID, invocation: invocation)
        #else
        DotButtonLog.unexpected("CheckDotReplyIntent", noteID: noteID)
        #endif
        return .result()
    }
}

struct CancelDotNoteIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Cancel Dot Note"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Note") var noteID: String
    init() {}
    init(noteID: String) { self.noteID = noteID }

    func perform() async throws -> some IntentResult {
        #if DOT_APP
        let invocation = DotButtonLog.enter("CancelDotNote", noteID: noteID)
        await DotRecorder.shared.remove(noteID: noteID, reason: "button.cancel", invocation: invocation)
        #else
        DotButtonLog.unexpected("CancelDotNoteIntent", noteID: noteID)
        #endif
        return .result()
    }
}

struct DismissDotIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Dismiss Dot"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Note") var noteID: String
    init() {}
    init(noteID: String) { self.noteID = noteID }

    func perform() async throws -> some IntentResult {
        #if DOT_APP
        let invocation = DotButtonLog.enter("DismissDot", noteID: noteID)
        await DotRecorder.shared.remove(noteID: noteID, reason: "button.dismiss", invocation: invocation)
        #else
        DotButtonLog.unexpected("DismissDotIntent", noteID: noteID)
        #endif
        return .result()
    }
}

/// Sits behind the card. The idea is that a tap which misses a button runs this instead of
/// opening the app. Nothing guarantees that; the app only observes it (it logs every hit).
struct DotNoOpIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Dot Background Tap"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Note") var noteID: String
    init() {}
    init(noteID: String) { self.noteID = noteID }

    func perform() async throws -> some IntentResult {
        #if DOT_APP
        let invocation = DotButtonLog.enter("DotNoOp", noteID: noteID)
        DotLog.line("button.noop", "inv=\(invocation) note=\(noteID) a tap on empty card space reached the no-op button")
        #else
        DotButtonLog.unexpected("DotNoOpIntent", noteID: noteID)
        #endif
        return .result()
    }
}
