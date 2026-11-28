//! 成本统计：增量扫描本地会话日志，按 API 价格折算。逻辑与 macOS 版一致。
//!
//! - Claude Code：`<配置目录>\projects\**\*.jsonl` 中 assistant 消息的 `message.usage`，按 message.id + requestId 去重
//! - Codex：`%CODEX_HOME%\sessions\**\rollout-*.jsonl(.zst)` 中 token_count 事件的累计值差分，模型取自 turn_context
//!
//! 每个文件记录已读字节偏移，下次只解析新增内容；被 CLI 清理掉的旧日志，其统计结果会保留。

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::model::ProviderId;
use crate::util::{self, Json};

// MARK: - 数据

#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(from = "[i64; 5]", into = "[i64; 5]")]
pub struct Tokens {
    pub input: i64,
    pub output: i64,
    pub cache_read: i64,
    pub cache_write: i64,
    pub cache_write_1h: i64,
}

impl From<[i64; 5]> for Tokens {
    fn from(a: [i64; 5]) -> Self {
        Tokens { input: a[0], output: a[1], cache_read: a[2], cache_write: a[3], cache_write_1h: a[4] }
    }
}
impl From<Tokens> for [i64; 5] {
    fn from(t: Tokens) -> Self {
        [t.input, t.output, t.cache_read, t.cache_write, t.cache_write_1h]
    }
}

impl Tokens {
    pub fn total(&self) -> i64 {
        self.input + self.output + self.cache_read + self.cache_write + self.cache_write_1h
    }
    fn add(&mut self, o: &Tokens) {
        self.input += o.input;
        self.output += o.output;
        self.cache_read += o.cache_read;
        self.cache_write += o.cache_write;
        self.cache_write_1h += o.cache_write_1h;
    }
}

/// 日期(yyyy-MM-dd) → 模型 → token
type DayBuckets = BTreeMap<String, BTreeMap<String, Tokens>>;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct FileState {
    size: u64,
    mtime: f64,
    offset: u64,
    #[serde(default)]
    buckets: DayBuckets,
    /// Claude：该文件首次出现的消息去重键
    #[serde(default, skip_serializing_if = "Option::is_none")]
    keys: Option<Vec<u64>>,
    /// Codex：上一次的累计用量 / 当前模型
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_total: Option<Tokens>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    model: Option<String>,
}

