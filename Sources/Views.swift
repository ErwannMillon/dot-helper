import SwiftUI
import AVFoundation
import CoreAudio
import AppKit

enum Mode { case idle, note, call, messages, tasks }
enum Shot { case none, capturing, attached, failed }

final class Surface: ObservableObject {
    @Published var mode: Mode = .idle
    @Published var name = "Dot"
    @Published var status = ""
    @Published var shot: Shot = .none
    @Published var history = [Message]()
    @Published var draft = ""
    weak var editor: DraftText?
    @Published var selected: Message?
    @Published var dismissed = Set<String>()
    @Published var waiting = false
    @Published var loading = false
    @Published var sent = false
    @Published var error = ""
    var cancel = {}
    var submit = {}
    var attach = {}
    var speak = {}
    var hide: (String) -> Void = { _ in }
    @Published var card: Card?
    @Published var pressed: Int?      // the card row just picked with a number key, counted from 1
    @Published var radial = false     // the shortcuts are on screen
    @Published var working = false    // Dot has a request it has not answered yet
    var answer: (String, String) -> Void = { _, _ in }   // message id, chosen option
    var open: (URL) -> Void = { _ in }
    var closeCard = {}
    var hoverCard: (Bool) -> Void = { _ in }
    var change: (Mode) -> Void = { _ in }
}

extension Color {
    // The app is black, white and grey. Anything that does need a colour uses this blue.
    // Each variant keeps at least 3:1 against both a white page and a dark editor.
    static let accent = Color(nsColor: NSColor(name: nil) { look in
        look.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.271, green: 0.541, blue: 1, alpha: 1)      // #458AFF
            : NSColor(srgbRed: 0.114, green: 0.373, blue: 0.961, alpha: 1)  // #1D5FF5
    })
}

struct Paper: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let radius: CGFloat
    func body(content: Content) -> some View {
        content
            .background(scheme == .light ? Color.white : Color(white: 0.145),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color.primary.opacity(scheme == .light ? 0.07 : 0.14), lineWidth: 0.7))
            .shadow(color: .black.opacity(0.105), radius: 13, y: 5)
            .shadow(color: .black.opacity(0.045), radius: 2, y: 1)
    }
}
extension View {
    func paper(_ radius: CGFloat = 32) -> some View { modifier(Paper(radius: radius)) }
}

struct RoundButton: View {
    let symbol: String
    let help: String
    var solid = false
    let action: () -> Void
    @State private var over = false
    @Environment(\.colorScheme) var scheme
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: solid ? .bold : .medium))
                .frame(width: 32, height: 32)
                .foregroundStyle(solid ? (scheme == .light ? Color.white : Color.black) : Color.primary)
                .background(solid ? Color.primary : Color.primary.opacity(over ? 0.12 : 0.052), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
        .onHover { over = $0 }
    }
}

