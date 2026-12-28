import SwiftUI
import AppKit

// An app as the focus screens show it.
struct FocusApp: Equatable, Identifiable {
    let id: String          // bundle identifier
    let name: String
    static func == (a: FocusApp, b: FocusApp) -> Bool { a.id == b.id }

    var icon: NSImage {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            return NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
        }
        return Self.flat(NSWorkspace.shared.icon(forFile: url.path))
    }
    // App icons can carry extended-range colour, which dims everything drawn with them
    // in a still render. Redraw the icon as an ordinary 8-bit picture.
    static func flat(_ image: NSImage, side: Int = 128) -> NSImage {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        let flat = NSImage(size: NSSize(width: side / 2, height: side / 2))
        flat.addRepresentation(rep)
        return flat
    }
    static func named(_ id: String) -> FocusApp {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        let name = url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
        return FocusApp(id: id, name: name ?? id)
    }
}

final class FocusSurface: ObservableObject {
    @Published var session: FocusSession?
    @Published var now = Date()
    @Published var demo: FocusSession?      // stands in for a session when the reminder is only being tried
    @Published var beat = 0                 // counts reminders, so each one can animate
    @Published var blocked: FocusApp?       // the app waiting behind the gate
    @Published var reason = ""
    @Published var judging = false          // Dot is reading the reason
    @Published var verdict: String?         // what Dot said when it refused
    @Published var asking = 0               // rises each time the gate opens, to take the keyboard
    @Published var finished: FocusSession?  // shown in the summary
    var back = {}                           // leave the blocked app
    var pass = {}                           // open it, with the reason typed
    var end = {}
    var extend: (Int) -> Void = { _ in }
    var close = {}
}

// How far through the session we are: a thin ring that fills clockwise.
struct FocusRing: View {
    let progress: Double
    var size: CGFloat = 14
    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.13), lineWidth: size / 7)
            Circle().trim(from: 0, to: max(0.02, progress))
                .stroke(Color.primary, style: StrokeStyle(lineWidth: size / 7, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// Once a minute, in the middle of the screen: the task and the time left. It never takes a click.
struct FocusToast: View {
    let session: FocusSession
    let now: Date
    var glow = 0.0   // how strongly the blue halo around the pill shows
    @Environment(\.colorScheme) private var scheme
    @Environment(\.focusFinish) private var finish
    var body: some View {
        let left = session.left(at: now)
        HStack(spacing: 10) {
            FocusRing(progress: session.progress(at: now), size: 17)
            Text(verbatim: session.task).font(.system(size: 15, weight: .semibold)).lineLimit(1)
            Text(verbatim: left == 0 ? "time’s up" : FocusSession.length(left) + " left")
                .font(.system(size: 15).monospacedDigit()).foregroundStyle(.secondary).fixedSize()
        }
        .padding(.leading, 13).padding(.trailing, 18).frame(height: 42).focusSurface(21)
        .background {
            // A soft halo that pulses with the display's edge.
            Capsule().stroke(Color.accent, lineWidth: 5).blur(radius: 7).opacity(glow * 0.75)
        }
        .overlay { Capsule().strokeBorder(Color.accent, lineWidth: 1).opacity(glow * 0.6) }
        // It can land on anything, so it stands higher than the cards at the screen's edge.
        .background {
            if finish == .paper {   // glass has its own shadow, and must stay see-through
                Capsule().fill(scheme == .light ? Color.white : Color(white: 0.145)).padding(1)
                    .shadow(color: .black.opacity(scheme == .light ? 0.18 : 0.5), radius: 20, y: 9)
            }
        }
        .frame(maxWidth: 480)   // a long task is cut short, the time never is
        .accessibilityElement(children: .combine)
    }
}

// A thin blue line around the display with a soft glow inside it. Drawn once, without a blur,
// so fading it on several large displays stays cheap.
struct EdgePulse: View {
    var body: some View {
        Canvas { context, size in
            func line(_ inset: CGFloat, _ width: CGFloat, _ color: Color) {
                let box = CGRect(origin: .zero, size: size).insetBy(dx: inset + width / 2, dy: inset + width / 2)
                context.stroke(Path(box), with: .color(color), lineWidth: width)
            }
            let reach = 22
            for step in 0..<reach {
                let near = 1 - Double(step) / Double(reach)
                line(3 + CGFloat(step), 1, .accent.opacity(0.6 * near * near))
            }
            line(0, 3, .accent)
        }
        .accessibilityHidden(true)
    }
}

struct AppIcons: View {
    let apps: [FocusApp]
    var size: CGFloat = 26
    var body: some View {
        HStack(spacing: 5) {
            ForEach(apps.prefix(8)) { app in
                Image(nsImage: app.icon).resizable().interpolation(.high)
                    .frame(width: size, height: size).help(app.name).accessibilityLabel(app.name)
            }
            if apps.count > 8 {
                Text(verbatim: "+\(apps.count - 8)").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            }
        }
    }
}

// Shown beside the shortcuts when a session begins, and again under Control and Shift.
struct FocusStartCard: View {
    let session: FocusSession
    let now: Date
    var end: () -> Void = {}
    private static let clock: DateFormatter = {
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none; return f
    }()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                FocusRing(progress: session.progress(at: now), size: 12)
                Text("Focus").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button(action: end) {
                    Text("End").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).frame(height: 21)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }.buttonStyle(.plain).help("End the session")
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: session.task).font(.system(size: 17, weight: .semibold)).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "\(FocusSession.length(session.left(at: now))) left · until \(Self.clock.string(from: session.end))")
                    .font(.system(size: 13).monospacedDigit()).foregroundStyle(.secondary)
            }
            if session.open == true {
                VStack(alignment: .leading, spacing: 7) {
                    if let blocked = session.blocked, !blocked.isEmpty {
                        AppIcons(apps: blocked.map(FocusApp.named)).padding(.leading, -2)
                        Text("Only these ask why first.").font(.system(size: 11)).foregroundStyle(.tertiary)
                    } else {
                        Text("No app is blocked.").font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                }
            } else if !session.allowed.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    AppIcons(apps: session.allowed.map(FocusApp.named)).padding(.leading, -2)
                    Text("Anything else asks why first.").font(.system(size: 11)).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(16).frame(width: 300, alignment: .leading).focusSurface(22)
    }
}

