//! 绘制悬浮球与托盘图标（与 App 图标同一设计：深色底 + 三条品牌色进度条，条长即实时用量）

use tiny_skia::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::UI::WindowsAndMessaging::*;

/// 一条进度条：品牌色 + 已用比例（None 表示暂无数据，只画底槽）
#[derive(Clone, Copy, PartialEq)]
pub struct Bar {
    pub color: [u8; 3],
    pub fraction: Option<f64>,
}

pub const CLAUDE: [u8; 3] = [217, 120, 87];
pub const CODEX: [u8; 3] = [18, 163, 128];
pub const ANTIGRAVITY: [u8; 3] = [69, 133, 245];

fn rounded_rect(x: f32, y: f32, w: f32, h: f32, r: f32) -> Option<Path> {
    let r = r.min(w / 2.0).min(h / 2.0);
    let k = 0.552_284_8 * r;
    let mut pb = PathBuilder::new();
    pb.move_to(x + r, y);
    pb.line_to(x + w - r, y);
    pb.cubic_to(x + w - r + k, y, x + w, y + r - k, x + w, y + r);
    pb.line_to(x + w, y + h - r);
    pb.cubic_to(x + w, y + h - r + k, x + w - r + k, y + h, x + w - r, y + h);
    pb.line_to(x + r, y + h);
    pb.cubic_to(x + r - k, y + h, x, y + h - r + k, x, y + h - r);
    pb.line_to(x, y + r);
    pb.cubic_to(x, y + r - k, x + r - k, y, x + r, y);
    pb.close();
    pb.finish()
}

fn solid(r: u8, g: u8, b: u8, a: u8) -> Paint<'static> {
    let mut p = Paint::default();
    p.set_color_rgba8(r, g, b, a);
    p.anti_alias = true;
    p
}

fn mix(c: [u8; 3], toward: [u8; 3], t: f32) -> [u8; 3] {
    [0, 1, 2].map(|i| (c[i] as f32 + (toward[i] as f32 - c[i] as f32) * t).round() as u8)
}

/// 用量越高颜色越警示（≥90% 偏红）
fn bar_color(c: [u8; 3], fraction: f64) -> [u8; 3] {
    if fraction >= 0.9 { mix(c, [235, 72, 72], 0.75) } else { c }
}

/// 在 (cx, cy) 为中心、宽 w 的区域内画三条进度条
fn draw_bars(pm: &mut Pixmap, bars: &[Bar], cx: f32, cy: f32, w: f32, h: f32, gap: f32) {
    let n = bars.len().max(1) as f32;
    let total = h * n + gap * (n - 1.0);
    let mut y = cy - total / 2.0;
    let x0 = cx - w / 2.0;
    for bar in bars {
        if let Some(track) = rounded_rect(x0, y, w, h, h / 2.0) {
            pm.fill_path(&track, &solid(255, 255, 255, 34), FillRule::Winding, Transform::identity(), None);
        }
        if let Some(f) = bar.fraction {
            let f = f.clamp(0.0, 1.0) as f32;
            let fw = (w * f).max(if f > 0.0 { h } else { 0.0 });
            if fw > 0.0 {
                let c = bar_color(bar.color, f as f64);
                let start = mix(c, [255, 255, 255], 0.0);
                let mut paint = Paint::default();
                paint.anti_alias = true;
                paint.shader = LinearGradient::new(
                    Point::from_xy(x0, y),
                    Point::from_xy(x0 + fw.max(1.0), y),
                    vec![
                        GradientStop::new(0.0, Color::from_rgba8(start[0], start[1], start[2], 205)),
                        GradientStop::new(1.0, Color::from_rgba8(c[0], c[1], c[2], 255)),
                    ],
                    SpreadMode::Pad,
                    Transform::identity(),
                )
                .unwrap_or(Shader::SolidColor(Color::from_rgba8(c[0], c[1], c[2], 255)));
                if let Some(fill) = rounded_rect(x0, y, fw, h, h / 2.0) {
                    pm.fill_path(&fill, &paint, FillRule::Winding, Transform::identity(), None);
                }
            }
        }
        y += h + gap;
    }
}

