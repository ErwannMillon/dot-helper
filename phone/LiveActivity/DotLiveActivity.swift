// LIVE ACTIVITY EXTENSION target only. Nothing here may bring an app forward, except, once Dot
// has answered: the `Link` around a response that carries a link from Dot (ResponseText), the
// "follow up in Dot" glyph beside the xmark, and the island's widgetURL (a tap on the island
// opens Dot Phone whatever we do; the URL tells it to go on to Dot). The app turns each into
// opening the real destination.
// Only system-driven motion is used (timer text, content transitions); no repeating animation.
//
// Every button is built with the noteID of the card it is drawn on (context.attributes.noteID).
//
// LAYOUT RULES (the expanded island is at most 160 pt tall; see the budget at DotMetrics):
// - No `.center` expanded region: it sits below the camera and costs a whole row.
// - One status row beside the camera: glyph + one short word leading, ONE item trailing
//   (the timer, or a plain xmark). Once Dot has answered (answer, done) the leading side is
//   empty: the card shows Dot's response and nothing else.
// - Bottom region: the response and at most two rows of fixed-height capsule buttons. A link
//   from Dot is underlined with an arrow, and the whole text is the link.
// - Every Text has a line limit and a pinned font size (`.system(size:)` does not follow
//   Dynamic Type), so no text can make the card taller than the budget.
// - Compact leading, compact trailing and minimal always draw something small in a hard
//   fixed frame; never empty, never a view that takes the width it is offered.
// - Colours: none. White for what is live or needs me, white at reduced opacity for the rest;
//   states are told apart by the glyph's shape (microphone, question mark, tick, warning).
import ActivityKit
import AppIntents
import SwiftUI
import UIKit
import WidgetKit

typealias DotState = DotNoteAttributes.ContentState

@main
struct DotPhoneWidgets: WidgetBundle {
    var body: some Widget {
        DotNoteLiveActivity()
        DotNoteControl()
    }
}

/// A control for the Action Button (Settings → Action Button → Controls → Dot Note), Control
/// Center and the Lock Screen: starts a note, or stops the one in progress, with no Shortcut in
/// between. A plain button, not a toggle: a toggle would have to be told the recording state
/// and reloaded on every change, and the island already shows that state.
struct DotNoteControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "dot-phone.note") {
            ControlWidgetButton(action: ToggleDotNoteControlIntent()) {
                Label("Dot Note", systemImage: "mic.fill")
            }
        }
        .displayName("Dot Note")
        .description("Starts a voice note for Dot, or stops and sends the one in progress.")
    }
}

struct DotNoteLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DotNoteAttributes.self) { context in
            // Lock Screen, and the banner on phones without an island. Keep under 160 pt.
            let look = DotLook(context)
            LockScreenCard(look: look)
                .activityBackgroundTint(DotLook.lockTint)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let look = DotLook(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    if look.bare {
                        // Never an empty region: a clear point keeps the band beside the camera.
                        Color.clear.frame(width: 1, height: 20)
                    } else {
                        StatusLabel(look: look, wordSize: 14, wordColor: DotLook.quiet)
                            .frame(height: 24)
                            .background { if look.inert { TapSwallower(noteID: look.noteID) } }
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if look.showsTimer {
                        StatusAccessory(look: look, timerSize: 18, timerWidth: 58)
                            .frame(height: 24)
                            .background { if look.inert { TapSwallower(noteID: look.noteID) } }
                    } else if look.dismissable, !look.bare {
                        // Stalled or failed: nothing else on the card lets it go.
                        StatusAccessory(look: look, timerSize: 18, timerWidth: 58, dismiss: true)
                            .frame(height: 24)
                    } else {
                        Color.clear.frame(width: 1, height: 20)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    // Once Dot has answered, everything is in this region: the response alone,
                    // or with the follow-up glyph on its first line when its text is a link.
                    DotCardBody(look: look,
                                accessory: look.bare ? StatusAccessory(look: look, timerSize: 18, timerWidth: 58,
                                                                       small: look.tight, dismiss: true) : nil,
                                minHeight: look.bodyMinHeight)
                        .padding(.top, look.bodyTopGap)
                        .padding(.bottom, look.bodyBottomExtra)
                        .background { if look.inert { TapSwallower(noteID: look.noteID) } }
                }
            } compactLeading: {
                CompactLeading(look: look)
            } compactTrailing: {
                CompactTrailing(look: look)
            } minimal: {
                PhaseGlyph(look: look, size: 14).fixedSize()
            }
            // One address for the whole island, small or expanded: a tap outside a button goes
            // to Dot. A button, and a response that is a link, take their own taps.
            .widgetURL(look.dotURL)
            // Keeps the content inside the island's concentric shape: the bottom corners curve
            // in, so full-width button rows need a real inset from the sides and the bottom.
            .contentMargins(.horizontal, DotMetrics.islandSideMargin, for: .expanded)
            .contentMargins(.bottom, DotMetrics.islandBottomMargin, for: .expanded)
            .keylineTint(look.keyline)
        }
    }
}

