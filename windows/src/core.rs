//! 线程安全的核心逻辑：刷新、切换、登录、成本、提醒、面板状态。所有耗时操作都在后台线程执行，
//! 完成后通过 PostMessage 通知 UI 线程重绘。

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicIsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use serde_json::{json, Value};
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_APP};

use crate::accounts::{AccountManager, IsolatedLogin};
use crate::cost;
use crate::model::*;
use crate::render::{self, Bar};
use crate::settings::{self, Settings};
use crate::util;

pub const WM_APP_UPDATE: u32 = WM_APP + 1;
pub const WM_APP_TRAY: u32 = WM_APP + 2;
pub const WM_APP_SHOW: u32 = WM_APP + 3;
pub const WM_APP_IPC: u32 = WM_APP + 4;
pub const WM_APP_EVENT: u32 = WM_APP + 5;
pub const WM_APP_REFRESHED: u32 = WM_APP + 6;
pub const WM_APP_HIDE: u32 = WM_APP + 7;

pub static MAIN_HWND: AtomicIsize = AtomicIsize::new(0);

pub fn post(msg: u32) {
    let h = MAIN_HWND.load(Ordering::Relaxed);
    if h != 0 {
        unsafe {
            let _ = PostMessageW(Some(HWND(h as *mut _)), msg, WPARAM(0), LPARAM(0));
        }
    }
}

#[derive(Default)]
pub struct ProviderState {
    pub accounts: Vec<AccountUsage>,
    pub live_error: Option<String>,
    pub refreshing: bool,
    pub loaded: bool,
    pub last_refresh: Option<f64>,
    pub cost: Option<cost::Summary>,
    pub cost_loading: bool,
}

impl ProviderState {
    pub fn active(&self) -> Option<&AccountUsage> {
        self.accounts.iter().find(|a| a.is_active)
    }
}

#[derive(Default)]
pub struct Shared {
    pub states: HashMap<ProviderId, ProviderState>,
    pub switching: Option<String>,
    pub waiting_login: Option<ProviderId>,
    pub relogin: Option<SavedAccount>,
    pub oauth_in_progress: bool,
    pub import_count: usize,
    inactive_fetched_at: HashMap<String, f64>,
    last_cost_scan: HashMap<ProviderId, f64>,
    last_percent: HashMap<String, f64>,
}

pub enum Event {
    Toast(String),
    Js(String),
    Notify(String, String),
    OpenUrl(String),
}

pub struct Core {
    pub manager: AccountManager,
    pub shared: Mutex<Shared>,
    pub settings: Mutex<Settings>,
    events: Mutex<Vec<Event>>,
    login_cancel: Mutex<Option<Arc<AtomicBool>>>,
    oauth_cancel: Mutex<Option<Arc<AtomicBool>>>,
}

pub fn core() -> &'static Core {
    static CORE: OnceLock<Core> = OnceLock::new();
    CORE.get_or_init(|| Core {
        manager: AccountManager::new(),
        shared: Mutex::new(Shared::default()),
        settings: Mutex::new(Settings::load()),
        events: Mutex::new(vec![]),
        login_cancel: Mutex::new(None),
        oauth_cancel: Mutex::new(None),
    })
}

fn spawn(f: impl FnOnce() + Send + 'static) {
    let _ = std::thread::Builder::new().stack_size(1 << 20).spawn(f);
}

impl Core {
    pub fn settings(&self) -> Settings {
        self.settings.lock().unwrap().clone()
    }

    pub fn update_settings(&self, f: impl FnOnce(&mut Settings)) {
        let mut s = self.settings.lock().unwrap();
        f(&mut s);
        s.save();
    }

    pub fn take_events(&self) -> Vec<Event> {
        std::mem::take(&mut *self.events.lock().unwrap())
    }

    fn push(&self, e: Event) {
        self.events.lock().unwrap().push(e);
        post(WM_APP_EVENT);
    }

