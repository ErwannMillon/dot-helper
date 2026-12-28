import Foundation
struct Note {
    let id = UUID().uuidString.lowercased()
    let text: String
    var raw: String?      // sent as it is, in place of the background request
    var tag: String { String(id.prefix(8)) }
    // How Dot should answer is not repeated in each message. It lives in Dot's custom
    // instructions, kept in dot-instructions.md.
    var body: String { raw ?? "[Background · \(tag)]\n\n" + text }
}

struct Pending: Codable, Equatable {
    let tag: String
    let outbound: String
    let created: Date
    let room: String

    // The conversation moved on outside the helper: Dot said something after the request,
    // and then I wrote to Dot directly. Such a request is no longer being waited for.
    func movedOn(_ rows: [Message]) -> Bool {
        // A reply that carries another request's tag answers that request, not this one.
        func foreign(_ text: String) -> Bool {
            let end = text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(10)
            guard end.count == 10, end.first == "[", end.last == "]",
                  end.dropFirst().dropLast().allSatisfy(\.isHexDigit) else { return false }
            return end.lowercased() != "[\(tag)]"
        }
        guard let reply = rows.first(where: { !$0.mine && $0.date >= created && !foreign($0.text) }) else { return false }
        return rows.contains { $0.mine && $0.date > reply.date && !$0.text.hasPrefix("[Background ") }
    }
}

struct ResultNotice: Equatable {
    let needsInput: Bool
    let summary: String
    let messageID: String
    // Shown in place of the words Done and Input needed.
    static func icon(input: Bool) -> String { input ? "❓" : "✓" }
    var title: String { Self.icon(input: needsInput) }

    // Splits a reply that opens with Done or Input needed, bold or not, from what follows.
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

    static func match(_ item: Message, _ job: Pending) -> ResultNotice? {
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
        // Only the first line is the headline. Anything below it is detail for the inbox.
        let headline = clean.prefix(while: { !$0.isNewline })
        return ResultNotice(needsInput: input, summary: String(plain(String(headline)).prefix(128)),
                            messageID: item.id)
    }

    // The answer card and the status pill show plain text. Keep a link's label and
    // drop its target and other inline Markdown syntax.
    static func plain(_ markdown: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else { return markdown }
        return String(parsed.characters).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

// What pops up beside the shortcuts when Dot answers: a headline, plus the
// choices or links of Dot's contextual UI. A number key picks a choice, or a
// link when there are no choices.
struct Card: Equatable {
    let id: String
    let input: Bool
    let text: String
    var options = [String]()
    var links = [Link]()
    var keys: Int { min(9, options.isEmpty ? links.count : options.count) }

    static func links(in markdown: String) -> [Link] {
        guard let parsed = try? AttributedString(markdown: markdown, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)) else { return [] }
        var found = [Link]()
        for run in parsed.runs {
            guard let url = run.link, Link.isWeb(url), !found.contains(where: { $0.url == url }) else { continue }
            let title = String(parsed[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            found.append(Link(title: title.isEmpty ? (url.host ?? url.absoluteString) : title,
                              subtitle: url.host ?? "", url: url))
        }
        return found
    }

    // `answer` is the reply that finished a request, with its notice. `extra` holds
    // other new messages from Dot that carry choices or tappable items.
    static func make(notice: ResultNotice?, answer: Message?, extra: [Message]) -> Card? {
        let all = (answer.map { [$0] } ?? []) + extra.filter { $0.id != answer?.id }
        let chooser = all.last { !$0.options.isEmpty }
        guard let source = chooser ?? answer ?? all.last else { return nil }
        var links = [Link]()
        for link in all.flatMap({ Card.links(in: $0.display) + $0.links }) where !links.contains(where: { $0.url == link.url }) {
            links.append(link)
        }
        var text = notice?.summary ?? ""
        if text.isEmpty, let first = all.first(where: { !$0.display.isEmpty }) {
            let body = ResultNotice.status(first.display)?.rest ?? first.display
            text = String(ResultNotice.plain(String(body.prefix(while: { !$0.isNewline }))).prefix(128))
        }
        let input = notice?.needsInput ?? (chooser != nil)
        guard notice != nil || chooser != nil || !links.isEmpty else { return nil }
        return Card(id: source.id, input: input, text: text, options: chooser?.options ?? [], links: Array(links.prefix(6)))
    }
}

extension Message {
    var display: String {
        if mine, text.hasPrefix("[Background "), let split = text.range(of: "\n\n") {
            return String(text[split.upperBound...])
        }
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 10, s.last == "]", s.suffix(10).first == "[",
           s.suffix(9).dropLast().allSatisfy({ $0.isHexDigit }) { s = String(s.dropLast(10)) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // What the message list shows: an icon in place of a leading Done or Input needed.
    var shown: String {
        guard !mine, let status = ResultNotice.status(display) else { return display }
        let icon = ResultNotice.icon(input: status.input)
        return status.rest.isEmpty ? icon : icon + " " + status.rest
    }

    // The request this reply answers: the one whose tag it ends with, else the one it
    // replies to, else the last thing I wrote before it.
    func origin(in rows: [Message]) -> Message? {
        let end = text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(10)
        if end.count == 10, end.first == "[", end.last == "]", end.dropFirst().dropLast().allSatisfy(\.isHexDigit) {
            let tag = "· \(end.dropFirst().dropLast().lowercased())]"
            if let match = rows.last(where: { $0.mine && $0.text.hasPrefix("[Background ")
                && $0.text.prefix(while: { !$0.isNewline }).lowercased().hasSuffix(tag) }) { return match }
        }
        if let parent, let match = rows.first(where: { $0.mine && $0.id == parent }) { return match }
        return rows.filter { $0.mine && $0.date <= date }.max { $0.date < $1.date }
    }

    // Only answers to what this Mac sent pop up here. A request from another device, or
    // something typed straight to Dot, is answered where it was asked.
    func fromHelper(in rows: [Message]) -> Bool {
        guard let first = origin(in: rows)?.text.prefix(while: { !$0.isNewline }) else { return false }
        return first.hasPrefix("[Background ") && !first.hasPrefix("[Background mobile")
    }

    static func questions(_ messages: [Message], dismissed: Set<String>) -> [Message] {
        let answered = Set(messages.filter(\.mine).compactMap(\.parent))
        return messages.enumerated().compactMap { index, item in
            guard !item.mine, !item.display.isEmpty, !dismissed.contains(item.id),
                  !answered.contains(item.id) else { return nil }
            if !item.options.isEmpty { return messages.dropFirst(index + 1).contains(where: \.mine) ? nil : item }
            let body = item.display.replacingOccurrences(of: "**", with: "")
            let explicit = body.lowercased().hasPrefix("input needed")
            let next = messages.dropFirst(index + 1).first
            guard explicit || (body.hasSuffix("?") && next?.mine != true) else { return nil }
            return item
        }
    }
}
