import AppKit
import ApplicationServices

// A ChatGPT deep link can raise the app even with activates=false, so the only
// allowed operation here is a press on the call button of a window that already
// shows Dot. A window on another chat is left alone. DotWindow makes a new one.
enum DotCall {
    enum Result { case pressed, active, permission, unavailable, disabled, failed }
    enum Action { case start, active, disabled, skip }
    enum Route { case primary, shell, other }

    static func action(role: String, labels: [String], enabled: Bool, pressed: Bool) -> Action {
        guard ["AXButton", "AXCheckBox", "AXToggleButton", "AXSwitch"].contains(role) else { return .skip }
        if labels.contains("End call") { return .active }
        guard labels.contains("Start call") else { return .skip }
        if pressed { return .active }
        return enabled ? .start : .disabled
    }

    static func route(_ url: URL?, id: String) -> Route {
        // An Electron shell can have no URL until its accessibility tree loads.
        // In that case require a separate match on the Dot's name.
        guard let url else { return .shell }
        guard url.user == nil, url.password == nil, url.port == nil else { return .other }
        let shell = url.scheme == "app" && url.host == "-"
        guard shell || (url.scheme == "https" && url.host?.lowercased() == "chatgpt.com") else { return .other }
        var path = url.path
        if path.last == "/" { path.removeLast() }
        if shell && ["", "/index.html"].contains(path) {
            if let fragment = url.fragment, fragment.hasPrefix("/") {
                path = String(fragment.prefix(while: { $0 != "?" }))
            } else { return .shell }
        }
        if path == "/dots/\(id)" { return .primary }
        let values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "id" }
        return path == "/dots" && values?.count == 1 && values?.first?.value == id ? .primary : .other
    }

    // The service can return an empty display name. ChatGPT then shows "Dot".
    // Every window has a button with the bare name in its chat list, so a control
    // only counts when its label is specific to the Dot view.
    static func matches(_ label: String, name: String, control: Bool = false) -> Bool {
        if ["Open your dot’s profile", "Open your dot's profile", "Dot controls"].contains(label) { return true }
        for name in Set([name, "Dot"]) where !name.isEmpty {
            let specific = ["Open \(name)’s profile", "Open \(name)'s profile", "Message \(name)"]
            let titles = [name, "\(name) – ChatGPT", "\(name) - ChatGPT", "ChatGPT — \(name)"]
            if (control ? specific : specific + titles)
                .contains(where: { $0.compare(label, options: .caseInsensitive) == .orderedSame }) { return true }
        }
        return false
    }

    // Store only aggregate counters for the last user-initiated shortcut. Never
    // persist accessibility labels, URLs, message content or any identifiers.
    private struct Stats {
        var windows = 0, nodes = 0, web = 0, shell = 0, primary = 0
        var names = 0, buttons = 0, targets = 0, disabled = 0, pressed = 0
        var error: Int32 = 0, manual: Int32 = 0, enhanced: Int32 = 0
        var hit = 0, focus = 0, loaded = 0
        func save() {
            UserDefaults.standard.set([
                "windows": windows, "nodes": nodes, "web": web, "shell": shell, "primary": primary,
                "names": names, "buttons": buttons, "targets": targets, "disabled": disabled,
                "pressed": pressed, "error": Int(error), "manual": Int(manual),
                "enhanced": Int(enhanced), "loaded": loaded, "hit": hit, "focus": focus
            ], forKey: "lastCallCheck")
        }
    }

    // A successful press only means ChatGPT received it. A window that is still
    // loading drops it, so confirm that the call is live and press again if not.
    static func start(_ room: Room) async throws -> Result {
        var presses = 0
        let end = ProcessInfo.processInfo.systemUptime + 12
        while true {
            let result = try await attempt(room)
            if result == .active { return presses > 0 ? .pressed : .active }
            if result == .pressed { presses += 1 } else if presses == 0 { return result }
            guard presses < 5, ProcessInfo.processInfo.systemUptime < end else { return .failed }
            try await Task.sleep(nanoseconds: result == .pressed ? 1_500_000_000 : 400_000_000)
        }
    }

    private static func attempt(_ room: Room) async throws -> Result {
        guard AXIsProcessTrusted() else { return .permission }
        guard let chat = NSRunningApplication.runningApplications(withBundleIdentifier: AX.chatGPT).first else { return .unavailable }
        let app = AXUIElementCreateApplication(chat.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.4)
        var stats = Stats()
        defer { stats.save() }
        let deadline = ProcessInfo.processInfo.systemUptime + 4.5
        // Warm up the web accessibility tree only for the requested command.
        // Chromium can take two seconds to expose anything beyond the title bar.
        _ = AX.read(app, kAXRoleAttribute)
        stats.manual = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue).rawValue
        let enhanced = "AXEnhancedUserInterface" as CFString
        var restore = false
        defer {
            if restore { AXUIElementSetAttributeValue(app, enhanced, kCFBooleanFalse) }
        }
        for attempt in 0..<12 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(nanoseconds: 250_000_000) }
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            let windows = AX.read(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            stats.windows = windows.count
            let focused = webParent(AX.element(AX.read(app, kAXFocusedUIElementAttribute)))
            if focused != nil { stats.focus += 1 }
            for window in windows {
                var root = window
                if let focused, AX.element(AX.read(focused, kAXWindowAttribute)) == window {
                    root = focused
                } else if stats.web == 0, let area = webAtCenter(app, window) {
                    stats.hit += 1
                    root = area
                }
                if let result = try scan(root, room: room, deadline: deadline, stats: &stats) { return result }
            }
            if stats.web == 0 && attempt == 0 {
                let enabled = (AX.read(app, enhanced as String) as? NSNumber)?.boolValue
                if enabled != true {
                    stats.enhanced = AXUIElementSetAttributeValue(app, enhanced, kCFBooleanTrue).rawValue
                    restore = enabled == false
                }
                stats.loaded = (AX.read(app, enhanced as String) as? NSNumber)?.intValue ?? -1
            }
        }
        return stats.disabled > 0 ? .disabled : .unavailable
    }

    private static func webParent(_ start: AXUIElement?) -> AXUIElement? {
        var node = start
        var area: AXUIElement?
        for _ in 0..<35 {
            guard let current = node else { break }
            let role = AX.read(current, kAXRoleAttribute) as? String
            if role == "AXWindow" { break }
            if role == "AXWebArea" { area = current }
            node = AX.element(AX.read(current, kAXParentAttribute))
        }
        return area
    }

    // Pure AX hit test on ChatGPT only. No pointer movement, screen capture,
    // clicks at coordinates, or change to which window has focus.
    private static func webAtCenter(_ app: AXUIElement, _ window: AXUIElement) -> AXUIElement? {
        guard let frame = AX.frame(window) else { return nil }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(frame.minX + frame.width * 0.6),
                                                Float(frame.midY), &hit) == .success,
              let area = webParent(hit), AX.element(AX.read(area, kAXWindowAttribute)) == window else { return nil }
        return area
    }

    private static func labels(_ node: AXUIElement) -> [String] {
        [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute].compactMap {
            (AX.read(node, $0) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func scan(_ window: AXUIElement, room: Room, deadline: TimeInterval, stats: inout Stats) throws -> Result? {
        var queue = [(window, false)]
        var cursor = 0
        var named = matches(AX.read(window, kAXTitleAttribute) as? String ?? "", name: room.name)
        var target: AXUIElement?
        while cursor < queue.count && ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            let (node, inWeb) = queue[cursor]
            cursor += 1
            stats.nodes += 1
            guard let role = AX.read(node, kAXRoleAttribute) as? String else { continue }
            var content = inWeb
            if role == "AXWebArea" {
                guard !inWeb else { continue }
                stats.web += 1
                let doc = AX.read(node, kAXURLAttribute) ?? AX.read(node, kAXDocumentAttribute)
                let url = (doc as? URL) ?? (doc as? String).flatMap(URL.init(string:))
                switch route(url, id: room.dot) {
                case .other: continue
                case .primary: stats.primary += 1; named = true
                case .shell: stats.shell += 1
                }
                content = true
            }
            let control = ["AXButton", "AXCheckBox", "AXToggleButton", "AXSwitch"].contains(role)
            // The profile control is a pop-up button in current ChatGPT builds.
            if control || ["AXHeading", "AXWebArea", "AXToolbar", "AXPopUpButton", "AXMenuButton"].contains(role) {
                let text = labels(node)
                if text.contains(where: { matches($0, name: room.name, control: role != "AXHeading" && role != "AXWebArea") }) {
                    named = true
                    stats.names += 1
                }
                if control {
                    stats.buttons += 1
                    if text.contains("Start call") || text.contains("End call") {
                        stats.targets += 1
                        switch action(role: role, labels: text,
                                      enabled: (AX.read(node, kAXEnabledAttribute) as? NSNumber)?.boolValue == true,
                                      pressed: (AX.read(node, kAXValueAttribute) as? NSNumber)?.boolValue == true) {
                        case .active: return .active
                        case .start: target = node
                        case .disabled: stats.disabled += 1
                        case .skip: break
                        }
                    }
                }
            }
            if named, let target {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                let outcome = AXUIElementPerformAction(target, kAXPressAction as CFString)
                stats.pressed += 1
                stats.error = outcome.rawValue
                return outcome == .success ? .pressed : .failed
            }
            if control || ["AXLink", "AXTextField", "AXTextArea", "AXStaticText", "AXMenu", "AXPopUpButton", "AXMenuButton"].contains(role) { continue }
            let children = (AX.read(node, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            if children.isEmpty && !content {
                let extra = (AX.read(node, "AXChildrenInNavigationOrder") as? [AXUIElement]) ?? []
                queue.append(contentsOf: extra.prefix(1600 - queue.count).map { ($0, content) })
            } else {
                queue.append(contentsOf: children.prefix(1600 - queue.count).map { ($0, content) })
            }
        }
        return nil
    }
}
