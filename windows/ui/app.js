"use strict";
// cc-bar 面板：状态由 Rust 推送（ccbar.setState），操作通过 window.ipc.postMessage 回传

const ACCENT = { claude: "#d97857", codex: "#12a380", antigravity: "#4585f5" };
const ICONS = {
  logo: '<svg viewBox="0 0 20 20"><rect x="1" y="1" width="18" height="18" rx="4.5" fill="#1d1f2b"/><rect x="4.5" y="5.4" width="11" height="2" rx="1" fill="#ffffff22"/><rect x="4.5" y="5.4" width="8.5" height="2" rx="1" fill="#d97857"/><rect x="4.5" y="9" width="11" height="2" rx="1" fill="#ffffff22"/><rect x="4.5" y="9" width="5.8" height="2" rx="1" fill="#12a380"/><rect x="4.5" y="12.6" width="11" height="2" rx="1" fill="#ffffff22"/><rect x="4.5" y="12.6" width="3.8" height="2" rx="1" fill="#4585f5"/></svg>',
  refresh: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><path d="M13.5 8a5.5 5.5 0 1 1-1.6-3.9"/><path d="M13.6 2.6v3.2h-3.2"/></svg>',
  gear: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><circle cx="8" cy="8" r="2.2"/><path d="M8 1.5v1.6M8 12.9v1.6M14.5 8h-1.6M3.1 8H1.5M12.6 3.4l-1.1 1.1M4.5 11.5l-1.1 1.1M12.6 12.6l-1.1-1.1M4.5 4.5 3.4 3.4"/></svg>',
  back: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M10 3 5 8l5 5"/></svg>',
  down: '<svg viewBox="0 0 10 10" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="m2.5 3.8 2.5 2.5 2.5-2.5"/></svg>',
  right: '<svg width="9" height="9" viewBox="0 0 10 10" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><path d="m3.5 2 3 3-3 3"/></svg>',
  reset: '<svg width="10" height="10" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><path d="M2.6 8a5.4 5.4 0 1 0 1.6-3.8"/><path d="M2.4 2.6v3.2h3.2"/></svg>',
  info: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><circle cx="8" cy="8" r="6.2"/><path d="M8 7.2v4M8 4.8v.2" stroke-linecap="round"/></svg>',
  warn: '<svg viewBox="0 0 16 16"><path d="M8 1.8 15 14H1z" fill="#f08c00"/><path d="M8 6v3.6M8 11.4v.3" stroke="#fff" stroke-width="1.5" stroke-linecap="round"/></svg>',
  person: '<svg viewBox="0 0 16 16" fill="none" stroke="#f08c00" stroke-width="1.5"><circle cx="7" cy="5.5" r="2.6"/><path d="M2 14c.6-2.8 2.6-4.2 5-4.2"/><path d="M12.5 9v3M12.5 14.2v.1" stroke-linecap="round"/></svg>',
  swap: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M3 5.5h10l-2.5-2.5M13 10.5H3l2.5 2.5"/></svg>',
  terminal: '<svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><rect x="1.5" y="2.5" width="13" height="11" rx="2"/><path d="m4.5 6 2 2-2 2M8.5 10.5h3"/></svg>',
  google: '<svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"><circle cx="8" cy="5.6" r="2.6"/><path d="M3 14c.5-2.7 2.6-4.3 5-4.3s4.5 1.6 5 4.3"/></svg>',
  relogin: '<svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><path d="M13.4 6A5.6 5.6 0 0 0 3 5M2.6 10A5.6 5.6 0 0 0 13 11"/><path d="M3 2v3h3M13 14v-3h-3"/></svg>',
  pencil: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"><path d="M10.8 2.7 13.3 5.2 5.6 12.9 2.6 13.4 3.1 10.4z"/></svg>',
  trash: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"><path d="M2.5 4.2h11M6.2 4V2.6h3.6V4M4 4.2l.7 9.3h6.6l.7-9.3"/></svg>',
  check: '<svg width="12" height="12" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="m2.5 6.2 2.3 2.3 4.7-5"/></svg>',
  claude: '<svg viewBox="0 0 16 16" fill="currentColor"><path d="M8 1.2 9 6.1l4.5-2.4-3.2 4.3 4.5 1.3-4.6.8 2.3 4.4-4-2.9L8 14.8l-.5-5.2-4 2.9 2.3-4.4L1.2 7.3l4.5-1.3L2.5 3.7 7 6.1z"/></svg>',
  codex: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M5.5 4 1.8 8l3.7 4M10.5 4l3.7 4-3.7 4M9 2.5l-2 11"/></svg>',
  antigravity: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3"><ellipse cx="8" cy="8" rx="6.6" ry="2.6"/><ellipse cx="8" cy="8" rx="6.6" ry="2.6" transform="rotate(60 8 8)"/><ellipse cx="8" cy="8" rx="6.6" ry="2.6" transform="rotate(120 8 8)"/><circle cx="8" cy="8" r="1.2" fill="currentColor"/></svg>',
};

let S = null;
const ui = { route: "main", selected: null, expanded: {}, menu: null, editing: null, draft: "", confirm: null, lastHeight: 0, up: false };

