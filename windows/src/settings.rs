//! 设置（%APPDATA%\cc-bar\settings.json）与开机自启动（注册表 Run 键）

use serde::{Deserialize, Serialize};
use windows::core::PCWSTR;
use windows::Win32::System::Registry::*;

use crate::model::ProviderId;
use crate::util::{self, wide};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    pub refresh_minutes: u32,
    pub enabled_providers: Vec<ProviderId>,
    pub notifications: bool,
    pub show_cost: bool,
    /// 悬浮球：显示 / 置顶 / 位置（物理像素，窗口左上角）
    pub ball_visible: bool,
    pub ball_topmost: bool,
    pub ball_x: Option<i32>,
    pub ball_y: Option<i32>,
    pub selected: Option<ProviderId>,
    pub notified_keys: Vec<String>,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            refresh_minutes: 5,
            enabled_providers: ProviderId::ALL.to_vec(),
            notifications: true,
            show_cost: true,
            ball_visible: true,
            ball_topmost: true,
            ball_x: None,
            ball_y: None,
            selected: None,
            notified_keys: vec![],
        }
    }
}

fn file() -> std::path::PathBuf {
    util::app_data().join("settings.json")
}

impl Settings {
    pub fn load() -> Settings {
        let mut s: Settings = std::fs::read(file()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        if ![1, 2, 5, 10, 15, 30].contains(&s.refresh_minutes) {
            s.refresh_minutes = 5;
        }
        s
    }

    pub fn save(&self) {
        if let Ok(data) = serde_json::to_vec_pretty(self) {
            let _ = util::atomic_write(&file(), &data);
        }
    }

    pub fn is_enabled(&self, p: ProviderId) -> bool {
        self.enabled_providers.contains(&p)
    }
}

const RUN_KEY: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Run";
const RUN_VALUE: &str = "cc-bar";

fn run_key(write: bool) -> Option<HKEY> {
    unsafe {
        let mut key = HKEY::default();
        let access = if write { KEY_SET_VALUE | KEY_QUERY_VALUE } else { KEY_QUERY_VALUE };
        let k = wide(RUN_KEY);
        RegOpenKeyExW(HKEY_CURRENT_USER, PCWSTR(k.as_ptr()), None, access, &mut key).ok().ok()?;
        Some(key)
    }
}

pub fn launch_at_login() -> bool {
    let Some(key) = run_key(false) else { return false };
    unsafe {
        let name = wide(RUN_VALUE);
        let found = RegQueryValueExW(key, PCWSTR(name.as_ptr()), None, None, None, None).is_ok();
        let _ = RegCloseKey(key);
        found
    }
}

pub fn set_launch_at_login(on: bool) -> bool {
    let Some(key) = run_key(true) else { return false };
    unsafe {
        let name = wide(RUN_VALUE);
        let ok = if on {
            let exe = std::env::current_exe().map(|p| p.display().to_string()).unwrap_or_default();
            let value = wide(&format!("\"{exe}\" --autostart"));
            let bytes = std::slice::from_raw_parts(value.as_ptr() as *const u8, value.len() * 2);
            RegSetValueExW(key, PCWSTR(name.as_ptr()), None, REG_SZ, Some(bytes)).is_ok()
        } else {
            let r = RegDeleteValueW(key, PCWSTR(name.as_ptr()));
            r.is_ok() || r == windows::Win32::Foundation::ERROR_FILE_NOT_FOUND
        };
        let _ = RegCloseKey(key);
        ok
    }
}