extension DotLook {
    init(_ context: ActivityViewContext<DotNoteAttributes>) {
        // A card can be taken over by a later note: the state says which note it shows now.
        let current = context.state.noteID
        self.init(state: context.state, noteID: current.isEmpty ? context.attributes.noteID : current, stale: context.isStale)
    }
}

#if DEBUG
// Worst cases, for Xcode's canvas. A stale card (Interrupted, Stalled) cannot be previewed:
// previews take content states only, and staleness comes from the activity's stale date.
enum DotPreview {
    static let attributes = DotNoteAttributes(noteID: "preview")
    static let headline70 = "Should I move the dinner with Charlie to Thursday or keep it on Friday?"
    static let longOptions = ["Move it to Thursday", "Keep Friday 8 pm", "Ask Charlie first",
                              "Cancel the dinner", "Remind me tomorrow"]

    static func answer(_ count: Int, headline: String = headline70) -> DotState {
        var state = DotState(phase: .answer, phaseStart: .now)
        state.screenshot = true
        state.headline = headline
        state.options = Array(longOptions.prefix(count))
        return state
    }

    static var twoShort: DotState {
        var state = answer(2, headline: "Send it at 7 pm or 8 pm?")
        state.options = ["7 pm", "8 pm"]
        return state
    }

    static var recording: DotState {
        var state = DotState(phase: .recording, phaseStart: .now)
        state.screenshot = true
        return state
    }

    static var linkedTwoRows: DotState {
        var state = answer(5, headline: "Which table at Luigi’s?")
        state.linkLabel = "Luigi’s"
        state.linkURL = "https://example.com/reservation"
        return state
    }

    static var linkedOneRow: DotState {
        var state = answer(2, headline: "Send the reservation to Charlie at 7 pm or 8 pm?")
        state.options = ["7 pm", "8 pm"]
        state.linkLabel = "reservation"
        state.linkURL = "https://example.com/reservation"
        return state
    }

    static var linkedDone: DotState {
        var state = DotState(phase: .done, phaseStart: .now)
        state.note = "Here’s an example link."
        state.linkLabel = "example link"
        state.linkURL = "https://example.com"
        return state
    }

    /// A bare address: its host is added after the sentence.
    static var linkedBare: DotState {
        var state = DotState(phase: .done, phaseStart: .now)
        state.note = "Booked for Friday at 8 pm."
        state.detail = "Table for four on the terrace; they hold it for fifteen minutes."
        state.real = true
        state.linkLabel = "example.com"
        state.linkURL = "https://example.com/r/1"
        return state
    }

    static var working: DotState {
        var state = DotState(phase: .working, phaseStart: .now)
        state.transcript = "Is the dinner with Charlie still on Friday, and can we move it?"
        state.beat = 3
        state.keepAlive = "Kept alive by silent audio"
        return state
    }

    static var workingDebug: DotState {
        var state = working
        state.debug = true
        return state
    }

    static var done: DotState {
        var state = DotState(phase: .done, phaseStart: .now)
        state.headline = headline70
        state.note = "Sent: Move it to Thursday"
        return state
    }

    static var failed: DotState {
        var state = DotState(phase: .failed, phaseStart: .now)
        state.note = "The microphone could not start: another app is holding the audio session right now."
        return state
    }

    static var failedRetry: DotState {
        var state = failed
        state.note = "Delivery uncertain. Check Dot before retrying."
        state.retry = true
        return state
    }
}

#Preview("Expanded", as: .dynamicIsland(.expanded), using: DotPreview.attributes) {
    DotNoteLiveActivity()
} contentStates: {
    DotPreview.answer(5)
    DotPreview.linkedTwoRows
    DotPreview.linkedOneRow
    DotPreview.linkedDone
    DotPreview.linkedBare
    DotPreview.answer(4)
    DotPreview.answer(3)
    DotPreview.answer(2)
    DotPreview.twoShort
    DotPreview.recording
    DotPreview.working
    DotPreview.workingDebug
    DotPreview.done
    DotPreview.failed
    DotPreview.failedRetry
}

#Preview("Compact", as: .dynamicIsland(.compact), using: DotPreview.attributes) {
    DotNoteLiveActivity()
} contentStates: {
    DotPreview.recording
    DotPreview.working
    DotPreview.answer(5)
    DotPreview.done
    DotPreview.failed
}

#Preview("Minimal", as: .dynamicIsland(.minimal), using: DotPreview.attributes) {
    DotNoteLiveActivity()
} contentStates: {
    DotPreview.recording
    DotPreview.working
    DotPreview.answer(5)
    DotPreview.done
    DotPreview.failed
}

#Preview("Lock Screen", as: .content, using: DotPreview.attributes) {
    DotNoteLiveActivity()
} contentStates: {
    DotPreview.answer(5)
    DotPreview.linkedTwoRows
    DotPreview.linkedOneRow
    DotPreview.linkedDone
    DotPreview.twoShort
    DotPreview.recording
    DotPreview.working
    DotPreview.done
    DotPreview.failedRetry
}
#endif

