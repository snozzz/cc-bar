import Foundation

/// Google Antigravity（agy CLI / Antigravity Tools）
///
/// - 凭据：钥匙串 service=`gemini` account=`antigravity`，值为 `go-keyring-base64:<base64 JSON>`
/// - 额度：cloudcode-pa `v1internal:retrieveUserQuotaSummary`（分组 5 小时 / 每周）
///         + `v1internal:fetchAvailableModels`（每个模型剩余比例与重置时间）
/// - 也可从 Antigravity Tools（~/.antigravity_tools/accounts）导入已有账号
///
/// 本地存储格式：`{"token": {...}, "auth_method": "...", "id_token_email": "..."}`
public final class AntigravityProvider: UsageProvider, @unchecked Sendable {
    public let id = ProviderID.antigravity

    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"
    static let keyringPrefix = "go-keyring-base64:"
    static let hosts = ["https://daily-cloudcode-pa.googleapis.com", "https://cloudcode-pa.googleapis.com"]
    static let userAgent = "antigravity/cc-bar-\(AppInfo.version)"

    private let projectCache = LockedCache<String, (project: String?, plan: String?)>()

    public init() {}

    // MARK: - 凭据

    public func readLive() -> Credential? {
        guard let raw = Keychain.read(service: Self.keychainService, account: Self.keychainAccount) else { return nil }
        let jsonData: Data?
        if raw.hasPrefix(Self.keyringPrefix) {
            jsonData = Data(base64Encoded: String(raw.dropFirst(Self.keyringPrefix.count)))
        } else {
            jsonData = Data(raw.utf8)
        }
        guard let json = jsonData?.jsonObject(), J.dict(json["token"]) != nil else { return nil }
        return Credential(json: json)
    }

    public func activate(_ credential: Credential) throws {
        guard J.dict(credential.json["token"]) != nil,
              let data = try? JSONSerialization.data(withJSONObject: credential.json, options: [.withoutEscapingSlashes]) else {
            throw ProviderError.invalidCredential("缺少 token")
        }
        try Keychain.write(service: Self.keychainService, account: Self.keychainAccount,
                           value: Self.keyringPrefix + data.base64EncodedString())
    }

    public func fingerprint(_ credential: Credential) -> String {
        J.string(J.dict(credential.json["token"])?["refresh_token"]) ?? ""
    }

