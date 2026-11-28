//! OpenAI Codex（ChatGPT 订阅）
//!
//! - 凭据：`%CODEX_HOME%\auth.json`（默认 ~\.codex）
//! - 额度：GET https://chatgpt.com/backend-api/wham/usage（按 ChatGPT-Account-Id 区分工作区）
//! - 身份：id_token 中的 chatgpt_user_id（一个登录可属于多个工作区：个人 Plus、Business 等）
//! - 工作区：/wham/accounts/check 列出；切换与 Codex 官方一致，用
//!   /accounts/switch-workspace-token 换取目标工作区的 access token，refresh token 不变

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde_json::{json, Value};

use super::{user_agent, Provider};
use crate::http::{self, HttpError};
use crate::model::*;
use crate::util::{self, Json};

const CLIENT_ID: &str = "app_EMoamEEZ73f0CkXaXp7hrann";
const TOKEN_URL: &str = "https://auth.openai.com/oauth/token";
const USAGE_URL: &str = "https://chatgpt.com/backend-api/wham/usage";
const ACCOUNTS_URL: &str = "https://chatgpt.com/backend-api/wham/accounts/check";
const SWITCH_URL: &str = "https://chatgpt.com/backend-api/accounts/switch-workspace-token";

#[derive(Default)]
pub struct CodexProvider {
    workspace_cache: Mutex<HashMap<String, (f64, Vec<Workspace>)>>,
}

fn auth_file() -> PathBuf {
    util::codex_home().join("auth.json")
}

fn tokens(c: &Credential) -> Json {
    util::o(c.json(), "tokens").cloned().unwrap_or_default()
}

fn auth_claims(t: &Json) -> Json {
    let id = util::s(t, "id_token").and_then(|x| util::jwt_payload(&x)).unwrap_or_default();
    let access = util::s(t, "access_token").and_then(|x| util::jwt_payload(&x)).unwrap_or_default();
    util::o(&id, "https://api.openai.com/auth")
        .or_else(|| util::o(&access, "https://api.openai.com/auth"))
        .cloned()
        .unwrap_or_default()
}

impl CodexProvider {
    pub fn plan_name(raw: Option<&str>) -> Option<String> {
        let raw = raw.filter(|s| !s.is_empty())?;
        Some(match raw.to_lowercase().as_str() {
            "plus" => "Plus".into(),
            "pro" => "Pro".into(),
            "team" | "business" => "Business".into(), // ChatGPT Team 已更名为 Business
            "enterprise" => "Enterprise".into(),
            "edu" => "Edu".into(),
            "free" => "Free".into(),
            other => {
                let mut c = other.chars();
                c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
            }
        })
    }

    fn headers(token: &str, account: Option<&str>) -> Vec<(String, String)> {
        let mut h = vec![("Authorization".into(), format!("Bearer {token}")), ("User-Agent".into(), user_agent())];
        if let Some(a) = account {
            h.push(("ChatGPT-Account-Id".into(), a.to_string()));
        }
        h
    }

    fn get(url: &str, token: &str, account: Option<&str>) -> Result<Json, HttpError> {
        let h = Self::headers(token, account);
        let refs: Vec<(&str, &str)> = h.iter().map(|(a, b)| (a.as_str(), b.as_str())).collect();
        http::get_json(url, &refs)
    }

    fn refresh(t: &Json) -> PResult<Json> {
        let refresh = util::s(t, "refresh_token").ok_or_else(|| ProviderError::Refresh("缺少 refresh token".into()))?;
        let body = json!({"client_id": CLIENT_ID, "grant_type": "refresh_token", "refresh_token": refresh, "scope": "openid profile email"});
        let resp = http::post_json(TOKEN_URL, &[("User-Agent", &user_agent())], &body).map_err(ProviderError::classify_refresh)?;
        let mut updated = t.clone();
        for key in ["id_token", "access_token", "refresh_token"] {
            if let Some(v) = util::s(&resp, key) {
                updated.insert(key.into(), Value::String(v));
            }
        }
        Ok(updated)
    }

    fn window(raw: Option<&Value>, id: &str, title: Option<&str>) -> Option<RateWindow> {
        let w = raw?.as_object()?;
        let used = util::f(w, "used_percent")?;
        let secs = util::f(w, "limit_window_seconds");
        let reset = util::date(w, "reset_at").or_else(|| util::f(w, "reset_after_seconds").map(|a| util::now() + a));
        let title = title.map(String::from).unwrap_or_else(|| window_title(secs));
        Some(RateWindow::new(id, title, used, reset, secs))
    }

