// APP TARGET ONLY. These types do not exist in the Live Activity extension, so the system
// cannot run the recording there.
//
// No intent here ever throws, and none has a required parameter: a thrown error or a missing
// value would make Shortcuts put an alert or a picker over the app in front. Failures are
// logged, shown on the Live Activity where possible, and the intent returns normally.
import AppIntents
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// The one intent the Action Button Shortcut runs. First press starts, second press stops.
/// AudioRecordingIntent: may record from the background, and must keep a Live Activity up.
/// LiveActivityIntent: may start that Live Activity without the app being in front.
///
/// Result: the new note's id (text) when this press STARTED a recording that wants a screenshot
/// now; no value when it started a voice-only note (the "Screenshot" setting), stopped one, was
/// ignored, or failed. So the Shortcut's `If … has any value` is true exactly when a screenshot
/// is to be taken, and the id can be handed to "Attach Screenshot to Dot Note".
struct ToggleDotNoteIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Toggle Dot Note"
    static let description: IntentDescription? =
        "Starts a voice note for Dot, or stops the one in progress. Returns the note's id when it started one, and nothing otherwise."
    static let supportedModes: IntentModes = .background        // never foreground the app
    static let isDiscoverable = true
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String?> {
        let enterMs = DotLog.nowMs()
        let invocation = DotLog.newInvocation()
        DotLog.quick("intent.enter", "ToggleDotNote inv=\(invocation) processAgeMs=\(DotLog.processAgeMs) recorderPhase=\(DotRecorder.shared.phase.rawValue) "
            + DotRecorder.appContext())
        let outcome = await DotRecorder.shared.toggle(invocation: invocation, enterMs: enterMs)
        var started: String?
        var route = "plain"
        if case .started(let noteID, let activityID, let screenshot) = outcome {
            // No value = the Shortcut takes no screenshot (voice-only start).
            started = screenshot ? noteID : nil
            if DotSettings.actionButtonStop {
                // Experiment: ask iOS to send the next Action Button press straight to the stop
                // intent. The stop log line says which path a stop really came through.
                route = "actionButtonIntent"
                DotLog.milestone("intent.return", "ToggleDotNote inv=\(invocation) outcome=\(outcome.text) "
                    + "value=\(started ?? "none") result=\(route) ms=\(Int(DotLog.nowMs() - enterMs))")
                return .result(value: started,
                               actionButtonIntent: StopDotNoteIntent(noteID: noteID, source: "actionButton"),
                               activityIdentifier: activityID)
            }
        }
        // milestone also waits for the lines queued during the start, and syncs the file.
        DotLog.milestone("intent.return", "ToggleDotNote inv=\(invocation) outcome=\(outcome.text) "
            + "value=\(started ?? "none") result=\(route) ms=\(Int(DotLog.nowMs() - enterMs))")
        return .result(value: started)
    }
}

/// First action of the "Dot Screenshot" Shortcut (put on a double Back Tap): says whether a
/// screenshot is wanted right now. Result: the id of the note being recorded, if it has no
/// screenshot yet; no value otherwise, so that Shortcut's `If … has any value` skips the
/// screenshot whenever nothing is being recorded. Never throws, never opens the app.
struct ScreenshotGateIntent: AppIntent {
    static let title: LocalizedStringResource = "Dot Screenshot Wanted"
    static let description: IntentDescription? =
        "Returns the id of the Dot note being recorded if it has no screenshot yet, and nothing otherwise."
    static let supportedModes: IntentModes = .background        // never foreground the app
    static let isDiscoverable = true
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String?> {
        let enterMs = DotLog.nowMs()
        let invocation = DotLog.newInvocation()
        let (note, why) = DotRecorder.shared.screenshotWanted()
        DotLog.line("intent.return", "ScreenshotGate inv=\(invocation) processAgeMs=\(DotLog.processAgeMs) "
            + "value=\(note ?? "none") why=\(why) ms=\(Int(DotLog.nowMs() - enterMs))")
        return .result(value: note)
    }
}

/// Second Shortcut action: receives the output of "Take Screenshot" and the note id that
/// "Toggle Dot Note" returned. Copies the image bytes and returns at once, so the Shortcut
/// (which blocks the Action Button while it runs) ends as early as possible.
struct AttachScreenshotIntent: AppIntent {
    static let title: LocalizedStringResource = "Attach Screenshot to Dot Note"
    static let description: IntentDescription? = "Gives the screenshot taken by the Shortcut to the Dot note it belongs to."
    static let supportedModes: IntentModes = .background
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    // Optional on purpose: if Take Screenshot produced nothing, Shortcuts must not ask for a file.
    @Parameter(title: "Screenshot", supportedContentTypes: [.image],
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var image: IntentFile?

    @Parameter(title: "Note")
    var noteID: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Attach \(\.$image) to Dot note \(\.$noteID)")
    }

