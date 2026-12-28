// Ported from dot-helper/Sources/Dot.swift: the private messaging protocol of the Codex CLI's
// Dot client, against the owner's personal primary Dot only. Keep the two in step. What differs:
// the login comes from DotAuth (the phone's own sign-in) instead of the Codex CLI, every call is
// logged by DotHTTP, and Dot's links are not parsed (the card cannot open them).
import Foundation

typealias Dict = [String: Any]

struct DotRoom: Equatable, Sendable, Codable {
    let id: String
    let dot: String
    let viewer: String
    let author: String
    let name: String

    static func validID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil || (id.utf8.count == 32 && id.allSatisfy { $0.isASCII && $0.isHexDigit })
    }

    /// The room must be my own primary Dot's: active, two members, me and the Dot.
    static func verify(_ profile: Dict, _ room: Dict, viewers: [String]) throws -> DotRoom {
        guard let id = profile["messaging_room_id"] as? String, DotRoom.validID(id),
              let dot = profile["id"] as? String, !dot.isEmpty,
              ["personal", nil].contains(profile["scope"] as? String),
              profile["is_primary"] as? Bool != false, profile["created_by_me"] as? Bool != false,
              room["id"] as? String == id, room["aeon_id"] as? String == dot,
              room["membership_status"] as? String == "active",
              let members = room["members"] as? [Dict], members.count == 2,
              let me = members.first(where: { $0["aeon_id"] as? String == nil })?["account_user_id"] as? String,
              viewers.contains(me),
              let author = members.first(where: { $0["aeon_id"] as? String == dot })?["account_user_id"] as? String,
              !author.isEmpty, me != author else { throw DotError.account }
        return DotRoom(id: id, dot: dot, viewer: me, author: author, name: profile["display_name"] as? String ?? "Dot")
    }
}

struct DotMessage: Identifiable, Equatable, Sendable {
    let id: String
    let request: String?
    let parent: String?
    let text: String
    let mine: Bool
    let date: Date
    let picture: Bool
    /// Dot's choice buttons.
    let options: [String]

    init?(_ object: Dict, room: DotRoom) {
        guard let id = object["id"] as? String, !id.isEmpty,
              object["role"] as? String == "user", object["deleted_at"] as? String == nil,
              let sender = object["account_user_id"] as? String, [room.viewer, room.author].contains(sender),
              let content = object["content"] as? Dict,
              let created = object["created_at"] as? String else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = format.date(from: created) ?? ISO8601DateFormatter().date(from: created) else { return nil }
        self.id = id
        self.date = date
        request = object["request_id"] as? String
        parent = (object["reply_to"] as? Dict)?["message_id"] as? String ?? object["reply_root_message_id"] as? String
        mine = sender == room.viewer
        text = content["text"] as? String ?? ""
        picture = (content["attachments"] as? [Dict])?.contains(where: { $0["type"] as? String == "file" }) == true
        let picker = (object["message_metadata"] as? Dict)?["option_picker"] as? Dict
        options = mine ? [] : (picker?["options"] as? [String] ?? []).filter { !$0.isEmpty }
    }
}

