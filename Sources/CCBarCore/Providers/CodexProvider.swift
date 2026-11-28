import Foundation

/// OpenAI Codex（ChatGPT 订阅）
///
/// - 凭据：~/.codex/auth.json（tokens.id_token / access_token / refresh_token / account_id）
/// - 额度：GET https://chatgpt.com/backend-api/wham/usage
/// - 身份：id_token 中的 email / chatgpt_plan_type / chatgpt_account_id
///
/// 本地存储格式：auth.json 原样保存
public final class CodexProvider: UsageProvider, @unchecked Sendable {
    public let id = ProviderID.codex

    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")!
    static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    static let userAgent = "cc-bar/\(AppInfo.version)"

    public init() {}

    var authFile: URL { Paths.codexHome.appendingPathComponent("auth.json") }

    // MARK: - 凭据

    public func readLive() -> Credential? {
        guard let data = try? Data(contentsOf: authFile), let json = data.jsonObject(),
              let tokens = J.dict(json["tokens"]), J.string(tokens["access_token"]) != nil else { return nil }
        return Credential(json: json)
    }

    public func activate(_ credential: Credential) throws {
        guard J.dict(credential.json["tokens"]) != nil else { throw ProviderError.invalidCredential("缺少 tokens") }
        let data = try JSONSerialization.data(withJSONObject: credential.json,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try Paths.atomicWrite(data, to: authFile, permissions: 0o600)
    }

    public func fingerprint(_ credential: Credential) -> String {
        J.string(J.dict(credential.json["tokens"])?["refresh_token"]) ?? ""
    }

    // MARK: - 身份

    public func identify(_ credential: Credential) async throws -> AccountIdentity {
        let tokens = J.dict(credential.json["tokens"]) ?? [:]
        let idClaims = JWT.payload(J.string(tokens["id_token"]) ?? "") ?? [:]
        let accessClaims = JWT.payload(J.string(tokens["access_token"]) ?? "") ?? [:]
        let auth = J.dict(idClaims["https://api.openai.com/auth"]) ?? J.dict(accessClaims["https://api.openai.com/auth"]) ?? [:]
        let profile = J.dict(accessClaims["https://api.openai.com/profile"]) ?? [:]

        let userID = J.string(auth["chatgpt_user_id"]) ?? J.string(auth["user_id"]) ?? J.string(idClaims["sub"]) ?? "-"
        let accountID = J.string(tokens["account_id"]) ?? J.string(auth["chatgpt_account_id"]) ?? "-"
        guard userID != "-" || accountID != "-" else { throw ProviderError.invalidCredential("无法解析 id_token") }
        return AccountIdentity(
            identity: "\(userID):\(accountID)",
            email: J.string(idClaims["email"]) ?? J.string(profile["email"]),
            plan: Self.planName(J.string(auth["chatgpt_plan_type"]))
        )
    }

    static func planName(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "plus": return "Plus"
        case "pro": return "Pro"
        case "team": return "Team"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        case "edu": return "Edu"
        case "free": return "Free"
        default: return raw.capitalized
        }
    }

    // MARK: - 额度

    public func fetchUsage(_ credential: Credential, isLive: Bool) async throws -> (UsageSnapshot, Credential?) {
        var json = credential.json
        var refreshed: Credential?

        // 当前账号：优先使用 Codex CLI 可能已经刷新过的 auth.json
        if isLive, let live = readLive(), fingerprint(live) != fingerprint(credential) {
            json = live.json
            refreshed = live
        }

        var tokens = J.dict(json["tokens"]) ?? [:]
        if let exp = JWT.expiry(J.string(tokens["access_token"]) ?? ""), exp.timeIntervalSinceNow < 300 {
            tokens = try await refresh(tokens: tokens)
            json["tokens"] = tokens
            json["last_refresh"] = ISO8601DateFormatter().string(from: Date())
            refreshed = Credential(json: json)
            if isLive, let refreshed { try? activate(refreshed) }
        }

        guard J.string(tokens["access_token"]) != nil else { throw ProviderError.notLoggedIn }
        func headers(_ tokens: [String: Any]) -> [String: String] {
            var h = ["Authorization": "Bearer \(J.string(tokens["access_token"]) ?? "")", "User-Agent": Self.userAgent]
            if let accountID = J.string(tokens["account_id"]) { h["ChatGPT-Account-Id"] = accountID }
            return h
        }
        let usage: [String: Any]
        do {
            usage = try await HTTP.json(Self.usageURL, headers: headers(tokens))
        } catch let error as HTTPError where error.statusCode == 401 {
            // access token 被提前作废：刷新一次再试，仍然 401 说明这份登录已失效
            tokens = try await refresh(tokens: tokens)
            json["tokens"] = tokens
            json["last_refresh"] = ISO8601DateFormatter().string(from: Date())
            refreshed = Credential(json: json)
            if isLive, let refreshed { try? activate(refreshed) }
            do {
                usage = try await HTTP.json(Self.usageURL, headers: headers(tokens))
            } catch let error as HTTPError where error.statusCode == 401 {
                throw ProviderError.loginExpired("刷新后仍返回 401")
            }
        }

        var snapshot = Self.parseUsage(usage)
        snapshot.email = J.string(usage["email"])
        return (snapshot, refreshed)
    }

