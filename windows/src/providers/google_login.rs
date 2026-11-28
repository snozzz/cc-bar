//! Antigravity 账号的原生 Google OAuth 登录（本地回环 + PKCE），无需先退出 agy。

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use base64::Engine;
use serde_json::json;
use sha2::{Digest, Sha256};

use super::oauth_client;
use crate::http;
use crate::model::*;
use crate::util;

const SCOPES: &str = "openid https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/userinfo.profile https://www.googleapis.com/auth/cclog https://www.googleapis.com/auth/experimentsandconfigs";

/// 打开浏览器完成授权，返回 agy 格式的凭据。cancel 置位后尽快返回
pub fn login(open_url: impl Fn(&str), cancel: Arc<AtomicBool>) -> PResult<Credential> {
    let client = oauth_client::quick_candidates()
        .into_iter()
        .next()
        .or_else(|| oauth_client::candidates().into_iter().next())
        .ok_or_else(|| ProviderError::Other("未找到本机 Antigravity 安装，无法发起登录".into()))?;
    let verifier = util::random_string(64);
    let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
    let state = util::random_string(24);

    let listener = TcpListener::bind("127.0.0.1:0").map_err(|_| ProviderError::Other("无法启动本地回调服务".into()))?;
    listener.set_nonblocking(true).ok();
    let port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
    let redirect = format!("http://127.0.0.1:{port}/oauth-callback");
    let url = format!(
        "https://accounts.google.com/o/oauth2/v2/auth?client_id={}&redirect_uri={}&response_type=code&scope={}&access_type=offline&prompt={}&include_granted_scopes=true&state={}&code_challenge={}&code_challenge_method=S256",
        http::encode(&client.id), http::encode(&redirect), http::encode(SCOPES), http::encode("consent select_account"),
        http::encode(&state), challenge
    );
    open_url(&url);

    let deadline = Instant::now() + Duration::from_secs(300);
    let code = loop {
        if cancel.load(Ordering::Relaxed) || Instant::now() > deadline {
            return Err(ProviderError::Other("已取消".into()));
        }
        match listener.accept() {
            Ok((stream, _)) => {
                if let Some(result) = handle(stream, &state) {
                    break result?;
                }
            }
            Err(_) => std::thread::sleep(Duration::from_millis(150)),
        }
    };

    let resp = http::post_form("https://oauth2.googleapis.com/token", &[
        ("code", &code),
        ("client_id", &client.id),
        ("client_secret", &client.secret),
        ("redirect_uri", &redirect),
        ("grant_type", "authorization_code"),
        ("code_verifier", &verifier),
    ])
    .map_err(|e| ProviderError::Other(format!("换取 token 失败：{e}")))?;
    let (Some(access), Some(refresh)) = (util::s(&resp, "access_token"), util::s(&resp, "refresh_token")) else {
        return Err(ProviderError::Other("换取 token 失败：响应缺少 token".into()));
    };
    oauth_client::remember(&client);
    let expires_in = util::f(&resp, "expires_in").unwrap_or(3599.0);
    let email = util::s(&resp, "id_token").and_then(|t| util::jwt_payload(&t)).and_then(|p| util::s(&p, "email")).unwrap_or_default();
    let v = json!({
        "token": {
            "access_token": access,
            "token_type": "Bearer",
            "refresh_token": refresh,
            "expiry": util::iso_string(util::now() + expires_in),
            "expires_in": expires_in as i64,
        },
        "auth_method": "consumer",
        "id_token_email": email,
    });
    Ok(Credential(v.as_object().cloned().unwrap_or_default()))
}

/// 处理一次回调请求：Some(Ok(code)) 成功，Some(Err) 被拒绝，None 继续等待
fn handle(mut stream: TcpStream, state: &str) -> Option<PResult<String>> {
    stream.set_nonblocking(false).ok();
    stream.set_read_timeout(Some(Duration::from_secs(5))).ok();
    let mut buf = [0u8; 16 * 1024];
    let n = stream.read(&mut buf).unwrap_or(0);
    let req = String::from_utf8_lossy(&buf[..n]);
    let path = req.lines().next().and_then(|l| l.split(' ').nth(1)).unwrap_or("");
    if !path.starts_with("/oauth-callback") {
        respond(&mut stream, "404 Not Found", "Not found");
        return None;
    }
    let query = path.split_once('?').map(|x| x.1).unwrap_or("");
    let mut params = std::collections::HashMap::new();
    for kv in query.split('&') {
        if let Some((k, v)) = kv.split_once('=') {
            params.insert(k.to_string(), decode(v));
        }
    }
    if let Some(err) = params.get("error") {
        respond(&mut stream, "200 OK", &page(false, err));
        return Some(Err(ProviderError::Other(format!("授权失败：{err}"))));
    }
    match (params.get("code"), params.get("state")) {
        (Some(code), Some(s)) if s == state => {
            respond(&mut stream, "200 OK", &page(true, "可以关闭此页面，返回 cc-bar。"));
            Some(Ok(code.clone()))
        }
        _ => {
            respond(&mut stream, "400 Bad Request", &page(false, "state 校验失败"));
            None
        }
    }
}

fn respond(stream: &mut TcpStream, status: &str, body: &str) {
    let head = format!("HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(body.as_bytes());
}

fn page(ok: bool, message: &str) -> String {
    let title = if ok { "✅ 登录成功" } else { "❌ 登录失败" };
    let escaped = message.replace('&', "&amp;").replace('<', "&lt;");
    format!(
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>cc-bar</title><style>body{{font:16px 'Segoe UI','Microsoft YaHei',sans-serif;display:flex;height:90vh;align-items:center;justify-content:center;background:#f6f6f7;color:#222}}div{{background:#fff;padding:32px 48px;border-radius:14px;box-shadow:0 4px 24px #0001;text-align:center}}h1{{font-size:22px;margin:0 0 8px}}</style></head><body><div><h1>{title}</h1><p>{escaped}</p></div></body></html>"
    )
}

fn decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => out.push(b' '),
            b'%' if i + 2 < bytes.len() => {
                if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                    out.push(v);
                    i += 2;
                }
            }
            b => out.push(b),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}