// MARK: - Views (nothing below this line touches the ActivityKit context)

/// Sizes and rhythm of the cards. The aim is air, like the system's own island cards, inside
/// the 160 pt a Live Activity may take: 24 pt from the sides, 22 pt (or more) above the bottom
/// edge, 8 to 18 pt between rows, and no negative gaps.
// Measured on an iPhone 16 Pro (iOS 27): the band beside the camera is about 46 pt when the
// leading and trailing regions hold a 20 to 24 pt row, and the bottom region starts right under
// it. The system clips expanded content with a tighter shape than the island's outline, so
// text 18 pt in and 17 pt up from the bottom-left corner was cut.
//
// Heights on the island (band 46, bottom 22):
// recording: 46 + 18 + 44 + 4 + 22 = 134 pt;
// a one-line answer: 46 + 52 (minimum, answer centred in it) + 22 = 120 pt;
// two lines at 17 pt + two lines of detail: 46 + 43 + 7 + 36 + 22 = 154 pt;
// one button row under a two-line question (15 pt): 46 + 43 + 8 + 38 + 22 = 157 pt;
// two button rows, the one case that steps down (15 pt question on one line, 28 pt buttons,
// small glyphs): 46 + 24 + 5 + 60 + 22 = 157 pt;
// sending and working: 46 + 8 + 34 (minimum) + 22 = 110 pt.
enum DotMetrics {
    static let islandSideMargin: CGFloat = 24
    static let islandBottomMargin: CGFloat = 22
    /// The narrowest width the bottom region is assumed to have (iPhone 16 Pro: about 371 pt of
    /// island minus the two side margins = 335). Row choices are made against this, not measured
    /// on screen, so the headline's line limit always agrees with the number of button rows.
    static let assumedBodyWidth: CGFloat = 312
    static let choiceFontSize: CGFloat = 13
    static let choiceFontSizeOneRow: CGFloat = 16
    static let choiceSidePadding: CGFloat = 10
    static let choiceColumnGap: CGFloat = 8
    static let choiceRowGap: CGFloat = 4
    static let choiceHeightTwoRows: CGFloat = 28
    static let choiceHeightOneRow: CGFloat = 38
    /// Cancel and Send, at the size of a real control.
    static let actionHeight: CGFloat = 44
    static let actionGap: CGFloat = 10
    /// Check reply and Retry, under a line or two of text.
    static let buttonHeightOneRow: CGFloat = 36
    /// Dot's response, semibold: 20 pt on one line; else 17 pt on two lines; 15 pt when buttons
    /// follow and it does not fit one line at 20 pt, and always with two button rows.
    static let responseFontSizeOneLine: CGFloat = 20
    static let responseFontSizeTwoLines: CGFloat = 17
    static let responseFontSize: CGFloat = 15
    static let responseLineSpacing: CGFloat = 2
    static let detailFontSize: CGFloat = 15
    static let maxChoices = 5
}

/// Everything the views need about one card: its content, which note it belongs to, and
/// whether the app stopped renewing it (the stale date passed).
struct DotLook {
    let state: DotState
    let noteID: String
    let stale: Bool

    /// The app stopped sending heartbeats while we were still waiting for Dot.
    var lostContact: Bool { stale && (state.phase == .sending || state.phase == .working) }
    /// The app stopped confirming a recording: its process probably died.
    var interrupted: Bool { stale && state.phase == .recording }
    var trouble: Bool { lostContact || interrupted }
    /// Dot has answered: the expanded card and the Lock Screen show the response alone, with no
    /// status word or glyph.
    var bare: Bool { state.phase == .answer || state.phase == .done }
    /// A real Dot has answered: the card offers to follow up in the ChatGPT app.
    var followUp: Bool { bare && state.real }
    /// The response is a link, so a tap on it opens that link: the glyph is then the way to Dot.
    var chatGlyph: Bool { followUp && !state.linkURL.isEmpty }
    /// A response, a failure or a stalled wait is showing: the expanded island offers a small
    /// xmark to remove the card.
    var dismissable: Bool { bare || state.phase == .failed || lostContact }
    /// The expanded recording card: a tap that misses Cancel or Send must do nothing. Also any
    /// card with no Dot to go to. A button that only logs sits behind such a card (unproven:
    /// iOS decides what a tap on a Live Activity does).
    var inert: Bool { state.phase == .recording || dotURL == nil }
    /// A tap on the card outside its buttons, small island, expanded island or Lock Screen,
    /// opens Dot Phone whatever we do, and this tells it to go straight on to Dot, in every
    /// phase. While recording it is not yet decided whether the note goes to the real Dot, so
    /// the address is always there; after that only for a real-Dot note.
    var dotURL: URL? {
        state.real || state.phase == .recording ? URL(string: "dotphone://dot?note=\(noteID)") : nil
    }
    /// Two rows of choices: the one card that has to step its sizes down to fit 160 pt.
    var tight: Bool { state.phase == .answer && ChoiceLayout.rows(state.options).count > 1 }
    /// Air between the band beside the camera and the body. An answer needs none: it is centred
    /// in its own minimum height.
    var bodyTopGap: CGFloat {
        if bare { return 0 }
        if trouble || state.phase == .failed { return 4 }
        return state.phase == .recording ? 18 : 8
    }
    var bodyBottomExtra: CGFloat { state.phase == .recording ? 4 : 0 }
    /// On the island a short card still gets a real height: about 120 pt for a three-word
    /// answer, about 110 pt while sending or working.
    var bodyMinHeight: CGFloat {
        switch state.phase {
        case .answer, .done: return state.options.isEmpty ? 52 : 0
        case .sending, .working: return 34
        case .recording, .failed: return 0
        }
    }