struct Radial: View {
    @ObservedObject var ui: Surface
    var choose: (Mode) -> Void
    var show = true
    private var visible: Bool { ui.radial || !show }
    private let centre = CGPoint(x: 56, y: 0)   // the dot the shortcuts sit around
    var body: some View {
        ZStack {
            arcKey("J", "bubble.left", "Dot", .messages, 0)
            arcKey("K", "checklist", "Tasks", .tasks, 1)
            arcKey("L", "phone", "Call Dot", .call, 2)
            Group {
                if ui.working { Spinner(paused: !visible) } else { Circle().fill(.primary).frame(width: 8, height: 8) }
            }
            .frame(width: 12, height: 12).padding(4).paper(10).offset(x: centre.x, y: centre.y)
            .accessibilityLabel(ui.working ? "Dot is working" : "Dot is idle")
            .opacity(visible ? 1 : 0)
            .animation(visible ? .easeOut(duration: 0.1) : nil, value: visible)
        }
        .frame(width: 156, height: 196)
    }
    // Where a shortcut rests, turned about the dot. Only its position turns, so it stays level.
    private func place(_ index: Int, turned degrees: Double) -> CGSize {
        let rest = CGPoint(x: index == 1 ? -17 : 18, y: CGFloat(index - 1) * 49)
        let angle = degrees * .pi / 180, dx = rest.x - centre.x, dy = rest.y - centre.y
        return CGSize(width: centre.x + dx * cos(angle) - dy * sin(angle),
                      height: centre.y + dx * sin(angle) + dy * cos(angle))
    }
    private func arcKey(_ key: String, _ symbol: String, _ label: String,
                        _ mode: Mode, _ index: Int) -> some View {
        Button { choose(mode) } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 15, weight: .medium)).frame(width: 18)
                Text(key).font(.system(size: 12, weight: .semibold))
                    .frame(width: 21, height: 21)
                    .background(Color.primary.opacity(0.068), in: RoundedRectangle(cornerRadius: 6))
            }
            .padding(.leading, 12).padding(.trailing, 9).frame(height: 40).paper()
        }
        .buttonStyle(.plain).help(label).accessibilityLabel("\(key) · \(label)")
        // Each shortcut starts a few degrees back along the arc and swings counterclockwise
        // into place. Hiding is instant, so the next opening starts clean.
        .scaleEffect(visible ? 1 : 0.94)
        .opacity(visible ? 1 : 0)
        .offset(place(index, turned: visible ? 0 : 5))
        .animation(visible ? .easeOut(duration: 0.05) : nil, value: visible)
    }
}

// A small turning arc around a dot: Dot is working on something.
struct Spinner: View {
    var paused = false   // nothing to redraw while the shortcuts are hidden
    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: paused)) { moment in
            ZStack {
                Circle().fill(.primary).frame(width: 4, height: 4)
                Circle().trim(from: 0, to: 0.62)
                    .stroke(.primary, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                    .rotationEffect(.degrees(moment.date.timeIntervalSinceReferenceDate * 400))
                    .padding(1)
            }
        }
    }
}

// A row darkens while the pointer holds it down, or just after its number key picks it.
struct RowPress: ButtonStyle {
    var picked = false
    func makeBody(configuration: Configuration) -> some View {
        let down = picked || configuration.isPressed
        configuration.label
            .background(Color.primary.opacity(down ? 0.17 : 0.052), in: RoundedRectangle(cornerRadius: 11))
            .contentShape(RoundedRectangle(cornerRadius: 11))
            .scaleEffect(down ? 0.985 : 1)
            .animation(.easeOut(duration: 0.08), value: down)
    }
}