    pub fn toast(&self, msg: impl Into<String>) {
        self.push(Event::Toast(msg.into()));
    }

    fn js(&self, code: impl Into<String>) {
        self.push(Event::Js(code.into()));
    }

    fn changed(&self) {
        post(WM_APP_UPDATE);
    }

    // MARK: - 刷新

    pub fn start(&'static self) {
        spawn(move || {
            self.manager.sweep_stale_logins();
            let n = self.manager.antigravity_import_count();
            self.shared.lock().unwrap().import_count = n;
        });
        self.refresh_all(true);
    }

    pub fn refresh_all(&'static self, force: bool) {
        spawn(move || {
            let enabled = self.settings().enabled_providers;
            std::thread::scope(|s| {
                for id in enabled.iter().copied() {
                    s.spawn(move || self.refresh_provider(id, force));
                }
            });
            post(WM_APP_REFRESHED);
            if self.settings().show_cost {
                self.scan_costs(force);
            }
            if crate::pricing::shared().refresh_if_needed() {
                self.scan_costs(true);
            }
        });
    }

    pub fn refresh_provider(&self, id: ProviderId, force: bool) {
        {
            let mut g = self.shared.lock().unwrap();
            let st = g.states.entry(id).or_default();
            if st.refreshing {
                return;
            }
            st.refreshing = true;
        }
        self.changed();

        let m = &self.manager;
        let live = m.sync_live(id);
        let saved = m.store.all(id);
        let now = util::now();
        let (previous, fetched_at) = {
            let g = self.shared.lock().unwrap();
            (g.states.get(&id).map(|s| s.accounts.clone()).unwrap_or_default(), g.inactive_fetched_at.clone())
        };

        // 当前账号每次都刷新；其它账号最多每 10 分钟刷新一次，减少请求
        let live_id = live.account.as_ref().map(|a| a.id.clone());
        let mut to_fetch: Vec<(SavedAccount, bool)> = vec![];
        let mut kept: Vec<AccountUsage> = vec![];
        for a in &saved {
            let active = Some(&a.id) == live_id.as_ref();
            let prev: Vec<&AccountUsage> = previous.iter().filter(|u| u.account.id == a.id).collect();
            let fresh = fetched_at.get(&a.id).map(|t| now - t < 600.0).unwrap_or(false);
            if !active && !force && fresh && !prev.is_empty() && prev.iter().all(|u| u.snapshot.is_some()) {
                kept.extend(prev.into_iter().map(|u| {
                    let mut u = u.clone();
                    u.account = a.clone();
                    u.display_name = a.display_name();
                    u.is_active = false;
                    u
                }));
                continue;
            }
            to_fetch.push((a.clone(), active));
        }
        let fetched: Vec<Vec<AccountUsage>> = std::thread::scope(|s| {
            let hs: Vec<_> = to_fetch
                .iter()
                .map(|(a, active)| {
                    let cred = if *active { live.credential.as_ref() } else { None };
                    s.spawn(move || m.fetch_usage(a, cred))
                })
                .collect();
            hs.into_iter().map(|h| h.join().unwrap_or_default()).collect()
        });
        let order: HashMap<&str, usize> = saved.iter().enumerate().map(|(i, a)| (a.id.as_str(), i)).collect();
        let mut all: Vec<(usize, usize, AccountUsage)> = fetched
            .into_iter()
            .flatten()
            .chain(kept)
            .enumerate()
            .map(|(i, u)| (*order.get(u.account.id.as_str()).unwrap_or(&0), i, u))
            .collect();
        all.sort_by_key(|(a, b, _)| (*a, *b));
        let mut rows: Vec<AccountUsage> = all.into_iter().map(|x| x.2).collect();
        // 保留上一次成功的数据，避免偶发失败（如 429）时界面清空
        for u in rows.iter_mut() {
            if u.snapshot.is_none() {
                if let Some(p) = previous.iter().find(|p| p.id == u.id) {
                    u.snapshot = p.snapshot.clone();
                }
            }
        }
        let mut g = self.shared.lock().unwrap();
        for u in &rows {
            if Some(&u.account.id) != live_id.as_ref() && to_fetch.iter().any(|(a, _)| a.id == u.account.id) {
                g.inactive_fetched_at.insert(u.account.id.clone(), now);
            }
        }
        let st = g.states.entry(id).or_default();
        st.accounts = rows;
        st.live_error = live.error;
        st.loaded = true;
        st.refreshing = false;
        st.last_refresh = Some(util::now());
        drop(g);
        self.changed();
    }

