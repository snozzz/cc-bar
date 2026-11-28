//! 极简 HTTP 客户端：基于系统 WinINet。
//! 好处是自动使用 Windows 的系统代理 / PAC 设置（国内用户几乎都依赖这个），TLS 由系统提供，无需额外依赖。

use std::ffi::c_void;
use std::sync::OnceLock;

use serde_json::Value;
use windows::core::PCWSTR;
use windows::Win32::Networking::WinInet::*;

use crate::util::{self, wide, Json};

#[derive(Debug, Clone)]
pub enum HttpError {
    Status(u16, String),
    Network(String),
    Invalid,
}

impl HttpError {
    pub fn status(&self) -> Option<u16> {
        match self {
            HttpError::Status(c, _) => Some(*c),
            _ => None,
        }
    }
    pub fn body(&self) -> &str {
        match self {
            HttpError::Status(_, b) => b,
            _ => "",
        }
    }
}

impl std::fmt::Display for HttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            HttpError::Status(code, body) => match code {
                401 | 403 => write!(f, "认证失败（{code}），请重新登录该账号"),
                429 => write!(f, "请求过于频繁（429），稍后自动重试"),
                _ => {
                    let snippet: String = body.chars().take(160).collect();
                    if snippet.is_empty() { write!(f, "HTTP {code}") } else { write!(f, "HTTP {code}：{snippet}") }
                }
            },
            HttpError::Network(m) => write!(f, "网络错误：{m}"),
            HttpError::Invalid => write!(f, "无效的服务器响应"),
        }
    }
}

const FLAG_SECURE: u32 = 0x0080_0000;
const FLAG_RELOAD: u32 = 0x8000_0000;
const FLAG_NO_CACHE_WRITE: u32 = 0x0400_0000;
const FLAG_NO_COOKIES: u32 = 0x0008_0000;
const FLAG_NO_UI: u32 = 0x0000_0200;
const FLAG_PRAGMA_NOCACHE: u32 = 0x0000_0100;
const FLAG_NO_AUTH: u32 = 0x0004_0000;
const QUERY_STATUS_CODE: u32 = 19 | 0x2000_0000;
const OPTION_CONNECT_TIMEOUT: u32 = 2;
const OPTION_SEND_TIMEOUT: u32 = 5;
const OPTION_RECEIVE_TIMEOUT: u32 = 6;
const OPTION_HTTP_DECODING: u32 = 65;

struct Handle(*mut c_void);
impl Drop for Handle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                let _ = InternetCloseHandle(self.0);
            }
        }
    }
}

fn session() -> Result<*mut c_void, HttpError> {
    static SESSION: OnceLock<usize> = OnceLock::new();
    let h = *SESSION.get_or_init(|| unsafe {
        let agent = wide(&format!("cc-bar/{}", util::VERSION));
        let h = InternetOpenW(PCWSTR(agent.as_ptr()), INTERNET_OPEN_TYPE_PRECONFIG.0, PCWSTR::null(), PCWSTR::null(), 0);
        if !h.is_null() {
            for (opt, ms) in [(OPTION_CONNECT_TIMEOUT, 20_000u32), (OPTION_SEND_TIMEOUT, 30_000), (OPTION_RECEIVE_TIMEOUT, 30_000)] {
                let _ = InternetSetOptionW(Some(h), opt, Some(&ms as *const u32 as *const c_void), 4);
            }
            let on: u32 = 1;
            let _ = InternetSetOptionW(Some(h), OPTION_HTTP_DECODING, Some(&on as *const u32 as *const c_void), 4);
        }
        h as usize
    });
    if h == 0 { Err(HttpError::Network("无法初始化 WinINet".into())) } else { Ok(h as *mut c_void) }
}

struct Url {
    https: bool,
    host: String,
    port: u16,
    path: String,
}

fn parse_url(url: &str) -> Option<Url> {
    let (https, rest) = if let Some(r) = url.strip_prefix("https://") {
        (true, r)
    } else if let Some(r) = url.strip_prefix("http://") {
        (false, r)
    } else {
        return None;
    };
    let (hostport, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, "/"),
    };
    let (host, port) = match hostport.rsplit_once(':') {
        Some((h, p)) => (h, p.parse().ok()?),
        None => (hostport, if https { 443 } else { 80 }),
    };
    Some(Url { https, host: host.to_string(), port, path: path.to_string() })
}

