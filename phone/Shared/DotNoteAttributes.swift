// Member of BOTH targets (app + Live Activity extension).
import ActivityKit
import Foundation

struct DotNoteAttributes: ActivityAttributes {
    let noteID: String

    struct ContentState: Codable, Hashable, Sendable {
        enum Phase: String, Codable, Sendable { case recording, sending, working, answer, done, failed }
        var phase: Phase
        /// The note this card shows now. A card is reused for the next note (ending one activity
        /// and requesting another at the same moment makes the island jump), so the id lives
        /// here; `attributes.noteID` is only the note the activity was first requested for.
        var noteID: String = ""
        /// Start of the current phase; drives the system-clock timer text.
        var phaseStart: Date
        /// True once the Shortcut's screenshot was saved for this note.
        var screenshot: Bool = false
        /// Number of heartbeat updates sent while waiting; shown on the card so a frozen
        /// number is visible proof that updates stopped landing.
        var beat: Int = 0
        /// The app's update counter, so the log can match what the card holds to what was sent.
        var seq: Int = 0
        /// How the app is trying to stay alive while waiting, shown on the card so the
        /// experiment modes cannot be mixed up (for example "Mic still active").
        var keepAlive: String = ""
        var headline: String = ""
        var options: [String] = []
        var note: String = ""
        /// On a failed card: the note can be sent again (the card offers "Retry").
        var retry: Bool = false
        /// The card belongs to a note sent to the real Dot. Such a card is never given the
        /// fake answer, and a tap on it never takes the fake path.
        var real: Bool = false
        /// On a real answer: the message of Dot's that a tapped choice replies to.
        var answerID: String = ""
        /// Draw the experiments' proof-of-life line (keepAlive, "update N") on the card. Off in
        /// daily use; the app's "Debug line on the card" setting turns it on.
        var debug: Bool = false
        /// On an answer: a link Dot offered (http or https only), and its label. Where the
        /// response text contains the label the card tints it there; otherwise it adds the
        /// label at the end. A tap on the text asks the app to open the address.
        var linkLabel: String = ""
        var linkURL: String = ""
        /// On an answer without choices: the first useful sentence of the reply's details.
        var detail: String = ""
        /// While Dot works: what I said (or the choice I tapped), shown quoted.
        var transcript: String = ""
        /// Experiment: no running timer in the compact island while recording.
        var plainCompact: Bool = false
    }
}

// MARK: Card length limits

extension DotNoteAttributes.ContentState {
    static let headlineLimit = 70
    static let optionLimit = 24
    static let noteLimit = 80
    static let optionCountLimit = 5
    static let linkLabelLimit = 28
    static let detailLimit = 140
    static let transcriptLimit = 90
    /// A longer address is dropped rather than cut: the whole state must stay well under 4 KB.
    static let linkURLLimit = 600

    /// The state as the card can show it: the ONE place where text from Dot is cut to what fits
    /// in the island (the views also truncate, but only as a last resort). Call it on every
    /// state right before it goes to ActivityKit.
    ///
    /// Option labels are what the answer button sends back, so they are only shortened when the
    /// shortened labels are still all different; otherwise they are left alone.
    func fittedForCard(debug: Bool, plainCompact: Bool = false) -> Self {
        var fitted = self
        fitted.debug = debug
        fitted.plainCompact = plainCompact
        fitted.detail = options.isEmpty && detail != headline && detail != note ? Self.clip(detail, to: Self.detailLimit) : ""
        fitted.transcript = Self.clip(transcript, to: Self.transcriptLimit)
        fitted.headline = Self.clip(headline, to: Self.headlineLimit)
        fitted.note = Self.clip(note, to: Self.noteLimit)
        let keepLink = !linkURL.isEmpty && linkURL.count <= Self.linkURLLimit
        fitted.linkURL = keepLink ? linkURL : ""
        // A label that is part of the text is kept whole so the card can find it there.
        let inText = !linkLabel.isEmpty && (fitted.headline.contains(linkLabel) || fitted.note.contains(linkLabel))
        fitted.linkLabel = !keepLink ? "" : inText ? linkLabel
            : Self.clip(linkLabel.isEmpty ? "Open link" : linkLabel, to: Self.linkLabelLimit)
        let kept = Array(options.prefix(Self.optionCountLimit))
        let short = kept.map { Self.clip($0, to: Self.optionLimit) }
        fitted.options = Set(short).count == short.count ? short : kept
        return fitted
    }

    /// One line of at most `limit` characters, cut at a word boundary where there is one in the
    /// last third, ending in "…" when anything was removed.
    static func clip(_ text: String, to limit: Int) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > limit, limit > 1 else { return line }
        var cut = String(line.prefix(limit - 1))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) >= limit * 2 / 3 {
            cut = String(cut[..<space])
        }
        while let last = cut.last, last.isWhitespace || last.isPunctuation { cut.removeLast() }
        return cut + "…"
    }
}
