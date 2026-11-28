//! Win32 界面：隐藏主窗口（托盘消息、定时器）、悬浮球（分层窗口）、下拉面板（WebView2）。
//! 只在 UI 线程使用；后台线程通过 core::post 发消息过来。

use std::cell::{Cell, RefCell};
use std::num::NonZeroIsize;
use std::time::{Duration, Instant};

use raw_window_handle::{HandleError, HasWindowHandle, RawWindowHandle, Win32WindowHandle, WindowHandle};
use serde_json::Value;
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Dwm::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::DataExchange::COPYDATASTRUCT;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::*;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::Shell::*;
use windows::Win32::UI::WindowsAndMessaging::*;

use crate::core::{self, core, Event, WM_APP_EVENT, WM_APP_HIDE, WM_APP_IPC, WM_APP_REFRESHED, WM_APP_SHOW, WM_APP_TRAY, WM_APP_UPDATE};
use crate::render::{self, Bar};
use crate::util::{self, wide};

const MAIN_CLASS: PCWSTR = w!("cc-bar.main");
const BALL_CLASS: PCWSTR = w!("cc-bar.ball");
const PANEL_CLASS: PCWSTR = w!("cc-bar.panel");

const TIMER_REFRESH: usize = 1;
const TIMER_WEBVIEW_IDLE: usize = 2;

/// 悬浮球窗口边长（逻辑像素，含阴影边距）与球体外边距
const BALL_SIZE: f32 = 60.0;
const BALL_MARGIN: f32 = 8.0;
const PANEL_WIDTH: f32 = 380.0;

const WM_MOUSELEAVE_: u32 = 0x02A3;
const NIN_SELECT_: u32 = WM_USER;
const NIN_KEYSELECT_: u32 = WM_USER + 1;

const MENU_OPEN: usize = 1;
const MENU_TOPMOST: usize = 2;
const MENU_BALL: usize = 3;
const MENU_REFRESH: usize = 4;
const MENU_SETTINGS: usize = 5;
const MENU_AUTOSTART: usize = 6;
const MENU_QUIT: usize = 7;

#[derive(Clone, Copy, PartialEq)]
enum Anchor {
    Ball,
    Point(i32, i32),
}

#[derive(Clone, Copy)]
struct Drag {
    cursor: POINT,
    origin: POINT,
    moved: bool,
}

struct Ui {
    main: Cell<HWND>,
    ball: Cell<HWND>,
    panel: Cell<HWND>,
    tray_icon: Cell<HICON>,
    tray_added: Cell<bool>,
    taskbar_created: Cell<u32>,
    webview: RefCell<Option<wry::WebView>>,
    web_context: RefCell<Option<wry::WebContext>>,
    panel_visible: Cell<bool>,
    panel_ready: Cell<bool>,
    pending_show: Cell<bool>,
    last_hidden: Cell<Option<Instant>>,
    anchor: Cell<Anchor>,
    content_height: Cell<f64>,
    ipc: RefCell<Vec<String>>,
    hover: Cell<bool>,
    tracking: Cell<bool>,
    drag: Cell<Option<Drag>>,
    last_bars: RefCell<Vec<Bar>>,
    last_tip: RefCell<String>,
    refresh_minutes: Cell<u32>,
    pending_route: RefCell<Option<String>>,
    mouse_hook: Cell<HHOOK>,
}

thread_local! {
    static UI: &'static Ui = Box::leak(Box::new(Ui {
        main: Cell::new(HWND::default()),
        ball: Cell::new(HWND::default()),
        panel: Cell::new(HWND::default()),
        tray_icon: Cell::new(HICON::default()),
        tray_added: Cell::new(false),
        taskbar_created: Cell::new(0),
        webview: RefCell::new(None),
        web_context: RefCell::new(None),
        panel_visible: Cell::new(false),
        panel_ready: Cell::new(false),
        pending_show: Cell::new(false),
        last_hidden: Cell::new(None),
        anchor: Cell::new(Anchor::Ball),
        content_height: Cell::new(520.0),
        ipc: RefCell::new(vec![]),
        hover: Cell::new(false),
        tracking: Cell::new(false),
        drag: Cell::new(None),
        last_bars: RefCell::new(vec![]),
        last_tip: RefCell::new(String::new()),
        refresh_minutes: Cell::new(0),
        pending_route: RefCell::new(None),
        mouse_hook: Cell::new(HHOOK::default()),
    }));
}

fn ui() -> &'static Ui {
    UI.with(|u| *u)
}

struct Hwnd(isize);
impl HasWindowHandle for Hwnd {
    fn window_handle(&self) -> Result<WindowHandle<'_>, HandleError> {
        let h = Win32WindowHandle::new(NonZeroIsize::new(self.0).ok_or(HandleError::Unavailable)?);
        Ok(unsafe { WindowHandle::borrow_raw(RawWindowHandle::Win32(h)) })
    }
}

