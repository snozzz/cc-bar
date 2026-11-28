import Foundation

public enum Paths {
    public static let home = FileManager.default.homeDirectoryForCurrentUser

    static var env: [String: String] { ProcessInfo.processInfo.environment }

    /// Claude Code 配置目录（支持 CLAUDE_CONFIG_DIR，可逗号分隔多个）
    public static var claudeConfigDirs: [URL] {
        if let raw = env["CLAUDE_CONFIG_DIR"], !raw.isEmpty {
            return raw.split(separator: ",").map { URL(fileURLWithPath: String($0).trimmingCharacters(in: .whitespaces)) }
        }
        return [home.appendingPathComponent(".claude"), home.appendingPathComponent(".config/claude")]
    }

    /// ~/.claude.json（保存 oauthAccount 等全局状态）
    public static var claudeGlobalConfig: URL {
        if let raw = env["CLAUDE_CONFIG_DIR"], !raw.isEmpty, let first = claudeConfigDirs.first {
            return first.appendingPathComponent(".claude.json")
        }
        return home.appendingPathComponent(".claude.json")
    }

    public static var codexHome: URL {
        if let raw = env["CODEX_HOME"], !raw.isEmpty { return URL(fileURLWithPath: raw) }
        return home.appendingPathComponent(".codex")
    }

    public static var antigravityToolsDir: URL { home.appendingPathComponent(".antigravity_tools") }

    public static var appSupport: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cc-bar", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return url
    }

    public static var caches: URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cc-bar", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 原子写文件并设置权限（若目标是软链接，则写入链接指向的真实文件）
    public static func atomicWrite(_ data: Data, to target: URL, permissions: Int? = nil) throws {
        let url = target.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).ccbar-\(UUID().uuidString.prefix(8))")
        try data.write(to: tmp)
        if let permissions {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: tmp.path)
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        if FileManager.default.fileExists(atPath: tmp.path) {
            try? FileManager.default.removeItem(at: tmp)
        }
        if let permissions {
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
    }
}
