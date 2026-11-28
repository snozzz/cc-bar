//! 通用工具：路径、JSON 取值、时间、原子写文件、日志、宽字符串

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use chrono::{DateTime, Local, SecondsFormat, TimeZone, Utc};
use serde_json::{Map, Value};

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
pub const REPO_URL: &str = "https://github.com/snozzz/cc-bar";

// MARK: - 路径

pub fn env(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|s| !s.is_empty())
}

pub fn home() -> PathBuf {
    env("USERPROFILE").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("C:\\"))
}

/// %APPDATA%\cc-bar（账号、设置）
pub fn app_data() -> PathBuf {
    let dir = env("APPDATA").map(PathBuf::from).unwrap_or_else(|| home().join("AppData\\Roaming")).join("cc-bar");
    let _ = fs::create_dir_all(&dir);
    dir
}

/// %LOCALAPPDATA%\cc-bar（缓存、WebView2 数据、日志）
pub fn local_data() -> PathBuf {
    let dir = env("LOCALAPPDATA").map(PathBuf::from).unwrap_or_else(|| home().join("AppData\\Local")).join("cc-bar");
    let _ = fs::create_dir_all(&dir);
    dir
}

/// Claude Code 配置目录（支持 CLAUDE_CONFIG_DIR）
pub fn claude_config_dir() -> PathBuf {
    env("CLAUDE_CONFIG_DIR").map(|s| PathBuf::from(s.split(',').next().unwrap_or("").trim())).unwrap_or_else(|| home().join(".claude"))
}

/// ~/.claude.json（oauthAccount 等全局状态）
pub fn claude_global_config() -> PathBuf {
    match env("CLAUDE_CONFIG_DIR") {
        Some(_) => claude_config_dir().join(".claude.json"),
        None => home().join(".claude.json"),
    }
}

pub fn codex_home() -> PathBuf {
    env("CODEX_HOME").map(PathBuf::from).unwrap_or_else(|| home().join(".codex"))
}

/// 原子写文件（写临时文件后替换）
pub fn atomic_write(path: &Path, data: &[u8]) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension(format!("ccbar-{}.tmp", std::process::id()));
    {
        let mut f = fs::File::create(&tmp)?;
        f.write_all(data)?;
        f.sync_all().ok();
    }
    match fs::rename(&tmp, path) {
        Ok(()) => Ok(()),
        Err(e) => {
            let _ = fs::remove_file(&tmp);
            Err(e)
        }
    }
}

// MARK: - JSON

pub type Json = Map<String, Value>;

pub fn obj(v: &Value) -> Option<&Json> {
    v.as_object()
}

pub fn get<'a>(m: &'a Json, key: &str) -> Option<&'a Value> {
    m.get(key).filter(|v| !v.is_null())
}

pub fn s(m: &Json, key: &str) -> Option<String> {
    match get(m, key)? {
        Value::String(s) if !s.is_empty() => Some(s.clone()),
        _ => None,
    }
}

pub fn f(m: &Json, key: &str) -> Option<f64> {
    match get(m, key)? {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
}

pub fn i(m: &Json, key: &str) -> Option<i64> {
    match get(m, key)? {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().map(|x| x as i64)),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
}

pub fn b(m: &Json, key: &str) -> Option<bool> {
    match get(m, key)? {
        Value::Bool(b) => Some(*b),
        Value::String(s) => match s.as_str() {
            "true" => Some(true),
            "false" => Some(false),
            _ => None,
        },
        _ => None,
    }
}

pub fn o<'a>(m: &'a Json, key: &str) -> Option<&'a Json> {
    get(m, key)?.as_object()
}

pub fn a<'a>(m: &'a Json, key: &str) -> Option<&'a Vec<Value>> {
    get(m, key)?.as_array()
}

pub fn parse_obj(bytes: &[u8]) -> Option<Json> {
    match serde_json::from_slice::<Value>(bytes).ok()? {
        Value::Object(m) => Some(m),
        _ => None,
    }
}

/// JWT payload（不校验签名）
pub fn jwt_payload(token: &str) -> Option<Json> {
    use base64::Engine;
    let part = token.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(part.trim_end_matches('='))
        .ok()?;
    parse_obj(&bytes)
}

pub fn jwt_expiry(token: &str) -> Option<f64> {
    f(&jwt_payload(token)?, "exp")
}

// MARK: - 时间（统一用 Unix 秒，f64）

pub fn now() -> f64 {
    Utc::now().timestamp_millis() as f64 / 1000.0
}

/// 数字（秒或毫秒）或 ISO 8601 字符串
pub fn date(m: &Json, key: &str) -> Option<f64> {
    match get(m, key)? {
        Value::Number(n) => {
            let v = n.as_f64()?;
            Some(if v > 10_000_000_000.0 { v / 1000.0 } else { v })
        }
        Value::String(s) => parse_iso(s),
        _ => None,
    }
}

pub fn parse_iso(s: &str) -> Option<f64> {
    DateTime::parse_from_rfc3339(s.trim())
        .ok()
        .map(|d| d.timestamp_millis() as f64 / 1000.0)
        .or_else(|| {
            // 无时区的写法按 UTC 处理
            chrono::NaiveDateTime::parse_from_str(s.trim(), "%Y-%m-%dT%H:%M:%S%.f")
                .ok()
                .map(|d| d.and_utc().timestamp_millis() as f64 / 1000.0)
        })
}

pub fn iso_string(t: f64) -> String {
    Utc.timestamp_millis_opt((t * 1000.0) as i64)
        .single()
        .unwrap_or_else(Utc::now)
        .to_rfc3339_opts(SecondsFormat::Millis, true)
}

/// 本地日期键 yyyy-MM-dd
pub fn day_key(t: f64) -> String {
    Local
        .timestamp_millis_opt((t * 1000.0) as i64)
        .single()
        .map(|d| d.format("%Y-%m-%d").to_string())
        .unwrap_or_default()
}

// MARK: - 日志（%LOCALAPPDATA%\cc-bar\cc-bar.log，超过 1MB 轮换）

static LOG_LOCK: Mutex<()> = Mutex::new(());

pub fn log(msg: impl AsRef<str>) {
    let _g = LOG_LOCK.lock();
    let path = local_data().join("cc-bar.log");
    if fs::metadata(&path).map(|m| m.len() > 1 << 20).unwrap_or(false) {
        let _ = fs::rename(&path, path.with_extension("log.1"));
    }
    if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(&path) {
        let _ = writeln!(f, "{} {}", Local::now().format("%m-%d %H:%M:%S"), msg.as_ref());
    }
}

// MARK: - 宽字符串

pub fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

/// 把字符串写入固定长度的 UTF-16 数组（截断并以 0 结尾）
pub fn fill_wide(dst: &mut [u16], s: &str) {
    let mut n = 0;
    for (slot, c) in dst.iter_mut().zip(s.encode_utf16()) {
        *slot = c;
        n += 1;
    }
    let end = n.min(dst.len().saturating_sub(1));
    dst[end] = 0;
}

pub fn random_string(len: usize) -> String {
    const CHARS: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~";
    let mut buf = vec![0u8; len];
    crate::secret::random_bytes(&mut buf);
    buf.iter().map(|b| CHARS[(*b as usize) % CHARS.len()] as char).collect()
}

/// 命令行参数安全引用（cmd.exe 批处理里用）
pub fn cmd_quote(s: &str) -> String {
    format!("\"{}\"", s.replace('"', "\"\""))
}
