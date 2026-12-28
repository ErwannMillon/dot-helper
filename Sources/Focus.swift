import Foundation

// A focus session: one task, a length, and the apps that belong to it. Opening any
// other app asks for a reason first. Each reason given is kept as a detour.
struct FocusSession: Codable, Equatable {
    struct Detour: Codable, Equatable {
        let app: String        // bundle identifier
        let name: String
        let reason: String
        let date: Date
    }
    var task: String
    var start: Date
    var minutes: Int
    var allowed: [String]                  // bundle identifiers
    var passes = [String: Date]()          // apps opened with a reason, and until when
    // An open session blocks nothing but the apps in `blocked`. Optional, so older saved sessions still load.
    var open: Bool?
    var blocked: [String]?
    var detours = [Detour]()

    var end: Date { start.addingTimeInterval(Double(minutes) * 60) }
    func left(at now: Date = Date()) -> Int { max(0, Int((end.timeIntervalSince(now) / 60).rounded(.up))) }
    func progress(at now: Date = Date()) -> Double {
        min(1, max(0, now.timeIntervalSince(start) / max(60, Double(minutes) * 60)))
    }
    func allows(_ app: String, at now: Date = Date()) -> Bool {
        if allowed.contains(app) || Self.always.contains(app) { return true }
        if open == true, !(blocked ?? []).contains(app) { return true }
        // A session with no apps at all blocks nothing. It never means block everything.
        if allowed.isEmpty, open != true { return true }
        return passes[app].map { $0 > now } ?? false
    }

    // Never blocked: the system's own surfaces, the helper, and the tools a note to Dot needs.
    static let always: Set<String> = [
        "local.dot-helper", "com.apple.finder", "com.apple.systempreferences", "com.apple.loginwindow",
        "com.apple.Spotlight", "com.apple.dock", "com.apple.controlcenter", "com.apple.notificationcenterui",
        "com.apple.SecurityAgent", "com.apple.screencaptureui", "com.electron.wispr-flow", "com.hegenberg.BetterTouchTool",
        "com.runningwithcrayons.Alfred", "com.lwouis.alt-tab-macos", "com.apple.ActivityMonitor",
        // Utilities that live in the menu bar or the background, even while one shows a window.
        "org.herf.Flux", "com.stonerl.Thaw", "com.jordanbaird.Ice", "com.surteesstudios.Bartender", "com.raycast.macos",
        "com.pyrolyse.Fluor", "app.monitorcontrol.MonitorControl", "codes.rambo.AirBuddy", "codes.rambo.AirBuddyHelper",
        "cc.ffitch.shottr", "io.tailscale.ipn.macsys", "com.apphousekitchen.aldente-pro", "com.apple.systemuiserver",
        "com.apple.Siri", "com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent", "com.apple.keychainaccess",
    ]

    // A reason has to say something: at least three words.
    static func accepts(reason: String) -> Bool {
        reason.split(whereSeparator: \.isWhitespace).filter { $0.count > 1 }.count >= 3
    }

