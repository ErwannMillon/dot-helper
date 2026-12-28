import SwiftUI
import AppKit
// Renders the capture bar in each of its states, and the shortcuts, to dist/preview.png.
@main struct Preview {
    @MainActor static func main() throws {
        func bar(_ change: (Surface) -> Void) -> some View {
            let ui = Surface()
            ui.mode = .note
            ui.status = "Listening"
            change(ui)
            return CaptureView(ui: ui).frame(height: 110, alignment: .bottom).clipped()
        }
        let states = VStack(spacing: 0) {
            bar { _ in }
            bar { $0.shot = .attached }
            bar { $0.status = "Click ↑ to finish" }
            bar { $0.waiting = true; $0.status = "Transcribing" }
            bar { $0.waiting = true; $0.status = "Sending" }
            bar { $0.sent = true }
            bar { $0.mode = .idle; $0.status = "Press Esc to stop Wispr Flow" }
            bar { $0.mode = .idle; $0.status = "Not sent"; $0.error = "Open Wispr Flow and try again." }
        }
        let card = HStack(spacing: 0) {
            states
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Radial(ui: Surface(), choose: { _ in }, show: false)
                    Radial(ui: { let ui = Surface(); ui.working = true; return ui }(), choose: { _ in }, show: false)
                }
                CardView(ui: {
                    let ui = Surface()
                    ui.card = Card(id: "1", input: true, text: "Which time works for dinner?", options: ["7:00 pm", "8:30 pm", "Another day"])
                    ui.pressed = 2
                    return ui
                }()).frame(width: 330, height: 220)
            }
        }.padding(.horizontal, 14).padding(.bottom, 20).background(Color(white: 0.94))
        let renderer = ImageRenderer(content: card.environment(\.colorScheme, .light))
        renderer.scale = 2
        guard let cg = renderer.cgImage else { exit(1) }
        try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "dist/preview.png"))
    }
}