// Dot's choices and tappable items. With `numbered`, each row shows the digit
// that picks it together with Control and Shift.
struct ActionRows: View {
    let links: [Link]
    let options: [String]
    var numbered = false
    var pressed: Int?
    let open: (URL) -> Void
    let choose: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(links.enumerated()), id: \.offset) { index, link in
                Button { open(link.url) } label: {
                    HStack(spacing: 9) {
                        if numbered && options.isEmpty && index < 9 { badge(index + 1) }
                        if let image = link.image {
                            AsyncImage(url: image) { $0.resizable().scaledToFill() } placeholder: { Color.primary.opacity(0.06) }
                                .frame(width: 34, height: 34).clipShape(RoundedRectangle(cornerRadius: 7))
                        } else if !link.emoji.isEmpty {
                            Text(verbatim: link.emoji).font(.system(size: 17)).frame(width: 22)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: link.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                            if !link.subtitle.isEmpty {
                                Text(verbatim: link.subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(RowPress(picked: options.isEmpty && pressed == index + 1)).help(link.url.absoluteString)
            }
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                Button { choose(option) } label: {
                    HStack(spacing: 9) {
                        if numbered && index < 9 { badge(index + 1) }
                        Text(verbatim: option).font(.system(size: 13, weight: .medium)).lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(RowPress(picked: pressed == index + 1))
            }
        }
    }

    private func badge(_ number: Int) -> some View {
        Text(verbatim: "\(number)").font(.system(size: 12, weight: .semibold))
            .frame(width: 21, height: 21)
            .background(Color.primary.opacity(0.068), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("Control Shift \(number)")
    }
}

// Dot's latest answer. It appears beside the shortcuts for a few seconds, and
// again whenever Control and Shift are held.
struct CardView: View {
    @ObservedObject var ui: Surface
    var body: some View {
        HStack {
            Spacer(minLength: 0)
            if let card = ui.card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        Text(verbatim: ResultNotice.icon(input: card.input)).font(.system(size: 14, weight: .semibold))
                        Text(verbatim: card.text.isEmpty ? ui.name : card.text)
                            .font(.system(size: 14, weight: .medium)).lineLimit(4).lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button(action: ui.closeCard) {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                                .frame(width: 20, height: 20).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Dismiss")
                    }
                    if !card.links.isEmpty || !card.options.isEmpty {
                        ActionRows(links: card.links, options: card.options, numbered: true, pressed: ui.pressed, open: ui.open) {
                            ui.answer(card.id, $0)
                        }
                    }
                }
                .padding(14).frame(width: 300).paper(22)
                .onHover { ui.hoverCard($0) }
            }
        }
        .padding(.trailing, 14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }
}

// Listens to the microphone alongside Wispr Flow, only to draw the level in the capture bar.
// It listens to every microphone Wispr Flow is recording from and shows the loudest, since
// Flow can hold several open and only one of them carries the voice. Until Flow starts it
// listens to the default microphone and any other already in use, so the bars are ready.
final class Meter: NSObject, ObservableObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    @Published var level: CGFloat = 0     // how loud the voice is, 0 to 1, smoothed
    private var ambient: Float = -50      // the room's own noise, in decibels, learned while listening
    private var open = [AudioDeviceID: (session: AVCaptureSession, output: AVCaptureAudioDataOutput)]()
    private var failed = [AudioDeviceID: Date]()   // when a microphone last failed to open
    private var ticker: Timer?
    private var count = 0
    private var wanted = false
    private let queue = DispatchQueue(label: "local.dot-helper.meter")

    func start() {
        guard !wanted else { return }
        wanted = true
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, ok, self.wanted, self.ticker == nil else { return }
                self.tick()
                self.ticker = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
            }
        }
    }

    private func tick() {
        // Look for microphones a few times a second. Asking is cheap but not free.
        if count % 6 == 0 { follow() }
        count += 1
        let heardNow = open.values.compactMap { $0.output.connections.first?.audioChannels.first?.averagePowerLevel }
        guard let loudness = heardNow.max() else { return }
        // The quietest recent moment is the room. It follows a drop at once and creeps up slowly,
        // so pauses between words keep it honest and speech does not raise it.
        ambient = loudness < ambient ? loudness : min(loudness, ambient + 1.0 / 30)
        let heard = Meter.scale(decibels: loudness, ambient: ambient)
        // Rise quickly with the voice and fall back gently, as Wispr Flow's own bars do.
        level += (heard - level) * (heard > level ? 0.55 : 0.16)
        if level < 0.005 { level = 0 }
    }

    private func follow() {
        var targets = Meter.recordingInputs(flowOnly: true)
        if targets.isEmpty {
            targets = Meter.recordingInputs()
            if let usual = Meter.defaultInput(), !targets.contains(usual) { targets.append(usual) }
        }
        targets = Array(targets.prefix(4))
        for id in open.keys where !targets.contains(id) { close(id) }
        let now = Date()
        for id in targets where open[id] == nil && (failed[id] ?? .distantPast) < now.addingTimeInterval(-1) {
            if !listen(id) { failed[id] = now }
        }
    }

    private func listen(_ id: AudioDeviceID) -> Bool {
        guard let uid = Meter.uid(id), let microphone = AVCaptureDevice(uniqueID: uid),
              let input = try? AVCaptureDeviceInput(device: microphone) else { return false }
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { return false }
        session.addInput(input)
        session.addOutput(output)
        // Levels are only measured while something takes the samples.
        output.setSampleBufferDelegate(self, queue: queue)
        open[id] = (session, output)
        queue.async { session.startRunning() }
        return true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {}

    private func close(_ id: AudioDeviceID) {
        guard let entry = open.removeValue(forKey: id) else { return }
        queue.async { entry.session.stopRunning() }
    }

    func stop() {
        wanted = false
        ticker?.invalidate()
        ticker = nil
        for id in Array(open.keys) { close(id) }
        failed.removeAll()
        count = 0
        level = 0
        ambient = -50
    }
    deinit {
        ticker?.invalidate()
        for entry in open.values { queue.async { entry.session.stopRunning() } }
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultInput() -> AudioDeviceID? {
        var property = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let ok = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &id) == noErr
        return ok && id != 0 ? id : nil
    }

    // The name AVFoundation knows the device by.
    static func uid(_ id: AudioDeviceID) -> String? {
        var property = address(kAudioDevicePropertyDeviceUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    // Input devices that some other app is recording from right now. Asked per app, because a
    // device that is only playing sound also counts as running.
    static func recordingInputs(flowOnly: Bool = false) -> [AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var all = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &all, 0, nil, &size) == noErr else { return [] }
        var apps = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &all, 0, nil, &size, &apps) == noErr else { return [] }
        var found = [AudioDeviceID]()
        for app in apps {
            var running = address(kAudioProcessPropertyIsRunningInput)
            var on: UInt32 = 0
            var length = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(app, &running, 0, nil, &length, &on) == noErr, on != 0 else { continue }
            var bundle = address(kAudioProcessPropertyBundleID)
            var value: Unmanaged<CFString>?
            var width = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let name = AudioObjectGetPropertyData(app, &bundle, 0, nil, &width, &value) == noErr
                ? (value?.takeRetainedValue() as String?) ?? "" : ""
            if name == Bundle.main.bundleIdentifier { continue }
            if flowOnly, !name.hasPrefix("com.electron.wispr-flow") { continue }
            var devices = address(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput)
            var bytes: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(app, &devices, 0, nil, &bytes) == noErr, bytes > 0 else { continue }
            var ids = [AudioDeviceID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioDeviceID>.size)
            guard AudioObjectGetPropertyData(app, &devices, 0, nil, &bytes, &ids) == noErr else { continue }
            for id in ids where id != 0 && !found.contains(id) { found.append(id) }
        }
        return found
    }

    // Silence starts a little above the room's noise, wherever between -62 and -40 dB that is,
    // and loud speech (about -14 dB) reads as 1.
    static func scale(decibels: Float, ambient: Float) -> CGFloat {
        let floor = min(-40, max(-62, ambient + 5))
        return CGFloat(min(1, max(0, (decibels - floor) / (-14 - floor))))
    }
}

// The microphone level in the capture bar, drawn the way Wispr Flow draws its own: every bar
// grows with the voice, the middle ones most, and a slow ripple keeps them alive in silence.
struct Levels: View {
    @StateObject private var meter = Meter()
    private static let gains: [CGFloat] = [0.8, 1, 1.2, 1, 0.8]
    private static let delays: [Double] = [0.2, 0.3, 0.4, -0.5, -0.4]
    // One second of ripple: how much taller a bar is at each moment.
    private static let ripple: [(at: Double, by: CGFloat)] = [(0, 1), (0.2, 1.2), (0.4, 1.5), (0.8, 1.1), (0.9, 1.3), (1, 1)]

    static func ripple(_ time: Double) -> CGFloat {
        let phase = time - time.rounded(.down)
        for (from, to) in zip(ripple, ripple.dropFirst()) where phase <= to.at {
            let part = (phase - from.at) / (to.at - from.at)
            let eased = part * part * (3 - 2 * part)
            return from.by + (to.by - from.by) * CGFloat(eased)
        }
        return 1
    }

    var body: some View {
        TimelineView(.animation) { moment in
            let time = moment.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.2) {
                ForEach(0..<5, id: \.self) { i in
                    let grown = 3 * (1 + 4.2 * meter.level * Self.gains[i]) * Self.ripple(time - Self.delays[i])
                    Capsule().frame(width: 2.4, height: min(18, grown))
                }
            }
        }
        .frame(width: 21, height: 18)
        .accessibilityHidden(true)
        .onAppear { meter.start() }
        .onDisappear { meter.stop() }
    }
}