// MARK: - 启动

pub fn run() -> windows::core::Result<()> {
    unsafe {
        let hinst: HINSTANCE = GetModuleHandleW(None)?.into();
        let icon = LoadIconW(Some(hinst), PCWSTR(1 as *const u16)).unwrap_or_default();
        let procs: [(PCWSTR, WNDPROC, PCWSTR); 3] = [(MAIN_CLASS, Some(main_proc), IDC_ARROW), (BALL_CLASS, Some(ball_proc), IDC_HAND), (PANEL_CLASS, Some(panel_proc), IDC_ARROW)];
        for (class, proc_, cursor) in procs {
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: proc_,
                hInstance: hinst,
                hIcon: icon,
                hCursor: LoadCursorW(None, cursor).unwrap_or_default(),
                lpszClassName: class,
                ..Default::default()
            };
            RegisterClassExW(&wc);
        }
        let u = ui();
        let main = CreateWindowExW(WINDOW_EX_STYLE(0), MAIN_CLASS, w!("cc-bar"), WS_POPUP, 0, 0, 0, 0, None, None, Some(hinst), None)?;
        u.main.set(main);
        core::MAIN_HWND.store(main.0 as isize, std::sync::atomic::Ordering::Relaxed);
        u.taskbar_created.set(RegisterWindowMessageW(w!("TaskbarCreated")));

        let settings = core().settings();
        let ball = CreateWindowExW(
            WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | if settings.ball_topmost { WS_EX_TOPMOST } else { WINDOW_EX_STYLE(0) },
            BALL_CLASS, w!("cc-bar"), WS_POPUP, 0, 0, 1, 1, None, None, Some(hinst), None,
        )?;
        u.ball.set(ball);
        place_ball_initial();

        let panel = CreateWindowExW(
            WS_EX_TOOLWINDOW | WS_EX_TOPMOST,
            PANEL_CLASS, w!("cc-bar"), WS_POPUP | WS_THICKFRAME | WS_CLIPCHILDREN, 0, 0, 380, 520, None, None, Some(hinst), None,
        )?;
        u.panel.set(panel);
        let round = DWMWCP_ROUND;
        let _ = DwmSetWindowAttribute(panel, DWMWA_WINDOW_CORNER_PREFERENCE, &round as *const _ as *const _, std::mem::size_of_val(&round) as u32);

        tray_add();
        render_ball();
        if settings.ball_visible {
            let _ = ShowWindow(ball, SW_SHOWNOACTIVATE);
        }
        schedule_refresh();
        core().start();

        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    Ok(())
}

/// 已有实例在运行时：让它显示面板（可指定页面，例如 `--show codex` / `--show settings`）
pub fn signal_existing(route: Option<&str>) -> bool {
    unsafe {
        let Ok(h) = FindWindowW(MAIN_CLASS, None) else { return false };
        if h.is_invalid() {
            return false;
        }
        // 允许已运行的实例把面板切到前台（否则会被系统的前台锁拦住）
        let mut pid = 0u32;
        GetWindowThreadProcessId(h, Some(&mut pid));
        if pid != 0 {
            let _ = AllowSetForegroundWindow(pid);
        }
        if let Some(r) = route {
            let bytes = r.as_bytes();
            let data = COPYDATASTRUCT { dwData: 1, cbData: bytes.len() as u32, lpData: bytes.as_ptr() as *mut _ };
            SendMessageW(h, WM_COPYDATA, None, Some(LPARAM(&data as *const _ as isize)));
        } else {
            let _ = PostMessageW(Some(h), WM_APP_SHOW, WPARAM(0), LPARAM(0));
        }
        true
    }
}

fn schedule_refresh() {
    let minutes = core().settings().refresh_minutes;
    let u = ui();
    if u.refresh_minutes.get() == minutes {
        return;
    }
    u.refresh_minutes.set(minutes);
    unsafe {
        SetTimer(Some(u.main.get()), TIMER_REFRESH, minutes * 60_000, None);
    }
}

// MARK: - 尺寸与显示器

fn dpi_scale(hwnd: HWND) -> f32 {
    let d = unsafe { GetDpiForWindow(hwnd) };
    if d == 0 { 1.0 } else { d as f32 / 96.0 }
}

fn monitor_at(pt: POINT) -> (RECT, f32) {
    unsafe {
        let mon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
        let mut info = MONITORINFO { cbSize: std::mem::size_of::<MONITORINFO>() as u32, ..Default::default() };
        let _ = GetMonitorInfoW(mon, &mut info);
        let (mut dx, mut dy) = (96u32, 96u32);
        let _ = GetDpiForMonitor(mon, MDT_EFFECTIVE_DPI, &mut dx, &mut dy);
        (info.rcWork, dx as f32 / 96.0)
    }
}