#[derive(Default, Serialize, Deserialize)]
struct ScanCache {
    version: u32,
    claude: HashMap<String, FileState>,
    codex: HashMap<String, FileState>,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Period {
    pub cost: f64,
    pub tokens: TokensOut,
    pub unpriced_tokens: i64,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TokensOut {
    pub input: i64,
    pub output: i64,
    pub cache_read: i64,
    pub cache_write: i64,
    pub total: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct Daily {
    pub day: String,
    pub cost: f64,
    pub tokens: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct ModelCost {
    pub model: String,
    pub cost: f64,
    pub tokens: i64,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Summary {
    pub today: Period,
    pub last7: Period,
    pub last30: Period,
    pub all_time: Period,
    pub daily: Vec<Daily>,
    pub top_models: Vec<ModelCost>,
    pub first_day: Option<String>,
    pub notes: Vec<String>,
}

impl Period {
    fn add(&mut self, cost: f64, t: &Tokens, priced: bool) {
        self.cost += cost;
        self.tokens.input += t.input;
        self.tokens.output += t.output;
        self.tokens.cache_read += t.cache_read;
        self.tokens.cache_write += t.cache_write + t.cache_write_1h;
        self.tokens.total += t.total();
        if !priced {
            self.unpriced_tokens += t.total();
        }
    }
}

fn build(buckets: &DayBuckets) -> Summary {
    let pricing = crate::pricing::shared();
    let mut s = Summary::default();
    let today = chrono::Local::now().date_naive();
    let key = |d: chrono::NaiveDate| d.format("%Y-%m-%d").to_string();
    let today_key = key(today);
    let key7 = key(today - chrono::Duration::days(6));
    let key30 = key(today - chrono::Duration::days(29));
    let mut per_day: HashMap<String, (f64, i64)> = HashMap::new();
    let mut per_model: HashMap<String, (f64, i64)> = HashMap::new();
    for (day, models) in buckets {
        for (model, t) in models {
            let price = pricing.price(model);
            let cost = price.map(|p| p.cost(t)).unwrap_or(0.0);
            let priced = price.is_some();
            s.all_time.add(cost, t, priced);
            if day.as_str() >= key30.as_str() && day.as_str() <= today_key.as_str() {
                s.last30.add(cost, t, priced);
                let d = per_day.entry(day.clone()).or_default();
                d.0 += cost;
                d.1 += t.total();
                let m = per_model.entry(model.clone()).or_default();
                m.0 += cost;
                m.1 += t.total();
            }
            if day.as_str() >= key7.as_str() && day.as_str() <= today_key.as_str() {
                s.last7.add(cost, t, priced);
            }
            if *day == today_key {
                s.today.add(cost, t, priced);
            }
        }
    }
    s.daily = (0..30)
        .rev()
        .map(|off| {
            let k = key(today - chrono::Duration::days(off));
            let v = per_day.get(&k).copied().unwrap_or_default();
            Daily { day: k, cost: v.0, tokens: v.1 }
        })
        .collect();
    let mut top: Vec<ModelCost> = per_model.into_iter().map(|(model, (cost, tokens))| ModelCost { model, cost, tokens }).collect();
    top.sort_by(|a, b| b.cost.total_cmp(&a.cost).then(b.tokens.cmp(&a.tokens)));
    s.top_models = top;
    s.first_day = buckets.keys().next().cloned();
    s
}

// MARK: - 扫描器

const CACHE_VERSION: u32 = 1;

pub struct Scanner {
    inner: Mutex<Inner>,
}

struct Inner {
    cache: Option<ScanCache>,
    seen_claude: HashSet<u64>,
    dirty: bool,
}

fn cache_file() -> PathBuf {
    util::local_data().join(format!("cost-v{CACHE_VERSION}.json"))
}

pub fn shared() -> &'static Scanner {
    static S: std::sync::OnceLock<Scanner> = std::sync::OnceLock::new();
    S.get_or_init(|| Scanner { inner: Mutex::new(Inner { cache: None, seen_claude: HashSet::new(), dirty: false }) })
}

struct FileInfo {
    path: PathBuf,
    size: u64,
    mtime: f64,
}

fn list_files(root: &Path, matches: &dyn Fn(&str) -> bool, out: &mut Vec<FileInfo>) {
    let Ok(entries) = fs::read_dir(root) else { return };
    for e in entries.flatten() {
        let Ok(ft) = e.file_type() else { continue };
        let name = e.file_name().to_string_lossy().to_string();
        if name.starts_with('.') {
            continue;
        }
        if ft.is_dir() {
            list_files(&e.path(), matches, out);
        } else if ft.is_file() && matches(&name) {
            if let Ok(m) = e.metadata() {
                let mtime = m.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_secs_f64()).unwrap_or(0.0);
                out.push(FileInfo { path: e.path(), size: m.len(), mtime });
            }
        }
    }
}

impl Scanner {
    /// 扫描并返回成本汇总（Antigravity 本地无 token 日志，返回 None）
    pub fn summary(&self, provider: ProviderId) -> Option<Summary> {
        let mut g = self.inner.lock().unwrap();
        g.load();
        let s = match provider {
            ProviderId::Claude => {
                g.scan_claude();
                build(&merge(&g.cache.as_ref().unwrap().claude))
            }
            ProviderId::Codex => {
                g.scan_codex();
                build(&merge(&g.cache.as_ref().unwrap().codex))
            }
            ProviderId::Antigravity => return None,
        };
        g.save();
        Some(s)
    }

    /// 清空缓存并重新统计
    pub fn reset(&self) {
        let mut g = self.inner.lock().unwrap();
        g.cache = Some(ScanCache { version: CACHE_VERSION, ..Default::default() });
        g.seen_claude.clear();
        let _ = fs::remove_file(cache_file());
    }
}

fn merge(files: &HashMap<String, FileState>) -> DayBuckets {
    let mut out = DayBuckets::new();
    for st in files.values() {
        for (day, models) in &st.buckets {
            for (model, t) in models {
                out.entry(day.clone()).or_default().entry(model.clone()).or_default().add(t);
            }
        }
    }
    out
}

impl Inner {
    fn load(&mut self) {
        if self.cache.is_some() {
            return;
        }
        let cache = fs::read(cache_file())
            .ok()
            .and_then(|b| serde_json::from_slice::<ScanCache>(&b).ok())
            .filter(|c| c.version == CACHE_VERSION)
            .unwrap_or(ScanCache { version: CACHE_VERSION, ..Default::default() });
        for st in cache.claude.values() {
            self.seen_claude.extend(st.keys.iter().flatten());
        }
        self.cache = Some(cache);
    }

    fn save(&mut self) {
        if !self.dirty {
            return;
        }
        if let Ok(data) = serde_json::to_vec(self.cache.as_ref().unwrap()) {
            let _ = util::atomic_write(&cache_file(), &data);
        }
        self.dirty = false;
    }

    fn scan_claude(&mut self) {
        let mut files = vec![];
        list_files(&util::claude_config_dir().join("projects"), &|n| n.ends_with(".jsonl"), &mut files);
        for file in files {
            let key = file.path.display().to_string();
            let cache = self.cache.as_mut().unwrap();
            let mut state = cache.claude.get(&key).cloned();
            if let Some(s) = &state {
                if s.size == file.size && s.mtime == file.mtime {
                    continue;
                }
            }
            if state.as_ref().map(|s| file.size < s.offset).unwrap_or(true) {
                // 新文件或被重写：撤销其旧的去重键后从头解析
                if let Some(old) = state.as_ref().and_then(|s| s.keys.as_ref()) {
                    for k in old {
                        self.seen_claude.remove(k);
                    }
                }
                state = Some(FileState { keys: Some(vec![]), ..Default::default() });
            }
            let mut s = state.unwrap();
            let seen = &mut self.seen_claude;
            let offset = read_lines(&file.path, s.offset, None, |line| handle_claude(line, &mut s, seen));
            s.offset = offset;
            s.size = file.size;
            s.mtime = file.mtime;
            self.cache.as_mut().unwrap().claude.insert(key, s);
            self.dirty = true;
        }
    }

    fn scan_codex(&mut self) {
        let home = util::codex_home();
        let mut files = vec![];
        let m = |n: &str| n.ends_with(".jsonl") || n.ends_with(".jsonl.zst");
        list_files(&home.join("sessions"), &m, &mut files);
        list_files(&home.join("archived_sessions"), &m, &mut files);
        let plain: HashSet<String> = files.iter().filter(|f| f.path.extension().map(|e| e == "jsonl").unwrap_or(false)).map(|f| f.path.display().to_string()).collect();
        for file in files {
            let path = file.path.display().to_string();
            let is_zst = path.ends_with(".zst");
            let key = if is_zst { path[..path.len() - 4].to_string() } else { path.clone() };
            if is_zst && plain.contains(&key) {
                continue; // 正在压缩，下次再读
            }
            let state = self.cache.as_ref().unwrap().codex.get(&key).cloned();
            if let Some(s) = &state {
                if s.size == file.size && s.mtime == file.mtime {
                    continue;
                }
            }
            let result = if is_zst {
                scan_compressed(&file, state)
            } else {
                let mut s = match state {
                    Some(s) if file.size >= s.offset => s,
                    _ => FileState::default(),
                };
                let offset = read_lines(&file.path, s.offset, Some(codex_head), |line| handle_codex(line, &mut s));
                s.offset = offset;
                s.size = file.size;
                s.mtime = file.mtime;
                Some(s)
            };
            if let Some(s) = result {
                self.cache.as_mut().unwrap().codex.insert(key, s);
                self.dirty = true;
            }
        }
    }
}

/// 流式解压 .zst 并从上次的偏移处继续统计
fn scan_compressed(file: &FileInfo, state: Option<FileState>) -> Option<FileState> {
    let run = |skip: u64, s: &mut FileState| -> Option<u64> {
        let f = fs::File::open(&file.path).ok()?;
        let mut dec = ruzstd::decoding::StreamingDecoder::new(std::io::BufReader::new(f)).ok()?;
        let mut splitter = LineSplitter::new(skip, Some(codex_head));
        let mut buf = vec![0u8; 1 << 20];
        loop {
            let n = dec.read(&mut buf).ok()?;
            if n == 0 {
                break;
            }
            splitter.feed(&buf[..n], &mut |line| handle_codex(line, s));
        }
        Some(splitter.total)
    };
    let mut s = state.unwrap_or_default();
    let resume = s.offset;
    let mut total = run(resume, &mut s)?;
    if total < resume {
        // 解压后的内容比已读部分还短（文件被替换），从头重新统计
        s = FileState::default();
        total = run(0, &mut s)?;
    }
    s.offset = total;
    s.size = file.size;
    s.mtime = file.mtime;
    Some(s)
}

fn parse(line: &[u8]) -> Option<Json> {
    util::parse_obj(line)
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

fn fnv1a(s: &str) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in s.bytes() {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn handle_claude(line: &[u8], state: &mut FileState, seen: &mut HashSet<u64>) {
    if !contains(line, b"\"usage\"") || !contains(line, b"\"assistant\"") {
        return;
    }
    let Some(obj) = parse(line) else { return };
    if util::s(&obj, "type").as_deref() != Some("assistant") {
        return;
    }
    let Some(msg) = util::o(&obj, "message") else { return };
    let Some(usage) = util::o(msg, "usage") else { return };
    let model = util::s(msg, "model").unwrap_or_else(|| "unknown".into());
    if model == "<synthetic>" {
        return;
    }
    if let Some(id) = util::s(msg, "id") {
        let key = fnv1a(&format!("{id}:{}", util::s(&obj, "requestId").unwrap_or_default()));
        if !seen.insert(key) {
            return;
        }
        state.keys.get_or_insert_with(Vec::new).push(key);
    }
    let Some(ts) = util::s(&obj, "timestamp").and_then(|t| util::parse_iso(&t)) else { return };
    let creation = util::i(usage, "cache_creation_input_tokens").unwrap_or(0);
    let mut t = Tokens {
        input: util::i(usage, "input_tokens").unwrap_or(0),
        output: util::i(usage, "output_tokens").unwrap_or(0),
        cache_read: util::i(usage, "cache_read_input_tokens").unwrap_or(0),
        ..Default::default()
    };
    match util::o(usage, "cache_creation") {
        Some(d) => {
            t.cache_write_1h = creation.min(util::i(d, "ephemeral_1h_input_tokens").unwrap_or(0));
            t.cache_write = creation - t.cache_write_1h;
        }
        None => t.cache_write = creation,
    }
    if t.total() == 0 {
        return;
    }
    state.buckets.entry(util::day_key(ts)).or_default().entry(model).or_default().add(&t);
}

fn codex_head(head: &[u8]) -> bool {
    contains(head, b"\"token_count\"") || contains(head, b"\"turn_context\"") || contains(head, b"\"session_meta\"")
}

fn handle_codex(line: &[u8], state: &mut FileState) {
    let head = &line[..line.len().min(HEAD_SIZE)];
    if contains(head, b"\"turn_context\"") || contains(head, b"\"session_meta\"") {
        if let Some(model) = parse(line).and_then(|o| util::o(&o, "payload").and_then(|p| util::s(p, "model"))) {
            state.model = Some(model);
        }
        return;
    }
    if !contains(head, b"\"token_count\"") {
        return;
    }
    let Some(obj) = parse(line) else { return };
    let Some(payload) = util::o(&obj, "payload") else { return };
    if util::s(payload, "type").as_deref() != Some("token_count") {
        return;
    }
    let Some(total) = util::o(payload, "info").and_then(|i| util::o(i, "total_token_usage")) else { return };
    let input = util::i(total, "input_tokens").unwrap_or(0);
    let cached = util::i(total, "cached_input_tokens").unwrap_or(0);
    let cache_write = util::i(total, "cache_write_input_tokens").unwrap_or(0);
    let current = Tokens {
        input: (input - cached - cache_write).max(0),
        output: util::i(total, "output_tokens").unwrap_or(0),
        cache_read: cached,
        cache_write,
        cache_write_1h: 0,
    };
    let prev = state.last_total.unwrap_or_default();
    let mut delta = Tokens {
        input: current.input - prev.input,
        output: current.output - prev.output,
        cache_read: current.cache_read - prev.cache_read,
        cache_write: current.cache_write - prev.cache_write,
        cache_write_1h: 0,
    };
    if delta.input < 0 || delta.output < 0 || delta.cache_read < 0 || delta.cache_write < 0 {
        delta = current;
    }
    state.last_total = Some(current);
    if delta.total() == 0 {
        return;
    }
    let Some(ts) = util::s(&obj, "timestamp").and_then(|t| util::parse_iso(&t)) else { return };
    let model = state.model.clone().unwrap_or_else(|| "gpt-5".into());
    state.buckets.entry(util::day_key(ts)).or_default().entry(model).or_default().add(&delta);
}

/// 从偏移处逐行读取文件（只处理以换行结尾的完整行），返回新的偏移
fn read_lines(path: &Path, offset: u64, head: Option<fn(&[u8]) -> bool>, mut body: impl FnMut(&[u8])) -> u64 {
    let Ok(mut f) = fs::File::open(path) else { return offset };
    if f.seek(SeekFrom::Start(offset)).is_err() {
        return offset;
    }
    let mut splitter = LineSplitter::new(0, head);
    let mut buf = vec![0u8; 4 << 20];
    loop {
        match f.read(&mut buf) {
            Ok(0) | Err(_) => break,
            Ok(n) => splitter.feed(&buf[..n], &mut body),
        }
    }
    offset + splitter.consumed
}

const HEAD_SIZE: usize = 512;

/// 增量切分行（线性复杂度）。headFilter 根据行首 512 字节判断是否需要，不需要的超长行直接丢弃不缓存
struct LineSplitter {
    pending: Vec<u8>,
    line_bytes: u64,
    discarding: bool,
    head_accepted: bool,
    to_skip: u64,
    head: Option<fn(&[u8]) -> bool>,
    /// 已输入的总字节数（含跳过部分）
    total: u64,
    /// 已处理完的完整行字节数（不含跳过部分）
    consumed: u64,
}

impl LineSplitter {
    fn new(skip: u64, head: Option<fn(&[u8]) -> bool>) -> Self {
        LineSplitter { pending: vec![], line_bytes: 0, discarding: false, head_accepted: false, to_skip: skip, head, total: 0, consumed: 0 }
    }

    fn accepts(&self, line: &[u8]) -> bool {
        self.head.map(|f| f(&line[..line.len().min(HEAD_SIZE)])).unwrap_or(true)
    }

    fn feed(&mut self, chunk: &[u8], body: &mut dyn FnMut(&[u8])) {
        self.total += chunk.len() as u64;
        let mut start = 0;
        if self.to_skip > 0 {
            let n = self.to_skip.min(chunk.len() as u64) as usize;
            self.to_skip -= n as u64;
            start = n;
        }
        while start < chunk.len() {
            let nl = chunk[start..].iter().position(|&b| b == b'\n').map(|p| start + p);
            let end = nl.unwrap_or(chunk.len());
            let piece = &chunk[start..end];
            let Some(nl) = nl else {
                // 行未结束：缓存（或丢弃）并等待下一块
                self.line_bytes += piece.len() as u64;
                if !self.discarding {
                    self.pending.extend_from_slice(piece);
                    if !self.head_accepted && self.pending.len() >= HEAD_SIZE {
                        if self.accepts(&self.pending) {
                            self.head_accepted = true;
                        } else {
                            self.discarding = true;
                            self.pending = vec![];
                        }
                    }
                }
                break;
            };
            if self.discarding {
                // 丢弃的长行
            } else if self.pending.is_empty() {
                let mut line = piece;
                if line.last() == Some(&b'\r') {
                    line = &line[..line.len() - 1];
                }
                if !line.is_empty() && self.accepts(line) {
                    body(line);
                }
            } else {
                self.pending.extend_from_slice(piece);
                let mut line = std::mem::take(&mut self.pending);
                if line.last() == Some(&b'\r') {
                    line.pop();
                }
                if self.head_accepted || self.accepts(&line) {
                    body(&line);
                }
            }
            self.consumed += self.line_bytes + piece.len() as u64 + 1;
            self.line_bytes = 0;
            self.pending.clear();
            self.discarding = false;
            self.head_accepted = false;
            start = nl + 1;
        }
    }
}

/// 价格表刷新后重算需要的 Value 工具
pub fn to_value(s: &Summary) -> Value {
    serde_json::to_value(s).unwrap_or(Value::Null)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splitter_handles_partial_lines_and_crlf() {
        let mut s = LineSplitter::new(0, None);
        let mut out: Vec<String> = vec![];
        s.feed(b"ab\r\ncd", &mut |l| out.push(String::from_utf8_lossy(l).into()));
        s.feed(b"e\nf", &mut |l| out.push(String::from_utf8_lossy(l).into()));
        assert_eq!(out, vec!["ab", "cde"]);
        assert_eq!(s.consumed, 8); // "ab\r\n" + "cde\n"，未结束的 "f" 不计入
        assert_eq!(s.total, 9);
    }

    #[test]
    fn splitter_skips_and_filters_long_lines() {
        let mut s = LineSplitter::new(3, Some(codex_head));
        let mut n = 0;
        let long = format!("{}\n", "x".repeat(2000));
        s.feed(b"xx\n", &mut |_| n += 1);
        s.feed(long.as_bytes(), &mut |_| n += 1);
        s.feed(b"{\"type\":\"token_count\"}\n", &mut |_| n += 1);
        assert_eq!(n, 1);
    }

    #[test]
    fn codex_token_deltas() {
        let mut st = FileState::default();
        handle_codex(br#"{"type":"turn_context","payload":{"model":"gpt-5.6-sol"}}"#, &mut st);
        let line = |inp: i64, out: i64| format!(r#"{{"timestamp":"2026-11-28T10:00:00Z","type":"event_msg","payload":{{"type":"token_count","info":{{"total_token_usage":{{"input_tokens":{inp},"cached_input_tokens":0,"output_tokens":{out}}}}}}}}}"#);
        handle_codex(line(100, 10).as_bytes(), &mut st);
        handle_codex(line(150, 30).as_bytes(), &mut st);
        let day = st.buckets.values().next().unwrap();
        let t = day.get("gpt-5.6-sol").unwrap();
        assert_eq!((t.input, t.output), (150, 30));
    }
}
