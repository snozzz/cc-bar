//! 数据模型（与 macOS 版一致），并直接序列化给面板 UI

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::http::HttpError;
use crate::util::Json;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ProviderId {
    Claude,
    Codex,
    Antigravity,
}

impl ProviderId {
    pub const ALL: [ProviderId; 3] = [ProviderId::Claude, ProviderId::Codex, ProviderId::Antigravity];

    pub fn key(self) -> &'static str {
        match self {
            ProviderId::Claude => "claude",
            ProviderId::Codex => "codex",
            ProviderId::Antigravity => "antigravity",
        }
    }
    pub fn parse(s: &str) -> Option<ProviderId> {
        ProviderId::ALL.into_iter().find(|p| p.key() == s)
    }
    pub fn display_name(self) -> &'static str {
        match self {
            ProviderId::Claude => "Claude Code",
            ProviderId::Codex => "Codex",
            ProviderId::Antigravity => "Antigravity",
        }
    }
    pub fn short_name(self) -> &'static str {
        match self {
            ProviderId::Claude => "Claude",
            ProviderId::Codex => "Codex",
            ProviderId::Antigravity => "Antigravity",
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RateWindow {
    pub id: String,
    pub title: String,
    /// 已用百分比 0...100
    pub used_percent: f64,
    /// Unix 秒
    pub resets_at: Option<f64>,
    pub window_seconds: Option<f64>,
    pub note: Option<String>,
}

impl RateWindow {
    pub fn new(id: impl Into<String>, title: impl Into<String>, used: f64, resets_at: Option<f64>, window: Option<f64>) -> Self {
        RateWindow {
            id: id.into(),
            title: title.into(),
            used_percent: used.clamp(0.0, 100.0),
            resets_at,
            window_seconds: window,
            note: None,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct UsageSection {
    pub id: String,
    pub title: Option<String>,
    pub windows: Vec<RateWindow>,
    pub collapsed: bool,
}

impl UsageSection {
    pub fn new(id: impl Into<String>, title: Option<String>, windows: Vec<RateWindow>) -> Self {
        UsageSection { id: id.into(), title, windows, collapsed: false }
    }
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct UsageSnapshot {
    pub sections: Vec<UsageSection>,
    pub plan: Option<String>,
    pub email: Option<String>,
    pub notes: Vec<String>,
}

impl UsageSnapshot {
    pub fn primary_windows(&self) -> impl Iterator<Item = &RateWindow> {
        self.sections.iter().filter(|s| !s.collapsed).flat_map(|s| s.windows.iter())
    }
    /// 最短周期窗口（通常是 5 小时）
    pub fn session_window(&self) -> Option<&RateWindow> {
        self.primary_windows()
            .find(|w| w.window_seconds.unwrap_or(f64::INFINITY) <= 6.0 * 3600.0)
            .or_else(|| self.primary_windows().next())
    }
    pub fn weekly_window(&self) -> Option<&RateWindow> {
        self.primary_windows().find(|w| w.window_seconds.unwrap_or(0.0) >= 6.0 * 86400.0)
    }
    pub fn max_used(&self) -> f64 {
        self.primary_windows().map(|w| w.used_percent).fold(0.0, f64::max)
    }
}

/// 同一登录可访问的工作区（ChatGPT 个人 Plus / Business 等）
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Workspace {
    pub id: String,
    pub name: Option<String>,
    pub plan: Option<String>,
    pub personal: bool,
    pub switchable: bool,
}

impl Workspace {
    pub fn title(&self) -> String {
        if self.personal {
            "个人".into()
        } else {
            self.name.clone().filter(|s| !s.is_empty()).unwrap_or_else(|| "工作区".into())
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SavedAccount {
    pub id: String,
    pub provider: ProviderId,
    /// 稳定身份：Claude=账户UUID:组织UUID，Codex=ChatGPT 用户ID，Antigravity=邮箱
    pub identity: String,
    pub email: Option<String>,
    pub label: Option<String>,
    pub plan: Option<String>,
    pub added_at: f64,
    pub updated_at: f64,
}

impl SavedAccount {
    pub fn display_name(&self) -> String {
        if let Some(l) = self.label.as_ref().filter(|s| !s.is_empty()) {
            return l.clone();
        }
        if let Some(e) = self.email.as_ref().filter(|s| !s.is_empty()) {
            return e.clone();
        }
        self.identity.chars().take(12).collect()
    }
}

#[derive(Debug, Clone)]
pub struct AccountIdentity {
    pub identity: String,
    pub email: Option<String>,
    pub plan: Option<String>,
}

/// 原始凭据（JSON），格式由各 Provider 自定
#[derive(Debug, Clone, PartialEq)]
pub struct Credential(pub Json);

impl Credential {
    pub fn json(&self) -> &Json {
        &self.0
    }
    pub fn to_bytes(&self) -> Vec<u8> {
        serde_json::to_vec(&Value::Object(self.0.clone())).unwrap_or_default()
    }
    pub fn from_bytes(b: &[u8]) -> Option<Credential> {
        crate::util::parse_obj(b).map(Credential)
    }
}

/// 一行账号额度（支持工作区的服务会为同一登录的每个工作区各生成一行）
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountUsage {
    pub id: String,
    pub account: SavedAccount,
    pub display_name: String,
    pub workspace: Option<Workspace>,
    pub is_active: bool,
    pub snapshot: Option<UsageSnapshot>,
    pub error: Option<String>,
    pub needs_relogin: bool,
    pub updated_at: Option<f64>,
}

impl AccountUsage {
    pub fn new(account: &SavedAccount, workspace: Option<Workspace>, is_active: bool) -> Self {
        let id = match &workspace {
            Some(w) => format!("{}#{}", account.id, w.id),
            None => account.id.clone(),
        };
        AccountUsage {
            id,
            display_name: account.display_name(),
            account: account.clone(),
            workspace,
            is_active,
            snapshot: None,
            error: None,
            needs_relogin: false,
            updated_at: None,
        }
    }
    pub fn plan(&self) -> Option<String> {
        self.snapshot.as_ref().and_then(|s| s.plan.clone())
            .or_else(|| self.workspace.as_ref().and_then(|w| w.plan.clone()))
            .or_else(|| self.account.plan.clone())
    }
}

#[derive(Debug, Clone)]
pub enum ProviderError {
    NotLoggedIn,
    Invalid(String),
    Refresh(String),
    /// 服务端已不认这份登录（被吊销 / 过期），只能重新登录
    LoginExpired(String),
    Other(String),
    Http(HttpError),
}

impl ProviderError {
    pub fn is_login_expired(&self) -> bool {
        matches!(self, ProviderError::LoginExpired(_))
    }

    /// 刷新 token 时服务端返回的 4xx（除 404 / 408 / 429）表示 refresh token 本身已失效
    pub fn classify_refresh(e: HttpError) -> ProviderError {
        match e.status() {
            Some(code) if (400..500).contains(&code) && ![404, 408, 429].contains(&code) => {
                ProviderError::LoginExpired(e.body().chars().take(200).collect())
            }
            _ => ProviderError::Refresh(e.to_string()),
        }
    }
}

impl std::fmt::Display for ProviderError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ProviderError::NotLoggedIn => write!(f, "未登录"),
            ProviderError::Invalid(m) => write!(f, "凭据无效：{m}"),
            ProviderError::Refresh(m) => write!(f, "刷新 token 失败：{m}"),
            ProviderError::LoginExpired(_) => write!(f, "登录已失效，需要重新登录该账号"),
            ProviderError::Other(m) => write!(f, "{m}"),
            ProviderError::Http(e) => write!(f, "{e}"),
        }
    }
}

impl From<HttpError> for ProviderError {
    fn from(e: HttpError) -> Self {
        ProviderError::Http(e)
    }
}

pub type PResult<T> = Result<T, ProviderError>;

/// 根据窗口秒数推断标题
pub fn window_title(seconds: Option<f64>) -> String {
    let Some(sec) = seconds.filter(|s| *s > 0.0) else { return "额度".into() };
    let hours = sec / 3600.0;
    if hours <= 24.0 {
        return if hours == hours.round() { format!("{} 小时", hours as i64) } else { format!("{hours:.1} 小时") };
    }
    let days = sec / 86400.0;
    if (days - 7.0).abs() < 0.5 {
        return "本周".into();
    }
    if (days - 30.0).abs() < 2.0 {
        return "本月".into();
    }
    format!("{} 天", days.round() as i64)
}

pub fn format_usd(v: f64) -> String {
    if v == 0.0 {
        "$0".into()
    } else if v < 0.01 {
        "<$0.01".into()
    } else if v < 100.0 {
        format!("${v:.2}")
    } else {
        format!("${v:.0}")
    }
}