fn window_rect(h: HWND) -> RECT {
    let mut r = RECT::default();
    unsafe {
        let _ = GetWindowRect(h, &mut r);
    }
    r
}

// MARK: - 悬浮球

fn ball_size(scale: f32) -> i32 {
    (BALL_SIZE * scale).round() as i32
}

fn place_ball_initial() {
    let s = core().settings();
    let (x, y) = match (s.ball_x, s.ball_y) {
        (Some(x), Some(y)) => (x, y),
        _ => {
            let (work, scale) = monitor_at(POINT { x: 0, y: 0 });
            let size = ball_size(scale);
            (work.right - size - (16.0 * scale) as i32, work.top + ((work.bottom - work.top) as f32 * 0.28) as i32)
        }
    };
    let (x, y) = clamp_ball(x, y);
    unsafe {
        let _ = SetWindowPos(ui().ball.get(), None, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    }
}

/// 保证悬浮球完整地留在某个显示器的工作区内
fn clamp_ball(x: i32, y: i32) -> (i32, i32) {
    let (work, scale) = monitor_at(POINT { x: x + 30, y: y + 30 });
    let size = ball_size(scale);
    let m = (BALL_MARGIN * scale) as i32 - 2;
    (x.clamp(work.left - m, work.right - size + m), y.clamp(work.top - m, work.bottom - size + m))
}

fn render_ball() {
    let u = ui();
    let ball = u.ball.get();
    let scale = dpi_scale(ball);
    let size = ball_size(scale);
    let bars = core().bars();
    *u.last_bars.borrow_mut() = bars.clone();
    let Some(pm) = render::ball(size as u32, scale, &bars, u.hover.get()) else { return };
    unsafe {
        let Some((bmp, mem)) = render::dib(&pm) else { return };
        let old = SelectObject(mem, bmp.into());
        let r = window_rect(ball);
        let pos = POINT { x: r.left, y: r.top };
        let sz = SIZE { cx: size, cy: size };
        let src = POINT::default();
        let blend = BLENDFUNCTION { BlendOp: AC_SRC_OVER as u8, BlendFlags: 0, SourceConstantAlpha: 255, AlphaFormat: AC_SRC_ALPHA as u8 };
        let screen = GetDC(None);
        let _ = UpdateLayeredWindow(ball, Some(screen), Some(&pos), Some(&sz), Some(mem), Some(&src), COLORREF(0), Some(&blend), ULW_ALPHA);
        ReleaseDC(None, screen);
        SelectObject(mem, old);
        let _ = DeleteObject(bmp.into());
        let _ = DeleteDC(mem);
    }
}

fn apply_ball_settings() {
    let s = core().settings();
    let ball = ui().ball.get();
    unsafe {
        let after = if s.ball_topmost { HWND_TOPMOST } else { HWND_NOTOPMOST };
        let _ = SetWindowPos(ball, Some(after), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        let _ = ShowWindow(ball, if s.ball_visible { SW_SHOWNOACTIVATE } else { SW_HIDE });
    }
}

unsafe extern "system" fn ball_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let u = ui();
    match msg {
        WM_MOUSEACTIVATE => return LRESULT(MA_NOACTIVATE as isize),
        WM_LBUTTONDOWN => {
            SetCapture(hwnd);
            let mut c = POINT::default();
            let _ = GetCursorPos(&mut c);
            let r = window_rect(hwnd);
            u.drag.set(Some(Drag { cursor: c, origin: POINT { x: r.left, y: r.top }, moved: false }));
            return LRESULT(0);
        }
        WM_MOUSEMOVE => {
            if !u.tracking.get() {
                let mut t = TRACKMOUSEEVENT { cbSize: std::mem::size_of::<TRACKMOUSEEVENT>() as u32, dwFlags: TME_LEAVE, hwndTrack: hwnd, dwHoverTime: 0 };
                let _ = TrackMouseEvent(&mut t);
                u.tracking.set(true);
            }
            if !u.hover.get() {
                u.hover.set(true);
                render_ball();
            }
            if let Some(mut d) = u.drag.get() {
                let mut c = POINT::default();
                let _ = GetCursorPos(&mut c);
                let (dx, dy) = (c.x - d.cursor.x, c.y - d.cursor.y);
                let threshold = (4.0 * dpi_scale(hwnd)) as i32;
                if !d.moved && (dx.abs() > threshold || dy.abs() > threshold) {
                    d.moved = true;
                    if u.panel_visible.get() {
                        hide_panel();
                    }
                }
                if d.moved {
                    let _ = SetWindowPos(hwnd, None, d.origin.x + dx, d.origin.y + dy, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
                }
                u.drag.set(Some(d));
            }
            return LRESULT(0);
        }
        WM_LBUTTONUP => {
            let d = u.drag.take();
            let _ = ReleaseCapture();
            if let Some(d) = d {
                if d.moved {
                    let r = window_rect(hwnd);
                    let (x, y) = clamp_ball(r.left, r.top);
                    let _ = SetWindowPos(hwnd, None, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
                    core().update_settings(|s| {
                        s.ball_x = Some(x);
                        s.ball_y = Some(y);
                    });
                } else {
                    toggle_panel(Anchor::Ball);
                }
            }
            return LRESULT(0);
        }
        WM_CAPTURECHANGED => {
            u.drag.set(None);
        }
        WM_MOUSELEAVE_ => {
            u.tracking.set(false);
            u.hover.set(false);
            render_ball();
            return LRESULT(0);
        }
        WM_RBUTTONUP => {
            let mut c = POINT::default();
            let _ = GetCursorPos(&mut c);
            show_menu(c, true);
            return LRESULT(0);
        }
        WM_DPICHANGED => {
            render_ball();
            return LRESULT(0);
        }
        _ => {}
    }
    DefWindowProcW(hwnd, msg, wp, lp)
}

// MARK: - 托盘

fn tray_data() -> NOTIFYICONDATAW {
    NOTIFYICONDATAW {
        cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: ui().main.get(),
        uID: 1,
        ..Default::default()
    }
}

fn tray_icon_image() -> HICON {
    let size = unsafe { GetSystemMetricsForDpi(SM_CXSMICON, GetDpiForWindow(ui().main.get()).max(96)) }.max(16) as u32;
    render::tray(size, &core().bars()).and_then(|pm| render::hicon(&pm)).unwrap_or_default()
}

fn tray_add() {
    let u = ui();
    unsafe {
        let icon = tray_icon_image();
        let mut nid = tray_data();
        nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP;
        nid.uCallbackMessage = WM_APP_TRAY;
        nid.hIcon = icon;
        util::fill_wide(&mut nid.szTip, "cc-bar");
        if Shell_NotifyIconW(NIM_ADD, &nid).as_bool() {
            nid.Anonymous.uVersion = NOTIFYICON_VERSION_4;
            let _ = Shell_NotifyIconW(NIM_SETVERSION, &nid);
            u.tray_added.set(true);
        }
        let old = u.tray_icon.replace(icon);
        if !old.is_invalid() {
            let _ = DestroyIcon(old);
        }
    }
}

fn tray_update() {
    let u = ui();
    if !u.tray_added.get() {
        return;
    }
    let tip = core().tooltip();
    unsafe {
        let icon = tray_icon_image();
        let mut nid = tray_data();
        nid.uFlags = NIF_ICON | NIF_TIP | NIF_SHOWTIP;
        nid.hIcon = icon;
        util::fill_wide(&mut nid.szTip, &tip);
        let _ = Shell_NotifyIconW(NIM_MODIFY, &nid);
        let old = u.tray_icon.replace(icon);
        if !old.is_invalid() {
            let _ = DestroyIcon(old);
        }
    }
    *u.last_tip.borrow_mut() = tip;
}

/// 系统通知（托盘气泡，Windows 10/11 上显示为通知横幅）
fn balloon(title: &str, body: &str) {
    if !ui().tray_added.get() {
        return;
    }
    unsafe {
        let mut nid = tray_data();
        nid.uFlags = NIF_INFO;
        util::fill_wide(&mut nid.szInfoTitle, title);
        util::fill_wide(&mut nid.szInfo, body);
        nid.dwInfoFlags = NIIF_INFO | NIIF_LARGE_ICON;
        let _ = Shell_NotifyIconW(NIM_MODIFY, &nid);
    }
}

fn tray_remove() {
    unsafe {
        let nid = tray_data();
        let _ = Shell_NotifyIconW(NIM_DELETE, &nid);
    }
}

fn show_menu(at: POINT, from_ball: bool) {
    let s = core().settings();
    unsafe {
        let Ok(menu) = CreatePopupMenu() else { return };
        let item = |id: usize, text: &str, checked: bool| {
            let t = wide(text);
            let flags = MF_STRING | if checked { MF_CHECKED } else { MF_UNCHECKED };
            let _ = AppendMenuW(menu, flags, id, PCWSTR(t.as_ptr()));
        };
        item(MENU_OPEN, "打开面板", false);
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
        item(MENU_TOPMOST, "悬浮球置顶显示", s.ball_topmost);
        item(MENU_BALL, if from_ball { "隐藏悬浮球" } else { "显示悬浮球" }, !from_ball && s.ball_visible);
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
        item(MENU_REFRESH, "立即刷新", false);
        item(MENU_SETTINGS, "设置…", false);
        item(MENU_AUTOSTART, "开机自动启动", crate::settings::launch_at_login());
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
        item(MENU_QUIT, "退出 cc-bar", false);
        let _ = SetMenuDefaultItem(menu, MENU_OPEN as u32, 0);

        let owner = ui().main.get();
        let _ = SetForegroundWindow(owner);
        let cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY, at.x, at.y, None, owner, None);
        let _ = PostMessageW(Some(owner), WM_NULL, WPARAM(0), LPARAM(0));
        let _ = DestroyMenu(menu);
        let anchor = if from_ball || s.ball_visible { Anchor::Ball } else { Anchor::Point(at.x, at.y) };
        match cmd.0 as usize {
            MENU_OPEN => show_panel(anchor),
            MENU_TOPMOST => {
                core().update_settings(|x| x.ball_topmost = !x.ball_topmost);
                apply_ball_settings();
            }
            MENU_BALL => {
                core().update_settings(|x| x.ball_visible = if from_ball { false } else { !x.ball_visible });
                apply_ball_settings();
                if from_ball {
                    balloon("悬浮球已隐藏", "可以随时在右下角托盘图标的菜单里重新显示");
                }
            }
            MENU_REFRESH => core().refresh_all(true),
            MENU_SETTINGS => {
                *ui().pending_route.borrow_mut() = Some("settings".into());
                show_panel(anchor);
            }
            MENU_AUTOSTART => {
                crate::settings::set_launch_at_login(!crate::settings::launch_at_login());
            }
            MENU_QUIT => quit(),
            _ => {}
        }
    }
}

fn quit() {
    tray_remove();
    let u = ui();
    u.webview.borrow_mut().take();
    u.web_context.borrow_mut().take();
    unsafe {
        PostQuitMessage(0);
    }
}

// MARK: - 主窗口消息

unsafe extern "system" fn main_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let u = ui();
    if msg == u.taskbar_created.get() && msg != 0 {
        u.tray_added.set(false);
        tray_add();
        return LRESULT(0);
    }
    match msg {
        WM_APP_UPDATE => on_update(),
        WM_APP_TRAY => {
            let event = (lp.0 & 0xffff) as u32;
            let x = (wp.0 & 0xffff) as i16 as i32;
            let y = ((wp.0 >> 16) & 0xffff) as i16 as i32;
            match event {
                NIN_SELECT_ | NIN_KEYSELECT_ => {
                    let anchor = if core().settings().ball_visible { Anchor::Ball } else { Anchor::Point(x, y) };
                    toggle_panel(anchor);
                }
                WM_CONTEXTMENU => show_menu(POINT { x, y }, false),
                _ => {}
            }
        }
        WM_APP_SHOW => {
            let anchor = if core().settings().ball_visible { Anchor::Ball } else { tray_anchor() };
            show_panel(anchor);
        }
        WM_COPYDATA => {
            let data = &*(lp.0 as *const COPYDATASTRUCT);
            let route = String::from_utf8_lossy(std::slice::from_raw_parts(data.lpData as *const u8, data.cbData as usize)).to_string();
            if route == "!hide" {
                hide_panel();
                return LRESULT(1);
            }
            *u.pending_route.borrow_mut() = Some(route);
            let anchor = if core().settings().ball_visible { Anchor::Ball } else { tray_anchor() };
            if u.panel_visible.get() {
                if let Some(r) = u.pending_route.borrow_mut().take() {
                    eval(&format!("ccbar.go({})", Value::String(r)));
                }
            } else {
                show_panel(anchor);
            }
            return LRESULT(1);
        }
        WM_APP_HIDE => hide_panel(),
        WM_APP_IPC => process_ipc(),
        WM_APP_EVENT => process_events(),
        WM_APP_REFRESHED => {
            for (title, body) in core().evaluate_notifications() {
                balloon(&title, &body);
            }
        }
        WM_TIMER => match wp.0 {
            TIMER_REFRESH => core().refresh_all(false),
            TIMER_WEBVIEW_IDLE => {
                let _ = KillTimer(Some(hwnd), TIMER_WEBVIEW_IDLE);
                if !u.panel_visible.get() {
                    u.webview.borrow_mut().take();
                    u.panel_ready.set(false);
                    util::log("面板已闲置，WebView2 已释放");
                }
            }
            _ => {}
        },
        WM_DISPLAYCHANGE => {
            let r = window_rect(u.ball.get());
            let (x, y) = clamp_ball(r.left, r.top);
            let _ = SetWindowPos(u.ball.get(), None, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
            render_ball();
        }
        WM_DESTROY => {
            tray_remove();
            PostQuitMessage(0);
        }
        _ => return DefWindowProcW(hwnd, msg, wp, lp),
    }
    LRESULT(0)
}

fn tray_anchor() -> Anchor {
    let mut c = POINT::default();
    unsafe {
        let _ = GetCursorPos(&mut c);
    }
    Anchor::Point(c.x, c.y)
}

fn on_update() {
    let u = ui();
    let bars = core().bars();
    if *u.last_bars.borrow() != bars {
        render_ball();
    }
    if *u.last_tip.borrow() != core().tooltip() || *u.last_bars.borrow() != bars {
        tray_update();
    }
    schedule_refresh();
    if u.panel_visible.get() {
        push_state();
    }
}

fn process_events() {
    for e in core().take_events() {
        match e {
            Event::Toast(msg) => {
                if ui().panel_visible.get() {
                    eval(&format!("ccbar.toast({})", Value::String(msg)));
                } else {
                    balloon("cc-bar", &msg);
                }
            }
            Event::Js(code) => eval(&code),
            Event::Notify(t, b) => balloon(&t, &b),
            Event::OpenUrl(url) => open_path(&url),
        }
    }
}

pub fn open_path(path: &str) {
    let p = wide(path);
    unsafe {
        ShellExecuteW(None, w!("open"), PCWSTR(p.as_ptr()), None, None, SW_SHOWNORMAL);
    }
}

// MARK: - 面板

unsafe extern "system" fn panel_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        // 去掉边框（保留 WS_THICKFRAME 只为获得系统阴影与圆角）
        WM_NCCALCSIZE if wp.0 != 0 => return LRESULT(0),
        WM_NCHITTEST => return LRESULT(HTCLIENT as isize),
        WM_ACTIVATE => {
            if (wp.0 & 0xffff) as u32 == WA_INACTIVE && ui().panel_visible.get() {
                hide_panel();
            }
        }
        WM_SIZE => {
            if let Some(wv) = ui().webview.borrow().as_ref() {
                let mut r = RECT::default();
                let _ = GetClientRect(hwnd, &mut r);
                let _ = wv.set_bounds(bounds(r.right - r.left, r.bottom - r.top));
            }
        }
        WM_DPICHANGED => {
            position_panel();
            return LRESULT(0);
        }
        WM_CLOSE => {
            hide_panel();
            return LRESULT(0);
        }
        _ => {}
    }
    DefWindowProcW(hwnd, msg, wp, lp)
}

