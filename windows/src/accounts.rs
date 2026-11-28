//! 多账号：自动保存 CLI 当前登录的账号、一键切换、隔离登录新增账号。
//!
//! 账号元数据存 %APPDATA%\cc-bar\accounts.json；凭据用 DPAPI 加密后存 secrets\<provider>.<id>.bin。

use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};

use crate::model::*;
use crate::providers::antigravity::AntigravityProvider;
use crate::providers::claude::ClaudeProvider;
use crate::providers::codex::CodexProvider;
use crate::providers::{google_login, Provider};
use crate::{secret, util};

// MARK: - 存储

pub struct AccountStore {
    file: PathBuf,
    dir: PathBuf,
    inner: Mutex<StoreInner>,
}

struct StoreInner {
    accounts: Vec<SavedAccount>,
    secrets: HashMap<String, Credential>,
}

impl AccountStore {
    pub fn new(root: PathBuf) -> Self {
        let file = root.join("accounts.json");
        let accounts = fs::read(&file).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        AccountStore { file, dir: root.join("secrets"), inner: Mutex::new(StoreInner { accounts, secrets: HashMap::new() }) }
    }

    fn save(&self, accounts: &[SavedAccount]) {
        if let Ok(data) = serde_json::to_vec_pretty(accounts) {
            let _ = util::atomic_write(&self.file, &data);
        }
    }

    pub fn all(&self, provider: ProviderId) -> Vec<SavedAccount> {
        self.inner.lock().unwrap().accounts.iter().filter(|a| a.provider == provider).cloned().collect()
    }

    pub fn account(&self, id: &str) -> Option<SavedAccount> {
        self.inner.lock().unwrap().accounts.iter().find(|a| a.id == id).cloned()
    }

    pub fn find(&self, provider: ProviderId, identity: &str) -> Option<SavedAccount> {
        self.inner.lock().unwrap().accounts.iter().find(|a| a.provider == provider && a.identity == identity).cloned()
    }

    pub fn upsert(&self, account: &SavedAccount) {
        let mut g = self.inner.lock().unwrap();
        match g.accounts.iter_mut().find(|a| a.id == account.id) {
            Some(a) => *a = account.clone(),
            None => g.accounts.push(account.clone()),
        }
        let list = g.accounts.clone();
        drop(g);
        self.save(&list);
    }

    pub fn remove(&self, account: &SavedAccount) {
        let mut g = self.inner.lock().unwrap();
        g.accounts.retain(|a| a.id != account.id);
        g.secrets.remove(&account.id);
        let list = g.accounts.clone();
        drop(g);
        let _ = fs::remove_file(self.secret_path(account));
        self.save(&list);
    }

    fn secret_path(&self, a: &SavedAccount) -> PathBuf {
        self.dir.join(format!("{}.{}.bin", a.provider.key(), a.id))
    }

    pub fn secret(&self, a: &SavedAccount) -> Option<Credential> {
        if let Some(c) = self.inner.lock().unwrap().secrets.get(&a.id) {
            return Some(c.clone());
        }
        let data = fs::read(self.secret_path(a)).ok()?;
        let cred = Credential::from_bytes(&secret::unprotect(&data)?)?;
        self.inner.lock().unwrap().secrets.insert(a.id.clone(), cred.clone());
        Some(cred)
    }

    pub fn set_secret(&self, c: &Credential, a: &SavedAccount) -> PResult<()> {
        let sealed = secret::protect(&c.to_bytes()).ok_or_else(|| ProviderError::Other("加密凭据失败".into()))?;
        util::atomic_write(&self.secret_path(a), &sealed).map_err(|e| ProviderError::Other(format!("保存凭据失败：{e}")))?;
        self.inner.lock().unwrap().secrets.insert(a.id.clone(), c.clone());
        Ok(())
    }
}

// MARK: - 管理

pub struct LiveState {
    pub account: Option<SavedAccount>,
    pub credential: Option<Credential>,
    pub error: Option<String>,
}

pub struct IsolatedLogin {
    pub provider: ProviderId,
    pub dir: PathBuf,
    pub script: PathBuf,
}

pub struct AccountManager {
    pub store: AccountStore,
    claude: ClaudeProvider,
    codex: CodexProvider,
    antigravity: AntigravityProvider,
}