function send(cmd, extra) { window.ipc.postMessage(JSON.stringify(Object.assign({ cmd }, extra || {}))); }
function esc(s) { return String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c])); }
function $(id) { return document.getElementById(id); }

// MARK: 格式化（与 macOS 版一致）
const F = {
  percent(v) { return v > 0 && v < 1 ? "<1%" : Math.round(v) + "%"; },
  countdown(t) {
    const s = Math.floor(t - Date.now() / 1000);
    if (s <= 0) return "即将重置";
    const d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600), m = Math.floor((s % 3600) / 60);
    if (d > 0) return h > 0 ? `${d}天${h}小时后重置` : `${d}天后重置`;
    if (h > 0) return m > 0 ? `${h}小时${m}分后重置` : `${h}小时后重置`;
    if (m > 0) return `${m}分钟后重置`;
    return "1分钟内重置";
  },
  short(t) {
    const s = Math.floor(t - Date.now() / 1000);
    if (s <= 0) return "0m";
    const d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600), m = Math.floor((s % 3600) / 60);
    if (d > 0) return `${d}d${h}h`;
    if (h > 0) return `${h}h${m}m`;
    return `${Math.max(m, 1)}m`;
  },
  clock(t) {
    const d = new Date(t * 1000), now = new Date();
    const time = String(d.getHours()).padStart(2, "0") + ":" + String(d.getMinutes()).padStart(2, "0");
    const day0 = (x) => new Date(x.getFullYear(), x.getMonth(), x.getDate()).getTime();
    const diff = Math.round((day0(d) - day0(now)) / 86400000);
    if (diff === 0) return "今天 " + time;
    if (diff === 1) return "明天 " + time;
    if (diff > 1 && diff < 7) return ["周日", "周一", "周二", "周三", "周四", "周五", "周六"][d.getDay()] + " " + time;
    return `${d.getMonth() + 1}月${d.getDate()}日 ${time}`;
  },
  trim(v) {
    let s = v >= 100 ? v.toFixed(0) : v >= 10 ? v.toFixed(1) : v.toFixed(2);
    if (s.includes(".")) s = s.replace(/0+$/, "").replace(/\.$/, "");
    return s;
  },
  tokens(n) {
    const a = Math.abs(n);
    if (a >= 1e9) return F.trim(n / 1e9) + "B";
    if (a >= 1e6) return F.trim(n / 1e6) + "M";
    if (a >= 1e3) return F.trim(n / 1e3) + "K";
    return String(n);
  },
  usd(v) {
    if (v === 0) return "$0";
    if (v < 0.01) return "<$0.01";
    if (v < 100) return "$" + v.toFixed(2);
    if (v < 10000) return "$" + v.toFixed(0);
    return "$" + F.trim(v / 1000) + "K";
  },
  relative(t) {
    const s = Math.floor(Date.now() / 1000 - t);
    if (s < 60) return "刚刚";
    if (s < 3600) return `${Math.floor(s / 60)} 分钟前`;
    if (s < 86400) return `${Math.floor(s / 3600)} 小时前`;
    return `${Math.floor(s / 86400)} 天前`;
  },
};

function severity(used, accent) { return used >= 90 ? "var(--red)" : used >= 75 ? "var(--orange)" : accent; }
function tint(hex, a) { const n = parseInt(hex.slice(1), 16); return `rgba(${n >> 16},${(n >> 8) & 255},${n & 255},${a})`; }
function primaryWindows(snap) { return (snap && snap.sections || []).filter((s) => !s.collapsed).flatMap((s) => s.windows); }
function sessionWindow(snap) { const w = primaryWindows(snap); return w.find((x) => (x.windowSeconds == null ? Infinity : x.windowSeconds) <= 6 * 3600) || w[0]; }
function weeklyWindow(snap) { return primaryWindows(snap).find((x) => (x.windowSeconds || 0) >= 6 * 86400); }
function maxUsed(snap) { return Math.max(0, ...primaryWindows(snap).map((w) => w.usedPercent)); }
function planOf(u) { return (u.snapshot && u.snapshot.plan) || (u.workspace && u.workspace.plan) || u.account.plan; }
function wsTitle(w) { return w ? (w.personal ? "个人" : (w.name || "工作区")) : null; }
function prov(id) { return S.providers.find((p) => p.id === id); }
function enabled() { return S.providers.filter((p) => p.enabled); }
function activeOf(p) { return p.accounts.find((a) => a.isActive); }
function othersOf(p) { return p.accounts.filter((a) => !a.isActive); }

function avatar(name, color, sm) {
  const ch = (name || "?").trim().charAt(0).toUpperCase();
  return `<div class="avatar${sm ? " sm" : ""}" style="background:linear-gradient(160deg, ${tint(color, 0.85)}, ${color})">${esc(ch)}</div>`;
}
function badge(plan, color) { return plan ? `<span class="badge" style="color:${color};background:${tint(color, 0.14)}">${esc(plan)}</span>` : ""; }
function pill(label, color, attrs, filled) {
  const style = filled ? `background:${color};color:#fff` : `background:${tint(color.startsWith("#") ? color : "#888888", 0.14)};color:${color}`;
  return `<button class="pill-btn" style="${style}" ${attrs || ""}>${label}</button>`;
}
function toggle(on, attrs) { return `<label class="switch"><input type="checkbox" ${on ? "checked" : ""} ${attrs}><span></span></label>`; }

