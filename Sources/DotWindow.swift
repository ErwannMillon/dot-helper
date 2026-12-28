import AppKit
import ApplicationServices

// A ChatGPT deep link is routed to the last active chat. Never send one here.
// First create a real window, then address only controls owned by that window.
enum DotWindow {
    enum Failure: String, LocalizedError {
        case permission = "Allow Dot Helper in Accessibility to open a new window."
        case menu = "ChatGPT’s New Window command is unavailable."
        case ambiguous = "Couldn’t confirm a new ChatGPT window."
        case notReady = "Dot didn’t finish opening in the new window."
        case sidebar = "Couldn’t find Dot in the new window."
        var errorDescription: String? { rawValue }
    }

    static func fresh<T: Equatable>(before: [T], after: [T], focused: T?) -> T? {
        guard let focused, !before.contains(focused), after.count == before.count + 1,
              before.allSatisfy(after.contains), after.contains(focused) else { return nil }
        return focused
    }

    static func isDot(_ label: String, name: String) -> Bool {
        let text = label.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        for title in [name.lowercased(), "dot"] where !title.isEmpty {
            if text == title { return true }
            if text.hasPrefix(title + " ") {
                let suffix = String(text.dropFirst(title.count + 1))
                if suffix.range(of: #"^\d+ unread messages?$"#, options: .regularExpression) != nil { return true }
            }
        }
        return false
    }

    // With unread messages the Dot row drops its name: its label is only the count.
    static func isUnread(_ label: String) -> Bool {
        let text = label.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        return text.range(of: #"^\d+\+? unread messages?$"#, options: .regularExpression) != nil
    }

    // The fixed rows at the top of the sidebar end where its first section begins.
    static func isSection(_ label: String) -> Bool {
        ["pinned", "projects", "recents"].contains(label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    // The nameless row counts as Dot only when it is the topmost such row and sits above the
    // sections, so a chat or project further down is never taken for it.
    static func unreadRow<T>(_ rows: [(row: T, top: CGFloat)], sections: CGFloat?) -> T? {
        guard let first = rows.min(by: { $0.top < $1.top }) else { return nil }
        if let sections, first.top >= sections { return nil }
        return first.row
    }

    private static func menuItem(_ app: AXUIElement) -> AXUIElement? {
        guard let bar = AX.element(app, kAXMenuBarAttribute) else { return nil }
        for item in AX.children(bar) where AX.read(item, kAXTitleAttribute) as? String == "File" {
            for menu in AX.children(item) {
                for command in AX.children(menu) where AX.read(command, kAXTitleAttribute) as? String == "New Window" {
                    if AX.read(command, kAXEnabledAttribute) as? Bool == true { return command }
                }
            }
        }
        return nil
    }

    // Read only the native menu. Never invoke the shortcut during installation.
    static func checkMenu() -> String {
        guard AXIsProcessTrusted() else { return Failure.permission.rawValue }
        guard let chat = NSRunningApplication.runningApplications(withBundleIdentifier: AX.chatGPT).first else {
            return "ChatGPT is closed."
        }
        let app = AXUIElementCreateApplication(chat.processIdentifier)
        return menuItem(app) != nil ? "New Window is available." : Failure.menu.rawValue
    }

    // A successful AXPress only acknowledges the event. The new Electron
    // window can still be restoring its route, or have no handlers attached.
    struct Navigation {
        enum Step { case press, click }
        private(set) var attempts = 0
        private var nextAttempt = Date.distantPast

        // A new window ignores presses until its page has loaded, which takes a few
        // seconds. Keep pressing, with an occasional guarded click. Pressing Dot
        // again in a window that already shows Dot changes nothing.
        mutating func next(ready: Bool, hasButton: Bool, now: Date) -> Step? {
            guard !ready, hasButton, attempts < 16, now >= nextAttempt else { return nil }
            attempts += 1
            nextAttempt = now.addingTimeInterval(0.6)
            return attempts % 5 == 0 ? .click : .press
        }
    }

    static func isProfile(_ label: String, name: String) -> Bool {
        let text = label.replacingOccurrences(of: "’", with: "'").lowercased()
        return text == "open your dot's profile" || text == "open dot's profile"
            || (!name.isEmpty && text == "open \(name.lowercased())'s profile")
    }

    static func isMarker(_ control: String, name: String) -> Bool {
        isProfile(control, name: name) || control == "Dot controls"
    }

    static func isTitle(_ title: String, name: String) -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return title == "dot" || (!name.isEmpty && title == name.lowercased())
    }

    static func isReady(title: String, control: String, name: String) -> Bool {
        if isMarker(control, name: name) { return true }
        guard isTitle(title, name: name) else { return false }
        return control == "Start call" || control == "End call" || control == "Hang up"
    }

    // A new window can come up with its sidebar collapsed, and then has no Dot
    // row. Its toggle is labelled by state: "Show sidebar" only while collapsed,
    // "Hide sidebar" otherwise, so pressing the match again cannot hide it.
    static func isReveal(_ label: String) -> Bool {
        label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "show sidebar"
    }

    private struct Content {
        var sidebar: AXUIElement?
        var reveal: AXUIElement?
        var ready = false
    }

    private static func inspect(_ window: AXUIElement, room: Room, deadline: Date) -> Content {
        let title = AX.read(window, kAXTitleAttribute) as? String ?? ""
        var queue = [(window, false)]
        var cursor = 0
        var content = Content()
        var unread = [(row: AXUIElement, top: CGFloat)]()
        var sections: CGFloat?
        while cursor < queue.count, Date() < deadline, !Task.isCancelled {
            let (node, navigation) = queue[cursor]
            cursor += 1
            let role = AX.read(node, kAXRoleAttribute) as? String ?? ""
            // ChatGPT exposes the profile as a button or a pop-up button depending on
            // the window, and the call control as a checkbox.
            let control = ["AXButton", "AXLink", "AXPopUpButton", "AXMenuButton", "AXCheckBox"].contains(role)
            if control || role == "AXGroup" {
                for key in control ? [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] : [kAXDescriptionAttribute] {
                    guard let label = AX.read(node, key) as? String, !label.isEmpty else { continue }
                    if isMarker(label, name: room.name) || (control && !navigation),
                       isReady(title: title, control: label, name: room.name),
                       AX.element(node, kAXWindowAttribute) == window {
                        content.ready = true
                        return content
                    }
                    if navigation, content.sidebar == nil, role == "AXButton" || role == "AXLink",
                       isDot(label, name: room.name), AX.element(node, kAXWindowAttribute) == window {
                        content.sidebar = node
                        break
                    }
                    if navigation, role == "AXButton", key == kAXTitleAttribute,
                       isUnread(label) || isSection(label), AX.element(node, kAXWindowAttribute) == window,
                       let top = AX.frame(node)?.minY {
                        if isUnread(label) { unread.append((node, top)) } else { sections = min(sections ?? top, top) }
                        break
                    }
                    if content.reveal == nil, role == "AXButton", isReveal(label),
                       AX.element(node, kAXWindowAttribute) == window {
                        content.reveal = node
                        break
                    }
                }
                if control { continue }
            }
            if ["AXStaticText", "AXTextField", "AXTextArea", "AXImage", "AXMenu"].contains(role) { continue }
            let nav = navigation || AX.read(node, kAXSubroleAttribute) as? String == "AXLandmarkNavigation"
            var nodes = AX.children(node)
            if nodes.isEmpty && !navigation {
                nodes = AX.read(node, "AXChildrenInNavigationOrder") as? [AXUIElement] ?? []
            }
            queue.append(contentsOf: nodes.prefix(3000 - queue.count).map { ($0, nav) })
        }
        if content.sidebar == nil { content.sidebar = unreadRow(unread, sections: sections) }
        return content
    }

    static func clickPoint(button: CGRect, window: CGRect) -> CGPoint? {
        guard button.width >= 4, button.height >= 4, !button.isInfinite, !window.isInfinite,
              window.contains(button), button.midX.isFinite, button.midY.isFinite else { return nil }
        return CGPoint(x: button.midX, y: button.midY)
    }

    // Only the button itself or its own noninteractive text/icon may be hit.
    // A different control layered over the same point is never a substitute.
    private static func hits(_ entry: AXUIElement, in target: AXUIElement, at point: CGPoint) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),
            Float(point.x), Float(point.y), &hit) == .success else { return false }
        for _ in 0..<8 {
            guard let node = hit, AX.element(node, kAXWindowAttribute) == target else { return false }
            if node == entry { return true }
            guard let role = AX.read(node, kAXRoleAttribute) as? String,
                  ["AXStaticText", "AXImage", "AXGroup"].contains(role) else { return false }
            hit = AX.element(node, kAXParentAttribute)
        }
        return false
    }