impl AccountManager {
    pub fn new() -> Self {
        AccountManager {
            store: AccountStore::new(util::app_data()),
            claude: ClaudeProvider::default(),
            codex: CodexProvider::default(),
            antigravity: AntigravityProvider::default(),
        }
    }

    pub fn provider(&self, id: ProviderId) -> &dyn Provider {
        match id {
            ProviderId::Claude => &self.claude,
            ProviderId::Codex => &self.codex,
            ProviderId::Antigravity => &self.antigravity,
        }
    }

    /// 同步 CLI 当前账号：识别身份并保存/更新到账号库
    pub fn sync_live(&self, id: ProviderId) -> LiveState {
        let p = self.provider(id);
        let Some(live) = p.read_live() else { return LiveState { account: None, credential: None, error: None } };
        match p.identify(&live).and_then(|identity| self.save(&live, &identity, id)) {
            Ok(a) => LiveState { account: Some(a), credential: Some(live), error: None },
            Err(e) => LiveState { account: None, credential: Some(live), error: Some(e.to_string()) },
        }
    }

    /// 保存凭据（已存在相同身份则更新）
    pub fn save(&self, c: &Credential, identity: &AccountIdentity, id: ProviderId) -> PResult<SavedAccount> {
        let prepared = self.provider(id).prepare(c.clone(), identity);
        let now = util::now();
        let existing = self.store.find(id, &identity.identity);
        let mut changed = existing.is_none();
        let mut account = existing.unwrap_or_else(|| SavedAccount {
            id: uuid(),
            provider: id,
            identity: identity.identity.clone(),
            email: identity.email.clone(),
            label: None,
            plan: identity.plan.clone(),
            added_at: now,
            updated_at: now,
        });
        if identity.email.is_some() && account.email != identity.email {
            account.email = identity.email.clone();
            changed = true;
        }
        if identity.plan.is_some() && account.plan != identity.plan {
            account.plan = identity.plan.clone();
            changed = true;
        }
        if self.store.secret(&account).as_ref() != Some(&prepared) {
            self.store.set_secret(&prepared, &account)?;
            account.updated_at = now;
            changed = true;
        }
        if changed {
            self.store.upsert(&account);
        }
        Ok(account)
    }

    /// 切换到指定账号（可指定工作区；同一登录内切换工作区不需要重新登录）
    pub fn switch_to(&self, account: &SavedAccount, workspace: Option<&str>) -> PResult<()> {
        let p = self.provider(account.provider);
        let current = self.sync_live(account.provider);
        if current.account.as_ref().map(|a| &a.id) == Some(&account.id) {
            let (Some(ws), Some(live)) = (workspace, current.credential.as_ref()) else { return Ok(()) };
            if !p.supports_workspaces() || p.selected_workspace(live).as_deref() == Some(ws) {
                return Ok(());
            }
            let switched = p.select_workspace(live, ws)?;
            // 换取期间 CLI 若刚好刷新了 token，不能用旧的 refresh token 覆盖它
            match p.read_live() {
                Some(now) if p.fingerprint(&now) == p.fingerprint(live) => {}
                _ => return Err(ProviderError::Other(format!("{} 刚刚刷新了登录，请再试一次", account.provider.display_name()))),
            }
            p.activate(&switched)?;
            let _ = self.store.set_secret(&switched, account);
            return Ok(());
        }
        // 当前登录的账号没能识别保存时，若它也不是已保存账号的同一份凭据，则拒绝切换，避免覆盖丢失
        if let (Some(live), None) = (&current.credential, &current.account) {
            let fp = p.fingerprint(live);
            let known = self.store.all(account.provider).iter().any(|s| self.store.secret(s).map(|c| p.fingerprint(&c) == fp).unwrap_or(false));
            if !known {
                return Err(ProviderError::Other(format!(
                    "无法识别并保存当前登录的账号（{}），为避免丢失已取消切换，请稍后重试",
                    current.error.unwrap_or_else(|| "未知原因".into())
                )));
            }
        }
        let mut secret = self.store.secret(account).ok_or_else(|| ProviderError::Invalid("找不到该账号的凭据，请重新登录添加".into()))?;
        // 先确认目标账号的登录还有效（顺便刷新 token），避免把已被吊销的凭据写给 CLI
        match p.fetch_usage(&secret, false) {
            Ok((_, Some(refreshed))) => {
                let _ = self.store.set_secret(&refreshed, account);
                secret = refreshed;
            }
            Ok(_) => {}
            Err(e) if e.is_login_expired() => return Err(e),
            Err(_) => {} // 网络问题等：不影响切换
        }
        if let Some(ws) = workspace.filter(|_| p.supports_workspaces()) {
            secret = p.select_workspace(&secret, ws)?;
            let _ = self.store.set_secret(&secret, account);
        }
        p.activate(&secret)
    }