// MARK: 主页
function renderMain() {
  const list = enabled();
  if (!ui.selected || !list.find((p) => p.id === ui.selected)) {
    const saved = S.settings.selected && list.find((p) => p.id === S.settings.selected);
    // 没有记住的选择时，优先显示已登录的 AI
    ui.selected = saved ? saved.id : (list.find((p) => activeOf(p)) || list[0] || S.providers[0]).id;
  }
  const p = prov(ui.selected);
  const accent = ACCENT[p.id];
  const refreshing = S.providers.some((x) => x.refreshing);
  const tabs = list.map((x) => {
    const a = activeOf(x), used = a && a.snapshot ? maxUsed(a.snapshot) : null;
    const on = x.id === ui.selected, c = ACCENT[x.id];
    const style = on ? `background:${tint(c, 0.16)};border-color:${tint(c, 0.4)}` : "";
    return `<button class="tab${on ? " on" : ""}" style="${style}" data-tab="${x.id}"><span style="color:${c};display:flex">${ICONS[x.id]}</span>${esc(x.shortName)}${used != null ? `<span class="pct num" style="color:${severity(used, "var(--text2)")}">${F.percent(used)}</span>` : ""}</button>`;
  }).join("");
  const last = Math.max(0, ...S.providers.map((x) => x.lastRefresh || 0));
  return `
    <div class="header">
      <span class="logo">${ICONS.logo}</span><span class="title">cc-bar</span><span class="spacer"></span>
      <button class="icon-btn${refreshing ? " spin" : ""}" title="立即刷新" data-act="refresh">${ICONS.refresh}</button>
      <button class="icon-btn" title="设置" data-go="settings">${ICONS.gear}</button>
    </div>
    <div class="tabs">${tabs}</div>
    <div class="divider"></div>
    <div class="scroll" id="scroll"><div class="stack">${renderProvider(p, accent)}</div></div>
    <div class="footer"><span>${last ? "更新于 " + F.relative(last) : "正在加载…"}</span><span class="spacer"></span><button class="link" data-act="quit">退出</button></div>`;
}

function renderProvider(p, accent) {
  const out = [];
  const active = activeOf(p);
  if (active) out.push(activeCard(p, active, accent));
  else if (!p.loaded) out.push(`<div class="card"><div class="waiting" style="justify-content:center;min-height:70px"><div class="spinner"></div>正在读取 ${esc(p.displayName)} 额度…</div></div>`);
  else out.push(notLoggedIn(p, accent));
  if (active) {
    const target = quotaTarget(active, othersOf(p));
    if (target) out.push(quotaHint(p, target, accent));
  }
  const others = othersOf(p);
  if (others.length) out.push(othersCard(p, others, accent));
  if (S.settings.showCost) {
    if (p.id === "antigravity") out.push(`<div class="muted center">Antigravity 不在本地记录 token 用量，暂无法估算成本</div>`);
    else out.push(costCard(p, accent));
  }
  return out.join("");
}

function activeCard(p, u, accent) {
  const sub = [u.account.label ? (u.account.email || "当前账号") : "当前账号", wsTitle(u.workspace)].filter(Boolean).join(" · ");
  let body = "";
  if (u.needsRelogin) body += reloginBanner(u, !!u.snapshot);
  else if (u.error) body += `<div class="banner warn">${ICONS.warn}<div><div>${esc(u.error)}</div>${u.snapshot ? '<div class="s">下方为上次成功获取的数据</div>' : ""}</div></div>`;
  if (u.snapshot) {
    const snap = u.snapshot;
    for (const sec of snap.sections.filter((s) => !s.collapsed)) {
      body += sec.title ? `<div class="sect-label">${esc(sec.title)}</div>` : `<div style="height:12px"></div>`;
      body += `<div class="windows">${sec.windows.map((w) => usageBar(w, accent)).join("")}</div>`;
    }
    for (const sec of snap.sections.filter((s) => s.collapsed)) body += collapsedSection(sec, accent);
    for (const n of snap.notes || []) body += `<div class="note-line">${ICONS.info}<span>${esc(n)}</span></div>`;
    if (!primaryWindows(snap).length) body += `<div class="note-line">该账号暂无额度信息</div>`;
  } else if (!u.error) body += `<div class="waiting" style="margin-top:12px"><div class="spinner"></div>加载中…</div>`;
  return `<div class="card">
    <div class="acct">${avatar(u.displayName, accent)}
      <div class="meta"><div class="name"><span class="ellipsis">${esc(u.displayName)}</span>${badge(planOf(u), accent)}</div>
      <div class="sub"><span class="dot"></span><span class="ellipsis">${esc(sub)}</span></div></div>
      <button class="pill-btn" style="background:${tint(accent, 0.13)};color:${accent}" data-menu="${p.id}">切换 ${ICONS.down}</button>
    </div>${body}</div>`;
}