/// 发送请求，返回 (状态码, 响应体)。非 2xx 返回 HttpError::Status
pub fn request(method: &str, url: &str, headers: &[(&str, &str)], body: Option<&[u8]>) -> Result<Vec<u8>, HttpError> {
    let u = parse_url(url).ok_or(HttpError::Invalid)?;
    let sess = session()?;
    unsafe {
        let host = wide(&u.host);
        let conn = Handle(InternetConnectW(sess, PCWSTR(host.as_ptr()), u.port, PCWSTR::null(), PCWSTR::null(),
                                           INTERNET_SERVICE_HTTP, 0, None));
        if conn.0.is_null() {
            return Err(HttpError::Network(last_error()));
        }
        let verb = wide(method);
        let path = wide(&u.path);
        let mut flags = FLAG_RELOAD | FLAG_NO_CACHE_WRITE | FLAG_NO_COOKIES | FLAG_NO_UI | FLAG_PRAGMA_NOCACHE | FLAG_NO_AUTH;
        if u.https {
            flags |= FLAG_SECURE;
        }
        let req = Handle(HttpOpenRequestW(conn.0, PCWSTR(verb.as_ptr()), PCWSTR(path.as_ptr()), PCWSTR::null(),
                                          PCWSTR::null(), None, flags, None));
        if req.0.is_null() {
            return Err(HttpError::Network(last_error()));
        }
        let mut head = String::new();
        let mut has_accept = false;
        for (k, v) in headers {
            if k.eq_ignore_ascii_case("accept") {
                has_accept = true;
            }
            head.push_str(&format!("{k}: {v}\r\n"));
        }
        if !has_accept {
            head.push_str("Accept: application/json\r\n");
        }
        head.push_str("Accept-Encoding: gzip, deflate\r\n");
        let head_w: Vec<u16> = head.encode_utf16().collect();
        let (ptr, len) = match body {
            Some(b) => (Some(b.as_ptr() as *const c_void), b.len() as u32),
            None => (None, 0),
        };
        if HttpSendRequestW(req.0, Some(&head_w), ptr, len).is_err() {
            return Err(HttpError::Network(last_error()));
        }
        let mut status: u32 = 0;
        let mut size = 4u32;
        if HttpQueryInfoW(req.0, QUERY_STATUS_CODE, Some(&mut status as *mut u32 as *mut c_void), &mut size, None).is_err() {
            return Err(HttpError::Invalid);
        }
        let mut out = Vec::new();
        let mut buf = vec![0u8; 64 * 1024];
        loop {
            let mut read = 0u32;
            if InternetReadFile(req.0, buf.as_mut_ptr() as *mut c_void, buf.len() as u32, &mut read).is_err() {
                return Err(HttpError::Network(last_error()));
            }
            if read == 0 {
                break;
            }
            out.extend_from_slice(&buf[..read as usize]);
        }
        if (200..300).contains(&status) {
            Ok(out)
        } else {
            Err(HttpError::Status(status as u16, String::from_utf8_lossy(&out).into_owned()))
        }
    }
}

fn last_error() -> String {
    let code = unsafe { windows::Win32::Foundation::GetLastError().0 };
    match code {
        12002 => "请求超时".into(),
        12007 => "无法解析域名".into(),
        12029 | 12030 => "无法连接服务器（检查网络或代理）".into(),
        12157 | 12175 => "TLS 连接失败".into(),
        c => format!("WinINet 错误 {c}"),
    }
}

pub fn get_json(url: &str, headers: &[(&str, &str)]) -> Result<Json, HttpError> {
    let data = request("GET", url, headers, None)?;
    util::parse_obj(&data).ok_or(HttpError::Invalid)
}

pub fn post_json(url: &str, headers: &[(&str, &str)], body: &Value) -> Result<Json, HttpError> {
    let mut h: Vec<(&str, &str)> = headers.to_vec();
    h.push(("Content-Type", "application/json"));
    let data = request("POST", url, &h, Some(body.to_string().as_bytes()))?;
    util::parse_obj(&data).ok_or(HttpError::Invalid)
}

pub fn post_form(url: &str, fields: &[(&str, &str)]) -> Result<Json, HttpError> {
    let body = fields.iter().map(|(k, v)| format!("{}={}", encode(k), encode(v))).collect::<Vec<_>>().join("&");
    let data = request("POST", url, &[("Content-Type", "application/x-www-form-urlencoded")], Some(body.as_bytes()))?;
    util::parse_obj(&data).ok_or(HttpError::Invalid)
}

pub fn encode(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}
