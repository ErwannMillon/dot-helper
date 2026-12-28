import SwiftUI
import AppKit
import CoreImage
// Renders the focus screens over a stand-in desktop to dist/focus-preview-{light,dark}.png (paper)
// and dist/focus-preview-glass-{light,dark}.png (the Liquid Glass mockup).
@main struct FocusPreview {
    struct Desk<Content: View>: View {
        let title: String
        var dim = false
        var alignment: Alignment = .center
        var glass = false
        var page: ColorScheme? = nil  // what is behind, when it differs from the system
        var blurred: NSImage? = nil   // the backdrop, blurred, for the glass to show through
        @ViewBuilder var content: Content
        static var size: CGSize { CGSize(width: 660, height: 420) }
        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                ZStack(alignment: alignment) {
                    if let page { Backdrop(dim: dim, glass: glass).environment(\.colorScheme, page) }
                    else { Backdrop(dim: dim, glass: glass) }
                    content
                        .environment(\.focusFinish, glass ? .glass : .paper)
                        .environment(\.focusBackdrop, blurred.map { FocusBackdrop(image: $0, size: Self.size) })
                }
                .frame(width: Self.size.width, height: Self.size.height)
                .coordinateSpace(name: FocusBackdrop.space)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    // The stand-in desktop: a wallpaper and a window of work, dimmed under the gate.
    struct Backdrop: View {
        var dim = false
        var glass = false
        @Environment(\.colorScheme) var scheme
        var body: some View {
            let light = scheme == .light
            return ZStack {
                if glass { wallpaper } else {
                    LinearGradient(colors: light ? [Color(white: 0.9), Color(white: 0.83)]
                                   : [Color(white: 0.2), Color(white: 0.11)], startPoint: .top, endPoint: .bottom)
                }
                window.frame(maxWidth: .infinity, maxHeight: .infinity)
                if dim { Color.black.opacity(light ? 0.34 : 0.55) }
            }
            .frame(width: Desk<EmptyView>.size.width, height: Desk<EmptyView>.size.height)
        }
        // For the glass: colour behind the window, so the surface has something to carry.
        private var wallpaper: some View {
            let light = scheme == .light
            return ZStack {
                LinearGradient(colors: light ? [Color(red: 0.98, green: 0.85, blue: 0.74), Color(red: 0.78, green: 0.8, blue: 0.97)]
                               : [Color(red: 0.2, green: 0.12, blue: 0.3), Color(red: 0.05, green: 0.16, blue: 0.24)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle().fill(light ? Color(red: 1, green: 0.55, blue: 0.4) : Color(red: 0.85, green: 0.3, blue: 0.35))
                    .frame(width: 300).blur(radius: 70).offset(x: -230, y: -150).opacity(0.8)
                Circle().fill(light ? Color(red: 0.35, green: 0.6, blue: 1) : Color(red: 0.15, green: 0.45, blue: 0.9))
                    .frame(width: 320).blur(radius: 80).offset(x: 250, y: 170).opacity(0.8)
                Circle().fill(light ? Color(red: 0.5, green: 0.9, blue: 0.75) : Color(red: 0.1, green: 0.6, blue: 0.5))
                    .frame(width: 220).blur(radius: 60).offset(x: 240, y: -170).opacity(0.7)
            }
        }
        // A stand-in window, so the overlays are seen over work.
        private var window: some View {
            let light = scheme == .light
            return VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) { ForEach(0..<3, id: \.self) { _ in Circle().fill(Color.primary.opacity(0.16)).frame(width: 9, height: 9) } }
                ForEach(0..<9, id: \.self) { row in
                    RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(row == 0 ? 0.2 : 0.08))
                        .frame(width: [190, 420, 380, 440, 300, 410, 360, 430, 240][row], height: row == 0 ? 13 : 8)
                }
                if glass {
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(LinearGradient(colors: [Color(red: 1, green: 0.62, blue: 0.3), Color(red: 0.9, green: 0.3, blue: 0.5)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 150, height: 74)
                        RoundedRectangle(cornerRadius: 8)
                            .fill(LinearGradient(colors: [Color(red: 0.2, green: 0.75, blue: 0.7), Color(red: 0.25, green: 0.4, blue: 0.95)],
                                                 startPoint: .top, endPoint: .bottom))
                            .frame(width: 150, height: 74)
                        RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.98, green: 0.8, blue: 0.25)).frame(width: 150, height: 74)
                    }.padding(.top, 6)
                }
            }
            .padding(18).frame(width: 520, height: 300, alignment: .topLeading)
            .background(light ? Color.white : Color(white: 0.17), in: RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.14), radius: 18, y: 8)
        }
    }

    // The desk behind a card, blurred the way the glass would see it. Rendered and blurred
    // outside SwiftUI, since a blur inside ImageRenderer smears past its clip.
    @MainActor static func blurred(_ scheme: ColorScheme, dim: Bool) -> NSImage? {
        let desk = Backdrop(dim: dim, glass: true).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: desk)
        renderer.scale = 2
        guard let cg = renderer.cgImage else { return nil }
        let input = CIImage(cgImage: cg)
        guard let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputImageKey: input.clampedToExtent(),
                                                                       kCIInputRadiusKey: 44]),
              let output = blur.outputImage?.cropped(to: input.extent),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let flat = CIContext().createCGImage(output, from: input.extent, format: .RGBA8, colorSpace: space)
        else { return nil }
        return NSImage(cgImage: flat, size: Desk<EmptyView>.size)
    }

    @MainActor static func main() throws {
        let start = Date().addingTimeInterval(-13 * 60)
        var session = FocusSession(task: "Pricing page copy", start: start, minutes: 45,
                                   allowed: ["com.figma.Desktop", "com.google.Chrome", "pro.writer.mac", "com.todesktop.230313mzl4w4u92"])
        let fresh = FocusSession(task: session.task, start: Date(), minutes: 45, allowed: session.allowed)
        let slack = FocusApp.named("com.hnc.Discord")
        func gate(_ reason: String, detours: Int) -> FocusSurface {
            let focus = FocusSurface()
            var s = session
            if detours > 0 {
                s.detours = [.init(app: slack.id, name: slack.name, reason: "Ask Sam for the final plan names", date: Date())]
            }
            focus.session = s; focus.blocked = slack; focus.reason = reason
            return focus
        }
        var done = session
        done.detours = [
            .init(app: slack.id, name: slack.name, reason: "Ask Sam for the final plan names", date: Date()),
            .init(app: "com.apple.MobileSMS", name: "Messages", reason: "Client is waiting on a reply", date: Date()),
        ]
        session.start = start
        let long = FocusSession(task: "Rewrite the pricing page copy and send it to Sam for a last look", start: start, minutes: 45, allowed: [])

        func sheet(_ scheme: ColorScheme, glass: Bool) -> some View {
            VStack(alignment: .leading, spacing: 26) {
                HStack(spacing: 26) {
                    Desk(title: "Session starts · card beside the shortcuts", alignment: .trailing, glass: glass, blurred: glass ? blurred(scheme, dim: false) : nil) {
                        FocusStartCard(session: fresh, now: Date()).padding(.trailing, 22)
                    }
                    Desk(title: "Every minute · centred, pulse at full strength", glass: glass, blurred: glass ? blurred(scheme, dim: false) : nil) {
                        EdgePulse(); FocusToast(session: session, now: Date())
                    }
                }
                HStack(spacing: 26) {
                    Desk(title: "Opening an app that isn’t allowed", dim: true, glass: glass, blurred: glass ? blurred(scheme, dim: true) : nil) {
                        FocusGate(focus: gate("", detours: 0))
                    }
                    Desk(title: "With a reason typed", dim: true, glass: glass, blurred: glass ? blurred(scheme, dim: true) : nil) {
                        FocusGate(focus: gate("Sam has the final plan names", detours: 1))
                    }
                }
                HStack(spacing: 26) {
                    Desk(title: "Time’s up · summary", alignment: .trailing, glass: glass, blurred: glass ? blurred(scheme, dim: false) : nil) {
                        FocusSummary(session: done).padding(.trailing, 22)
                    }
                    Desk(title: "Last minute", glass: glass, blurred: glass ? blurred(scheme, dim: false) : nil) {
                        FocusToast(session: session, now: session.end.addingTimeInterval(-40))
                    }
                }
                if !glass {
                    HStack(spacing: 26) {
                        Desk(title: "Over the opposite kind of window", page: scheme == .light ? .dark : .light) {
                            EdgePulse(); FocusToast(session: session, now: Date())
                        }
                        Desk(title: "A long task, pulse half faded") {
                            EdgePulse().opacity(0.5); FocusToast(session: long, now: Date())
                        }
                    }
                }
            }
            .padding(30).background(scheme == .light ? Color(white: 0.97) : Color(white: 0.06))
            .environment(\.colorScheme, scheme)
        }
        for (scheme, glass, name) in [(ColorScheme.light, false, "light"), (.dark, false, "dark"),
                                      (.light, true, "glass-light"), (.dark, true, "glass-dark")] {
            NSApplication.shared.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            let renderer = ImageRenderer(content: sheet(scheme, glass: glass))
            renderer.scale = 2
            guard let cg = renderer.cgImage else { exit(1) }
            try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: "dist/focus-preview-\(name).png"))
        }
    }
}