    func perform() async throws -> some IntentResult {
        let enterMs = DotLog.nowMs()
        let invocation = DotLog.newInvocation()
        let note = DotScreenshot.cleanNoteID(noteID)
        DotLog.line("intent.enter", "AttachScreenshot inv=\(invocation) note=\(note ?? "MISSING") hasImage=\(image != nil)")
        guard let image else {
            DotLog.line("screenshot.missing", "inv=\(invocation) note=\(note ?? "MISSING") (Take Screenshot gave no image)")
            DotLog.line("intent.return", "AttachScreenshot inv=\(invocation) ms=\(Int(DotLog.nowMs() - enterMs))")
            return .result()
        }
        // Materialise now: the Shortcut's temporary file is not ours to keep.
        let data = image.data
        let declaredType = image.type?.identifier ?? "none"
        DotLog.line("screenshot.received", "inv=\(invocation) note=\(note ?? "MISSING") bytes=\(data.count) "
            + "declaredType=\(declaredType) copyMs=\(Int(DotLog.nowMs() - enterMs))")
        let status = note == nil ? "noNoteID" : await DotRecorder.shared.screenshotIncoming(noteID: note ?? "")
        // Checking, saving, downscaling and the card update all happen after this returns.
        Task.detached(priority: .userInitiated) {
            let saved = DotScreenshot.process(data, noteID: note, invocation: invocation)
            if let note {
                await DotRecorder.shared.screenshotProcessed(noteID: note, saved: saved, invocation: invocation)
            } else if saved {
                DotLog.line("screenshot.unassociated", "inv=\(invocation) INCONCLUSIVE no note id was passed; "
                    + "saved as screenshot-unassociated, nothing marked attached")
            }
        }
        DotLog.line("intent.return", "AttachScreenshot inv=\(invocation) recorder=\(status) ms=\(Int(DotLog.nowMs() - enterMs))")
        return .result()
    }
}

/// Screenshot checking and file work. Runs off the main actor.
enum DotScreenshot {
    /// A note id becomes part of a file name, so only the characters the app itself generates
    /// are accepted.
    static func cleanNoteID(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              (1...40).contains(raw.count),
              raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return raw
    }

    /// Checks the bytes are a real image, saves them under the note id, and writes the reduced
    /// JPEG the real app would upload. Each stage is logged on its own. True = original saved.
    static func process(_ data: Data, noteID: String?, invocation: String) -> Bool {
        let began = DotLog.nowMs()
        let tag = "inv=\(invocation) note=\(noteID ?? "MISSING")"
        guard !data.isEmpty else {
            DotLog.line("screenshot.invalid", "\(tag) reason=empty")
            return false
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let typeID = CGImageSourceGetType(source) as String?,
              let type = UTType(typeID), type.conforms(to: .image) else {
            DotLog.line("screenshot.invalid", "\(tag) reason=notAnImage bytes=\(data.count)")
            return false
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard width > 0, height > 0 else {
            DotLog.line("screenshot.invalid", "\(tag) reason=noPixelSize type=\(typeID)")
            return false
        }
        DotLog.line("screenshot.decoded", "\(tag) type=\(typeID) pixels=\(width)x\(height) bytes=\(data.count)")

        let stem = "screenshot-\(noteID ?? "unassociated")"
        let original = DotLog.documents.appendingPathComponent(stem)
            .appendingPathExtension(type.preferredFilenameExtension ?? "img")
        do {
            try data.write(to: original, options: .atomic)
            DotLog.line("screenshot.saved", "\(tag) file=\(original.lastPathComponent) bytes=\(data.count) "
                + "ms=\(Int(DotLog.nowMs() - began))")
        } catch {
            DotLog.line("screenshot.saveFailed", "\(tag) file=\(original.lastPathComponent) \(DotLog.describe(error))")
            return false
        }

        // What is sent to Dot: longest edge 1568 px (small interface text stays readable; the
        // pixel size is deliberately not reduced), JPEG quality 0.65.
        let small = DotLog.documents.appendingPathComponent("\(stem)-small.jpg")
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1568,
        ]
        if let reduced = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
           let destination = CGImageDestinationCreateWithURL(small as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, reduced,
                                       [kCGImageDestinationLossyCompressionQuality: 0.65] as CFDictionary)
            let written = CGImageDestinationFinalize(destination)
            // A half-written file must never be taken for the screenshot to upload.
            if !written { try? FileManager.default.removeItem(at: small) }
            let bytes = (try? FileManager.default.attributesOfItem(atPath: small.path)[.size] as? Int) ?? 0
            DotLog.line("screenshot.reduced", "\(tag) written=\(written) file=\(small.lastPathComponent) "
                + "pixels=\(reduced.width)x\(reduced.height) bytes=\(bytes) originalBytes=\(data.count) "
                + "ms=\(Int(DotLog.nowMs() - began))")
        } else {
            try? FileManager.default.removeItem(at: small)
            DotLog.line("screenshot.reduced", "\(tag) FAILED (the original is still saved; the note will say it went without a screenshot)")
        }
        return true
    }
}