    static let quiet = Color.white.opacity(0.6)
    /// Quiet text on the Lock Screen's material, where the wallpaper shows through.
    static let quietOnMaterial = Color.white.opacity(0.7)
    /// A light dark tint over the system's Live Activity material: the card stays translucent
    /// like the system cards beside it, and white text stays readable on a bright wallpaper.
    static let lockTint = Color.black.opacity(0.3)

    var glyph: String {
        if interrupted { return "mic.slash.fill" }
        if lostContact { return "exclamationmark.arrow.circlepath" }
        switch state.phase {
        case .recording: return "mic.fill"
        case .sending: return "arrow.up"
        case .working: return "ellipsis"
        case .answer: return "questionmark"
        case .done: return "checkmark"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    /// White = the microphone is live, Dot wants you, or something went wrong (the glyph's shape
    /// says which); quiet white for the rest.
    var accent: Color {
        if trouble { return .white }
        switch state.phase {
        case .recording, .answer: return .white
        case .failed: return .white
        case .sending, .working, .done: return Self.quiet
        }
    }

    /// One short word; anything longer would not fit beside the camera.
    var word: String {
        if interrupted { return "Interrupted" }
        if lostContact { return "Stalled" }
        switch state.phase {
        case .recording: return "Listening"
        case .sending: return "Sending"
        case .working: return "Working"
        case .answer: return "Dot"
        case .done: return "Done"
        case .failed: return "Failed"
        }
    }

    /// No colour anywhere: the cards are white on black, and no keyline is drawn.
    var keyline: Color? { nil }

    /// A running clock is only shown while recording, and only on a fresh card: next to
    /// "Interrupted" it would be a lie. Waiting for Dot shows no clock.
    var showsTimer: Bool {
        !trouble && state.phase == .recording
    }
}

/// The phase symbol in a fixed square, so the status row never changes size between phases.
struct PhaseGlyph: View {
    let look: DotLook
    var size: CGFloat = 15

    var body: some View {
        Image(systemName: look.glyph)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(look.accent)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: size + 5, height: size + 5)
    }
}

/// Glyph + one word (while recording: the microphone alone). Expanded leading region, and the
/// Lock Screen header.
struct StatusLabel: View {
    let look: DotLook
    let wordSize: CGFloat
    let wordColor: Color

    var body: some View {
        HStack(spacing: 6) {
            PhaseGlyph(look: look, size: look.state.phase == .recording ? 20 : 15)
            // An interrupted recording shows its glyph alone: the word would run under the camera.
            if look.state.phase != .recording {
                Text(look.word)
                    .font(.system(size: wordSize, weight: .semibold))
                    .foregroundStyle(look.trouble ? Color.white : wordColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .truncationMode(.tail)
                    .contentTransition(.opacity)
            } else if look.state.screenshot {
                // Recording says nothing but the microphone, and this once a screenshot is in.
                Image(systemName: "photo")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DotLook.quiet)
                    .accessibilityLabel("Screenshot attached")
            }
        }
    }
}

/// The ONE trailing item of the status row: the timer while a phase is live, a plain xmark once
/// there is something to dismiss. An interrupted recording has neither (its body has Cancel).
struct StatusAccessory: View {
    let look: DotLook
    let timerSize: CGFloat
    let timerWidth: CGFloat
    var quiet = DotLook.quiet
    /// Two rows of choices leave no room for the full-size glyphs.
    var small = false
    /// The expanded island only: a small xmark in a circle that removes the card. The Lock
    /// Screen has its own swipe.
    var dismiss = false