actor DotService {
    /// The verified room, remembered so that a send does not have to ask twice before it can
    /// post. dot-helper verifies before every send; here the same verification runs at every
    /// start press (in the background, while recording), and its result is trusted for at most
    /// a day, for the same account only. Nothing is ever posted to a room that was not verified,
    /// and any refusal while using a remembered room leads to a full verification and one retry.
    private struct Saved: Codable {
        let room: DotRoom
        let account: String
        let verified: Date
    }
    private static let savedKey = "real.room"
    private static let roomLifetime = 86_400.0
    private static let revalidateAfter = 900.0

    private var bound: DotRoom?
    private var verifying: Task<(DotAuth.Login, DotRoom), Error>?

    /// The id of my Dot (the profile's id, not the room's), as last verified and remembered
    /// with the room. Used only to open that Dot in the ChatGPT app.
    nonisolated static var dotID: String? {
        let id = saved()?.room.dot ?? ""
        return id.isEmpty ? nil : id
    }

    private static func saved() -> Saved? {
        UserDefaults.standard.data(forKey: savedKey).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    }

    private func fetch(_ login: DotAuth.Login, _ path: String, label: String, body: Data? = nil,
                       type: String = "application/json") async throws -> Dict {
        var q = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/" + path)!)
        q.setValue(login.authorization, forHTTPHeaderField: "Authorization")
        q.setValue(login.account, forHTTPHeaderField: "ChatGPT-Account-Id")
        q.setValue("dot_phone/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        q.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            q.httpMethod = "POST"
            q.setValue(type, forHTTPHeaderField: "Content-Type")
            q.httpBody = body
        }
        let reply = try await DotHTTP.send(q, label: label, slow: type != "application/json")
        guard reply.ok else { throw DotError.status(reply.status) }
        guard let data = try? JSONSerialization.jsonObject(with: reply.data) as? Dict else { throw DotError.protocolError }
        return data
    }

    /// dot-helper's `connect`: the full check of sign-in, primary Dot and room.
    private func verify() async throws -> (DotAuth.Login, DotRoom) {
        do {
            var login = try await DotAuth.shared.login()
            let primary: Dict
            do { primary = try await fetch(login, "tbo/primary", label: "dot.primary") }
            catch DotError.status(401) {
                login = try await DotAuth.shared.login(rejected: login.access)
                do { primary = try await fetch(login, "tbo/primary", label: "dot.primary.afterRefresh") }
                catch DotError.status(401) { throw DotError.login }
            }
            guard let profile = primary["profile"] as? Dict,
                  let id = profile["messaging_room_id"] as? String, DotRoom.validID(id),
                  profile["scope"] as? String != "shared" else { throw DotError.unavailable }
            let details = try await fetch(login, "messaging/rooms/\(id)", label: "dot.room")
            let room = try DotRoom.verify(profile, details, viewers: [login.personal, login.member].compactMap { $0 })
            if let bound, bound.id != room.id || bound.viewer != room.viewer || bound.author != room.author { throw DotError.account }
            bound = room
            UserDefaults.standard.set(try? JSONEncoder().encode(Saved(room: room, account: login.account, verified: Date())),
                                      forKey: Self.savedKey)
            return (login, room)
        } catch let error as DotError where error.fatal {
            // Not my Dot any more, or not signed in: the remembered room must not be used again.
            UserDefaults.standard.removeObject(forKey: Self.savedKey)
            throw error
        }
    }

    /// One verification at a time; everyone who needs one meanwhile waits for the same one.
    private func verified() async throws -> (DotAuth.Login, DotRoom) {
        if let verifying { return try await verifying.value }
        let task = Task { try await self.verify() }
        verifying = task
        defer { verifying = nil }
        return try await task.value
    }

    /// The login and the room to use now. `remembered` = the room comes from an earlier
    /// verification (under a day old, same account and member) instead of one made just now.
    private func connect() async throws -> (DotAuth.Login, DotRoom, remembered: Bool) {
        let login = try await DotAuth.shared.login()
        if let saved = Self.saved(), saved.account == login.account,
           [login.personal, login.member].contains(saved.room.viewer),
           bound == nil || (bound?.id == saved.room.id && bound?.author == saved.room.author) {
            let age = -saved.verified.timeIntervalSinceNow
            if age < Self.roomLifetime {
                // Old enough to be worth checking again, but nobody waits for that.
                if age > Self.revalidateAfter, verifying == nil { Task { _ = try? await self.verified() } }
                return (login, saved.room, true)
            }
        }
        let (fresh, room) = try await verified()
        return (fresh, room, false)
    }

    /// Runs one piece of work against the room. If it was a remembered room and Dot's service
    /// refused, the room is verified in full and the work is tried once more.
    private func attempt<T: Sendable>(_ label: String, _ work: (DotAuth.Login, DotRoom) async throws -> T) async throws -> T {
        let (login, room, remembered) = try await connect()
        do {
            return try await work(login, room)
        } catch let error as DotError {
            var refused = error == .unconfirmed
            if case .status = error { refused = true }
            guard remembered, refused else { throw error == .status(401) ? DotError.login : error }
            DotLog.line("dot.reverify", "after=\(label) (the remembered room was refused: verifying in full, then one more try)")
            UserDefaults.standard.removeObject(forKey: Self.savedKey)
            let (login, room) = try await verified()
            do { return try await work(login, room) } catch DotError.status(401) { throw DotError.login }
        }
    }

    /// At the start press: sign-in refreshed if needed, room verified, connection open.
    func warm() async throws {
        _ = try await verified()
    }

    private func page(_ login: DotAuth.Login, _ room: DotRoom) async throws -> [DotMessage] {
        let json = try await fetch(login, "messaging/rooms/\(room.id)/messages?limit=20", label: "dot.messages")
        guard let rows = json["items"] as? [Dict] else { throw DotError.protocolError }
        return rows.compactMap { DotMessage($0, room: room) }.sorted { $0.date < $1.date }
    }

    /// Read-only check of the sign-in and the room, for the setup screen.
    func primary() async throws -> DotRoom {
        try await verified().1
    }

    /// The latest 20 messages. The room is never marked read.
    func history() async throws -> (DotRoom, [DotMessage]) {
        try await attempt("messages") { login, room in (room, try await self.page(login, room)) }
    }

    // dot-helper's one `send` is three steps here, so that a retry can skip what is already
    // done: the caller keeps the uploaded file's id and resends exactly the same message.

    /// Uploads the screenshot to my Dot's room and returns the file's id.
    func upload(_ data: Data) async throws -> String {
        guard !data.isEmpty, data.count <= 20 * 1024 * 1024 else { throw DotError.upload }
        return try await attempt("upload") { login, room in try await self.upload(data, login, room) }
    }

    private func upload(_ data: Data, _ login: DotAuth.Login, _ room: DotRoom) async throws -> String {
        let b = UUID().uuidString
        var payload = Data("--\(b)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"Screen.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        payload.append(data)
        payload.append(Data("\r\n--\(b)--\r\n".utf8))
        let file = try await fetch(login, "messaging/rooms/\(room.id)/files", label: "dot.upload", body: payload,
                                   type: "multipart/form-data; boundary=\(b)")
        guard let id = file["id"] as? String, !id.isEmpty else { throw DotError.upload }
        return id
    }

    /// Is this request already in the room? Asked before a request is posted a second time.
    func find(_ note: DotRequest, picture: Bool) async throws -> (DotRoom, DotMessage)? {
        try await attempt("find") { login, room in
            let rows = try await self.page(login, room)
            return rows.first(where: { $0.mine && $0.request == note.id && (!picture || $0.picture) }).map { (room, $0) }
        }
    }

    /// Posts the request (with the file uploaded earlier, if any) and confirms it arrived.
    func send(_ note: DotRequest, fileID: String?, reply: String? = nil) async throws -> (DotRoom, DotMessage) {
        try await attempt("send") { login, room in
            try await self.post(note, fileID: fileID, reply: reply, login, room)
        }
    }

    private func post(_ note: DotRequest, fileID: String?, reply: String?, _ login: DotAuth.Login,
                      _ room: DotRoom) async throws -> (DotRoom, DotMessage) {
        let base = "messaging/rooms/\(room.id)"
        let files = fileID.map { [["type": "file", "file_id": $0]] } ?? []
        let screenshot = fileID
        let content: Dict = ["text": note.body, "attachments": files]
        var json: Dict = ["content": content, "request_id": note.id, "idempotency_token": note.id]
        if let reply { json["reply_to"] = ["message_id": reply] }
        let payload = try JSONSerialization.data(withJSONObject: json)
        var postError: Error?
        var ack: DotMessage?
        do { ack = DotMessage(try await fetch(login, base + "/messages", label: "dot.send", body: payload), room: room) }
        catch { postError = error }
        if let ack, ack.mine, ack.request == note.id, screenshot == nil || ack.picture { return (room, ack) }
        // No clean acknowledgement: look for the message itself before calling it uncertain.
        if let rows = try? await page(login, room) {
            if let found = rows.first(where: { $0.mine && $0.request == note.id && (screenshot == nil || $0.picture) }) {
                return (room, found)
            }
            if let cause = postError as? DotError, case let .status(code) = cause, (400..<500).contains(code) {
                throw code == 401 ? DotError.login : cause
            }
        }
        if postError as? DotError == .interrupted { throw DotError.interrupted }
        throw DotError.unconfirmed
    }
}
