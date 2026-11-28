import CryptoKit
import Foundation

/// 本地加密存储：AES-GCM 加密的文件 + 钥匙串中的 256 位主密钥。
///
/// 账号凭据可能有好几 KB（例如 Codex 的 auth.json），超过 `security -i` 的单行上限，
/// 因此 cc-bar 自己的凭据存为加密文件，钥匙串里只放一个很短的主密钥。
public enum SecretBox {
    static let service = "cc-bar.master"
    static let account = "aes-gcm-key"
    private static let lock = NSLock()
    private static var cached: SymmetricKey?

    public enum SecretError: Error, LocalizedError {
        case keyUnavailable
        public var errorDescription: String? { "无法读取 cc-bar 主密钥（钥匙串）" }
    }

    static func key() throws -> SymmetricKey {
        try lock.withLock {
            if let cached { return cached }
            if let hex = Keychain.read(service: service, account: account), let data = Data(hexString: hex), data.count == 32 {
                cached = SymmetricKey(data: data)
                return cached!
            }
            let key = SymmetricKey(size: .bits256)
            let hex = key.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
            try Keychain.write(service: service, account: account, value: hex)
            cached = key
            return key
        }
    }

    public static func seal(_ data: Data) throws -> Data {
        guard let combined = try AES.GCM.seal(data, using: key()).combined else { throw SecretError.keyUnavailable }
        return combined
    }

    public static func open(_ data: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key())
    }
}

extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hexString.count / 2)
        var idx = hexString.startIndex
        while idx < hexString.endIndex {
            let next = hexString.index(idx, offsetBy: 2)
            guard let b = UInt8(hexString[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        self.init(bytes)
    }
}
