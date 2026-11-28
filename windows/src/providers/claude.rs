//! Claude Code（claude.ai 订阅）
//!
//! - 凭据：Windows 上为 `<配置目录>\.credentials.json`（明文，Claude Code 自己的格式），兼容凭据管理器
//! - 账号信息：`~\.claude.json` 的 `oauthAccount`
//! - 额度：GET https://api.anthropic.com/api/oauth/usage；身份：/api/oauth/profile
//!
//! 本地保存格式：`{"claudeAiOauth": {...}, "oauthAccount": {...}}`

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde_json::{json, Value};

use super::{user_agent, Provider};
use crate::http::{self, HttpError};
use crate::model::*;
use crate::util::{self, Json};

const CLIENT_ID: &str = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";
const TOKEN_URLS: [&str; 2] = ["https://platform.claude.com/v1/oauth/token", "https://console.anthropic.com/v1/oauth/token"];
const USAGE_URL: &str = "https://api.anthropic.com/api/oauth/usage";
const PROFILE_URL: &str = "https://api.anthropic.com/api/oauth/profile";
const CRED_TARGET: &str = "Claude Code-credentials";

#[derive(Default)]
pub struct ClaudeProvider {
    identity_cache: Mutex<HashMap<String, AccountIdentity>>,
}

fn credentials_file() -> PathBuf {
    util::claude_config_dir().join(".credentials.json")
}

fn read_json_file(path: &Path) -> Option<Json> {
    util::parse_obj(&fs::read(path).ok()?)
}

fn write_json_file(path: &Path, m: &Json) -> PResult<()> {
    let data = serde_json::to_vec_pretty(&Value::Object(m.clone())).map_err(|e| ProviderError::Other(e.to_string()))?;
    util::atomic_write(path, &data).map_err(|e| ProviderError::Other(format!("写入 {} 失败：{e}", path.display())))
}

impl ClaudeProvider {
    /// 原始凭据 JSON（文件优先，其次凭据管理器）
    fn read_raw(&self) -> Option<(Json, bool)> {
        if let Some(m) = read_json_file(&credentials_file()) {
            return Some((m, false));
        }
        let bytes = crate::secret::cred_read(CRED_TARGET)?;
        util::parse_obj(&bytes).map(|m| (m, true))
    }

    fn headers(token: &str) -> Vec<(String, String)> {
        vec![
            ("Authorization".into(), format!("Bearer {token}")),
            ("anthropic-beta".into(), "oauth-2025-04-20".into()),
            ("User-Agent".into(), user_agent()),
        ]
    }

    fn get(url: &str, token: &str) -> Result<Json, HttpError> {
        let h = Self::headers(token);
        let refs: Vec<(&str, &str)> = h.iter().map(|(a, b)| (a.as_str(), b.as_str())).collect();
        http::get_json(url, &refs)
    }

    /// 只替换 claudeAiOauth，保留其它字段（例如 MCP 服务器的 OAuth token）
    fn write_live_oauth(&self, oauth: &Json) -> PResult<()> {
        let (mut raw, in_vault) = self.read_raw().unwrap_or_default();
        raw.insert("claudeAiOauth".into(), Value::Object(oauth.clone()));
        if in_vault {
            let user = crate::secret::cred_user(CRED_TARGET).unwrap_or_else(|| util::env("USERNAME").unwrap_or_default());
            let data = serde_json::to_vec(&Value::Object(raw)).unwrap_or_default();
            if crate::secret::cred_write(CRED_TARGET, &user, &data) {
                return Ok(());
            }
            return Err(ProviderError::Other("写入凭据管理器失败".into()));
        }
        write_json_file(&credentials_file(), &raw)
    }