    private func refresh(tokens: [String: Any]) async throws -> [String: Any] {
        guard let refreshToken = J.string(tokens["refresh_token"]) else {
            throw ProviderError.refreshFailed("缺少 refresh token")
        }
        do {
            let resp = try await HTTP.json(Self.tokenURL, method: "POST", headers: ["User-Agent": Self.userAgent], jsonBody: [
                "client_id": Self.clientID,
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "scope": "openid profile email",
            ])
            var updated = tokens
            for key in ["id_token", "access_token", "refresh_token"] {
                if let v = J.string(resp[key]) { updated[key] = v }
            }
            return updated
        } catch {
            throw ProviderError.classifyRefresh(error)
        }
    }

    // MARK: - 隔离登录

    /// `codex login` 会先吊销当前已登录账号的 token 再登录（clear_existing_auth_before_login），
    /// 所以新增账号时用一个空的 CODEX_HOME 登录，完全不碰 ~/.codex/auth.json
    public func isolatedLoginCommand(dir: URL) -> (env: [String: String], command: String)? {
        (["CODEX_HOME": dir.path], "codex login -c cli_auth_credentials_store=file")
    }

    public func readIsolated(dir: URL) -> Credential? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("auth.json")), let json = data.jsonObject(),
              let tokens = J.dict(json["tokens"]), J.string(tokens["refresh_token"]) != nil else { return nil }
        return Credential(json: json)
    }

    public func cleanupIsolated(dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    static func window(_ raw: Any?, id: String, title: String? = nil) -> RateWindow? {
        guard let w = J.dict(raw), let used = J.double(w["used_percent"]) else { return nil }
        let seconds = J.double(w["limit_window_seconds"])
        var reset = J.date(w["reset_at"])
        if reset == nil, let after = J.double(w["reset_after_seconds"]) { reset = Date().addingTimeInterval(after) }
        return RateWindow(id: id, title: title ?? Format.windowTitle(seconds: seconds), usedPercent: used,
                          resetsAt: reset, windowSeconds: seconds)
    }

    static func parseUsage(_ json: [String: Any]) -> UsageSnapshot {
        var sections: [UsageSection] = []
        let rate = J.dict(json["rate_limit"]) ?? [:]
        let main = [window(rate["primary_window"], id: "primary"), window(rate["secondary_window"], id: "secondary")]
            .compactMap { $0 }
        sections.append(UsageSection(id: "codex", windows: main))

        if let review = J.dict(json["code_review_rate_limit"]) {
            let ws = [window(review["primary_window"], id: "review-primary"), window(review["secondary_window"], id: "review-secondary")]
                .compactMap { $0 }
            if !ws.isEmpty { sections.append(UsageSection(id: "review", title: "代码审查", windows: ws)) }
        }
        if let extra = J.array(json["additional_rate_limits"]) {
            for (i, item) in extra.enumerated() {
                guard let d = J.dict(item) else { continue }
                let name = J.string(d["limit_name"]) ?? J.string(d["name"]) ?? "附加额度 \(i + 1)"
                let r = J.dict(d["rate_limit"]) ?? d
                let ws = [window(r["primary_window"], id: "extra\(i)-p"), window(r["secondary_window"], id: "extra\(i)-s")]
                    .compactMap { $0 }
                if !ws.isEmpty { sections.append(UsageSection(id: "extra\(i)", title: name, windows: ws)) }
            }
        }

        var notes: [String] = []
        if let credits = J.dict(json["credits"]) {
            if J.bool(credits["unlimited"]) == true {
                notes.append("Credits：无限")
            } else if J.bool(credits["has_credits"]) == true, let balance = J.double(credits["balance"]) {
                notes.append("Credits 余额：\(String(format: "%.2f", balance))")
            }
        }
        if J.bool(rate["limit_reached"]) == true { notes.append("⚠️ 已达到额度上限") }
        return UsageSnapshot(sections: sections, plan: planName(J.string(json["plan_type"])), notes: notes)
    }
}