    pub fn scan_costs(&'static self, force: bool) {
        for id in [ProviderId::Claude, ProviderId::Codex] {
            if !self.settings().is_enabled(id) {
                continue;
            }
            {
                let mut g = self.shared.lock().unwrap();
                let now = util::now();
                if !force && g.last_cost_scan.get(&id).map(|t| now - t < 60.0).unwrap_or(false) {
                    continue;
                }
                g.last_cost_scan.insert(id, now);
                let st = g.states.entry(id).or_default();
                if st.cost.is_none() {
                    st.cost_loading = true;
                }
            }
            self.changed();
            let summary = cost::shared().summary(id);
            let mut g = self.shared.lock().unwrap();
            let st = g.states.entry(id).or_default();
            st.cost = summary;
            st.cost_loading = false;
            drop(g);
            self.changed();
        }
    }

    pub fn reset_cost(&'static self) {
        spawn(move || {
            cost::shared().reset();
            self.scan_costs(true);
            self.toast("已重新统计成本");
        });
    }

    // MARK: - 账号操作

    fn find_account(&self, id: &str) -> Option<SavedAccount> {
        self.manager.store.account(id)
    }

    pub fn switch_to(&'static self, account_id: String, workspace: Option<String>) {
        let Some(account) = self.find_account(&account_id) else { return };
        {
            let mut g = self.shared.lock().unwrap();
            if g.switching.is_some() {
                return;
            }
            g.switching = Some(match &workspace {
                Some(w) => format!("{account_id}#{w}"),
                None => account_id.clone(),
            });
        }
        self.changed();
        spawn(move || {
            let result = self.manager.switch_to(&account, workspace.as_deref());
            match &result {
                Ok(()) => {
                    self.refresh_provider(account.provider, false);
                    let ws = workspace.as_ref().and_then(|w| {
                        let g = self.shared.lock().unwrap();
                        g.states.get(&account.provider)?.accounts.iter().find_map(|u| u.workspace.clone().filter(|x| &x.id == w))
                    });
                    let target = match ws {
                        Some(w) => format!("{}（{}）", account.display_name(), w.plan.clone().unwrap_or_else(|| w.title())),
                        None => account.display_name(),
                    };
                    let cli = match account.provider {
                        ProviderId::Claude => "Claude Code",
                        ProviderId::Codex => "Codex",
                        ProviderId::Antigravity => "agy",
                    };
                    self.toast(format!("已切换到 {target}，新开的 {cli} 会话将使用该账号"));
                }
                Err(e) if e.is_login_expired() => {
                    self.mark_needs_relogin(&account);
                    self.toast(format!("「{}」的登录已失效（可能在 CLI 里 logout 过），请点「重新登录」", account.display_name()));
                }
                Err(e) => self.toast(format!("切换失败：{e}")),
            }
            self.shared.lock().unwrap().switching = None;
            self.changed();
        });
    }

    fn mark_needs_relogin(&self, account: &SavedAccount) {
        let mut g = self.shared.lock().unwrap();
        if let Some(st) = g.states.get_mut(&account.provider) {
            for u in st.accounts.iter_mut().filter(|u| u.account.id == account.id) {
                u.needs_relogin = true;
                u.error = Some(ProviderError::LoginExpired(String::new()).to_string());
            }
        }
        drop(g);
        self.changed();
    }

