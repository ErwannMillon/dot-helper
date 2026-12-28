import Foundation

@main struct DotWindowTests {
    static func main() throws {
        let old = [1, 2]
        func selected(_ list: [Int], _ focus: Int?) -> Int? {
            DotWindow.fresh(before: old, after: list, focused: focus)
        }
        precondition(selected([2, 1], 2) == nil)           // ChatGPT reused a window
        precondition(selected([1, 2, 3], 1) == nil)       // user switched back
        precondition(selected([2, 1, 3], nil) == nil)     // no confirmed focus
        precondition(selected([2, 1, 3], 4) == nil)       // focus outside window list
        precondition(selected([1, 3, 4], 3) == nil)       // existing window disappeared
        precondition(selected([1, 2, 3, 4], 4) == nil)    // ambiguous creation
        precondition(selected([3, 2, 1], 3) == 3)
        precondition(DotWindow.fresh(before: [], after: [7], focused: 7) == 7)
        for title in ["Dot", "Dot 1 unread message", "Nova", "Nova\n3 unread messages"] {
            precondition(DotWindow.isDot(title, name: "Nova"))
        }
        for title in ["Dot Helper", "Dot 2", "Nova project", "Open Nova’s profile", "Call Dot", "New Chat"] {
            precondition(!DotWindow.isDot(title, name: "Nova"))
        }
        // With unread messages the row's label is only the count.
        for title in ["1 unread message", "12 unread messages", " 3  Unread Messages "] { precondition(DotWindow.isUnread(title)) }
        for title in ["Dot", "unread messages", "1 unread message in Work", "Mark as unread"] { precondition(!DotWindow.isUnread(title)) }
        precondition(DotWindow.unreadRow([("chat", 620), ("dot", 191)], sections: 340) == "dot")
        precondition(DotWindow.unreadRow([("chat", 620)], sections: 340) == nil)    // below the sections: a chat
        precondition(DotWindow.unreadRow([("dot", 191)], sections: nil) == "dot")
        precondition(DotWindow.unreadRow([(String, CGFloat)](), sections: 340) == nil)
        precondition(DotWindow.isReady(title: "Dot", control: "Start call", name: "Nova"))
        precondition(DotWindow.isReady(title: "Nova", control: "End call", name: "Nova"))
        precondition(DotWindow.isReady(title: "", control: "Open your dot’s profile", name: "Nova"))
        precondition(!DotWindow.isReady(title: "New Chat", control: "Start call", name: "Nova"))
        precondition(!DotWindow.isReady(title: "Dot Helper", control: "Start call", name: "Nova"))
        precondition(!DotWindow.isReady(title: "Dot", control: "Dot", name: "Nova"))

        let code = try String(contentsOfFile: "Sources/DotWindow.swift", encoding: .utf8)
        var navigation = DotWindow.Navigation()
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        precondition(navigation.next(ready: false, hasButton: false, now: start) == nil)
        precondition(navigation.next(ready: false, hasButton: true, now: start) == .press)
        precondition(navigation.next(ready: false, hasButton: true, now: start + 0.3) == nil)
        precondition(navigation.next(ready: true, hasButton: true, now: start + 1) == nil)
        var steps = [DotWindow.Navigation.Step]()
        for second in 1...40 {
            if let step = navigation.next(ready: false, hasButton: true, now: start + Double(second)) { steps.append(step) }
        }
        precondition(steps.count == 15 && steps[3] == .click && steps.filter { $0 == .click }.count == 3)

        precondition(DotWindow.isReady(title: "ChatGPT", control: "Dot controls", name: ""))
        precondition(DotWindow.isReady(title: "Dot", control: "Hang up", name: ""))
        precondition(DotWindow.isTitle(" Dot ", name: "") && DotWindow.isTitle("nova", name: "Nova"))
        precondition(!DotWindow.isTitle("ChatGPT", name: "") && !DotWindow.isTitle("Dot Helper", name: "Nova"))

        // Only the collapsed state's label reveals the sidebar; the rest could hide it.
        precondition(DotWindow.isReveal("Show sidebar") && DotWindow.isReveal(" show sidebar\n"))
        for label in ["Hide sidebar", "Toggle sidebar", "Toggle Sidebar", "Pin sidebar", "Show sidebar chat", "Dot", ""] {
            precondition(!DotWindow.isReveal(label))
        }
        precondition(code.contains("guard let entry = content.sidebar else {")
            && code.contains("AXUIElementPerformAction(toggle, kAXPressAction as CFString)"))

        let frame = CGRect(x: -1060, y: 40, width: 900, height: 640)
        let button = CGRect(x: -1050, y: 100, width: 200, height: 30)
        precondition(DotWindow.clickPoint(button: button, window: frame) == CGPoint(x: -950, y: 115))
        precondition(DotWindow.clickPoint(button: button.offsetBy(dx: -20, dy: 0), window: frame) == nil)
        precondition(DotWindow.clickPoint(button: button.offsetBy(dx: 0, dy: 800), window: frame) == nil)
        precondition(DotWindow.clickPoint(button: .zero, window: frame) == nil)
        precondition(DotWindow.clickPoint(button: .infinite, window: frame) == nil)
        for forbidden in ["chatgpt.com", "codex://", ".open(", ".activate(", "CGEvent(", ".post(tap:", "CGWarpMouseCursorPosition"] {
            precondition(!code.contains(forbidden))
        }
        precondition(code.components(separatedBy: ".postToPid(pid)").count == 3)
        print("Passed fresh-window selection, Dot readiness, repeated navigation, sidebar reveal and guarded click geometry.")
    }
}
