//! Antigravity 使用的 Google OAuth「已安装应用」客户端。
//! 仓库中不内置 client id / secret：运行时从本机已安装的 Antigravity 程序中读取，并缓存到设置里。
//! 也可用环境变量 CCBAR_ANTIGRAVITY_CLIENT_ID / CCBAR_ANTIGRAVITY_CLIENT_SECRET 指定。

use std::path::PathBuf;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use crate::util;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Pair {
    pub id: String,
    pub secret: String,
}

/// 客户端 ID 前缀（Google Cloud 项目编号，非机密）
const PROJECT_NUMBER: &str = "1071006060591";
static MEMO: Mutex<Option<Vec<Pair>>> = Mutex::new(None);

fn remembered_file() -> PathBuf {
    util::app_data().join("antigravity-client.json")
}

fn candidate_files() -> Vec<PathBuf> {
    let home = util::home();
    let local = util::env("LOCALAPPDATA").map(PathBuf::from).unwrap_or_else(|| home.join("AppData\\Local"));
    let mut out = vec![
        local.join("Programs\\antigravity\\resources\\app\\out\\main.js"),
        local.join("Programs\\antigravity\\resources\\bin\\language_server.exe"),
        local.join("Programs\\Antigravity\\resources\\bin\\language_server.exe"),
        local.join("Programs\\antigravity\\resources\\app\\extensions\\antigravity\\dist\\extension.js"),
        local.join("Programs\\Antigravity\\resources\\app\\out\\main.js"),
        local.join("Programs\\Antigravity Tools\\antigravity_tools.exe"),
        local.join("Antigravity Tools\\antigravity_tools.exe"),
        PathBuf::from("C:\\Program Files\\Antigravity Tools\\antigravity_tools.exe"),
        home.join(".local\\bin\\agy.exe"),
    ];
    if let Some(path) = util::env("PATH") {
        for dir in path.split(';') {
            out.push(PathBuf::from(dir).join("agy.exe"));
        }
    }
    out
}

/// 不需要扫描文件的候选：环境变量、上次验证可用的客户端
pub fn quick_candidates() -> Vec<Pair> {
    let mut out = vec![];
    if let (Some(id), Some(secret)) = (util::env("CCBAR_ANTIGRAVITY_CLIENT_ID"), util::env("CCBAR_ANTIGRAVITY_CLIENT_SECRET")) {
        out.push(Pair { id, secret });
    }
    if let Some(p) = std::fs::read(remembered_file()).ok().and_then(|b| serde_json::from_slice::<Pair>(&b).ok()) {
        if !out.contains(&p) {
            out.push(p);
        }
    }
    out
}

/// 全部候选（必要时扫描本机 Antigravity 程序，结果在进程内缓存）
pub fn candidates() -> Vec<Pair> {
    let mut out = quick_candidates();
    for p in scanned() {
        if !out.contains(&p) {
            out.push(p);
        }
    }
    out
}

pub fn remember(p: &Pair) {
    if let Ok(data) = serde_json::to_vec(p) {
        let _ = util::atomic_write(&remembered_file(), &data);
    }
}

fn scanned() -> Vec<Pair> {
    let mut memo = MEMO.lock().unwrap();
    if let Some(m) = memo.as_ref() {
        return m.clone();
    }
    let mut out: Vec<Pair> = vec![];
    for path in candidate_files() {
        let Some((ids, secrets)) = scan_file(&path) else { continue };
        let Some(id) = ids.first() else { continue };
        for secret in secrets {
            let p = Pair { id: id.clone(), secret };
            if !out.contains(&p) {
                out.push(p);
            }
        }
        if out.len() >= 4 {
            break;
        }
    }
    *memo = Some(out.clone());
    out
}

/// 分块流式扫描（language_server.exe 约 200MB，避免一次性读入内存）
fn scan_file(path: &std::path::Path) -> Option<(Vec<String>, Vec<String>)> {
    use std::io::Read;
    let mut f = std::fs::File::open(path).ok()?;
    let id_prefix = format!("{PROJECT_NUMBER}-");
    let (mut ids, mut secrets): (Vec<String>, Vec<String>) = (vec![], vec![]);
    let mut buf = vec![0u8; 8 << 20];
    let mut carry: Vec<u8> = vec![];
    loop {
        let n = f.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        let mut chunk = std::mem::take(&mut carry);
        chunk.extend_from_slice(&buf[..n]);
        for x in scan(&chunk, &id_prefix, lower_alnum, None, Some(".apps.googleusercontent.com")) {
            if !ids.contains(&x) {
                ids.push(x);
            }
        }
        for x in scan(&chunk, "GOCSPX-", secret_char, Some(28), None) {
            if !secrets.contains(&x) {
                secrets.push(x);
            }
        }
        // 保留末尾一段，防止跨块的匹配被截断
        carry = chunk[chunk.len().saturating_sub(160)..].to_vec();
    }
    Some((ids, secrets))
}

fn lower_alnum(b: u8) -> bool {
    b.is_ascii_lowercase() || b.is_ascii_digit()
}

fn secret_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
}

/// 在二进制中查找 `prefix + [charset]{n} (+ suffix)`，返回完整匹配（去重、保序）
pub fn scan(data: &[u8], prefix: &str, charset: fn(u8) -> bool, fixed: Option<usize>, suffix: Option<&str>) -> Vec<String> {
    let needle = prefix.as_bytes();
    let mut out: Vec<String> = vec![];
    let mut pos = 0;
    while pos + needle.len() <= data.len() {
        let Some(hit) = find(&data[pos..], needle) else { break };
        let start = pos + hit;
        let mut end = start + needle.len();
        while end < data.len() && charset(data[end]) {
            end += 1;
            if let Some(n) = fixed {
                if end - start - needle.len() == n {
                    break;
                }
            }
        }
        let body = end - start - needle.len();
        let mut ok = body >= 16 && fixed.map(|n| n == body).unwrap_or(true);
        if ok {
            if let Some(sfx) = suffix {
                let s = sfx.as_bytes();
                ok = data.len() >= end + s.len() && &data[end..end + s.len()] == s;
                end += s.len();
            }
        }
        if ok {
            if let Ok(s) = std::str::from_utf8(&data[start..end]) {
                if !out.iter().any(|x| x == s) {
                    out.push(s.to_string());
                }
            }
        }
        pos = start + needle.len();
    }
    out
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || hay.len() < needle.len() {
        return None;
    }
    let first = needle[0];
    let mut i = 0;
    while i + needle.len() <= hay.len() {
        match hay[i..hay.len() - needle.len() + 1].iter().position(|&b| b == first) {
            None => return None,
            Some(p) => {
                i += p;
                if &hay[i..i + needle.len()] == needle {
                    return Some(i);
                }
                i += 1;
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scans_ids_and_secrets() {
        // 测试数据在运行时拼出来，避免源码里出现形似真实密钥的字符串
        let id = format!("{PROJECT_NUMBER}-{}{}", "abcdefghijklmnop0123", ".apps.googleusercontent.com");
        let secret = format!("{}-{}", "GOCSPX", "A".repeat(28));
        let data = format!("..x\0{id}\0{secret}\0");
        let ids = scan(data.as_bytes(), &format!("{PROJECT_NUMBER}-"), lower_alnum, None, Some(".apps.googleusercontent.com"));
        assert_eq!(ids, vec![id]);
        let secrets = scan(data.as_bytes(), &format!("{}-", "GOCSPX"), secret_char, Some(28), None);
        assert_eq!(secrets, vec![secret]);
    }
}
