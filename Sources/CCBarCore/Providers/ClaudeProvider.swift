import CryptoKit
import Foundation

/// Claude Code（claude.ai 订阅）
///
/// - 凭据：钥匙串 `Claude Code-credentials`（或 ~/.claude/.credentials.json），账号信息在 ~/.claude.json 的 `oauthAccount`
/// - 额度：GET https://api.anthropic.com/api/oauth/usage
/// - 身份：GET https://api.anthropic.com/api/oauth/profile
///
/// 本地存储格式：`{"claudeAiOauth": {...}, "oauthAccount": {...}}`
public final class ClaudeProvider: UsageProvider, @unchecked Sendable {
    public let id = ProviderID.claude

    static let keychainService = "Claude Code-credentials"
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let tokenURLs = [
        "https://platform.claude.com/v1/oauth/token",
        "https://console.anthropic.com/v1/oauth/token",
    ]
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!
    static let userAgent = "cc-bar/\(AppInfo.version)"

    private let identityCache = LockedCache<String, AccountIdentity>()

    public init() {}

    // MARK: - 凭据读写

    private var credentialsFile: URL? {
        Paths.claudeConfigDirs
            .map { $0.appendingPathComponent(".credentials.json") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// 读取原始的 CLI 凭据 JSON（钥匙串优先）
    private func readLiveRaw() -> [String: Any]? {
        if let raw = Keychain.read(service: Self.keychainService), let obj = Data(raw.utf8).jsonObject() {
            return obj
        }
        if let file = credentialsFile, let data = try? Data(contentsOf: file), let obj = data.jsonObject() {
            return obj
        }
        return nil
    }

    private func readOAuthAccount() -> [String: Any]? {
        guard let data = try? Data(contentsOf: Paths.claudeGlobalConfig) else { return nil }
        return J.dict(data.jsonObject()?["oauthAccount"])
    }

    public func readLive() -> Credential? {
        guard let raw = readLiveRaw(), let oauth = J.dict(raw["claudeAiOauth"]),
              J.string(oauth["accessToken"]) != nil else { return nil }
        var blob: [String: Any] = ["claudeAiOauth": oauth]
        if let account = readOAuthAccount() { blob["oauthAccount"] = account }
        return Credential(json: blob)
    }

    public func activate(_ credential: Credential) throws {
        let blob = credential.json
        guard let oauth = J.dict(blob["claudeAiOauth"]) else {
            throw ProviderError.invalidCredential("缺少 claudeAiOauth")
        }
        try writeLiveOAuth(oauth)

        // 同步 ~/.claude.json 中的账号信息（Claude Code 用它显示当前账号）
        if let account = J.dict(blob["oauthAccount"]) {
            let url = Paths.claudeGlobalConfig
            var config = (try? Data(contentsOf: url))?.jsonObject() ?? [:]
            config["oauthAccount"] = account
            if let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes]) {
                try Paths.atomicWrite(data, to: url, permissions: 0o600)
            }
        }
    }