struct CaptureView: View {
    @ObservedObject var ui: Surface
    var body: some View {
        VStack(spacing: 9) {
            if !ui.error.isEmpty {
                Text(ui.error)
                    .font(.system(size: 14)).lineLimit(2).truncationMode(.head)
                    .multilineTextAlignment(.center).lineSpacing(1.5)
                    .padding(.horizontal, 15).padding(.vertical, 9)
                    .fixedSize(horizontal: false, vertical: true)
                    .paper(18).frame(maxWidth: 398)
            }
            HStack(spacing: ui.sent || ui.mode == .idle ? 9 : 12) {
                if ui.sent {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 17))
                    Text("Sent").font(.system(size: 14, weight: .medium)).lineLimit(1)
                } else if ui.mode == .idle {
                    Image(systemName: ui.error.isEmpty ? "circle.fill" : "exclamationmark.circle")
                        .font(.system(size: ui.error.isEmpty ? 10 : 15))
                    Text(ui.status).font(.system(size: 14, weight: .medium))
                } else {
                    RoundButton(symbol: "xmark", help: "Cancel (Esc or X)", action: ui.cancel)
                    HStack(spacing: 7) {
                        if ui.waiting {
                            ProgressView().controlSize(.small)
                        } else {
                            Levels()
                        }
                        Text(ui.status).lineLimit(1).font(.system(size: 13, weight: .medium))
                    }.frame(minWidth: ui.waiting ? nil : 99)
                    if !ui.waiting {
                        Button(action: ui.attach) {
                            HStack(spacing: 4) {
                                Image(systemName: ui.shot == .attached ? "checkmark.rectangle" : "viewfinder")
                                    .font(.system(size: 14, weight: .medium))
                                Text(ui.shot == .capturing ? "…" : "S")
                                    .font(.system(size: 11, weight: .medium))
                            }.padding(.horizontal, 8).frame(height: 27)
                                .foregroundStyle(ui.shot == .attached ? Color.primary : Color.secondary)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain).help(ui.shot == .attached ? "Remove screen (S)" : "Attach this screen (S)")
                        .accessibilityLabel(ui.shot == .attached ? "Remove screen" : "Attach this screen")
                        RoundButton(symbol: "arrow.up", help: "Stop and send (Shift or Return)", solid: true, action: ui.submit)
                    }
                }
            }
            .padding(.horizontal, ui.sent || ui.mode == .idle ? 17 : 7)
            // With no send button, the status text needs the room a label gets at the pill's end.
            .padding(.trailing, ui.waiting && !ui.sent && ui.mode != .idle ? 9 : 0)
            .frame(height: ui.sent || ui.mode == .idle ? 40 : 46).paper()
            .animation(.easeOut(duration: 0.12), value: ui.sent)
        }.padding(.bottom, 23).frame(width: 450, height: 158, alignment: .bottom)
    }
}