/// 悬浮球：size 为窗口边长（含阴影边距）
pub fn ball(size: u32, scale: f32, bars: &[Bar], hover: bool) -> Option<Pixmap> {
    let mut pm = Pixmap::new(size, size)?;
    let s = size as f32;
    let margin = 8.0 * scale;
    let d = s - margin * 2.0;
    let (cx, cy, r) = (s / 2.0, s / 2.0 - 1.0 * scale, d / 2.0);

    // 柔和阴影
    let mut shadow = Paint::default();
    shadow.anti_alias = true;
    shadow.shader = RadialGradient::new(
        Point::from_xy(cx, cy + 2.0 * scale),
        r * 0.7,
        Point::from_xy(cx, cy + 2.0 * scale),
        r + margin - 0.5,
        vec![GradientStop::new(0.0, Color::from_rgba8(0, 0, 0, 105)), GradientStop::new(1.0, Color::from_rgba8(0, 0, 0, 0))],
        SpreadMode::Pad,
        Transform::identity(),
    )?;
    if let Some(p) = PathBuilder::from_circle(cx, cy + 2.0 * scale, r + margin - 0.5) {
        pm.fill_path(&p, &shadow, FillRule::Winding, Transform::identity(), None);
    }

    // 球体：与 App 图标相同的深色渐变
    let circle = PathBuilder::from_circle(cx, cy, r)?;
    let mut body = Paint::default();
    body.anti_alias = true;
    let (top, bottom) = if hover { ([44, 47, 64], [18, 20, 28]) } else { ([33, 36, 51], [13, 15, 23]) };
    body.shader = LinearGradient::new(
        Point::from_xy(cx, cy - r),
        Point::from_xy(cx, cy + r),
        vec![
            GradientStop::new(0.0, Color::from_rgba8(top[0], top[1], top[2], 255)),
            GradientStop::new(1.0, Color::from_rgba8(bottom[0], bottom[1], bottom[2], 255)),
        ],
        SpreadMode::Pad,
        Transform::identity(),
    )?;
    pm.fill_path(&circle, &body, FillRule::Winding, Transform::identity(), None);
    let mut stroke = Stroke::default();
    stroke.width = 1.0 * scale;
    pm.stroke_path(&circle, &solid(255, 255, 255, if hover { 70 } else { 30 }), &stroke, Transform::identity(), None);

    draw_bars(&mut pm, bars, cx, cy, d * 0.56, d * 0.095, d * 0.08);
    Some(pm)
}

/// 托盘图标（圆角方块）
pub fn tray(size: u32, bars: &[Bar]) -> Option<Pixmap> {
    let mut pm = Pixmap::new(size, size)?;
    let s = size as f32;
    let bg = rounded_rect(0.5, 0.5, s - 1.0, s - 1.0, s * 0.22)?;
    let mut body = Paint::default();
    body.anti_alias = true;
    body.shader = LinearGradient::new(
        Point::from_xy(0.0, 0.0),
        Point::from_xy(0.0, s),
        vec![GradientStop::new(0.0, Color::from_rgba8(36, 39, 56, 255)), GradientStop::new(1.0, Color::from_rgba8(14, 16, 24, 255))],
        SpreadMode::Pad,
        Transform::identity(),
    )?;
    pm.fill_path(&bg, &body, FillRule::Winding, Transform::identity(), None);
    let h = (s * 0.14).max(2.0);
    draw_bars(&mut pm, bars, s / 2.0, s / 2.0, s * 0.68, h, (s * 0.1).max(1.5));
    Some(pm)
}

/// tiny-skia 像素（RGBA 预乘）→ 32 位自顶向下 DIB（BGRA 预乘）
pub unsafe fn dib(pm: &Pixmap) -> Option<(HBITMAP, HDC)> {
    let (w, h) = (pm.width() as i32, pm.height() as i32);
    let screen = GetDC(None);
    let mem = CreateCompatibleDC(Some(screen));
    ReleaseDC(None, screen);
    let bmi = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: w,
            biHeight: -h,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
    let bmp = CreateDIBSection(Some(mem), &bmi, DIB_RGB_COLORS, &mut bits, None, 0).ok()?;
    let src = pm.data();
    let dst = std::slice::from_raw_parts_mut(bits as *mut u8, src.len());
    for (d, s) in dst.chunks_exact_mut(4).zip(src.chunks_exact(4)) {
        d[0] = s[2];
        d[1] = s[1];
        d[2] = s[0];
        d[3] = s[3];
    }
    Some((bmp, mem))
}

/// 用像素生成图标句柄（调用方负责 DestroyIcon）
pub fn hicon(pm: &Pixmap) -> Option<HICON> {
    unsafe {
        let (color, dc) = dib(pm)?;
        let _ = DeleteDC(dc);
        let mask = CreateBitmap(pm.width() as i32, pm.height() as i32, 1, 1, None);
        let info = ICONINFO { fIcon: true.into(), xHotspot: 0, yHotspot: 0, hbmMask: mask, hbmColor: color };
        let icon = CreateIconIndirect(&info).ok();
        let _ = DeleteObject(color.into());
        let _ = DeleteObject(mask.into());
        icon
    }
}