    // Exclude every pre-existing ChatGPT window by WindowServer ID as well
    // as by AX identity. Missing metadata disables only the click fallback.
    private static func windowIDs(_ pid: pid_t) -> Set<CGWindowID>? {
        guard let info = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        var ids = Set<CGWindowID>()
        for item in info where (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid {
            guard let id = item[kCGWindowNumber as String] as? NSNumber else { return nil }
            ids.insert(id.uint32Value)
        }
        return ids
    }

    @MainActor
    private static func click(_ entry: AXUIElement, in target: AXUIElement, name: String,
                              chat: NSRunningApplication, excluding old: Set<CGWindowID>?,
                              deadline: Date, confirm: () throws -> AXUIElement?) throws {
        let pid = chat.processIdentifier
        guard let old, chat.isActive, !chat.isTerminated, try confirm() == target,
              AX.read(entry, kAXRoleAttribute) as? String == "AXButton",
              isDot(AX.read(entry, kAXTitleAttribute) as? String ?? "", name: name)
                  || isUnread(AX.read(entry, kAXTitleAttribute) as? String ?? ""),
              AX.read(entry, kAXEnabledAttribute) as? Bool != false,
              AX.element(entry, kAXWindowAttribute) == target,
              let window = AX.frame(target), let button = AX.frame(entry),
              let point = clickPoint(button: button, window: window),
              hits(entry, in: target, at: point) else { throw Failure.ambiguous }
        // AX and CG use a top-left desktop origin, AppKit uses bottom-left.
        let screen = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        let number = NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0)
        guard let id = CGWindowID(exactly: number), id != kCGNullWindowID,
              !old.contains(id), windowIDs(pid)?.contains(id) == true else { throw Failure.ambiguous }
        let local = CGPoint(x: point.x - window.minX, y: window.maxY - point.y)
        func mouse(_ type: NSEvent.EventType) -> CGEvent? {
            guard let event = NSEvent.mouseEvent(with: type, location: local, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)?.cgEvent
                else { return nil }
            event.location = point
            event.flags = []
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(id))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(id))
            return event
        }
        guard let down = mouse(.leftMouseDown), let up = mouse(.leftMouseUp),
              try confirm() == target, AX.frame(entry) == button, AX.frame(target) == window,
              hits(entry, in: target, at: point), NSWindow.windowNumber(at: screen,
                  belowWindowWithWindowNumber: 0) == number,
              chat.isActive, !chat.isTerminated, NSEvent.pressedMouseButtons == 0,
              Date() < deadline else { throw Failure.ambiguous }
        try Task.checkCancellation()
        // Deliver the matched pair directly, without a global click or a cursor warp.
        down.postToPid(pid)
        up.postToPid(pid)
    }

    // A window that already shows Dot, judged by its native title so that it is
    // found before Chromium has built the accessibility tree of a background window.
    private static func existing(_ app: AXUIElement, room: Room) -> AXUIElement? {
        let all = AX.read(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let dots = all.filter {
            AX.read($0, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
                && isTitle(AX.read($0, kAXTitleAttribute) as? String ?? "", name: room.name)
        }
        if let main = AX.element(app, kAXMainWindowAttribute), dots.contains(main) { return main }
        return dots.first
    }

    static func hasDot(_ room: Room) -> Bool {
        guard AXIsProcessTrusted(),
              let chat = NSRunningApplication.runningApplications(withBundleIdentifier: AX.chatGPT).first else { return false }
        let app = AXUIElementCreateApplication(chat.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return existing(app, room: room) != nil
    }

    // Shows Dot in its own ChatGPT window. An existing Dot window is reused.
    // Otherwise a new window is created and only that window is navigated, so a
    // window on another chat is never changed. `front` is called with ChatGPT's
    // process as soon as the Dot window is known, to bring it forward.
    @MainActor
    static func open(_ room: Room, front: ((NSRunningApplication) -> Void)? = nil) async throws {
        guard AXIsProcessTrusted() else { throw Failure.permission }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: AX.chatGPT).first
        if let running {
            let app = AXUIElementCreateApplication(running.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.5)
            if let window = existing(app, room: room) {
                guard let front else { return }
                if AX.read(window, kAXMinimizedAttribute) as? Bool == true {
                    AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                front(running)
                return
            }
        }
        let chat: NSRunningApplication
        if let running {
            chat = running
        } else {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AX.chatGPT) else { throw Failure.menu }
            let config = NSWorkspace.OpenConfiguration()
            config.addsToRecentItems = false
            chat = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
        guard chat.bundleIdentifier == AX.chatGPT else { throw Failure.menu }
        let readyBy = Date().addingTimeInterval(10)
        while !chat.isFinishedLaunching {
            guard !chat.isTerminated, Date() < readyBy else { throw Failure.menu }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let app = AXUIElementCreateApplication(chat.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        func windows() throws -> [AXUIElement] {
            guard !chat.isTerminated, let all = AX.read(app, kAXWindowsAttribute) as? [AXUIElement] else {
                throw Failure.ambiguous
            }
            return all
        }
        let oldIDs = running == nil ? Set<CGWindowID>() : windowIDs(chat.processIdentifier)
        let before: [AXUIElement]
        if running != nil {
            guard let command = menuItem(app) else { throw Failure.menu }
            before = try windows()
            if let old = AX.element(app, kAXFocusedWindowAttribute), !before.contains(old) { throw Failure.ambiguous }
            try Task.checkCancellation()
            guard AXUIElementPerformAction(command, kAXPressAction as CFString) == .success else { throw Failure.menu }
        } else {
            // The window created by launching ChatGPT is already a new window.
            before = []
        }

        let deadline = Date().addingTimeInterval(running == nil ? 16 : 12)
        var created: AXUIElement?
        let enhanced = "AXEnhancedUserInterface" as CFString
        let enabled = AX.read(app, enhanced as String) as? Bool
        let changed = enabled != true && AXUIElementSetAttributeValue(app, enhanced, kCFBooleanTrue) == .success
        let restore = changed && enabled == false
        defer { if restore { AXUIElementSetAttributeValue(app, enhanced, kCFBooleanFalse) } }
        func newWindow() throws -> AXUIElement? {
            let all = try windows()
            guard all.count <= before.count + 1 else { throw Failure.ambiguous }
            guard let selected = fresh(before: before, after: all, focused: AX.element(app, kAXFocusedWindowAttribute)),
                  AX.read(selected, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole else { return nil }
            return selected
        }
        var navigation = Navigation()
        var reveal = Navigation()
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 110_000_000)
            guard let target = try newWindow() else {
                if created != nil { throw Failure.ambiguous }
                continue
            }
            if let created, created != target { throw Failure.ambiguous }
            if created == nil { front?(chat) }
            created = target
            let content = inspect(target, room: room, deadline: deadline)
            if content.ready { return }
            guard let entry = content.sidebar else {
                // No Dot row: open the collapsed sidebar of this new window, then rescan.
                if let toggle = content.reveal, reveal.next(ready: false, hasButton: true, now: Date()) != nil {
                    try Task.checkCancellation()
                    guard Date() < deadline, try newWindow() == target,
                          AX.element(toggle, kAXWindowAttribute) == target else { throw Failure.ambiguous }
                    _ = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
                }
                continue
            }
            guard let step = navigation.next(ready: content.ready, hasButton: true, now: Date()) else { continue }
            try Task.checkCancellation()
            guard Date() < deadline, try newWindow() == target,
                  AX.element(entry, kAXWindowAttribute) == target else { throw Failure.ambiguous }
            // Always rescan this exact window to verify the result.
            switch step {
            case .press:
                _ = AXUIElementPerformAction(entry, kAXPressAction as CFString)
            case .click:
                // The click is refused unless every guard holds, for example while
                // ChatGPT is behind another app. Keep waiting and retrying.
                do {
                    try click(entry, in: target, name: room.name, chat: chat, excluding: oldIDs,
                              deadline: deadline, confirm: newWindow)
                } catch Failure.ambiguous {}
            }
        }
        if created == nil { throw Failure.ambiguous }
        throw navigation.attempts == 0 ? Failure.sidebar : Failure.notReady
    }
}
