import SwiftUI
import AppKit

// Runs a focus session: shows the task once a minute, and puts a screen that asks
// for a reason over any app that is not part of it.
final class FocusControl: NSObject {
    static let signal = Notification.Name("local.dot-helper.focus")
    let surface = FocusSurface()
    var report: (String) -> Void = { _ in }     // the finished session, in words, for Dot
    var numbers: (Int) -> Void = { _ in }       // how many number keys the summary wants
    var cardBusy: () -> Bool = { false }        // Dot's own card is on screen
    var judge: (Note) async -> String? = { _ in nil }   // sends a reason to Dot and returns its reply

    private let defaults = UserDefaults.standard
    private var toasts = [Overlay]()   // one for each display
    private lazy var card = Overlay(FocusCardHost(focus: surface), size: NSSize(width: 330, height: 360))
    private lazy var gate: Overlay = {
        let panel = Overlay(GateHost(focus: surface), size: NSSize(width: 480, height: 440), editable: true)
        panel.escape = { [weak self] in self?.back() }
        return panel
    }()
    private var dims = [NSWindow]()
    private var tick: Timer?
    private var toastOff: DispatchWorkItem?
    private var cardOff: DispatchWorkItem?
    private var recheck: DispatchWorkItem?
    private var blocked: NSRunningApplication?
    private var lastGood: NSRunningApplication?
    private var held = false
    private var status: NSStatusItem?
    private var awake: NSObjectProtocol?        // keeps macOS from slowing the minute timer
    var summaryShowing: Bool { surface.finished != nil }

    override init() {
        super.init()
        surface.back = { [weak self] in self?.back() }
        surface.pass = { [weak self] in self?.pass() }
        surface.end = { [weak self] in self?.finish() }
        surface.extend = { [weak self] in self?.extend($0) }
        surface.close = { [weak self] in self?.closeSummary() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.check(app)
        }
    }

    // MARK: Session

    func restore() {
        guard let data = defaults.data(forKey: "focus"),
              let saved = try? JSONDecoder().decode(FocusSession.self, from: data) else { return }
        guard saved.end > Date() else { defaults.removeObject(forKey: "focus"); return }
        surface.session = saved
        schedule()
        menuBar()
        checkFront()
    }

    func apply(_ directive: FocusDirective, quiet: Bool = false) {
        switch directive {
        case .end: finish()
        case let .start(task, minutes, apps, open):
            let found = FocusApps.match(apps, installed: Self.installed())
            // Apps were named but none is installed under that name: block nothing, instead of everything.
            let nothing = !open && found.isEmpty
            start(task: task, minutes: minutes, allowed: open || nothing ? [] : found, quiet: quiet)
            if open || nothing {
                surface.session?.open = true
                surface.session?.blocked = open ? found : []
                save()
                checkFront()
            }
        }
    }

    func start(task: String, minutes: Int, allowed: [String], quiet: Bool) {
        closeGate()
        closeSummary()
        surface.now = Date()
        surface.session = FocusSession(task: task, start: Date(), minutes: minutes, allowed: allowed)
        save()
        schedule()
        menuBar()
        // After a reply from Dot, its own card takes the place beside the shortcuts.
        if quiet { flash(seconds: 4) } else { showCard(seconds: 6) }
        checkFront()
    }

    private func save() {
        if let session = surface.session, let data = try? JSONEncoder().encode(session) { defaults.set(data, forKey: "focus") }
        else { defaults.removeObject(forKey: "focus") }
    }

    // Wakes at each whole minute of the session.
    private func schedule() {
        tick?.invalidate()
        guard let session = surface.session else {
            if let awake { ProcessInfo.processInfo.endActivity(awake) }
            awake = nil
            return
        }
        // A background app's timers are held back by App Nap. The toast has to be on time.
        if awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Focus session")
        }
        let elapsed = Date().timeIntervalSince(session.start)
        let next = min(session.end.timeIntervalSince(session.start), (elapsed / 60).rounded(.down) * 60 + 60)
        // A plain timer, not a delayed block: a delayed block may run seconds late.
        let timer = Timer(timeInterval: max(0.2, next - elapsed), repeats: false) { [weak self] _ in
            guard let self, let session = surface.session else { return }
            surface.now = Date()
            if Date() >= session.end.addingTimeInterval(-0.5) { finish(); return }
            menuBar()
            if surface.blocked == nil { flash() }
            schedule()
        }
        tick = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func finish() {
        guard let session = surface.session else { return }
        tick?.invalidate(); recheck?.cancel()
        closeGate()
        surface.session = nil
        save()
        schedule()
        menuBar()
        var done = session
        done.minutes = max(1, min(session.minutes, Int((Date().timeIntervalSince(session.start) / 60).rounded())))
        surface.finished = done
        numbers(2)
        showCard()
        var words = "Focus session ended, for your notes only. No reply needed. Task: \(done.task). Length: \(FocusSession.length(done.minutes))."
        if done.detours.isEmpty { words += " No detours." }
        for detour in done.detours { words += " Opened \(detour.name) because: \(detour.reason)." }
        // A session cut short within a few minutes is not worth a line in Dot's history.
        if Date().timeIntervalSince(session.start) >= 300 { report(words) }
    }