function usageBar(w, accent) {
  const used = w.usedPercent, color = severity(used, accent);
  let pace = "";
  if (w.resetsAt && w.windowSeconds) {
    const remaining = w.resetsAt - Date.now() / 1000;
    if (remaining > 0 && remaining <= w.windowSeconds) pace = `<span class="pace" style="left:calc(${((w.windowSeconds - remaining) / w.windowSeconds * 100).toFixed(2)}% - 1px)"></span>`;
  }
  const bottom = w.resetsAt ? `<div class="bottom"><span>${ICONS.reset} ${F.countdown(w.resetsAt)}</span><span class="r num">${F.clock(w.resetsAt)}</span></div>` : "";
  return `<div class="ubar"><div class="top"><span class="wt">${esc(w.title)}</span><span class="pct num" style="color:${color}">${F.percent(used)}<small>已用</small></span></div>
    <div class="track"><span class="fill" style="width:${Math.max(used > 0 ? 1.5 : 0, used)}%;background:linear-gradient(90deg, ${tint(accent.startsWith("#") ? accent : "#888888", 0.75)}, ${color})"></span>${pace}</div>
    ${bottom}${w.note ? `<div class="note num">${esc(w.note)}</div>` : ""}</div>`;
}

function collapsedSection(sec, accent) {
  const open = !!ui.expanded[sec.id];
  const rows = open ? sec.windows.map((w) => `<div class="mini-row"><span class="t ellipsis">${esc(w.title)}</span>
      <span class="mini-track"><i style="width:${w.usedPercent}%;background:${severity(w.usedPercent, accent)}"></i></span>
      <span class="p num">${F.percent(w.usedPercent)}</span><span class="c num">${w.resetsAt ? F.short(w.resetsAt) : "–"}</span></div>`).join("") : "";
  return `<div class="collapsed-head${open ? " open" : ""}" data-expand="${esc(sec.id)}">${esc(sec.title || "详情")} <span class="muted">${sec.windows.length}</span><span class="chev">${ICONS.right}</span></div>${rows}`;
}

function reloginBanner(u, stale) {
  return `<div class="banner warn">${ICONS.person}<div style="flex:1"><div class="b">登录已失效</div><div class="s">${stale ? "可能在 CLI 中 logout 过；下方为上次的数据" : "可能在 CLI 中 logout 过"}</div></div>
    ${pill("重新登录", "var(--orange)", `data-relogin="${esc(u.account.id)}"`, true)}</div>`;
}

function notLoggedIn(p, accent) {
  const hasOthers = othersOf(p).length > 0;
  const title = p.liveError ? "无法识别当前登录的账号" : hasOthers ? "CLI 当前未登录" : `未检测到 ${p.displayName} 登录`;
  const sub = p.liveError ? p.liveError : hasOthers ? "可直接切换到下方已保存的账号" : "登录后 cc-bar 会自动识别并保存账号";
  return `<div class="card center"><div style="color:${accent};display:flex;justify-content:center;margin-bottom:6px"><span style="width:22px;height:22px;display:flex">${ICONS[p.id]}</span></div>
    <div style="font-weight:600">${esc(title)}</div><div class="muted" style="margin:4px 0 10px">${esc(sub)}</div>
    ${pill("添加账号", accent, `data-go="add:${p.id}"`, true)}</div>`;
}

function level(u) {
  if (!u.snapshot) return null;
  const v = [sessionWindow(u.snapshot), weeklyWindow(u.snapshot)].filter(Boolean).map((w) => w.usedPercent);
  return v.length ? Math.max(...v) : null;
}
function quotaTarget(active, others) {
  const cur = level(active);
  if (cur == null || cur < 100) return null;
  let best = null;
  for (const u of others) {
    if (u.needsRelogin || (u.workspace && !u.workspace.switchable)) continue;
    const l = level(u);
    if (l != null && l < 90 && (!best || l < best.l)) best = { u, l };
  }
  return best && best.u;
}
function quotaHint(p, t, accent) {
  const name = t.displayName + (t.workspace ? `（${planOf(t) || wsTitle(t.workspace)}）` : "");
  const busy = S.switching === t.id;
  return `<div class="banner" style="background:${tint(accent, 0.1)};margin-top:0">${ICONS.swap}<div style="flex:1"><div class="b">当前额度已用完</div>
    <div class="s">${esc(name)} 还有余量（已用 ${F.percent(level(t))}），切换后新开的会话生效</div></div>
    ${busy ? '<div class="spinner"></div>' : pill("切换", accent, `data-switch="${esc(t.account.id)}" data-ws="${esc(t.workspace ? t.workspace.id : "")}"`, true)}</div>`;
}

