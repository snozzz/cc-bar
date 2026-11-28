//! cc-bar for Windows：托盘 + 可拖动的置顶悬浮球，点开后下拉显示各 AI 的额度、成本与账号切换。
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod accounts;
mod builtin_pricing;
mod core;
mod cost;
mod http;
mod model;
mod pricing;
mod providers;
mod render;
mod secret;
mod settings;
mod ui;
mod util;

use windows::core::w;
use windows::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS};
use windows::Win32::System::Com::{CoInitializeEx, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE};
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--probe") {
        return probe();
    }
    if args.iter().any(|a| a == "--cost") {
        return cost_report();
    }

    unsafe {
        // 单实例：已在运行时让已有实例弹出面板
        let _mutex = CreateMutexW(None, true, w!("Local\\cc-bar.single-instance"));
        if GetLastError() == ERROR_ALREADY_EXISTS {
            let route = args.iter().position(|a| a == "--show").and_then(|i| args.get(i + 1)).map(String::as_str);
            ui::signal_existing(route);
            return;
        }
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    }
    std::panic::set_hook(Box::new(|info| util::log(format!("panic: {info}"))));
    if let Err(e) = ui::run() {
        util::log(format!("启动失败：{e}"));
    }
}

/// 调试：在控制台打印各服务当前账号的额度
fn probe() {
    attach_console();
    let m = accounts::AccountManager::new();
    for id in model::ProviderId::ALL {
        let p = m.provider(id);
        let Some(live) = p.read_live() else {
            println!("{}: 未登录", id.display_name());
            continue;
        };
        match p.identify(&live) {
            Ok(i) => println!("{}: {} ({})", id.display_name(), i.email.unwrap_or_default(), i.plan.unwrap_or_default()),
            Err(e) => println!("{}: 无法识别 {e}", id.display_name()),
        }
        match p.fetch_usage(&live, true) {
            Ok((snap, _)) => {
                for w in snap.primary_windows() {
                    println!("  {}: {:.0}%", w.title, w.used_percent);
                }
            }
            Err(e) => println!("  错误：{e}"),
        }
    }
}

fn cost_report() {
    attach_console();
    for id in [model::ProviderId::Claude, model::ProviderId::Codex] {
        let t = std::time::Instant::now();
        if let Some(s) = cost::shared().summary(id) {
            println!("{}: 今天 {} · 7 天 {} · 30 天 {} · 累计 {}（{} tokens）· {:?}", id.display_name(),
                model::format_usd(s.today.cost), model::format_usd(s.last7.cost), model::format_usd(s.last30.cost),
                model::format_usd(s.all_time.cost), s.all_time.tokens.total, t.elapsed());
        }
    }
}

fn attach_console() {
    use windows::Win32::System::Console::{AttachConsole, ATTACH_PARENT_PROCESS};
    unsafe {
        let _ = AttachConsole(ATTACH_PARENT_PROCESS);
    }
}