    private func extend(_ minutes: Int) {
        guard var session = surface.finished else { return }
        closeSummary()
        session.minutes = Int((Date().timeIntervalSince(session.start) / 60).rounded(.up)) + minutes
        surface.now = Date()
        surface.session = session
        save()
        schedule()
        menuBar()
        flash(seconds: 3)
        checkFront()
    }

    private func closeSummary() {
        guard surface.finished != nil else { return }
        surface.finished = nil
        numbers(0)
        card.orderOut(nil)
    }

    // The summary's rows, picked with Control, Shift and a number.
    func pick(_ number: Int) -> Bool {
        guard surface.finished != nil else { return false }
        if number == 1 { closeSummary() } else if number == 2 { extend(15) }
        return true
    }

    // MARK: Menu bar

    // While a session runs, the menu bar carries the ring and the task. A click shows the card.
    private func menuBar() {
        guard let session = surface.session else {
            // Hidden, not removed: removing it makes macOS forget its place in the menu bar,
            // and the next session would appear as a new item for Thaw to file away.
            status?.isVisible = false
            return
        }
        if status == nil {
            status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            status?.autosaveName = "DotHelperFocus"   // keeps the place it is dragged to
            status?.button?.target = self
            status?.button?.action = #selector(menuBarClicked)
            status?.button?.imagePosition = .imageLeading
            status?.button?.font = .systemFont(ofSize: 13, weight: .medium)
        }
        status?.isVisible = true
        let name = session.task.count > 22 ? session.task.prefix(21) + "…" : session.task
        status?.button?.image = Self.ring(session.progress())
        status?.button?.title = " " + name
        status?.button?.toolTip = "\(session.task), \(FocusSession.length(session.left())) left"
        // A fixed name: menu bar managers such as Thaw know an item by it, and remember where it was put.
        status?.button?.setAccessibilityLabel("Focus session")
    }
    @objc private func menuBarClicked() { showCard(seconds: 6) }

