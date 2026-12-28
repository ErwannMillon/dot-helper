import Foundation

enum DotError: Error, LocalizedError {
    case login, unavailable, account, offline, upload, unconfirmed, status(Int), protocolError
    var errorDescription: String? {
        switch self {
        case .login: return "Sign in to Codex with ChatGPT."
        case .unavailable: return "Check your primary Dot in ChatGPT."
        case .account: return "Couldn’t verify your private Dot. Check your account."
        case .offline: return "Can’t reach Dot. Check your connection."
        case .upload: return "Screenshot upload failed. Your note wasn’t sent."
        case .unconfirmed: return "Delivery uncertain. Check Dot before retrying."
        case .status(let n): return "Dot is unavailable (\(n)). Try again."
        case .protocolError: return "Update the Codex CLI and try again."
        }
    }
}

typealias Dict = [String: Any]

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// The same signed-in local app-server RPC used by the Codex /dot client.
// Use its short-lived login only in memory and only for the fixed ChatGPT origin.
private struct Login {
    let authorization: String
    let account: String
    let personal: String
    let member: String?
    static func current(refresh: Bool = false) async throws -> Login {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try signedIn(refresh: refresh) })
            }
        }
    }
    private static func signedIn(refresh: Bool) throws -> Login {
        #if DOT_TEST
        return Login(authorization: "", account: "", personal: "viewer", member: nil)
        #else
        let bins = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                    "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"]
        guard let bin = bins.first(where: FileManager.default.isExecutableFile(atPath:)) else { throw DotError.login }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = ["app-server", "--stdio"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        try process.run()
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 12, execute: timer)
        defer {
            timer.cancel()
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
        let calls: [Dict] = [
            ["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "dot_helper", "version": "1.0"]]],
            ["method": "initialized"],
            ["id": 2, "method": "getAuthStatus", "params": ["includeToken": true, "refreshToken": refresh]]
        ]
        for call in calls {
            var line = try JSONSerialization.data(withJSONObject: call)
            line.append(10)
            try input.fileHandleForWriting.write(contentsOf: line)
        }
        var buffer = Data()
        while buffer.count < 1024 * 1024 {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let pos = buffer.firstIndex(of: 10) {
                let row = buffer.prefix(upTo: pos)
                buffer.removeSubrange(...pos)
                guard let rpc = try? JSONSerialization.jsonObject(with: row) as? Dict, rpc["id"] as? Int == 2 else { continue }
                guard let result = rpc["result"] as? Dict else { throw DotError.protocolError }
                guard result["authMethod"] as? String == "chatgpt",
                      let token = result["authToken"] as? String else { throw DotError.login }
                // Claims select the workspace. The server authenticates every request.
                let parts = token.split(separator: ".")
                guard parts.count == 3 else { throw DotError.login }
                var part = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                part += String(repeating: "=", count: (4 - part.count % 4) % 4)
                guard let payload = Data(base64Encoded: part),
                      let claims = try JSONSerialization.jsonObject(with: payload) as? Dict,
                      let auth = claims["https://api.openai.com/auth"] as? Dict,
                      let account = auth["chatgpt_account_id"] as? String, !account.isEmpty,
                      let user = auth["chatgpt_user_id"] as? String, !user.isEmpty else { throw DotError.login }
                return Login(authorization: "Bearer " + token, account: account, personal: user,
                             member: auth["chatgpt_account_user_id"] as? String)
            }
        }
        throw DotError.login
        #endif
    }
}

struct Room: Equatable {
    let id: String
    let dot: String
    let viewer: String
    let author: String
    let name: String

    static func validID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil || (id.utf8.count == 32 && id.allSatisfy { $0.isASCII && $0.isHexDigit })
    }

    static func verify(_ profile: Dict, _ room: Dict, viewers: [String]) throws -> Room {
        guard let id = profile["messaging_room_id"] as? String, Room.validID(id),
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
        return Room(id: id, dot: dot, viewer: me, author: author, name: profile["display_name"] as? String ?? "Dot")
    }
}