    fn refresh(&self, oauth: &Json, is_live: bool) -> PResult<Json> {
        let refresh = util::s(oauth, "refreshToken").ok_or_else(|| ProviderError::Refresh("缺少 refresh token".into()))?;
        let mut last = HttpError::Invalid;
        for url in TOKEN_URLS {
            let body = json!({"grant_type": "refresh_token", "refresh_token": refresh, "client_id": CLIENT_ID});
            match http::post_json(url, &[("User-Agent", &user_agent())], &body) {
                Ok(resp) => {
                    let access = util::s(&resp, "access_token").ok_or(ProviderError::Http(HttpError::Invalid))?;
                    let mut updated = oauth.clone();
                    updated.insert("accessToken".into(), Value::String(access));
                    if let Some(r) = util::s(&resp, "refresh_token") {
                        updated.insert("refreshToken".into(), Value::String(r));
                    }
                    let expires_in = util::f(&resp, "expires_in").unwrap_or(28800.0);
                    updated.insert("expiresAt".into(), json!(((util::now() + expires_in) * 1000.0) as i64));
                    if let Some(scope) = util::s(&resp, "scope") {
                        updated.insert("scopes".into(), json!(scope.split(' ').collect::<Vec<_>>()));
                    }
                    // 当前账号刷新后必须立即写回，否则 Claude Code 手里的旧 refresh token 会失效
                    if is_live {
                        let _ = self.write_live_oauth(&updated);
                    }
                    return Ok(updated);
                }
                Err(e) => {
                    let stop = matches!(e.status(), Some(c) if (400..500).contains(&c) && c != 404);
                    last = e;
                    if stop {
                        break;
                    }
                }
            }
        }
        Err(ProviderError::classify_refresh(last))
    }

    pub fn plan_name(org_type: Option<&str>, subscription: Option<&str>, tier: Option<&str>) -> Option<String> {
        let tier = tier.unwrap_or("").to_lowercase();
        if tier.contains("20x") {
            return Some("Max 20x".into());
        }
        if tier.contains("5x") {
            return Some("Max 5x".into());
        }
        let kind = org_type.or(subscription).unwrap_or("").to_lowercase();
        Some(match kind.as_str() {
            "claude_max" | "max" => "Max".into(),
            "claude_pro" | "pro" => "Pro".into(),
            "claude_team" | "team" => "Team".into(),
            "claude_enterprise" | "enterprise" => "Enterprise".into(),
            "" => return None,
            other => {
                let s = other.replace("claude_", "");
                let mut c = s.chars();
                c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
            }
        })
    }

    /// 根据 profile 生成可写回 ~/.claude.json 的 oauthAccount
    fn oauth_account(&self, c: &Credential) -> Option<Json> {
        let oauth = util::o(c.json(), "claudeAiOauth")?;
        let profile = Self::get(PROFILE_URL, &util::s(oauth, "accessToken")?).ok()?;
        let empty = Json::new();
        let account = util::o(&profile, "account").unwrap_or(&empty);
        let org = util::o(&profile, "organization").unwrap_or(&empty);
        let mut out = Json::new();
        for (dst, src, from) in [
            ("accountUuid", "uuid", account),
            ("emailAddress", "email", account),
            ("displayName", "display_name", account),
            ("fullName", "full_name", account),
            ("accountCreatedAt", "created_at", account),
            ("organizationUuid", "uuid", org),
            ("organizationName", "name", org),
            ("organizationType", "organization_type", org),
            ("billingType", "billing_type", org),
            ("organizationRateLimitTier", "rate_limit_tier", org),
            ("hasExtraUsageEnabled", "has_extra_usage_enabled", org),
            ("subscriptionCreatedAt", "subscription_created_at", org),
        ] {
            if let Some(v) = util::get(from, src) {
                out.insert(dst.into(), v.clone());
            }
        }
        Some(out)
    }