    pub fn remove(&self, account_id: &str) {
        let Some(a) = self.find_account(account_id) else { return };
        self.manager.remove(&a);
        if let Some(st) = self.shared.lock().unwrap().states.get_mut(&a.provider) {
            st.accounts.retain(|u| u.account.id != a.id);
        }
        self.toast(format!("已删除 {}", a.display_name()));
        self.changed();
    }

    pub fn rename(&self, account_id: &str, label: &str) {
        let Some(a) = self.find_account(account_id) else { return };
        self.manager.rename(&a, label);
        if let Some(updated) = self.find_account(account_id) {
            if let Some(st) = self.shared.lock().unwrap().states.get_mut(&a.provider) {
                for u in st.accounts.iter_mut().filter(|u| u.account.id == a.id) {
                    u.account = updated.clone();
                    u.display_name = updated.display_name();
                }
            }
        }
        self.changed();
    }

    // MARK: - 登录

    /// 在新控制台里执行官方登录命令（隔离目录，不影响 CLI 当前账号），并等待新账号出现
    pub fn start_terminal_login(&'static self, provider: ProviderId, relogin_id: Option<String>) {
        self.cancel_login();
        let relogin = relogin_id.and_then(|id| self.find_account(&id));
        let login = match self.manager.begin_isolated_login(provider) {
            Ok(l) => l,
            Err(e) => return self.toast(format!("无法打开终端：{e}")),
        };
        self.push(Event::OpenUrl(login.script.display().to_string()));
        let cancel = Arc::new(AtomicBool::new(false));
        *self.login_cancel.lock().unwrap() = Some(cancel.clone());
        {
            let mut g = self.shared.lock().unwrap();
            g.waiting_login = Some(provider);
            g.relogin = relogin.clone();
        }
        self.changed();
        spawn(move || self.watch_login(login, relogin, cancel));
    }

    fn watch_login(&'static self, login: IsolatedLogin, relogin: Option<SavedAccount>, cancel: Arc<AtomicBool>) {
        let known: Vec<String> = self.manager.store.all(login.provider).into_iter().map(|a| a.id).collect();
        let mut failures = 0;
        let mut finished = false;
        for _ in 0..300 {
            std::thread::sleep(Duration::from_secs(2));
            if cancel.load(Ordering::Relaxed) {
                return; // 取消时保留临时目录，由启动时的清理处理
            }
            match self.manager.collect_isolated_login(&login) {
                Ok(None) => continue,
                Ok(Some(account)) => {
                    self.shared.lock().unwrap().inactive_fetched_at.remove(&account.id);
                    self.refresh_provider(login.provider, true);
                    let msg = match &relogin {
                        Some(r) if r.id != account.id => format!("登录的是 {}，已作为新账号保存（「{}」仍需重新登录）", account.display_name(), r.display_name()),
                        _ if known.contains(&account.id) => format!("已重新登录 {}", account.display_name()),
                        _ => format!("已添加 {}，点「切换」即可使用", account.display_name()),
                    };
                    self.toast(msg);
                    self.js("ccbar.loginDone()");
                    finished = true;
                    break;
                }
                Err(e) => {
                    failures += 1;
                    if failures >= 5 {
                        self.toast(format!("登录成功但无法识别账号：{e}"));
                        break;
                    }
                }
            }
        }
        let _ = finished;
        self.manager.finish_isolated_login(&login);
        let mut g = self.shared.lock().unwrap();
        if g.waiting_login == Some(login.provider) {
            g.waiting_login = None;
            g.relogin = None;
        }
        drop(g);
        self.changed();
    }

