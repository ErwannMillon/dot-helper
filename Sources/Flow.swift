import AppKit

// A real AppKit text destination for Flow's paste and accessibility insertion.
// Only a user-requested submission can consume a paste into this field.
final class FlowTarget: NSTextView {
    var screenshot: () -> Void = {}
    var stop: () -> Void = {}
    var discard: (Bool) -> Void = { _ in }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if !event.isARepeat { discard(true) }
            return
        }
        if hasMarkedText() { super.keyDown(with: event); return }
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           event.charactersIgnoringModifiers?.lowercased() == "x" {
            if !event.isARepeat { discard(false) }
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat && !event.modifierFlags.contains(.shift) { stop() }
            return
        }
        if event.modifierFlags.intersection([.control, .command, .option, .shift]).isEmpty,
           event.charactersIgnoringModifiers?.lowercased() == "s" {
            if !event.isARepeat { screenshot() }
            return
        }
        // Only an insertion from Flow or an explicit paste can become a note.
        if event.modifierFlags.contains(.command) { super.keyDown(with: event) }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "v" {
            pasteAsPlainText(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func cancelOperation(_ sender: Any?) { discard(true) }
}

final class Flow {
    private let field = FlowTarget(frame: NSRect(x: 130, y: 33, width: 190, height: 22))
    private weak var panel: Overlay?
    private var timer: Timer?
    private var generation = 0
    private var opened = Date.distantPast
    private var started: Date?
    private var stopping = false
    private var gate = Transcript()
    private var start = FlowStart()
    var status: (String) -> Void = { _ in }
    var failed: (String) -> Void = { _ in }
    var received: (String) -> Void = { _ in }
    var attach: () -> Void = {}
    var submit: () -> Void = {}
    var cancel: (Bool) -> Void = { _ in }
    var active: Bool { start.active }
    var cancelLateStart: () -> Void = {}
    private var requestedStop = false

    init() {
        field.drawsBackground = false
        field.isRichText = false
        field.textColor = .clear
        field.insertionPointColor = .clear
        field.focusRingType = .none
        // This field receives a transcript. System writing overlays would
        // otherwise appear over the recording controls.
        if #available(macOS 15.0, *) { field.writingToolsBehavior = .none }
        field.inlinePredictionType = .no
        field.isAutomaticTextCompletionEnabled = false
        field.isAutomaticTextReplacementEnabled = false
        field.isAutomaticSpellingCorrectionEnabled = false
        field.isContinuousSpellCheckingEnabled = false
        field.allowsUndo = false
        field.setAccessibilityLabel("Voice note to Dot")
        field.screenshot = { [weak self] in self?.attach() }
        field.stop = { [weak self] in self?.submit() }
        field.discard = { [weak self] in self?.cancel($0) }
    }

    // Force the registered Wispr bundle and never activate its dashboard.
    private func command(_ start: Bool, _ completion: @escaping (Bool) -> Void) {
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: "com.electron.wispr-flow"),
              let url = URL(string: start ? "wispr-flow://start-hands-free" : "wispr-flow://stop-hands-free")
        else { completion(false); return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        workspace.open([url], withApplicationAt: app, configuration: config) { app, error in
            DispatchQueue.main.async { completion(app != nil && error == nil) }
        }
    }

    func begin(in panel: Overlay) {
        reset()
        self.panel = panel
        opened = Date()
        panel.acceptsKeys = true
        panel.contentView?.addSubview(field, positioned: .below, relativeTo: nil)
        panel.noteField = field
        panel.initialFirstResponder = field
        panel.lost = { [weak self] in
            guard let self, self.active, !self.stopping else { return }
            self.status("Click ↑ to finish")
        }
        panel.show(.bottom)
        let epoch = generation
        status("Listening")
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == epoch else { return }
            guard self.focus() else { self.failed("Couldn’t focus the note. Try again."); return }
            self.start.open(epoch)
            self.command(true) { [weak self] ok in
                guard let self else { return }
                switch self.start.finish(epoch, success: ok) {
                case .stale: return
                case .cancel: self.cancelLateStart(); return
                case .failed: self.failed("Open Wispr Flow and try again."); return
                case .ready: self.started = Date()
                }
                if self.requestedStop { self.sendStop() }
            }
        }
        // Flow can consume Escape before the text view gets keyDown. Observe
        // only Escape during this recording. Leave the original press to Flow.
        var escape = EscapePress(held: Self.escapeDown)
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            guard let self, self.generation == epoch else { return }
            if escape.pressed(Self.escapeDown) {
                self.cancel(true)
                return
            }
            self.readField()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private static var escapeDown: Bool {
        CGEventSource.keyState(.hidSystemState, key: 53)
    }

    private var focused: Bool {
        panel?.isKeyWindow == true && panel?.firstResponder === field
    }

    private func focus() -> Bool {
        guard let panel, panel.isVisible else { return false }
        panel.makeKey()
        return panel.makeFirstResponder(field) && panel.isKeyWindow && panel.firstResponder === field
    }

    func finish() {
        guard !stopping, !requestedStop else { return }
        guard focus() else { failed("Refocus the note and try again."); return }
        requestedStop = true
        status("Transcribing")
        if started != nil { sendStop() }
    }

    private func sendStop() {
        guard let started, !stopping else { return }
        stopping = true
        let epoch = generation
        // Flow treats a second press within 500 ms as cancel. Launch Services
        // can finish opening the URL before the recorder has actually started.
        let delay = max(0, 1 - Date().timeIntervalSince(started))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == epoch else { return }
            guard self.focused else { self.failed("Dot lost focus. Nothing was sent."); return }
            // Ignore any old paste or text typed before this specific stop.
            self.field.string = ""
            self.gate.stop(at: Date())
            self.command(false) { [weak self] ok in
                guard let self, self.generation == epoch else { return }
                if !ok { self.failed("Stop Wispr Flow manually. Nothing was sent.") }
            }
        }
    }

    // The stop URL transcribes and pastes. Cancellation must use Flow's separate
    // Escape command. Never wait for a paste or transmit a draft on this path.
    static func askFlowToCancel(_ unavailable: @escaping () -> Void) {
        let workspace = NSWorkspace.shared
        let bundle = "com.hegenberg.BetterTouchTool"
        guard let app = workspace.urlForApplication(withBundleIdentifier: bundle),
              !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty else {
            unavailable()
            return
        }
        var link = URLComponents(string: "btt://trigger_action/")!
        let action = #"{"BTTPredefinedActionType":264,"BTTShortcutToSend":"53","BTTActionSendKeyboardShortcutLowLevel":true}"#
        link.queryItems = [URLQueryItem(name: "json", value: action)]
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        workspace.open([link.url!], withApplicationAt: app, configuration: config) { _, error in
            if error != nil { DispatchQueue.main.async { unavailable() } }
        }
    }

    private func readField() {
        if started == nil && Date().timeIntervalSince(opened) > 8 {
            failed("Wispr Flow didn’t start. Open Flow and try again.")
            return
        }
        switch gate.step(field.string, at: Date(), focused: focused) {
        case .wait: break
        case .sent(let value):
            reset()
            received(value)
        case .lostTarget: failed("Dot lost focus. Nothing was sent.")
        case .noTranscript: failed("No transcript from Wispr Flow. Check Flow and try again.")
        }
    }

    func reset() {
        generation += 1
        timer?.invalidate()
        timer = nil
        panel?.lost = {}
        panel?.noteField = nil
        field.string = ""
        field.removeFromSuperview()
        panel?.initialFirstResponder = nil
        panel?.acceptsKeys = false
        panel = nil
        gate.cancel()
        start.reset()
        stopping = false
        requestedStop = false
        started = nil
    }
}