// One tappable item of Dot's contextual UI: a list row, a carousel photo or a rich card.
struct Link: Equatable {
    let title: String
    var subtitle = ""
    var emoji = ""
    var image: URL?
    let url: URL

    static func isWeb(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty else { return false }
        return url.user == nil && url.password == nil
    }

    // Dot posts lists, carousels and rich cards as a shared post. Its resolved
    // components carry the titles and targets that ChatGPT renders.
    static func parse(_ attachments: [Dict]) -> [Link] {
        var found = [Link]()
        for post in attachments where post["type"] as? String == "post" {
            var items = [Link]()
            let page = (post["url"] as? String).flatMap(URL.init(string:)).flatMap { isWeb($0) ? $0 : nil }
            for message in post["messages"] as? [Dict] ?? [] {
                let dil = (message["metadata"] as? Dict)?["model_dil_v2"] as? Dict
                let genui = (dil?["appData"] as? Dict)?["opGenui"] as? Dict
                let results = genui?["componentResults"] as? [String: Dict] ?? [:]
                for key in results.keys.sorted() {
                    guard let state = results[key]?["state"] as? Dict else { continue }
                    let images = state["images"] as? [Any] ?? []
                    for (index, item) in (state["items"] as? [Dict] ?? []).enumerated() {
                        guard let title = item["title"] as? String, !title.isEmpty,
                              let target = ((item["on_click"] as? Dict)?["url"] as? String).flatMap(URL.init(string:)),
                              isWeb(target) else { continue }
                        let photo = index < images.count
                            ? (((images[index] as? Dict)?["images"] as? [Dict])?.first?["thumbnail_url"] as? String)
                                .flatMap(URL.init(string:)).flatMap { isWeb($0) ? $0 : nil } : nil
                        items.append(Link(title: title, subtitle: item["subtitle"] as? String ?? "",
                                          emoji: item["emoji"] as? String ?? "", image: photo, url: target))
                    }
                    // A rich card has no items. Open the whole post instead.
                    if state["items"] == nil, let title = state["title"] as? String, !title.isEmpty, let page {
                        items.append(Link(title: title, subtitle: state["subtitle"] as? String ?? "", url: page))
                    }
                }
            }
            if items.isEmpty, let page {
                items.append(Link(title: post["title"] as? String ?? "Open in ChatGPT", url: page))
            }
            found += items
        }
        return found
    }
}

struct Message: Identifiable, Equatable {
    let id: String
    let request: String?
    let parent: String?
    let text: String
    let mine: Bool
    let date: Date
    let picture: Bool
    // Dot's contextual UI: choice buttons, and tappable lists, carousels or cards.
    let options: [String]
    let links: [Link]

    init?(_ object: Dict, room: Room) {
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
        links = mine ? [] : Link.parse(content["attachments"] as? [Dict] ?? [])
    }
}