    pub fn cancel_login(&self) {
        if let Some(c) = self.login_cancel.lock().unwrap().take() {
            c.store(true, Ordering::Relaxed);
        }
        if let Some(c) = self.oauth_cancel.lock().unwrap().take() {
            c.store(true, Ordering::Relaxed);
        }
        let mut g = self.shared.lock().unwrap();
        g.waiting_login = None;
        g.relogin = None;
        drop(g);
        self.changed();
    }

    /// 登录已失效的账号：重新登录后自动更新到原来的条目
    pub fn relogin(&'static self, account_id: String) {
        let Some(a) = self.find_account(&account_id) else { return };
        if a.provider == ProviderId::Antigravity {
            self.google_login(Some(account_id));
        } else {
            self.start_terminal_login(a.provider, Some(account_id));
        }
    }

    pub fn google_login(&'static self, relogin_id: Option<String>) {
        {
            let mut g = self.shared.lock().unwrap();
            if g.oauth_in_progress {
                return;
            }
            g.oauth_in_progress = true;
            g.relogin = relogin_id.as_ref().and_then(|id| self.find_account(id));
        }
        self.changed();
        let cancel = Arc::new(AtomicBool::new(false));
        *self.oauth_cancel.lock().unwrap() = Some(cancel.clone());
        spawn(move || {
            let relogin = self.shared.lock().unwrap().relogin.clone();
            let known: Vec<String> = self.manager.store.all(ProviderId::Antigravity).into_iter().map(|a| a.id).collect();
            let result = self.manager.add_antigravity_via_google(|url| self.push(Event::OpenUrl(url.to_string())), cancel);
            match result {
                Ok(account) => {
                    self.shared.lock().unwrap().inactive_fetched_at.remove(&account.id);
                    self.refresh_provider(ProviderId::Antigravity, true);
                    let msg = match &relogin {
                        Some(r) if r.id != account.id => format!("登录的是 {}，已作为新账号保存（「{}」仍需重新登录）", account.display_name(), r.display_name()),
                        _ if known.contains(&account.id) => format!("已重新登录 {}", account.display_name()),
                        _ => format!("已添加 {}，点「切换」即可在 agy 中使用", account.display_name()),
                    };
                    self.toast(msg);
                    self.js("ccbar.loginDone()");
                }
                Err(e) => {
                    if e.to_string() != "已取消" {
                        self.toast(e.to_string());
                    }
                }
            }
            let mut g = self.shared.lock().unwrap();
            g.oauth_in_progress = false;
            g.relogin = None;
            drop(g);
            self.changed();
        });
    }

    pub fn import_antigravity(&'static self) {
        spawn(move || {
            let n = self.manager.import_antigravity_tools();
            self.refresh_provider(ProviderId::Antigravity, true);
            self.shared.lock().unwrap().import_count = self.manager.antigravity_import_count();
            self.toast(if n > 0 { format!("已从 Antigravity Tools 导入 {n} 个账号") } else { "没有可导入的新账号".into() });
            if n > 0 {
                self.js("ccbar.loginDone()");
            }
        });
    }

    // MARK: - 设置

    pub fn set_setting(&'static self, key: &str, value: &Value) {
        let mut refresh = false;
        match key {
            "refreshMinutes" => {
                if let Some(v) = value.as_u64() {
                    self.update_settings(|s| s.refresh_minutes = v as u32);
                }
            }
            "provider" => {
                if let (Some(id), Some(on)) = (value.get("id").and_then(|v| v.as_str()).and_then(ProviderId::parse), value.get("on").and_then(|v| v.as_bool())) {
                    self.update_settings(|s| {
                        s.enabled_providers.retain(|p| *p != id);
                        if on {
                            s.enabled_providers.push(id);
                            s.enabled_providers.sort_by_key(|p| ProviderId::ALL.iter().position(|x| x == p));
                        }
                    });
                    refresh = on;
                }
            }
            "notifications" => self.update_settings(|s| s.notifications = value.as_bool().unwrap_or(true)),
            "showCost" => {
                let on = value.as_bool().unwrap_or(true);
                self.update_settings(|s| s.show_cost = on);
                if on {
                    spawn(move || self.scan_costs(false));
                }
            }
            "ballVisible" => self.update_settings(|s| s.ball_visible = value.as_bool().unwrap_or(true)),
            "ballTopmost" => self.update_settings(|s| s.ball_topmost = value.as_bool().unwrap_or(true)),
            "launchAtLogin" => {
                if !settings::set_launch_at_login(value.as_bool().unwrap_or(false)) {
                    self.toast("无法修改开机自启动设置");
                }
            }
            "selected" => self.update_settings(|s| s.selected = value.as_str().and_then(ProviderId::parse)),
            _ => {}
        }
        if refresh {
            self.refresh_all(false);
        }
        self.changed();
    }