function othersCard(p, list, accent) {
  const title = list.some((u) => u.workspace) ? "其它账号 / 工作区" : "其它账号";
  const rows = list.map((u) => {
    let detail = "";
    if (u.needsRelogin) detail = `<div class="err-line">登录已失效</div>`;
    else if (u.snapshot) {
      const s = sessionWindow(u.snapshot), w = weeklyWindow(u.snapshot);
      const meter = (label, x) => `<span class="meter">${label}<span class="mini-track"><i style="width:${x ? x.usedPercent : 0}%;background:${x ? severity(x.usedPercent, accent) : "transparent"}"></i></span><b class="num">${x ? F.percent(x.usedPercent) : "-"}</b></span>`;
      detail = `<div class="meters">${meter("5h", s)}${w ? meter("周", w) : ""}</div>`;
    } else if (u.error) detail = `<div class="err-line ellipsis">${esc(u.error)}</div>`;
    let action;
    if (S.switching === u.id) action = '<div class="spinner"></div>';
    else if (u.needsRelogin) action = pill("重新登录", "var(--orange)", `data-relogin="${esc(u.account.id)}"`);
    else action = pill("切换", accent, `data-switch="${esc(u.account.id)}" data-ws="${esc(u.workspace ? u.workspace.id : "")}" ${S.switching ? "disabled" : ""}`);
    return `<div class="other">${avatar(u.displayName, accent, true)}<div class="meta">
      <div class="nm"><span class="ellipsis">${esc(u.displayName)}</span>${badge(planOf(u), accent)}${u.workspace ? `<span class="ws ellipsis">${esc(wsTitle(u.workspace))}</span>` : ""}</div>${detail}</div>${action}</div>`;
  }).join("");
  return `<div class="card tight"><div class="section-title">${title}<span class="trail">${list.length} 个</span></div>${rows}</div>`;
}

function costCard(p, accent) {
  const c = p.cost;
  if (!c) return `<div class="card"><div class="section-title">成本估算</div><div class="waiting">${p.costLoading ? '<div class="spinner"></div>正在统计本地日志…' : "暂无数据"}</div></div>`;
  const stat = (label, x) => `<div><div class="l">${label}</div><div class="v num">${F.usd(x.cost)}</div><div class="s num">${F.tokens(x.tokens.total)} tokens</div></div>`;
  const peak = Math.max(...c.daily.map((d) => d.cost), 0);
  const bars = c.daily.map((d) => {
    const h = peak > 0 ? Math.max(3, (d.cost / peak) * 100) : 3;
    return `<div class="bar${d.cost > 0 ? "" : " zero"}" style="height:${h}%;background:${accent}" data-day="${d.day}" data-cost="${d.cost}" data-tokens="${d.tokens}"></div>`;
  }).join("");
  const first = c.firstDay ? (() => { const [y, m, d] = c.firstDay.split("-"); return `自 ${y}年${+m}月${+d}日`; })() : "";
  const t = c.last30.tokens;
  const models = c.topModels.slice(0, 4).map((m, i) => `<div class="model"><i style="background:${tint(accent, 1 - i * 0.22)}"></i><span class="n ellipsis">${esc(m.model)}</span><span class="t num">${F.tokens(m.tokens)}</span><span class="c num">${F.usd(m.cost)}</span></div>`).join("");
  const notes = [];
  if (c.last30.unpricedTokens > 0) notes.push(`有 ${F.tokens(c.last30.unpricedTokens)} tokens 的模型暂无定价，未计入金额`);
  for (const n of c.notes || []) notes.push(n);
  return `<div class="card">
    <div class="section-title" style="font-size:13px;color:var(--text)">成本估算<span class="trail" style="font-size:10.5px">按 API 价格折算 · 本机全部账号</span></div>
    <div class="stats">${stat("今天", c.today)}${stat("近 7 天", c.last7)}${stat("近 30 天", c.last30)}</div>
    <div class="chart-head"><span>近 30 天每日花费</span><span class="r num">峰值 ${F.usd(peak)}</span></div>
    <div class="chart" id="chart">${bars}</div>
    <div class="alltime"><span style="color:${accent};font-weight:700">Σ</span><b class="num">累计 ${F.usd(c.allTime.cost)}</b><span class="muted num">· ${F.tokens(c.allTime.tokens.total)} tokens</span><span class="r">${first}</span></div>
    <div class="breakdown num">30 天：输入 ${F.tokens(t.input)} · 输出 ${F.tokens(t.output)} · 缓存读 ${F.tokens(t.cacheRead)} · 缓存写 ${F.tokens(t.cacheWrite)}</div>
    <div class="models">${models}</div>
    ${notes.map((n) => `<div class="muted" style="margin-top:8px">${esc(n)}</div>`).join("")}</div>`;
}

// MARK: 账号菜单
function renderMenu() {
  if (!ui.menu) return "";
  const p = prov(ui.menu.provider), accent = ACCENT[p.id];
  const items = p.accounts.map((u) => {
    let t = u.displayName;
    const plan = planOf(u);
    if (plan) t += "  ·  " + plan;
    if (u.workspace && !u.workspace.personal) t += "  ·  " + wsTitle(u.workspace);
    const s = u.snapshot && sessionWindow(u.snapshot);
    if (s) t += "  ·  5h " + F.percent(s.usedPercent);
    return `<button data-menu-switch="${esc(u.account.id)}" data-ws="${esc(u.workspace ? u.workspace.id : "")}" data-active="${u.isActive ? 1 : 0}"><span class="check" style="color:${accent}">${u.isActive ? ICONS.check : ""}</span><span class="ellipsis">${esc(t)}</span></button>`;
  }).join("");
  return `<div class="menu" style="left:${ui.menu.x}px;top:${ui.menu.y}px" id="menu"><div class="h">切换账号</div>${items}<hr>
    <button data-go="add:${p.id}"><span class="check"></span>添加账号…</button><button data-go="manage:${p.id}"><span class="check"></span>管理账号…</button></div>`;
}

