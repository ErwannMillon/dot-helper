import ActivityKit
import AVFAudio
import Foundation
import UIKit

enum DotMicError: Error {
    case liveActivitiesOff, micNotGranted, noInput, unsupportedFormat

    /// Short enough for the failed card.
    var message: String {
        switch self {
        case .liveActivitiesOff: "Live Activities are off for Dot Phone."
        case .micNotGranted: "Open Dot Phone once and allow the microphone."
        case .noInput: "No microphone input is available right now."
        case .unsupportedFormat: "The microphone delivers a sample format this app cannot read."
        }
    }
}

/// What one Action Button press did. Only `.started` hands a note id back to the Shortcut.
enum ToggleOutcome: Sendable {
    /// `screenshot`: the Shortcut should take one now (so the note id is handed back to it).
    case started(noteID: String, activityID: String, screenshot: Bool)
    case stopped(noteID: String)
    /// The press arrived while a start or stop was still in flight and did nothing.
    case ignored(String)
    /// A previous process died while recording; this press only cleaned that up.
    case orphanRecovered(noteID: String)
    case failed(String)

    var text: String {
        switch self {
        case .started(let noteID, _, let screenshot): "started note=\(noteID) screenshot=\(screenshot)"
        case .stopped(let noteID): "stopped note=\(noteID)"
        case .ignored(let why): "ignored \(why)"
        case .orphanRecovered(let noteID): "orphanRecovered note=\(noteID)"
        case .failed(let why): "failed \"\(why)\""
        }
    }
}

/// One background-task assertion with logging. Create it synchronously, before the thing that
/// was keeping the process alive (the microphone) is released.
@MainActor
final class DotBackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid
    private let name: String
    private let sinceMs: Double
    private var deadline: Task<Void, Never>?
    /// Called once when iOS says the time is up (or the deadline passes), before the assertion
    /// is given back: the place to cancel whatever was running under it.
    var onExpire: (() -> Void)?

    /// `sinceMs`: the moment (DotLog.nowMs) all timings in the log lines are measured from.
    /// `deadlineSeconds`: an own limit, for runs iOS may end without calling the expiry handler.
    init(_ name: String, sinceMs: Double, deadlineSeconds: Double? = nil) {
        self.name = name
        self.sinceMs = sinceMs
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.expire("bgtask.expired")
        }
        DotLog.line("bgtask.begin", "name=\(name) id=\(id.rawValue) granted=\(id != .invalid) "
            + "acquiredAfterMs=\(String(format: "%.1f", DotLog.nowMs() - sinceMs)) \(DotRecorder.appContext())")
        if let deadlineSeconds {
            deadline = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(deadlineSeconds))
                if !Task.isCancelled { self?.expire("bgtask.deadline") }
            }
        }
    }

    private func expire(_ event: String) {
        guard id != .invalid else { return }
        DotLog.milestone(event, "name=\(name) id=\(id.rawValue) "
            + "msSinceRequest=\(Int(DotLog.nowMs() - sinceMs)) \(DotRecorder.appContext())")
        onExpire?()
        end()
    }

    func end() {
        deadline?.cancel()
        deadline = nil
        onExpire = nil
        guard id != .invalid else { return }
        let ended = id
        id = .invalid
        UIApplication.shared.endBackgroundTask(ended)
        DotLog.line("bgtask.end", "name=\(name) id=\(ended.rawValue) heldMs=\(Int(DotLog.nowMs() - sinceMs))")
    }
}

/// Process-lifetime recorder and state machine. Every state change is made synchronously on the
/// main actor before the first await of the method making it, so overlapping intent runs can
/// never both start or both stop; a press that arrives mid-transition is logged and ignored.
@MainActor
final class DotRecorder {
    static let shared = DotRecorder()

    enum Phase: String { case idle, starting, recording, finalizing, waiting, answered }
    typealias State = DotNoteAttributes.ContentState

    private(set) var phase: Phase = .idle
    private var engine: AVAudioEngine?
    private var meter: TapMeter?
    /// The note this process is currently responsible for, its card, and what the card shows.
    private var noteID: String?
    private var activityID: String?
    private var card: State?
    private var cardStaleAfter: TimeInterval?
    /// Bumped whenever the current note is replaced, cancelled, failed or answered; every task
    /// re-checks it after each await and gives up if it changed.
    private var generation = 0
    private var followUp: Task<Void, Never>?
    private var watchers: [Task<Void, Never>] = []
    private var recordingBeat: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var startedMs = 0.0
    private var sampleRate = 0.0
    private var updateSequence = 0
    private var updateChains: [String: Task<Void, Never>] = [:]
    private var reconciled = false
    private var screenshotsInFlight: [String: Int] = [:]
    /// When a Shortcut was last told to take a screenshot for a note (at the start press, or
    /// by "Dot Screenshot Wanted"). A stop press only waits for a screenshot that was asked for.
    private var screenshotAskedMs: [String: Double] = [:]
    private var answering: Set<String> = []
    private var volumeObservation: NSKeyValueObservation?
    private var lastVolumeChangeMs: Double?
    /// The current recording's samples on their way to live transcription, if that is on.
    private var liveAudio: (stream: AsyncStream<[Float]>, feed: AsyncStream<[Float]>.Continuation)?

    private static let recordingStaleSeconds: TimeInterval = 90
    private static let recordingBeatSeconds = 30

    private init() { observeAudioNotifications() }

    static func noteFile(_ noteID: String) -> URL {
        DotLog.documents.appendingPathComponent("note-\(noteID).caf")
    }

    // MARK: Toggle (the Action Button intent)

    /// `source`: "shortcut" (the Action Button Shortcut, which can take a screenshot when the
    /// start returns the note id), "control" (the Dot Note control: no Shortcut, so no
    /// screenshot at the start) or "app" (the button inside the app).
    func toggle(invocation: String, enterMs: Double, source: String = "shortcut") async -> ToggleOutcome {
        if !reconciled {
            reconciled = true
            if let orphan = reconcile(invocation: invocation) { return .orphanRecovered(noteID: orphan) }
        }
        switch phase {
        case .starting, .finalizing:
            DotLog.line("toggle.ignored", "inv=\(invocation) phase=\(phase.rawValue) (a start or stop is still in flight)")
            return .ignored("phase=\(phase.rawValue)")
        case .recording:
            guard let noteID else { return .ignored("noNote") }
            await stop(reason: "toggle", invocation: invocation)
            return .stopped(noteID: noteID)
        case .idle, .waiting, .answered:
            return await start(invocation: invocation, enterMs: enterMs, source: source)
        }
    }

    /// First toggle of a fresh process: was a recording in progress when the last process died?
    /// If so this press only cleans up (its file is kept, its card removed) and starts nothing,
    /// so a failed "second press" can never be mistaken for a successful new cold start.
    private func reconcile(invocation: String) -> String? {
        let persisted = DotSettings.recordingInProgress
        let cards = DotActivities.cards()
        let recordingCards = cards.filter {
            $0.state.phase == .recording && ($0.activityState == .active || $0.activityState == .stale)
        }
        let cardText = cards.map { "\($0.noteID):\($0.state.phase.rawValue):\($0.activityState)" }.joined(separator: ",")
        DotLog.quick("reconcile", "inv=\(invocation) persistedNote=\(persisted?.noteID ?? "none") "
            + "cards=[\(cardText)] engine=\(engine != nil)")
        guard let orphan = persisted?.noteID ?? recordingCards.first?.noteID else { return nil }

        let file = Self.noteFile(orphan)
        let bytes = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? nil
        let age = persisted.map { String(Int(-$0.started.timeIntervalSinceNow)) } ?? "unknown"
        DotLog.milestone("recording.orphaned", "inv=\(invocation) note=\(orphan) startedSecondsAgo=\(age) "
            + "file=\(file.lastPathComponent) fileBytes=\(bytes.map(String.init) ?? "missing") "
            + "recordingCards=\(recordingCards.count) (the previous process died while recording; "
            + "file kept, card removed, this press starts nothing)")
        DotSettings.markRecording(nil)
        let ids = Set(recordingCards.map(\.id) + cards.filter { $0.noteID == orphan }.map(\.id))
        Task {
            for id in ids {
                let found = await DotActivities.end(id: id)
                DotLog.line("activity.ended", "reason=recording.orphaned activity=\(id) note=\(orphan) found=\(found)")
            }
        }
        return orphan
    }

    // MARK: Start