    // MARK: - 提醒：用量越过 80% / 95% 提醒一次；高用量窗口重置后提醒一次

    pub fn evaluate_notifications(&self) -> Vec<(String, String)> {
        let settings = self.settings();
        if !settings.notifications {
            return vec![];
        }
        let mut out = vec![];
        let mut notified = settings.notified_keys.clone();
        let mut g = self.shared.lock().unwrap();
        let mut seen_percent = vec![];
        for id in settings.enabled_providers.iter() {
            let Some(st) = g.states.get(id) else { continue };
            for u in &st.accounts {
                let Some(snap) = &u.snapshot else { continue };
                let ws_key = u.workspace.as_ref().map(|w| format!("#{}", w.id)).unwrap_or_default();
                let ws_name = u.workspace.as_ref().map(|w| format!("（{}）", w.plan.clone().unwrap_or_else(|| w.title()))).unwrap_or_default();
                let name = format!("{} · {}{}", id.short_name(), u.display_name, ws_name);
                for w in snap.primary_windows() {
                    let base = format!("{}|{}{}|{}", id.key(), u.account.identity, ws_key, w.id);
                    let used = w.used_percent;
                    if let Some(prev) = g.last_percent.get(&base) {
                        if *prev >= 80.0 && used < prev - 40.0 {
                            out.push((format!("{name} 额度已重置"), format!("{}已恢复，当前已用 {}%", w.title, used.round())));
                        }
                    }
                    seen_percent.push((base.clone(), used));
                    let period = w.resets_at.map(|r| (r / 3600.0).round() as i64).unwrap_or(0);
                    for threshold in [95.0, 80.0] {
                        if used >= threshold {
                            let key = format!("{base}|{threshold}|{period}");
                            if !notified.contains(&key) {
                                notified.push(key);
                                let reset = w.resets_at.map(|r| format!("，{}后重置", short_duration(r - util::now()))).unwrap_or_default();
                                out.push((format!("{name} 用量已达 {}%", used.round()), format!("{}{}", w.title, reset)));
                            }
                            break;
                        }
                    }
                }
            }
        }
        for (k, v) in seen_percent {
            g.last_percent.insert(k, v);
        }
        drop(g);
        if notified.len() > 400 {
            let n = notified.len() - 400;
            notified.drain(..n);
        }
        if notified != settings.notified_keys {
            self.update_settings(|s| s.notified_keys = notified);
        }
        out
    }

    // MARK: - 悬浮球 / 托盘

    /// 每个已启用的 AI 一条：取当前账号「最紧张」的窗口（5 小时与本周中较高者）
    pub fn bars(&self) -> Vec<Bar> {
        let settings = self.settings();
        let g = self.shared.lock().unwrap();
        let color = |p: ProviderId| match p {
            ProviderId::Claude => render::CLAUDE,
            ProviderId::Codex => render::CODEX,
            ProviderId::Antigravity => render::ANTIGRAVITY,
        };
        let mut out: Vec<Bar> = settings
            .enabled_providers
            .iter()
            .map(|p| {
                let fraction = g.states.get(p).and_then(|s| s.active()).and_then(|a| a.snapshot.as_ref()).map(|snap| {
                    let a = snap.session_window().map(|w| w.used_percent).unwrap_or(0.0);
                    let b = snap.weekly_window().map(|w| w.used_percent).unwrap_or(0.0);
                    a.max(b) / 100.0
                });
                Bar { color: color(*p), fraction }
            })
            .collect();
        if out.is_empty() {
            out = ProviderId::ALL.iter().map(|p| Bar { color: color(*p), fraction: None }).collect();
        }
        out
    }