fn bounds(w: i32, h: i32) -> wry::Rect {
    wry::Rect {
        position: wry::dpi::PhysicalPosition::new(0, 0).into(),
        size: wry::dpi::PhysicalSize::new(w.max(1) as u32, h.max(1) as u32).into(),
    }
}

fn system_dark() -> bool {
    use windows::Win32::System::Registry::*;
    unsafe {
        let mut v: u32 = 1;
        let mut n = 4u32;
        let key = w!("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize");
        let r = RegGetValueW(HKEY_CURRENT_USER, key, w!("AppsUseLightTheme"), RRF_RT_REG_DWORD, None, Some(&mut v as *mut u32 as *mut _), Some(&mut n));
        r.is_ok() && v == 0
    }
}

fn html() -> String {
    include_str!("../ui/index.html")
        .replace("/*CSS*/", include_str!("../ui/app.css"))
        .replace("/*JS*/", include_str!("../ui/app.js"))
}

fn ensure_webview() -> bool {
    let u = ui();
    if u.webview.borrow().is_some() {
        return true;
    }
    let panel = u.panel.get();
    let mut ctx_slot = u.web_context.borrow_mut();
    if ctx_slot.is_none() {
        *ctx_slot = Some(wry::WebContext::new(Some(util::local_data().join("WebView2"))));
    }
    let ctx = ctx_slot.as_mut().unwrap();
    let bg = if system_dark() { (32, 32, 34, 255) } else { (243, 243, 245, 255) };
    let mut r = RECT::default();
    unsafe {
        let _ = GetClientRect(panel, &mut r);
    }
    use wry::WebViewBuilderExtWindows;
    let result = wry::WebViewBuilder::new_with_web_context(ctx)
        .with_html(html())
        .with_background_color(bg)
        .with_bounds(bounds(r.right - r.left, r.bottom - r.top))
        .with_devtools(cfg!(debug_assertions) || util::env("CCBAR_DEVTOOLS").is_some())
        .with_hotkeys_zoom(false)
        .with_default_context_menus(false)
        .with_browser_accelerator_keys(false)
        // 面板很小，不需要 GPU 进程与多渲染进程：显著降低打开时的内存
        .with_additional_browser_args("--disable-gpu --disable-gpu-compositing --renderer-process-limit=1 --disable-background-networking --disable-component-update --disable-features=msSmartScreenProtection,msWebOOUI,msPdfOOUI,SpareRendererForSitePerProcess")
        .with_ipc_handler(|req| {
            ui().ipc.borrow_mut().push(req.body().clone());
            core::post(WM_APP_IPC);
        })
        .build_as_child(&Hwnd(panel.0 as isize));
    drop(ctx_slot);
    match result {
        Ok(wv) => {
            *u.webview.borrow_mut() = Some(wv);
            u.panel_ready.set(false);
            true
        }
        Err(e) => {
            util::log(format!("WebView2 创建失败：{e}"));
            balloon("cc-bar 无法打开面板", "需要 Microsoft Edge WebView2 运行时（Windows 10/11 通常已自带）");
            false
        }
    }
}

