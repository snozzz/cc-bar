//! Google Antigravity（agy CLI / Antigravity Tools）
//!
//! - 凭据：Windows 凭据管理器 `gemini:antigravity`（agy 通过 go-keyring 保存），值为 JSON 或 `go-keyring-base64:` 前缀
//! - 额度：cloudcode-pa `retrieveUserQuotaSummary`（分组 5 小时 / 每周）+ `fetchAvailableModels`
//! - 也可从 Antigravity Tools（~\.antigravity_tools\accounts）导入
//!
//! 本地保存格式：`{"token": {...}, "auth_method": "...", "id_token_email": "..."}`

use std::collections::HashMap;
use std::sync::Mutex;

use base64::Engine;
use serde_json::{json, Value};

use super::{oauth_client, Provider};
use crate::http::{self, HttpError};
use crate::model::*;
use crate::util::{self, Json};

const CRED_TARGET: &str = "gemini:antigravity";
const CRED_USER: &str = "antigravity";
const KEYRING_PREFIX: &str = "go-keyring-base64:";
const HOSTS: [&str; 2] = ["https://daily-cloudcode-pa.googleapis.com", "https://cloudcode-pa.googleapis.com"];

#[derive(Default)]
pub struct AntigravityProvider {
    project_cache: Mutex<HashMap<String, (Option<String>, Option<String>)>>,
}

impl AntigravityProvider {
    /// 从 Antigravity Tools 读取可导入的账号
    pub fn import_candidates(&self) -> Vec<Credential> {
        let dir = util::home().join(".antigravity_tools").join("accounts");
        let Ok(entries) = std::fs::read_dir(dir) else { return vec![] };
        entries
            .flatten()
            .filter(|e| e.path().extension().map(|x| x == "json").unwrap_or(false))
            .filter_map(|e| {
                let m = util::parse_obj(&std::fs::read(e.path()).ok()?)?;
                let token = util::o(&m, "token")?;
                let refresh = util::s(token, "refresh_token")?;
                let expiry = util::date(token, "expiry_timestamp").unwrap_or(0.0);
                let email = util::s(&m, "email").or_else(|| util::s(token, "email")).unwrap_or_default();
                let v = json!({
                    "token": {
                        "access_token": util::s(token, "access_token").unwrap_or_default(),
                        "token_type": "Bearer",
                        "refresh_token": refresh,
                        "expiry": util::iso_string(expiry),
                        "expires_in": util::i(token, "expires_in").unwrap_or(3599),
                    },
                    "auth_method": "consumer",
                    "id_token_email": email,
                });
                v.as_object().cloned().map(Credential)
            })
            .collect()
    }

    /// 依次尝试 OAuth 客户端：先用上次验证可用的，不行再扫描本机 Antigravity 程序
    pub fn refresh_request(refresh: &str) -> PResult<Json> {
        let mut tried: Vec<oauth_client::Pair> = vec![];
        let mut last = ProviderError::Refresh("未找到本机 Antigravity 安装（需要其 OAuth 客户端来刷新 token）".into());
        for phase in 0..2 {
            let list = if phase == 0 { oauth_client::quick_candidates() } else { oauth_client::candidates() };
            for client in list {
                if tried.contains(&client) {
                    continue;
                }
                tried.push(client.clone());
                match http::post_form("https://oauth2.googleapis.com/token", &[
                    ("client_id", &client.id),
                    ("client_secret", &client.secret),
                    ("refresh_token", refresh),
                    ("grant_type", "refresh_token"),
                ]) {
                    Ok(resp) => {
                        oauth_client::remember(&client);
                        return Ok(resp);
                    }
                    Err(e) => {
                        // invalid_grant：refresh token 本身已失效，换客户端也没用
                        if e.body().contains("invalid_grant") {
                            return Err(ProviderError::LoginExpired("invalid_grant".into()));
                        }
                        if e.status().is_none() {
                            return Err(ProviderError::Refresh(e.to_string()));
                        }
                        last = ProviderError::Refresh(e.to_string());
                    }
                }
            }
        }
        Err(last)
    }

    /// 确保 access token 有效（Google 刷新不会轮换 refresh token，对当前账号也安全）
    fn valid_token(&self, json: &mut Json, is_live: bool) -> PResult<(String, bool)> {
        let mut token = util::o(json, "token").cloned().unwrap_or_default();
        let expiry = util::date(&token, "expiry").unwrap_or(0.0);
        if let Some(access) = util::s(&token, "access_token") {
            if expiry - util::now() > 120.0 {
                return Ok((access, false));
            }
        }
        let refresh = util::s(&token, "refresh_token").ok_or_else(|| ProviderError::Refresh("缺少 refresh token".into()))?;
        let resp = Self::refresh_request(&refresh)?;
        let access = util::s(&resp, "access_token").ok_or_else(|| ProviderError::Refresh("响应缺少 access_token".into()))?;
        let expires_in = util::f(&resp, "expires_in").unwrap_or(3599.0);
        token.insert("access_token".into(), Value::String(access.clone()));
        token.insert("expires_in".into(), json!(expires_in as i64));
        token.insert("expiry".into(), Value::String(util::iso_string(util::now() + expires_in)));
        if let Some(r) = util::s(&resp, "refresh_token") {
            token.insert("refresh_token".into(), Value::String(r));
        }
        json.insert("token".into(), Value::Object(token));
        if is_live {
            let _ = self.activate(&Credential(json.clone()));
        }
        Ok((access, true))
    }