    var body: some View {
        if look.showsTimer {
            PhaseTimer(look: look, size: timerSize, width: timerWidth)
                .frame(height: 24)
        } else {
            // Circles of one size, 8 pt apart, each in a hit area of at least 32 x 32 (28 x 24
            // with two rows of choices); the last one ends flush with the card's edge. Both are
            // controls of their own, so they take their taps ahead of the card's tap to Dot.
            HStack(spacing: 0) {
                if look.chatGlyph, let url = URL(string: "dotphone://dot?note=\(look.noteID)&from=button") {
                    Link(destination: url) { circle("bubble.left.and.text.bubble.right") }
                        .accessibilityLabel("Follow up in Dot")
                }
                if dismiss {
                    Button(intent: DismissDotIntent(noteID: look.noteID)) { circle("xmark") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss")
                }
            }
        }
    }

    private func circle(_ symbol: String) -> some View {
        let side: CGFloat = small ? 20 : 24
        return Image(systemName: symbol)
            .font(.system(size: symbol == "xmark" ? (small ? 9 : 10.5) : (small ? 9 : 10), weight: .bold))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(Color.white.opacity(0.16), in: Circle())
            .frame(width: small ? 28 : 32, height: small ? 24 : 32, alignment: .trailing)
            .contentShape(Rectangle())
    }
}

/// Counts up from the start of the phase on the system clock; needs no update from the app.
/// Timer text takes all the width it is offered, so it lives in a fixed-width frame sized for
/// "00:00"; past 99:59 it shrinks a little instead of pushing anything.
struct PhaseTimer: View {
    let look: DotLook
    let size: CGFloat
    let width: CGFloat

    var body: some View {
        Text(timerInterval: look.state.phaseStart...look.state.phaseStart.addingTimeInterval(8 * 3600),
             countsDown: false, showsHours: false)
            .font(.system(size: size, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .multilineTextAlignment(.trailing)
            .foregroundStyle(look.state.phase == .recording ? Color.white : DotLook.quiet)
            .frame(width: width, alignment: .trailing)
    }
}

// MARK: Compact

/// Beside the sensor housing. While a note is live: the phase glyph, and a small photo beside
/// the microphone once a screenshot is attached. Once Dot has answered (or the note failed)
/// this side is a tiny clear view: the tick, question mark or exclamation mark on the other
/// side says it all. Every branch has a hard fixed frame.
struct CompactLeading: View {
    let look: DotLook

    var body: some View {
        switch look.state.phase {
        case .answer, .done, .failed:
            // A real, tiny view rather than EmptyView, which makes the pill render too wide.
            Color.clear
                .frame(width: 4, height: 19)
                .fixedSize()
                .accessibilityHidden(true)
        case .recording, .sending, .working:
            let badge = look.state.phase == .recording && look.state.screenshot && !look.trouble
            HStack(spacing: 2) {
                PhaseGlyph(look: look, size: 14)
                if badge {
                    Image(systemName: "photo")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DotLook.quiet)
                }
            }
            .frame(width: badge ? 34 : 19, height: 19, alignment: .leading)
            .fixedSize()
        }
    }
}

struct CompactTrailing: View {
    let look: DotLook

    var body: some View {
        if #available(iOS 27.0, *) {
            WidthAwareCompactTrailing(look: look)
        } else {
            CompactTrailingContent(look: look)
        }
    }
}

/// iOS 27 can show the island in a narrow form (landscape). An empty trailing view is reported
/// to make the island too wide there, so a 5 pt dot stands in for the content.
@available(iOS 27.0, *)
struct WidthAwareCompactTrailing: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    let look: DotLook

    var body: some View {
        if limited {
            Circle().fill(look.accent).frame(width: 5, height: 5).fixedSize().accessibilityHidden(true)
        } else {
            CompactTrailingContent(look: look)
        }
    }
}

/// The live state or the outcome, each in a hard fixed frame: the timer while recording, a
/// small dot while Dot works, then ONE symbol slot that morphs between tick, question mark and
/// exclamation mark.
struct CompactTrailingContent: View {
    let look: DotLook

    /// The outcome symbol and its colour; nil while there is no outcome yet.
    private var outcome: (symbol: String, color: Color)? {
        if look.trouble { return ("exclamationmark", .white) }
        switch look.state.phase {
        case .answer: return ("questionmark", .white)
        case .done: return ("checkmark", DotLook.quiet)
        case .failed: return ("exclamationmark", .white)
        case .recording, .sending, .working: return nil
        }
    }

    var body: some View {
        if let outcome {
            Image(systemName: outcome.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(outcome.color)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 19, height: 19)
                .fixedSize()
        } else if look.showsTimer, !look.state.plainCompact {
            PhaseTimer(look: look, size: 12, width: 38)
                .frame(width: 38, height: 19)
                .fixedSize()
        } else {
            // Recording with the "no timer" experiment, or waiting for Dot: a quiet dot.
            Circle()
                .fill(look.state.phase == .recording ? Color.white : DotLook.quiet)
                .frame(width: 5, height: 5)
                .frame(width: 19, height: 19)
                .fixedSize()
                .accessibilityHidden(true)
        }
    }
}

// MARK: Lock Screen

/// Lock Screen, and the banner on phones without an island. Worst case (failed with Retry):
/// padding 28 + header 24 + 8 + two lines 36 + 6 + 36 = 138 pt of the 160 allowed. Once Dot has
/// answered there is no header: the response starts at the top with the follow-up glyph and the
/// xmark on its first line (two button rows: 28 + 24 + 6 + 61 = 119 pt; two lines of answer
/// and three of detail: 28 + 38 + 4 + 50 = 120 pt). On the Always-On display the text is dimmed
/// and the buttons are outlines.
struct LockScreenCard: View {
    @Environment(\.isLuminanceReduced) private var dimmed
    let look: DotLook
    /// The same inset on every side.
    private let inset: CGFloat = 17
    private let quiet = DotLook.quietOnMaterial