fn eval(js: &str) {
    if let Some(wv) = ui().webview.borrow().as_ref() {
        let _ = wv.evaluate_script(js);
    }
}

fn panel_metrics() -> (RECT, f32) {
    let u = ui();
    match u.anchor.get() {
        Anchor::Ball => {
            let r = window_rect(u.ball.get());
            monitor_at(POINT { x: (r.left + r.right) / 2, y: (r.top + r.bottom) / 2 })
        }
        Anchor::Point(x, y) => monitor_at(POINT { x, y }),
    }
}

fn max_height_css() -> f64 {
    let (work, scale) = panel_metrics();
    ((work.bottom - work.top) as f64 / scale as f64 - 24.0).max(320.0)
}

fn push_state() {
    let json = core().state_json(max_height_css());
    eval(&format!("ccbar.setState({json})"));
}

/// 按锚点（悬浮球 / 托盘位置）放置面板：优先在下方展开，下方放不下时改到上方
fn position_panel() {
    let u = ui();
    let (work, scale) = panel_metrics();
    let w = (PANEL_WIDTH * scale).round() as i32;
    let gap = (6.0 * scale) as i32;
    let edge = (8.0 * scale) as i32;
    let h = ((u.content_height.get() as f32 * scale).round() as i32).min(work.bottom - work.top - edge * 2).max((200.0 * scale) as i32);
    let (x, y) = match u.anchor.get() {
        Anchor::Ball => {
            let r = window_rect(u.ball.get());
            let m = (BALL_MARGIN * scale) as i32;
            let (top, bottom) = (r.top + m, r.bottom - m);
            let cx = (r.left + r.right) / 2;
            let below = work.bottom - (bottom + gap);
            let above = (top - gap) - work.top;
            let y = if h <= below || below >= above { (bottom + gap).min(work.bottom - h - edge) } else { (top - gap - h).max(work.top + edge) };
            (cx - w / 2, y)
        }
        Anchor::Point(px, py) => {
            let y = if py > (work.top + work.bottom) / 2 { work.bottom - h - edge } else { work.top + edge };
            (px - w / 2, y)
        }
    };
    let x = x.clamp(work.left + edge, (work.right - w - edge).max(work.left + edge));
    unsafe {
        let _ = SetWindowPos(u.panel.get(), Some(HWND_TOPMOST), x, y, w, h, SWP_NOACTIVATE);
    }
}

