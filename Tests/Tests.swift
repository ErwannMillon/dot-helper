import Foundation

@main struct Tests {
    static func main() throws {
        let id = "1234567890abcdef1234567890abcdef"
        let profile: Dict = ["scope": "personal", "id": "agent", "messaging_room_id": id]
        let members = [["account_user_id": "me"], ["account_user_id": "assistant", "aeon_id": "agent"]]
        let data: Dict = ["id": id, "aeon_id": "agent", "membership_status": "active", "members": members]
        let room = try Room.verify(profile, data, viewers: ["me"])
        func refused(_ change: Dict, _ view: Dict = [:]) -> Bool {
            (try? Room.verify(profile.merging(view) { _, v in v }, data.merging(change) { _, v in v }, viewers: ["me"])) == nil
        }
        precondition(refused(["members": members + [["account_user_id": "guest"]]]))
        precondition(refused(["membership_status": "closed"]))
        precondition(refused(["aeon_id": "wrong"]))
        precondition(refused([:], ["scope": "shared"]))
        precondition(refused([:], ["is_primary": false]))
        precondition(refused(["members": [["account_user_id": "someone"], members[1]]]))
        precondition(!Room.validID("../other"))
        precondition(Room.validID(UUID().uuidString))
        let note = Note(text: "Test only")
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        func message(_ id: String, _ text: String, owner: String = "assistant", parent: String? = nil,
                     when: Date = time) -> Message? {
            var json: Dict = ["id": id, "account_user_id": owner, "content": ["text": text],
                              "role": "user", "created_at": ISO8601DateFormatter().string(from: when)]
            if let parent { json["reply_to"] = ["message_id": parent] }
            return Message(json, room: room)
        }
        let mine = message("mine", note.body, owner: "me")!
        precondition(mine.display == "Test only")
        precondition(message("unknown", "a", owner: "other") == nil)
        let pending = Pending(tag: note.tag, outbound: mine.id, created: time, room: room.id)
        func notice(_ msg: Message) -> ResultNotice? { ResultNotice.match(msg, pending) }
        let question = message("q", "Input needed — Which date? [\(note.tag)]")!
        let done = message("d", "Done — Added the event. [\(note.tag)]")!
        precondition(notice(mine) == nil)
        let later = time.addingTimeInterval(60), latest = time.addingTimeInterval(120)
        let chat = message("c", "Here is what I found.", when: later)!
        precondition(!pending.movedOn([mine, chat]))
        precondition(!pending.movedOn([mine, chat, message("n", Note(text: "Another").body, owner: "me", when: latest)!]))
        precondition(!pending.movedOn([mine, message("t", "Typed directly", owner: "me", when: latest)!]))
        precondition(pending.movedOn([mine, chat, message("t", "Typed directly", owner: "me", when: latest)!]))
        let other = message("o", "Done — Something else. [0a1b2c3d]", when: later)!
        precondition(!pending.movedOn([mine, other, message("t", "Typed directly", owner: "me", when: latest)!]))
        precondition(notice(question)?.summary == "Which date?")
        precondition(notice(question)?.title == "❓")
        precondition(notice(done)?.summary == "Added the event.")
        precondition(ResultNotice.plain("[Display → Label](<https://linear.app/docs?utm_source=chatgpt.com>) adds **rows**, `not` columns.")
            == "Display → Label adds rows, not columns.")
        precondition(ResultNotice.plain("Costs 2 * 3 and a_b_c.\nNext line") == "Costs 2 * 3 and a_b_c. Next line")
        precondition(notice(done)?.title == "✓")
        precondition(notice(message("p", "I’m checking. [\(note.tag)]")!) == nil)
        precondition(notice(message("x", "Done — different request. [1234abcd]")!) == nil)
        precondition(notice(message("old", done.text, when: time.addingTimeInterval(-1))!) == nil)
        precondition(notice(message("reply", "Done — Finished", parent: mine.id)!)?.title == "✓")
        let long = notice(message("long", "Done — Booked the table.\n\nIt is at 8pm for four.\n- Confirmation: 123\n[\(note.tag)]")!)
        precondition(long?.title == "✓" && long?.summary == "Booked the table.")
        precondition(message("s1", "**Done** — Booked it.\n\nMore. [\(note.tag)]")!.shown == "✓ Booked it.\n\nMore.")
        precondition(message("s2", "Input needed: which one?")!.shown == "❓ which one?")
        precondition(message("s3", "Donetsk is a city.")!.shown == "Donetsk is a city.")
        precondition(mine.shown == mine.display)
        precondition(notice(message("bare", "**Input needed**\n\nWhich city?\n\nI found two. [\(note.tag)]")!)?.summary == "Which city?")
        precondition(Message.questions([mine, question, done], dismissed: []) == [question])
        precondition(Message.questions([question], dismissed: ["q"]).isEmpty)
        precondition(Message.questions([question, message("a", "Tuesday", owner: "me", parent: "q")!], dismissed: []).isEmpty)
        // Only answers to this Mac's own requests pop up as cards.
        let phone = message("ph", "[Background mobile · 0a1b2c3d]\n\nWhen is the delivery?", owner: "me", when: later)!
        precondition(chat.fromHelper(in: [mine, chat]))
        precondition(!message("pa", "Which slot?", when: latest)!.fromHelper(in: [mine, phone]))
        precondition(!other.fromHelper(in: [phone, mine, other]))
        precondition(message("ma", "Done. [\(note.tag)]", when: latest)!.fromHelper(in: [mine, phone]))
        precondition(message("pp", "Which slot?", parent: "ph", when: latest)!.fromHelper(in: [phone, mine]) == false)
        precondition(!message("ty", "Sure.", when: latest)!.fromHelper(in: [mine, message("t", "Typed directly", owner: "me", when: later)!]))
        // Dot's contextual UI, in the shapes the service returns.
        func rich(_ id: String, _ text: String, options: [String] = [], posts: [Dict] = [], owner: String = "assistant") -> Message {
            Message(["id": id, "account_user_id": owner, "role": "user",
                     "content": ["text": text, "attachments": posts] as Dict,
                     "message_metadata": ["option_picker": ["options": options]],
                     "created_at": ISO8601DateFormatter().string(from: time)], room: room)!
        }
        func post(_ results: Dict, title: String? = nil) -> Dict {
            ["type": "post", "url": "https://chatgpt.com/s/t_1", "title": title as Any,
             "messages": [["metadata": ["model_dil_v2": ["appData": ["opGenui": ["componentResults": results]]]]]]]
        }
        let picker = rich("pick", "Which view?", options: ["Compact", "Comfortable", "Skip"])
        precondition(picker.options == ["Compact", "Comfortable", "Skip"] && picker.links.isEmpty)
        precondition(rich("own", "x", options: ["A"], owner: "me").options.isEmpty)
        let list = rich("list", "", posts: [post(["a": ["componentName": "DotList", "state": ["images": [NSNull(), NSNull()], "items": [
            ["title": "Paper", "subtitle": "arXiv", "emoji": "📄", "on_click": ["type": "open_url", "url": "https://arxiv.org/abs/1"]],
            ["title": "Bad", "on_click": ["type": "open_url", "url": "file:///etc/passwd"]],
            ["title": "Photo", "on_click": ["url": "https://nps.gov/x"]]]]]])])
        precondition(list.links.map(\.title) == ["Paper", "Photo"] && list.links[0].emoji == "📄")
        precondition(list.links[0].url.absoluteString == "https://arxiv.org/abs/1")
        let carousel = rich("car", "", posts: [post(["a": ["state": ["images": [["images": [["thumbnail_url": "https://images.openai.com/t.jpg"]]]],
            "items": [["title": "Yosemite", "on_click": ["url": "https://nps.gov/yose"]]]]]])])
        precondition(carousel.links.first?.image?.host == "images.openai.com")
        let article = rich("art", "", posts: [post(["a": ["componentName": "ArticlePreview", "state": ["title": "Weather", "subtitle": "Sample"]]])])
        precondition(article.links == [Link(title: "Weather", subtitle: "Sample", url: URL(string: "https://chatgpt.com/s/t_1")!)])
        precondition(rich("bare", "", posts: [post([:], title: "Shared")]).links.first?.title == "Shared")

        let found = message("found", "Done — Here is [the paper](https://arxiv.org/abs/1).\n\nAlso [docs](https://example.com/d). [\(note.tag)]")!
        let linked = Card.make(notice: notice(found), answer: found, extra: [list])!
        precondition(linked.id == "found" && !linked.input && linked.text == "Here is the paper.")
        precondition(linked.links.map(\.title) == ["the paper", "docs", "Photo"] && linked.keys == 3)
        let ask = Card.make(notice: nil, answer: nil, extra: [picker])!
        precondition(ask.id == "pick" && ask.input && ask.text == "Which view?" && ask.keys == 3 && ask.links.isEmpty)
        let both = Card.make(notice: notice(question), answer: question, extra: [picker])!
        precondition(both.id == "pick" && both.text == "Which date?" && both.options.count == 3)
        precondition(Card.make(notice: nil, answer: nil, extra: [message("plain", "Just text")!]) == nil)
        precondition(Card.make(notice: notice(done), answer: done, extra: [])?.keys == 0)
        precondition(Message.questions([picker], dismissed: []) == [picker])
        precondition(Message.questions([picker, message("later", "Compact", owner: "me")!], dismissed: []).isEmpty)
        let plain = Note(text: "x")
        precondition(plain.body == "[Background · \(plain.tag)]\n\nx")
        let rules = try String(contentsOfFile: "dot-instructions.md", encoding: .utf8)
        for phrase in ["[Background · ", "[Background mobile · ", "Done", "Input needed", "choice buttons", "focus: 45 min | ", "focus: end", "[Background focus check · ", "ALLOW", "DENY"] {
            precondition(rules.contains(phrase), phrase)
        }
        print("Passed contextual choices, lists, carousels, cards,  private-room validation, sender filtering, captions, reply attribution, action list and notification checks.")
    }
}
