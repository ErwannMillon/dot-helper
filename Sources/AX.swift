import AppKit
import ApplicationServices

// Accessibility reads shared by the ChatGPT integrations.
enum AX {
    static let chatGPT = "com.openai.codex"

    static func read(_ node: AXUIElement, _ key: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
        return value
    }

    static func element(_ value: AnyObject?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        element(read(node, key))
    }

    static func children(_ node: AXUIElement) -> [AXUIElement] {
        read(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    // Top-left desktop coordinates.
    static func frame(_ node: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let p = read(node, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = read(node, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