    /// Nothing slow may sit between entry and `engine.start()`: no awaits, and logging goes
    /// through `DotLog.quick` (no waiting for file I/O) until the engine runs.
    private func start(invocation: String, enterMs: Double, source: String) async -> ToggleOutcome {
        let activitiesOn = ActivityAuthorizationInfo().areActivitiesEnabled
        let permission = AVAudioApplication.shared.recordPermission
        DotLog.quick("start.enter", "inv=\(invocation) start.source=\(source) fromPhase=\(phase.rawValue) activitiesEnabled=\(activitiesOn) "
            + "micGranted=\(permission == .granted) \(Self.appContext()) settings[\(DotSettings.summary)]")
        // Without a Live Activity iOS 27 aborts an AudioRecordingIntent that holds a session.
        guard activitiesOn else {
            DotLog.milestone("start.failed", "inv=\(invocation) \(DotMicError.liveActivitiesOff.message) (no card can be shown)")
            return .failed(DotMicError.liveActivitiesOff.message)
        }

        phase = .starting
        generation += 1
        let gen = generation
        cancelTasks()
        DotKeepAlive.shared.stop(why: "newNote")
        DotWake.disarm(why: "newNote")      // returns at once unless a ladder is armed

        let session = AVAudioSession.sharedInstance()
        // A previous note may still be waiting with the microphone session kept open (mode c).
        // Reuse it only if it still is the session we configured: a media-services reset
        // silently puts the category back to the default, which has no input.
        var sessionStillOpen = engine != nil
        if sessionStillOpen {
            let intact = session.category == .playAndRecord && session.categoryOptions.contains(.mixWithOthers)
            tearDownAudio(deactivate: !intact, why: intact ? "newNote" : "newNote.sessionChanged")
            sessionStillOpen = intact
        }

        // A card that is still on screen is taken over by the new note rather than ended:
        // ending one activity and requesting another at the same moment briefly puts two of
        // ours in the island (three with AirPods), and the island jumps wide while it sorts
        // them out. Only a card the system no longer shows is ended.
        let existing = DotActivities.cards()
        let reusable = existing.first { $0.activityState == .active || $0.activityState == .stale }
        let leftovers = existing.filter { $0.id != reusable?.id }.map(\.id)
        if !leftovers.isEmpty {
            DotLog.quick("activity.endingPrevious", "count=\(leftovers.count)")
            Task { for id in leftovers { _ = await DotActivities.end(id: id) } }
        }
        updateChains = updateChains.filter { $0.key == reusable?.id }

        let newNote = String(UUID().uuidString.prefix(8)).lowercased()

        guard permission == .granted else {
            return await failStart(DotMicError.micNotGranted.message, noteID: newNote, activityID: nil,
                                   sessionHeld: sessionStillOpen, gen: gen, invocation: invocation)
        }

        // 1. Live Activity BEFORE the microphone.
        let shots = DotSettings.screenshotMode
        var initial = State(phase: .recording, phaseStart: .now)
        initial.noteID = newNote
        let newActivityID: String
        if let reusable {
            // The card exists already, so the microphone may start; the update follows at once
            // and is never waited for. If the card vanished meanwhile, a new one is requested.
            newActivityID = reusable.id
            DotLog.quick("activity.reused", "activity=\(newActivityID) note=\(newNote) previousNote=\(reusable.noteID) "
                + "previousPhase=\(reusable.state.phase.rawValue) addedMs=0 ms=\(Self.since(enterMs))")
            Task { @MainActor [self] in
                let landed = await push(activityID: reusable.id, noteID: newNote, state: initial,
                                        staleAfter: Self.recordingStaleSeconds, label: "recording.takeover", gen: gen, takeover: true)
                guard landed == nil, generation == gen, noteID == newNote, phase == .recording else { return }
                do {
                    let activity = try Activity.request(
                        attributes: DotNoteAttributes(noteID: newNote),
                        content: .init(state: (card ?? initial).fittedForCard(debug: DotSettings.debugCard, plainCompact: DotSettings.plainCompact),
                                       staleDate: Date().addingTimeInterval(Self.recordingStaleSeconds),
                                       relevanceScore: DotActivities.relevance),
                        pushType: nil)
                    activityID = activity.id
                    watch(activity.id)
                    DotLog.line("activity.requested", "ok afterReuseFailed activity=\(activity.id) note=\(newNote)")
                } catch {
                    DotLog.line("activity.requested", "FAILED afterReuseFailed note=\(newNote) \(DotLog.describe(error))")
                }
            }
        } else {
          do {
            let activity = try Activity.request(
                attributes: DotNoteAttributes(noteID: newNote),
                content: .init(state: initial.fittedForCard(debug: DotSettings.debugCard, plainCompact: DotSettings.plainCompact),
                               staleDate: Date().addingTimeInterval(Self.recordingStaleSeconds),
                               relevanceScore: DotActivities.relevance),
                pushType: nil)
            newActivityID = activity.id
            DotLog.quick("activity.requested", "ok new activity=\(newActivityID) note=\(newNote) ms=\(Self.since(enterMs))")
          } catch {
            let authorization = (error as? ActivityAuthorizationError).map { "authorizationError=\($0)" }
                ?? "authorizationError=notAnAuthorizationError"
            DotLog.quick("activity.requested", "FAILED note=\(newNote) \(authorization) \(DotLog.describe(error))")
            return await failStart("Could not start a Live Activity.", noteID: newNote, activityID: nil,
                                   sessionHeld: sessionStillOpen, gen: gen, invocation: invocation)
          }
        }
        noteID = newNote
        activityID = newActivityID
        card = initial
        cardStaleAfter = Self.recordingStaleSeconds
        watch(newActivityID)

        do {
            // 2. Mixable play-and-record, every option set before activation.
            if sessionStillOpen {
                DotLog.quick("audio.sessionReused", "category and options verified intact (kept active by the previous note)")
            } else {
                var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP]
                if DotSettings.defaultToSpeaker { options.insert(.defaultToSpeaker) }
                try step("audio.setCategory", enterMs, "defaultToSpeaker=\(DotSettings.defaultToSpeaker)") {
                    try session.setCategory(.playAndRecord, mode: .default, options: options)
                }
                optional("audio.allowHaptics") { try session.setAllowHapticsAndSystemSoundsDuringRecording(true) }
            }
            try step("audio.setActive", enterMs) { try session.setActive(true) }
            // Only now: a preferred input can only be chosen on an active session.
            DotLog.quick("audio.builtInMic", Self.selectBuiltInMic(session))
            DotLog.quick("audio.route", Self.routeText(session))
            guard session.isInputAvailable, !session.currentRoute.inputs.isEmpty else { throw DotMicError.noInput }

            // 3. Fresh engine only now (an engine made earlier caches a 0 Hz input format).
            let engine = AVAudioEngine()
            let input = engine.inputNode
            // The hardware format is checked before the tap is touched: tapping an input that
            // is not really there raises an exception instead of throwing.
            let hardware = input.inputFormat(forBus: 0)
            DotLog.quick("audio.hardwareFormat", "sampleRate=\(hardware.sampleRate) channels=\(hardware.channelCount)")
            guard hardware.sampleRate > 0, hardware.channelCount > 0 else { throw DotMicError.noInput }
            let format = input.outputFormat(forBus: 0)
            DotLog.quick("audio.tapFormat", "sampleRate=\(format.sampleRate) channels=\(format.channelCount) "
                + "commonFormat=\(format.commonFormat.rawValue) interleaved=\(format.isInterleaved)")
            guard format.sampleRate > 0, format.channelCount > 0 else { throw DotMicError.noInput }
            guard [.pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32].contains(format.commonFormat) else {
                DotLog.quick("stop.stats", "verdict=UNSUPPORTED_FORMAT commonFormat=\(format.commonFormat.rawValue)")
                throw DotMicError.unsupportedFormat
            }

            let file = try AVAudioFile(
                forWriting: Self.noteFile(newNote),
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: format.sampleRate,
                    AVNumberOfChannelsKey: format.channelCount,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                ],
                commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            // Live transcription (off by default): the tap only hands its samples to a stream.
            // The socket itself is opened further down, once the microphone runs.
            var sink: (@Sendable ([Float]) -> Void)?
            if DotSettings.liveTranscription {
                let (stream, feed) = AsyncStream<[Float]>.makeStream()
                liveAudio = (stream, feed)
                sink = { feed.yield($0) }
            }
            let meter = TapMeter(file: file, sampleRate: format.sampleRate, enterMs: enterMs, live: sink)

            // About 150 ms per buffer; the supported range for a tap is 100 to 400 ms.
            let frames = AVAudioFrameCount((format.sampleRate * 0.15).rounded())
            if #available(iOS 27.0, *) {
                DotLog.quick("audio.installTap.begin", "api=installAudioTap(readOnly) frames=\(frames)")
                do {
                    try input.installAudioTap(onBus: 0, bufferSize: frames, format: format,
                                              tapProvider: meter.makeProvider())
                    DotLog.quick("audio.installTap.ok", "ms=\(Self.since(enterMs))")
                } catch {
                    DotLog.quick("audio.installTap.failed", DotLog.describe(error))
                    throw error
                }
            } else {
                // The older call cannot report failure; "ok" only means it returned.
                DotLog.quick("audio.installTap.begin", "api=installTap(legacy) frames=\(frames)")
                input.installTap(onBus: 0, bufferSize: frames, format: format, block: meter.makeBlock())
                DotLog.quick("audio.installTap.ok", "ms=\(Self.since(enterMs)) (legacy call, no error reporting)")
            }
            engine.prepare()
            try step("audio.engineStarted", enterMs) { try engine.start() }