    /// 从 Antigravity Tools 读取可导入的账号
    public func importCandidates() -> [Credential] {
        let dir = Paths.antigravityToolsDir.appendingPathComponent("accounts")
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let json = (try? Data(contentsOf: url))?.jsonObject(),
                  let token = J.dict(json["token"]), let refresh = J.string(token["refresh_token"]) else { return nil }
            let expiry = J.date(token["expiry_timestamp"]) ?? Date.distantPast
            return Credential(json: [
                "token": [
                    "access_token": J.string(token["access_token"]) ?? "",
                    "token_type": "Bearer",
                    "refresh_token": refresh,
                    "expiry": Self.isoString(expiry),
                    "expires_in": J.int(token["expires_in"]) ?? 3599,
                ],
                "auth_method": "consumer",
                "id_token_email": J.string(json["email"]) ?? J.string(token["email"]) ?? "",
            ])
        }
    }

    static func isoString(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    // MARK: - Token

    /// 确保 access token 有效；Google 刷新不会轮换 refresh token，所以对当前账号也是安全的
    private func validToken(_ json: inout [String: Any], isLive: Bool) async throws -> (String, Bool) {
        var token = J.dict(json["token"]) ?? [:]
        let expiry = J.date(token["expiry"]) ?? .distantPast
        if let access = J.string(token["access_token"]), expiry.timeIntervalSinceNow > 120 {
            return (access, false)
        }
        guard let refresh = J.string(token["refresh_token"]) else { throw ProviderError.refreshFailed("缺少 refresh token") }
        let resp = try await Self.refreshRequest(refreshToken: refresh)
        guard let access = J.string(resp["access_token"]) else { throw ProviderError.refreshFailed("响应缺少 access_token") }
        let expiresIn = J.double(resp["expires_in"]) ?? 3599
        token["access_token"] = access
        token["expires_in"] = Int(expiresIn)
        token["expiry"] = Self.isoString(Date().addingTimeInterval(expiresIn))
        if let newRefresh = J.string(resp["refresh_token"]) { token["refresh_token"] = newRefresh }
        json["token"] = token
        if isLive, let cred = Credential(json: json) { try? activate(cred) }
        return (access, true)
    }

    /// 依次尝试 OAuth 客户端：先用上次验证可用的，不行再扫描本机 Antigravity 程序；记住第一个可用的
    static func refreshRequest(refreshToken: String) async throws -> [String: Any] {
        var tried = Set<AntigravityOAuthClient.Pair>()
        var lastError: Error = ProviderError.refreshFailed("未找到本机 Antigravity 安装（需要其 OAuth 客户端来刷新 token）")
        for phase in 0..<2 {
            let list = phase == 0 ? AntigravityOAuthClient.quickCandidates() : AntigravityOAuthClient.candidates()
            for client in list where !tried.contains(client) {
                tried.insert(client)
                do {
                    let resp = try await HTTP.form(URL(string: "https://oauth2.googleapis.com/token")!, fields: [
                        "client_id": client.id,
                        "client_secret": client.secret,
                        "refresh_token": refreshToken,
                        "grant_type": "refresh_token",
                    ])
                    AntigravityOAuthClient.remember(client)
                    return resp
                } catch let error as HTTPError {
                    lastError = error
                    // invalid_grant：refresh token 本身已失效，换客户端也没用
                    if case .status(_, let body) = error, body.contains("invalid_grant") {
                        throw ProviderError.refreshFailed("登录已失效，请重新登录该账号")
                    }
                    // 其它（invalid_client / unauthorized_client）：换下一个客户端
                } catch {
                    throw ProviderError.refreshFailed(error.localizedDescription)
                }
            }
        }
        throw ProviderError.refreshFailed(lastError.localizedDescription)
    }

    // MARK: - 身份

    public func identify(_ credential: Credential) async throws -> AccountIdentity {
        var json = credential.json
        if let email = J.string(json["id_token_email"]) {
            return AccountIdentity(identity: email.lowercased(), email: email, plan: nil)
        }
        let (token, _) = try await validToken(&json, isLive: false)
        let info = try await HTTP.json(URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!,
                                       headers: ["Authorization": "Bearer \(token)"])
        guard let email = J.string(info["email"]) else { throw ProviderError.invalidCredential("无法获取邮箱") }
        return AccountIdentity(identity: email.lowercased(), email: email, plan: nil)
    }

    // MARK: - 额度

    private func call(_ method: String, token: String, body: [String: Any]) async throws -> [String: Any] {
        var lastError: Error = HTTPError.invalidResponse
        for host in Self.hosts {
            do {
                return try await HTTP.json(URL(string: "\(host)/v1internal:\(method)")!, method: "POST",
                                           headers: ["Authorization": "Bearer \(token)", "User-Agent": Self.userAgent],
                                           jsonBody: body)
            } catch let error as HTTPError where error.statusCode == 401 || error.statusCode == 403 {
                throw error
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    public func fetchUsage(_ credential: Credential, isLive: Bool) async throws -> (UsageSnapshot, Credential?) {
        var json = credential.json
        let (token, didRefresh) = try await validToken(&json, isLive: isLive)
        let refreshed = didRefresh ? Credential(json: json) : nil
        let email = J.string(json["id_token_email"]) ?? "-"

        var info = projectCache[email]
        if info == nil {
            let load = try await call("loadCodeAssist", token: token, body: [
                "metadata": ["ideType": "ANTIGRAVITY", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"],
            ])
            let project = J.string(load["cloudaicompanionProject"]) ?? J.string(J.dict(load["cloudaicompanionProject"])?["id"])
            let tier = J.dict(load["paidTier"]) ?? J.dict(load["currentTier"])
            info = (project, Self.planName(id: J.string(tier?["id"]), name: J.string(tier?["name"])))
            projectCache[email] = info
        }
        let body: [String: Any] = info?.project.map { ["project": $0] } ?? [:]

        async let modelsTask = try? call("fetchAvailableModels", token: token, body: body)
        async let summaryTask = try? call("retrieveUserQuotaSummary", token: token, body: body)
        let (models, summary) = await (modelsTask, summaryTask)
        guard models != nil || summary != nil else { throw ProviderError.unsupported("无法获取 Antigravity 额度") }

        var snapshot = Self.parse(models: models ?? [:], summary: summary ?? [:])
        snapshot.plan = info?.plan
        snapshot.email = J.string(json["id_token_email"])
        return (snapshot, refreshed)
    }

    static func planName(id: String?, name: String?) -> String? {
        switch id?.lowercased() ?? "" {
        case "free-tier": return "Free"
        case let s where s.contains("ultra"): return "AI Ultra"
        case let s where s.contains("pro"): return "AI Pro"
        case let s where s.contains("standard"): return "Standard"
        default: return name
        }
    }

    static func groupTitle(_ raw: String?) -> String {
        guard let raw else { return "模型组" }
        if raw.lowercased().contains("claude") && raw.lowercased().contains("gpt") { return "Claude / GPT 模型" }
        return raw.replacingOccurrences(of: " models", with: " 模型")
    }

    static func parse(models: [String: Any], summary: [String: Any]) -> UsageSnapshot {
        var sections: [UsageSection] = []

        // 1) 分组额度（5 小时 + 每周）
        for (gi, g) in (J.array(summary["groups"]) ?? []).enumerated() {
            guard let group = J.dict(g) else { continue }
            var windows: [RateWindow] = []
            for b in J.array(group["buckets"]) ?? [] {
                guard let bucket = J.dict(b), let remaining = J.double(bucket["remainingFraction"]) else { continue }
                let window = (J.string(bucket["window"]) ?? "").lowercased()
                let seconds: TimeInterval? = window == "5h" ? 5 * 3600 : window == "weekly" ? 7 * 86400 : window == "daily" ? 86400 : nil
                windows.append(RateWindow(id: J.string(bucket["bucketId"]) ?? "\(gi)-\(windows.count)",
                                          title: Format.windowTitle(seconds: seconds),
                                          usedPercent: (1 - remaining) * 100,
                                          resetsAt: J.date(bucket["resetTime"]), windowSeconds: seconds))
            }
            windows.sort { ($0.windowSeconds ?? 0) < ($1.windowSeconds ?? 0) }
            if !windows.isEmpty {
                sections.append(UsageSection(id: "group\(gi)", title: groupTitle(J.string(group["displayName"])), windows: windows))
            }
        }

        // 2) 模型额度
        struct M { let key: String; let name: String; let remaining: Double; let reset: Date? }
        var list: [M] = []
        var seen = Set<String>()
        for (key, v) in J.dict(models["models"]) ?? [:] {
            guard !key.hasPrefix("tab_"), let m = J.dict(v), let name = J.string(m["displayName"]),
                  let quota = J.dict(m["quotaInfo"]), let remaining = J.double(quota["remainingFraction"]),
                  !seen.contains(name) else { continue }
            seen.insert(name)
            list.append(M(key: key, name: name, remaining: remaining, reset: J.date(quota["resetTime"])))
        }
        list.sort { $0.name < $1.name }

        let gemini = list.filter { $0.key.hasPrefix("gemini") }
        if let worst = gemini.min(by: { $0.remaining < $1.remaining }) {
            sections.append(UsageSection(id: "gemini", title: "Gemini 模型", windows: [
                RateWindow(id: "gemini", title: "共享额度", usedPercent: (1 - worst.remaining) * 100, resetsAt: worst.reset),
            ]))
        }
        // 没有分组汇总时，把非 Gemini 模型也单独列出
        if sections.count == (gemini.isEmpty ? 0 : 1) {
            let others = list.filter { !$0.key.hasPrefix("gemini") }
            if !others.isEmpty {
                sections.insert(UsageSection(id: "others", title: "其它模型", windows: others.map {
                    RateWindow(id: $0.key, title: $0.name, usedPercent: (1 - $0.remaining) * 100, resetsAt: $0.reset)
                }), at: 0)
            }
        }
        if !list.isEmpty {
            sections.append(UsageSection(id: "models", title: "全部模型", windows: list.map {
                RateWindow(id: "m-\($0.key)", title: $0.name, usedPercent: (1 - $0.remaining) * 100, resetsAt: $0.reset)
            }, collapsed: true))
        }
        return UsageSnapshot(sections: sections)
    }
}