    pub fn parse_usage(json: &Json) -> UsageSnapshot {
        let empty = Json::new();
        let rate = util::o(json, "rate_limit").unwrap_or(&empty);
        let mut sections = vec![];
        let main: Vec<_> = [Self::window(rate.get("primary_window"), "primary", None), Self::window(rate.get("secondary_window"), "secondary", None)]
            .into_iter()
            .flatten()
            .collect();
        sections.push(UsageSection::new("codex", None, main));
        if let Some(review) = util::o(json, "code_review_rate_limit") {
            let ws: Vec<_> = [Self::window(review.get("primary_window"), "review-primary", None), Self::window(review.get("secondary_window"), "review-secondary", None)]
                .into_iter()
                .flatten()
                .collect();
            if !ws.is_empty() {
                sections.push(UsageSection::new("review", Some("代码审查".into()), ws));
            }
        }
        if let Some(extra) = util::a(json, "additional_rate_limits") {
            for (i, item) in extra.iter().enumerate() {
                let Some(d) = item.as_object() else { continue };
                let name = util::s(d, "limit_name").or_else(|| util::s(d, "name")).unwrap_or_else(|| format!("附加额度 {}", i + 1));
                let r = util::o(d, "rate_limit").unwrap_or(d);
                let ws: Vec<_> = [Self::window(r.get("primary_window"), &format!("extra{i}-p"), None), Self::window(r.get("secondary_window"), &format!("extra{i}-s"), None)]
                    .into_iter()
                    .flatten()
                    .collect();
                if !ws.is_empty() {
                    sections.push(UsageSection::new(format!("extra{i}"), Some(name), ws));
                }
            }
        }
        let mut notes = vec![];
        if let Some(credits) = util::o(json, "credits") {
            if util::b(credits, "unlimited") == Some(true) {
                notes.push("Credits：无限".into());
            } else if util::b(credits, "has_credits") == Some(true) {
                if let Some(bal) = util::f(credits, "balance") {
                    notes.push(format!("Credits 余额：{bal:.2}"));
                }
            }
        }
        if util::b(rate, "limit_reached") == Some(true) {
            notes.push("⚠️ 已达到额度上限".into());
        }
        let mut snap = UsageSnapshot { sections, notes, ..Default::default() };
        snap.plan = Self::plan_name(util::s(json, "plan_type").as_deref());
        snap.email = util::s(json, "email");
        snap
    }