fn show_panel(anchor: Anchor) {
    let u = ui();
    u.anchor.set(anchor);
    unsafe {
        let _ = KillTimer(Some(u.main.get()), TIMER_WEBVIEW_IDLE);
    }
    if !ensure_webview() {
        return;
    }
    position_panel();
    if u.panel_ready.get() {
        reveal_panel();
    } else {
        u.pending_show.set(true);
    }
}

fn reveal_panel() {
    let u = ui();
    u.pending_show.set(false);
    u.panel_visible.set(true);
    push_state();
    if let Some(route) = u.pending_route.borrow_mut().take() {
        eval(&format!("ccbar.go({})", Value::String(route)));
    }
    eval("ccbar.onShow()");
    unsafe {
        let p = u.panel.get();
        let _ = ShowWindow(p, SW_SHOW);
        let _ = SetForegroundWindow(p);
    }
    set_mouse_hook(true);
    if let Some(wv) = u.webview.borrow().as_ref() {
        let _ = wv.focus();
    }
    // 打开时数据超过 1 分钟则刷新
    let stale = {
        let g = core().shared.lock().unwrap();
        g.states.values().filter_map(|s| s.last_refresh).fold(0.0, f64::max)
    };
    if util::now() - stale > 60.0 {
        core().refresh_all(false);
    }
}