    var body: some View {
        Group {
            if look.bare {
                DotCardBody(look: look, detailLines: 3,
                            accessory: look.chatGlyph ? StatusAccessory(look: look, timerSize: 18, timerWidth: 58,
                                                                        quiet: quiet, small: look.tight) : nil,
                            quiet: quiet)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        StatusLabel(look: look, wordSize: 15, wordColor: .white)
                        Spacer(minLength: 8)
                        StatusAccessory(look: look, timerSize: 18, timerWidth: 58, quiet: quiet)
                    }
                    .frame(height: 24)
                    DotCardBody(look: look, quiet: quiet)
                }
            }
        }
        .opacity(dimmed ? 0.7 : 1)
        .padding(.leading, inset)
        .padding(.trailing, inset)
        .padding(.vertical, inset)
        // A tap on the card's body goes to Dot; without an address, a button that does nothing
        // sits behind the card instead.
        .background { if look.inert { TapSwallower(noteID: look.noteID) } }
        .widgetURL(look.dotURL)
    }
}

// MARK: Body

/// What sits under the status row: Dot's response (or what I said, while Dot works), at most
/// two quiet lines of detail, and one or two button rows.
struct DotCardBody: View {
    let look: DotLook
    /// How many lines of the reply's detail may show under an answer without choices.
    var detailLines = 2
    /// Once Dot has answered: the follow-up glyph and the xmark, on the response's first line.
    var accessory: StatusAccessory?
    var quiet = DotLook.quiet
    /// The island gives a short card a real height and centres the content in it.
    var minHeight: CGFloat = 0
    private var state: DotState { look.state }

    var body: some View {
        VStack(alignment: .leading, spacing: look.tight ? 5 : state.options.isEmpty ? 10 : 8) {
            switch state.phase {
            case .recording:
                if look.interrupted {
                    DetailLine(text: "Recording interrupted · audio so far is kept")
                }
                // Cancel on the left, Send on the right, under the right thumb.
                HStack(spacing: DotMetrics.actionGap) {
                    Button(intent: CancelDotNoteIntent(noteID: look.noteID)) {
                        CapsuleLabel(text: "Cancel", height: DotMetrics.actionHeight, fontSize: 17)
                    }
                    .buttonStyle(.plain)
                    Button(intent: StopDotNoteIntent(noteID: look.noteID)) {
                        CapsuleLabel(text: "Send", systemImage: "arrow.up",
                                     height: DotMetrics.actionHeight, fill: .white, foreground: .black, fontSize: 17)
                    }
                    .buttonStyle(.plain)
                }
            case .sending, .working:
                if look.lostContact {
                    DetailLine(text: state.debug ? "The app stopped updating (update \(state.beat) was the last)"
                                                 : "The app stopped updating this card",
                               color: quiet)
                    Button(intent: CheckDotReplyIntent(noteID: look.noteID)) {
                        CapsuleLabel(text: "Check reply", systemImage: "arrow.clockwise",
                                     height: DotMetrics.buttonHeightOneRow, fill: .white, foreground: .black)
                    }
                    .buttonStyle(.plain)
                } else {
                    if state.transcript.isEmpty {
                        Text(waitingText)
                            .font(.system(size: 16))
                            .foregroundStyle(quiet)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        // What I said (or the choice I tapped), so a clipped first word shows.
                        Text("“\(state.transcript)”")
                            .font(.system(size: 16))
                            .foregroundStyle(quiet)
                            .lineSpacing(DotMetrics.responseLineSpacing)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                        if !state.note.isEmpty, state.phase == .working { DetailLine(text: state.note) }
                    }
                    if state.debug { DebugLine(state: state) }
                }
            case .answer:
                let rows = ChoiceLayout.rows(state.options)
                response(state.headline, lines: rows.count > 1 ? 1 : 2, large: rows.count <= 1, buttons: !rows.isEmpty)
                if rows.isEmpty { detail } else {
                    ChoiceGrid(options: state.options, rows: rows, noteID: look.noteID, answerID: state.answerID)
                }
            case .done:
                if !state.headline.isEmpty, state.headline != state.note {
                    DetailLine(text: state.headline)
                }
                // Never the word "Done": the tick in the island already says it.
                response(state.note, lines: 2, large: true, buttons: false)
                detail
            case .failed:
                Text(state.note.isEmpty ? "Something went wrong" : state.note)
                    .font(.system(size: 15))
                    .foregroundStyle(quiet)
                    .lineLimit(2)
                    .truncationMode(.tail)
                if state.retry {
                    // Runs in the background like every other button: sends the kept note again.
                    Button(intent: CheckDotReplyIntent(noteID: look.noteID)) {
                        CapsuleLabel(text: "Retry", systemImage: "arrow.clockwise",
                                     height: DotMetrics.buttonHeightOneRow, fill: .white, foreground: .black)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: minHeight > 0 ? minHeight : nil, alignment: .leading)
    }

    /// ONE row: Dot's response leading, the glyphs trailing, on the baseline of the response's
    /// first line. A longer response wraps before the glyphs.
    @ViewBuilder private func response(_ text: String, lines: Int, large: Bool, buttons: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if text.isEmpty, state.linkURL.isEmpty {
                Image(systemName: "checkmark")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(quiet)
            } else {
                ResponseText(text: text, linkLabel: state.linkLabel, linkURL: state.linkURL,
                             noteID: look.noteID, lines: lines, large: large,
                             wrappedSize: buttons ? DotMetrics.responseFontSize : DotMetrics.responseFontSizeTwoLines)
            }
            if let accessory {
                Spacer(minLength: 0)
                // Centred on the first line (6 pt above its baseline) and counted as 16 pt tall,
                // less than any line of text, so the circles never make the row taller.
                accessory
                    .frame(height: 16)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 6 }
            }
        }
    }

    /// The first sentence of the reply's details, in quiet type. Only without choices.
    @ViewBuilder private var detail: some View {
        if !state.detail.isEmpty, state.options.isEmpty {
            Text(state.detail)
                .font(.system(size: DotMetrics.detailFontSize))
                .foregroundStyle(quiet)
                .lineSpacing(1)
                .lineLimit(detailLines)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, -3)
        }
    }

