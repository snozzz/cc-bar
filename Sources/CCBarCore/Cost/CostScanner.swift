import Foundation

/// 增量扫描本地会话日志，统计 token 用量。
///
/// - Claude Code：`~/.claude/projects/**/*.jsonl` 中 assistant 消息的 `message.usage`，按 message.id + requestId 去重
/// - Codex：`~/.codex/sessions/**/rollout-*.jsonl(.zst)` 中 `token_count` 事件的累计值差分，模型取自 `turn_context`
///
/// 每个文件记录已读取的字节偏移，下次只解析新增内容；结果缓存在 ~/Library/Caches/cc-bar。
/// 被 CLI 清理掉的旧日志，其统计结果会保留，保证「累计」不会变少。
public final class CostScanner: @unchecked Sendable {
    public static let shared = CostScanner()

    private let queue = DispatchQueue(label: "cc-bar.cost-scanner", qos: .utility)
    private var cache: ScanCache?
    private var seenClaudeKeys = Set<UInt64>()
    private var dirty = false

    static let cacheVersion = 1
    private var cacheFile: URL { Paths.caches.appendingPathComponent("cost-v\(Self.cacheVersion).json") }

    struct FileState: Codable {
        var size: Int64
        var mtime: Double
        var offset: Int64
        var buckets: DayBuckets = [:]
        /// Claude：该文件首次出现的消息去重键
        var keys: [UInt64]?
        /// Codex：上一次的累计用量 / 当前模型 / 是否已从 .zst 读完
        var lastTotal: TokenCounts?
        var model: String?
        var compressed: Bool?
    }

    struct ScanCache: Codable {
        var version: Int
        var claude: [String: FileState] = [:]
        var codex: [String: FileState] = [:]
    }

    public init() {}