    /// 查询某个账号的额度，自动保存刷新后的 token。支持工作区的服务为每个工作区各返回一行
    pub fn fetch_usage(&self, account: &SavedAccount, live: Option<&Credential>) -> Vec<AccountUsage> {
        let is_live = live.is_some();
        let Some(mut cred) = live.cloned().or_else(|| self.store.secret(account)) else {
            let mut u = AccountUsage::new(account, None, is_live);
            u.error = Some("缺少凭据".into());
            return vec![u];
        };
        let p = self.provider(account.provider);
        let mut updated = account.clone();
        let mut primary = AccountUsage::new(account, None, is_live);
        match p.fetch_usage(&cred, is_live) {
            Ok((snap, refreshed)) => {
                if let Some(r) = refreshed {
                    let _ = self.store.set_secret(&r, account);
                    cred = r;
                }
                if snap.plan.is_some() && updated.plan != snap.plan {
                    updated.plan = snap.plan.clone();
                    self.store.upsert(&updated);
                    primary = AccountUsage::new(&updated, None, is_live);
                }
                primary.snapshot = Some(snap);
                primary.updated_at = Some(util::now());
            }
            Err(e) => {
                primary.error = Some(e.to_string());
                primary.needs_relogin = e.is_login_expired();
                primary.updated_at = Some(util::now());
                return vec![primary];
            }
        }
        if !p.supports_workspaces() {
            return vec![primary];
        }
        let Ok(list) = p.workspaces(&cred) else { return vec![primary] };
        if list.len() <= 1 {
            return vec![primary];
        }
        let selected = p.selected_workspace(&cred);
        let others: Vec<AccountUsage> = std::thread::scope(|s| {
            let handles: Vec<_> = list
                .iter()
                .filter(|w| Some(&w.id) != selected.as_ref())
                .map(|w| {
                    let (cred, updated) = (&cred, &updated);
                    s.spawn(move || {
                        let mut u = AccountUsage::new(updated, Some(w.clone()), false);
                        match p.fetch_workspace_usage(cred, &w.id) {
                            Ok(snap) => u.snapshot = Some(snap),
                            Err(e) => u.error = Some(if w.switchable { e.to_string() } else { "该工作区需要单独登录（SSO）".into() }),
                        }
                        u.updated_at = Some(util::now());
                        u
                    })
                })
                .collect();
            handles.into_iter().filter_map(|h| h.join().ok()).collect()
        });
        let mut rows = vec![];
        for w in &list {
            if Some(&w.id) == selected.as_ref() {
                let mut row = primary.clone();
                row.workspace = Some(w.clone());
                row.id = format!("{}#{}", updated.id, w.id);
                rows.push(row);
            } else if let Some(r) = others.iter().find(|u| u.workspace.as_ref().map(|x| &x.id) == Some(&w.id)) {
                rows.push(r.clone());
            }
        }
        if selected.is_none() || !list.iter().any(|w| Some(&w.id) == selected.as_ref()) {
            rows.insert(0, primary);
        }
        rows
    }

    pub fn remove(&self, a: &SavedAccount) {
        self.store.remove(a);
    }

    pub fn rename(&self, a: &SavedAccount, label: &str) {
        let mut x = a.clone();
        let t = label.trim();
        x.label = if t.is_empty() { None } else { Some(t.to_string()) };
        self.store.upsert(&x);
    }

    // MARK: - 隔离登录

    fn logins_dir() -> PathBuf {
        util::local_data().join("logins")
    }