    private var waitingText: String {
        if !state.note.isEmpty { return state.note }          // "Transcribing…"
        if state.phase == .sending { return state.screenshot ? "Note and screenshot" : "Voice note" }
        return "Waiting for Dot"
    }
}

/// One secondary line, 13 pt, never more than one line.
struct DetailLine: View {
    let text: String
    var systemImage: String?
    var color: Color = DotLook.quiet

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: 12, weight: .medium))
            }
            Text(text)
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(color)
        .frame(height: 16)
    }
}

/// Dot's response: semibold, 20 pt when it fits on one line (and `large` allows), else 17 or 15 pt.
/// Always white; when Dot offered a link the WHOLE text is underlined with one small arrow after it, and
/// the whole text is the `Link` (inline links cannot be tapped in a widget): the one thing in
/// the response that opens an app. The tap reaches Dot Phone as "dotphone://link?note=<id>",
/// and Dot Phone opens the address it stored. The arrow is its own view after the text, so a
/// cut-off text never loses it. A reply that is only a link shows the link's label.
struct ResponseText: View {
    let text: String
    let linkLabel: String
    let linkURL: String
    let noteID: String
    let lines: Int
    /// A response that fits on one line may be set larger (20 pt), like a system title.
    var large = false
    /// The size when it does not fit one line (or may not be large).
    var wrappedSize = DotMetrics.responseFontSize

    private var linked: Bool { !linkURL.isEmpty }
    private static let rule = Color.white.opacity(0.5)
    private var shown: String { text.isEmpty ? (linkLabel.isEmpty ? "Open link" : linkLabel) : text }

    var body: some View {
        if linked, let url = URL(string: "dotphone://link?note=\(noteID)") {
            Link(destination: url) { sized }
                .accessibilityHint("Opens \(linkLabel)")
        } else {
            sized
        }
    }

    @ViewBuilder private var sized: some View {
        if large {
            ViewThatFits(in: .horizontal) {
                row(size: DotMetrics.responseFontSizeOneLine, lines: 1, wraps: false)
                row(size: wrappedSize, lines: lines, wraps: true)
            }
        } else {
            row(size: wrappedSize, lines: lines, wraps: true)
        }
    }

    /// One line: the arrow is a view of its own after the text, so a cut-off text keeps it.
    /// Several lines: the arrow is set in the text, right after the last word.
    @ViewBuilder private func row(size: CGFloat, lines: Int, wraps: Bool) -> some View {
        let arrow = Image(systemName: "arrow.up.right")
        Group {
            if linked, lines > 1 {
                Text("\(Text(shown).underline(true, color: Self.rule))\u{2009}\(Text(arrow).font(.system(size: size - 6, weight: .bold)))")
                    .font(.system(size: size, weight: .semibold))
                    .lineSpacing(DotMetrics.responseLineSpacing)
                    .lineLimit(lines)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: wraps)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(shown)
                        .underline(linked, color: Self.rule)
                        .font(.system(size: size, weight: .semibold))
                        .lineSpacing(DotMetrics.responseLineSpacing)
                        .lineLimit(lines)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: wraps)
                    if linked {
                        arrow.font(.system(size: size - 6, weight: .bold)).fixedSize()
                    }
                }
            }
        }
        .foregroundStyle(Color.white)
        .contentTransition(.opacity)
    }
}

/// The experiments' proof-of-life line (keep-alive mode and heartbeat count). Only drawn when
/// the app's "Debug line on the card" setting put `debug` into the state.
struct DebugLine: View {
    let state: DotState