    static func length(_ minutes: Int) -> String {
        minutes < 60 ? "\(minutes) min" : minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

// How a session is started or ended from outside: one line in a reply from Dot, or
// the helper's own `--focus` argument. For example:
//   focus: 45 min | Pricing page copy | Figma, Chrome, iA Writer
//   focus: end
enum FocusDirective: Equatable {
    // With `open`, every app is allowed and `apps` names the exceptions.
    case start(task: String, minutes: Int, apps: [String], open: Bool)
    case end

    static func parse(_ text: String) -> FocusDirective? {
        for raw in text.split(whereSeparator: \.isNewline).reversed() {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t*`>-_"))
            guard line.lowercased().hasPrefix("focus:") else { continue }
            if let found = parse(line: String(line.dropFirst(6))) { return found }
        }
        return nil
    }

    // The part after "focus:".
    static func parse(line: String) -> FocusDirective? {
        let parts = line.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t*`")) }
        guard let head = parts.first?.lowercased(), !head.isEmpty else { return nil }
        if parts.count == 1, ["end", "stop", "off", "done"].contains(head) { return .end }
        guard parts.count >= 2, !parts[1].isEmpty else { return nil }
        let digits = head.prefix(while: \.isNumber)
        guard var minutes = Int(digits), minutes > 0 else { return nil }
        let unit = head.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        if unit.hasPrefix("h") { minutes *= 60 }
        let scope = Self.scope(parts.count > 2 ? parts[2...].joined(separator: ",") : "")
        return .start(task: String(parts[1].prefix(80)), minutes: min(minutes, 480), apps: scope.apps, open: scope.open)
    }

    // The apps part: names, "all", or "all except App, App". Nothing named means nothing is blocked.
    static func scope(_ text: String) -> (apps: [String], open: Bool) {
        func names(_ list: Substring) -> [String] {
            list.replacingOccurrences(of: " and ", with: ",").split(whereSeparator: { ",;".contains($0) })
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t.*`")) }
                .filter { !$0.isEmpty && $0.lowercased() != "and" }
        }
        let plain = text.trimmingCharacters(in: CharacterSet(charactersIn: " \t.*`"))
        let lower = plain.lowercased()
        for lead in ["all apps except", "all except", "all apps but", "all but", "everything except", "everything but",
                     "any app except", "anything except", "any except"] where lower.hasPrefix(lead) {
            return (names(plain.dropFirst(lead.count)), true)
        }
        let everything: Set<String> = ["", "all", "all apps", "all applications", "any", "any app", "anything", "everything",
                                       "*", "none", "no restrictions", "nothing blocked", "all allowed", "all apps allowed"]
        if everything.contains(lower) { return ([], true) }
        return (names(plain[...]), false)
    }
}

// Turns the app names Dot gives into the apps installed here.
enum FocusApps {
    static func key(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }
    private static let aliases = ["vscode": "visualstudiocode", "code": "visualstudiocode", "iterm": "iterm2",
                                  "word": "microsoftword", "excel": "microsoftexcel", "powerpoint": "microsoftpowerpoint"]

    // `installed` pairs a display name with a bundle identifier.
    static func match(_ wanted: [String], installed: [(name: String, id: String)]) -> [String] {
        let known = installed.map { (key: key($0.name), id: $0.id) }.filter { !$0.key.isEmpty }
        var found = [String]()
        for name in wanted {
            var query = key(name)
            if query.hasSuffix("app") && query.count > 5 { query.removeLast(3) }
            query = aliases[query] ?? query
            guard query.count >= 2 else { continue }
            let exact = known.first { $0.key == query }
            // "Chrome" for Google Chrome, "Ableton" for Ableton Live 12 Standard. The shortest name wins.
            let loose = known.filter { $0.key.contains(query) || (query.contains($0.key) && $0.key.count >= 4) }
                .min { $0.key.count < $1.key.count }
            if let id = (exact ?? loose)?.id, !found.contains(id) { found.append(id) }
        }
        return found
    }
}

// Dot decides whether a reason is good enough. The request tells it how to judge,
// and its one-line answer opens the app or sends me back to work.
enum FocusVerdict {
    // Only the facts. How to judge them is in Dot's custom instructions (dot-instructions.md).
    static func request(_ session: FocusSession, app: String, reason: String, tag: String, now: Date = Date()) -> String {
        let earlier = session.detours.isEmpty ? "nothing"
            : session.detours.map { "\($0.name) (\($0.reason))" }.joined(separator: "; ")
        return "[Background focus check · \(tag)]\nTask: \(session.task)\nTime left: \(FocusSession.length(session.left(at: now)))\n"
            + "App: \(app)\nOpened earlier: \(earlier)\n\nReason: \(reason)"
    }

    static func parse(_ text: String, tag: String) -> (allow: Bool, words: String)? {
        let clean = text.replacingOccurrences(of: "[\(tag)]", with: "", options: .caseInsensitive)
        let edge = CharacterSet(charactersIn: " \t*`_—–-:.,!")
        for raw in clean.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: edge)
            for (word, allow) in [("allow", true), ("deny", false)] where line.lowercased().hasPrefix(word) {
                let rest = line.dropFirst(word.count)
                guard rest.first.map({ !$0.isLetter }) ?? true else { continue }
                return (allow, String(rest.trimmingCharacters(in: edge).prefix(140)))
            }
        }
        return nil
    }
}
