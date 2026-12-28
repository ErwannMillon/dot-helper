import SwiftUI
import AppKit

final class Overlay: NSPanel {
    var acceptsKeys = false
    private var shift = ShiftTap()
    weak var noteField: NSTextView? { didSet { shift.interrupt() } }
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if let field = noteField, responder != nil, responder !== field { return false }
        return super.makeFirstResponder(responder)
    }
    var escape: () -> Void = {}
    var enter: () -> Void = {}
    var lost: () -> Void = {}
    override var canBecomeKey: Bool { acceptsKeys }
    override var canBecomeMain: Bool { false }

    init<Content: View>(_ root: Content, size: NSSize, editable: Bool = false) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        acceptsKeys = editable
        title = "Dot Helper"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        let rootView = NSView(frame: NSRect(origin: .zero, size: size))
        host.frame = rootView.bounds
        host.autoresizingMask = [.width, .height]
        rootView.addSubview(host)
        contentView = rootView
    }

    static var screenAtPointer: NSScreen {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens[0]
    }
    enum Placement { case edge, beside, right, corner, bottom }
    // `slide` moves a panel that is already showing, instead of jumping.
    func show(_ position: Placement, slide: Bool = false) {
        let f = Self.screenAtPointer.visibleFrame
        let x: CGFloat, y: CGFloat
        switch position {
        case .edge: x = f.maxX - frame.width + 4; y = f.midY - frame.height / 2
        // Left of the shortcuts shown by `.edge`.
        case .beside: x = f.maxX - frame.width - 118; y = f.midY - frame.height / 2
        // The same card alone at the screen's edge, while the shortcuts are hidden.
        case .right: x = f.maxX - frame.width; y = f.midY - frame.height / 2
        case .corner: x = f.maxX - frame.width + 6; y = f.maxY - frame.height + 6
        // The capture bar covers Wispr Flow's own bar, which is centred 29 points above the bottom
        // of the usable screen. Ours is 46 tall and starts 23 above the panel's bottom.
        case .bottom: x = f.midX - frame.width / 2; y = f.minY + 29 - 46
        }
        let origin = NSPoint(x: x.rounded(), y: y.rounded())
        if slide && isVisible && frame.origin != origin {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().setFrame(NSRect(origin: origin, size: frame.size), display: true)
            }
        } else {
            setFrameOrigin(origin)
        }
        // Wispr Flow floats its bar at the screen-saver level, so the bar that hides it goes one above.
        level = position == .bottom ? NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1) : .statusBar
        if acceptsKeys { makeKeyAndOrderFront(nil) } else { orderFrontRegardless() }
    }
    override func becomeKey() {
        super.becomeKey()
        focusDraft()
    }

    func focusDraft() {
        if let input = initialFirstResponder as? DraftText, input.isEditable, firstResponder !== input {
            _ = makeFirstResponder(input)
        }
    }

    override func sendEvent(_ event: NSEvent) {
        if let field = noteField, isKeyWindow, firstResponder === field {
            switch event.type {
            case .flagsChanged:
                let flags = event.modifierFlags
                let other = !flags.intersection([.control, .option, .command, .function]).isEmpty
                if shift.change(code: event.keyCode, pressed: flags.contains(.shift),
                                otherModifiers: other, time: event.timestamp) {
                    enter()
                    return
                }
            case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
                shift.interrupt()
            default: break
            }
        }
        if noteField == nil, acceptsKeys, event.type == .keyDown, !event.isARepeat,
           (firstResponder as? NSTextView)?.hasMarkedText() != true {
            if event.keyCode == 53 { escape(); return }
            if let input = firstResponder as? DraftText, input.isEditable, [36, 76].contains(event.keyCode),
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                enter()
                return
            }
        }
        super.sendEvent(event)
    }
    override func resignKey() { shift.interrupt(); super.resignKey(); if isVisible { lost() } }
}