    fn call(method: &str, token: &str, body: &Value) -> Result<Json, HttpError> {
        let ua = format!("antigravity/cc-bar-{}", util::VERSION);
        let mut last = HttpError::Invalid;
        for host in HOSTS {
            match http::post_json(&format!("{host}/v1internal:{method}"), &[("Authorization", &format!("Bearer {token}")), ("User-Agent", &ua)], body) {
                Ok(j) => return Ok(j),
                Err(e) if matches!(e.status(), Some(401) | Some(403)) => return Err(e),
                Err(e) => last = e,
            }
        }
        Err(last)
    }

    fn plan_name(id: Option<&str>, name: Option<&str>) -> Option<String> {
        let id = id.unwrap_or("").to_lowercase();
        if id == "free-tier" {
            Some("Free".into())
        } else if id.contains("ultra") {
            Some("AI Ultra".into())
        } else if id.contains("pro") {
            Some("AI Pro".into())
        } else if id.contains("standard") {
            Some("Standard".into())
        } else {
            name.map(String::from)
        }
    }

    fn group_title(raw: Option<String>) -> String {
        match raw {
            None => "模型组".into(),
            Some(r) => {
                let l = r.to_lowercase();
                if l.contains("claude") && l.contains("gpt") { "Claude / GPT 模型".into() } else { r.replace(" models", " 模型") }
            }
        }
    }

    pub fn parse(models: &Json, summary: &Json) -> UsageSnapshot {
        let mut sections = vec![];
        // 1) 分组额度（5 小时 + 每周）
        for (gi, g) in util::a(summary, "groups").cloned().unwrap_or_default().iter().enumerate() {
            let Some(group) = g.as_object() else { continue };
            let mut windows = vec![];
            for b in util::a(group, "buckets").cloned().unwrap_or_default() {
                let Some(bucket) = b.as_object() else { continue };
                let Some(remaining) = util::f(bucket, "remainingFraction") else { continue };
                let secs = match util::s(bucket, "window").unwrap_or_default().to_lowercase().as_str() {
                    "5h" => Some(5.0 * 3600.0),
                    "weekly" => Some(7.0 * 86400.0),
                    "daily" => Some(86400.0),
                    _ => None,
                };
                let id = util::s(bucket, "bucketId").unwrap_or_else(|| format!("{gi}-{}", windows.len()));
                windows.push(RateWindow::new(id, window_title(secs), (1.0 - remaining) * 100.0, util::date(bucket, "resetTime"), secs));
            }
            windows.sort_by(|a, b| a.window_seconds.unwrap_or(0.0).total_cmp(&b.window_seconds.unwrap_or(0.0)));
            if !windows.is_empty() {
                sections.push(UsageSection::new(format!("group{gi}"), Some(Self::group_title(util::s(group, "displayName"))), windows));
            }
        }
        // 2) 模型额度
        struct M {
            key: String,
            name: String,
            remaining: f64,
            reset: Option<f64>,
        }
        let mut list: Vec<M> = vec![];
        if let Some(ms) = util::o(models, "models") {
            for (key, v) in ms {
                if key.starts_with("tab_") {
                    continue;
                }
                let Some(m) = v.as_object() else { continue };
                let (Some(name), Some(quota)) = (util::s(m, "displayName"), util::o(m, "quotaInfo")) else { continue };
                let Some(remaining) = util::f(quota, "remainingFraction") else { continue };
                if list.iter().any(|x| x.name == name) {
                    continue;
                }
                list.push(M { key: key.clone(), name, remaining, reset: util::date(quota, "resetTime") });
            }
        }
        list.sort_by(|a, b| a.name.cmp(&b.name));
        let gemini: Vec<&M> = list.iter().filter(|m| m.key.starts_with("gemini")).collect();
        if let Some(worst) = gemini.iter().min_by(|a, b| a.remaining.total_cmp(&b.remaining)) {
            sections.push(UsageSection::new("gemini", Some("Gemini 模型".into()), vec![RateWindow::new("gemini", "共享额度", (1.0 - worst.remaining) * 100.0, worst.reset, None)]));
        }
        // 没有分组汇总时，把非 Gemini 模型也单独列出
        if sections.len() == if gemini.is_empty() { 0 } else { 1 } {
            let others: Vec<RateWindow> = list.iter().filter(|m| !m.key.starts_with("gemini"))
                .map(|m| RateWindow::new(m.key.clone(), m.name.clone(), (1.0 - m.remaining) * 100.0, m.reset, None))
                .collect();
            if !others.is_empty() {
                sections.insert(0, UsageSection::new("others", Some("其它模型".into()), others));
            }
        }
        if !list.is_empty() {
            let mut all = UsageSection::new("models", Some("全部模型".into()),
                list.iter().map(|m| RateWindow::new(format!("m-{}", m.key), m.name.clone(), (1.0 - m.remaining) * 100.0, m.reset, None)).collect());
            all.collapsed = true;
            sections.push(all);
        }
        UsageSnapshot { sections, ..Default::default() }
    }
}

