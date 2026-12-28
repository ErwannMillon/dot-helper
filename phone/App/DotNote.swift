// Ported from dot-helper/Sources/Note.swift: the tagged background request, how a reply is
// matched to it, and how the reply becomes a headline with choices. Keep the two in step.
import Foundation

/// One request to Dot. `id` doubles as the request id and the idempotency token, so sending
/// the same request twice (a retry) cannot post it twice.
struct DotRequest {
    var id = UUID().uuidString.lowercased()
    let text: String
    /// Whether a screenshot goes with it.
    var screenshot = false
    var tag: String { String(id.prefix(8)) }
    /// "mobile" tells Dot this came from the phone; the Mac helper sends "[Background · tag]".
    /// How Dot should answer is not repeated here: it lives in Dot's custom instructions,
    /// kept in dot-instructions.md.
    var body: String { "[Background mobile · \(tag)]\n\n" + text }
}

extension DotRequest {
    /// A background request from this phone or from the Mac helper: "[Background · tag]",
    /// "[Background mobile · tag]", or any other word between "Background" and the dot.
    static func isRequest(_ text: String) -> Bool {
        guard text.hasPrefix("[Background "), let close = text.firstIndex(of: "]") else { return false }
        return text[..<close].contains("· ")
    }
}

/// A link Dot put in its reply. Only http and https are ever kept, shown or opened.
struct DotLink: Equatable, Sendable {
    let label: String
    let url: String
    static let urlLimit = 600