    var body: some View {
        HStack(spacing: 6) {
            Text(state.keepAlive.isEmpty ? "seq \(state.seq)" : state.keepAlive)
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text("update \(state.beat)")
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .contentTransition(.numericText())
        }
        .font(.system(size: 11))
        .frame(height: 14)
    }
}

/// The label of every button on the card: one line in a capsule of a fixed height, as wide as
/// it is allowed to be. A capsule's round ends follow the island's corners instead of poking
/// into them.
struct CapsuleLabel: View {
    @Environment(\.isLuminanceReduced) private var dimmed
    let text: String
    var systemImage: String?
    let height: CGFloat
    var fill: Color = .white.opacity(0.18)
    var foreground: Color = .white
    var fontSize = DotMetrics.choiceFontSize

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: fontSize - 2, weight: .bold))
            }
            Text(text)
                .font(.system(size: fontSize, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .truncationMode(.tail)
        }
        .foregroundStyle(dimmed ? Color.white : foreground)
        .padding(.horizontal, DotMetrics.choiceSidePadding)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        // Always-On display: an outline instead of a lit fill.
        .background(dimmed ? Color.clear : fill, in: Capsule())
        .overlay { if dimmed { Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 1) } }
        .contentShape(Capsule())
    }
}

/// Decides how the choices are split into rows. NEVER more than two rows.
/// 1 → one row. 2 → one row, or 1 + 1 when a label would not fit half the width.
/// 3 → one row when all three fit a third of the width, else 2 + 1 (or 1 + 2).
/// 4 → 2 + 2. 5 → 3 + 2 (or 2 + 3 when that truncates fewer labels). More than 5 are not drawn.
///
/// The fit is worked out from the real width of each label in the pinned button font against
/// `DotMetrics.assumedBodyWidth`, not measured on screen: the headline gets two lines only with
/// one button row, so both decisions have to come from the same place.
enum ChoiceLayout {
    static func rows(_ options: [String]) -> [[Int]] {
        let labels = Array(options.prefix(DotMetrics.maxChoices))
        let sizes: [Int]
        switch labels.count {
        case 0: sizes = []
        case 1: sizes = [1]
        case 2: sizes = misfits(labels, [2]) == 0 ? [2] : [1, 1]
        case 3:
            if misfits(labels, [3]) == 0 {
                sizes = [3]
            } else {
                sizes = misfits(labels, [1, 2]) < misfits(labels, [2, 1]) ? [1, 2] : [2, 1]
            }
        case 4: sizes = [2, 2]
        default: sizes = misfits(labels, [2, 3]) < misfits(labels, [3, 2]) ? [2, 3] : [3, 2]
        }
        var next = 0
        return sizes.map { size in
            defer { next += size }
            return Array(next..<(next + size))
        }
    }

    /// How many labels would be shrunk or cut with this split.
    static func misfits(_ labels: [String], _ sizes: [Int]) -> Int {
        var next = 0
        var count = 0
        for size in sizes {
            let slot = (DotMetrics.assumedBodyWidth - CGFloat(size - 1) * DotMetrics.choiceColumnGap) / CGFloat(size)
                - 2 * DotMetrics.choiceSidePadding
            count += labels[next..<(next + size)].filter { width($0) > slot }.count
            next += size
        }
        return count
    }

    static func width(_ label: String) -> CGFloat {
        let font = UIFont.systemFont(ofSize: DotMetrics.choiceFontSize, weight: .semibold)
        return ceil((label as NSString).size(withAttributes: [.font: font]).width)
    }
}

struct ChoiceGrid: View {
    let options: [String]
    let rows: [[Int]]
    let noteID: String
    /// Dot's message these choices belong to (empty for the fake answer).
    var answerID = ""

    var body: some View {
        let one = rows.count <= 1
        let height = one ? DotMetrics.choiceHeightOneRow : DotMetrics.choiceHeightTwoRows
        VStack(spacing: DotMetrics.choiceRowGap) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: DotMetrics.choiceColumnGap) {
                    ForEach(row, id: \.self) { index in
                        Button(intent: AnswerDotIntent(noteID: noteID, choice: options[index], answerID: answerID, index: index)) {
                            CapsuleLabel(text: options[index], height: height,
                                         fontSize: one ? DotMetrics.choiceFontSizeOneRow : DotMetrics.choiceFontSize)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(options[index])
                    }
                }
            }
        }
    }
}

/// An almost invisible button behind the card's body. The hope is that a tap which misses a
/// real button lands here (a background intent that only logs) instead of opening the app. This
/// is UNPROVEN and guarantees nothing: iOS decides what a tap on a Live Activity does, and test
/// C5 only observes it. A plain tap on the compact island always opens the app.
/// It is behind the bottom region and the Lock Screen card only, never under the status row,
/// so it cannot sit beneath the dismiss button.
struct TapSwallower: View {
    let noteID: String

    var body: some View {
        Button(intent: DotNoOpIntent(noteID: noteID)) {
            // Not fully clear: fully transparent layers may be left out of hit testing.
            Color.black.opacity(0.001)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
