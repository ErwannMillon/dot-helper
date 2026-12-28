import Foundation

/// The phone's own "Sign in with ChatGPT": the device-code flow of the Codex CLI. The phone
/// gets its own grant, so it never shares (and never invalidates) the Mac's refresh token.
///
/// Refresh tokens rotate and are single use. Therefore all refreshes go through this one actor,
/// at most one runs at a time, and the new pair is in the Keychain before anyone is handed the
/// new access token. Only the app's process touches these tokens (the Live Activity extension
/// never does), so one actor is the whole lock. The stored grant is read again before it is
/// replaced or removed, and only the grant a refresh started with is ever touched: a sign-out
/// or a new sign-in that happened meanwhile wins. What cannot be helped: a process killed
/// after the server rotated the token and before it was stored has to sign in again.
actor DotAuth {
    static let shared = DotAuth()

    static let issuer = "https://auth.openai.com"
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"      // the Codex CLI's public client
    static let verification = URL(string: issuer + "/codex/device")!
    private static let item = "chatgpt.tokens"

    /// What a request to Dot needs. Lives in memory only.
    struct Login: Sendable {
        let access: String
        let account: String
        let personal: String
        let member: String?
        var authorization: String { "Bearer " + access }
    }

    struct DeviceCode: Sendable, Equatable {
        let userCode: String
        let id: String
        let interval: Int
        let expires: Date
    }

    /// One Keychain item for both, so they can only ever be replaced together.
    private struct Tokens: Codable, Sendable {
        var access: String
        var refresh: String
    }

    private var refreshing: Task<(Tokens, replaced: String?), Error>?
    /// A rotated pair the Keychain refused to store. Used for this process's lifetime, and
    /// every later login tries to store it again.
    /// `replaces` is the refresh token it was rotated from: it only counts while that one is
    /// still what the Keychain holds.
    private var unsaved: (tokens: Tokens, replaces: String)?

    /// `locked` means "cannot tell right now", never "signed out".
    static var presence: DotKeychain.Presence { DotKeychain.load(item).presence }
    static var signedIn: Bool { presence == .present }

    /// nil = certainly signed out. Throws `locked` when the Keychain cannot be read.
    private static func stored() throws -> Tokens? {
        let found = DotKeychain.load(item)
        if found.presence == .locked { throw DotError.locked }
        return found.data.flatMap { try? JSONDecoder().decode(Tokens.self, from: $0) }
    }

    /// The ids Dot's service wants are claims of the access token (as dot-helper reads them).
    /// The server authenticates every request; nothing here is trusted for more than routing.
    private static func claims(_ access: String) -> (login: Login, expires: Date?)? {
        let parts = access.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var part = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        part += String(repeating: "=", count: (4 - part.count % 4) % 4)
        guard let payload = Data(base64Encoded: part),
              let claims = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let account = auth["chatgpt_account_id"] as? String, !account.isEmpty,
              let user = auth["chatgpt_user_id"] as? String, !user.isEmpty else { return nil }
        let expires = (claims["exp"] as? Double).map { Date(timeIntervalSince1970: $0) }
        return (Login(access: access, account: account, personal: user,
                      member: auth["chatgpt_account_user_id"] as? String), expires)
    }

    // MARK: Using the sign-in

    /// A login for one request. Refreshes first when the access token has under five minutes
    /// left, or when it is the one the server has just rejected (`rejected`, after a 401).
    func login(rejected: String? = nil) async throws -> Login {
        guard var tokens = try Self.stored() else {
            unsaved = nil
            throw DotError.login
        }
        if let kept = unsaved {
            // Still the grant that pair was rotated from: try once more to store it, and use it.
            unsaved = nil
            if kept.replaces == tokens.refresh {
                let status = Self.store(kept.tokens)
                DotLog.milestone("auth.persist.retry", "keychain=\(status)")
                if status != errSecSuccess { unsaved = kept }
                tokens = kept.tokens
            }
        }
        let expiring = Self.claims(tokens.access)?.expires.map { $0.timeIntervalSinceNow < 300 } ?? false
        if expiring || tokens.access == rejected { tokens = try await refresh() }
        guard let login = Self.claims(tokens.access)?.login else { throw DotError.login }
        return login
    }

    func signOut() {
        // A refresh still in flight finds the grant gone when it comes back and stores nothing.
        unsaved = nil
        DotKeychain.delete(Self.item)
        DotLog.line("auth.signedOut", "why=button (the tokens were removed from this phone; nothing was revoked)")
    }

    /// Everyone who needs a refresh while one is running waits for that same one.
    private func refresh() async throws -> Tokens {
        if let refreshing { return try await refreshing.value.0 }
        // Not a child of the caller: once the old refresh token is on its way to the server,
        // a cancelled caller must not stop the new one from being stored.
        let task = Task { try await Self.spend() }
        refreshing = task
        defer { refreshing = nil }
        let (tokens, replaced) = try await task.value
        if let replaced { unsaved = (tokens, replaced) }
        return tokens
    }

    /// Returns the pair to use; `replaced` is set (to the spent refresh token) only when the
    /// Keychain refused to store that pair.
    private static func spend() async throws -> (Tokens, replaced: String?) {
        guard let old = try stored() else { throw DotError.login }
        let began = DotLog.nowMs()
        let reply = try await DotHTTP.send(DotHTTP.json(issuer + "/oauth/token", [
            "client_id": clientID, "grant_type": "refresh_token", "refresh_token": old.refresh,
        ]), label: "auth.refresh")
        guard reply.ok else {
            let code = DotHTTP.errorCode(reply.data)
            let dead = reply.status == 401 || (reply.status == 400 && code == "invalid_grant")
                || ["refresh_token_expired", "refresh_token_reused", "refresh_token_invalidated"].contains(code)
            guard dead else { throw DotError.status(reply.status) }
            // Read again: only the grant that was refused is removed. If something else is
            // stored by now (a new sign-in), it is left alone and used.
            if let now = try stored(), now.refresh != old.refresh {
                DotLog.milestone("auth.refresh", "refused status=\(reply.status) error=\(code) for a grant that has been replaced; nothing removed")
                return (now, nil)
            }
            DotKeychain.delete(item)
            DotLog.milestone("auth.signedOut", "why=refreshRefused status=\(reply.status) error=\(code) (sign in again)")
            throw DotError.login
        }
        guard let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any] else {
            throw DotError.protocolError
        }
        // Each field is optional in the answer; a missing one keeps its old value.
        let fresh = Tokens(access: json["access_token"] as? String ?? old.access,
                           refresh: json["refresh_token"] as? String ?? old.refresh)
        // Read again before writing. Signed out meanwhile: store nothing. Another grant stored
        // meanwhile (a new sign-in): leave it alone and use it.
        guard let now = try stored() else {
            DotLog.milestone("auth.refresh", "discarded: signed out while the refresh was in flight")
            throw DotError.login
        }
        guard now.refresh == old.refresh else {
            DotLog.milestone("auth.refresh", "discarded: another sign-in replaced the grant meanwhile")
            return (now, nil)
        }
        // Stored BEFORE the new access token is handed to anyone; one more try if that fails.
        var status = store(fresh)
        if status != errSecSuccess { status = store(fresh) }
        let detail = "rotated=\(fresh.refresh != old.refresh) accessLength=\(fresh.access.count) "
            + "refreshLength=\(fresh.refresh.count) keychain=\(status) ms=\(Int(DotLog.nowMs() - began))"
        if status == errSecSuccess {
            DotLog.milestone("auth.refresh", "ok \(detail)")
        } else {
            DotLog.milestone("auth.refresh", "PERSIST_FAILED \(detail) (kept in memory for this process and stored again "
                + "at the next use; if the process ends first, sign in again)")
        }
        return (fresh, status == errSecSuccess ? nil : old.refresh)
    }

    private static func store(_ tokens: Tokens) -> OSStatus {
        guard let data = try? JSONEncoder().encode(tokens) else { return errSecParam }
        return DotKeychain.write(item, data)
    }

    // MARK: Signing in (from the app's main screen only)

    func requestCode() async throws -> DeviceCode {
        let reply = try await DotHTTP.send(
            DotHTTP.json(Self.issuer + "/api/accounts/deviceauth/usercode", ["client_id": Self.clientID]),
            label: "auth.device.usercode")
        if reply.status == 404 { throw DotError.deviceCodeOff }
        guard reply.ok else { throw DotError.status(reply.status) }
        guard let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any],
              let id = json["device_auth_id"] as? String, !id.isEmpty,
              let code = json["user_code"] as? String ?? json["usercode"] as? String, !code.isEmpty else {
            throw DotError.protocolError
        }
        // The interval arrives as text ("5"); accept a number too.
        let interval = (json["interval"] as? String).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            ?? json["interval"] as? Int ?? 5
        DotLog.line("auth.device.code", "codeLength=\(code.count) intervalS=\(interval) (valid for 15 minutes)")
        return DeviceCode(userCode: code, id: id, interval: max(1, interval), expires: Date().addingTimeInterval(15 * 60))
    }

    /// Polls until the owner has approved the code, then exchanges the result for tokens and
    /// stores them. Returns once signed in; throws on refusal, expiry or cancellation.
    func complete(_ code: DeviceCode) async throws {
        let poll = DotHTTP.json(Self.issuer + "/api/accounts/deviceauth/token",
                                ["device_auth_id": code.id, "user_code": code.userCode])
        var polls = 0
        var approved: [String: Any]?
        while approved == nil {
            try Task.checkCancellation()
            guard Date() < code.expires else { throw DotError.deviceCodeExpired }
            polls += 1
            // A poll that got no answer is simply tried again (the app may have been suspended
            // while the owner was typing the code in Safari). 403 and 404 mean "not yet".
            if let reply = try? await DotHTTP.send(poll, label: "auth.device.poll", log: false) {
                if reply.ok {
                    approved = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any]
                    guard approved != nil else { throw DotError.protocolError }
                    break
                }
                guard reply.status == 403 || reply.status == 404 else {
                    DotLog.line("auth.device.poll", "REFUSED status=\(reply.status) polls=\(polls)")
                    throw DotError.status(reply.status)
                }
            }
            try await Task.sleep(for: .seconds(code.interval))
        }
        DotLog.line("auth.device.poll", "approved polls=\(polls)")
        guard let authorization = approved?["authorization_code"] as? String,
              let verifier = approved?["code_verifier"] as? String else { throw DotError.protocolError }

        var q = URLRequest(url: URL(string: Self.issuer + "/oauth/token")!)
        q.httpMethod = "POST"
        q.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        q.httpBody = Data(Self.form([
            ("grant_type", "authorization_code"), ("client_id", Self.clientID), ("code", authorization),
            ("redirect_uri", Self.issuer + "/deviceauth/callback"), ("code_verifier", verifier),
        ]).utf8)
        let reply = try await DotHTTP.send(q, label: "auth.exchange")
        guard reply.ok else { throw DotError.status(reply.status) }
        guard let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any],
              let access = json["access_token"] as? String, let refresh = json["refresh_token"] as? String,
              let claims = Self.claims(access) else { throw DotError.protocolError }
        let saved = Self.store(Tokens(access: access, refresh: refresh))
        let hours = claims.expires.map { String(Int($0.timeIntervalSinceNow / 3600)) } ?? "unknown"
        DotLog.milestone("auth.signedIn", "accessLength=\(access.count) refreshLength=\(refresh.count) "
            + "accessValidHours=\(hours) hasMemberID=\(claims.login.member != nil) keychain=\(saved)")
        guard saved == errSecSuccess else { throw DotError.keychain }
        unsaved = nil
    }

    private static func form(_ fields: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
    }
}