    static func safe(_ raw: String?) -> URL? {
        guard let raw, raw.count <= urlLimit, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    /// The first Markdown link in `text`, or failing that the first bare web address. nil when
    /// there is none, or when it is not a plain web link of a sane length.
    static func find(_ text: String) -> (link: DotLink, range: Range<String.Index>, bare: Bool)? {
        if let match = text.firstMatch(of: #/\[([^\]\n]+)\]\(\s*(https?://[^\s)]+)[^)\n]*\)/#.ignoresCase()) {
            guard let url = safe(String(match.2)) else { return nil }
            let label = DotNotice.plain(String(match.1))
            return (DotLink(label: label.isEmpty ? url.host ?? "Link" : label, url: url.absoluteString), match.range, false)
        }
        guard let match = text.firstMatch(of: #/https?://[^\s<>\[\]()"]+/#.ignoresCase()) else { return nil }
        var raw = String(match.0)
        while let last = raw.last, ".,;:!?*_".contains(last) { raw.removeLast() }
        guard let url = safe(raw) else { return nil }
        return (DotLink(label: url.host ?? "Link", url: url.absoluteString), match.range, true)
    }
}

struct DotPending: Equatable {
    let tag: String
    let outbound: String
    let created: Date
    let room: String

    /// A reply that carries another request's tag answers that request, not this one.
    func foreign(_ text: String) -> Bool {
        let end = text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(10)
        guard end.count == 10, end.first == "[", end.last == "]",
              end.dropFirst().dropLast().allSatisfy(\.isHexDigit) else { return false }
        return end.lowercased() != "[\(tag)]"
    }

    /// The conversation moved on outside this app: Dot said something after the request, and
    /// then I wrote to Dot directly. Such a request is no longer being waited for.
    func movedOn(_ rows: [DotMessage]) -> Bool {
        guard let reply = rows.first(where: { !$0.mine && $0.date >= created && !foreign($0.text) }) else { return false }
        return rows.contains { $0.mine && $0.date > reply.date && !DotRequest.isRequest($0.text) }
    }
}

struct DotNotice: Equatable {
    let needsInput: Bool
    let summary: String
    let messageID: String
    var link: DotLink?
    /// The first useful sentence of the details under the first line, as plain text.
    var detail = ""

    /// Splits a reply that opens with Done or Input needed, bold or not, from what follows.
    static func status(_ text: String) -> (input: Bool, rest: String)? {
        let separators = Set(" —–-:.,!?*\n\t")
        let body = text.drop(while: { $0 == "*" || $0.isWhitespace })
        for (title, input) in [("input needed", true), ("done", false)] where body.lowercased().hasPrefix(title) {
            let after = body.dropFirst(title.count)
            guard after.first.map(separators.contains) ?? true else { continue }
            // Drop the bold markers that closed around the status word.
            let rest = after.drop(while: { separators.contains($0) })
            return (input, String(rest))
        }
        return nil
    }

    static func match(_ item: DotMessage, _ job: DotPending) -> DotNotice? {
        guard !item.mine, item.date >= job.created, !item.text.isEmpty else { return nil }
        let marker = "[\(job.tag)]"
        let raw = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let linked = item.parent == job.outbound || raw.localizedCaseInsensitiveContains(marker)
        guard linked else { return nil }
        let compact = raw.replacingOccurrences(of: marker, with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let status = Self.status(compact)
        let blocked = status?.input == true, done = status?.input == false
        let clean = status?.rest ?? compact.replacingOccurrences(of: "**", with: "")
        let input = blocked || (!done && compact.hasSuffix("?"))
        // An acknowledgement of work in progress must never be reported as completion.
        guard done || input else { return nil }
        // Only the first line is the headline. Anything below it is detail, read in the app.
        let (summary, link) = headline(clean)
        return DotNotice(needsInput: input, summary: summary, messageID: item.id, link: link,
                         detail: detail(clean, headline: summary))
    }

    /// What the card previews under the answer: the first line of real text after the first
    /// blank line (list and heading markers dropped, Markdown stripped), cut after the last
    /// sentence that fits in 140 characters. Empty when there is none or it repeats the headline.
    static func detail(_ markdown: String, headline: String) -> String {
        guard let gap = markdown.firstRange(of: #/\n[ \t]*\n/#) else { return "" }
        for raw in markdown[gap.upperBound...].split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            while let first = line.first, "#>-*•".contains(first) || first.isWhitespace { line.removeFirst() }
            let text = plain(line)
            // A line that is only a link is not detail: the response itself is the link.
            let words = plain(line.replacing(#/\[[^\]\n]*\]\([^)\n]*\)|https?://\S+/#, with: ""))
            guard text.count >= 8, words.count >= 8, text.contains(where: \.isLetter),
                  text.caseInsensitiveCompare(headline) != .orderedSame,
                  !(text.hasPrefix("[") && text.hasSuffix("]")) else { continue }
            let limit = DotNoteAttributes.ContentState.detailLimit
            guard text.count > limit else { return text }
            let head = text.prefix(limit)
            if let stop = head.lastIndex(where: { ".!?".contains($0) }), head.distance(from: head.startIndex, to: stop) > 40 {
                return String(head[...stop])
            }
            return DotNoteAttributes.ContentState.clip(text, to: limit)
        }
        return ""
    }

    /// The first line as plain text, and the link to offer with it: the one in that line, or
    /// failing that the first one in the first paragraph. A Markdown link's label always stays
    /// in the sentence; only a bare address is taken out of the text. The card underlines the
    /// whole sentence and never adds the host: the host is the text only when nothing else is.
    static func headline(_ markdown: String) -> (text: String, link: DotLink?) {
        var line = String(markdown.prefix(while: { !$0.isNewline }))
        var link: DotLink?
        if let found = DotLink.find(line) {
            link = found.link
            if found.bare { line.replaceSubrange(found.range, with: "") }
        } else if let end = markdown.firstRange(of: #/\n[ \t]*\n/#) {
            link = DotLink.find(String(markdown[..<end.lowerBound]))?.link
        } else {
            link = DotLink.find(markdown)?.link
        }
        var text = String(plain(line).prefix(128))
        while let last = text.last, " -–—:(·".contains(last) { text.removeLast() }
        return (text.isEmpty ? link?.label ?? "" : text, link)
    }

    /// The card shows plain text. Keep a link's label and drop its target and other inline
    /// Markdown syntax.
    static func plain(_ markdown: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else { return markdown }
        return String(parsed.characters).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// What the Live Activity shows when Dot answers: a headline and, if Dot offered any, choices.
/// One link at most: opening it is the one accepted way the card brings an app to the front.
struct DotAnswer: Equatable, Sendable {
    /// The message a tapped choice replies to.
    let id: String
    let input: Bool
    let text: String
    var options = [String]()
    var link: DotLink?
    var detail = ""
    /// Dot's whole reply (Markdown), for reading in the app.
    var full = ""
    /// The request this answers (set by the check), so a stale result can be told apart.
    var request = ""

    /// `answer` is the reply that finished the request, with its notice. `chooser` is the
    /// newest message from Dot since the request that carries choice buttons.
    static func make(notice: DotNotice?, answer: DotMessage?, chooser: DotMessage?) -> DotAnswer? {
        guard let source = chooser ?? answer, notice != nil || chooser != nil else { return nil }
        var text = notice?.summary ?? ""
        var link = notice?.link
        if text.isEmpty, let first = [answer, chooser].compactMap({ $0 }).first(where: { !$0.display.isEmpty }) {
            let found = DotNotice.headline(DotNotice.status(first.display)?.rest ?? first.display)
            text = found.text
            link = link ?? found.link
        }
        return DotAnswer(id: source.id, input: notice?.needsInput ?? (chooser != nil), text: text,
                         options: chooser?.options ?? [], link: link, detail: notice?.detail ?? "",
                         full: String((answer ?? chooser)?.display.prefix(20_000) ?? ""))
    }
}

extension DotMessage {
    /// The text without the request preamble (mine) or the trailing reply marker (Dot's).
    var display: String {
        if mine, DotRequest.isRequest(text), let split = text.range(of: "\n\n") {
            return String(text[split.upperBound...])
        }
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 10, s.last == "]", s.suffix(10).first == "[",
           s.suffix(9).dropLast().allSatisfy({ $0.isHexDigit }) { s = String(s.dropLast(10)) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