// MARK: 子页
function subhead(title) { return `<div class="subhead"><button class="icon-btn" data-act="back">${ICONS.back}</button><span class="t">${esc(title)}</span></div><div class="divider"></div>`; }

function renderSettings() {
  const st = S.settings;
  const prows = S.providers.map((p) => `<div class="row"><span style="color:${ACCENT[p.id]};width:14px;height:14px;display:flex">${ICONS[p.id]}</span><span class="lbl">${esc(p.displayName)}</span>${toggle(st.enabledProviders.includes(p.id), `data-provider="${p.id}" style="--accent:${ACCENT[p.id]}"`)}</div>`).join("");
  const seg = [1, 2, 5, 10, 15, 30].map((m) => `<button class="${st.refreshMinutes === m ? "on" : ""}" data-minutes="${m}">${m}</button>`).join("");
  const pricing = S.pricingUpdatedAt ? `内置价格表 + LiteLLM（${F.relative(S.pricingUpdatedAt)}更新）` : "内置价格表（LiteLLM 更新失败时使用）";
  return `${subhead("设置")}<div class="scroll" id="scroll"><div class="stack">
    <div class="card tight"><div class="section-title">显示的 AI</div>${prows}</div>
    <div class="card tight"><div class="section-title">悬浮球</div>
      <div class="row"><span class="lbl">显示悬浮球<span class="s">隐藏后可从右下角托盘图标打开面板</span></span>${toggle(st.ballVisible, 'data-setting="ballVisible"')}</div>
      <div class="row"><span class="lbl">置顶显示<span class="s">也可以在悬浮球上右键切换</span></span>${toggle(st.ballTopmost, 'data-setting="ballTopmost"')}</div></div>
    <div class="card tight">
      <div class="row"><span class="lbl">刷新间隔（分钟）</span><span class="seg">${seg}</span></div>
      <div class="row"><span class="lbl">额度提醒<span class="s">用量超过 80% / 95% 及重置时通知</span></span>${toggle(st.notifications, 'data-setting="notifications"')}</div>
      <div class="row"><span class="lbl">显示成本估算</span>${toggle(st.showCost, 'data-setting="showCost"')}</div>
      <div class="row"><span class="lbl">开机自动启动</span>${toggle(st.launchAtLogin, 'data-setting="launchAtLogin"')}</div></div>
    <div class="card tight"><div class="section-title">数据</div>
      <div class="muted">${esc(pricing)}</div>
      <div class="muted" style="margin-top:4px">Claude：${esc(S.paths.claude)} · Codex：${esc(S.paths.codex)}</div>
      <div style="display:flex;gap:8px;margin-top:10px">${pill("重新统计成本", "#888888", 'data-act="resetCost"')}${pill("打开数据文件夹", "#888888", 'data-act="openData"')}</div></div>
    <div class="muted center">cc-bar ${esc(S.version)} · <button class="link" data-url="${esc(S.repo)}">GitHub</button></div>
  </div></div>`;
}

function renderAdd(pid) {
  const p = prov(pid), accent = ACCENT[pid];
  const re = S.relogin && S.relogin.provider === pid ? S.relogin : null;
  let head;
  if (re) head = `<div class="card"><div class="acct"><span style="color:${accent};display:flex">${ICONS.relogin}</span><div class="meta"><div class="name">重新登录 ${esc(re.displayName)}</div><div class="sub">登录同一个账号后会自动更新原来的条目，备注名等保持不变</div></div></div></div>`;
  else {
    const step = (n, text, done) => `<div class="step"><span class="n" style="background:${done ? "rgba(48,164,108,.18)" : tint(accent, 0.15)};color:${done ? "var(--green)" : accent}">${done ? ICONS.check : n}</span>${esc(text)}</div>`;
    head = `<div class="card">${step(1, "不需要退出当前账号，它不会受影响", true)}${step(2, pid === "antigravity" ? "使用 Google 登录新账号" : "在弹出的终端里登录新账号")}${step(3, "cc-bar 自动识别并保存，之后可一键切换")}</div>`;
  }
  let body;
  if (pid === "antigravity") {
    body = `<div class="card"><div class="acct"><span style="color:${accent};display:flex">${ICONS.google}</span><div class="meta"><div class="name">使用 Google 账号登录</div><div class="sub">在浏览器中完成授权，新账号保存到 cc-bar，不影响 agy 当前登录</div></div></div>
      <div style="margin-top:10px">${S.oauthInProgress ? `<div class="waiting"><div class="spinner"></div>等待浏览器授权…<span class="spacer"></span>${pill("取消", "#888888", 'data-act="cancelLogin"')}</div>` : pill("打开浏览器登录", accent, `data-act="google"`, true)}</div></div>`;
    if (S.importCount > 0) body += `<div class="card"><div class="acct"><div class="meta"><div class="name">从 Antigravity Tools 导入</div><div class="sub">检测到 ${S.importCount} 个账号</div></div>${pill("导入", accent, 'data-act="import"')}</div></div>`;
  } else {
    const cmd = pid === "claude" ? "claude auth login" : "codex login";
    const waiting = S.waitingLogin === pid;
    body = `<div class="card"><div class="row" style="border:0"><span style="color:${accent};display:flex">${ICONS.terminal}</span><span class="cmd lbl">${cmd}</span><span class="tag">独立目录</span></div>
      <div style="margin-top:8px">${waiting ? `<div class="waiting"><div class="spinner"></div>等待登录完成…在浏览器中授权后会自动识别</div><div style="display:flex;gap:8px;margin-top:10px">${pill("取消等待", "#888888", 'data-act="cancelLogin"')}${pill("重新打开终端", accent, `data-terminal="${pid}"`)}</div>` : pill("打开终端登录", accent, `data-terminal="${pid}"`, true)}</div>
      <div class="hint">登录在临时目录中进行，CLI 当前的账号不会被退出或吊销；完成后临时文件会自动清除。</div></div>`;
  }
  return `${subhead(re ? `重新登录 ${p.displayName} 账号` : `添加 ${p.displayName} 账号`)}<div class="scroll" id="scroll"><div class="stack">${head}${body}
    <div class="muted">凭据使用 Windows DPAPI 加密保存在本机，不会上传到任何地方。</div></div></div>`;
}

