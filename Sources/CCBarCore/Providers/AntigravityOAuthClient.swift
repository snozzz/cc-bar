import Foundation

/// Antigravity 使用的 Google OAuth「已安装应用」客户端。
///
/// 仓库中不内置任何 client id / secret：运行时从本机已安装的 Antigravity 程序
/// （Antigravity.app / agy CLI / Antigravity Tools）中读取，并缓存到用户偏好里。
/// 也可通过环境变量 `CCBAR_ANTIGRAVITY_CLIENT_ID` / `CCBAR_ANTIGRAVITY_CLIENT_SECRET` 指定。
enum AntigravityOAuthClient {
    struct Pair: Codable, Hashable {
        let id: String
        let secret: String
    }

    /// Antigravity OAuth 客户端所属的 Google Cloud 项目编号（客户端 ID 前缀，非机密）
    static let projectNumber = "1071006060591"
    private static let defaultsKey = "antigravity.oauthClient"
    private static let lock = NSLock()
    private static var memo: [Pair]?

    static var candidateFiles: [String] {
        let home = Paths.home.path
        return [
            "/Applications/Antigravity Tools.app/Contents/MacOS/antigravity_tools",
            "/Applications/Antigravity.app/Contents/Resources/app/out/main.js",
            "/Applications/Antigravity.app/Contents/Resources/app/extensions/antigravity/dist/extension.js",
            "\(home)/Applications/Antigravity.app/Contents/Resources/app/out/main.js",
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]
    }

    /// 不需要扫描文件的候选：环境变量、上次验证可用的客户端
    static func quickCandidates() -> [Pair] {
        var out: [Pair] = []
        let env = ProcessInfo.processInfo.environment
        if let id = env["CCBAR_ANTIGRAVITY_CLIENT_ID"], let secret = env["CCBAR_ANTIGRAVITY_CLIENT_SECRET"] {
            out.append(Pair(id: id, secret: secret))
        }
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let saved = try? JSONDecoder().decode(Pair.self, from: data), !out.contains(saved) {
            out.append(saved)
        }
        return out
    }

    /// 返回按优先级排序的全部候选（必要时扫描本机 Antigravity 程序，结果在进程内缓存）
    static func candidates() -> [Pair] {
        var out = quickCandidates()
        for pair in scanned() where !out.contains(pair) { out.append(pair) }
        return out
    }

    private static func scanned() -> [Pair] {
        lock.lock(); defer { lock.unlock() }
        if let memo { return memo }
        var out: [Pair] = []
        for path in candidateFiles where FileManager.default.fileExists(atPath: path) {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { continue }
            let ids = scan(data, prefix: "\(projectNumber)-", charset: lowerAlnum, suffix: ".apps.googleusercontent.com")
            guard let id = ids.first else { continue }
            for secret in scan(data, prefix: "GOCSPX-", charset: secretChars, fixedLength: 28) {
                let pair = Pair(id: id, secret: secret)
                if !out.contains(pair) { out.append(pair) }
            }
            if out.count >= 4 { break }
        }
        memo = out
        return out
    }

    /// 记住验证可用的客户端
    static func remember(_ pair: Pair) {
        if let data = try? JSONEncoder().encode(pair) { UserDefaults.standard.set(data, forKey: defaultsKey) }
    }

    private static let lowerAlnum: Set<UInt8> = Set(Array("abcdefghijklmnopqrstuvwxyz0123456789".utf8))
    private static let secretChars: Set<UInt8> = Set(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-".utf8))

    /// 在二进制中查找 `prefix + [charset]{n} (+ suffix)`，返回完整匹配（去重、保序）
    static func scan(_ data: Data, prefix: String, charset: Set<UInt8>, fixedLength: Int? = nil, suffix: String? = nil) -> [String] {
        let needle = Array(prefix.utf8)
        let suffixBytes = suffix.map { Array($0.utf8) }
        var results: [String] = []
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            let count = buf.count
            var offset = 0
            while offset < count {
                guard let hit = memmem(base + offset, count - offset, needle, needle.count) else { break }
                let start = base.distance(to: UnsafeRawPointer(hit))
                var end = start + needle.count
                while end < count, charset.contains(buf[end]) {
                    end += 1
                    if let fixedLength, end - start - needle.count == fixedLength { break }
                }
                let bodyLength = end - start - needle.count
                var ok = bodyLength >= 16 && (fixedLength == nil || bodyLength == fixedLength)
                if ok, let suffixBytes {
                    ok = end + suffixBytes.count <= count && Array(buf[end..<(end + suffixBytes.count)]) == suffixBytes
                    end += suffixBytes.count
                }
                if ok, let s = String(bytes: buf[start..<end], encoding: .ascii), !results.contains(s) {
                    results.append(s)
                }
                offset = start + needle.count
            }
        }
        return results
    }
}
