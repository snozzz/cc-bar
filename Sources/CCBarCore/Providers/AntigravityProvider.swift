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
    /// aicode 返回的 Gemini 模型组有哪些窗口（AI Pro：5 小时 + 每周；家庭组 / Starter：只有每周），结构很少变化，缓存 6 小时
    private let geminiWindowsCache = LockedCache<String, (at: Date, info: GeminiGroupInfo)>()

    /// Gemini 模型组的结构：有哪些窗口、包含哪些模型
    struct GeminiGroupInfo: Sendable {
        var kinds: [WindowKind]
        var caption: String?
    }

    /// agy 自己 /usage 的结果（只对 agy 当前登录的账号有效），缓存 4 分钟：每次调用要启动 agy，约 5 秒
    private let agyUsageCache = LockedCache<String, (at: Date, groups: [[String: Any]])>()

    static func agyBinary() -> String? {
        let home = Paths.home.path
        for path in ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            where FileManager.default.isExecutableFile(atPath: path) { return path }
        return Shell.which("agy")
    }

    /// 运行 `agy -p /usage --output-format json`，与 agy 里看到的完全一致（含 Gemini 模型组的 5 小时与每周额度）。
    /// 这部分数据 agy 通过 gRPC 从新的 aicode 后端获取，没有可直接调用的 REST 接口，所以借用 agy 本身
    func agyUsageGroups(email: String) async -> [[String: Any]]? {
        if let c = agyUsageCache[email], Date().timeIntervalSince(c.at) < 240 { return c.groups }
        guard let bin = Self.agyBinary() else { return nil }
        let dir = Paths.caches.appendingPathComponent("agy-usage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let groups: [[String: Any]]? = await Task.detached {
            guard let r = try? Shell.run(bin, ["-p", "/usage", "--output-format", "json"], timeout: 40,
                                         currentDirectory: dir, environment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "1", "NO_COLOR": "1"]),
                  r.status == 0, let json = r.stdout.jsonObject(),
                  J.string(json["status"]) == "SUCCESS" else { return nil }
            return J.array(J.dict(J.dict(json["command"])?["data"])?["groups"])?.compactMap { $0 as? [String: Any] }
        }.value
        // agy 读的是钥匙串里的当前账号：期间若切换了账号，结果不属于这个账号
        guard let groups, !groups.isEmpty,
              J.string(readLive()?.json["id_token_email"])?.lowercased() == email.lowercased() else { return nil }
        agyUsageCache[email] = (Date(), groups)
        return groups
    }

    /// 额度窗口类型
    public enum WindowKind: String, Sendable, CaseIterable {
        case fiveHour, daily, weekly
        var seconds: TimeInterval { self == .fiveHour ? 5 * 3600 : self == .daily ? 86400 : 7 * 86400 }
        var title: String { Format.windowTitle(seconds: seconds) }
        static func parse(_ raw: String?) -> WindowKind? {
            let r = (raw ?? "").lowercased()
            if r.contains("5h") || r.contains("five") { return .fiveHour }
            if r.contains("week") { return .weekly }
            if r.contains("daily") || r.contains("day") { return .daily }
            return nil
        }
        /// 根据重置剩余时间推断窗口类型
        static func infer(resetIn seconds: TimeInterval) -> WindowKind {
            seconds <= 5.5 * 3600 ? .fiveHour : seconds <= 26 * 3600 ? .daily : .weekly
        }
    }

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
                        throw ProviderError.loginExpired("invalid_grant")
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
        async let kindsTask = geminiWindowKinds(token: token, email: email)
        async let agyTask: [[String: Any]]? = isLive ? agyUsageGroups(email: email) : nil
        let (models, summary, kinds, agy) = await (modelsTask, summaryTask, kindsTask, agyTask)
        guard models != nil || summary != nil || agy != nil else { throw ProviderError.unsupported("无法获取 Antigravity 额度") }

        var snapshot = Self.parse(models: models ?? [:], summary: summary ?? [:], geminiKinds: kinds?.kinds,
                                  geminiCaption: kinds?.caption, agyGroups: agy)
        snapshot.plan = info?.plan
        snapshot.email = J.string(json["id_token_email"])
        return (snapshot, refreshed)
    }

    /// 新的 aicode 额度接口能告诉我们 Gemini 模型组有哪些窗口；但它目前还不统计实际用量（agy 只在影子模式下调用它），
    /// 所以只取结构，具体用量仍以 cloudcode-pa 为准
    private func geminiWindowKinds(token: String, email: String) async -> GeminiGroupInfo? {
        if let c = geminiWindowsCache[email], Date().timeIntervalSince(c.at) < 6 * 3600 { return c.info }
        guard let json = try? await HTTP.json(URL(string: "https://aicode.googleapis.com/v1alpha:fetchQuotaStatus")!,
                                              headers: ["Authorization": "Bearer \(token)", "User-Agent": Self.userAgent]),
              let groups = J.array(J.dict(json["quotaSummary"])?["groups"]) else { return nil }
        for case let g as [String: Any] in groups where (J.string(g["displayName"]) ?? "").lowercased().contains("gemini") {
            let kinds = (J.array(g["buckets"]) ?? []).compactMap { b -> WindowKind? in
                guard let b = b as? [String: Any] else { return nil }
                return WindowKind.parse(J.string(b["refreshWindowLabel"])) ?? WindowKind.parse(J.string(b["bucketId"]))
            }
            if !kinds.isEmpty {
                let info = GeminiGroupInfo(kinds: WindowKind.allCases.filter(kinds.contains), caption: Self.modelsCaption(J.string(g["description"])))
                geminiWindowsCache[email] = (Date(), info)
                return info
            }
        }
        return nil
    }

    /// 调试：返回三个接口的原始响应（不写回钥匙串）
    public func debugRaw(_ credential: Credential) async throws -> [String: Any] {
        var json = credential.json
        let (token, _) = try await validToken(&json, isLive: false)
        let load = try await call("loadCodeAssist", token: token, body: [
            "metadata": ["ideType": "ANTIGRAVITY", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"],
        ])
        let project = J.string(load["cloudaicompanionProject"]) ?? J.string(J.dict(load["cloudaicompanionProject"])?["id"])
        let body: [String: Any] = project.map { ["project": $0] } ?? [:]
        let models = (try? await call("fetchAvailableModels", token: token, body: body)) ?? [:]
        let summary = (try? await call("retrieveUserQuotaSummary", token: token, body: body)) ?? [:]
        var quota: [String: Any]
        do { quota = try await call("retrieveUserQuota", token: token, body: body) } catch { quota = ["error": error.localizedDescription] }
        let status = (try? await HTTP.json(URL(string: "https://aicode.googleapis.com/v1alpha:fetchQuotaStatus")!,
                                           headers: ["Authorization": "Bearer \(token)", "User-Agent": Self.userAgent])) ?? [:]
        return ["loadCodeAssist": load, "fetchAvailableModels": models, "retrieveUserQuotaSummary": summary, "retrieveUserQuota": quota,
                "fetchQuotaStatus": status]
    }

    /// agy /usage 的分组：`{name, description, buckets: [{window, remaining_fraction, reset_time}]}`
    static func parseAgyGroups(_ groups: [[String: Any]]) -> [UsageSection]? {
        var out: [UsageSection] = []
        for (gi, g) in groups.enumerated() {
            var windows: [RateWindow] = []
            for case let b as [String: Any] in J.array(g["buckets"]) ?? [] {
                guard let remaining = J.double(b["remaining_fraction"]) else { continue }
                let kind = WindowKind.parse(J.string(b["window"])) ?? WindowKind.parse(J.string(b["id"]))
                var reset = J.date(b["reset_time"])
                if let r = reset, r.timeIntervalSince1970 < 86400 { reset = nil }   // 1970 表示该窗口还没开始计算
                windows.append(RateWindow(id: J.string(b["id"]) ?? "\(gi)-\(windows.count)",
                                          title: kind?.title ?? (J.string(b["name"]) ?? "额度"),
                                          usedPercent: (1 - remaining) * 100, resetsAt: reset, windowSeconds: kind?.seconds))
            }
            windows.sort { ($0.windowSeconds ?? 0) < ($1.windowSeconds ?? 0) }
            guard !windows.isEmpty else { continue }
            out.append(UsageSection(id: "agy-group\(gi)", title: groupTitle(J.string(g["name"])),
                                    subtitle: modelsCaption(J.string(g["description"])), windows: windows))
        }
        return out.isEmpty ? nil : out
    }

    /// 「Models within this group: A, B, C」→「包含 A、B、C」
    static func modelsCaption(_ raw: String?) -> String? {
        guard let raw, let range = raw.range(of: "Models within this group:") else { return nil }
        let names = raw[range.upperBound...].split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return names.isEmpty ? nil : "包含 " + names.joined(separator: "、")
    }

    /// 折叠的「全部模型」明细（来自 fetchAvailableModels）
    static func allModelsSection(_ models: [String: Any]) -> UsageSection? {
        var seen = Set<String>()
        var list: [RateWindow] = []
        for (key, v) in J.dict(models["models"]) ?? [:] {
            guard !key.hasPrefix("tab_"), let m = J.dict(v), let name = J.string(m["displayName"]),
                  let quota = J.dict(m["quotaInfo"]), let remaining = J.double(quota["remainingFraction"]),
                  !seen.contains(name) else { continue }
            seen.insert(name)
            list.append(RateWindow(id: "m-\(key)", title: name, usedPercent: (1 - remaining) * 100, resetsAt: J.date(quota["resetTime"])))
        }
        guard !list.isEmpty else { return nil }
        return UsageSection(id: "models", title: "全部模型", windows: list.sorted { $0.title < $1.title }, collapsed: true)
    }

    /// Gemini 各模型共用一个额度池，cloudcode-pa 只返回其中「最紧张」的那个窗口（剩余比例最低）。
    /// 由重置时间判断它是 5 小时还是每周窗口，填入真实用量；其余窗口标为用量未知（只知道比它宽松）。
    static func geminiWindows(_ remaining: Double, reset: Date?, kinds: [WindowKind]?, now: Date) -> [RateWindow] {
        let binding = reset.map { WindowKind.infer(resetIn: $0.timeIntervalSince(now)) } ?? .weekly
        var all = kinds ?? (binding == .weekly ? [.weekly] : [.fiveHour, .weekly])
        if !all.contains(binding) { all.append(binding) }
        all = WindowKind.allCases.filter(all.contains)
        let unused = remaining >= 0.9999
        return all.map { kind in
            if kind == binding {
                return RateWindow(id: "gemini-\(kind.rawValue)", title: kind.title, usedPercent: (1 - remaining) * 100,
                                  resetsAt: reset, windowSeconds: kind.seconds)
            }
            if unused {
                // 最紧张的窗口都没用过，其它窗口自然也是 0
                return RateWindow(id: "gemini-\(kind.rawValue)", title: kind.title, usedPercent: 0, windowSeconds: kind.seconds,
                                  note: "尚未使用")
            }
            return RateWindow(id: "gemini-\(kind.rawValue)", title: kind.title, usedPercent: 0, windowSeconds: kind.seconds,
                              note: "比 \(binding.title)额度宽松，服务端未提供具体用量", unknown: true)
        }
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
        let l = raw.lowercased()
        if l.contains("claude") && l.contains("gpt") { return "Claude / GPT 模型" }
        if l.contains("gemini") { return "Gemini 模型" }
        return raw.replacingOccurrences(of: " models", with: " 模型").replacingOccurrences(of: " Models", with: " 模型")
    }

    static func parse(models: [String: Any], summary: [String: Any], geminiKinds: [WindowKind]? = nil, geminiCaption: String? = nil,
                      agyGroups: [[String: Any]]? = nil, now: Date = Date()) -> UsageSnapshot {
        var sections: [UsageSection] = []
        if let agyGroups, let agySections = parseAgyGroups(agyGroups), !agySections.isEmpty {
            sections = agySections
            if let all = allModelsSection(models) { sections.append(all) }
            return UsageSnapshot(sections: sections)
        }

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
                sections.append(UsageSection(id: "group\(gi)", title: groupTitle(J.string(group["displayName"])),
                                             subtitle: modelsCaption(J.string(group["description"])), windows: windows))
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
            sections.append(UsageSection(id: "gemini", title: "Gemini 模型", subtitle: geminiCaption,
                                         windows: geminiWindows(worst.remaining, reset: worst.reset, kinds: geminiKinds, now: now)))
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