            self.engine = engine
            self.meter = meter
            sampleRate = format.sampleRate
            startedMs = DotLog.nowMs()
            phase = .recording
        } catch {
            let message = (error as? DotMicError)?.message ?? "The microphone could not start."
            DotLog.quick("start.error", DotLog.describe(error))
            return await failStart(message, noteID: newNote, activityID: newActivityID,
                                   sessionHeld: true, gen: gen, invocation: invocation)
        }

        // The microphone is running. Everything below may take its time.
        if DotSettings.startHaptic {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            DotLog.quick("haptic.start", "requested ms=\(Self.since(enterMs)) (whether it is felt from the background is for the owner to note)")
        }
        DotSettings.markRecording(newNote)
        DotReal.prune()
        // Everything the stop press will need, started now and never waited for: sign-in
        // refreshed, room verified, connections open; and the live socket if that is on.
        let liveRate = sampleRate
        let audio = liveAudio
        Task { @MainActor in
            DotReal.prewarm(noteID: newNote)
            if let audio { DotReal.startLive(noteID: newNote, sampleRate: liveRate, stream: audio.stream, feed: audio.feed) }
        }
        DotLog.line("audio.inputMuted", "muted=\(AVAudioApplication.shared.isInputMuted)")
        startRecordingBeat(gen: gen)
        startVolumeWatch()
        // A note that never reached Dot keeps its files, and is tried again now that the
        // microphone keeps this process running.
        let unsent = Set(DotReal.unsent.map(\.noteID))
        Task.detached(priority: .utility) { DotFiles.prune(keeping: newNote, pending: unsent) }
        if !unsent.isEmpty { Task { @MainActor in await self.recoverUnsent(via: "newNote") } }

        // Last, with the microphone long running: does this note get a screenshot now?
        // Only the Shortcut can take a screenshot at the start; elsewhere one is added by Back Tap.
        var wanted = shots == .every && source == "shortcut"
        if shots == .tilt, source == "shortcut" {
            let flatShot = DotSettings.tiltFlatScreenshot
            if let sample = await DotTilt.sample() {
                wanted = sample.flat == flatShot
                DotLog.line("tilt.decision", "note=\(newNote) \(sample.text) flat=\(sample.flat) flatMeansScreenshot=\(flatShot) "
                    + "screenshot=\(wanted)")
            } else {
                wanted = true
                DotLog.line("tilt.decision", "note=\(newNote) NO_SAMPLE within \(Int(DotTilt.capMs)) ms screenshot=true (the default)")
            }
        }
        screenshotAskedMs = wanted ? [newNote: DotLog.nowMs()] : [:]
        DotLog.line("start.screenshot", "note=\(newNote) source=\(source) mode=\(shots.rawValue) wanted=\(wanted) ms=\(Self.since(enterMs))")
        return .started(noteID: newNote, activityID: newActivityID, screenshot: wanted)
    }

    /// A start that did not work: release everything, then put the failure on a card instead of
    /// throwing (a thrown error would make Shortcuts show an alert over the app in front).
    private func failStart(_ message: String, noteID failedNote: String, activityID failedActivity: String?,
                           sessionHeld: Bool, gen: Int, invocation: String) async -> ToggleOutcome {
        tearDownAudio(deactivate: sessionHeld, why: "startFailed")
        cancelTasks()
        noteID = nil
        activityID = nil
        card = nil
        phase = .finalizing
        DotLog.milestone("start.failed", "inv=\(invocation) note=\(failedNote) message=\"\(message)\" "
            + "sessionReleased=\(sessionHeld) \(Self.appContext())")

        var state = State(phase: .failed, phaseStart: .now)
        state.note = message
        var shown = "no"
        if let failedActivity {
            let returned = await settle(seconds: 2) {
                await self.push(activityID: failedActivity, noteID: failedNote, state: state, staleAfter: nil,
                                label: "start.failed", gen: nil)
            }
            shown = returned ? "updatedExistingCard" : "updateTimedOut"
        } else if ActivityAuthorizationInfo().areActivitiesEnabled {
            do {
                state.noteID = failedNote
                let activity = try Activity.request(attributes: DotNoteAttributes(noteID: failedNote),
                                                    content: .init(state: state, staleDate: nil), pushType: nil)
                shown = "newFailedCard activity=\(activity.id)"
            } catch {
                shown = "cardRequestFailed \(DotLog.describe(error))"
            }
        }
        DotLog.line("start.failed.card", "note=\(failedNote) shown=\(shown)")
        if generation == gen { phase = .idle }
        return .failed(message)
    }

    private func step(_ name: String, _ enterMs: Double, _ detail: String = "", _ body: () throws -> Void) throws {
        do {
            try body()
            DotLog.quick(name, "ok ms=\(Self.since(enterMs))\(detail.isEmpty ? "" : " " + detail)")
        } catch {
            DotLog.quick(name, "FAILED ms=\(Self.since(enterMs)) \(DotLog.describe(error))")
            throw error
        }
    }

    private func optional(_ name: String, _ body: () throws -> Void) {
        do {
            try body()
            DotLog.quick(name, "ok")
        } catch {
            DotLog.quick(name, "failed (not fatal) \(DotLog.describe(error))")
        }
    }

    /// Keeps Bluetooth headphones on A2DP so music does not fall to call quality.
    private static func selectBuiltInMic(_ session: AVAudioSession) -> String {
        if session.currentRoute.inputs.first?.portType == .builtInMic { return "alreadySelected" }
        guard let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
            return "unavailable"
        }
        do {
            try session.setPreferredInput(builtIn)
            return "selected"
        } catch {
            return "failed \(DotLog.describe(error))"
        }
    }

    private func tearDownAudio(deactivate: Bool, why: String) {
        liveAudio?.feed.finish()
        liveAudio = nil
        volumeObservation?.invalidate()
        volumeObservation = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            if let stats = meter?.snapshot(), stats.discardedFrames > 0 {
                DotLog.line("audio.keptOpen", "discardedFrames=\(stats.discardedFrames) "
                    + "seconds=\(String(format: "%.1f", Double(stats.discardedFrames) / max(sampleRate, 1)))")
            }
            DotLog.line("audio.engineStopped", "why=\(why)")
        }
        engine = nil
        meter = nil
        guard deactivate else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            DotLog.line("audio.setInactive", "ok why=\(why)")
        } catch {
            DotLog.line("audio.setInactive", "FAILED why=\(why) \(DotLog.describe(error))")
        }
    }

    private func cancelTasks() {
        followUp?.cancel()
        followUp = nil
        recordingBeat?.cancel()
        recordingBeat = nil
        watchdog?.cancel()
        watchdog = nil
        watchers.forEach { $0.cancel() }
        watchers = []
    }

    /// While recording the card's stale date is pushed forward every 30 s. If the process dies
    /// the card turns to "Recording interrupted" 90 s later instead of saying "Listening" forever.
    private func startRecordingBeat(gen: Int) {
        recordingBeat = Task { @MainActor [self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.recordingBeatSeconds))
                guard !Task.isCancelled, generation == gen, phase == .recording else { return }
                await pushCard(label: "recording.heartbeat", gen: gen)
            }
        }
    }

    // MARK: Stop

    private func stop(reason: String, invocation: String) async {
        guard phase == .recording, let meter, let noteID else { return }
        phase = .finalizing
        let gen = generation
        let stopMs = DotLog.nowMs()
        let stopAt = Date()
        // Taken first, synchronously: from here on nothing else keeps the process running.
        let assertion = DotBackgroundTask("dot-wait", sinceMs: stopMs)
        let mode = DotSettings.afterStop
        // Decided once, here: the real Dot, or the fake answer the keep-alive experiments use.
        let real = DotReal.enabled
        let fakeBecause = DotSettings.realDot ? DotReal.unavailable : nil
        recordingBeat?.cancel()
        recordingBeat = nil
        DotLog.line("stop.enter", "inv=\(invocation) reason=\(reason) note=\(noteID) mode=\(mode.rawValue) "
            + "dot=\(real ? "real" : "fake")\(fakeBecause.map { "(\($0))" } ?? "") "
            + "\(Self.appContext()) settings[\(DotSettings.summary)]")
        // Written before anything can suspend this process: any later wake can finish the send.
        if real { DotReal.save(DotJob(noteID: noteID)) }

        let muted = AVAudioApplication.shared.isInputMuted
        let stats = meter.closeFile()
        // The recording is complete: tell the live session (if any) that no more audio comes.
        liveAudio?.feed.finish()
        liveAudio = nil
        DotReal.stopped(noteID, atMs: stopMs)
        if !real { DotReal.dropLive(noteID) }
        if mode == .keepSession {
            DotLog.line("audio.sessionKept", "MIC STILL ACTIVE: engine running, samples discarded until the answer "
                + "(mode c says nothing about what happens once the microphone is released)")
        } else {
            tearDownAudio(deactivate: true, why: "stop")
        }
        DotSettings.markRecording(nil)
        logStats(stats, noteID: noteID, inputMuted: muted)

        var keepAlive = mode.cardLabel
        if let fakeBecause { keepAlive = "Fake Dot: \(fakeBecause)" + (keepAlive.isEmpty ? "" : " · " + keepAlive) }
        if mode == .location || mode == .silentPlayback {
            if !DotKeepAlive.shared.start(mode, noteID: noteID) { keepAlive += " (failed to start)" }
        }
        if mode == .notificationWake {
            // Scheduled before the intent returns: after that nothing guarantees any run time.
            let armed = await DotWake.arm(noteID: noteID, stopAt: stopAt, delay: real ? 0 : DotSettings.answerDelay)
            guard generation == gen, phase == .finalizing else {
                assertion.end()
                return
            }
            if !armed { keepAlive += " (NOT armed: allow notifications)" }
        }

        var state = State(phase: .sending, phaseStart: .now)
        state.screenshot = card?.screenshot ?? false
        state.keepAlive = keepAlive
        state.real = real
        card = state
        cardStaleAfter = 90
        // The intent does not return before the card says "Sending" (or 2 s have passed).
        let returned = await settle(seconds: 2) { await self.pushCard(label: "sending", gen: gen) }
        DotLog.line("stop.sendingUpdate", "returned=\(returned) msSinceStop=\(Self.since(stopMs))")
        guard generation == gen, phase == .finalizing else {
            assertion.end()
            return
        }
        phase = .waiting
        if real {
            runRealAfterStop(noteID: noteID, assertion: assertion, stopMs: stopMs, gen: gen)
        } else {
            runAfterStop(noteID: noteID, mode: mode, assertion: assertion, stopMs: stopMs, gen: gen)
        }
    }

    private func logStats(_ stats: TapMeter.Stats, noteID: String, inputMuted: Bool) {
        let url = Self.noteFile(noteID)
        let audioSeconds = Double(stats.receivedFrames) / max(sampleRate, 1)
        let wallSeconds = (DotLog.nowMs() - startedMs) / 1000
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        // The file was closed by the meter; open it again to see what really reached the disk.
        var fileFrames: Int64 = -1
        var reopen = "ok"
        do {
            fileFrames = try AVAudioFile(forReading: url).length
        } catch {
            reopen = "FAILED \(DotLog.describe(error))"
        }
        let tailGapMs = stats.lastBufferAtMs.map { DotLog.nowMs() - $0 } ?? 0
        let seconds = stats.secondRmsDb.count

        let verdict: String
        if stats.receivedBuffers == 0 {
            verdict = "NO_BUFFERS"
        } else if stats.unsupportedBuffers == stats.receivedBuffers {
            verdict = "UNSUPPORTED_FORMAT"
        } else if stats.writtenFrames == 0 || fileFrames <= 0 {
            verdict = "WRITE_FAILED"
        } else if stats.peak < 0.0005 || stats.nonZeroRatio < 0.01 {
            verdict = "SILENT"
        } else if stats.writtenFrames != stats.receivedFrames || fileFrames != stats.writtenFrames
            || audioSeconds < wallSeconds * 0.9 - 0.5 || stats.longestGapMs > 1000
            || (seconds > 0 && stats.liveSeconds * 10 < seconds * 9) {
            verdict = "PARTIAL_CAPTURE"
        } else {
            verdict = "SIGNAL_PRESENT"
        }

        DotLog.milestone("stop.stats", "verdict=\(verdict) note=\(noteID) "
            + "receivedFrames=\(stats.receivedFrames) writtenFrames=\(stats.writtenFrames) fileFrames=\(fileFrames) "
            + "buffers=\(stats.receivedBuffers) unsupportedBuffers=\(stats.unsupportedBuffers) "
            + "audioSeconds=\(String(format: "%.2f", audioSeconds)) wallSeconds=\(String(format: "%.2f", wallSeconds)) "
            + "peak=\(String(format: "%.5f", stats.peak)) peakDb=\(Self.decibels(Double(stats.peak))) "
            + "rmsDb=\(Self.decibels(stats.rms)) nonZeroRatio=\(String(format: "%.3f", stats.nonZeroRatio)) "
            + "liveSeconds=\(stats.liveSeconds)/\(seconds) inputMuted=\(inputMuted) "
            + "writeErrors=\(stats.writeErrors) firstWriteError=\(stats.firstWriteError ?? "none") "
            + "file=\(url.lastPathComponent) fileBytes=\(bytes) reopen=\(reopen) "
            + "firstBufferMs=\(stats.firstBufferMs.map { String(Int($0)) } ?? "none")")
        DotLog.line("stop.timing", "note=\(noteID) longestGapMs=\(Int(stats.longestGapMs)) tailGapMs=\(Int(tailGapMs)) "
            + "droppedFrames=\(stats.droppedFrames) sampleClockJumps=\(stats.discontinuities) "
            + "callbackMaxMs=\(String(format: "%.2f", stats.callbackMaxMs)) "
            + "callbackMeanMs=\(String(format: "%.3f", stats.callbackMeanMs)) callbacks=\(stats.callbacks)")
        let shown = stats.secondRmsDb.prefix(180).map(String.init).joined(separator: ",")
        DotLog.line("stop.levels", "note=\(noteID) perSecondRmsDb=[\(shown)]\(seconds > 180 ? " (first 180 of \(seconds))" : "")")
    }

    /// The fake "Dot": sending, working (with heartbeats), then the answer.
    private func runAfterStop(noteID: String, mode: DotSettings.AfterStop, assertion: DotBackgroundTask,
                              stopMs: Double, gen: Int) {
        let delay = mode == .quick ? 2.0 : DotSettings.answerDelay
        let beatEvery = Double(DotSettings.heartbeatSeconds)
        if mode == .keepSession || mode == .location || mode == .silentPlayback {
            startWatchdog(seconds: delay + 20, mode: mode, gen: gen)
        }
        followUp = Task { @MainActor [self] in
            defer { assertion.end() }

            // A screenshot may still be on its way for a short note: give it up to 1 s.
            await waitForScreenshot(noteID: noteID, gen: gen)
            guard isCurrent(gen) else { return }
            DotLog.line("send.begin", "note=\(noteID) screenshot=\(card?.screenshot ?? false) (fake: nothing is uploaded)")

            let sendingFor = DotLog.nowMs() - stopMs
            if sendingFor < 700 { try? await Task.sleep(for: .milliseconds(Int(700 - sendingFor))) }
            guard isCurrent(gen) else { return }
            card?.phase = .working
            card?.phaseStart = .now
            // With no heartbeats the card must not call itself lost before the answer is due.
            // The same holds for mode f, where the process is expected to be suspended.
            cardStaleAfter = beatEvery > 0 && mode != .notificationWake ? max(90, beatEvery * 3) : delay + 60
            await pushCard(label: "working", gen: gen)

            // A tick every 5 s shows the process is running. A card update is only sent every
            // `heartbeat` seconds (or never), so the update budget is not what is being tested.
            let deadline = stopMs + delay * 1000
            var lastBeat = DotLog.nowMs()
            while isCurrent(gen) {
                let remaining = deadline - DotLog.nowMs()
                if remaining <= 0 { break }
                let nap = min(5000, remaining)
                let before = DotLog.nowMs()
                try? await Task.sleep(for: .milliseconds(Int(nap)))
                guard isCurrent(gen) else { return }
                let late = DotLog.nowMs() - before - nap
                DotLog.line("wait.tick", "mode=\(mode.rawValue) \"\(mode.cardLabel)\" sinceStopMs=\(Self.since(stopMs)) "
                    + "lateMs=\(Int(late)) \(late > 2000 ? "SCHEDULING_GAP " : "")\(Self.appContext()) "
                    + "\(DotKeepAlive.shared.status) discardedFrames=\(meter?.snapshot().discardedFrames ?? 0)")
                if beatEvery > 0, DotLog.nowMs() - lastBeat >= beatEvery * 1000 - 250, deadline - DotLog.nowMs() > 1000 {
                    lastBeat = DotLog.nowMs()
                    card?.beat += 1
                    await pushCard(label: "heartbeat", gen: gen)
                }
            }
            guard isCurrent(gen) else { return }
            if mode == .notificationWake {
                // Mode f tests the wake path: even if this process is still running when the
                // answer is due, only a "Check Dot Replies" run may deliver it.
                DotLog.milestone("wait.leftToWake", "note=\(noteID) sinceStopMs=\(Self.since(stopMs)) "
                    + "(still running at the deadline; the next wake delivers the answer) \(Self.appContext())")
                return
            }

            // Mode c's microphone is released and the phase set BEFORE the answer goes out, so
            // a quick tap on a choice always meets a recorder that knows it has answered.
            if engine != nil { tearDownAudio(deactivate: true, why: "beforeAnswer") }
            phase = .answered
            card = Self.answerState(screenshot: card?.screenshot ?? false)
            cardStaleAfter = nil
            let alert: AlertConfiguration? = DotSettings.alertOnAnswer
                ? AlertConfiguration(title: "Dot has a question",
                                     body: LocalizedStringResource(stringLiteral: card?.headline ?? ""),
                                     sound: .named("dot-silent.caf"))
                : nil
            await pushCard(label: "answer", alert: alert, gen: gen)
            guard isCurrent(gen) else { return }      // a choice was tapped meanwhile: it took over
            DotKeepAlive.shared.stop(why: "answerUpdateReturned")
            watchdog?.cancel()
            watchdog = nil
            // "updateReturned": the call came back. Only the owner can say the card changed.
            DotLog.milestone("answer.updateReturned", "note=\(noteID) sinceStopMs=\(Self.since(stopMs)) "
                + "mode=\(mode.rawValue) \(Self.appContext())")

            if DotSettings.exitAfterAnswer {
                DotLog.line("process.exit.scheduled", "exitAfterAnswer is on")
                do {
                    try await Task.sleep(for: .milliseconds(600))
                } catch {
                    return
                }
                guard isCurrent(gen), phase == .answered, engine == nil else {
                    DotLog.line("process.exit.skipped", "phase=\(phase.rawValue) (a newer note or a tap came first)")
                    return
                }
                DotLog.milestone("process.exit", "exitAfterAnswer is on")
                exit(0)
            }
        }
    }

    // MARK: Real Dot

    private static let realStaleSeconds: TimeInterval = 90
    /// A wake (button or automation) gets this long before its network work is cancelled.
    private static let wakeDeadlineSeconds = 25.0

    /// Background time ran out for a real-Dot run: cancel it. Its network calls stop at once,
    /// what was done is already saved in the job, and the next wake or Retry carries on.
    /// While the microphone or a keep-alive holds the process there is nothing to stop for.
    private func cancelOnExpiry<T>(_ work: Task<T, Never>, what: String, noteID target: String) {
        if engine != nil || DotKeepAlive.shared.active != nil {
            DotLog.line("run.expiry.ignored", "what=\(what) note=\(target) (the process is being kept alive)")
            return
        }
        DotLog.milestone("run.expired", "what=\(what) note=\(target) (cancelled; the job is saved and resumable)")
        work.cancel()
    }

    /// Runs `work` under its own background task, cancelled when that expires or after `deadline`.
    private func bounded<T: Sendable>(_ name: String, what: String, noteID target: String, deadline: Double? = nil,
                                      _ work: @escaping @MainActor () async -> T) async -> T {
        let assertion = DotBackgroundTask(name, sinceMs: DotLog.nowMs(), deadlineSeconds: deadline)
        let task = Task { @MainActor in await work() }
        assertion.onExpire = { [weak self] in self?.cancelOnExpiry(task, what: what, noteID: target) }
        let result = await task.value
        assertion.end()
        return result
    }

    /// Mode f: (re)arm the notification ladder for a request that is about to go out or to be
    /// waited for, so a wake exists even if this run is cut short.
    private func armWake(noteID target: String) async {
        guard DotSettings.afterStop == .notificationWake else { return }
        _ = await DotWake.arm(noteID: target, stopAt: Date(), delay: 0)
    }

    /// The real Dot after the stop press: transcribe, send, then poll while this process runs.
    /// Not kept as `followUp`: a new note ends the polling (by its generation) but never
    /// cancels a send on its way. Only running out of background time does.
    private func runRealAfterStop(noteID: String, assertion: DotBackgroundTask, stopMs: Double, gen: Int) {
        let work = Task { @MainActor [self] in
            defer { assertion.end() }
            // Transcription starts at once. Only the screenshot's side waits (up to 1 s) for
            // a screenshot that was asked for moments ago and may still be on its way.
            let sent = await realDeliver(noteID: noteID) { await self.waitForScreenshot(noteID: noteID, gen: gen) }
            guard sent, generation == gen else { return }
            await realWait(noteID: noteID, sinceMs: stopMs, gen: gen)
        }
        assertion.onExpire = { [weak self] in self?.cancelOnExpiry(work, what: "afterStop", noteID: noteID) }
    }

    /// Changes one note's card: through the recorder's own copy when the note is the current
    /// one, otherwise (a fresh process, or an older card) through what the system holds.
    private func changeCard(noteID target: String, staleAfter: TimeInterval?, label: String,
                            _ change: (inout State) -> Void) async {
        if target == noteID, let activityID, var state = card {
            change(&state)
            card = state
            cardStaleAfter = staleAfter
            await push(activityID: activityID, noteID: target, state: state, staleAfter: staleAfter, label: label, gen: nil)
        } else if let held = DotActivities.cards().first(where: { $0.noteID == target }) {
            var state = held.state
            change(&state)
            await push(activityID: held.id, noteID: target, state: state, staleAfter: staleAfter, label: label, gen: nil)
        } else {
            DotLog.line("activity.update.skipped", "\(label) note=\(target) reason=cardGone")
        }
    }

    /// Transcribes (if needed) and sends one note or choice, with the card following along.
    /// False = not sent. A failure is on the card (with Retry where sending again can work);
    /// an interrupted run leaves the card as it is, to go stale and offer "Check reply".
    private func realDeliver(noteID target: String, awaitScreenshot: @escaping @MainActor () async -> Void = {}) async -> Bool {
        // The card follows along, but the send never waits for a card update.
        let outcome = await DotReal.deliver(noteID: target, progress: { text in
            guard !text.isEmpty else { return }
            Task { @MainActor in
                guard DotReal.sending.contains(target) else { return }
                await self.changeCard(noteID: target, staleAfter: Self.realStaleSeconds, label: "sending") {
                    if $0.phase == .sending {
                        $0.note = text
                        $0.transcript = DotReal.job(target)?.text ?? $0.transcript
                    }
                }
            }
        }, awaitScreenshot: awaitScreenshot)
        switch outcome {
        case .busy:
            DotLog.line("send.busy", "note=\(target) (this process is already sending it)")
            return false
        case .interrupted, .dropped:
            return false
        case .failed(let message, let retry):
            await realFailed(noteID: target, message: message, why: "real.send", retry: retry)
            return false
        case .ok:
            let job = DotReal.job(target)
            await changeCard(noteID: target, staleAfter: Self.realStaleSeconds, label: "working") {
                $0.phase = .working
                $0.phaseStart = .now
                $0.beat = 0
                $0.retry = false
                $0.real = true
                // What I said (or the choice I tapped), quoted on the card while Dot works.
                $0.transcript = job?.choice ?? job?.text ?? ""
                // A screenshot that was taken but could not be attached is said, not hidden.
                $0.note = job?.withoutScreenshot == true ? "Sent without the screenshot" : ""
            }
            return true
        }
    }

    /// A failed card that says why, with Retry when sending again can work.
    private func realFailed(noteID target: String, message: String, why: String, retry: Bool = true) async {
        if target == noteID {
            failCurrent(message: message, why: why, retry: retry)
            return
        }
        DotLog.milestone("note.failed", "note=\(target) why=\(why) message=\"\(message)\"")
        DotWake.disarm(why: why, ifNote: target)
        await changeCard(noteID: target, staleAfter: nil, label: "failed") {
            $0.phase = .failed
            $0.phaseStart = .now
            $0.options = []
            $0.note = message
            $0.retry = retry
            $0.real = true
        }
    }

    /// Sends every note that never reached Dot, whether or not a card still shows it: the
    /// saved jobs are the record, not the cards. Called by every wake and at each new recording.
    func recoverUnsent(via: String, except: Set<String> = []) async {
        for job in DotReal.unsent where !except.contains(job.noteID) && !DotReal.sending.contains(job.noteID) {
            let target = job.noteID
            let hasCard = DotActivities.cards().contains { $0.noteID == target }
            guard job.attempts < DotReal.attemptLimit else {
                DotLog.line("recover.skipped", "note=\(target) via=\(via) attempts=\(job.attempts) (limit reached; Retry on its card still works)")
                continue
            }
            DotLog.milestone("recover.unsent", "note=\(target) via=\(via) attempt=\(job.attempts + 1) transcribed=\(job.text != nil) "
                + "uploaded=\(job.fileID != nil) posted=\(job.posted) hasCard=\(hasCard)")
            let began = DotLog.nowMs()
            let sent = await bounded("dot-recover", what: "recover", noteID: target, deadline: Self.wakeDeadlineSeconds) {
                if hasCard {
                    await self.changeCard(noteID: target, staleAfter: Self.realStaleSeconds, label: "recover") {
                        $0.phase = .sending
                        $0.phaseStart = .now
                        $0.note = ""
                        $0.retry = false
                        $0.real = true
                    }
                }
                return await self.realDeliver(noteID: target)
            }
            guard sent else { continue }
            if DotActivities.cards().contains(where: { $0.noteID == target }) {
                realFollow(noteID: target, sinceMs: began)
            } else {
                // No card is left to show the reply: Dot has the note, and the answer is in ChatGPT.
                DotReal.remove(target)
            }
        }
    }

    /// After a send that a button or a recovery started: poll for as long as this process is
    /// allowed to run, under a background task of its own.
    private func realFollow(noteID target: String, sinceMs: Double) {
        let isCurrent = target == noteID
        if isCurrent { phase = .waiting }
        let gen: Int? = isCurrent ? generation : nil
        Task { @MainActor [self] in
            await armWake(noteID: target)
            await bounded("dot-wait", what: "follow", noteID: target) {
                await self.realWait(noteID: target, sinceMs: sinceMs, gen: gen)
            }
        }
    }

    /// Asks Dot again and again while this process runs: every 2 s for three minutes, then every
    /// 5 s, backing off after errors. Every other wake (Check reply, Check Dot Replies) does the
    /// same single check through `realCheck`; whichever sees the reply first puts it on the card.
    private func realWait(noteID target: String, sinceMs: Double, gen: Int?) async {
        let mode = DotSettings.afterStop
        let beatEvery = Double(DotSettings.heartbeatSeconds)
        var lastBeat = DotLog.nowMs()
        var lastTick = lastBeat
        var misses = 0
        var polls = 0
        func current() -> Bool { !Task.isCancelled && (gen == nil || generation == gen) }
        func waiting() -> Bool {
            let phase = DotActivities.cards().first(where: { $0.noteID == target })?.state.phase
            return phase == .sending || phase == .working
        }
        // Dot never answers within the first second and a half, so the first look is then;
        // after that every second for half a minute, then every 2 s, then every 5 s.
        let waitBegan = DotLog.nowMs()
        try? await Task.sleep(for: .milliseconds(1500))
        while current(), waiting() {
            let age = (DotLog.nowMs() - sinceMs) / 1000
            if age > DotReal.pollCapSeconds {
                // Stop holding the microphone, location or playback; the card goes stale and
                // offers "Check reply", and in mode f the ladder carries on.
                DotLog.milestone("wait.capReached", "note=\(target) mode=\(mode.rawValue) polls=\(polls) capS=\(Int(DotReal.pollCapSeconds))")
                if target == noteID {
                    if engine != nil { tearDownAudio(deactivate: true, why: "pollCap") }
                    DotKeepAlive.shared.stop(why: "pollCap")
                }
                return
            }
            let reply = await DotReal.check(noteID: target, via: "inProcess")
            polls += 1
            guard current() else { return }
            switch reply {
            case .answer(let answer):
                await realAnswered(noteID: target, answer: answer, via: "inProcess", alert: DotSettings.alertOnAnswer,
                                   invocation: "inProcess")
                return
            case .ended(let text):
                await realEnded(noteID: target, text: text, via: "inProcess")
                return
            case .failed(let message, let fatal):
                if fatal {
                    await realFailed(noteID: target, message: message, why: "real.check")
                    return
                }
                misses += 1
            case .none:
                misses = 0
            }
            let waited = (DotLog.nowMs() - waitBegan) / 1000
            let nap = misses > 0 ? Double(min(60, misses * 4)) : waited < 30 ? 1 : age < 180 ? 2 : 5
            try? await Task.sleep(for: .milliseconds(Int(nap * 1000)))
            guard current() else { return }
            let now = DotLog.nowMs()
            if now - lastTick >= 5000 {
                lastTick = now
                DotLog.line("wait.tick", "mode=\(mode.rawValue) \"\(mode.cardLabel)\" real polls=\(polls) misses=\(misses) "
                    + "sinceStopMs=\(Self.since(sinceMs)) \(Self.appContext()) \(DotKeepAlive.shared.status)")
            }
            if beatEvery > 0, now - lastBeat >= beatEvery * 1000 - 250, waiting() {
                lastBeat = now
                await changeCard(noteID: target, staleAfter: Self.realStaleSeconds, label: "heartbeat") { $0.beat += 1 }
            }
        }
    }

    /// One real check for one card, from a wake: the Check reply or Retry button, or a run of
    /// "Check Dot Replies". A note that was never confirmed as sent (its process died, the run
    /// was cut short, or the send failed) is sent first, resuming where it stopped. The whole
    /// run has a deadline; what it does not finish, the next one does. True = an answer is on
    /// the card.
    private func realCheck(_ held: DotActivities.Card, via: String, alert: Bool, invocation: String) async -> Bool {
        let target = held.noteID
        return await bounded("dot-check", what: via, noteID: target, deadline: Self.wakeDeadlineSeconds) {
            await self.realCheckNow(held, via: via, alert: alert, invocation: invocation)
        }
    }

    private func realCheckNow(_ held: DotActivities.Card, via: String, alert: Bool, invocation: String) async -> Bool {
        let target = held.noteID
        let began = DotLog.nowMs()
        guard let job = DotReal.job(target) else {
            // A real card whose request is no longer on record: say so. Never the fake answer.
            DotLog.milestone("check.real", "inv=\(invocation) note=\(target) via=\(via) result=STATE_LOST")
            await realFailed(noteID: target, message: DotError.stateLost.message, why: "real.stateLost", retry: false)
            return false
        }
        if job.outbound == nil {
            guard !DotReal.sending.contains(target) else {
                DotLog.line("check.real", "inv=\(invocation) note=\(target) via=\(via) result=stillSending")
                return false
            }
            DotLog.line("check.resend", "inv=\(invocation) note=\(target) via=\(via) transcribed=\(job.text != nil) "
                + "uploaded=\(job.fileID != nil) posted=\(job.posted) cardPhase=\(held.state.phase.rawValue)")
            await changeCard(noteID: target, staleAfter: Self.realStaleSeconds, label: "resend") {
                $0.phase = .sending
                $0.phaseStart = .now
                $0.note = ""
                $0.retry = false
                $0.real = true
            }
            await armWake(noteID: target)
            guard await realDeliver(noteID: target) else { return false }
            realFollow(noteID: target, sinceMs: began)
            return false
        }
        let wasFailed = held.state.phase == .failed
        if wasFailed {
            await changeCard(noteID: target, staleAfter: Self.realStaleSeconds, label: "recheck") {
                $0.phase = .working
                $0.phaseStart = .now
                $0.note = ""
                $0.retry = false
            }
        }
        switch await DotReal.check(noteID: target, via: via) {
        case .answer(let answer):
            await realAnswered(noteID: target, answer: answer, via: via, alert: alert, invocation: invocation)
            return true
        case .ended(let text):
            await realEnded(noteID: target, text: text, via: via)
            return true
        case .failed(let message, let fatal):
            if fatal { await realFailed(noteID: target, message: message, why: "real.check") }
            return false
        case .none:
            guard !Task.isCancelled else { return false }
            // The card shows that a check ran: its update number rises and "Stalled" clears.
            await changeCard(noteID: target, staleAfter: Self.realStaleSeconds, label: "check.none") { $0.beat += 1 }
            // A retry after a failed check: the failure stopped all waiting, so start it again.
            if wasFailed { realFollow(noteID: target, sinceMs: began) }
            return false
        }
    }

    /// Dot's reply goes on the card: a question with its choices, or the Done line. What a
    /// tapped choice replies to is saved BEFORE the card can be tapped.
    private func realAnswered(noteID target: String, answer: DotAnswer, via: String, alert: Bool, invocation: String) async {
        guard let held = DotActivities.cards().first(where: { $0.noteID == target }) else {
            DotLog.line("answer.skipped", "note=\(target) via=\(via) reason=cardGone")
            return
        }
        // Dot can follow its answer with choice buttons: only those may replace an answer.
        let shown = held.state.phase == .answer || held.state.phase == .done
        guard !shown || (held.state.options.isEmpty && !answer.options.isEmpty) else { return }
        guard DotReal.answered(target, answer: answer) else {
            DotLog.line("answer.skipped", "note=\(target) via=\(via) reason=staleResult (the request changed while it was checked)")
            return
        }
        let asks = answer.input || !answer.options.isEmpty
        var state = State(phase: asks ? .answer : .done, phaseStart: .now)
        state.screenshot = held.state.screenshot
        state.real = true
        state.answerID = answer.id
        state.linkLabel = answer.link?.label ?? ""
        state.linkURL = answer.link?.url ?? ""
        state.detail = answer.detail
        if asks {
            state.headline = answer.text
            state.options = answer.options
        } else {
            state.note = answer.text
        }
        await deliverAnswer(to: held, state: state, via: via, alert: alert, invocation: invocation)
        if !shown { DotReal.timeline(target, event: "answer", via: via) }
        guard answer.options.isEmpty, !shown else { return }
        // As in dot-helper: keep looking for 25 s in case the buttons arrive in a second
        // message. Under a background task of its own, and cancelled when that runs out.
        let gen = generation
        Task { @MainActor [self] in
            await bounded("dot-linger", what: "linger", noteID: target) {
                let until = DotLog.nowMs() + 25_000
                while DotLog.nowMs() < until {
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled, self.generation == gen else { return }
                    if case .answer(let later) = await DotReal.check(noteID: target, via: "linger"), !later.options.isEmpty {
                        guard !Task.isCancelled, self.generation == gen else { return }
                        await self.realAnswered(noteID: target, answer: later, via: "linger", alert: false, invocation: invocation)
                        return
                    }
                }
            }
        }
    }

    /// Nothing more will come for this request (the conversation moved on, or a day passed).
    private func realEnded(noteID target: String, text: String, via: String) async {
        guard let held = DotActivities.cards().first(where: { $0.noteID == target }) else { return }
        var state = State(phase: .done, phaseStart: .now)
        state.screenshot = held.state.screenshot
        state.real = true
        state.note = text
        await deliverAnswer(to: held, state: state, via: via, alert: false, invocation: via)
        DotReal.remove(target)
    }

    private func waitForScreenshot(noteID: String, gen: Int) async {
        let began = DotLog.nowMs()
        let inFlight = (screenshotsInFlight[noteID] ?? 0) > 0
        // Only one that a Shortcut was told to take in the last 3 s can still be on its way.
        let young = screenshotAskedMs[noteID].map { began - $0 < 3000 } ?? false
        guard card?.screenshot != true, inFlight || young else {
            DotLog.line("stop.screenshotWait", "note=\(noteID) waitedMs=0 result=\(card?.screenshot == true ? "alreadyAttached" : "noneExpected")")
            return
        }
        while isCurrent(gen), card?.screenshot != true, DotLog.nowMs() - began < 1000 {
            try? await Task.sleep(for: .milliseconds(100))
        }
        DotLog.line("stop.screenshotWait", "note=\(noteID) waitedMs=\(Self.since(began)) inFlightAtStop=\(inFlight) "
            + "result=\(card?.screenshot == true ? "attached" : "timeout")")
    }

    /// Modes c, d and e hold something open while waiting. This releases it if the answer
    /// never comes, so a stuck wait cannot hold the microphone or location for ever.
    private func startWatchdog(seconds: Double, mode: DotSettings.AfterStop, gen: Int) {
        watchdog = Task { @MainActor [self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            guard generation == gen, phase == .waiting else { return }
            DotLog.milestone("wait.watchdog", "TIMEOUT mode=\(mode.rawValue) capSeconds=\(Int(seconds)) \(Self.appContext())")
            failCurrent(message: "No answer within \(Int(seconds)) s (\(mode.cardLabel)).", why: "watchdog")
        }
    }

    private func isCurrent(_ gen: Int) -> Bool { !Task.isCancelled && generation == gen }

    private static func answerState(screenshot: Bool) -> State {
        let headline = DotSettings.longHeadline
            ? "Which time works for dinner on Friday? Alex can only do early, Robin prefers late, "
                + "and the restaurant will hold a table for fifteen minutes at most."
            : "Which time works for dinner?"
        let all = ["7:00 pm", "8:30 pm", "9:15 pm", "Tomorrow", "Skip dinner"]
        var state = State(phase: .answer, phaseStart: .now)
        state.screenshot = screenshot
        state.headline = headline
        state.options = Array(all.prefix(DotSettings.optionCount))
        return state
    }

    /// Runs `work`, but stops waiting for it after `seconds`. Used wherever an intent must not
    /// hang on an ActivityKit call that never returns.
    private func settle(seconds: Double, _ work: @escaping @MainActor () async -> Void) async -> Bool {
        final class Once { var done = false }
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Task { @MainActor in
                await work()
                if !once.done {
                    once.done = true
                    continuation.resume(returning: true)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                if !once.done {
                    once.done = true
                    continuation.resume(returning: false)
                }
            }
        }
    }

    // MARK: Live Activity updates

    /// Pushes the current note's card as it stands now.
    private func pushCard(label: String, alert: AlertConfiguration? = nil, gen: Int) async {
        guard generation == gen, let activityID, let noteID, let card else {
            DotLog.line("activity.update.skipped", "\(label) reason=noteNoLongerCurrent")
            return
        }
        await push(activityID: activityID, noteID: noteID, state: card, staleAfter: cardStaleAfter,
                   alert: alert, label: label, gen: gen)
    }

    /// One update. Updates to the same activity run strictly one after another, in the order
    /// they were asked for, each with a rising sequence number and its own timestamp.
    ///
    /// `update` never throws and returns nothing, so ".returned" means only that the call came
    /// back; `observed` is what the local handle holds afterwards. Whether the card on screen
    /// changed is what the owner watches for, and what `activity.content.observed` hints at.
    @discardableResult
    private func push(activityID: String, noteID: String, state: State, staleAfter: TimeInterval?,
                      alert: AlertConfiguration? = nil, label: String, gen: Int?,
                      takeover: Bool = false) async -> DotActivities.Card? {
        updateSequence += 1
        let sequence = updateSequence
        // Every update passes here: cut Dot's text to what the card can show, set the debug line.
        var state = state.fittedForCard(debug: DotSettings.debugCard, plainCompact: DotSettings.plainCompact)
        state.seq = sequence
        state.noteID = noteID
        let timestamp = Date()
        let staleDate = staleAfter.map { timestamp.addingTimeInterval($0) }
        let tag = "seq=\(sequence) \(label) activity=\(activityID) note=\(noteID)"
        let previous = updateChains[activityID]
        let work = Task { @MainActor [self] () -> DotActivities.Card? in
            await previous?.value
            if let gen, generation != gen || self.noteID != noteID {
                DotLog.line("activity.update.skipped", "\(tag) reason=noteNoLongerCurrent")
                return nil
            }
            // A card belongs to one note at a time: once a later note took it over, nothing
            // that an earlier note still had on its way may be drawn on it.
            if !takeover, let owner = DotActivities.cards().first(where: { $0.id == activityID })?.noteID, owner != noteID {
                DotLog.line("activity.update.skipped", "\(tag) reason=cardTakenOverBy note=\(owner)")
                return nil
            }
            let began = DotLog.nowMs()
            DotLog.line("activity.update.try", "\(tag) requested=\(state.phase.rawValue)/beat\(state.beat) "
                + "stale=\(DotActivities.staleText(staleDate)) alert=\(alert != nil) \(Self.appContext())")
            let result = await DotActivities.update(
                id: activityID, content: ActivityContent(state: state, staleDate: staleDate, relevanceScore: DotActivities.relevance),
                alert: alert, timestamp: timestamp)
            if let held = result.card {
                DotLog.line("activity.update.returned", "\(tag) ms=\(Self.since(began)) activityState=\(held.activityState) "
                    + "observed=\(held.state.phase.rawValue)/beat\(held.state.beat)/seq\(held.state.seq) "
                    + "observedStale=\(DotActivities.staleText(held.staleDate))")
            } else {
                DotLog.line("activity.update.returned", "\(tag) TARGET_MISSING (no activity with this id exists any more)")
            }
            return result.card
        }
        updateChains[activityID] = Task { _ = await work.value }
        return await work.value
    }

    private func watch(_ id: String) {
        watchers = [
            Task { await DotActivities.watchStates(id: id) },
            Task { await DotActivities.watchContent(id: id) },
        ]
    }

    /// Called by the state watcher for every lifecycle change the system reports.
    func activityStateChanged(id: String, noteID changedNote: String, state: ActivityState) async {
        DotLog.line("activity.state", "\(state) activity=\(id) note=\(changedNote)")
        // Swiped away, or ended by the system: whatever the note was doing stops now, whether
        // or not this process still holds the microphone.
        if state == .dismissed || state == .ended, id == activityID {
            await endCurrentNote(reason: "activity.\(state)", endCard: false)
        }
    }

    // MARK: Screenshot

    /// Called when the screenshot intent starts handling an image, before any slow work.
    func screenshotIncoming(noteID shotNote: String) -> String {
        screenshotsInFlight[shotNote, default: 0] += 1
        return shotNote == noteID ? "current phase=\(phase.rawValue)" : "notCurrent currentNote=\(noteID ?? "none")"
    }

    /// "Dot Screenshot Wanted" (the Back Tap Shortcut): the current note's id if a screenshot
    /// should be taken for it now. Only while recording, and only the first one: a note that
    /// has a screenshot, or was told to take one in the last 4 s, gets no second one.
    func screenshotWanted() -> (noteID: String?, why: String) {
        guard phase == .recording, let noteID else { return (nil, "notRecording phase=\(phase.rawValue)") }
        if card?.screenshot == true { return (nil, "alreadyAttached") }
        if (screenshotsInFlight[noteID] ?? 0) > 0 { return (nil, "oneOnItsWay") }
        let now = DotLog.nowMs()
        if let asked = screenshotAskedMs[noteID], now - asked < 4000 { return (nil, "askedMsAgo=\(Int(now - asked))") }
        screenshotAskedMs[noteID] = now
        return (noteID, "ok")
    }

    /// Called when the image has been checked and written (or not).
    func screenshotProcessed(noteID shotNote: String, saved: Bool, invocation: String) async {
        screenshotsInFlight[shotNote, default: 1] -= 1
        guard saved else { return }
        guard shotNote == noteID else {
            DotLog.line("screenshot.unassociated", "inv=\(invocation) INCONCLUSIVE note=\(shotNote) is not the current note "
                + "(\(noteID ?? "none")); the file was saved but nothing was marked attached")
            return
        }
        switch phase {
        case .recording, .finalizing, .waiting:
            guard card?.phase == .recording || card?.phase == .sending || card?.phase == .working,
                  DotReal.job(shotNote)?.posted != true else { fallthrough }
            card?.screenshot = true
            DotLog.line("screenshot.attached", "inv=\(invocation) note=\(shotNote) during=\(phase.rawValue) "
                + "afterStopPress=\(phase != .recording)")
            // Sent to Dot's room right away, so the stop press has nothing left to upload.
            DotReal.uploadScreenshot(noteID: shotNote)
            await pushCard(label: "screenshot", gen: generation)
        case .idle, .starting, .answered:
            DotLog.line("screenshot.late", "inv=\(invocation) INCONCLUSIVE note=\(shotNote) phase=\(phase.rawValue): "
                + "saved, but the note had already been sent without it")
        }
    }

    // MARK: Buttons (each acts only on the note whose card it was drawn on)

    func stopFromButton(noteID target: String, source: String, invocation: String) async {
        DotLog.line("button.stop", "inv=\(invocation) note=\(target) source=\(source) phase=\(phase.rawValue) \(Self.appContext())")
        guard target == noteID else {
            // Not this process's note: at most an orphaned card, which is only removed.
            await endCards(noteID: target, reason: "button.stop.orphan", invocation: invocation)
            return
        }
        guard phase == .recording else {
            DotLog.line("button.stop.ignored", "inv=\(invocation) note=\(target) phase=\(phase.rawValue) (already stopped)")
            return
        }
        await stop(reason: "stopIntent.\(source)", invocation: invocation)
        DotLog.line("button.stop.completed", "inv=\(invocation) note=\(target) source=\(source)")
    }

    /// Two volume-button presses within 0.4 s (an optional experiment).
    func volumeChanged(atMs: Double, value: Float) async {
        DotLog.line("audio.volumeChange", "value=\(String(format: "%.3f", value)) phase=\(phase.rawValue)")
        guard phase == .recording, DotSettings.volumeStop else { return }
        if let last = lastVolumeChangeMs, atMs - last <= 400 {
            lastVolumeChangeMs = nil
            DotLog.line("stop.volumeDoublePress", "gapMs=\(Int(atMs - last))")
            await stop(reason: "volumeDoublePress", invocation: "volume")
        } else {
            lastVolumeChangeMs = atMs
        }
    }

    private func startVolumeWatch() {
        guard DotSettings.volumeStop else { return }
        lastVolumeChangeMs = nil
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { _, change in
            let at = DotLog.nowMs()
            let value = change.newValue ?? -1
            Task { @MainActor in await DotRecorder.shared.volumeChanged(atMs: at, value: value) }
        }
        DotLog.line("audio.volumeWatch", "on (does nothing at minimum or maximum volume: no change is reported there)")
    }

    func answer(noteID target: String, choice: String, answerID: String? = nil, index: Int? = nil,
                invocation: String) async {
        DotLog.sensitive("button.answer", "inv=\(invocation) note=\(target) index=\(index.map(String.init) ?? "none") "
            + "phase=\(phase.rawValue) \(Self.appContext())", content: "choice=\"\(choice)\"")
        guard !answering.contains(target) else {
            DotLog.line("button.answer.ignored", "inv=\(invocation) note=\(target) (an earlier tap is still being handled)")
            return
        }
        // Looked up from the system, not from memory: this may be a fresh process.
        guard let held = DotActivities.cards().first(where: { $0.noteID == target }) else {
            DotLog.line("button.answer.rejected", "inv=\(invocation) note=\(target) TARGET_MISSING")
            return
        }
        guard held.state.phase == .answer, held.state.options.contains(choice) else {
            DotLog.line("button.answer.rejected", "inv=\(invocation) note=\(target) cardPhase=\(held.state.phase.rawValue) "
                + "choiceOffered=\(held.state.options.contains(choice))")
            return
        }
        // A real card sends the choice back to Dot as a reply to the answer it was drawn on.
        // What it replies to was saved before the card showed the choices; if that is gone,
        // the card says so. A real card never takes the fake path below.
        let real = held.state.real
        if real, DotReal.choose(target, answerID: answerID ?? held.state.answerID, index: index, label: choice) == nil {
            let lost = DotReal.job(target)?.answer == nil
            DotLog.milestone("button.answer.rejected", "inv=\(invocation) note=\(target) "
                + (lost ? "STATE_LOST (no saved answer for this real card)" : "STALE_TAP (not a choice of the answer on record)"))
            if lost { await realFailed(noteID: target, message: DotError.stateLost.message, why: "real.choice.stateLost", retry: false) }
            return
        }
        // Everything below is reserved before the first await.
        answering.insert(target)
        let began = DotLog.nowMs()
        let assertion = DotBackgroundTask("dot-choice", sinceMs: began)
        let isCurrent = target == noteID
        if isCurrent {
            generation += 1
            followUp?.cancel()
            followUp = nil
            watchdog?.cancel()
            watchdog = nil
            phase = .waiting
        }
        let gen = generation

        // The real app has to wait again after a choice, so the card says so first.
        var state = held.state
        state.phase = .working
        state.phaseStart = .now
        state.options = []
        state.beat = 0
        state.note = ""
        state.transcript = choice
        if isCurrent {
            card = state
            cardStaleAfter = 90
        }
        state.answerID = ""
        await push(activityID: held.id, noteID: target, state: state, staleAfter: 90, label: "choice.sent", gen: nil)
        answering.remove(target)
        if real {
            // Not kept as `followUp`: a new note must never cancel a choice on its way to Dot.
            // Only running out of background time stops it, and then the wake armed here (mode f)
            // or "Check reply" on the stalled card sends it.
            let work = Task { @MainActor [self] in
                defer { assertion.end() }
                await armWake(noteID: target)
                if await realDeliver(noteID: target) { realFollow(noteID: target, sinceMs: began) }
            }
            assertion.onExpire = { [weak self] in self?.cancelOnExpiry(work, what: "choice", noteID: target) }
            return
        }

        let finish = Task { @MainActor [self] in
            defer { assertion.end() }
            try? await Task.sleep(for: .seconds(3))
            if isCurrent, generation != gen || Task.isCancelled { return }
            guard let now = DotActivities.cards().first(where: { $0.noteID == target }), now.state.phase == .working else {
                DotLog.line("choice.followUp.skipped", "note=\(target) (the card is gone or has moved on)")
                return
            }
            var done = now.state
            done.phase = .done
            done.phaseStart = .now
            done.note = "Sent: \(choice)"
            if isCurrent {
                card = done
                cardStaleAfter = nil
            }
            await push(activityID: held.id, noteID: target, state: done, staleAfter: nil, label: "done", gen: nil)
            if isCurrent, generation == gen {
                DotKeepAlive.shared.stop(why: "choiceFollowUpDone")
                if phase == .waiting { phase = .idle }
            }
            DotLog.line("choice.followUp.done", "note=\(target) msSinceTap=\(Self.since(began))")
        }
        if isCurrent { followUp = finish }
    }

    /// "Check reply" on a card that lost contact: the app was woken in the background by the
    /// tap. Deliver the (fake) answer now. This is the fallback if no keep-alive survives.
    func checkReply(noteID target: String, invocation: String) async {
        DotLog.milestone("button.checkReply", "inv=\(invocation) note=\(target) wokenProcessKnowsNote=\(target == noteID) "
            + "phase=\(phase.rawValue) \(Self.appContext())")
        guard let held = DotActivities.cards().first(where: { $0.noteID == target }) else {
            DotLog.line("button.checkReply.rejected", "inv=\(invocation) note=\(target) TARGET_MISSING")
            return
        }
        let retry = held.state.phase == .failed && held.state.retry
        guard Self.isWaiting(held) || retry else {
            DotLog.line("button.checkReply.rejected", "inv=\(invocation) note=\(target) cardPhase=\(held.state.phase.rawValue)")
            return
        }
        if held.state.real || DotReal.job(target) != nil {
            _ = await realCheck(held, via: retry ? "retryButton" : "checkReplyButton", alert: false, invocation: invocation)
            return
        }
        guard !retry else { return }
        await deliverAnswer(to: held, state: Self.answerState(screenshot: held.state.screenshot),
                            via: "checkReplyButton", alert: false, invocation: invocation)
    }

    /// The "Check Dot Replies" intent (a Shortcuts automation, or run by hand): delivers the
    /// answer to every note still waiting, including one that lost contact. Returns how many.
    /// `holding`: a note whose answer is not due yet (mode f); it is left waiting.
    /// `unanswered`: notes sent to the real Dot that were checked and have no reply yet.
    func checkAllReplies(invocation: String, holding: String? = nil) async
        -> (delivered: Int, waitingNotes: [String], unanswered: [String]) {
        let waiting = DotActivities.cards().filter(Self.isWaiting)
        // First the notes that never reached Dot and have no waiting card to trigger them
        // (the process died before the card said "Sending", or a newer note took the card).
        await recoverUnsent(via: "checkRepliesIntent", except: Set(waiting.map(\.noteID)))
        guard !waiting.isEmpty else {
            DotLog.line("check.noneWaiting", "inv=\(invocation) cards=\(DotActivities.cards().count) (nothing to deliver)")
            return (0, [], [])
        }
        var delivered = 0
        var unanswered: [String] = []
        for held in waiting where held.noteID != holding {
            if held.state.real || DotReal.job(held.noteID) != nil {
                if await realCheck(held, via: "checkRepliesIntent", alert: DotSettings.alertOnAnswer, invocation: invocation) {
                    delivered += 1
                } else {
                    unanswered.append(held.noteID)
                }
                continue
            }
            delivered += 1
            DotLog.line("check.deliver", "inv=\(invocation) note=\(held.noteID) cardPhase=\(held.state.phase.rawValue) "
                + "activityState=\(held.activityState) wokenProcessKnowsNote=\(held.noteID == noteID)")
            await deliverAnswer(to: held, state: Self.answerState(screenshot: held.state.screenshot),
                                via: "checkRepliesIntent", alert: DotSettings.alertOnAnswer, invocation: invocation)
        }
        return (delivered, waiting.map(\.noteID), unanswered)
    }

    /// Waiting for Dot, stale or not. For the fake Dot only the wait for the first answer counts
    /// (not the follow-up after a choice); a real request is waited for in both cases.
    private static func isWaiting(_ held: DotActivities.Card) -> Bool {
        (held.state.phase == .sending || held.state.phase == .working)
            && (held.state.note.isEmpty || held.state.real || DotReal.job(held.noteID) != nil)
            && held.activityState != .ended && held.activityState != .dismissed
    }

    /// Puts an answer (fake or real) on a card, whichever process that card belongs to.
    private func deliverAnswer(to held: DotActivities.Card, state: State, via: String, alert wantsAlert: Bool,
                               invocation: String) async {
        let began = DotLog.nowMs()
        let assertion = DotBackgroundTask("dot-check", sinceMs: began)
        defer { assertion.end() }
        if held.noteID == noteID {
            // This process was still handling the note: stop its own wait before any await.
            generation += 1
            followUp?.cancel()
            followUp = nil
            watchdog?.cancel()
            watchdog = nil
            if engine != nil { tearDownAudio(deactivate: true, why: via) }
            DotKeepAlive.shared.stop(why: via)
            phase = .answered
            card = state
            cardStaleAfter = nil
        }
        DotWake.disarm(why: "answer.\(via)", ifNote: held.noteID)
        let alert: AlertConfiguration? = wantsAlert
            ? Self.answerAlert(state)
            : nil
        await push(activityID: held.id, noteID: held.noteID, state: state, staleAfter: nil, alert: alert,
                   label: "answer.\(via)", gen: nil)
        clearLater(state, noteID: held.noteID)
        DotLog.milestone("answer.updateReturned", "inv=\(invocation) note=\(held.noteID) via=\(via) "
            + "ms=\(Self.since(began)) \(Self.appContext())")
    }

    /// The alert that makes the island expand (and what a watch shows): the answer itself as
    /// the title, the previewed detail as the body.
    private static func answerAlert(_ state: State) -> AlertConfiguration {
        let answer = state.phase == .done ? state.note : state.headline
        let title = State.clip(answer.isEmpty ? "Dot answered" : answer, to: 80)
        let body = state.detail.isEmpty ? (state.options.isEmpty ? "" : state.options.prefix(4).joined(separator: " · ")) : state.detail
        return AlertConfiguration(title: LocalizedStringResource(stringLiteral: title),
                                  body: LocalizedStringResource(stringLiteral: body),
                                  sound: .named("dot-silent.caf"))
    }

    /// "Clear finished answers after": a plain finished answer's card is removed later, if this
    /// process is still running then and the card still shows that answer. Never a card with
    /// choices, a question or a failure.
    private func clearLater(_ state: State, noteID target: String) {
        let seconds = DotSettings.clearDoneAfter
        guard seconds > 0, state.phase == .done, state.options.isEmpty else { return }
        let answer = state.answerID
        Task { @MainActor [self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let held = DotActivities.cards().first(where: { $0.noteID == target }),
                  held.state.phase == .done, held.state.answerID == answer, held.state.options.isEmpty else { return }
            DotLog.line("answer.autoClear", "note=\(target) afterSeconds=\(seconds)")
            if target == noteID, phase == .answered {
                await endCurrentNote(reason: "autoClear", endCard: true)
            } else {
                await endCards(noteID: target, reason: "autoClear", invocation: "autoClear")
            }
        }
    }

    /// I tapped the card and went to Dot to read the answer there: its card has done its job.
    /// Only a finished answer or a question without choices; a card with choices stays.
    func wentToDot(noteID target: String) async {
        guard let held = DotActivities.cards().first(where: { $0.noteID == target }),
              held.state.phase == .done || (held.state.phase == .answer && held.state.options.isEmpty) else { return }
        DotLog.line("answer.clearedOnOpen", "note=\(target) phase=\(held.state.phase.rawValue)")
        if target == noteID, phase == .answered {
            await endCurrentNote(reason: "openedDot", endCard: true)
        } else {
            await endCards(noteID: target, reason: "openedDot", invocation: "openedDot")
        }
    }

    /// Cancel and Dismiss: remove this note's card, and if it is the current note, drop
    /// everything it was doing. Any other note is left alone.
    func remove(noteID target: String, reason: String, invocation: String) async {
        DotLog.line("button.remove", "inv=\(invocation) reason=\(reason) note=\(target) "
            + "isCurrent=\(target == noteID) phase=\(phase.rawValue) \(Self.appContext())")
        DotReal.remove(target)      // a send already on its way still goes out; nothing waits for its reply
        if target == noteID {
            await endCurrentNote(reason: reason, endCard: true)
        } else {
            // A fresh process does not know the note, but its ladder may still be armed.
            DotWake.disarm(why: reason, ifNote: target)
            await endCards(noteID: target, reason: reason, invocation: invocation)
        }
    }

    private func endCards(noteID target: String, reason: String, invocation: String) async {
        let ids = DotActivities.cards().filter { $0.noteID == target }.map(\.id)
        if ids.isEmpty {
            DotLog.line("activity.ended", "inv=\(invocation) reason=\(reason) note=\(target) TARGET_MISSING")
            return
        }
        for id in ids {
            let found = await DotActivities.end(id: id)
            updateChains[id] = nil
            DotLog.line("activity.ended", "inv=\(invocation) reason=\(reason) note=\(target) activity=\(id) found=\(found)")
        }
    }

    /// Drops the current note: its tasks, its microphone or keep-alive, and (optionally) its
    /// card. The recorder stays "finalizing" until the card is really gone, so a press that
    /// arrives meanwhile cannot start a note in the middle of the teardown.
    private func endCurrentNote(reason: String, endCard: Bool) async {
        DotLog.line("note.end", "reason=\(reason) note=\(noteID ?? "none") phase=\(phase.rawValue) \(Self.appContext())")
        generation += 1
        let gen = generation
        cancelTasks()
        if engine != nil {
            if phase == .recording, let noteID, let stats = meter?.closeFile() {
                logStats(stats, noteID: noteID, inputMuted: AVAudioApplication.shared.isInputMuted)
            }
            tearDownAudio(deactivate: true, why: reason)
        }
        DotKeepAlive.shared.stop(why: reason)
        if let noteID { DotWake.disarm(why: reason, ifNote: noteID) }
        DotSettings.markRecording(nil)
        let endedActivity = activityID
        let endedNote = noteID ?? "none"
        activityID = nil
        noteID = nil
        card = nil
        guard endCard, let endedActivity else {
            phase = .idle
            return
        }
        phase = .finalizing
        var found = false
        let returned = await settle(seconds: 2) { found = await DotActivities.end(id: endedActivity) }
        updateChains[endedActivity] = nil
        DotLog.line("activity.ended", "reason=\(reason) note=\(endedNote) activity=\(endedActivity) "
            + "returned=\(returned) found=\(found)")
        if generation == gen { phase = .idle }
    }

    /// The current note cannot go on (capture stopped, or a wait timed out): release what it
    /// holds and leave a failed card that says why. Never called from inside an audio callback.
    private func failCurrent(message: String, why: String, retry: Bool = false) {
        generation += 1
        followUp?.cancel()
        followUp = nil
        recordingBeat?.cancel()
        recordingBeat = nil
        watchdog?.cancel()
        watchdog = nil
        if engine != nil {
            if phase == .recording, let noteID, let stats = meter?.closeFile() {
                logStats(stats, noteID: noteID, inputMuted: AVAudioApplication.shared.isInputMuted)
            }
            tearDownAudio(deactivate: true, why: why)
        }
        DotKeepAlive.shared.stop(why: why)
        if let noteID { DotWake.disarm(why: why, ifNote: noteID) }
        DotSettings.markRecording(nil)
        phase = .idle
        guard let activityID, let noteID else { return }
        DotLog.milestone("note.failed", "note=\(noteID) why=\(why) message=\"\(message)\"")
        var state = State(phase: .failed, phaseStart: .now)
        state.screenshot = card?.screenshot ?? false
        state.note = message
        state.retry = retry
        state.real = card?.real ?? false
        card = state
        cardStaleAfter = nil
        Task { await push(activityID: activityID, noteID: noteID, state: state, staleAfter: nil, label: "failed", gen: nil) }
    }

    // MARK: Audio interruptions

    /// Arrives on the main actor, after the notification callback has returned. The engine is
    /// never stopped or released from inside its own callback (that can deadlock).
    func audioEvent(_ name: String, engineID: ObjectIdentifier?, force: Bool, recheck: Bool = true) {
        guard let engine else {
            DotLog.line("audio.event.noEngine", "\(name) phase=\(phase.rawValue) \(DotKeepAlive.shared.status)")
            return
        }
        let currentID = ObjectIdentifier(engine)
        if let engineID, engineID != currentID {
            DotLog.line("audio.event.otherEngine", "\(name) (about an engine that is no longer in use)")
            return
        }
        let running = engine.isRunning
        DotLog.line("audio.event.check", "\(name) engineRunning=\(running) force=\(force) phase=\(phase.rawValue) "
            + "generation=\(generation) note=\(noteID ?? "none")")
        if running, !force {
            // The engine may not have noticed yet; look once more shortly.
            if recheck {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    self.audioEvent("\(name).recheck", engineID: currentID, force: false, recheck: false)
                }
            }
            return
        }
        failCurrent(message: phase == .recording ? "Recording interrupted (\(name))."
                        : "Lost the microphone while waiting (\(name)).",
                    why: name)
    }

    private nonisolated static func report(_ name: String, engineID: ObjectIdentifier? = nil, force: Bool = false) {
        Task { @MainActor in DotRecorder.shared.audioEvent(name, engineID: engineID, force: force) }
    }

    private func observeAudioNotifications() {
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 99
            let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt ?? 99
            let began = type == AVAudioSession.InterruptionType.began.rawValue
            DotLog.line("audio.interruption", "type=\(began ? "began" : "ended") reason=\(reason)")
            if began { Self.report("interruption.began") }
        }
        center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 99
            DotLog.line("audio.routeChange", "reason=\(reason)")
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { _ in
            DotLog.line("audio.mediaServicesReset")
            Self.report("mediaServicesReset", force: true)
        }
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { note in
            let engineID = (note.object as? AVAudioEngine).map { ObjectIdentifier($0) }
            DotLog.line("audio.engineConfigurationChange")
            Self.report("engineConfigurationChange", engineID: engineID)
        }
        center.addObserver(forName: AVAudioApplication.inputMuteStateChangeNotification, object: nil, queue: nil) { note in
            let muted = note.userInfo?[AVAudioApplication.muteStateKey] as? Bool
            DotLog.line("audio.inputMuteChanged", "muted=\(muted.map { "\($0)" } ?? "unknown")")
        }
        if #available(iOS 27.0, *) {
            center.addObserver(forName: AVAudioSession.didBecomeActiveNotification, object: nil, queue: nil) { _ in
                DotLog.line("audio.session.didBecomeActive")
            }
            center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: nil) { note in
                let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                let source = context.map { $0.source == .system ? "system" : "app" } ?? "unknown"
                let reason = context?.interruptionContext.map { "\($0.reason.rawValue)" } ?? "none"
                DotLog.line("audio.session.didBecomeInactive", "source=\(source) interruptionReason=\(reason)")
                // "app" is our own setActive(false). Anything else took the session from us.
                if source != "app" { Self.report("session.inactive.\(source)") }
            }
            center.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: nil, queue: nil) { note in
                let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                let text = context.map { $0.recommendation == .shouldResume ? "shouldResume" : "shouldNotResume" } ?? "unknown"
                DotLog.line("audio.session.resumptionRecommendation", "recommendation=\(text) (the app never resumes by itself)")
            }
        }
    }

    // MARK: Diagnostics

    static func appContext() -> String {
        let app = UIApplication.shared
        let state = switch app.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        let remaining = app.backgroundTimeRemaining
        let text = remaining > 1_000_000 ? "unlimited" : String(format: "%.1fs", remaining)
        return "appState=\(state) bgRemaining=\(text)"
    }

    private static func since(_ ms: Double) -> Int { Int(DotLog.nowMs() - ms) }

    private static func decibels(_ linear: Double) -> String {
        linear > 0 ? String(format: "%.1f", 20 * log10(linear)) : "-inf"
    }

    private static func routeText(_ session: AVAudioSession) -> String {
        let route = session.currentRoute
        let inputs = route.inputs.map(\.portType.rawValue).joined(separator: ",")
        let outputs = route.outputs.map(\.portType.rawValue).joined(separator: ",")
        return "in=[\(inputs)] out=[\(outputs)] sampleRate=\(session.sampleRate) "
            + "inputAvailable=\(session.isInputAvailable) otherAudioPlaying=\(session.isOtherAudioPlaying)"
    }
}

