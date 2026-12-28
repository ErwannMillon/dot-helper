import Foundation

struct Transcript {
    enum Step: Equatable { case wait, sent(String), lostTarget, noTranscript }
    private var last = ""
    private var changed = Date.distantPast
    private var stopped: Date?

    mutating func stop(at now: Date) { stopped = now; changed = now }
    mutating func cancel() { self = Transcript() }

    mutating func step(_ text: String, at now: Date, focused: Bool) -> Step {
        guard let start = stopped else { return .wait }
        guard focused else { cancel(); return .lostTarget }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if last != value { last = value; changed = now }
        if !value.isEmpty && now.timeIntervalSince(changed) >= 0.12 {
            cancel()
            return .sent(value)
        }
        if now.timeIntervalSince(start) >= 12 { cancel(); return .noTranscript }
        return .wait
    }
}

// Only a fresh, standalone Shift press and release in the recording panel can send.
// macOS delivers the opening shortcut's last release to the new key window on some keyboards.
struct ShiftTap {
    private var key: UInt16?
    private var down: TimeInterval = 0
    mutating func interrupt() { key = nil }
    mutating func change(code: UInt16, pressed: Bool, otherModifiers: Bool, time: TimeInterval) -> Bool {
        guard (code == 56 || code == 60), !otherModifiers else { interrupt(); return false }
        if pressed {
            if key != nil { interrupt(); return false }
            key = code
            down = time
            return false
        }
        defer { interrupt() }
        return key == code && time >= down && time - down <= 0.5
    }
}

// Launch Services can acknowledge the Wispr start after the user dismissed the
// panel. Cancel only that request, never a new session that replaced it.
struct FlowStart {
    enum Outcome { case ready, failed, cancel, stale }
    private var opening: Int?
    private(set) var active = false

    mutating func open(_ epoch: Int) { opening = epoch; active = true }
    mutating func reset() { active = false }

    mutating func finish(_ epoch: Int, success: Bool) -> Outcome {
        guard opening == epoch else { return .stale }
        opening = nil
        if !active { return success ? .cancel : .stale }
        if !success { active = false; return .failed }
        return .ready
    }
}

// Only a new press counts. An Escape already held while opening a note
// must be released before it can cancel that note.
struct EscapePress {
    private var down: Bool
    init(held: Bool) { down = held }
    mutating func pressed(_ held: Bool) -> Bool {
        defer { down = held }
        return held && !down
    }
}
