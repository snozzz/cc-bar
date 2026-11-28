import CryptoKit
import Foundation
import Network

/// Antigravity 账号的原生 Google OAuth 登录（本地回环 + PKCE），无需先退出 agy。
public final class GoogleOAuthLogin: @unchecked Sendable {
    public enum LoginError: Error, LocalizedError {
        case noClient, listenerFailed, cancelled, denied(String), exchangeFailed(String)
        public var errorDescription: String? {
            switch self {
            case .noClient: return "未找到本机 Antigravity 安装，无法发起登录"
            case .listenerFailed: return "无法启动本地回调服务"
            case .cancelled: return "已取消"
            case .denied(let m): return "授权失败：\(m)"
            case .exchangeFailed(let m): return "换取 token 失败：\(m)"
            }
        }
    }

    static let scopes = [
        "openid",
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/userinfo.profile",
        "https://www.googleapis.com/auth/cclog",
        "https://www.googleapis.com/auth/experimentsandconfigs",
    ]

    private var listener: NWListener?
    private var continuation: CheckedContinuation<(code: String, redirect: String), Error>?
    private let queue = DispatchQueue(label: "cc-bar.oauth")
    private var state = ""

    public init() {}

    public func cancel() {
        queue.async { self.finish(.failure(LoginError.cancelled)) }
    }

    /// 打开浏览器完成授权，返回 agy 格式的凭据
    public func login(openURL: @escaping (URL) -> Void) async throws -> Credential {
        guard let client = AntigravityOAuthClient.quickCandidates().first ?? AntigravityOAuthClient.candidates().first else {
            throw LoginError.noClient
        }
        let verifier = Self.randomString(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded()
        state = Self.randomString(24)

        let (code, redirect) = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(code: String, redirect: String), Error>) in
            queue.async {
                self.continuation = cont
                do {
                    try self.startListener { port in
                        let redirect = "http://127.0.0.1:\(port)/oauth-callback"
                        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
                        comps.queryItems = [
                            .init(name: "client_id", value: client.id),
                            .init(name: "redirect_uri", value: redirect),
                            .init(name: "response_type", value: "code"),
                            .init(name: "scope", value: Self.scopes.joined(separator: " ")),
                            .init(name: "access_type", value: "offline"),
                            .init(name: "prompt", value: "consent select_account"),
                            .init(name: "include_granted_scopes", value: "true"),
                            .init(name: "state", value: self.state),
                            .init(name: "code_challenge", value: challenge),
                            .init(name: "code_challenge_method", value: "S256"),
                        ]
                        DispatchQueue.main.async { openURL(comps.url!) }
                    }
                } catch {
                    self.finish(.failure(LoginError.listenerFailed))
                }
            }
        }

        let resp: [String: Any]
        do {
            resp = try await HTTP.form(URL(string: "https://oauth2.googleapis.com/token")!, fields: [
                "code": code,
                "client_id": client.id,
                "client_secret": client.secret,
                "redirect_uri": redirect,
                "grant_type": "authorization_code",
                "code_verifier": verifier,
            ])
        } catch {
            throw LoginError.exchangeFailed(error.localizedDescription)
        }
        guard let access = J.string(resp["access_token"]), let refresh = J.string(resp["refresh_token"]) else {
            throw LoginError.exchangeFailed("响应缺少 token")
        }
        AntigravityOAuthClient.remember(client)
        let expiresIn = J.double(resp["expires_in"]) ?? 3599
        let email = J.string(JWT.payload(J.string(resp["id_token"]) ?? "")?["email"]) ?? ""
        guard let cred = Credential(json: [
            "token": [
                "access_token": access,
                "token_type": "Bearer",
                "refresh_token": refresh,
                "expiry": AntigravityProvider.isoString(Date().addingTimeInterval(expiresIn)),
                "expires_in": Int(expiresIn),
            ],
            "auth_method": "consumer",
            "id_token_email": email,
        ]) else { throw LoginError.exchangeFailed("无法保存凭据") }
        return cred
    }

    // MARK: - 本地回调服务

    private func startListener(onReady: @escaping (UInt16) -> Void) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let port = listener.port?.rawValue { onReady(port) }
            case .failed:
                self?.finish(.failure(LoginError.listenerFailed))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener.start(queue: queue)
        self.listener = listener
        // 5 分钟超时
        queue.asyncAfter(deadline: .now() + 300) { [weak self] in self?.finish(.failure(LoginError.cancelled)) }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self else { return }
            let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let firstLine = request.split(separator: "\r\n").first.map(String.init) ?? ""
            let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            guard path.hasPrefix("/oauth-callback"), let comps = URLComponents(string: "http://127.0.0.1\(path)") else {
                self.respond(conn, status: "404 Not Found", body: "Not found")
                return
            }
            let items = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            let port = self.listener?.port?.rawValue ?? 0
            if let error = items["error"] {
                self.respond(conn, status: "200 OK", body: Self.page(ok: false, message: error))
                self.finish(.failure(LoginError.denied(error)))
            } else if let code = items["code"], items["state"] == self.state {
                self.respond(conn, status: "200 OK", body: Self.page(ok: true, message: "可以关闭此页面，返回 cc-bar。"))
                self.finish(.success((code, "http://127.0.0.1:\(port)/oauth-callback")))
            } else {
                self.respond(conn, status: "400 Bad Request", body: Self.page(ok: false, message: "state 校验失败"))
            }
        }
    }

    private func respond(_ conn: NWConnection, status: String, body: String) {
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + bytes, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func finish(_ result: Result<(code: String, redirect: String), Error>) {
        guard let cont = continuation else { return }
        continuation = nil
        listener?.cancel()
        listener = nil
        cont.resume(with: result)
    }

    static func page(ok: Bool, message: String) -> String {
        let title = ok ? "✅ 登录成功" : "❌ 登录失败"
        let escaped = message.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>cc-bar</title>
        <style>body{font:16px -apple-system,sans-serif;display:flex;height:90vh;align-items:center;justify-content:center;background:#f6f6f7;color:#222}
        div{background:#fff;padding:32px 48px;border-radius:14px;box-shadow:0 4px 24px #0001;text-align:center}h1{font-size:22px;margin:0 0 8px}</style>
        </head><body><div><h1>\(title)</h1><p>\(escaped)</p></div></body></html>
        """
    }

    static func randomString(_ length: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in chars[Int(rng.next() % UInt64(chars.count))] })
    }
}

extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