    pub fn parse_usage(json: &Json) -> UsageSnapshot {
        let mut windows = vec![];
        for (key, title, secs) in [
            ("five_hour", "5 小时", 5.0 * 3600.0),
            ("seven_day", "本周", 7.0 * 86400.0),
            ("seven_day_opus", "Opus · 本周", 7.0 * 86400.0),
            ("seven_day_sonnet", "Sonnet · 本周", 7.0 * 86400.0),
        ] {
            if let Some(w) = util::o(json, key) {
                if let Some(u) = util::f(w, "utilization") {
                    windows.push(RateWindow::new(key, title, u, util::date(w, "resets_at"), Some(secs)));
                }
            }
        }
        let mut notes = vec![];
        if let Some(extra) = util::o(json, "extra_usage") {
            if util::b(extra, "is_enabled") == Some(true) {
                let scale = 10f64.powi(util::i(extra, "decimal_places").unwrap_or(2) as i32);
                let used = util::f(extra, "used_credits").unwrap_or(0.0) / scale;
                match util::f(extra, "monthly_limit").filter(|l| *l > 0.0) {
                    Some(limit) => {
                        let mut w = RateWindow::new("extra_usage", "额外用量 · 本月", used / (limit / scale) * 100.0, None, None);
                        w.note = Some(format!("{} / {}", format_usd(used), format_usd(limit / scale)));
                        windows.push(w);
                    }
                    None => notes.push(format!("额外用量已开启 · 本月 {}", format_usd(used))),
                }
            }
        }
        UsageSnapshot { sections: vec![UsageSection::new("claude", None, windows)], notes, ..Default::default() }
    }
}

impl Provider for ClaudeProvider {
    fn id(&self) -> ProviderId {
        ProviderId::Claude
    }

    fn read_live(&self) -> Option<Credential> {
        let (raw, _) = self.read_raw()?;
        let oauth = util::o(&raw, "claudeAiOauth")?;
        util::s(oauth, "accessToken")?;
        let mut blob = Json::new();
        blob.insert("claudeAiOauth".into(), Value::Object(oauth.clone()));
        if let Some(acc) = read_json_file(&util::claude_global_config()).and_then(|g| util::o(&g, "oauthAccount").cloned()) {
            blob.insert("oauthAccount".into(), Value::Object(acc));
        }
        Some(Credential(blob))
    }

    fn identify(&self, c: &Credential) -> PResult<AccountIdentity> {
        let empty = Json::new();
        let oauth = util::o(c.json(), "claudeAiOauth").unwrap_or(&empty);
        let token = util::s(oauth, "accessToken").unwrap_or_default();
        if let Some(hit) = self.identity_cache.lock().unwrap().get(&token) {
            return Ok(hit.clone());
        }
        let fallback_plan = Self::plan_name(None, util::s(oauth, "subscriptionType").as_deref(), util::s(oauth, "rateLimitTier").as_deref());
        match Self::get(PROFILE_URL, &token) {
            Ok(profile) => {
                let account = util::o(&profile, "account").unwrap_or(&empty);
                let org = util::o(&profile, "organization").unwrap_or(&empty);
                let uuid = util::s(account, "uuid").ok_or_else(|| ProviderError::Invalid("profile 缺少 uuid".into()))?;
                let plan = Self::plan_name(util::s(org, "organization_type").as_deref(), None, util::s(org, "rate_limit_tier").as_deref())
                    .or(fallback_plan);
                let id = AccountIdentity {
                    identity: format!("{uuid}:{}", util::s(org, "uuid").unwrap_or_else(|| "-".into())),
                    email: util::s(account, "email").or_else(|| util::s(account, "email_address")),
                    plan,
                };
                self.identity_cache.lock().unwrap().insert(token, id.clone());
                Ok(id)
            }
            Err(e) => {
                // 离线或 token 过期时，退回 ~/.claude.json 中的信息
                if let Some(acc) = util::o(c.json(), "oauthAccount") {
                    if let Some(uuid) = util::s(acc, "accountUuid") {
                        return Ok(AccountIdentity {
                            identity: format!("{uuid}:{}", util::s(acc, "organizationUuid").unwrap_or_else(|| "-".into())),
                            email: util::s(acc, "emailAddress"),
                            plan: fallback_plan,
                        });
                    }
                }
                Err(e.into())
            }
        }
    }