actor DotService {
    private let session: URLSession
    private var bound: Room?
    private var reading: (login: Login, room: Room, at: Date)?
    init() {
        let c = URLSessionConfiguration.ephemeral
        #if DOT_TEST
        c.protocolClasses = [FakeServer.self]
        #endif
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.urlCredentialStorage = nil
        c.timeoutIntervalForRequest = 16
        c.timeoutIntervalForResource = 45
        session = URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
    }
    private func fetch(_ login: Login, _ path: String, body: Data? = nil,
                       type: String = "application/json") async throws -> Dict {
        let url = URL(string: "https://chatgpt.com/backend-api/" + path)!
        var q = URLRequest(url: url)
        q.setValue(login.authorization, forHTTPHeaderField: "Authorization")
        q.setValue(login.account, forHTTPHeaderField: "ChatGPT-Account-Id")
        q.setValue("dot_helper/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        q.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            q.httpMethod = "POST"
            q.setValue(type, forHTTPHeaderField: "Content-Type")
            q.httpBody = body
        }
        let response: (Data, URLResponse)
        do { response = try await session.data(for: q) } catch { throw DotError.offline }
        guard let http = response.1 as? HTTPURLResponse else { throw DotError.offline }
        guard (200..<300).contains(http.statusCode) else { throw DotError.status(http.statusCode) }
        guard let data = try? JSONSerialization.jsonObject(with: response.0) as? Dict else { throw DotError.protocolError }
        return data
    }
    private func connect() async throws -> (Login, Room) {
        var login = try await Login.current()
        let primary: Dict
        do { primary = try await fetch(login, "tbo/primary") }
        catch DotError.status(401) {
            reading = nil
            login = try await Login.current(refresh: true)
            do { primary = try await fetch(login, "tbo/primary") }
            catch DotError.status(401) { throw DotError.login }
        }
        guard let profile = primary["profile"] as? Dict,
              let id = profile["messaging_room_id"] as? String, Room.validID(id),
              profile["scope"] as? String != "shared" else { throw DotError.unavailable }
        let details = try await fetch(login, "messaging/rooms/\(id)")
        let room = try Room.verify(profile, details, viewers: [login.personal, login.member].compactMap { $0 })
        if let bound, bound.id != room.id || bound.viewer != room.viewer || bound.author != room.author { throw DotError.account }
        bound = room
        reading = (login, room, Date())
        return (login, room)
    }
    private func page(_ login: Login, _ room: Room) async throws -> [Message] {
        let json = try await fetch(login, "messaging/rooms/\(room.id)/messages?limit=20")
        guard let rows = json["items"] as? [Dict] else { throw DotError.protocolError }
        return rows.compactMap { Message($0, room: room) }.sorted { $0.date < $1.date }
    }
    func primary() async throws -> Room {
        if let cached = reading, Date().timeIntervalSince(cached.at) < 45 { return cached.room }
        return try await connect().1
    }

    func history() async throws -> (Room, [Message]) {
        // Sending always rechecks ownership. Coalesce reads during an active conversation.
        if let cached = reading, Date().timeIntervalSince(cached.at) < 45 {
            do { return (cached.room, try await page(cached.login, cached.room)) }
            catch { if !Task.isCancelled { reading = nil }; throw error }
        }
        let (login, room) = try await connect()
        return (room, try await page(login, room))
    }
    func send(_ note: Note, screenshot: Data?, reply: String? = nil) async throws -> (Room, Message) {
        let (login, room) = try await connect()
        let base = "messaging/rooms/\(room.id)"
        var files = [[String: String]]()
        if let data = screenshot {
            guard !data.isEmpty, data.count <= 20 * 1024 * 1024 else { throw DotError.upload }
            let b = UUID().uuidString
            var payload = Data("--\(b)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"Screen.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
            payload.append(data)
            payload.append(Data("\r\n--\(b)--\r\n".utf8))
            let file = try await fetch(login, base + "/files", body: payload, type: "multipart/form-data; boundary=\(b)")
            guard let id = file["id"] as? String, !id.isEmpty else { throw DotError.upload }
            files.append(["type":"file", "file_id":id])
        }
        let content: Dict = ["text": note.body, "attachments": files]
        var json: Dict = ["content": content, "request_id": note.id, "idempotency_token": note.id]
        if let reply { json["reply_to"] = ["message_id": reply] }
        let payload = try JSONSerialization.data(withJSONObject: json)
        var postError: Error?
        var ack: Message?
        do { ack = Message(try await fetch(login, base + "/messages", body: payload), room: room) }
        catch { postError = error }
        if let ack, ack.mine, ack.request == note.id, screenshot == nil || ack.picture { return (room, ack) }
        if let rows = try? await page(login, room) {
            if let found = rows.first(where: { $0.mine && $0.request == note.id && (screenshot == nil || $0.picture) }) {
                return (room, found)
            }
            if let cause = postError as? DotError, case let .status(code) = cause, (400..<500).contains(code) {
                throw code == 401 ? DotError.login : cause
            }
        }
        throw DotError.unconfirmed
    }
}
