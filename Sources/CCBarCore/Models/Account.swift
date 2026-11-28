import Foundation

/// 已保存的账号（元数据，不含密钥；密钥单独存于钥匙串）
public struct SavedAccount: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var provider: ProviderID
    /// 稳定身份标识：Claude=账户UUID:组织UUID，Codex=ChatGPT 用户 ID（一个登录可含多个工作区），Antigravity=邮箱
    public var identity: String
    public var email: String?
    /// 用户自定义备注名
    public var label: String?
    public var plan: String?
    public var addedAt: Date
    public var updatedAt: Date

    public init(id: String = UUID().uuidString, provider: ProviderID, identity: String,
                email: String?, label: String? = nil, plan: String?, addedAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.provider = provider
        self.identity = identity
        self.email = email
        self.label = label
        self.plan = plan
        self.addedAt = addedAt
        self.updatedAt = updatedAt
    }

    public var displayName: String {
        if let label, !label.isEmpty { return label }
        if let email, !email.isEmpty { return email }
        return String(identity.prefix(12))
    }
}

/// 识别出的账号身份
public struct AccountIdentity: Hashable, Sendable {
    public var identity: String
    public var email: String?
    public var plan: String?

    public init(identity: String, email: String?, plan: String?) {
        self.identity = identity
        self.email = email
        self.plan = plan
    }
}

/// 某个 Provider 的原始凭据（JSON），格式由各 Provider 自行定义
public struct Credential: Hashable, Sendable {
    public var data: Data

    public init(data: Data) { self.data = data }

    public init?(json: [String: Any]) {
        guard let data = json.jsonData() else { return nil }
        self.data = data
    }

    public var json: [String: Any] { data.jsonObject() ?? [:] }
    public var string: String { String(decoding: data, as: UTF8.self) }
}