struct Inbox: View {
    @ObservedObject var ui: Surface
    private var tasks: Bool { ui.mode == .tasks }
    private var rows: [Message] { tasks ? Message.questions(ui.history, dismissed: ui.dismissed) : ui.history }
    var body: some View {
        if #available(macOS 15.0, *) {
            panel.writingToolsBehavior(.disabled)
        } else {
            panel
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Circle().fill(.primary).frame(width: 11, height: 11)
                Text(tasks ? "Input needed" : ui.name).font(.system(size: 16, weight: .semibold))
                if ui.loading { ProgressView().controlSize(.mini) }
                Spacer()
                Menu {
                    Button("Quit Dot Helper") { NSApplication.shared.terminate(nil) }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 28, height: 30).contentShape(Rectangle())
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Dot Helper options")
                RoundButton(symbol: tasks ? "bubble.left" : "checklist",
                            help: tasks ? "Messages" : "Action items") { ui.change(tasks ? .messages : .tasks) }
                RoundButton(symbol: "xmark", help: "Close (Esc)", action: ui.cancel)
            }.padding(.horizontal, 16).frame(height: 59)
            Divider().opacity(0.5)
            if rows.isEmpty {
                VStack(spacing: 9) {
                    Image(systemName: tasks ? "checkmark.circle" : "bubble.left")
                        .font(.system(size: 23, weight: .light))
                    Text(ui.loading ? "Checking…" : (tasks ? "You’re all caught up" : "Send a message"))
                        .font(.system(size: 14, weight: .medium))
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(rows) { msg in
                                HStack(alignment: .top) {
                                    if msg.mine { Spacer(minLength: 24) }
                                    VStack(alignment: .leading, spacing: 6) {
                                        if msg.picture { Label("Image", systemImage: "photo").foregroundStyle(.secondary) }
                                        if !msg.display.isEmpty {
                                            MessageText(source: msg.shown).equatable()
                                        }
                                        if !msg.links.isEmpty || !msg.options.isEmpty {
                                            ActionRows(links: msg.links, options: msg.options, open: ui.open) {
                                                ui.answer(msg.id, $0)
                                            }
                                        }
                                        if tasks {
                                            HStack(spacing: 15) {
                                                Button("Reply") { ui.selected = msg; ui.editor?.focus() }
                                                Button("Dismiss") { ui.hide(msg.id) }.foregroundStyle(.secondary)
                                            }.buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                                        }
                                    }
                                    .padding(.horizontal, msg.mine ? 13 : 0).padding(.vertical, msg.mine ? 9 : 0)
                                    .background(Color.primary.opacity(msg.mine ? 0.052 : 0), in: RoundedRectangle(cornerRadius: 18))
                                    if !msg.mine { Spacer(minLength: 5) }
                                }.id(msg.id)
                            }
                        }.font(.system(size: 14)).padding(18)
                    }
                    .onAppear { proxy.scrollTo(rows.last?.id, anchor: .bottom) }
                    .onChange(of: rows.last?.id) { _, id in if !tasks { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
            if !ui.error.isEmpty { Text(ui.error).font(.caption).foregroundStyle(.secondary).padding(7) }
            if ui.sent { Label("Sent", systemImage: "checkmark").font(.caption).padding(5) }
            if let selected = ui.selected {
                HStack {
                    Image(systemName: "arrowshape.turn.up.left")
                    Text(verbatim: ChatMarkdown(selected.shown).preview).lineLimit(1)
                    Spacer()
                    Button { ui.selected = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.bottom, 6)
            }
            HStack(spacing: 8) {
                DraftEditor(ui: ui)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .leading) {
                        if ui.draft.isEmpty {
                            Text("Message \(ui.name)").font(.system(size: 14)).foregroundStyle(.tertiary)
                                .lineLimit(1).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                if ui.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    RoundButton(symbol: "waveform", help: "Voice note", solid: true, action: ui.speak)
                } else {
                    RoundButton(symbol: "arrow.up", help: "Send", solid: true, action: ui.submit).disabled(ui.waiting)
                }
            }.padding(.leading, 15).padding(.trailing, 7).padding(.vertical, 7)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 23))
                .padding(12)
        }
        .frame(width: 360, height: 420).paper(25).padding(24)
        .onAppear { ui.editor?.focus() }
    }
}
