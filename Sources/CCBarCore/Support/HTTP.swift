import Foundation

public enum HTTPError: Error, LocalizedError {
    case status(Int, String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .status(let code, let body):
            switch code {
            case 401, 403: return "认证失败（\(code)），请重新登录该账号"
            case 429: return "请求过于频繁（429），稍后自动重试"
            default:
                let snippet = body.prefix(160)
                return "HTTP \(code)\(snippet.isEmpty ? "" : "：\(snippet)")"
            }
        case .invalidResponse: return "无效的服务器响应"
        }
    }

    public var statusCode: Int? {
        if case .status(let code, _) = self { return code }
        return nil
    }
}

/// 极简 HTTP 客户端（无缓存、无 cookie）。
public enum HTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 40
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    public static func request(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "Accept") == nil {
            req.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw HTTPError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw HTTPError.status(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        return data
    }

    public static func json(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        jsonBody: Any? = nil
    ) async throws -> [String: Any] {
        var headers = headers
        var body: Data?
        if let jsonBody {
            body = try JSONSerialization.data(withJSONObject: jsonBody)
            headers["Content-Type"] = "application/json"
        }
        let data = try await request(url, method: method, headers: headers, body: body)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HTTPError.invalidResponse
        }
        return obj
    }

    public static func form(
        _ url: URL,
        fields: [String: String],
        headers: [String: String] = [:]
    ) async throws -> [String: Any] {
        var headers = headers
        headers["Content-Type"] = "application/x-www-form-urlencoded"
        var comps = URLComponents()
        comps.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        let body = comps.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
            .data(using: .utf8)
        let data = try await request(url, method: "POST", headers: headers, body: body)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HTTPError.invalidResponse
        }
        return obj
    }
}
