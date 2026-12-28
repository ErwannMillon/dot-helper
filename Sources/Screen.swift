import AppKit
import ScreenCaptureKit

enum Screen {
    static func capture(_ display: CGDirectDisplayID) async throws -> Data {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let screen = content.displays.first(where: { $0.displayID == display }) else { throw DotError.upload }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: screen, excludingApplications: own, exceptingWindows: [])
        let config = SCStreamConfiguration()
        let ratio = min(2, 2400 / Double(max(screen.width, screen.height)))
        config.width = Int(Double(screen.width) * ratio)
        config.height = Int(Double(screen.height) * ratio)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let jpg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.88])
        else { throw DotError.upload }
        return jpg
    }
}
