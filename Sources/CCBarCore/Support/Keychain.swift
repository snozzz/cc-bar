import Foundation

/// 通过 /usr/bin/security 读写「通用密码」钥匙串项。
///
/// 为什么不用 SecItem API：Claude Code、Antigravity CLI 都是用 `security` 命令创建钥匙串项的，
/// 这些项的 ACL 只信任 `security` 本身。直接用 SecItem 读取会让系统反复弹「允许访问」对话框，
/// 而走 `security` 子进程则与原 CLI 行为完全一致、不会弹窗。
/// 写入时通过 `security -i` 从 stdin 传入十六进制密文，避免密码出现在进程参数列表里。
public enum Keychain {
    private static let tool = "/usr/bin/security"

    public enum KeychainError: Error, LocalizedError {
        case writeFailed(String)
        public var errorDescription: String? {
            switch self {
            case .writeFailed(let msg): return "写入钥匙串失败：\(msg.prefix(120))"
            }
        }
    }

    /// 读取密码；不存在时返回 nil。
    public static func read(service: String, account: String? = nil) -> String? {
        var args = ["find-generic-password", "-s", service]
        if let account { args += ["-a", account] }
        args.append("-w")
        guard let result = try? Shell.run(tool, args, timeout: 10), result.status == 0 else { return nil }
        var text = result.stdoutString
        if text.hasSuffix("\n") { text.removeLast() }
        if text.isEmpty { return nil }
        // 密码含非 ASCII 字节时，`security -w` 会输出十六进制
        if let decoded = decodeHexIfBinary(text) { return decoded }
        return text
    }

    private static func decodeHexIfBinary(_ text: String) -> String? {
        guard text.count % 2 == 0, text.allSatisfy(\.isHexDigit) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(text.count / 2)
        var idx = text.startIndex
        while idx < text.endIndex {
            let next = text.index(idx, offsetBy: 2)
            guard let b = UInt8(text[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        guard bytes.contains(where: { $0 >= 0x80 || ($0 < 0x20 && $0 != 0x0A && $0 != 0x09) }) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// 读取某个 service 下第一个条目的 account 名。
    public static func account(service: String) -> String? {
        guard let result = try? Shell.run(tool, ["find-generic-password", "-s", service], timeout: 10),
              result.status == 0 else { return nil }
        for line in result.stdoutString.split(separator: "\n") where line.contains("\"acct\"") {
            if let start = line.range(of: "=\"")?.upperBound, let end = line.range(of: "\"", options: .backwards)?.lowerBound, start < end {
                return String(line[start..<end])
            }
        }
        return nil
    }

    /// `security -i` 单行输入上限约 4096 字节
    static let interactiveLineLimit = 4000

    /// 新增或更新密码（-U）。
    /// 优先通过 `security -i` 的 stdin 传入（不出现在进程参数中）；超过单行上限时回退到参数传递（与 Claude Code 的做法一致）。
    public static func write(service: String, account: String, value: String) throws {
        let hex = Data(value.utf8).map { String(format: "%02x", $0) }.joined()
        let command = "add-generic-password -U -s \(quote(service)) -a \(quote(account)) -X \(hex)\n"
        let result: Shell.Result
        if command.utf8.count <= interactiveLineLimit {
            result = try Shell.run(tool, ["-i"], stdin: Data(command.utf8), timeout: 10)
        } else {
            result = try Shell.run(tool, ["add-generic-password", "-U", "-s", service, "-a", account, "-X", hex], timeout: 10)
        }
        // `security -i` 出错时退出码可能仍为 0，回读校验一次
        guard read(service: service, account: account) == value else {
            throw KeychainError.writeFailed(result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    public static func delete(service: String, account: String) {
        _ = try? Shell.run(tool, ["delete-generic-password", "-s", service, "-a", account], timeout: 10)
    }

    private static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