/// Recordings and screenshots are kept under their note id. Only the newest few stay, so
/// daily use does not slowly fill the phone.
enum DotFiles {
    static let notesKept = 5

    /// `pending`: notes not yet confirmed by Dot's service; their files are never removed.
    static func prune(keeping current: String, pending: Set<String> = []) {
        let manager = FileManager.default
        guard let all = try? manager.contentsOfDirectory(
            at: DotLog.documents, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        let notes = all.filter { $0.lastPathComponent.hasPrefix("note-") }.sorted { modified($0) > modified($1) }
        let keptIDs = Set(notes.prefix(notesKept).map { noteID(of: $0) } + [current]).union(pending)
        var removed = 0
        for url in all {
            let name = url.lastPathComponent
            guard name.hasPrefix("note-") || name.hasPrefix("screenshot-") else { continue }
            let id = noteID(of: url)
            // Screenshots that could not be tied to a note are kept as one file and overwritten.
            if keptIDs.contains(id) || id == "unassociated" { continue }
            if (try? manager.removeItem(at: url)) != nil { removed += 1 }
        }
        if removed > 0 { DotLog.lineAsync("files.pruned", "removed=\(removed) notesKept=\(keptIDs.count)") }
    }

    /// "note-1a2b3c4d.caf" and "screenshot-1a2b3c4d-small.jpg" both give "1a2b3c4d".
    private static func noteID(of url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        let parts = stem.split(separator: "-")
        return parts.count >= 2 ? String(parts[1]) : ""
    }
}