    pub fn tooltip(&self) -> String {
        let settings = self.settings();
        let g = self.shared.lock().unwrap();
        let mut lines = vec![];
        for p in &settings.enabled_providers {
            let Some(snap) = g.states.get(p).and_then(|s| s.active()).and_then(|a| a.snapshot.as_ref()) else { continue };
            let pct = |w: Option<&RateWindow>| w.map(|w| format!("{}%", w.used_percent.round())).unwrap_or_else(|| "-".into());
            lines.push(format!("{}：5h {} · 周 {}", p.short_name(), pct(snap.session_window()), pct(snap.weekly_window())));
        }
        if lines.is_empty() { "cc-bar".into() } else { format!("cc-bar\n{}", lines.join("\n")) }
    }

    // MARK: - 面板状态

    pub fn state_json(&self, max_height: f64) -> String {
        let settings = self.settings();
        let g = self.shared.lock().unwrap();
        let providers: Vec<Value> = ProviderId::ALL
            .iter()
            .map(|p| {
                let st = g.states.get(p);
                json!({
                    "id": p.key(),
                    "displayName": p.display_name(),
                    "shortName": p.short_name(),
                    "enabled": settings.is_enabled(*p),
                    "loaded": st.map(|s| s.loaded).unwrap_or(false),
                    "refreshing": st.map(|s| s.refreshing).unwrap_or(false),
                    "liveError": st.and_then(|s| s.live_error.clone()),
                    "lastRefresh": st.and_then(|s| s.last_refresh),
                    "accounts": st.map(|s| serde_json::to_value(&s.accounts).unwrap_or(Value::Null)).unwrap_or(json!([])),
                    "cost": st.and_then(|s| s.cost.as_ref()).map(cost::to_value),
                    "costLoading": st.map(|s| s.cost_loading).unwrap_or(false),
                })
            })
            .collect();
        json!({
            "version": util::VERSION,
            "repo": util::REPO_URL,
            "maxHeight": max_height,
            "providers": providers,
            "switching": g.switching,
            "waitingLogin": g.waiting_login.map(|p| p.key()),
            "relogin": g.relogin.as_ref().map(|a| json!({"id": a.id, "provider": a.provider.key(), "displayName": a.display_name()})),
            "oauthInProgress": g.oauth_in_progress,
            "importCount": g.import_count,
            "pricingUpdatedAt": crate::pricing::shared().updated_at(),
            "settings": {
                "refreshMinutes": settings.refresh_minutes,
                "enabledProviders": settings.enabled_providers.iter().map(|p| p.key()).collect::<Vec<_>>(),
                "notifications": settings.notifications,
                "showCost": settings.show_cost,
                "ballVisible": settings.ball_visible,
                "ballTopmost": settings.ball_topmost,
                "launchAtLogin": settings::launch_at_login(),
                "selected": settings.selected.map(|p| p.key()),
            },
            "paths": {
                "claude": util::claude_config_dir().display().to_string(),
                "codex": util::codex_home().display().to_string(),
            },
        })
        .to_string()
    }
}

fn short_duration(secs: f64) -> String {
    let s = secs.max(0.0) as i64;
    let (d, h, m) = (s / 86400, (s % 86400) / 3600, (s % 3600) / 60);
    if d > 0 {
        format!("{d}天{h}小时")
    } else if h > 0 {
        format!("{h}小时{m}分")
    } else {
        format!("{}分钟", m.max(1))
    }
}
