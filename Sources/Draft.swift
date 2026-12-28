import SwiftUI
import AppKit

// A nonactivating NSPanel has no Edit menu of its own. Route Wispr's paste
// to the selected range in a real, editable text view. Option belongs to Flow.
final class DraftText: NSTextView {
    var changed: (String) -> Void = { _ in }

    override func didChangeText() {
        super.didChangeText()
        changed(string)
    }

    static func isPaste(code: UInt16, key: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.contains(.command), !modifiers.contains(.control) else { return false }
        // Right Option may still be flagged when Flow posts Command-V.
        return key?.lowercased() == "v" || (code == 9 && modifiers.contains(.option))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if Self.isPaste(code: event.keyCode, key: key, modifiers: modifiers) {
            if isEditable && !event.isARepeat { pasteAsPlainText(nil) }
            return true
        }
        if modifiers == .command {
            switch key {
            case "a": selectAll(nil); return true
            case "c": copy(nil); return true
            case "x": if isEditable { cut(nil) }; return true
            case "z": if isEditable { undoManager?.undo() }; return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.initialFirstResponder = self
        focus()
    }

    func focus() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, window.isKeyWindow,
                  self.isEditable, window.firstResponder !== self else { return }
            window.makeFirstResponder(self)
        }
    }
}

struct DraftEditor: NSViewRepresentable {
    @ObservedObject var ui: Surface
    private let font = NSFont.systemFont(ofSize: 14)

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.automaticallyAdjustsContentInsets = false
        let text = DraftText(frame: NSRect(x: 0, y: 0, width: 250, height: 22))
        text.isRichText = false
        // The J/L composer is a separate input from the voice-note target.
        if #available(macOS 15.0, *) { text.writingToolsBehavior = .none }
        text.inlinePredictionType = .no
        text.isAutomaticTextCompletionEnabled = false
        text.font = font
        text.textColor = .labelColor
        text.drawsBackground = false
        text.focusRingType = .none
        text.allowsUndo = true
        text.textContainerInset = NSSize(width: 0, height: 2)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = .width
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.lineFragmentPadding = 0
        text.changed = { [weak ui] value in ui?.draft = value }
        scroll.documentView = text
        ui.editor = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? DraftText else { return }
        text.setAccessibilityLabel("Message \(ui.name)")
        if text.string != ui.draft && !text.hasMarkedText() {
            text.string = ui.draft
            text.setSelectedRange(NSRange(location: (ui.draft as NSString).length, length: 0))
            if ui.draft.isEmpty { text.undoManager?.removeAllActions(withTarget: text) }
        }
        if text.isEditable != !ui.waiting {
            text.isEditable = !ui.waiting
            if text.isEditable { text.focus() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 && width.isFinite else { return nil }
        let rect = ((ui.draft + "\u{200b}") as NSString).boundingRect(
            with: NSSize(width: width, height: 80), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font])
        return CGSize(width: width, height: min(74, max(22, ceil(rect.height) + 4)))
    }
}