/// 面板打开期间的低级鼠标钩子：点击面板与悬浮球以外的任何位置都关闭面板。
/// 只靠 WM_ACTIVATE 不够——面板没能成为前台窗口时（前台锁）就收不到失去焦点的消息。
unsafe extern "system" fn mouse_hook(code: i32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    if code >= 0 && matches!(wp.0 as u32, WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MBUTTONDOWN) {
        let info = &*(lp.0 as *const MSLLHOOKSTRUCT);
        let u = ui();
        let inside = |h: HWND| {
            let r = window_rect(h);
            info.pt.x >= r.left && info.pt.x < r.right && info.pt.y >= r.top && info.pt.y < r.bottom
        };
        if u.panel_visible.get() && !inside(u.panel.get()) && !inside(u.ball.get()) {
            let _ = PostMessageW(Some(u.main.get()), WM_APP_HIDE, WPARAM(0), LPARAM(0));
        }
    }
    CallNextHookEx(None, code, wp, lp)
}

fn set_mouse_hook(on: bool) {
    let u = ui();
    unsafe {
        let old = u.mouse_hook.replace(HHOOK::default());
        if !old.is_invalid() {
            let _ = UnhookWindowsHookEx(old);
        }
        if on {
            let hinst: Option<HINSTANCE> = GetModuleHandleW(None).ok().map(|m| m.into());
            if let Ok(h) = SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_hook), hinst, 0) {
                u.mouse_hook.set(h);
            }
        }
    }
}