    fn fetch_usage(&self, c: &Credential, is_live: bool) -> PResult<(UsageSnapshot, Option<Credential>)> {
        let mut blob = c.json().clone();
        let mut oauth = util::o(&blob, "claudeAiOauth").cloned().unwrap_or_default();
        let mut refreshed = None;

        // 当前账号：先看 Claude Code 是否已经刷新过
        if is_live {
            if let Some(live) = self.read_live() {
                if let Some(lo) = util::o(live.json(), "claudeAiOauth") {
                    if util::s(lo, "accessToken") != util::s(&oauth, "accessToken") {
                        oauth = lo.clone();
                        blob.insert("claudeAiOauth".into(), Value::Object(oauth.clone()));
                        refreshed = Some(Credential(blob.clone()));
                    }
                }
            }
        }
        let expires = util::date(&oauth, "expiresAt").unwrap_or(f64::MAX);
        if expires - util::now() < 120.0 {
            oauth = self.refresh(&oauth, is_live)?;
            blob.insert("claudeAiOauth".into(), Value::Object(oauth.clone()));
            refreshed = Some(Credential(blob.clone()));
        }
        let token = util::s(&oauth, "accessToken").ok_or(ProviderError::NotLoggedIn)?;
        let json = match Self::get(USAGE_URL, &token) {
            Ok(j) => j,
            Err(e) if e.status() == Some(401) => {
                oauth = self.refresh(&oauth, is_live)?;
                blob.insert("claudeAiOauth".into(), Value::Object(oauth.clone()));
                refreshed = Some(Credential(blob.clone()));
                match Self::get(USAGE_URL, &util::s(&oauth, "accessToken").unwrap_or_default()) {
                    Ok(j) => j,
                    Err(e) if e.status() == Some(401) => return Err(ProviderError::LoginExpired("刷新后仍返回 401".into())),
                    Err(e) => return Err(e.into()),
                }
            }
            Err(e) => return Err(e.into()),
        };
        let mut snap = Self::parse_usage(&json);
        snap.plan = Self::plan_name(None, util::s(&oauth, "subscriptionType").as_deref(), util::s(&oauth, "rateLimitTier").as_deref());
        snap.email = util::o(&blob, "oauthAccount").and_then(|a| util::s(a, "emailAddress"));
        Ok((snap, refreshed))
    }

    fn activate(&self, c: &Credential) -> PResult<()> {
        let oauth = util::o(c.json(), "claudeAiOauth").ok_or_else(|| ProviderError::Invalid("缺少 claudeAiOauth".into()))?;
        self.write_live_oauth(oauth)?;
        // 同步 ~/.claude.json 中的账号信息（Claude Code 用它显示当前账号）
        if let Some(account) = util::o(c.json(), "oauthAccount") {
            let path = util::claude_global_config();
            let mut config = read_json_file(&path).unwrap_or_default();
            config.insert("oauthAccount".into(), Value::Object(account.clone()));
            write_json_file(&path, &config)?;
        }
        Ok(())
    }

    fn fingerprint(&self, c: &Credential) -> String {
        util::o(c.json(), "claudeAiOauth").and_then(|o| util::s(o, "refreshToken")).unwrap_or_default()
    }

    fn prepare(&self, c: Credential, identity: &AccountIdentity) -> Credential {
        let uuid = identity.identity.split(':').next().unwrap_or("");
        let current = util::o(c.json(), "oauthAccount").and_then(|a| util::s(a, "accountUuid"));
        if current.as_deref() == Some(uuid) {
            return c;
        }
        match self.oauth_account(&c) {
            Some(rebuilt) => {
                let mut blob = c.0.clone();
                blob.insert("oauthAccount".into(), Value::Object(rebuilt));
                Credential(blob)
            }
            None => c,
        }
    }

    fn isolated_login(&self, dir: &Path) -> Option<(Vec<(String, String)>, String)> {
        Some((vec![("CLAUDE_CONFIG_DIR".into(), dir.display().to_string())], "claude auth login".into()))
    }

    fn read_isolated(&self, dir: &Path) -> Option<Credential> {
        let raw = read_json_file(&dir.join(".credentials.json"))?;
        let oauth = util::o(&raw, "claudeAiOauth")?;
        util::s(oauth, "refreshToken")?;
        let mut blob = Json::new();
        blob.insert("claudeAiOauth".into(), Value::Object(oauth.clone()));
        if let Some(acc) = read_json_file(&dir.join(".claude.json")).and_then(|g| util::o(&g, "oauthAccount").cloned()) {
            blob.insert("oauthAccount".into(), Value::Object(acc));
        }
        Some(Credential(blob))
    }
}
