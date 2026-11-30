import Foundation

/// 轻量的子进程调用封装：支持 stdin 输入、超时、并发读取 stdout/stderr（避免管道写满死锁）。
public enum Shell {
    public struct Result: Sendable {
        public let status: Int32
        public let stdout: Data
        public let stderr: Data

        public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
        public var stderrString: String { String(decoding: stderr, as: UTF8.self) }
    }

    public enum ShellError: Error, LocalizedError {
        case launchFailed(String)
        case timedOut(String)

        public var errorDescription: String? {
            switch self {
            case .launchFailed(let cmd): return "无法启动进程：\(cmd)"
            case .timedOut(let cmd): return "进程超时：\(cmd)"
            }
        }
    }

    @discardableResult
    public static func run(
        _ executable: String,
        _ arguments: [String],
        stdin: Data? = nil,
        timeout: TimeInterval = 20,
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil
    ) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe: Pipe? = stdin == nil ? nil : Pipe()
        if let inPipe {
            process.standardInput = inPipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        // 注意：不要用 waitUntilExit()，它在后台线程上靠 RunLoop 轮询，每次会白等几十毫秒
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw ShellError.launchFailed(executable)
        }

        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        if let inPipe, let stdin {
            inPipe.fileHandleForWriting.write(stdin)
            try? inPipe.fileHandleForWriting.close()
        }

        if group.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            throw ShellError.timedOut(executable)
        }
        exited.wait()
        return Result(status: process.terminationStatus, stdout: outData, stderr: errData)
    }

    /// 流式读取子进程 stdout（用于解压大文件，避免整块读入内存），返回退出码
    @discardableResult
    public static func stream(_ executable: String, _ arguments: [String], chunkSize: Int = 4 << 20,
                              _ onChunk: (Data) -> Void) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw ShellError.launchFailed(executable) }
        let fh = outPipe.fileHandleForReading
        // 每块单独 autoreleasepool：FileHandle 返回的 Data 是 autorelease 的，后台线程不及时释放会堆积
        var reading = true
        while reading {
            autoreleasepool {
                guard let chunk = try? fh.read(upToCount: chunkSize), !chunk.isEmpty else { reading = false; return }
                onChunk(chunk)
            }
        }
        exited.wait()
        return process.terminationStatus
    }

    /// 在常见路径中查找可执行文件（GUI App 不继承 shell 的 PATH）。
    public static func which(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
            "\(home)/.local/bin", "\(home)/.bun/bin", "\(home)/.cargo/bin",
        ] + (ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? [])
        for dir in candidates {
            let path = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}
