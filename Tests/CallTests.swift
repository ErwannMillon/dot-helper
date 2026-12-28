import Foundation

@main struct CallTests {
    static func main() throws {
        let code = try String(contentsOfFile: "Sources/DotCall.swift", encoding: .utf8)
        for forbidden in ["NSWorkspace", ".activate(", ".open(", "kAXRaiseAction", "CGEvent(", "NSAppleScript", "Process()"] {
            precondition(!code.contains(forbidden), "Calls must never open or switch windows")
        }
        let id = "dot_example-12"
        precondition(DotCall.route(nil, id: id) == .shell)
        precondition(DotCall.route(URL(string: "app://-/index.html"), id: id) == .shell)
        precondition(DotCall.matches("Open Test’s profile", name: "Test"))
        precondition(!DotCall.matches("Open Other’s profile", name: "Test"))
        for other in ["https://chatgpt.com/dots?id=else", "https://chatgpt.com/c/1",
                      "app://-/dots/other", "app://-/index.html#/dots/other",
                      "https://chatgpt.com/dots?id=\(id)&id=other", "https://example.org/dots/\(id)"] {
            precondition(DotCall.route(URL(string: other)!, id: id) == .other)
        }
        for good in ["https://CHATGPT.com/dots/?id=\(id)", "app://-/dots/\(id)", "https://chatgpt.com/dots/\(id)"] {
            precondition(DotCall.route(URL(string: good)!, id: id) == .primary)
        }
        for label in ["Call", "Start voice chat", "Start call now", "Call in progress", "Start dictation"] {
            precondition(DotCall.action(role: "AXButton", labels: [label], enabled: true, pressed: false) == .skip)
        }
        precondition(DotCall.action(role: "AXLink", labels: ["Start call"], enabled: true, pressed: false) == .skip)
        precondition(DotCall.action(role: "AXButton", labels: ["Start call"], enabled: false, pressed: false) == .disabled)
        precondition(DotCall.action(role: "AXButton", labels: ["Start call"], enabled: true, pressed: false) == .start)
        precondition(DotCall.action(role: "AXCheckBox", labels: ["Start call"], enabled: false, pressed: true) == .active)
        precondition(DotCall.action(role: "AXButton", labels: ["End call"], enabled: true, pressed: false) == .active)
        precondition(DotCall.action(role: "AXButton", labels: ["Phone", "Start call"], enabled: true, pressed: false) == .start)
        precondition(DotCall.matches("Open your dot’s profile", name: "Test"))
        precondition(DotCall.matches("dot", name: "Dot"))
        precondition(DotCall.matches("Dot", name: ""))
        precondition(!DotCall.matches("Dot", name: "", control: true))
        precondition(!DotCall.matches("Test", name: "Test", control: true))
        precondition(DotCall.matches("Open Test’s profile", name: "Test", control: true))
        precondition(DotCall.matches("Dot controls", name: "", control: true))
        precondition(DotCall.matches("Open your dot’s profile", name: ""))
        precondition(!DotCall.matches("Dot Helper", name: ""))
        precondition(!code.contains("idebar"), "Calls must never switch a window that shows another chat")
        print("Passed background Dot identity, control labels, disabled buttons and active-call guards.")
    }
}