impl Provider for AntigravityProvider {
    fn id(&self) -> ProviderId {
        ProviderId::Antigravity
    }

    fn read_live(&self) -> Option<Credential> {
        let raw = crate::secret::cred_read(CRED_TARGET)?;
        let text = String::from_utf8(raw).ok()?;
        let bytes = match text.strip_prefix(KEYRING_PREFIX) {
            Some(b64) => base64::engine::general_purpose::STANDARD.decode(b64.trim()).ok()?,
            None => text.into_bytes(),
        };
        let m = util::parse_obj(&bytes)?;
        util::o(&m, "token")?;
        Some(Credential(m))
    }

    fn activate(&self, c: &Credential) -> PResult<()> {
        if util::o(c.json(), "token").is_none() {
            return Err(ProviderError::Invalid("缺少 token".into()));
        }
        let data = c.to_bytes();
        // 保持与现有条目相同的编码方式
        let prefixed = crate::secret::cred_read(CRED_TARGET).map(|r| r.starts_with(KEYRING_PREFIX.as_bytes())).unwrap_or(false);
        let value = if prefixed {
            format!("{KEYRING_PREFIX}{}", base64::engine::general_purpose::STANDARD.encode(&data)).into_bytes()
        } else {
            data
        };
        if crate::secret::cred_write(CRED_TARGET, CRED_USER, &value) { Ok(()) } else { Err(ProviderError::Other("写入凭据管理器失败".into())) }
    }

    fn fingerprint(&self, c: &Credential) -> String {
        util::o(c.json(), "token").and_then(|t| util::s(t, "refresh_token")).unwrap_or_default()
    }

    fn identify(&self, c: &Credential) -> PResult<AccountIdentity> {
        let mut json = c.json().clone();
        if let Some(email) = util::s(&json, "id_token_email") {
            return Ok(AccountIdentity { identity: email.to_lowercase(), email: Some(email), plan: None });
        }
        let (token, _) = self.valid_token(&mut json, false)?;
        let info = http::get_json("https://www.googleapis.com/oauth2/v2/userinfo", &[("Authorization", &format!("Bearer {token}"))])?;
        let email = util::s(&info, "email").ok_or_else(|| ProviderError::Invalid("无法获取邮箱".into()))?;
        Ok(AccountIdentity { identity: email.to_lowercase(), email: Some(email), plan: None })
    }

    fn fetch_usage(&self, c: &Credential, is_live: bool) -> PResult<(UsageSnapshot, Option<Credential>)> {
        let mut json = c.json().clone();
        let (token, did_refresh) = self.valid_token(&mut json, is_live)?;
        let refreshed = did_refresh.then(|| Credential(json.clone()));
        let email = util::s(&json, "id_token_email").unwrap_or_else(|| "-".into());

        let cached = self.project_cache.lock().unwrap().get(&email).cloned();
        let info = match cached {
            Some(i) => i,
            None => {
                let load = Self::call("loadCodeAssist", &token, &json!({"metadata": {"ideType": "ANTIGRAVITY", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"}}))?;
                let project = util::s(&load, "cloudaicompanionProject").or_else(|| util::o(&load, "cloudaicompanionProject").and_then(|p| util::s(p, "id")));
                let tier = util::o(&load, "paidTier").or_else(|| util::o(&load, "currentTier"));
                let plan = Self::plan_name(tier.and_then(|t| util::s(t, "id")).as_deref(), tier.and_then(|t| util::s(t, "name")).as_deref());
                self.project_cache.lock().unwrap().insert(email.clone(), (project.clone(), plan.clone()));
                (project, plan)
            }
        };
        let body = match &info.0 {
            Some(p) => json!({"project": p}),
            None => json!({}),
        };
        let (models, summary) = std::thread::scope(|s| {
            let m = s.spawn(|| Self::call("fetchAvailableModels", &token, &body).ok());
            let q = s.spawn(|| Self::call("retrieveUserQuotaSummary", &token, &body).ok());
            (m.join().ok().flatten(), q.join().ok().flatten())
        });
        if models.is_none() && summary.is_none() {
            return Err(ProviderError::Other("无法获取 Antigravity 额度".into()));
        }
        let mut snap = Self::parse(&models.unwrap_or_default(), &summary.unwrap_or_default());
        snap.plan = info.1;
        snap.email = util::s(&json, "id_token_email");
        Ok((snap, refreshed))
    }
}