    /// 扫描并返回某个 Provider 的成本汇总（Antigravity 暂无本地 token 日志，返回 nil）
    public func summary(for provider: ProviderID) async -> CostSummary? {
        await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: self.scanSync(provider)) }
        }
    }

    /// 清空缓存并重新统计
    public func reset() {
        queue.sync {
            cache = ScanCache(version: Self.cacheVersion)
            seenClaudeKeys.removeAll()
            try? FileManager.default.removeItem(at: cacheFile)
        }
    }

    // MARK: - 主流程

    private func scanSync(_ provider: ProviderID) -> CostSummary? {
        loadCacheIfNeeded()
        var summary: CostSummary
        switch provider {
        case .claude:
            let n = scanClaude()
            summary = CostSummary.build(from: merge(cache!.claude))
            summary.scannedFiles = n
        case .codex:
            let (n, notes) = scanCodex()
            summary = CostSummary.build(from: merge(cache!.codex))
            summary.scannedFiles = n
            summary.notes = notes
        case .antigravity:
            return nil
        }
        saveCacheIfNeeded()
        return summary
    }

    private func merge(_ files: [String: FileState]) -> DayBuckets {
        var out: DayBuckets = [:]
        for state in files.values {
            for (day, models) in state.buckets {
                for (model, tokens) in models { out[day, default: [:]][model, default: TokenCounts()] += tokens }
            }
        }
        return out
    }

    private func loadCacheIfNeeded() {
        guard cache == nil else { return }
        if let data = try? Data(contentsOf: cacheFile),
           let decoded = try? JSONDecoder().decode(ScanCache.self, from: data),
           decoded.version == Self.cacheVersion {
            cache = decoded
            for state in decoded.claude.values { seenClaudeKeys.formUnion(state.keys ?? []) }
        } else {
            cache = ScanCache(version: Self.cacheVersion)
        }
    }

    private func saveCacheIfNeeded() {
        guard dirty, let cache, let data = try? JSONEncoder().encode(cache) else { return }
        try? Paths.atomicWrite(data, to: cacheFile)
        dirty = false
    }

    struct FileInfo {
        let url: URL
        let size: Int64
        let mtime: Double
    }

    private func listFiles(in roots: [URL], match: (String) -> Bool) -> [FileInfo] {
        var out: [FileInfo] = []
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        for root in roots where FileManager.default.fileExists(atPath: root.path) {
            guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                         options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in e where match(url.lastPathComponent) {
                guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
                out.append(FileInfo(url: url, size: Int64(v.fileSize ?? 0),
                                    mtime: v.contentModificationDate?.timeIntervalSince1970 ?? 0))
            }
        }
        return out
    }

    // MARK: - Claude

    private func scanClaude() -> Int {
        let roots = Paths.claudeConfigDirs.map { $0.appendingPathComponent("projects") }
        let files = listFiles(in: roots) { $0.hasSuffix(".jsonl") }
        for file in files {
            let path = file.url.path
            var state = cache!.claude[path]
            if let s = state, s.size == file.size, s.mtime == file.mtime { continue }
            if state == nil || file.size < state!.offset {
                // 新文件或被重写：撤销其旧的去重键后从头解析
                if let old = state?.keys { seenClaudeKeys.subtract(old) }
                state = FileState(size: 0, mtime: 0, offset: 0, keys: [])
            }
            var s = state!
            let newOffset = Self.readLines(url: file.url, from: s.offset) { line in
                self.handleClaudeLine(line, state: &s)
            }
            s.offset = newOffset
            s.size = file.size
            s.mtime = file.mtime
            cache!.claude[path] = s
            dirty = true
        }
        return cache!.claude.count
    }

    private func handleClaudeLine(_ line: UnsafeRawBufferPointer, state: inout FileState) {
        guard Self.contains(line, Self.kUsage), Self.contains(line, Self.kAssistant),
              let obj = Self.parse(line), J.string(obj["type"]) == "assistant",
              let msg = J.dict(obj["message"]), let usage = J.dict(msg["usage"]) else { return }
        let model = J.string(msg["model"]) ?? "unknown"
        if model == "<synthetic>" { return }
        if let id = J.string(msg["id"]) {
            let key = Self.fnv1a(id + ":" + (J.string(obj["requestId"]) ?? ""))
            if seenClaudeKeys.contains(key) { return }
            seenClaudeKeys.insert(key)
            if state.keys == nil { state.keys = [] }
            state.keys!.append(key)
        }
        guard let ts = J.string(obj["timestamp"]).flatMap(J.parseISO) else { return }

        var t = TokenCounts()
        t.input = J.int(usage["input_tokens"]) ?? 0
        t.output = J.int(usage["output_tokens"]) ?? 0
        t.cacheRead = J.int(usage["cache_read_input_tokens"]) ?? 0
        let creation = J.int(usage["cache_creation_input_tokens"]) ?? 0
        if let detail = J.dict(usage["cache_creation"]) {
            t.cacheWrite1h = min(creation, J.int(detail["ephemeral_1h_input_tokens"]) ?? 0)
            t.cacheWrite = creation - t.cacheWrite1h
        } else {
            t.cacheWrite = creation
        }
        guard !t.isZero else { return }
        state.buckets[Self.dayKey(ts), default: [:]][model, default: TokenCounts()] += t
    }

    // MARK: - Codex

    private func scanCodex() -> (Int, [String]) {
        let home = Paths.codexHome
        let roots = [home.appendingPathComponent("sessions"), home.appendingPathComponent("archived_sessions")]
        let files = listFiles(in: roots) { $0.hasSuffix(".jsonl") || $0.hasSuffix(".jsonl.zst") }
        let plainPaths = Set(files.filter { $0.url.pathExtension == "jsonl" }.map(\.url.path))
        var notes: [String] = []
        let zstd = Shell.which("zstd")
        var skippedCompressed = 0

        var zstJobs: [(key: String, file: FileInfo, state: FileState?)] = []
        for file in files {
            let path = file.url.path
            let isZst = path.hasSuffix(".zst")
            let key = isZst ? String(path.dropLast(4)) : path
            if isZst && plainPaths.contains(key) { continue }   // 正在压缩，下次再读
            let state = cache!.codex[key]
            if let s = state, s.size == file.size, s.mtime == file.mtime { continue }

            if isZst {
                if zstd == nil { skippedCompressed += 1 } else { zstJobs.append((key, file, state)) }
                continue
            }
            var s = (state == nil || file.size < state!.offset) ? FileState(size: 0, mtime: 0, offset: 0) : state!
            let newOffset = Self.readLines(url: file.url, from: s.offset, headFilter: Self.codexHeadFilter) { line in
                Self.handleCodexLine(line, state: &s)
            }
            s.offset = newOffset
            s.size = file.size
            s.mtime = file.mtime
            cache!.codex[key] = s
            dirty = true
        }

        // 已压缩的历史会话：并行解压（首次扫描时数量较多）
        if let zstd, !zstJobs.isEmpty {
            var results = [FileState?](repeating: nil, count: zstJobs.count)
            let lock = NSLock()
            let stripes = min(4, zstJobs.count)
            DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
                for i in stride(from: stripe, to: zstJobs.count, by: stripes) {
                    let job = zstJobs[i]
                    let result = Self.scanCompressed(zstd: zstd, file: job.file, state: job.state)
                    lock.withLock { results[i] = result }
                }
            }
            for (i, job) in zstJobs.enumerated() {
                if let result = results[i] { cache!.codex[job.key] = result; dirty = true }
            }
        }
        if skippedCompressed > 0 {
            notes.append("有 \(skippedCompressed) 个已压缩的历史会话未统计，安装 zstd 后可计入（brew install zstd）")
        }
        return (cache!.codex.count, notes)
    }

    /// 流式解压并从上次的偏移处继续统计
    private static func scanCompressed(zstd: String, file: FileInfo, state: FileState?) -> FileState? {
        var s = state ?? FileState(size: 0, mtime: 0, offset: 0)
        let resumeFrom = s.offset
        var splitter = LineSplitter(skip: resumeFrom, headFilter: codexHeadFilter)
        let status = try? Shell.stream(zstd, ["-dcq", file.url.path]) { chunk in
            splitter.feed(chunk) { line in handleCodexLine(line, state: &s) }
        }
        guard status == 0 else { return nil }
        if splitter.total < resumeFrom {
            // 解压后的内容比已读部分还短（文件被替换），从头重新统计
            s = FileState(size: 0, mtime: 0, offset: 0)
            var again = LineSplitter(skip: 0, headFilter: codexHeadFilter)
            _ = try? Shell.stream(zstd, ["-dcq", file.url.path]) { chunk in
                again.feed(chunk) { line in handleCodexLine(line, state: &s) }
            }
        }
        s.offset = splitter.total
        s.size = file.size
        s.mtime = file.mtime
        s.compressed = true
        return s
    }

    private static func handleCodexLine(_ line: UnsafeRawBufferPointer, state: inout FileState) {
        let head = UnsafeRawBufferPointer(rebasing: line[..<min(line.count, LineSplitter.headSize)])
        if contains(head, kTurnContext) || contains(head, kSessionMeta) {
            if let obj = parse(line), let payload = J.dict(obj["payload"]), let model = J.string(payload["model"]) {
                state.model = model
            }
            return
        }
        guard contains(head, kTokenCount), let obj = parse(line),
              let payload = J.dict(obj["payload"]), J.string(payload["type"]) == "token_count",
              let info = J.dict(payload["info"]), let total = J.dict(info["total_token_usage"]) else { return }

        let input = J.int(total["input_tokens"]) ?? 0
        let cached = J.int(total["cached_input_tokens"]) ?? 0
        let cacheWrite = J.int(total["cache_write_input_tokens"]) ?? 0
        let current = TokenCounts(input: max(0, input - cached - cacheWrite), output: J.int(total["output_tokens"]) ?? 0,
                                  cacheRead: cached, cacheWrite: cacheWrite)
        let prev = state.lastTotal ?? TokenCounts()
        var delta = TokenCounts(input: current.input - prev.input, output: current.output - prev.output,
                                cacheRead: current.cacheRead - prev.cacheRead, cacheWrite: current.cacheWrite - prev.cacheWrite)
        if delta.input < 0 || delta.output < 0 || delta.cacheRead < 0 || delta.cacheWrite < 0 { delta = current }
        state.lastTotal = current
        guard !delta.isZero, let ts = J.string(obj["timestamp"]).flatMap(J.parseISO) else { return }
        state.buckets[dayKey(ts), default: [:]][state.model ?? "gpt-5", default: TokenCounts()] += delta
    }

    // MARK: - 底层工具

    static let kUsage = Array("\"usage\"".utf8)
    static let kAssistant = Array("\"assistant\"".utf8)
    static let kTokenCount = Array("\"token_count\"".utf8)
    static let kTurnContext = Array("\"turn_context\"".utf8)
    static let kSessionMeta = Array("\"session_meta\"".utf8)

    /// Codex 只关心这几类事件，类型字段位于行首
    static let codexHeadFilter: (UnsafeRawBufferPointer) -> Bool = { head in
        contains(head, kTokenCount) || contains(head, kTurnContext) || contains(head, kSessionMeta)
    }

    static func contains(_ buf: UnsafeRawBufferPointer, _ needle: [UInt8]) -> Bool {
        guard let base = buf.baseAddress, buf.count >= needle.count else { return false }
        return memmem(base, buf.count, needle, needle.count) != nil
    }

    static func parse(_ line: UnsafeRawBufferPointer) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
    }

    static func fnv1a(_ s: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    static func dayKey(_ date: Date) -> String {
        CostSummary.dayFormatter.string(from: date)
    }

    /// 从偏移处逐行读取文件（只处理以换行结尾的完整行），返回新的偏移
    static func readLines(url: URL, from offset: Int64, headFilter: ((UnsafeRawBufferPointer) -> Bool)? = nil,
                          _ body: (UnsafeRawBufferPointer) -> Void) -> Int64 {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return offset }
        defer { try? fh.close() }
        do { try fh.seek(toOffset: UInt64(offset)) } catch { return offset }
        var splitter = LineSplitter(skip: 0, headFilter: headFilter)
        var reading = true
        while reading {
            autoreleasepool {
                guard let chunk = try? fh.read(upToCount: 4 << 20), !chunk.isEmpty else { reading = false; return }
                splitter.feed(chunk, body)
            }
        }
        return offset + splitter.consumed
    }

    /// 增量切分行（线性复杂度）。
    /// - skip：跳过开头若干字节（断点续读）
    /// - headFilter：根据行首最多 512 字节判断该行是否需要；不需要的超长行直接丢弃、不缓存
    struct LineSplitter {
        static let headSize = 512
        private var pending = Data()
        /// 当前未结束行已看到的字节数（无论是否缓存）
        private var lineBytes: Int64 = 0
        private var discarding = false
        private var headAccepted = false
        private var toSkip: Int64
        private let headFilter: ((UnsafeRawBufferPointer) -> Bool)?
        /// 已输入的总字节数（含跳过部分）
        private(set) var total: Int64 = 0
        /// 已处理完的完整行字节数（不含跳过部分）
        private(set) var consumed: Int64 = 0

        init(skip: Int64, headFilter: ((UnsafeRawBufferPointer) -> Bool)? = nil) {
            toSkip = skip
            self.headFilter = headFilter
        }

        private func accepts(_ line: UnsafeRawBufferPointer) -> Bool {
            guard let headFilter else { return true }
            return headFilter(UnsafeRawBufferPointer(rebasing: line[..<min(line.count, Self.headSize)]))
        }

        mutating func feed(_ chunk: Data, _ body: (UnsafeRawBufferPointer) -> Void) {
            total += Int64(chunk.count)
            chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var begin = 0
                if toSkip > 0 {
                    let n = Int(min(toSkip, Int64(raw.count)))
                    toSkip -= Int64(n)
                    begin = n
                }
                autoreleasepool { process(raw, from: begin, body) }
            }
        }

        private mutating func process(_ raw: UnsafeRawBufferPointer, from begin: Int, _ body: (UnsafeRawBufferPointer) -> Void) {
            guard let base = raw.baseAddress else { return }
            var start = begin
            while start < raw.count {
                let nl = memchr(base + start, 0x0A, raw.count - start)
                let end = nl.map { base.distance(to: UnsafeRawPointer($0)) } ?? raw.count
                let piece = UnsafeRawBufferPointer(rebasing: raw[start..<end])

                guard nl != nil else {
                    // 行未结束：缓存（或丢弃）并等待下一块
                    lineBytes += Int64(piece.count)
                    if !discarding {
                        pending.append(contentsOf: piece)
                        if !headAccepted && pending.count >= Self.headSize {
                            if pending.withUnsafeBytes({ accepts($0) }) {
                                headAccepted = true
                            } else {
                                discarding = true
                                pending = Data()
                            }
                        }
                    }
                    break
                }

                if discarding {
                    // 丢弃的长行
                } else if pending.isEmpty {
                    // 常见情况：整行都在本块中，零拷贝
                    if !piece.isEmpty && accepts(piece) { body(piece) }
                } else {
                    pending.append(contentsOf: piece)
                    if headAccepted || pending.withUnsafeBytes({ accepts($0) }) {
                        pending.withUnsafeBytes { body($0) }
                    }
                }
                consumed += lineBytes + Int64(piece.count) + 1
                lineBytes = 0
                pending = Data()
                discarding = false
                headAccepted = false
                start = end + 1
            }
        }
    }

    /// 遍历完整行，返回已消费字节数
    static func forEachLine(_ raw: UnsafeRawBufferPointer, _ body: (UnsafeRawBufferPointer) -> Void) -> Int {
        guard let base = raw.baseAddress else { return 0 }
        var start = 0
        while start < raw.count, let nl = memchr(base + start, 0x0A, raw.count - start) {
            let end = base.distance(to: UnsafeRawPointer(nl))
            if end > start { body(UnsafeRawBufferPointer(rebasing: raw[start..<end])) }
            start = end + 1
        }
        return start
    }
}