fn hide_panel() {
    let u = ui();
    if !u.panel_visible.get() {
        return;
    }
    set_mouse_hook(false);
    u.panel_visible.set(false);
    util::log("面板已关闭");
    u.last_hidden.set(Some(Instant::now()));
    unsafe {
        let _ = ShowWindow(u.panel.get(), SW_HIDE);
        // 2 分钟内没再打开就释放 WebView2，降低常驻内存
        SetTimer(Some(u.main.get()), TIMER_WEBVIEW_IDLE, 120_000, None);
    }
    eval("ccbar.onHide()");
}

fn toggle_panel(anchor: Anchor) {
    let u = ui();
    if u.panel_visible.get() {
        hide_panel();
        return;
    }
    // 点击悬浮球 / 托盘时面板会先因失去焦点而关闭，此时不要立刻重新打开
    if u.last_hidden.get().map(|t| t.elapsed() < Duration::from_millis(250)).unwrap_or(false) {
        return;
    }
    show_panel(anchor);
}

// MARK: - 面板消息（JS → Rust）

fn process_ipc() {
    let messages: Vec<String> = std::mem::take(&mut *ui().ipc.borrow_mut());
    for raw in messages {
        let Ok(msg) = serde_json::from_str::<Value>(&raw) else { continue };
        handle_ipc(&msg);
    }
}

fn handle_ipc(msg: &Value) {
    let u = ui();
    let c = core();
    let s = |k: &str| msg.get(k).and_then(|v| v.as_str()).map(String::from);
    match msg.get("cmd").and_then(|v| v.as_str()).unwrap_or("") {
        "ready" => {
            u.panel_ready.set(true);
            push_state();
            if u.pending_show.get() {
                reveal_panel();
            }
        }
        "resize" => {
            if let Some(h) = msg.get("height").and_then(|v| v.as_f64()) {
                if (h - u.content_height.get()).abs() >= 1.0 {
                    u.content_height.set(h);
                    position_panel();
                }
            }
        }
        "close" => hide_panel(),
        "refresh" => c.refresh_all(true),
        "switch" => {
            if let Some(id) = s("accountId") {
                c.switch_to(id, s("workspaceId"));
            }
        }
        "remove" => {
            if let Some(id) = s("accountId") {
                c.remove(&id);
            }
        }
        "rename" => {
            if let Some(id) = s("accountId") {
                c.rename(&id, &s("label").unwrap_or_default());
            }
        }
        "addTerminal" => {
            if let Some(p) = s("provider").and_then(|p| crate::model::ProviderId::parse(&p)) {
                c.start_terminal_login(p, s("reloginId"));
            }
        }
        "cancelLogin" => c.cancel_login(),
        "relogin" => {
            if let Some(id) = s("accountId") {
                c.relogin(id);
            }
        }
        "googleLogin" => c.google_login(s("reloginId")),
        "importAntigravity" => c.import_antigravity(),
        "setSetting" => {
            if let (Some(key), Some(value)) = (s("key"), msg.get("value")) {
                c.set_setting(&key, value);
                if key == "ballVisible" || key == "ballTopmost" {
                    apply_ball_settings();
                }
                if key == "provider" {
                    render_ball();
                    tray_update();
                }
            }
        }
        "resetCost" => c.reset_cost(),
        "openDataDir" => open_path(&util::app_data().display().to_string()),
        "openUrl" => {
            if let Some(url) = s("url").filter(|u| u.starts_with("https://")) {
                open_path(&url);
            }
        }
        "quit" => quit(),
        _ => {}
    }
}