function renderManage(pid) {
  const p = prov(pid), accent = ACCENT[pid];
  const seen = {};
  const list = [];
  for (const u of p.accounts) {
    if (seen[u.account.id]) { if (u.isActive) seen[u.account.id].isActive = true; continue; }
    seen[u.account.id] = Object.assign({}, u, { workspace: null });
    list.push(seen[u.account.id]);
  }
  const rows = list.map((u) => {
    const a = u.account;
    const added = new Date(a.addedAt * 1000);
    const sub = [a.label ? a.email : null, a.plan, `添加于 ${added.getMonth() + 1}月${added.getDate()}日`].filter(Boolean).join(" · ");
    let right;
    if (ui.editing === a.id) right = `<input class="input" id="rename" value="${esc(ui.draft)}" placeholder="备注名（留空则显示邮箱）" style="--accent:${accent}">${pill("保存", accent, `data-save="${esc(a.id)}"`)}`;
    else right = `<div class="meta"><div class="name"><span class="ellipsis">${esc(u.displayName)}</span>${u.isActive ? badge("当前", "#30a46c") : ""}</div><div class="sub ellipsis">${esc(sub)}</div></div>
      <button class="icon-btn" title="备注名" data-edit="${esc(a.id)}">${ICONS.pencil}</button>
      ${ui.confirm === a.id ? pill("确认删除", "#e5484d", `data-remove="${esc(a.id)}"`, true) : `<button class="icon-btn" title="${u.isActive ? "当前账号无法删除（CLI 仍在使用）" : "删除"}" data-confirm="${esc(a.id)}" ${u.isActive ? 'disabled style="opacity:.35"' : ""}>${ICONS.trash}</button>`}`;
    return `<div class="card tight"><div class="acct">${avatar(u.displayName, accent, true)}${right}</div></div>`;
  }).join("");
  return `${subhead(`管理 ${p.displayName} 账号`)}<div class="scroll" id="scroll"><div class="stack">${rows || '<div class="muted center">还没有保存的账号</div>'}
    <div>${pill("＋ 添加账号", accent, `data-go="add:${pid}"`)}</div></div></div>`;
}

// MARK: 渲染与布局
function render() {
  if (!S) return;
  const active = document.activeElement;
  if (active && active.id === "rename") return; // 正在输入时不打断
  const scroll = $("scroll");
  const top = scroll ? scroll.scrollTop : 0;
  const prevRoute = render.route;
  let html;
  const [route, arg] = ui.route.split(":");
  if (route === "settings") html = renderSettings();
  else if (route === "add") html = renderAdd(arg);
  else if (route === "manage") html = renderManage(arg);
  else html = renderMain();
  $("app").innerHTML = html + renderMenu();
  layout();
  const ns = $("scroll");
  if (ns && prevRoute === ui.route) ns.scrollTop = top;
  render.route = ui.route;
  const input = $("rename");
  if (input && ui.editing) { input.focus(); input.setSelectionRange(input.value.length, input.value.length); }
}

function layout() {
  const app = $("app"), scroll = $("scroll");
  if (!app || !scroll) return;
  const chrome = app.scrollHeight - scroll.scrollHeight;
  scroll.style.maxHeight = Math.max(160, (S.maxHeight || 700) - chrome) + "px";
  reportHeight();
}

function reportHeight() {
  const h = Math.ceil($("app").getBoundingClientRect().height);
  if (h && Math.abs(h - ui.lastHeight) >= 1) { ui.lastHeight = h; send("resize", { height: h }); }
}

function go(route) { ui.route = route; ui.menu = null; ui.editing = null; ui.confirm = null; render(); }

let toastTimer = 0;
const ccbar = {
  setState(s) { S = s; render(); },
  toast(msg) {
    const t = $("toast");
    t.textContent = msg;
    t.classList.add("show");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => t.classList.remove("show"), 4000);
  },
  onShow() {
    const app = $("app");
    app.classList.remove("enter");
    void app.offsetWidth;
    app.classList.add("enter");
  },
  onHide() { ui.menu = null; ui.confirm = null; if (ui.route.startsWith("manage") || ui.route === "settings") ui.route = "main"; render(); },
  go(route) {
    if (S && S.providers.some((p) => p.id === route)) { ui.selected = route; go("main"); return; }
    go(route);
  },
  loginDone() { if (ui.route.startsWith("add")) go("main"); },
};
window.ccbar = ccbar;