    /// 准备隔离登录：新账号登录到临时目录，CLI 当前的登录完全不受影响。返回的脚本在新控制台中运行
    pub fn begin_isolated_login(&self, id: ProviderId) -> PResult<IsolatedLogin> {
        let dir = Self::logins_dir().join(format!("login-{}-{}", id.key(), &uuid()[..8]));
        fs::create_dir_all(&dir).map_err(|e| ProviderError::Other(e.to_string()))?;
        let (env, command) = self.provider(id).isolated_login(&dir).ok_or_else(|| ProviderError::Other(format!("{} 不支持在终端中添加账号", id.display_name())))?;
        let mut script = String::from("@echo off\r\nchcp 65001 >nul\r\n");
        script += &format!("title cc-bar - {} 登录\r\n", id.display_name());
        script += &format!("echo cc-bar：正在为 {} 登录新账号\r\n", id.display_name());
        script += "echo （在独立的临时目录中登录，不会影响也不会退出你当前的账号）\r\necho.\r\n";
        for (k, v) in &env {
            script += &format!("set \"{k}={v}\"\r\n");
        }
        script += &format!("call {command}\r\n");
        script += "echo.\r\necho 完成后可以关闭此窗口，cc-bar 会自动识别并保存新账号。\r\npause\r\n";
        let path = dir.join("login.cmd");
        util::atomic_write(&path, script.as_bytes()).map_err(|e| ProviderError::Other(e.to_string()))?;
        Ok(IsolatedLogin { provider: id, dir, script: path })
    }

    /// 检查隔离登录是否完成：完成则识别并保存账号（已存在的同一账号会更新凭据）
    pub fn collect_isolated_login(&self, login: &IsolatedLogin) -> PResult<Option<SavedAccount>> {
        let p = self.provider(login.provider);
        let Some(cred) = p.read_isolated(&login.dir) else { return Ok(None) };
        let identity = p.identify(&cred)?;
        let account = self.save(&cred, &identity, login.provider)?;
        // 该账号恰好也是 CLI 当前账号（CLI 的登录已失效时的「重新登录」），顺便把新凭据交给 CLI
        if let Some(live) = p.read_live() {
            if p.identify(&live).map(|i| i.identity == identity.identity).unwrap_or(false) {
                if let Some(saved) = self.store.secret(&account) {
                    let _ = p.activate(&saved);
                }
            }
        }
        Ok(Some(account))
    }

    pub fn finish_isolated_login(&self, login: &IsolatedLogin) {
        self.provider(login.provider).cleanup_isolated(&login.dir);
    }

    /// 清理被取消或中断的隔离登录（超过 30 分钟的临时目录）
    pub fn sweep_stale_logins(&self) {
        let Ok(entries) = fs::read_dir(Self::logins_dir()) else { return };
        for e in entries.flatten() {
            let old = e.metadata().and_then(|m| m.created()).ok().and_then(|t| t.elapsed().ok()).map(|d| d.as_secs() > 1800).unwrap_or(true);
            if old {
                let _ = fs::remove_dir_all(e.path());
            }
        }
    }

    // MARK: - Antigravity

    pub fn antigravity(&self) -> &AntigravityProvider {
        &self.antigravity
    }

    /// Antigravity Tools 中尚未保存到 cc-bar 的账号数
    pub fn antigravity_import_count(&self) -> usize {
        let saved: Vec<String> = self.store.all(ProviderId::Antigravity).into_iter().map(|a| a.identity).collect();
        self.antigravity()
            .import_candidates()
            .iter()
            .filter(|c| match util::s(c.json(), "id_token_email") {
                Some(e) => !saved.contains(&e.to_lowercase()),
                None => true,
            })
            .count()
    }

    pub fn import_antigravity_tools(&self) -> usize {
        let ag = self.antigravity();
        let mut added = 0;
        for c in ag.import_candidates() {
            let Ok(identity) = ag.identify(&c) else { continue };
            if self.store.find(ProviderId::Antigravity, &identity.identity).is_some() {
                continue;
            }
            if self.save(&c, &identity, ProviderId::Antigravity).is_ok() {
                added += 1;
            }
        }
        added
    }

    /// 原生 Google 登录添加 Antigravity 账号（不影响 agy 当前账号）
    pub fn add_antigravity_via_google(&self, open_url: impl Fn(&str), cancel: Arc<AtomicBool>) -> PResult<SavedAccount> {
        let cred = google_login::login(open_url, cancel)?;
        let identity = self.antigravity().identify(&cred)?;
        self.save(&cred, &identity, ProviderId::Antigravity)
    }
}

pub fn uuid() -> String {
    let mut b = [0u8; 16];
    secret::random_bytes(&mut b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02X}")).collect();
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}