/// For a Shortcuts personal automation: wakes the app in the background and delivers the answer
/// to a note that is still waiting. Nothing here depends on a Mac. In mode f the trigger is one
/// of the app's own "DotWake" notifications (see DotWake); any other trigger that runs
/// immediately works too, as does running it by hand.
///
/// LiveActivityIntent: runs in the app's process and may update the Live Activity from the
/// background. It must not fail: Shortcuts pauses automations for a while after a failed run.
/// So no parameter is required, nothing in `perform` throws, and it never opens the app.
///
/// Result: true when this run delivered an answer, false otherwise.
struct CheckDotRepliesIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Check Dot Replies"
    static let description: IntentDescription? =
        "Wakes Dot Phone in the background and delivers the answer to a note that is still waiting. Returns whether it delivered one."
    static let supportedModes: IntentModes = .background        // never foreground the app
    static let isDiscoverable = true
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    // All optional, none connected automatically: Shortcuts must never ask for a value.
    /// A free label for the log, e.g. "dotwake" or "chatgpt". Guessed from the title if empty.
    @Parameter(title: "Source")
    var source: String?

    /// The triggering notification's title, if the automation passes it on.
    @Parameter(title: "Notification Title")
    var notificationTitle: String?

    /// The triggering notification's body. For a DotWake notification this is the note id; for
    /// another app's notification it is that app's text, and only its length is ever logged.
    @Parameter(title: "Notification Body")
    var notificationBody: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Check Dot replies") {
            \.$source
            \.$notificationTitle
            \.$notificationBody
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let enterMs = DotLog.nowMs()
        let age = DotLog.processAgeMs
        let firstIntent = DotLog.intentsSoFar == 0
        let invocation = DotLog.newInvocation()
        let ownWake = notificationTitle == DotWake.title
        // The label is typed by the owner in Shortcuts: keep it short and plain in the log.
        let typed = String((source ?? "").filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(24))
        let label = !typed.isEmpty ? typed : ownWake ? "dotwake" : notificationTitle != nil ? "notification" : "manual"
        // Another app's notification text never reaches the log; our own carries only a note id.
        let passed = ownWake
            ? "title=\(DotWake.title) bodyNote=\(DotScreenshot.cleanNoteID(notificationBody) ?? "none")"
            : "titleLength=\(notificationTitle?.count ?? 0) bodyLength=\(notificationBody?.count ?? 0)"
        // "cold" = this process was launched for this very run.
        DotLog.milestone("check.enter", "inv=\(invocation) source=\(label) \(passed) coldLaunch=\(firstIntent && age < 5000) "
            + "processAgeMs=\(age) firstIntentOfProcess=\(firstIntent) "
            + "recorderPhase=\(DotRecorder.shared.phase.rawValue) \(DotRecorder.appContext())")
        let answered = await DotWake.check(invocation: invocation, source: label)
        DotLog.milestone("check.return", "inv=\(invocation) source=\(label) answered=\(answered) "
            + "ms=\(Int(DotLog.nowMs() - enterMs)) \(DotRecorder.appContext())")
        return .result(value: answered)
    }
}

/// The App Shortcuts the app supplies by itself. "Dot Toggle Only" runs the toggle ALONE, with
/// no screenshot, hence the name: do not put that one on the Action Button.
struct DotShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ToggleDotNoteIntent(),
                    phrases: ["Toggle a note in \(.applicationName)"],
                    shortTitle: "Dot Toggle Only", systemImageName: "mic")
        AppShortcut(intent: CheckDotRepliesIntent(),
                    phrases: ["Check replies in \(.applicationName)"],
                    shortTitle: "Check Dot Replies", systemImageName: "arrow.clockwise")
    }
}