    /// 只替换 claudeAiOauth，保留其它字段（例如 MCP 服务器的 OAuth token）
    private func writeLiveOAuth(_ oauth: [String: Any]) throws {
        var raw = readLiveRaw() ?? [:]
        raw["claudeAiOauth"] = oauth
        guard let data = try? JSONSerialization.data(withJSONObject: raw, options: [.withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return }
        if let file = credentialsFile, Keychain.read(service: Self.keychainService) == nil {
            try Paths.atomicWrite(data, to: file, permissions: 0o600)
            return
        }
        let account = Keychain.account(service: Self.keychainService) ?? NSUserName()
        try Keychain.write(service: Self.keychainService, account: account, value: text)
    }

    public func fingerprint(_ credential: Credential) -> String {
        J.string(J.dict(credential.json["claudeAiOauth"])?["refreshToken"]) ?? ""
    }

    // MARK: - 隔离登录

    /// 设置了 `CLAUDE_SECURESTORAGE_CONFIG_DIR` 时，Claude Code 把凭据存到
    /// `Claude Code-credentials-<sha256(目录) 前 8 位>`，与默认登录完全分开
    static func isolatedService(dir: URL) -> String {
        let digest = SHA256.hash(data: Data(dir.path.precomposedStringWithCanonicalMapping.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(keychainService)-\(hex.prefix(8))"
    }

    public func isolatedLoginCommand(dir: URL) -> (env: [String: String], command: String)? {
        (["CLAUDE_CONFIG_DIR": dir.path, "CLAUDE_SECURESTORAGE_CONFIG_DIR": dir.path], "claude auth login")
    }

    public func readIsolated(dir: URL) -> Credential? {
        var raw: [String: Any]?
        if let text = Keychain.read(service: Self.isolatedService(dir: dir)) { raw = Data(text.utf8).jsonObject() }
        if raw == nil, let data = try? Data(contentsOf: dir.appendingPathComponent(".credentials.json")) {
            raw = data.jsonObject()
        }
        guard let oauth = J.dict(raw?["claudeAiOauth"]), J.string(oauth["refreshToken"]) != nil else { return nil }
        var blob: [String: Any] = ["claudeAiOauth": oauth]
        if let data = try? Data(contentsOf: dir.appendingPathComponent(".claude.json")),
           let account = J.dict(data.jsonObject()?["oauthAccount"]) {
            blob["oauthAccount"] = account
        }
        return Credential(json: blob)
    }

    public func cleanupIsolated(dir: URL) {
        let service = Self.isolatedService(dir: dir)
        if let account = Keychain.account(service: service) { Keychain.delete(service: service, account: account) }
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - 身份

    public func identify(_ credential: Credential) async throws -> AccountIdentity {
        let blob = credential.json
        let oauth = J.dict(blob["claudeAiOauth"]) ?? [:]
        let token = J.string(oauth["accessToken"]) ?? ""
        if let cached = identityCache[token] { return cached }

        let fallbackPlan = Self.planName(subscription: J.string(oauth["subscriptionType"]),
                                         tier: J.string(oauth["rateLimitTier"]))
        do {
            let profile = try await HTTP.json(Self.profileURL, headers: headers(token: token))
            let account = J.dict(profile["account"]) ?? [:]
            let org = J.dict(profile["organization"]) ?? [:]
            guard let uuid = J.string(account["uuid"]) else { throw ProviderError.invalidCredential("profile 缺少 uuid") }
            let plan = Self.planName(orgType: J.string(org["organization_type"]),
                                     tier: J.string(org["rate_limit_tier"])) ?? fallbackPlan
            let identity = AccountIdentity(
                identity: "\(uuid):\(J.string(org["uuid"]) ?? "-")",
                email: J.string(account["email"]) ?? J.string(account["email_address"]),
                plan: plan
            )
            identityCache[token] = identity
            return identity
        } catch {
            // 离线或 token 过期时，退回 ~/.claude.json 中的信息
            if let acc = J.dict(blob["oauthAccount"]), let uuid = J.string(acc["accountUuid"]) {
                return AccountIdentity(
                    identity: "\(uuid):\(J.string(acc["organizationUuid"]) ?? "-")",
                    email: J.string(acc["emailAddress"]),
                    plan: fallbackPlan
                )
            }
            throw error
        }
    }

    /// 根据 profile 生成可写回 ~/.claude.json 的 oauthAccount（当本地信息与 token 不匹配时使用）
    public func oauthAccount(for credential: Credential) async -> [String: Any]? {
        let oauth = J.dict(credential.json["claudeAiOauth"]) ?? [:]
        guard let token = J.string(oauth["accessToken"]),
              let profile = try? await HTTP.json(Self.profileURL, headers: headers(token: token)) else { return nil }
        let account = J.dict(profile["account"]) ?? [:]
        let org = J.dict(profile["organization"]) ?? [:]
        var out: [String: Any] = [:]
        out["accountUuid"] = account["uuid"]
        out["emailAddress"] = account["email"]
        out["displayName"] = account["display_name"]
        out["fullName"] = account["full_name"]
        out["accountCreatedAt"] = account["created_at"]
        out["organizationUuid"] = org["uuid"]
        out["organizationName"] = org["name"]
        out["organizationType"] = org["organization_type"]
        out["billingType"] = org["billing_type"]
        out["organizationRateLimitTier"] = org["rate_limit_tier"]
        out["hasExtraUsageEnabled"] = org["has_extra_usage_enabled"]
        out["subscriptionCreatedAt"] = org["subscription_created_at"]
        return out
    }

    static func planName(orgType: String? = nil, subscription: String? = nil, tier: String?) -> String? {
        let tier = tier?.lowercased() ?? ""
        if tier.contains("max_20x") || tier.contains("20x") { return "Max 20x" }
        if tier.contains("max_5x") || tier.contains("5x") { return "Max 5x" }
        switch (orgType ?? subscription ?? "").lowercased() {
        case "claude_max", "max": return "Max"
        case "claude_pro", "pro": return "Pro"
        case "claude_team", "team": return "Team"
        case "claude_enterprise", "enterprise": return "Enterprise"
        case "": return nil
        case let other: return other.replacingOccurrences(of: "claude_", with: "").capitalized
        }
    }

    // MARK: - 额度

    private func headers(token: String) -> [String: String] {
        [
            "Authorization": "Bearer \(token)",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": Self.userAgent,
        ]
    }

    public func fetchUsage(_ credential: Credential, isLive: Bool) async throws -> (UsageSnapshot, Credential?) {
        var blob = credential.json
        var oauth = J.dict(blob["claudeAiOauth"]) ?? [:]
        var refreshed: Credential?

        // 当前账号：先看 Claude Code 是否已经刷新过
        if isLive, let live = readLive(), let liveOAuth = J.dict(live.json["claudeAiOauth"]),
           J.string(liveOAuth["accessToken"]) != J.string(oauth["accessToken"]) {
            oauth = liveOAuth
            blob["claudeAiOauth"] = oauth
            refreshed = Credential(json: blob)
        }

        let expiresAt = J.date(oauth["expiresAt"]) ?? .distantFuture
        if expiresAt.timeIntervalSinceNow < 120 {
            oauth = try await refresh(oauth: oauth, isLive: isLive)
            blob["claudeAiOauth"] = oauth
            refreshed = Credential(json: blob)
        }

        guard let token = J.string(oauth["accessToken"]) else { throw ProviderError.notLoggedIn }
        let json: [String: Any]
        do {
            json = try await HTTP.json(Self.usageURL, headers: headers(token: token))
        } catch let error as HTTPError where error.statusCode == 401 {
            oauth = try await refresh(oauth: oauth, isLive: isLive)
            blob["claudeAiOauth"] = oauth
            refreshed = Credential(json: blob)
            do {
                json = try await HTTP.json(Self.usageURL, headers: headers(token: J.string(oauth["accessToken"]) ?? ""))
            } catch let error as HTTPError where error.statusCode == 401 {
                throw ProviderError.loginExpired("刷新后仍返回 401")
            }
        }

        var snapshot = Self.parseUsage(json)
        snapshot.plan = Self.planName(subscription: J.string(oauth["subscriptionType"]), tier: J.string(oauth["rateLimitTier"]))
        if let acc = J.dict(blob["oauthAccount"]) { snapshot.email = J.string(acc["emailAddress"]) }
        return (snapshot, refreshed)
    }

    private func refresh(oauth: [String: Any], isLive: Bool) async throws -> [String: Any] {
        guard let refreshToken = J.string(oauth["refreshToken"]) else {
            throw ProviderError.refreshFailed("缺少 refresh token")
        }
        var lastError: Error = ProviderError.refreshFailed("未知错误")
        for urlString in Self.tokenURLs {
            do {
                let resp = try await HTTP.json(
                    URL(string: urlString)!, method: "POST",
                    headers: ["User-Agent": Self.userAgent],
                    jsonBody: ["grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": Self.clientID]
                )
                guard let access = J.string(resp["access_token"]) else { throw HTTPError.invalidResponse }
                var updated = oauth
                updated["accessToken"] = access
                if let newRefresh = J.string(resp["refresh_token"]) { updated["refreshToken"] = newRefresh }
                let expiresIn = J.double(resp["expires_in"]) ?? 28800
                updated["expiresAt"] = Int64((Date().timeIntervalSince1970 + expiresIn) * 1000)
                if let scope = J.string(resp["scope"]) {
                    updated["scopes"] = scope.split(separator: " ").map(String.init)
                }
                // 当前账号刷新后必须立即写回，否则 Claude Code 手里的旧 refresh token 会失效
                if isLive { try? writeLiveOAuth(updated) }
                return updated
            } catch let error as HTTPError {
                lastError = error
                if let code = error.statusCode, (400..<500).contains(code), code != 404 { break }
            } catch {
                lastError = error
            }
        }
        throw ProviderError.classifyRefresh(lastError)
    }

    static func parseUsage(_ json: [String: Any]) -> UsageSnapshot {
        var windows: [RateWindow] = []
        func add(_ key: String, _ title: String, _ seconds: TimeInterval) {
            guard let w = J.dict(json[key]), let util = J.double(w["utilization"]) else { return }
            windows.append(RateWindow(id: key, title: title, usedPercent: util,
                                      resetsAt: J.date(w["resets_at"]), windowSeconds: seconds))
        }
        add("five_hour", "5 小时", 5 * 3600)
        add("seven_day", "本周", 7 * 86400)
        add("seven_day_opus", "Opus · 本周", 7 * 86400)
        add("seven_day_sonnet", "Sonnet · 本周", 7 * 86400)

        var notes: [String] = []
        if let extra = J.dict(json["extra_usage"]), J.bool(extra["is_enabled"]) == true {
            let decimals = Double(J.int(extra["decimal_places"]) ?? 2)
            let scale = pow(10, decimals)
            let used = (J.double(extra["used_credits"]) ?? 0) / scale
            if let limit = J.double(extra["monthly_limit"]), limit > 0 {
                windows.append(RateWindow(id: "extra_usage", title: "额外用量 · 本月",
                                          usedPercent: used / (limit / scale) * 100,
                                          note: "\(Format.usd(used)) / \(Format.usd(limit / scale))"))
            } else {
                notes.append("额外用量已开启 · 本月 \(Format.usd(used))")
            }
        }
        return UsageSnapshot(sections: [UsageSection(id: "claude", windows: windows)], notes: notes)
    }
}