    static func ring(_ progress: Double) -> NSImage {
        let image = NSImage(size: NSSize(width: 15, height: 15), flipped: false) { rect in
            let box = rect.insetBy(dx: 1.5, dy: 1.5)
            let track = NSBezierPath(ovalIn: box)
            track.lineWidth = 2
            NSColor.black.withAlphaComponent(0.28).setStroke()
            track.stroke()
            let arc = NSBezierPath()
            arc.appendArc(withCenter: NSPoint(x: box.midX, y: box.midY), radius: box.width / 2, startAngle: 90,
                          endAngle: 90 - 360 * CGFloat(max(0.03, min(1, progress))), clockwise: true)
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            NSColor.black.setStroke()
            arc.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: Toast and card

    // The reminder shows in the middle of every display, with a pulse around the display's edge,
    // so it is seen wherever the eyes are. Nothing is dimmed and it never takes a click.
    // Shows the reminder now, to try it. Without a session it shows a sample one and starts nothing.
    func remind() {
        guard surface.blocked == nil else { return }
        if surface.session == nil {
            surface.demo = FocusSession(task: "Pricing page copy", start: Date().addingTimeInterval(-18 * 60), minutes: 45, allowed: [])
        }
        surface.now = Date()
        flash()
    }

    private func flash(seconds: Double = 3) {
        guard surface.session != nil || surface.demo != nil else { return }
        toastOff?.cancel()
        let screens = NSScreen.screens
        while toasts.count < screens.count {
            let panel = Overlay(ToastHost(focus: surface), size: NSSize(width: 720, height: 84))
            panel.ignoresMouseEvents = true
            toasts.append(panel)
        }
        for extra in toasts.dropFirst(screens.count) { extra.orderOut(nil) }
        let showing = Array(toasts.prefix(screens.count))
        for (toast, display) in zip(showing, screens) {
            toast.setFrame(display.frame, display: true)
            toast.alphaValue = 0
            toast.orderFrontRegardless()
        }
        surface.beat += 1
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for toast in showing { toast.animator().alphaValue = 1 }
        }
        let item = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.45
                for toast in showing { toast.animator().alphaValue = 0 }
            }, completionHandler: { [weak self] in
                for toast in showing where toast.alphaValue == 0 { toast.orderOut(nil) }
                if showing.allSatisfy({ $0.alphaValue == 0 }) { self?.surface.demo = nil }
            })
        }
        toastOff = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func showCard(seconds: Double? = nil) {
        cardOff?.cancel()
        guard !cardBusy() else { return }
        surface.now = Date()
        card.show(held ? .beside : .right, slide: true)
        guard let seconds else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, !held, surface.finished == nil else { return }
            card.orderOut(nil)
        }
        cardOff = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    // Holding Control and Shift shows the session, unless Dot's card is there.
    func hold(_ down: Bool) {
        held = down
        guard surface.session != nil || surface.finished != nil else { return }
        if down { showCard() } else if surface.finished == nil { card.orderOut(nil) } else { showCard() }
    }
    // Dot's card is about to take the same place.
    func yield() { cardOff?.cancel(); card.orderOut(nil) }

    // MARK: Gate

    private func checkFront() {
        if let front = NSWorkspace.shared.frontmostApplication { check(front) }
    }

    private func check(_ app: NSRunningApplication) {
        guard let session = surface.session, session.end > Date() else { return }
        guard app.activationPolicy == .regular, let id = app.bundleIdentifier,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        // An app built to run in the background is never part of the question, even when it
        // briefly counts as a regular app because a settings window is open.
        if Self.backgroundApp(app) { return }
        if session.allows(id) {
            lastGood = app
            if surface.blocked != nil { closeGate() }
            return
        }
        guard blocked?.processIdentifier != app.processIdentifier || surface.blocked == nil else { return }
        blocked = app
        surface.reason = ""
        surface.judging = false
        surface.verdict = nil
        surface.now = Date()
        surface.blocked = FocusApp(id: id, name: app.localizedName ?? FocusApp.named(id).name)
        showGate()
    }

    private func showGate() {
        for toast in toasts { toast.orderOut(nil) }
        card.orderOut(nil)
        for window in dims { window.orderOut(nil) }
        dims = NSScreen.screens.map { screen in
            let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.level = .statusBar
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
            window.isOpaque = false
            window.hasShadow = false
            window.animationBehavior = .none
            let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: screen.frame.size))
            blur.material = .fullScreenUI
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.alphaValue = 0.93
            window.contentView = blur
            window.backgroundColor = NSColor.black.withAlphaComponent(0.25)
            window.orderFrontRegardless()
            return window
        }
        let screen = (NSScreen.main ?? Overlay.screenAtPointer).frame
        gate.setFrameOrigin(NSPoint(x: (screen.midX - gate.frame.width / 2).rounded(),
                                    y: (screen.midY - gate.frame.height / 2 + 30).rounded()))
        gate.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        gate.makeKeyAndOrderFront(nil)
        surface.asking += 1
    }

    private func closeGate() {
        recheck?.cancel()
        gate.orderOut(nil)
        for window in dims { window.orderOut(nil) }
        dims = []
        surface.blocked = nil
        surface.judging = false
        surface.verdict = nil
        blocked = nil
    }

    private func back() {
        let app = blocked
        closeGate()
        app?.hide()
        if let good = lastGood, !good.isTerminated { good.activate() }
    }

    // The reason goes to Dot, which allows or refuses it. Escape still goes back while waiting.
    private func pass() {
        guard let session = surface.session, let app = surface.blocked, !surface.judging,
              FocusSession.accepts(reason: surface.reason) else { return }
        let reason = surface.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        var note = Note(text: reason)
        note.raw = FocusVerdict.request(session, app: app.name, reason: reason, tag: note.tag)
        surface.judging = true
        surface.verdict = nil
        let asked = surface.asking
        Task { @MainActor in
            let reply = await judge(note)
            guard surface.asking == asked, surface.blocked == app, surface.judging else { return }
            surface.judging = false
            guard let reply, let verdict = FocusVerdict.parse(reply, tag: note.tag) else {
                // Dot is unreachable or said something else. Do not lock me out.
                grant(reason + " (Dot did not answer)")
                return
            }
            if verdict.allow { grant(reason) }
            else { surface.verdict = verdict.words.isEmpty ? "Dot says no." : "Dot: " + verdict.words }
        }
    }

    private func grant(_ reason: String) {
        guard var session = surface.session, let app = surface.blocked else { return }
        session.detours.append(.init(app: app.id, name: app.name, reason: String(reason.prefix(200)), date: Date()))
        session.passes[app.id] = Date().addingTimeInterval(300)
        surface.session = session
        save()
        closeGate()
        // When the five minutes are over, the app asks again if it is still in front.
        let item = DispatchWorkItem { [weak self] in self?.checkFront() }
        recheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 300.5, execute: item)
    }

    private static var backgroundKnown = [String: Bool]()
    static func backgroundApp(_ app: NSRunningApplication) -> Bool {
        guard let id = app.bundleIdentifier else { return true }
        if let known = backgroundKnown[id] { return known }
        let info = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary } ?? [:]
        func on(_ key: String) -> Bool {
            if let flag = info[key] as? Bool { return flag }
            if let text = info[key] as? String { return text == "1" || text.lowercased() == "yes" || text.lowercased() == "true" }
            return (info[key] as? NSNumber)?.boolValue ?? false
        }
        let background = on("LSUIElement") || on("LSBackgroundOnly")
        backgroundKnown[id] = background
        return background
    }

    // MARK: Installed apps

    static func installed() -> [(name: String, id: String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var found = [(name: String, id: String)]()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier, let name = app.localizedName { found.append((name, id)) }
        }
        for folder in ["/Applications", "/Applications/Utilities", "/System/Applications",
                       "/System/Applications/Utilities", home + "/Applications"] {
            for item in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where item.hasSuffix(".app") {
                guard let id = Bundle(path: folder + "/" + item)?.bundleIdentifier else { continue }
                found.append((String(item.dropLast(4)), id))
            }
        }
        return found
    }
}

