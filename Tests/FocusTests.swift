import Foundation

@main struct FocusTests {
    static func main() {
        typealias D = FocusDirective
        precondition(D.parse("Done. Focus started.\n\nfocus: 45 min | Pricing page copy | Figma, Chrome\n[1a2b3c4d]")
                     == .start(task: "Pricing page copy", minutes: 45, apps: ["Figma", "Chrome"], open: false))
        precondition(D.parse("**focus: 2h | Deep work**") == .start(task: "Deep work", minutes: 120, apps: [], open: true))
        precondition(D.parse("`focus: end`") == .end)
        precondition(D.parse("I can help you focus: just ask.") == nil)
        precondition(D.parse("focus: soon | maybe") == nil)
        precondition(D.parse(line: "25 | Inbox") == .start(task: "Inbox", minutes: 25, apps: [], open: true))
        for all in ["all apps", "All", "everything", "*", "**all apps**", "All apps."] {
            precondition(D.parse(line: "30 min | T | \(all)") == .start(task: "T", minutes: 30, apps: [], open: true), all)
        }
        precondition(D.parse(line: "30 min | T | all except Slack, Discord and Messages")
                     == .start(task: "T", minutes: 30, apps: ["Slack", "Discord", "Messages"], open: true))
        precondition(D.parse(line: "30 min | T | Chrome and Figma; Notes") == .start(task: "T", minutes: 30, apps: ["Chrome", "Figma", "Notes"], open: false))
        precondition(D.parse(line: "9999 min | Long") == .start(task: "Long", minutes: 480, apps: [], open: true))

        let installed = [("Google Chrome", "chrome"), ("Google Chrome Canary", "canary"), ("Figma", "figma"),
                         ("Visual Studio Code", "code"), ("iA Writer", "ia"), ("Notes", "notes"), ("Xcode", "xcode")]
            .map { (name: $0.0, id: $0.1) }
        precondition(FocusApps.match(["Chrome", "figma.app", "VS Code", "Nothing Here", "chrome"], installed: installed)
                     == ["chrome", "figma", "code"])
        precondition(FocusApps.match(["Notes app", "X"], installed: installed) == ["notes"])

        let start = Date(timeIntervalSince1970: 1_000_000)
        var session = FocusSession(task: "T", start: start, minutes: 45, allowed: ["figma"])
        precondition(session.allows("figma") && session.allows("com.apple.finder") && !session.allows("discord"))
        for utility in ["org.herf.Flux", "com.electron.wispr-flow", "com.stonerl.Thaw", "com.raycast.macos", "com.hegenberg.BetterTouchTool"] {
            precondition(session.allows(utility), utility)
        }
        session.passes["discord"] = start.addingTimeInterval(300)
        precondition(session.allows("discord", at: start.addingTimeInterval(299)))
        precondition(!session.allows("discord", at: start.addingTimeInterval(301)))
        var free = FocusSession(task: "T", start: start, minutes: 45, allowed: [])
        free.open = true
        free.blocked = ["discord"]
        precondition(free.allows("anything") && !free.allows("discord"))
        precondition(session.left(at: start) == 45 && session.left(at: start.addingTimeInterval(60 * 44 + 1)) == 1)
        precondition(session.left(at: start.addingTimeInterval(3000)) == 0)
        precondition(!FocusSession.accepts(reason: "because") && !FocusSession.accepts(reason: "a b c d"))
        precondition(FocusSession.accepts(reason: "Sam has the names"))
        precondition(FocusSession.length(45) == "45 min" && FocusSession.length(120) == "2 h" && FocusSession.length(75) == "1 h 15 min")
        let ask = FocusVerdict.request(session, app: "Discord", reason: "Sam has the names", tag: "1a2b3c4d", now: start)
        precondition(ask.hasPrefix("[Background focus check · 1a2b3c4d]\nTask: T\nTime left: 45 min\nApp: Discord\n") && ask.hasSuffix("\n\nReason: Sam has the names"))
        precondition(FocusVerdict.parse("ALLOW - needed for the copy. [1a2b3c4d]", tag: "1a2b3c4d")! == (true, "needed for the copy"))
        precondition(FocusVerdict.parse("**DENY** — Discord can wait 20 minutes.\n[1A2B3C4D]", tag: "1a2b3c4d")! == (false, "Discord can wait 20 minutes"))
        precondition(FocusVerdict.parse("Allowed apps are listed above.", tag: "x") == nil)
        precondition(FocusVerdict.parse("Sure, go ahead!", tag: "x") == nil)
        print("Passed focus line parsing, app matching, passes, time left and reasons.")
    }
}
