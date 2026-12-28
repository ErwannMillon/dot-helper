import SwiftUI

@main
final class Helper: NSObject, NSApplicationDelegate, @unchecked Sendable {
    private let ui = Surface()
    private let keys = Keys()
    private let flow = Flow()
    private let dot = DotService()
    private let defaults = UserDefaults.standard
    private lazy var bar = Overlay(CaptureView(ui: ui), size: NSSize(width: 450, height: 158))
    private lazy var inbox = Overlay(Inbox(ui: ui), size: NSSize(width: 408, height: 468), editable: true)
    private lazy var arc = Overlay(Radial(ui: ui) { [weak self] mode in self?.pick(mode) },
                                   size: NSSize(width: 156, height: 196))
    private var timeout: DispatchWorkItem?
    private var returnAfterShot = false
    private var swallowEscapeUntil = Date.distantPast
    private lazy var cardPanel = Overlay(CardView(ui: ui), size: NSSize(width: 330, height: 470))
    private var cardTimer: DispatchWorkItem?
    private var cardExpiry: DispatchWorkItem?
    private var cardPopup = false      // showing on its own timer
    private var cardDeferred = false   // arrived during a note; show when idle
    private var radialHeld = false
    private var seen: Set<String>?     // message IDs already loaded; nil before the first load
    private var lingerUntil = Date.distantPast
    private var polling: Task<Void, Never>?
    private var refreshID = 0
    private var photo: Data?
    private var generation = 0
    private var openingCall: Task<Void, Never>?
    private var openingDotWindow: Task<Void, Never>?
    private var launchTime = Date.distantPast
    private var pending = [Pending]() {
        didSet {
            ui.working = !pending.isEmpty
            if let data = try? JSONEncoder().encode(pending) { defaults.set(data, forKey: "pending") }
        }
    }
    private var showingInbox: Bool { ui.mode == .messages || ui.mode == .tasks }
    private var recording: Bool { ui.mode == .note }
    private var boundRoom = ""
    private let focus = FocusControl()

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let args = CommandLine.arguments
        if args.contains("--enable-login") || args.contains("--login-status") {
            exit(Startup.loginItem(enable: args.contains("--enable-login")))
        }
        // `--focus "45 min | Pricing page copy | Figma, Chrome"` or `--focus end` tells the running helper.
        // `--focus remind` shows the minute reminder now, to try it.
        if let flag = args.firstIndex(of: "--focus") {
            let line = args.dropFirst(flag + 1).joined(separator: " ")
            guard line == "remind" || FocusDirective.parse(line: line) != nil else {
                print("Usage: --focus \"45 min | Task | App, App\",  --focus end  or  --focus remind")
                exit(2)
            }
            DistributedNotificationCenter.default().postNotificationName(
                FocusControl.signal, object: line, userInfo: nil, deliverImmediately: true)
            exit(0)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if args.contains("--check-dot-window") {
            print(Keys().registerDotWindow() ? "Control–Shift–; available." : "Control–Shift–; in use.")
            print(DotWindow.checkMenu())
            return
        }
        if args.contains("--check-keys") {
            let bindings = Keys()
            let ok = bindings.install()
            print(ok ? "Registered Control–Shift–J, K, L and ;." : "One or more shortcuts are in use.")
            exit(ok ? 0 : 1)
        }
        let delegate = Helper()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchTime = Date()
        bind()
        if let data = defaults.data(forKey: "pending"), let saved = try? JSONDecoder().decode([Pending].self, from: data) {
            pending = saved
        }
        ui.dismissed = Set(defaults.stringArray(forKey: "hidden") ?? [])
        if !pending.isEmpty { watch() }
        focus.restore()
        DistributedNotificationCenter.default().addObserver(forName: FocusControl.signal, object: nil, queue: .main) { [weak self] note in
            if note.object as? String == "remind" { self?.focus.remind(); return }
            guard let line = note.object as? String, let directive = FocusDirective.parse(line: line) else { return }
            self?.focus.apply(directive)
        }
        guard keys.install() else { feedback("Shortcut unavailable", error: "Check Control–Shift–J, K, L and ; for conflicts."); return }
        if Startup.shouldRecord(quiet: CommandLine.arguments.contains("--quiet"),
                                event: NSAppleEventManager.shared().currentAppleEvent) { pick(.note) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if Date().timeIntervalSince(launchTime) > 0.5 { pick(.note) }
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { discard(); polling?.cancel() }

    private func bind() {
        focus.cardBusy = { [weak self] in self?.cardPanel.isVisible ?? false }
        focus.numbers = { [weak self] count in
            guard let self, ui.card == nil else { return }
            keys.numbers(count)
        }
        focus.judge = { [weak self] note in
            guard let self, let (_, ack) = try? await self.dot.send(note, screenshot: nil) else { return nil }
            let marker = "[\(note.tag)]"
            let deadline = Date().addingTimeInterval(60)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let (_, rows) = try? await self.dot.history() else { continue }
                if let row = rows.first(where: { !$0.mine && $0.date >= ack.date
                    && ($0.parent == ack.id || $0.text.localizedCaseInsensitiveContains(marker)) }) { return row.text }
            }
            return nil
        }
        // The finished session goes into Dot's history. No answer is waited for.
        focus.report = { [weak self] words in
            guard let self else { return }
            Task { _ = try? await self.dot.send(Note(text: words), screenshot: nil) }
        }
        keys.radial = { [weak self] show in
            guard let self else { return }
            radialHeld = show
            if show {
                arc.show(.edge)
                ui.radial = true
                // Holding Control and Shift brings Dot's latest answer back.
                if ui.card != nil && ui.mode == .idle { cardPanel.show(.beside, slide: true) }
                else if ui.mode == .idle { focus.hold(true) }
            } else {
                focus.hold(false)
                hideRadial()
                // A number key just picked a row: its pressed look shows first, then the pick hides the card.
                if !cardPopup && ui.pressed == nil { cardPanel.orderOut(nil) }
                // A card still showing on its own timer goes back to the screen's edge.
                else if cardPopup && cardPanel.isVisible { cardPanel.show(.right, slide: true) }
            }
        }
        keys.choose = { [weak self] key in
            guard let self else { return }
            switch key {
            case .dotWindow: openDotWindow()
            case .message: pick(.messages)
            case .call: pick(.call)
            case .tasks: pick(.tasks)
            case .cancel:
                if Date() >= swallowEscapeUntil { discard(escapeAlreadyPressed: true) }
            }
        }
        ui.change = { [weak self] in self?.pick($0) }
        ui.speak = { [weak self] in self?.pick(.note) }
        ui.cancel = { [weak self] in self?.discard() }
        ui.submit = { [weak self] in self?.submit() }
        ui.attach = { [weak self] in self?.attach() }
        ui.hide = { [weak self] id in
            guard let self else { return }
            ui.dismissed.insert(id)
            defaults.set(Array(ui.dismissed.suffix(200)), forKey: "hidden")
            if ui.selected?.id == id { ui.selected = nil }
            if ui.card?.id == id { closeCard() }
        }
        inbox.enter = ui.submit
        inbox.escape = ui.cancel
        inbox.lost = { [weak self] in
            guard let self else { return }
            let epoch = self.generation
            // A brief key-window change as the dictation overlay appears
            // should not dismiss the user's draft or steal focus back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, epoch == self.generation, self.showingInbox, !self.inbox.isKeyWindow,
                      NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.electron.wispr-flow" else { return }
                self.cancel()
            }
        }
        bar.enter = { [weak self] in
            guard let self, self.recording, !self.ui.waiting else { return }
            self.launchTime = Date()
            self.submit()
        }
        flow.submit = ui.submit
        flow.cancel = { [weak self] in self?.discard(escapeAlreadyPressed: $0) }
        flow.cancelLateStart = { [weak self] in self?.stopWispr() }
        flow.attach = ui.attach
        flow.status = { [weak self] in self?.ui.status = $0 }
        flow.failed = { [weak self] message in
            self?.discard()
            self?.feedback("Input needed", error: message)
        }
        flow.received = { [weak self] transcript in
            guard let self, self.recording else { return }
            let image = self.photo
            self.photo = nil
            self.ui.status = "Sending"
            self.deliver(transcript, picture: image, parent: nil)
        }
        keys.number = { [weak self] number in
            if let self, ui.card == nil, focus.pick(number) { return }
            guard let self, let card = ui.card, ui.mode == .idle, number <= card.keys, ui.pressed == nil else { return }
            // Show the row pressed for a moment, so the pick is seen before the card goes.
            ui.pressed = number
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self else { return }
                ui.pressed = nil
                guard ui.card?.id == card.id else { return }
                if card.options.isEmpty { ui.open(card.links[number - 1].url) }
                else { ui.answer(card.id, card.options[number - 1]) }
                // If the pick could not go through, the card must not stay up on its own.
                if ui.card != nil && !cardPopup && !radialHeld { cardPanel.orderOut(nil) }
            }
        }
        ui.answer = { [weak self] id, option in
            guard let self, !ui.waiting, !recording else { return }
            if ui.card?.id == id { closeCard() }
            if showingInbox { ui.waiting = true }
            deliver(option, picture: nil, parent: id)
        }
        ui.open = { [weak self] url in
            guard Link.isWeb(url) else { return }
            NSWorkspace.shared.open(url)
            self?.hideCard()
        }
        ui.closeCard = { [weak self] in self?.closeCard() }
        ui.hoverCard = { [weak self] inside in
            guard let self, cardPopup else { return }
            cardTimer?.cancel()
            if !inside { hideCard(after: 2.5) }
        }
    }

    // Dot's answer replaces a notification: it pops up beside the shortcuts, then
    // hides. It stays available under Control and Shift until answered or stale.
    private func present(_ card: Card) {
        ui.card = card
        keys.numbers(card.keys)
        cardExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self] in
            guard let self, ui.card?.id == card.id else { return }
            closeCard()
        }
        cardExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 900, execute: expiry)
        // The message list already shows it. During a note, wait until idle.
        guard ui.mode == .idle else { cardDeferred = recording; return }
        popCard()
    }
    private func popCard() {
        guard let card = ui.card, ui.mode == .idle else { return }
        cardDeferred = false
        cardPopup = true
        focus.yield()
        cardPanel.show(radialHeld ? .beside : .right)
        hideCard(after: card.options.isEmpty && card.links.isEmpty ? 5 : 9)
    }
    private func hideCard(after seconds: Double = 0) {
        cardTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            cardPopup = false
            if !(radialHeld && ui.card != nil) { cardPanel.orderOut(nil) }
        }
        cardTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }
    private func closeCard() {
        cardTimer?.cancel(); cardExpiry?.cancel()
        cardPopup = false; cardDeferred = false
        cardPanel.orderOut(nil)
        ui.card = nil
        keys.numbers(focus.summaryShowing ? 2 : 0)
    }

    // Hiding snaps the shortcuts back with no animation, so the next opening starts clean.
    private func hideRadial() {
        arc.orderOut(nil)
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { ui.radial = false }
    }

    private func pick(_ mode: Mode) {
        hideRadial()
        cardTimer?.cancel(); cardPopup = false
        cardPanel.orderOut(nil)
        if mode == ui.mode {
            if mode != .note { discard() }
            return
        }
        if recording { return }
        if mode == .call && openingCall != nil {
            cancel()
            feedback("Call cancelled")
            return
        }
        cancel()
        if mode == .call {
            startCall()
            return
        }
        ui.mode = mode
        if showingInbox {
            inbox.show(.corner)
            ui.editor?.focus()
            watch()
        } else {
            listen()
        }
    }

    private func openDotWindow() {
        guard openingDotWindow == nil, !recording, !ui.waiting, openingCall == nil else { return }
        openingDotWindow = Task { @MainActor in
            defer { openingDotWindow = nil }
            do {
                let room = try await dot.primary()
                try Task.checkCancellation()
                guard !recording, !ui.waiting, openingCall == nil else { return }
                // Bring the Dot window forward, whether it already existed or is new.
                try await DotWindow.open(room) { $0.activate() }
            } catch {
                if !Task.isCancelled { feedback("Dot", error: error.localizedDescription) }
            }
        }
    }

    private func startCall() {
        let epoch = generation
        let started = Date()
        feedback("Connecting to Dot…", seconds: 25)
        openingCall = Task { @MainActor in
            defer { if epoch == generation { openingCall = nil } }
            do {
                let room = try await dot.primary()
                try Task.checkCancellation()
                guard Date().timeIntervalSince(started) < 6 else { throw DotError.offline }
                // Calls need a window that shows Dot. Without one, make a separate
                // new window instead of changing the chat in an existing window.
                if !DotWindow.hasDot(room) {
                    try await DotWindow.open(room)
                    try Task.checkCancellation()
                }
                let result = try await DotCall.start(room)
                guard epoch == generation else { return }
                switch result {
                case .pressed: feedback("Calling \(room.name)…")
                case .active: feedback("Call in progress")
                case .permission: feedback("Input needed", error: "Allow Dot Helper in Accessibility, then press ⌃⇧L again.")
                case .unavailable: feedback("Input needed", error: "Couldn’t reach Dot’s call button in ChatGPT.")
                case .disabled: feedback("Input needed", error: "Dot’s call button is currently disabled.")
                case .failed: feedback("Input needed", error: "ChatGPT didn’t accept the call request.")
                }
            } catch {
                if epoch == generation { feedback("Input needed", error: error.localizedDescription) }
            }
        }
    }
    private func listen() {
        keys.escapeWhileWaiting(false)
        ui.waiting = false
        ui.error = ""
        ui.shot = .none
        photo = nil
        flow.begin(in: bar)
    }
    private func discard(escapeAlreadyPressed: Bool = false) {
        let stopFlow = recording && flow.active && !escapeAlreadyPressed
        // Close synchronously. A late image or paste belongs to the old generation.
        cancel()
        if stopFlow { stopWispr() }
    }

    private func stopWispr() {
        guard !recording, !flow.active else { return }
        let epoch = generation
        // Consume any unhandled Escape locally instead of dismissing an unrelated window.
        swallowEscapeUntil = Date().addingTimeInterval(0.45)
        keys.escapeWhileWaiting(true)
        Flow.askFlowToCancel { [weak self] in
            guard let self, self.generation == epoch else { return }
            self.feedback("Press Esc to stop Wispr Flow")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.generation == epoch else { return }
            self.keys.escapeWhileWaiting(false)
        }
    }
    private func cancel() {
        generation += 1
        timeout?.cancel()
        bar.orderOut(nil)
        flow.reset()
        returnAfterShot = false
        openingCall?.cancel()
        openingCall = nil
        keys.escapeWhileWaiting(false)
        ui.mode = .idle
        inbox.orderOut(nil)
        ui.status = ""; ui.error = ""
        ui.shot = .none; photo = nil
        ui.selected = nil; ui.waiting = false; ui.sent = false
        if cardDeferred {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                guard let self, cardDeferred else { return }
                popCard()
            }
        }
    }
    private func attach() {
        guard recording, !ui.waiting, ui.shot != .capturing else { return }
        ui.error = ""
        if ui.shot == .attached {
            photo = nil; ui.shot = .none
            return
        }
        ui.shot = .capturing
        let epoch = generation
        let display = Overlay.screenAtPointer.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
        Task { @MainActor in
            do {
                guard let display else { throw DotError.upload }
                let image = try await Screen.capture(display)
                guard epoch == generation else { return }
                photo = image; ui.shot = .attached
                if returnAfterShot { returnAfterShot = false; submit() }
            } catch {
                guard epoch == generation else { return }
                returnAfterShot = false
                ui.shot = .failed
                ui.error = CGPreflightScreenCaptureAccess()
                    ? "Capture failed. S retries. Tap Shift to send without it."
                    : "Allow Dot Helper in Screen Recording, then reopen it."
            }
        }
    }
    private func submit() {
        guard !ui.waiting else { return }
        if showingInbox {
            let text = ui.draft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            ui.waiting = true
            deliver(text, picture: nil, parent: ui.selected?.id)
            return
        }
        guard recording else { return }
        if ui.shot == .capturing {
            returnAfterShot = true
            ui.status = "Capturing…"
            return
        }
        guard ui.shot != .attached || photo != nil else { return }
        ui.error = ""
        ui.waiting = true
        flow.finish()
    }
    private func deliver(_ text: String, picture: Data?, parent: String?) {
        let note = Note(text: text)
        let epoch = generation
        let wasInbox = showingInbox
        if ui.mode == .note {
            // The user can immediately start another note as this request travels.
            cancel()
            feedback("Sending…", seconds: 40)
        }
        let delivery = generation
        Task { @MainActor in
            do {
                let (room, ack) = try await dot.send(note, screenshot: picture, reply: parent)
                ui.name = room.name
                boundRoom = room.id
                if !ui.history.contains(where: { $0.id == ack.id }) { ui.history.append(ack) }
                pending.append(Pending(tag: note.tag, outbound: ack.id, created: ack.date, room: room.id))
                if let parent { ui.hide(parent) }
                if wasInbox && ui.draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { ui.draft = "" }
                if wasInbox && epoch == generation {
                    ui.waiting = false; ui.sent = true; ui.error = ""
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { self.ui.sent = false }
                } else if ui.mode == .idle && delivery == generation {
                    feedback("", sent: true)
                }
                watch()
            } catch {
                let detail = error.localizedDescription
                if wasInbox && epoch == generation { ui.error = detail; ui.waiting = false }
                else {
                    present(Card(id: note.id, input: true, text: detail))
                }
            }
        }
    }
    private func feedback(_ status: String, error: String = "", sent: Bool = false, seconds: Double? = nil) {
        guard ui.mode == .idle else { return }
        timeout?.cancel()
        ui.error = error; ui.status = status; ui.sent = sent
        bar.show(.bottom)
        let item = DispatchWorkItem { [weak self] in
            guard let self, ui.mode == .idle else { return }
            bar.orderOut(nil); ui.sent = false; ui.error = ""
        }
        timeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (seconds ?? (error.isEmpty ? 1.35 : 6)), execute: item)
    }
    private func watch() {
        refreshID += 1
        let index = refreshID
        polling?.cancel()
        polling = Task { @MainActor in
            defer { if index == refreshID { polling = nil; ui.loading = false } }
            var misses = 0
            while !Task.isCancelled && (showingInbox || !pending.isEmpty || Date() < lingerUntil) {
                ui.loading = ui.history.isEmpty
                do {
                    let (room, rows) = try await dot.history()
                    guard !Task.isCancelled, index == refreshID else { return }
                    misses = 0
                    guard boundRoom.isEmpty || boundRoom == room.id else { throw DotError.account }
                    boundRoom = room.id
                    ui.name = room.name
                    ui.history = rows
                    if showingInbox && !ui.waiting { ui.error = "" }
                    receive(rows, room: room.id)
                } catch {
                    guard !Task.isCancelled, index == refreshID else { return }
                    misses += 1
                    if showingInbox { ui.error = error.localizedDescription }
                }
                ui.loading = false
                for job in pending where Date().timeIntervalSince(job.created) > 86400 {
                    pending.removeAll { $0 == job }
                    present(Card(id: job.outbound, input: true, text: "Check Dot for the result."))
                }
                let lingering = Date() < lingerUntil
                if !showingInbox && pending.isEmpty && !lingering { break }
                let age = lingering ? 0 : pending.last.map { Date().timeIntervalSince($0.created) } ?? 0
                // Most answers come within minutes, so check every second at first.
                let seconds: Double = misses > 0 ? Double(min(60, misses * 4))
                    : showingInbox || age < 180 ? 1 : age < 900 ? 2 : age < 3600 ? 5 : 30
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
        }
    }
    // Finished requests, and any new message that carries choices or tappable
    // items, become one card.
    private func receive(_ rows: [Message], room: String) {
        let known = seen
        seen = (seen ?? []).union(rows.map(\.id))
        var notice: ResultNotice?
        for job in pending where job.room == room {
            guard let result = rows.lazy.compactMap({ ResultNotice.match($0, job) }).first else {
                if job.movedOn(rows) { pending.removeAll { $0 == job } }
                continue
            }
            pending.removeAll { $0 == job }
            notice = result
        }
        // Only messages that arrived while watching. The first load is history.
        let fresh = known.map { old in rows.filter { !$0.mine && !old.contains($0.id) } } ?? []
        // Dot starts or ends a focus session with a line in its reply. Each reply counts once.
        let answered = notice.flatMap { found in rows.first { $0.id == found.messageID } }
        if let order = (fresh + (answered.map { [$0] } ?? [])).last(where: { FocusDirective.parse($0.text) != nil }),
           defaults.string(forKey: "focusMessage") != order.id, let directive = FocusDirective.parse(order.text) {
            defaults.set(order.id, forKey: "focusMessage")
            focus.apply(directive, quiet: true)
        }
        let rich = fresh.filter { (!$0.options.isEmpty || !$0.links.isEmpty) && $0.fromHelper(in: rows) }
        // Choice buttons answer the request even without the Done or Input needed line.
        if notice == nil, let chooser = rich.last(where: { !$0.options.isEmpty }),
           let job = pending.last(where: { $0.room == room && $0.created <= chooser.date }) {
            pending.removeAll { $0 == job }
        }
        guard notice != nil || !rich.isEmpty else { return }
        // Dot can follow its answer with a list or buttons. Keep watching briefly.
        lingerUntil = Date().addingTimeInterval(25)
        let answer = notice.flatMap { found in rows.first { $0.id == found.messageID } }
        if let card = Card.make(notice: notice, answer: answer, extra: rich) { present(card) }
    }
}
