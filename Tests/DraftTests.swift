import AppKit
import SwiftUI

@main struct DraftTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        let ui = Surface()
        ui.mode = .messages
        var submitted = false
        ui.submit = { submitted = true }
        // Construct the actual panel offscreen. Do not touch the user's clipboard,
        // keyboard focus, account or microphone.
        let panel = Overlay(Inbox(ui: ui), size: NSSize(width: 408, height: 468), editable: true)
        let content = panel.contentView!
        func layout() {
            content.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        }
        layout()
        guard let editor = ui.editor else { fatalError("Missing draft editor") }
        precondition(panel.initialFirstResponder === editor)
        panel.focusDraft()
        precondition(panel.firstResponder === editor)
        func checkWritingTools() {
            if #available(macOS 15.0, *) { precondition(editor.writingToolsBehavior == .none) }
            precondition(editor.inlinePredictionType == .no && !editor.isAutomaticTextCompletionEnabled)
        }
        checkWritingTools()
        ui.waiting = true
        layout()
        precondition(!editor.isEditable)
        ui.waiting = false
        layout()
        panel.focusDraft()
        checkWritingTools()

        let reply = ChatMarkdown("""
        **Done** — [Take a look](https://example.com/a_(b)?n=1&k=2)
        👋 https://example.org/run.

        ## Note

        - *Check* `test`
        - Another line

        > Quote

        ```swift
        let link = "https://example.com"
        ```
        """)
        let intro = reply.blocks[0].text
        precondition(String(intro.characters) == "Done — Take a look\n👋 https://example.org/run.")
        precondition(intro.runs.compactMap(\.link).map(\.absoluteString) == [
            "https://example.com/a_(b)?n=1&k=2", "https://example.org/run"])
        precondition(intro.runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        precondition(reply.blocks[1].heading == 2 && reply.blocks[2].marker == "•" && reply.blocks[4].quote)
        precondition(reply.blocks.last?.language == "swift" && reply.blocks.last!.text.runs.compactMap(\.link).isEmpty)
        precondition(reply.preview.hasPrefix("Done — Take a look 👋"))
        let restricted = ChatMarkdown("[ignored](file:///tmp/a) and [command](codex://test) and `https://example.org`")
        precondition(restricted.blocks.first!.text.runs.compactMap(\.link).isEmpty)
        let table = ChatMarkdown("| Task | Due |\n| --- | --- |\n| Mix | Fri |")
        precondition(table.blocks.count == 1 && table.blocks[0].cells.map(\.count) == [2, 2])
        let ordered = ChatMarkdown("1. First\n2. Second")
        precondition(ordered.blocks.compactMap(\.marker) == ["1.", "2."])
        let room = Room(id: "r", dot: "d", viewer: "me", author: "a", name: "Dot")
        let msg = Message(["id":"m", "role":"user", "account_user_id":"a",
                           "content":["text":"**Input needed** — [Confirm](https://example.org)? [a1b2c3d4]"],
                           "created_at":"2026-12-19T12:00:00Z"], room: room)!
        ui.history = [msg]
        ui.mode = .tasks
        ui.selected = msg
        layout()
        precondition(ChatMarkdown(msg.display).preview == "Input needed — Confirm?")
        ui.mode = .messages
        ui.selected = nil
        layout()
        checkWritingTools()
        print("Passed Markdown layout, link targets, code, tables, reply previews and Writing Tools opt-out.")
        precondition(DraftText.isPaste(code: 9, key: "v", modifiers: .command))
        precondition(DraftText.isPaste(code: 9, key: "√", modifiers: [.option, .command]))
        precondition(!DraftText.isPaste(code: 9, key: "v", modifiers: .option))
        precondition(!DraftText.isPaste(code: 9, key: "v", modifiers: [.control, .shift]))
        precondition(!DraftText.isPaste(code: 9, key: "v", modifiers: [.control, .command]))
        precondition(editor.isEditable && editor.isSelectable && editor.bounds.width > 100)
        editor.insertText("A short note", replacementRange: NSRange(location: 0, length: 0))
        layout()
        precondition(ui.draft == "A short note")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("dictated", forType: .string)
        editor.setSelectedRange(NSRange(location: 2, length: 5))
        precondition(editor.readSelection(from: board, type: .string))
        layout()
        precondition(ui.draft == "A dictated note" && !submitted)
        let height = editor.enclosingScrollView!.bounds.height
        editor.insertText(String(repeating: "longer note ", count: 25), replacementRange: NSRange(location: 0, length: 0))
        layout()
        let grown = editor.enclosingScrollView!.bounds.height
        precondition(grown > height && grown <= 74 && !submitted)
        ui.draft = ""
        layout()
        precondition(editor.string.isEmpty && !submitted && !panel.isVisible)
        print("Passed native draft focus, typing, private paste, selection replacement, multiline sizing and no auto-send.")
    }
}
