import Foundation

// A non-network URLProtocol verifies multipart upload, message payload, and confirmation.
final class FakeServer: URLProtocol {
    static var paths = [String]()
    static var missingAck = false
    static var noAttachment = false
    static let room = "1234567890abcdef1234567890abcdef"
    static var requestID = ""
    static var includeFile = true
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        precondition(url.host == "chatgpt.com")
        let member = ["account_user_id": "viewer"]
        let dot = ["aeon_id": "dot", "account_user_id": "agent"]
        let path = url.lastPathComponent
        Self.paths.append(path)
        var row: Dict = [:]
        switch path {
        case "primary": row = ["profile": ["messaging_room_id": Self.room, "id": "dot"]]
        case Self.room: row = ["id": Self.room, "aeon_id": "dot", "members": [member, dot], "membership_status": "active"]
        case "files":
            precondition(request.httpMethod == "POST" && Self.includeFile)
            let body = String(decoding: read(), as: UTF8.self)
            precondition(body.contains("Content-Type: image/jpeg") && body.contains("Image bytes"))
            row = ["id": "uploaded"]
        case "messages":
            if request.httpMethod == "POST" {
                let data = try! JSONSerialization.jsonObject(with: read()) as! Dict
                precondition(data["request_id"] as? String == Self.requestID)
                precondition(data["idempotency_token"] as? String == Self.requestID)
                let content = data["content"] as! Dict
                precondition((content["text"] as! String).hasPrefix("[Background · "))
                let files = content["attachments"] as! [[String:String]]
                precondition(files == (Self.includeFile ? [["file_id": "uploaded", "type": "file"]] : []))
                row = ["request_id": Self.missingAck ? "different" : Self.requestID, "id": "out",
                       "role": "user", "account_user_id": "viewer", "created_at": "2026-11-10T22:00:00Z",
                       "content": Self.noAttachment ? [:] : content]
            } else { row = ["items": []] }
        default: fatalError("Unexpected request")
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: row))
        client?.urlProtocolDidFinishLoading(self)
    }
    private func read() -> Data {
        if let data = request.httpBody { return data }
        let stream = request.httpBodyStream!
        stream.open()
        defer { stream.close() }
        var data = Data(), buf = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }
}

@main struct TransportTest {
    static func main() async throws {
        let client = DotService()
        let primary = try await client.primary()
        precondition(primary.dot == "dot" && FakeServer.paths == ["primary", FakeServer.room])
        print("Passed primary Dot lookup without sending a note or reading messages.")
        for (image, badID, missing) in [(true,false,false), (false,false,false), (true,true,false), (true,false,true)] {
            let note = Note(text: "Check")
            FakeServer.requestID = note.id
            FakeServer.includeFile = image
            FakeServer.missingAck = badID
            FakeServer.noAttachment = missing
            FakeServer.paths = []
            do {
                let (_, message) = try await client.send(note, screenshot: image ? Data("Image bytes".utf8) : nil)
                precondition(!badID && !missing && message.mine && message.picture == image)
            } catch DotError.unconfirmed { precondition(badID || missing) }
            precondition(FakeServer.paths.contains("files") == image)
        }
        print("Passed offline message and photo upload, text-only send, wrong acknowledgment and missing attachment.")
    }
}