// MARK: 交互
document.addEventListener("click", (e) => {
  const el = e.target.closest("button, [data-expand], input[type=checkbox]");
  if (!el && ui.menu) { ui.menu = null; render(); return; }
  if (!el) return;
  const d = el.dataset;
  if (el.matches("input[type=checkbox]")) {
    if (d.provider) send("setSetting", { key: "provider", value: { id: d.provider, on: el.checked } });
    else if (d.setting) send("setSetting", { key: d.setting, value: el.checked });
    return;
  }
  if (d.tab) { ui.selected = d.tab; ui.menu = null; send("setSetting", { key: "selected", value: d.tab }); render(); return; }
  if (d.menu) {
    if (ui.menu) { ui.menu = null; render(); return; }
    const r = el.getBoundingClientRect();
    ui.menu = { provider: d.menu, x: Math.max(8, r.right - 250), y: r.bottom + 4 };
    render();
    const m = $("menu");
    if (m) {
      const mr = m.getBoundingClientRect();
      if (mr.bottom > window.innerHeight - 6) m.style.top = Math.max(6, r.top - mr.height - 4) + "px";
      m.style.left = Math.min(Math.max(6, r.right - mr.width), window.innerWidth - mr.width - 6) + "px";
    }
    return;
  }
  if (d.menuSwitch) { ui.menu = null; if (d.active !== "1") send("switch", { accountId: d.menuSwitch, workspaceId: d.ws || null }); render(); return; }
  if (d.switch) { send("switch", { accountId: d.switch, workspaceId: d.ws || null }); return; }
  if (d.relogin) { const a = findAccount(d.relogin); ui.route = "add:" + (a ? a.provider : ui.selected); render(); send("relogin", { accountId: d.relogin }); return; }
  if (d.expand) { ui.expanded[d.expand] = !ui.expanded[d.expand]; render(); return; }
  if (d.go) { go(d.go); return; }
  if (d.terminal) { send("addTerminal", { provider: d.terminal, reloginId: S.relogin ? S.relogin.id : null }); return; }
  if (d.minutes) { send("setSetting", { key: "refreshMinutes", value: +d.minutes }); return; }
  if (d.edit) { const a = findAccount(d.edit); ui.editing = d.edit; ui.draft = a && a.label || ""; ui.confirm = null; render(); return; }
  if (d.save) { const v = $("rename") ? $("rename").value : ""; send("rename", { accountId: d.save, label: v }); ui.editing = null; $("rename") && $("rename").blur(); render(); return; }
  if (d.confirm) { ui.confirm = d.confirm; render(); return; }
  if (d.remove) { send("remove", { accountId: d.remove }); ui.confirm = null; return; }
  if (d.url) { send("openUrl", { url: d.url }); return; }
  switch (d.act) {
    case "refresh": send("refresh"); break;
    case "quit": send("quit"); break;
    case "back": if (ui.route.startsWith("add")) send("cancelLogin"); go("main"); break;
    case "cancelLogin": send("cancelLogin"); break;
    case "google": send("googleLogin", { reloginId: S.relogin ? S.relogin.id : null }); break;
    case "import": send("importAntigravity"); break;
    case "resetCost": send("resetCost"); break;
    case "openData": send("openDataDir"); break;
  }
});

function findAccount(id) {
  for (const p of S.providers) for (const u of p.accounts) if (u.account.id === id) return u.account;
  return null;
}

document.addEventListener("input", (e) => { if (e.target.id === "rename") ui.draft = e.target.value; });
document.addEventListener("keydown", (e) => {
  if (e.key === "Enter" && e.target.id === "rename") { send("rename", { accountId: ui.editing, label: e.target.value }); ui.editing = null; e.target.blur(); render(); }
  if (e.key === "Escape") {
    if (ui.menu) { ui.menu = null; render(); }
    else if (ui.editing) { ui.editing = null; document.activeElement && document.activeElement.blur(); render(); }
    else if (ui.route !== "main") { if (ui.route.startsWith("add")) send("cancelLogin"); go("main"); }
    else send("close");
  }
});
document.addEventListener("focusout", (e) => { if (e.target.id === "rename") setTimeout(render, 0); });

// 30 天柱状图悬停提示
document.addEventListener("mousemove", (e) => {
  const tip = $("tip");
  const bar = e.target.closest && e.target.closest(".chart .bar");
  if (!bar) { tip.style.display = "none"; return; }
  const [y, m, d] = bar.dataset.day.split("-");
  tip.innerHTML = `<b>${+m}月${+d}日</b> · ${F.usd(+bar.dataset.cost)} · ${F.tokens(+bar.dataset.tokens)} tokens`;
  tip.style.display = "block";
  const w = tip.offsetWidth;
  tip.style.left = Math.min(Math.max(6, e.clientX - w / 2), window.innerWidth - w - 6) + "px";
  tip.style.top = (e.clientY - 34) + "px";
});

new ResizeObserver(() => reportHeight()).observe($("app"));
setInterval(render, 30000);
send("ready");
