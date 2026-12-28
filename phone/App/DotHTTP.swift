import Foundation

/// What can go wrong between the stop press and Dot's reply. `message` is what the card shows.
/// The first eight cases are dot-helper's; the rest belong to the phone's own steps.
enum DotError: Error, Equatable {
    case login, unavailable, account, offline, upload, unconfirmed, status(Int), protocolError
    case noKey, transcription(String), noSpeech, audio, tooLong, deviceCodeOff, deviceCodeExpired
    /// The Keychain cannot be read right now (not unlocked since the restart). Temporary.
    case locked
    /// The Keychain refused to store the sign-in.
    case keychain
    /// The run was stopped (background time ran out). Nothing is wrong; it can be resumed.
    case interrupted
    /// The card's request can no longer be found in the app's own state.
    case stateLost

    var message: String {
        switch self {
        case .login: "Not signed in. Open Dot Phone and sign in with ChatGPT."
        case .unavailable: "Check your primary Dot in ChatGPT."
        case .account: "Couldn’t verify your private Dot. Check your account."
        case .offline: "Can’t reach Dot. Check your connection."
        case .upload: "Screenshot upload failed. Your note wasn’t sent."
        case .unconfirmed: "Delivery uncertain. Check Dot before retrying."
        case .status(let code): "Dot is unavailable (\(code)). Try again."
        case .protocolError: "Dot answered in a form this app does not understand."
        case .noKey: "No OpenAI API key. Open Dot Phone and paste one."
        case .transcription(let why): "Transcription failed: \(why)."
        case .noSpeech: "No speech was recognised. Nothing was sent."
        case .audio: "The recording could not be read."
        case .tooLong: "The recording is too long to transcribe (25 MB limit)."
        case .deviceCodeOff: "Device-code sign-in is not enabled for this account (ChatGPT security settings)."
        case .deviceCodeExpired: "The code expired. Start again."
        case .locked: "Unlock the phone once after a restart, then retry."
        case .keychain: "The sign-in could not be saved on this phone. Sign in again."
        case .interrupted: "Interrupted. Retry to carry on."
        case .stateLost: "This card lost track of its request. Check Dot in ChatGPT."
        }
    }

    /// Waiting longer will not help: the card says so instead of going on polling.
    var fatal: Bool { [.login, .account, .unavailable, .keychain].contains(self) }
    /// Sending again can never work: there is nothing to send.
    var hopeless: Bool { [.noSpeech, .audio, .tooLong].contains(self) }

    static func message(_ error: Error) -> String {
        (error as? DotError)?.message ?? "Unexpected error (\((error as NSError).code))."
    }
}

/// Every network call of the app goes through here, so every one is logged the same way:
/// a label, the status code, the time taken and byte counts. Never a header, a body or a URL.
enum DotHTTP {
    struct Reply: Sendable {
        let status: Int
        let data: Data
        var ok: Bool { (200..<300).contains(status) }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    /// As in dot-helper: nothing is cached or remembered, no cookies, and no redirect is followed.
    /// ONE session for everything, so the connections to chatgpt.com and api.openai.com that
    /// are opened at the start press are still open (HTTP/2, TLS done) at the stop press.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.urlCredentialStorage = nil
        c.timeoutIntervalForRequest = 16
        c.timeoutIntervalForResource = 300
        return URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
    }()

    /// Throws `DotError.offline` when no HTTP answer came back at all.
    static func send(_ request: URLRequest, label: String, slow: Bool = false, log: Bool = true) async throws -> Reply {
        let began = DotLog.nowMs()
        let sent = request.httpBody?.count ?? 0
        var request = request
        // The two uploads (audio, screenshot) may travel over a slow connection.
        request.timeoutInterval = slow ? 60 : 16
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            let reply = Reply(status: http.statusCode, data: data)
            if log {
                DotLog.line("net", "\(label) status=\(reply.status) ms=\(Int(DotLog.nowMs() - began)) sentBytes=\(sent) "
                    + "receivedBytes=\(data.count)\(reply.ok ? "" : " error=\(errorCode(data))")")
            }
            return reply
        } catch {
            if log {
                DotLog.line("net", "\(label) FAILED urlError=\((error as? URLError)?.code.rawValue ?? 0) "
                    + "ms=\(Int(DotLog.nowMs() - began)) sentBytes=\(sent)")
            }
            // Cancelled on purpose (the background task expired): not a network failure.
            throw Task.isCancelled || (error as? URLError)?.code == .cancelled ? DotError.interrupted : DotError.offline
        }
    }

    /// The only error codes that are ever logged or shown. Anything else a server sends,
    /// including every free-text message (which can quote part of a key), becomes "other".
    private static let knownCodes: Set<String> = [
        "invalid_grant", "invalid_client", "invalid_request", "invalid_request_error", "access_denied",
        "refresh_token_expired", "refresh_token_reused", "refresh_token_invalidated",
        "authorization_pending", "slow_down", "expired_token", "token_expired", "unauthorized",
        "invalid_api_key", "model_not_found", "insufficient_quota", "rate_limit_exceeded", "billing_not_active",
        "unsupported_file", "invalid_file_format", "file_too_large", "server_error", "not_found",
    ]

    static func errorCode(_ data: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "none" }
        let nested = json["error"] as? [String: Any]
        let found = (nested?["code"] as? String ?? nested?["type"] as? String
            ?? json["error"] as? String ?? json["code"] as? String ?? "none").lowercased()
        return found == "none" || knownCodes.contains(found) ? found : "other"
    }

    /// Opens (or keeps open) the connection to a host with a request that carries no secret
    /// and whose answer does not matter. Never throws.
    static func warm(_ url: String, label: String) async {
        var q = URLRequest(url: URL(string: url)!)
        q.httpMethod = "HEAD"
        _ = try? await send(q, label: label)
    }

    static func json(_ url: String, _ body: [String: Any]) -> URLRequest {
        var q = URLRequest(url: URL(string: url)!)
        q.httpMethod = "POST"
        q.setValue("application/json", forHTTPHeaderField: "Content-Type")
        q.setValue("application/json", forHTTPHeaderField: "Accept")
        q.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return q
    }
}