private struct ToastHost: View {
    @ObservedObject var focus: FocusSurface
    var body: some View {
        // A new identity for each reminder, so every one animates from the start, once.
        Reminder(focus: focus).id(focus.beat)
    }
}

private struct Reminder: View {
    @ObservedObject var focus: FocusSurface
    @State private var glow = 0.0
    @State private var size = 0.92
    var body: some View {
        ZStack {
            EdgePulse().opacity(glow)
            if let session = focus.session ?? focus.demo {
                FocusToast(session: session, now: focus.now, glow: glow).scaleEffect(size)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.68)) { size = 1 }
            // Quick to arrive, a moment at full strength, slow to leave.
            withAnimation(.easeOut(duration: 0.25)) { glow = 1 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                withAnimation(.easeInOut(duration: 1.2)) { glow = 0 }
            }
        }
    }
}

private struct FocusCardHost: View {
    @ObservedObject var focus: FocusSurface
    var body: some View {
        HStack {
            Spacer(minLength: 0)
            if let done = focus.finished {
                FocusSummary(session: done, extend: focus.extend, close: focus.close)
            } else if let session = focus.session {
                FocusStartCard(session: session, now: focus.now, end: focus.end)
            }
        }
        .padding(.trailing, 14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }
}

private struct GateHost: View {
    @ObservedObject var focus: FocusSurface
    var body: some View {
        FocusGate(focus: focus, field: AnyView(GateField(focus: focus)))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// Where the reason is typed. Return opens the app once the reason says enough.
private struct GateField: View {
    @ObservedObject var focus: FocusSurface
    @FocusState private var typing: Bool
    var body: some View {
        TextField("Why do you need \(focus.blocked?.name ?? "it") right now?", text: $focus.reason, axis: .vertical)
            .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...3)
            .focused($typing)
            .onSubmit { focus.pass() }
            .disabled(focus.judging)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onAppear { typing = true }
            .onChange(of: focus.asking) { _, _ in typing = true }
            .onChange(of: focus.judging) { _, busy in if !busy { typing = true } }
    }
}
