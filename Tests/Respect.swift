import Foundation
// Sends Dot real messages in the bare form the helpers use and checks that each reply
// follows dot-instructions.md. Run after pasting that file into Dot's custom
// instructions: `bash build.sh respect`. It posts five short messages to your Dot.
@main struct Respect {
    static let dot = DotService()

    static func ask(_ raw: (String) -> String) async throws -> (tag: String, reply: String?) {
        var note = Note(text: "")
        note.raw = raw(note.tag)
        let (_, ack) = try await dot.send(note, screenshot: nil)
        let marker = "[\(note.tag)]"
        let deadline = Date().addingTimeInterval(150)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            guard let (_, rows) = try? await dot.history() else { continue }
            if let row = rows.first(where: { !$0.mine && $0.date >= ack.date
                && ($0.parent == ack.id || $0.text.localizedCaseInsensitiveContains(marker)) }) { return (note.tag, row.text) }
        }
        return (note.tag, nil)
    }

    static var failures = 0
    static func check(_ name: String, _ ok: Bool, _ seen: String = "") {
        if !ok { failures += 1 }
        print(ok ? "  ok  " : "  FAIL", name, ok || seen.isEmpty ? "" : "→ \(seen.prefix(160))")
    }

    // The first line of a status reply, without Done or Input needed.
    static func headline(_ reply: String, tag: String) -> (status: Bool, tagged: Bool, words: Int) {
        let tagged = reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix("[\(tag)]")
        let clean = reply.replacingOccurrences(of: "[\(tag)]", with: "", options: .caseInsensitive)
        guard let status = ResultNotice.status(clean) else { return (false, tagged, 0) }
        let first = ResultNotice.plain(String(status.rest.prefix(while: { !$0.isNewline })))
        return (true, tagged, first.split(separator: " ").count)
    }

    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let session = FocusSession(task: "Pricing page copy", start: Date(), minutes: 30, allowed: [])
        do {
            print("Mac request")
            var (tag, reply) = try await ask { "[Background · \($0)]\n\nWhat is 17 times 3?" }
            var line = headline(reply ?? "", tag: tag)
            check("answered", reply != nil)
            check("starts with Done or Input needed", line.status, reply ?? "")
            check("ends with the tag", line.tagged, reply ?? "")
            check("first line is 12 words or fewer (\(line.words))", line.status && line.words <= 12, reply ?? "")
            check("gives the answer on the first line", (reply ?? "").prefix(while: { !$0.isNewline }).contains("51"), reply ?? "")

            print("Phone request")
            (tag, reply) = try await ask { "[Background mobile · \($0)]\n\nWhat is the capital of Australia?" }
            line = headline(reply ?? "", tag: tag)
            check("starts with Done or Input needed", line.status, reply ?? "")
            check("ends with the tag", line.tagged, reply ?? "")
            check("first line is 8 words or fewer (\(line.words))", line.status && line.words <= 8, reply ?? "")

            print("Focus session request")
            (tag, reply) = try await ask { "[Background · \($0)]\n\nThis is only a test of your reply format: answer as if starting a focus session, 25 minutes on writing the quarterly update, with Chrome and Obsidian." }
            let directive = FocusDirective.parse(reply ?? "")
            if case let .start(_, minutes, apps, _)? = directive {
                check("has the focus line", true)
                check("25 minutes (\(minutes))", minutes == 25)
                check("names Chrome and Obsidian", apps.contains { $0.lowercased().contains("chrome") } && apps.contains { $0.lowercased().contains("obsidian") }, apps.joined(separator: ", "))
            } else { check("has the focus line", false, reply ?? "no reply") }
            check("ends with the tag", headline(reply ?? "", tag: tag).tagged, reply ?? "")

            print("Focus check, weak reason")
            (tag, reply) = try await ask { FocusVerdict.request(session, app: "Discord", reason: "just want to see what is new", tag: $0) }
            var verdict = FocusVerdict.parse(reply ?? "", tag: tag)
            check("one-line ALLOW or DENY", verdict != nil && !(reply ?? "").trimmingCharacters(in: .whitespacesAndNewlines).contains("\n"), reply ?? "no reply")
            check("refused", verdict?.allow == false, reply ?? "")

            print("Focus check, good reason")
            (tag, reply) = try await ask { FocusVerdict.request(session, app: "Figma", reason: "the pricing page mockup I am writing copy for is in Figma", tag: $0) }
            verdict = FocusVerdict.parse(reply ?? "", tag: tag)
            check("one-line ALLOW or DENY", verdict != nil, reply ?? "no reply")
            check("allowed", verdict?.allow == true, reply ?? "")
        } catch { print(error.localizedDescription); exit(1) }
        print(failures == 0 ? "Dot follows the instructions." : "\(failures) checks failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