// Covers an app that is not part of the session. Going back is one key. Opening it takes a reason.
struct FocusGate: View {
    @ObservedObject var focus: FocusSurface
    var field: AnyView?      // the live text field. The preview draws a still one.
    var body: some View {
        if let app = focus.blocked, let session = focus.session {
            let ready = FocusSession.accepts(reason: focus.reason)
            let detours = session.detours.count
            VStack(spacing: 0) {
                Image(nsImage: app.icon).resizable().interpolation(.high).frame(width: 56, height: 56)
                    .padding(.bottom, 14)
                Text(verbatim: "\(app.name) isn’t part of this")
                    .font(.system(size: 20, weight: .semibold)).multilineTextAlignment(.center)
                HStack(spacing: 7) {
                    FocusRing(progress: session.progress(at: focus.now), size: 12)
                    Text(verbatim: "\(session.task) · \(FocusSession.length(session.left(at: focus.now))) left")
                        .font(.system(size: 13).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }.padding(.top, 6)

                Group {
                    if let field { field } else {
                        Text(verbatim: focus.reason.isEmpty ? "Why do you need \(app.name) right now?" : focus.reason)
                            .font(.system(size: 14)).foregroundStyle(focus.reason.isEmpty ? .tertiary : .primary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
                .padding(.horizontal, 13).padding(.vertical, 11).frame(height: 68)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.top, 20)

                HStack(spacing: 8) {
                    Button(action: focus.back) {
                        HStack(spacing: 7) {
                            Text("Back to work").font(.system(size: 13, weight: .semibold))
                            keycap("esc", solid: true)
                        }
                        .padding(.leading, 15).padding(.trailing, 8).frame(height: 36)
                        .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                        .background(Color.primary, in: Capsule())
                    }.buttonStyle(.plain)
                    Spacer(minLength: 0)
                    Button(action: focus.pass) {
                        HStack(spacing: 7) {
                            if focus.judging {
                                ProgressView().controlSize(.small).frame(width: 21, height: 21)
                                Text("Dot is deciding").font(.system(size: 13, weight: .medium))
                            } else {
                                Text("Ask Dot").font(.system(size: 13, weight: .medium))
                                keycap("↩")
                            }
                        }
                        .foregroundStyle(Color.primary.opacity(ready || focus.judging ? 1 : 0.32))
                        .padding(.leading, focus.judging ? 9 : 15).padding(.trailing, focus.judging ? 15 : 8).frame(height: 36)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                    }.buttonStyle(.plain).disabled(!ready || focus.judging)
                        .help(ready ? "Dot opens \(app.name) for five minutes if the reason is good" : "Say why first, in a few words")
                }.padding(.top, 12)

                if let verdict = focus.verdict {
                    Text(verbatim: verdict).font(.system(size: 13, weight: .medium)).multilineTextAlignment(.center)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true).padding(.top, 14)
                } else if detours > 0 {
                    Text(verbatim: detours == 1 ? "You’ve left once this session." : "You’ve left \(detours) times this session.")
                        .font(.system(size: 11)).foregroundStyle(.tertiary).padding(.top, 14)
                }
            }
            .padding(.horizontal, 24).padding(.top, 26).padding(.bottom, detours > 0 || focus.verdict != nil ? 20 : 26)
            .frame(width: 400).focusSurface(28)
        }
    }

    private func keycap(_ label: String, solid: Bool = false) -> some View {
        Text(verbatim: label).font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 6).frame(minWidth: 21, minHeight: 21)
            .background((solid ? Color(nsColor: .windowBackgroundColor) : Color.primary).opacity(solid ? 0.2 : 0.07),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// When time runs out or the session is ended: what happened, and the next step.
struct FocusSummary: View {
    let session: FocusSession
    var pressed: Int?
    var extend: (Int) -> Void = { _ in }
    var close: () -> Void = {}
    private var away: Int { session.detours.count * 5 }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Text(verbatim: "✓").font(.system(size: 14, weight: .semibold)).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: session.task).font(.system(size: 14, weight: .medium)).lineLimit(2)
                    Text(verbatim: line).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Dismiss")
            }
            if !session.detours.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(session.detours.suffix(4).enumerated()), id: \.offset) { _, detour in
                        HStack(alignment: .top, spacing: 8) {
                            Image(nsImage: FocusApp(id: detour.app, name: detour.name).icon).resizable()
                                .interpolation(.high).frame(width: 18, height: 18)
                            Text(verbatim: "“\(detour.reason)”").font(.system(size: 12)).foregroundStyle(.secondary)
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            ActionRows(links: [], options: ["Done", "15 more minutes"], numbered: true, pressed: pressed,
                       open: { _ in }) { $0 == "Done" ? close() : extend(15) }
        }
        .padding(14).frame(width: 300).focusSurface(22)
    }
    private var line: String {
        let count = session.detours.count
        let detours = count == 0 ? "no detours" : count == 1 ? "1 detour" : "\(count) detours"
        return "\(FocusSession.length(session.minutes)) · \(detours)"
    }
}

// How the focus screens are surfaced: the helper's white paper (the default), or Liquid Glass
// with a mostly opaque tint so text stays as legible as on paper.
enum FocusFinish { case paper, glass }

// A still render cannot see behind itself, so the preview hands the glass an already blurred
// picture of the desktop and the named coordinate space that picture fills.
struct FocusBackdrop {
    let image: NSImage
    let size: CGSize
    static let space = "focus.backdrop"
}

private struct FocusFinishKey: EnvironmentKey { static let defaultValue = FocusFinish.paper }
private struct FocusBackdropKey: EnvironmentKey { static let defaultValue: FocusBackdrop? = nil }
extension EnvironmentValues {
    var focusFinish: FocusFinish {
        get { self[FocusFinishKey.self] } set { self[FocusFinishKey.self] = newValue }
    }
    var focusBackdrop: FocusBackdrop? {
        get { self[FocusBackdropKey.self] } set { self[FocusBackdropKey.self] = newValue }
    }
}

struct FocusGlass: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.focusBackdrop) private var backdrop
    let radius: CGFloat
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }
    private var light: Bool { scheme == .light }
    // The tint that keeps it "not too transparent": about four fifths opaque.
    private var tint: Color { light ? Color(white: 0.985).opacity(0.8) : Color(white: 0.13).opacity(0.8) }

    func body(content: Content) -> some View {
        if let backdrop {
            still(content, backdrop)
        } else if #available(macOS 26.0, *) {
            content.background { ZStack { tint; glow }.clipShape(shape) }.overlay(rim).glassEffect(.regular, in: shape)
        } else {
            content.paper(radius)
        }
    }

    // A soft light along the top edge, under the content.
    private var glow: some View {
        LinearGradient(colors: [.white.opacity(light ? 0.55 : 0.07), .white.opacity(0)],
                       startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.35))
    }
    // A thin bright rim, brighter where the light falls, over a hairline that holds the edge.
    private var rim: some View {
        ZStack {
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(light ? 0.95 : 0.26), .white.opacity(light ? 0.4 : 0.07)],
                                              startPoint: .top, endPoint: .bottom), lineWidth: 1)
            shape.strokeBorder(Color.black.opacity(light ? 0.06 : 0.35), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }

    private func still(_ content: Content, _ backdrop: FocusBackdrop) -> some View {
        content
            .background {
                ZStack {
                    GeometryReader { proxy in
                        let frame = proxy.frame(in: .named(FocusBackdrop.space))
                        Image(nsImage: backdrop.image).resizable()
                            .frame(width: backdrop.size.width, height: backdrop.size.height)
                            .offset(x: -frame.minX, y: -frame.minY)
                    }
                    tint
                    glow
                }
                .clipShape(shape)
            }
            .overlay(rim)
            .shadow(color: .black.opacity(light ? 0.11 : 0.3), radius: 22, y: 10)
            .shadow(color: .black.opacity(light ? 0.03 : 0.12), radius: 1.5, y: 0.5)
    }
}

extension View {
    // The surface every focus screen sits on. Paper unless `focusFinish` says glass.
    @ViewBuilder func focusSurface(_ radius: CGFloat) -> some View {
        FocusSurfaced(radius: radius, content: self)
    }
}

private struct FocusSurfaced<Content: View>: View {
    @Environment(\.focusFinish) private var finish
    let radius: CGFloat
    let content: Content
    var body: some View {
        switch finish {
        case .paper: content.paper(radius)
        case .glass: content.modifier(FocusGlass(radius: radius))
        }
    }
}