    pub fn parse_workspaces(json: &Json) -> Vec<Workspace> {
        let order: Vec<String> = util::a(json, "account_ordering")
            .map(|v| v.iter().filter_map(|x| x.as_str().map(String::from)).collect())
            .unwrap_or_default();
        let mut list: Vec<Workspace> = util::a(json, "accounts")
            .map(|v| {
                v.iter()
                    .filter_map(|a| {
                        let a = a.as_object()?;
                        let id = util::s(a, "id")?;
                        if util::b(a, "is_deactivated") == Some(true) {
                            return None;
                        }
                        Some(Workspace {
                            id,
                            name: util::s(a, "name"),
                            plan: Self::plan_name(util::s(a, "plan_type").as_deref()),
                            personal: util::s(a, "structure").as_deref() == Some("personal"),
                            switchable: util::b(a, "can_access_with_session") != Some(false),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        list.sort_by_key(|w| order.iter().position(|x| *x == w.id).unwrap_or(usize::MAX));
        list
    }
}

impl Provider for CodexProvider {
    fn id(&self) -> ProviderId {
        ProviderId::Codex
    }

    fn read_live(&self) -> Option<Credential> {
        let m = util::parse_obj(&fs::read(auth_file()).ok()?)?;
        util::s(util::o(&m, "tokens")?, "access_token")?;
        Some(Credential(m))
    }

    /// 身份只取用户：同一登录切换工作区后 refresh token 不变，必须仍算同一个账号，
    /// 否则会保存两份相同的 refresh token，旧副本刷新时会被服务端判为重放而吊销整个登录
    fn identify(&self, c: &Credential) -> PResult<AccountIdentity> {
        let t = tokens(c);
        let auth = auth_claims(&t);
        let id_claims = util::s(&t, "id_token").and_then(|x| util::jwt_payload(&x)).unwrap_or_default();
        let access_claims = util::s(&t, "access_token").and_then(|x| util::jwt_payload(&x)).unwrap_or_default();
        let user = util::s(&auth, "chatgpt_user_id")
            .or_else(|| util::s(&auth, "user_id"))
            .or_else(|| util::s(&id_claims, "sub"))
            .ok_or_else(|| ProviderError::Invalid("无法解析 id_token".into()))?;
        let email = util::s(&id_claims, "email")
            .or_else(|| util::o(&access_claims, "https://api.openai.com/profile").and_then(|p| util::s(p, "email")));
        Ok(AccountIdentity { identity: user, email, plan: Self::plan_name(util::s(&auth, "chatgpt_plan_type").as_deref()) })
    }

    fn fetch_usage(&self, c: &Credential, is_live: bool) -> PResult<(UsageSnapshot, Option<Credential>)> {
        let mut json = c.json().clone();
        let mut refreshed = None;
        // 当前账号：优先使用 Codex CLI 可能已经刷新过的 auth.json
        if is_live {
            if let Some(live) = self.read_live() {
                if self.fingerprint(&live) != self.fingerprint(c) {
                    json = live.0.clone();
                    refreshed = Some(live);
                }
            }
        }
        let mut t = util::o(&json, "tokens").cloned().unwrap_or_default();
        let expiring = util::s(&t, "access_token").and_then(|a| util::jwt_expiry(&a)).map(|e| e - util::now() < 300.0).unwrap_or(false);
        if expiring {
            t = Self::refresh(&t)?;
            json.insert("tokens".into(), Value::Object(t.clone()));
            json.insert("last_refresh".into(), Value::String(util::iso_string(util::now())));
            let cred = Credential(json.clone());
            if is_live {
                let _ = self.activate(&cred);
            }
            refreshed = Some(cred);
        }
        let token = util::s(&t, "access_token").ok_or(ProviderError::NotLoggedIn)?;
        let account = util::s(&t, "account_id");
        let usage = match Self::get(USAGE_URL, &token, account.as_deref()) {
            Ok(u) => u,
            Err(e) if e.status() == Some(401) => {
                // access token 被提前作废：刷新一次再试，仍然 401 说明这份登录已失效
                t = Self::refresh(&t)?;
                json.insert("tokens".into(), Value::Object(t.clone()));
                json.insert("last_refresh".into(), Value::String(util::iso_string(util::now())));
                let cred = Credential(json.clone());
                if is_live {
                    let _ = self.activate(&cred);
                }
                refreshed = Some(cred);
                match Self::get(USAGE_URL, &util::s(&t, "access_token").unwrap_or_default(), account.as_deref()) {
                    Ok(u) => u,
                    Err(e) if e.status() == Some(401) => return Err(ProviderError::LoginExpired("刷新后仍返回 401".into())),
                    Err(e) => return Err(e.into()),
                }
            }
            Err(e) => return Err(e.into()),
        };
        Ok((Self::parse_usage(&usage), refreshed))
    }

    fn activate(&self, c: &Credential) -> PResult<()> {
        if util::o(c.json(), "tokens").is_none() {
            return Err(ProviderError::Invalid("缺少 tokens".into()));
        }
        let data = serde_json::to_vec_pretty(&Value::Object(c.0.clone())).unwrap_or_default();
        util::atomic_write(&auth_file(), &data).map_err(|e| ProviderError::Other(format!("写入 auth.json 失败：{e}")))
    }

    fn fingerprint(&self, c: &Credential) -> String {
        util::s(&tokens(c), "refresh_token").unwrap_or_default()
    }

    /// `codex login` 会先吊销当前已登录账号的 token 再登录，所以新增账号时用空的 CODEX_HOME
    fn isolated_login(&self, dir: &Path) -> Option<(Vec<(String, String)>, String)> {
        Some((vec![("CODEX_HOME".into(), dir.display().to_string())], "codex login -c cli_auth_credentials_store=file".into()))
    }

    fn read_isolated(&self, dir: &Path) -> Option<Credential> {
        let m = util::parse_obj(&fs::read(dir.join("auth.json")).ok()?)?;
        util::s(util::o(&m, "tokens")?, "refresh_token")?;
        Some(Credential(m))
    }

    fn supports_workspaces(&self) -> bool {
        true
    }

    fn selected_workspace(&self, c: &Credential) -> Option<String> {
        let t = tokens(c);
        util::s(&t, "account_id").or_else(|| {
            let claims = util::s(&t, "id_token").and_then(|x| util::jwt_payload(&x))?;
            util::s(util::o(&claims, "https://api.openai.com/auth")?, "chatgpt_account_id")
        })
    }

    fn workspaces(&self, c: &Credential) -> PResult<Vec<Workspace>> {
        let key = self.identify(c).map(|i| i.identity).unwrap_or_else(|_| self.fingerprint(c));
        if let Some((at, list)) = self.workspace_cache.lock().unwrap().get(&key) {
            if util::now() - at < 1800.0 {
                return Ok(list.clone());
            }
        }
        let t = tokens(c);
        let token = util::s(&t, "access_token").ok_or(ProviderError::NotLoggedIn)?;
        let json = Self::get(ACCOUNTS_URL, &token, self.selected_workspace(c).as_deref())?;
        let list = Self::parse_workspaces(&json);
        self.workspace_cache.lock().unwrap().insert(key, (util::now(), list.clone()));
        Ok(list)
    }

    fn fetch_workspace_usage(&self, c: &Credential, workspace: &str) -> PResult<UsageSnapshot> {
        let token = util::s(&tokens(c), "access_token").ok_or(ProviderError::NotLoggedIn)?;
        Ok(Self::parse_usage(&Self::get(USAGE_URL, &token, Some(workspace))?))
    }

    fn select_workspace(&self, c: &Credential, workspace: &str) -> PResult<Credential> {
        if self.selected_workspace(c).as_deref() == Some(workspace) {
            return Ok(c.clone());
        }
        let mut json = c.json().clone();
        let mut t = tokens(c);
        let expiring = util::s(&t, "access_token").and_then(|a| util::jwt_expiry(&a)).map(|e| e - util::now() < 300.0).unwrap_or(false);
        if expiring {
            t = Self::refresh(&t)?;
            json.insert("last_refresh".into(), Value::String(util::iso_string(util::now())));
        }
        let token = util::s(&t, "access_token").ok_or(ProviderError::NotLoggedIn)?;
        let resp = http::post_json(SWITCH_URL, &[("Authorization", &format!("Bearer {token}")), ("User-Agent", &user_agent())], &json!({"workspace_id": workspace}))?;
        let access = util::s(&resp, "access_token").ok_or(ProviderError::Http(HttpError::Invalid))?;
        let claims = util::jwt_payload(&access).and_then(|p| util::o(&p, "https://api.openai.com/auth").cloned()).unwrap_or_default();
        let user = self.identify(c).ok().map(|i| i.identity);
        if util::s(&claims, "chatgpt_account_id").as_deref() != Some(workspace)
            || (user.is_some() && util::s(&claims, "chatgpt_user_id") != user)
        {
            return Err(ProviderError::Other("切换工作区返回了不同的用户或工作区，已取消".into()));
        }
        t.insert("access_token".into(), Value::String(access));
        t.insert("account_id".into(), Value::String(workspace.into()));
        json.insert("tokens".into(), Value::Object(t));
        json.remove("agent_identity");
        Ok(Credential(json))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_workspaces_in_server_order() {
        let json: Json = serde_json::from_str(r#"{"account_ordering":["b","p"],"accounts":[
            {"id":"p","structure":"personal","plan_type":"plus","can_access_with_session":true},
            {"id":"b","structure":"workspace","plan_type":"team","name":"Acme","can_access_with_session":true},
            {"id":"x","structure":"workspace","plan_type":"team","is_deactivated":true},
            {"id":"s","structure":"workspace","plan_type":"enterprise","can_access_with_session":false}]}"#).unwrap();
        let list = CodexProvider::parse_workspaces(&json);
        assert_eq!(list.iter().map(|w| w.id.as_str()).collect::<Vec<_>>(), vec!["b", "p", "s"]);
        assert_eq!(list[0].plan.as_deref(), Some("Business"));
        assert_eq!(list[1].title(), "个人");
        assert!(!list[2].switchable);
    }

    #[test]
    fn parses_usage_windows() {
        let json: Json = serde_json::from_str(r#"{"plan_type":"plus","rate_limit":{
            "primary_window":{"used_percent":9,"limit_window_seconds":18000,"reset_after_seconds":100},
            "secondary_window":{"used_percent":24,"limit_window_seconds":604800,"reset_at":1790000000}}}"#).unwrap();
        let snap = CodexProvider::parse_usage(&json);
        assert_eq!(snap.plan.as_deref(), Some("Plus"));
        assert_eq!(snap.session_window().unwrap().title, "5 小时");
        assert_eq!(snap.weekly_window().unwrap().title, "本周");
        assert_eq!(snap.weekly_window().unwrap().used_percent, 24.0);
    }
}
