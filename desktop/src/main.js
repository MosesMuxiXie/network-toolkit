import { invoke } from "@tauri-apps/api/core";
import { getVersion } from "@tauri-apps/api/app";
import {
  showBar,
  hideBar,
  openModal,
  closeModal,
  setModalBusy,
  renderProgress,
  showMessage,
  selectedAsset,
  formatBytes,
} from "./update.js";
import { uuView, uuActionNotice, uuStatusNotice } from "./uu.js";

const $ = (s) => document.querySelector(s);
const $$ = (s) => Array.from(document.querySelectorAll(s));

const isWindows = navigator.userAgent.includes("Windows");

// 防重入锁：同一类状态查询同时只允许一个在跑（PowerShell 进程排队会让窗口假死）
const inflight = new Set();

// ==================== 日志 ====================

function stamp() {
  const d = new Date();
  const p = (n) => String(n).padStart(2, "0");
  return `${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

// 日志面板：每个功能一页，按 pane 名路由到各自的 <pre>
// Steam 页已合并为单入口：CM / 社区 / 下载 / 带宽 的输出去掉各自的 <pre>，
// 统一进 #log-steam，用来源标签区分（tag 见 STEAM_TAGS）。
const LOG_PANES = {
  adapters: "#log-adapters",
  steam: "#log-steam",
  p2p: "#log-p2p",
  uu: "#log-uu",
};

const STEAM_TAGS = {
  community: "社区",
  cm: "CM",
  dl: "下载",
  bond: "带宽",
  ctl: "总控",
};

// 接受 key（community/cm/dl/bond/ctl）或中文标签（社区/CM/下载/带宽/总控）
function normalizeTag(tag) {
  const raw = String(tag == null ? "" : tag).trim().replace(/^\[|\]$/g, "");
  if (!raw) return "ctl";
  if (STEAM_TAGS[raw]) return raw;
  const hit = Object.entries(STEAM_TAGS).find(([, label]) => label === raw);
  return hit ? hit[0] : "ctl";
}

function log(pane, text, level = "", tag = "") {
  const el = $(LOG_PANES[pane] || "#log-adapters");
  if (!el) return;
  const cls = level ? ` class="l-${level}"` : "";
  const tagHtml =
    pane === "steam"
      ? (() => {
          const key = normalizeTag(tag);
          return `<b class="lt lt-${key}">[${STEAM_TAGS[key]}]</b> `;
        })()
      : "";
  for (const line of String(text).split("\n")) {
    if (!line.trim()) continue;
    el.insertAdjacentHTML(
      "beforeend",
      `<span${cls}>[${stamp()}] ${tagHtml}${escapeHtml(line)}</span>\n`
    );
  }
  el.scrollTop = el.scrollHeight;
}

function escapeHtml(s) {
  return s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

function status(msg) {
  $("#status-msg").textContent = msg;
}

function busy(btn, on) {
  if (!btn) return;
  btn.disabled = on;
  btn.classList.toggle("busy", on);
}

// S2（spec §4.0 C12）：每次 invoke 的 await 上限。用户不点 UAC 时后端会一直挂着，
// 没有这一层按钮就永久 busy，只能重启应用。
//
// S10：这一层**必须比后端长**。后端有两道 120 s 的看门狗 —— Rust 侧
// COMMAND_TIMEOUT_SECS = 120（lib.rs）、脚本侧 SteamOne 每个子进程 -TimeoutSec 120。
// 前端若也取 120 s 就是双计：后端还在等 UAC，前端先报「超时」并把按钮复位，
// 用户再点一次就并发发起了第二次提权。所以这里取 150 s = 后端看门狗 120 s + 30 s 余量，
// 保证正常情况下先拿到后端的结果（含它自己的 120 s 超时 KV），而不是前端抢先放弃。
const INVOKE_TIMEOUT_MS = 150000;

// 动作返回后确认 status 的轮询间隔（S10：invoke 返回 ≠ 动作结束）
const STEAM_SETTLE_POLL_MS = 2000;

function withTimeout(promise, ms, message) {
  let timer = null;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(message)), ms);
  });
  return Promise.race([promise, timeout]).finally(() => {
    if (timer) clearTimeout(timer);
  });
}

// ==================== Tab ====================

const tabButtons = $$(".tab");
function activateTab(tab, focus = false) {
  tabButtons.forEach((t) => {
    const selected = t === tab;
    t.classList.toggle("active", selected);
    t.setAttribute("aria-selected", String(selected));
    t.tabIndex = selected ? 0 : -1;
  });
  $$(".pane").forEach((p) => p.classList.toggle("active", p.id === `pane-${tab.dataset.tab}`));
  // t59：切走 Steam 页立即停串行轮询，不在后台空转
  if (tab.dataset.tab !== "steam") stopSteamPoll();
  if (focus) tab.focus();
  onPaneShown(tab.dataset.tab);
}
tabButtons.forEach((tab, index) => {
  tab.addEventListener("click", () => activateTab(tab));
  tab.addEventListener("keydown", (e) => {
    let next = -1;
    if (e.key === "ArrowRight") next = (index + 1) % tabButtons.length;
    if (e.key === "ArrowLeft") next = (index - 1 + tabButtons.length) % tabButtons.length;
    if (e.key === "Home") next = 0;
    if (e.key === "End") next = tabButtons.length - 1;
    if (next < 0) return;
    e.preventDefault();
    activateTab(tabButtons[next], true);
  });
});

// ==================== t51 空闲静默 ====================
// 没有使用的时候，什么功能都不要启动：
//   · 启动阶段不发起任何查询（hosts 无我方 marker 时 steam_status 只读文件，毫秒级零子进程）
//   · 只有「用户交互过 + 当前页签可见 + 窗口在前台/未最小化」才允许轮询
//   · 切走页签 / 最小化 / 失焦 → 定时器空转，不 invoke 任何命令
let userActive = false;
let appActive = document.visibilityState !== "hidden";
let windowFocused = typeof document.hasFocus === "function" ? document.hasFocus() : true;
let platformLoaded = false;
let linksLoaded = false;

function pollsAllowed() {
  return userActive && appActive && windowFocused && document.visibilityState === "visible";
}

function currentPane() {
  const p = document.querySelector(".pane.active");
  return p && p.id ? p.id.replace(/^pane-/, "") : "adapters";
}

async function ensurePlatform() {
  if (platformLoaded) return;
  platformLoaded = true;
  await loadPlatform();
}

// 切页 / 回到前台时按需刷新当前页；切走不发起任何请求
async function onPaneShown(name) {
  if (!pollsAllowed()) return;
  await ensurePlatform();
  if (name === "steam") {
    await once("steam", () => refreshSteam());
    // t59：进入 Steam 页后启动串行轮询（若上一轮还在飞，这里会等它结束再排）
    scheduleSteamPoll();
  } else if (name === "adapters") {
    if (!linksLoaded) {
      linksLoaded = true;
      await detectLinks($("#btn-detect"));
    }
    await once("split", refreshSplit);
  } else if (name === "p2p") {
    await once("p2p", refreshP2p);
  } else if (name === "uu") {
    await once("uu", refreshUu);
  }
}

function setAppActive(active) {
  const before = pollsAllowed();
  appActive = !!active;
  if (pollsAllowed() && !before) onPaneShown(currentPane());
}

function setWindowFocused(focused) {
  const before = pollsAllowed();
  windowFocused = !!focused;
  if (pollsAllowed() && !before) onPaneShown(currentPane());
}

function markUserActive() {
  // 只解锁轮询；真正的首屏查询由点击目标自己的 handler（tab / 刷新 / 动作按钮）触发，
  // 避免在切页的 pointerdown 阶段先刷新旧页签、白起一个子进程。
  userActive = true;
}

document.addEventListener("pointerdown", markUserActive, { passive: true });
document.addEventListener("keydown", markUserActive);
document.addEventListener("visibilitychange", () =>
  setAppActive(document.visibilityState === "visible")
);
window.addEventListener("focus", () => setWindowFocused(true));
window.addEventListener("blur", () => setWindowFocused(false));

// Tauri 的最小化/失焦事件（浏览器环境退化到上面的 focus/blur）
(async () => {
  try {
    const { getCurrentWindow } = await import("@tauri-apps/api/window");
    await getCurrentWindow().onFocusChanged(({ payload }) => setWindowFocused(!!payload));
  } catch {
    /* 非 Tauri 环境：忽略 */
  }
})();

// ==================== 平台 ====================

async function loadPlatform() {
  try {
    const p = await invoke("platform_info");
    const tag = $("#platform-tag");
    tag.textContent = `${p.os} / ${p.arch}`;
    tag.hidden = false;
    if (!p.caddy_present) {
      log("steam", "提示：未找到 caddy 可执行文件，Steam 社区直连需要它。", "warn");
    }
  } catch (e) {
    log("adapters", `平台信息读取失败：${e}`, "err");
  }
}

// ==================== 链路 ====================

function renderLinks(links) {
  const tbody = $("#links-body");
  $("#link-count").textContent = links.length;

  if (!links.length) {
    tbody.innerHTML = `<tr class="empty-row"><td colspan="7">没有检测到满足条件的链路（需 Up 状态 + 有 IPv4 + 有默认网关）</td></tr>`;
    $("#link-hint").textContent = "点「重新检测」重试";
    return;
  }

  tbody.innerHTML = links
    .map(
      (l) => `
      <tr>
        <td>${l.index}</td>
        <td>${escapeHtml(l.name)}</td>
        <td>${escapeHtml(l.ip)}</td>
        <td>${escapeHtml(l.gateway)}</td>
        <td>${l.metric}</td>
        <td><span class="tag ${l.physical ? "phys" : "virt"}">${l.physical ? "物理" : "虚拟"}</span></td>
        <td>${escapeHtml(l.egress)}</td>
      </tr>`
    )
    .join("");

  $("#link-hint").textContent =
    links.length >= 2
      ? `${links.length} 条链路，可叠加带宽`
      : "只有 1 条链路：分流器能跑，但带宽不会叠加";
}

async function detectLinks(btn) {
  busy(btn, true);
  status("正在枚举链路…");
  try {
    const links = await invoke("list_links");
    renderLinks(links);
    log("adapters", `检测到 ${links.length} 条链路`, links.length ? "ok" : "warn");
    links.forEach((l) =>
      log("adapters", `  [${l.index}] ${l.name}  ${l.ip}  网关 ${l.gateway}  度量 ${l.metric}  ${l.physical ? "物理" : "虚拟"} | 出口 ${l.egress}`)
    );
    status("就绪");
  } catch (e) {
    log("adapters", `枚举失败：${e}`, "err");
    status("枚举失败");
  } finally {
    busy(btn, false);
  }
}

async function probeLinks(btn) {
  busy(btn, true);
  status("正在自检…");
  log("adapters", "--- 链路自检（下载 500KB / 条）---", "dim");
  try {
    const out = await invoke("probe_links");
    log("adapters", out);
    status("自检完成");
  } catch (e) {
    log("adapters", `自检失败：${e}`, "err");
    status("自检失败");
  } finally {
    busy(btn, false);
  }
}

// ==================== 分流器 ====================

function renderSplit(st) {
  const dot = $("#split-dot");
  dot.className = "dot " + (st.running ? "on" : "off");
  $("#split-state").textContent = st.running ? "运行中" : "未运行";
  $("#split-meta").textContent = st.pid
    ? `端口 ${st.port} · PID ${st.pid}`
    : `端口 ${st.port} · 模式 split`;
}

async function refreshSplit() {
  try {
    renderSplit(await invoke("split_status"));
  } catch (e) {
    log("adapters", `状态读取失败：${e}`, "err");
  }
}

async function startSplit(btn) {
  busy(btn, true);
  status("正在启动分流器…");
  try {
    const msg = await invoke("split_start", { port: 1080 });
    log("adapters", msg, "ok");
    renderSplit({ running: true, port: 1080 });
    status("分流器已启动");
  } catch (e) {
    log("adapters", `启动失败：${e}`, "err");
    status("启动失败");
  } finally {
    busy(btn, false);
  }
}

async function stopSplit(btn) {
  busy(btn, true);
  status("正在停止分流器…");
  try {
    const msg = await invoke("split_stop");
    log("adapters", msg, "ok");
    renderSplit({ running: false, port: 1080 });
    status("分流器已停止");
  } catch (e) {
    log("adapters", `停止失败：${e}`, "err");
    status("停止失败");
  } finally {
    busy(btn, false);
  }
}

// ==================== Steam（单入口 · 多通道） ====================

// 通道 key → DOM id 的静态映射：全部写成字面量，方便静态断言「main.js 引用的 id 都存在于 index.html」。
const CH_DOM = {
  community: { dot: "#ch-community-dot", state: "#ch-community-state", detail: "#ch-community-detail" },
  cm: { dot: "#ch-cm-dot", state: "#ch-cm-state", detail: "#ch-cm-detail" },
  download: { dot: "#ch-dl-dot", state: "#ch-dl-state", detail: "#ch-dl-detail" },
  bond: { dot: "#ch-bond-dot", state: "#ch-bond-state", detail: "#ch-bond-detail" },
};

const CH_LABEL = {
  community: "社区/商店",
  cm: "在线 CM",
  download: "下载通道",
  bond: "带宽叠加",
};

// 计入总体的三条功能通道；bond 是提示性通道，不参与 overall（spec §3.2）
const FUNCTIONAL_CHANNELS = ["community", "cm", "download"];

// 一次动作期间互斥禁用的按钮：三个主按钮 + 高级区单通道按钮
const STEAM_ACTION_BUTTONS = [
  "#btn-steam-on",
  "#btn-steam-off",
  "#btn-steam-selfcheck",
  "#btn-cm-enable",
  "#btn-cm-disable",
  "#btn-cm-test",
  "#btn-dl-enable",
  "#btn-dl-disable",
  "#btn-dl-select",
  "#btn-dl-test",
  "#btn-dl-unthrottle",
];

function setSteamBusy(on, current) {
  for (const sel of STEAM_ACTION_BUTTONS) {
    const el = $(sel);
    if (!el) continue;
    if (el === current) busy(el, on);
    else el.disabled = on;
  }
}

// 新后端返回 { enabled, detail, error }；旧后端没有这些字段，返回 null 交给兼容分支
function asChannel(value) {
  if (!value || typeof value !== "object") return null;
  return {
    enabled: value.enabled === true || value.enabled === 1,
    detail: value.detail || "",
    error: value.error || "",
  };
}

// 兼容旧字段：caddy / hosts / port443 / ca / enabled
function legacyCommunity(st) {
  const on = !!(st.enabled || (st.caddy && st.hosts));
  const bits = [];
  if (st.caddy !== undefined) bits.push(st.caddy ? "Caddy 运行中" : "Caddy 未运行");
  if (st.hosts !== undefined) bits.push(st.hosts ? "hosts 已写入" : "hosts 未写入");
  if (st.port443 !== undefined) bits.push(st.port443 ? "443 已监听" : "443 未监听");
  if (st.ca !== undefined) bits.push(st.ca ? "根证书已信任" : "根证书未装");
  return { enabled: on, detail: bits.join(" · "), error: "" };
}

function renderChannel(key, ch, fallbackDetail) {
  const dom = CH_DOM[key];
  const dot = $(dom.dot);
  if (!dot) return;
  dot.className = "dot " + (ch.enabled ? "on" : ch.error ? "warn" : "off");
  $(dom.state).textContent = ch.enabled ? "已就绪" : ch.error ? "异常" : "未开启";
  const detail = ch.detail || ch.error || fallbackDetail || "—";
  const detailEl = $(dom.detail);
  detailEl.textContent = detail;
  detailEl.title = ch.error || ch.detail || fallbackDetail || "";
}

function firstFailure(channels) {
  for (const key of FUNCTIONAL_CHANNELS) {
    const ch = channels[key];
    if (!ch.enabled) return `${CH_LABEL[key]}：${ch.error || "未开启"}`;
  }
  return "";
}

// F21：只挑「有 error 文本」的通道，避免把没开启也喊成异常
function firstErrorChannel(channels) {
  for (const key of FUNCTIONAL_CHANNELS) {
    const ch = channels[key];
    if (!ch.enabled && ch.error) return `${CH_LABEL[key]}：${ch.error}`;
  }
  return "";
}

// 主卡标题只放摘要，全文进 title=（F21）
function clipText(s, n = 42) {
  const t = String(s == null ? "" : s)
    .replace(/\s+/g, " ")
    .trim();
  return t.length > n ? `${t.slice(0, n - 1)}…` : t;
}

// 轮询时同一个错误只记一次；t59（F44）再按 30 s 窗口限频，超时不再刷屏
let lastSteamStatusErr = "";
let lastSteamStatusErrAt = 0;
let lastSteamErr = "";

// t59：同一错误 30 s 内只记一次（纯判定，便于桩测）
function shouldLogSteamStatusErr(msg, now = Date.now()) {
  return msg !== lastSteamStatusErr || now - lastSteamStatusErrAt >= 30000;
}

function noteSteamStatusErr(msg, now = Date.now()) {
  if (!shouldLogSteamStatusErr(msg, now)) return false;
  lastSteamStatusErr = msg;
  lastSteamStatusErrAt = now;
  return true;
}

// t47：残留直连告警（hosts 段还在但中继没跑，可能断网）
const STALE_LABEL = { community: "社区", cm: "在线", download: "下载" };

// t56：修复按钮与琥珀条共用同一份状态（steamHealing + 条可见性），
// 杜绝「条还在、按钮文案却回退成一键修复」的错位。
function renderHealButton() {
  const btn = $("#btn-steam-heal");
  if (!btn) return;
  const bar = $("#steam-stale-bar");
  const visible = !!(bar && !bar.hidden);
  btn.disabled = steamHealing;
  const label = steamHealing ? "正在修复…" : visible ? "重试修复" : "一键修复";
  const labelEl = $("#steam-heal-label");
  if (labelEl) labelEl.textContent = label;
  else btn.textContent = label;
}

// heal 成功的判定：新后端必须「确有修复 + 整体成功」；partial/error 即使
// 修好了某一段，也不能清掉告警条或向用户报告“修复完成”。老后端没有
// STEAM_HEALED 字段，才退回按 STEAM_CODE=ok 判断。
function healSucceeded(kv) {
  if (!kv) return false;
  if (Object.prototype.hasOwnProperty.call(kv, "STEAM_HEALED")) {
    return kv.STEAM_HEALED === "1" && (!kv.STEAM_CODE || kv.STEAM_CODE === "ok");
  }
  return kv.STEAM_CODE === "ok";
}

// heal 返回成功：立即本地翻面（条当场消失），不等下一轮 status；
// 随后 refreshSteam 只做校正——校正若仍报 stale 会重新显示。
function clearStaleLocally() {
  if (lastSteamStatus && typeof lastSteamStatus === "object") {
    lastSteamStatus = { ...lastSteamStatus, stale: false, staleChannels: [] };
    renderSteam(lastSteamStatus);
  } else {
    renderStaleBar({ stale: false });
  }
}

function renderStaleBar(st) {
  const bar = $("#steam-stale-bar");
  if (!bar) return;
  const on = st.stale === true;
  bar.hidden = !on;
  if (!on) {
    renderHealButton();
    return;
  }
  const raw = Array.isArray(st.staleChannels) ? st.staleChannels : [];
  const names = raw.map((n) => STALE_LABEL[String(n).toLowerCase()] || String(n));
  const text = $("#steam-stale-text");
  if (text) {
    text.textContent = `检测到残留直连配置（${names.join("、") || "未知通道"}），中继未运行，可能导致断网`;
  }
  // 条可见 + 未在修复 →「重试修复」，不再显示「一键修复」
  renderHealButton();
}

// t45：Steam 走本地代理时，hosts 映射对下载不生效——追加到通道详情，不覆盖原有 detail
function applyDlProxyWarning(ch, proxy) {
  const el = $("#ch-dl-detail");
  if (!el) return;
  const p = String(proxy || "").trim();
  el.classList.toggle("ch-detail-warn", !!p);
  if (!p) return;
  const base = el.textContent && el.textContent !== "—" ? el.textContent : ch.detail || "";
  const warn = `⚠ Steam 正在走代理 ${p}，hosts 映射对下载不生效`;
  el.textContent = `${base ? `${base} · ` : ""}${warn}`;
  el.title = [ch.error, base, warn].filter(Boolean).join("\n");
}

function renderSteam(st) {
  st = st || {};

  const channels = {
    community: asChannel(st.community) || legacyCommunity(st),
    cm: asChannel(st.cm) || {
      enabled: false,
      detail: "未知（旧后端未提供 CM 状态）",
      error: "",
    },
    download: asChannel(st.download) || {
      enabled: false,
      detail: "未知（旧后端未提供下载通道状态）",
      error: "",
    },
    bond: asChannel(st.bond) || {
      enabled: false,
      detail: "未知（旧后端未提供带宽叠加状态）",
      error: "",
    },
  };

  renderChannel("community", channels.community);
  renderChannel("cm", channels.cm);
  renderChannel("download", channels.download);
  applyDlProxyWarning(channels.download, st.dlProxy);
  renderChannel("bond", channels.bond, channels.bond.enabled ? "" : "单条 TCP 不能叠加");
  renderStaleBar(st);

  const ready = FUNCTIONAL_CHANNELS.filter((k) => channels[k].enabled).length;
  const overall = !!st.enabled;
  const partial = st.partial !== undefined ? !!st.partial : !overall && ready > 0;
  const err = st.err || "";
  // F21：首个异常原因 = 总控错误优先，其次首个带 error 的通道（caddy 在跑但 hosts 没映射就落在这里）
  const reason = err || firstErrorChannel(channels) || "";
  // 优先级：error > partial > enabled > 未开启；enabled 即便带错也不许说成「未开启」
  const abnormal = !overall && !partial && !!reason;

  const dot = $("#steam-dot");
  const state = $("#steam-state");
  const meta = $("#steam-meta");
  state.classList.remove("is-error");
  state.classList.remove("is-busy");
  state.dataset.tier = abnormal ? "error" : partial ? "partial" : overall ? "ok" : "off";

  if (abnormal) {
    dot.className = "dot err";
    state.textContent = `状态异常：${clipText(reason)}`;
    state.classList.add("is-error");
    state.title = `状态异常：${reason}\n点击展开高级查看各通道详情`;
    meta.textContent = err
      ? `总控错误：${clipText(err, 60)}（点击标题展开）`
      : "有服务在跑但未生效，点击标题展开查看各通道原因";
  } else if (overall) {
    // 已生效：有错也只提示「部分通道异常」，绝不回落成未开启
    dot.className = reason ? "dot warn" : "dot on";
    state.textContent = "已直连";
    state.title = reason ? `部分通道异常：${reason}` : "";
    meta.textContent = reason
      ? `已生效，但有通道异常：${clipText(reason)}`
      : "社区/商店、在线、下载全部就绪";
  } else if (partial) {
    dot.className = "dot warn";
    state.textContent = "部分可用";
    state.title = reason || "";
    meta.textContent = `${ready}/3 通道就绪 · ${firstFailure(channels) || "等待完成"}`;
  } else {
    dot.className = "dot off";
    state.textContent = "未开启";
    state.title = "";
    meta.textContent = "一键直连 Steam 社区、商店、在线与下载";
  }

  if (err && err !== lastSteamErr) {
    log("steam", `总控错误：${err}`, "err", "ctl");
  }
  lastSteamErr = err;
}

// status 会落成什么（与 renderSteam 同一套优先级），供「只校正、不改写终态」比对用
function statusMainView(st) {
  const channels = channelsOf(st);
  const ready = FUNCTIONAL_CHANNELS.filter((k) => channels[k].enabled).length;
  // 与 renderSteam 保持同一判据：总控结论优先，通道数只用于 partial 的「x/3」提示。
  // 否则 enabled=true 但观测到 2/3 通道时，会把已落地的「已直连」误判成 partial。
  const overall = !!st.enabled;
  const partial = st.partial !== undefined ? !!st.partial : !overall && ready > 0;
  const err = st.err || "";
  const reason = err || firstErrorChannel(channels) || "";
  const abnormal = !overall && !partial && !!reason;
  if (abnormal) return { tier: "error", text: `状态异常：${clipText(reason)}` };
  if (overall) return { tier: "ok", text: "已直连" };
  if (partial) return { tier: "partial", text: "部分可用" };
  return { tier: "off", text: "未开启" };
}

// F24② 第 2 步：后台 status 只做校正。
// - 同态也用真实 status 刷新卡片详情与 meta：动作 KV 的先行态没有完整通道明细，
//   若不刷新，「动作已返回，正在刷新状态…」和各卡的占位「—」会一直留到下一次轮询。
// - 动作已判定 ok：任何非 ok 的 status 一律不改写（ok→partial 是明确禁止的回退）
// - partial→ok、error→ok 允许改（status 是更晚的真实观测）
function correctSteamFromStatus(st, verdict) {
  const view = statusMainView(st);
  const state = $("#steam-state");
  const curTier = state ? state.dataset.tier || "" : "";
  if (verdict === "ok" && view.tier !== "ok") {
    log("steam", `后台校正被跳过：动作已确认成功，保留「${state ? state.textContent : ""}」（status 报 ${view.text}）`, "dim", "ctl");
    return;
  }
  renderSteam(st);
  if (curTier !== view.tier) log("steam", `后台校正：${view.text}`, "dim", "ctl");
}

// F24（复发）：同一时刻只允许一次全量 steam_status，且**按世代号隔离**。
// release 下一次 status 要 13–20 s。动作期间 15 s 轮询可能先发起一次（此时通道正被逐个关闭
// → partial），它比动作返回更晚 resolve，用旧世代结果盖掉动作后的 KV 翻面，于是要再等一轮
// 轮询才回到「未开启」——这才是真机上 26–33 s 才翻面的原因。
//
// 规则：steamAction 每次开始 statusEpoch++；refreshSteam 发起时记下 epoch，
// resolve 后 epoch 对不上就丢弃（不渲染、不解除 busy）。单飞只在**同一世代内**共享。
let statusEpoch = 0;
// 动作已返回、但仍在后台确认（等 status）的窗口：这期间按钮保持禁用（防重入），
// 但主卡已被动作 KV 钉到终态，status 回来只做校正。
let steamSettling = false;
let statusInflight = null; // { epoch, promise }
// t51：最近一次成功拿到的状态；空闲 60s 刷新只用它判断「是否全部未启用」
let lastSteamStatus = null;
// t56：heal 进行中（条与按钮同源渲染用；声明提前到状态区，避免 TDZ）
let steamHealing = false;

// t59（F44）：默认改用 status 专用超时（90 s），不再默认 150 s；动作路径显式传同一常量。
function refreshSteam(timeoutMs = STEAM_STATUS_TIMEOUT_MS, timeoutMsg = "读取状态超时（90 秒）") {
  const epoch = statusEpoch;
  // 同一世代内复用；跨世代（动作已开始）必须重新发一次，不能拿旧结果顶
  if (statusInflight && statusInflight.epoch === epoch) return statusInflight.promise;

  const p = (async () => {
    try {
      const st = await withTimeout(invoke("steam_status"), timeoutMs, timeoutMsg);
      if (epoch !== statusEpoch) {
        log("steam", `丢弃动作前发起的过期状态（世代 ${epoch}→${statusEpoch}）`, "dim", "ctl");
        return null;
      }
      lastSteamStatusErr = "";
      lastSteamStatusErrAt = 0;
      lastSteamStatus = st;
      // 动作在飞 / 动作已返回但仍在确认（settling）时，主卡由动作 KV 钉住，
      // status 只回传数据做校正，不直接渲染
      if (!steamBusy && !steamSettling) renderSteam(st);
      return st;
    } catch (e) {
      const msg = String(e);
      if (epoch !== statusEpoch) return null;
      // t59：同一错误 30 s 内只记一次；超时期间不清 lastSteamStatus、不重渲染，
      // 主卡/琥珀条保留上一份已知状态（stale 一旦被发现就能持续显示）。
      if (noteSteamStatusErr(msg)) {
        log("steam", `状态读取失败：${msg}`, "err", "ctl");
      }
      return null;
    }
  })();
  statusInflight = { epoch, promise: p };
  // 不清 statusInflight 会永久卡住后续刷新；用 finally 保证任何分支都释放
  p.finally(() => {
    if (statusInflight && statusInflight.promise === p) statusInflight = null;
  });
  return p;
}

// t51：最近状态是否已有任一通道启用。空闲 60s 刷新只在「全部未启用」时做——
// 此时 steam_status 走 hosts marker 快速路径（只读文件、零子进程）。
function steamAnyEnabled(st) {
  if (!st) return true;
  if (st.enabled || st.caddy || st.hosts || st.port443) return true;
  return ["community", "cm", "download"].some((k) => st[k] && st[k].enabled);
}

// t59（F44）：串行轮询——上一轮 status 返回/超时后才排下一轮。
// 固定 15 s 定时器在 19–24 s 的 status 上只会反复触发、被 once() 跳过，
// 结果日志刷超时、stale 迟迟不刷新。串行后有效节奏 = status 耗时 + 5 s（已开启）。
let steamPollTimer = null;

function stopSteamPoll() {
  if (steamPollTimer) {
    clearTimeout(steamPollTimer);
    steamPollTimer = null;
  }
}

function scheduleSteamPoll() {
  if (steamPollTimer) return;
  if (!pollsAllowed() || currentPane() !== "steam") return;
  const delay = steamAnyEnabled(lastSteamStatus) ? STEAM_POLL_ENABLED_MS : STEAM_POLL_IDLE_MS;
  steamPollTimer = setTimeout(runSteamPoll, delay);
}

async function runSteamPoll() {
  steamPollTimer = null;
  if (!pollsAllowed() || currentPane() !== "steam") return;
  try {
    // 超时由 refreshSteam 内部处理：保留上一份已知状态、不重渲染，这里只负责排下一轮
    await refreshSteam(STEAM_STATUS_TIMEOUT_MS, "读取状态超时（90 秒）");
  } finally {
    scheduleSteamPoll();
  }
}

// ---------- KEY=VALUE 输出 → 按来源拆分进合并日志 ----------

const KV_LINE = /^([A-Z][A-Z0-9_]*)=(.*)$/;

function tagForKey(key) {
  if (key === "STEAM_HOSTS_COMMUNITY" || key.startsWith("CH_COMMUNITY_") || key.startsWith("TEST_COMMUNITY_"))
    return "community";
  if (key === "STEAM_HOSTS_CM" || key.startsWith("CH_CM_") || key.startsWith("TEST_CM_")) return "cm";
  if (
    key === "STEAM_HOSTS_DOWNLOAD" ||
    key.startsWith("CH_DL_") ||
    key.startsWith("DL_") ||
    key.startsWith("TEST_DL_")
  )
    return "dl";
  if (key.startsWith("CH_BOND_")) return "bond";
  return "ctl";
}

function levelForKey(key, value) {
  if (key === "STEAM_CODE") return value === "ok" ? "ok" : value === "partial" ? "warn" : "err";
  if (key === "DL_CODE") return value === "ok" ? "ok" : value === "partial" ? "warn" : "err";
  if (/_ERR$/.test(key) && value) return "err";
  if (/_HINT$/.test(key) && value) return "warn";
  if ((/_ENABLED$/.test(key) || /_OK$/.test(key)) && value === "0") return "dim";
  return "";
}

// 把脚本的 KEY=VALUE 文本按通道拆行写日志；返回解析出的 KV 供调用方判定结果。
function logKvOutput(text, defaultTag = "ctl", opts = {}) {
  const kv = {};
  const raw = String(text == null ? "" : text);
  for (const line of raw.split(/\r?\n/)) {
    if (!line.trim()) continue;
    const m = line.match(KV_LINE);
    if (!m) {
      log("steam", line, "", defaultTag);
      continue;
    }
    const key = m[1];
    const value = m[2];
    kv[key] = value;
    if (opts.skip && opts.skip.test(key)) continue;
    log("steam", line, levelForKey(key, value), tagForKey(key));
  }
  return kv;
}

// 把 DL_HOST_n_* 拼成一张候选表（每台一行），避免逐字段刷屏
function renderCdnSelection(kv) {
  const indexes = new Set();
  for (const key of Object.keys(kv)) {
    const m = key.match(/^DL_HOST_(\d+)_/);
    if (m) indexes.add(Number(m[1]));
  }
  if (!indexes.size) return;
  const rows = [...indexes].sort((a, b) => a - b);
  log("steam", `候选 CDN：${rows.length} 台（score 越大越好）`, "ok", "dl");
  for (const n of rows) {
    const host = kv[`DL_HOST_${n}`] || "—";
    const ip = kv[`DL_HOST_${n}_IP`] || "—";
    const map = kv[`DL_HOST_${n}_MAP`] || "—";
    const rtt = kv[`DL_HOST_${n}_RTT`] || "—";
    const mbps = kv[`DL_HOST_${n}_MBPS`] || "—";
    const score = kv[`DL_HOST_${n}_SCORE`] || "—";
    const state = kv[`DL_HOST_${n}_STATE`] || "—";
    const cands = kv[`DL_HOST_${n}_CANDS`] || "—";
    const level = state.startsWith("ok") ? "ok" : state.startsWith("fail") ? "err" : "warn";
    log(
      "steam",
      `#${n} ${host} → ${ip}（映射 ${map}）· RTT ${rtt}ms · ${mbps} MB/s · score ${score} · ${state} · 候选 ${cands}`,
      level,
      "dl"
    );
  }
}

// ---------- S10：动作期间的 busy 保持与状态确认 ----------

// t59（F44）：status 单次超时与动作超时分离。后端 COMMAND_TIMEOUT_SECS=120，
// 实测 status 19.2–24.0 s，15 s 会稳定超时；90 s 给足余量又不至于让一轮卡死 150 s。
const STEAM_STATUS_TIMEOUT_MS = 90000;
// t59：串行轮询的「轮间间隔」——上一轮返回/超时后才排下一轮。
// 已开启：5 s（有效节奏 ≈ status 耗时 + 5 s）；全关：60 s（hosts marker 快速路径，零子进程）。
const STEAM_POLL_ENABLED_MS = 5000;
const STEAM_POLL_IDLE_MS = 60000;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// 后端若在 status 里给出显式的运行中标记，优先用它；当前 lib.rs 的 SteamStatus 没有这个字段，
// 所以对现在的后端恒为 false，判据退化为「status 是否已反射动作结果」。
function statusIsRunning(st) {
  if (!st) return false;
  if (st.running === true || st.busy === true) return true;
  return typeof st.state === "string" && st.state.toLowerCase() === "running";
}

// enable / disable 的落点：status 已反射出该动作的终态
function steamOpSettled(st, op) {
  if (!st) return true; // 状态读不到就不拦人，否则只能干等 150 s
  if (op === "enable") return st.enabled === true || st.partial === true || !!st.err;
  if (op === "disable") return st.enabled !== true && st.partial !== true;
  return true;
}

// 主卡三态直写：动作 KV / 动作抛错 / 部分可用都走这里，保证「动作一返回就不停在进行态」。
function paintMainCard(tier, text, metaText, title) {
  const state = $("#steam-state");
  const dot = $("#steam-dot");
  const meta = $("#steam-meta");
  const dotCls = { ok: "dot on", off: "dot off", partial: "dot warn", error: "dot err" }[tier] || "dot";
  if (dot) dot.className = dotCls;
  if (state) {
    state.classList.remove("is-busy");
    state.classList.toggle("is-error", tier === "error");
    state.dataset.tier = tier;
    state.textContent = text;
    state.title = title || "";
  }
  if (meta) meta.textContent = metaText;
}

// 动作 KV 是后端刚算出的完整快照（STEAM_* / CH_*_ENABLED / CH_*_DETAIL）。
// 转成 renderSteam 认识的结构，让卡片当场显示真实通道明细；旧后端缺少 CH_* 时退回按动作方向估算。
function actionPreviewChannel(kv, prefix, fallbackOn) {
  const enabled = kv[`${prefix}_ENABLED`];
  if (enabled === undefined) {
    return { enabled: fallbackOn, detail: "", error: "" };
  }
  return {
    enabled: enabled === "1",
    detail: kv[`${prefix}_DETAIL`] || "",
    error: kv[`${prefix}_ERR`] || "",
  };
}

function steamFromActionKV(kv, fallbackOn) {
  const enabledRaw = kv.STEAM_ENABLED;
  const on = enabledRaw !== undefined ? enabledRaw === "1" : !!fallbackOn;
  const staleRaw = kv.STEAM_STALE_CHANNELS || "";
  return {
    enabled: on,
    partial: kv.STEAM_PARTIAL === "1",
    err: kv.STEAM_ERR || "",
    community: actionPreviewChannel(kv, "CH_COMMUNITY", on),
    cm: actionPreviewChannel(kv, "CH_CM", on),
    download: actionPreviewChannel(kv, "CH_DL", on),
    // 带宽叠加是独立分流器功能，不属于一键直连；没有 CH_BOND_* 的旧输出不能报成已就绪。
    bond: actionPreviewChannel(kv, "CH_BOND", false),
    dlProxy: kv.CH_DL_PROXY || "",
    stale: kv.STEAM_STALE === "1",
    staleChannels: staleRaw ? staleRaw.split(/[\s,]+/).filter(Boolean) : [],
  };
}

// F24②：动作 KV 就是后端刚算出的结论，**任何 code 都要当场落三态**，不许等 status：
//   ok      → STEAM_ENABLED=1 ? 已直连 : 未开启（缺字段按动作方向）
//   partial → 部分可用：<首个失败原因>（STEAM_ERR / DL_ERR，42 字截断）
//   其它    → 状态异常：<原因>
function applyActionVerdict(cmd, kv) {
  if (!kv || (cmd !== "steam_enable" && cmd !== "steam_disable")) return "";
  const code = kv.STEAM_CODE || kv.DL_CODE || "";
  if (!code) return "";
  const why = kv.STEAM_ERR || kv.DL_ERR || "";
  if (code === "ok") {
    let on;
    if (kv.STEAM_ENABLED !== undefined) {
      on = kv.STEAM_ENABLED === "1" || kv.STEAM_ENABLED === 1 || kv.STEAM_ENABLED === true;
    } else {
      on = cmd === "steam_enable";
    }
    renderSteam(steamFromActionKV(kv, on));
    return "ok";
  }
  if (code === "partial") {
    const reason = why || "部分通道未就绪（详见日志）";
    paintMainCard(
      "partial",
      `部分可用：${clipText(reason)}`,
      "部分通道未就绪，正在后台确认…",
      `部分可用：${reason}\n点击展开高级查看各通道详情`
    );
    return "partial";
  }
  const reason = why || `后端返回 ${code}`;
  paintMainCard(
    "error",
    `状态异常：${clipText(reason)}`,
    "动作失败，正在重新读取状态…",
    `状态异常：${reason}\n点击展开高级查看各通道详情`
  );
  return "error";
}

// F24②：动作抛错时也要在同一帧把主卡从「正在关闭…」摘出来，落到「状态异常：…」，
// 不能等 status 回来（release 下那是 10 s+）。
function renderActionFailed(cmd, msg) {
  const full = String(msg || "动作失败");
  paintMainCard(
    "error",
    `状态异常：${clipText(full, 60)}`,
    "动作失败，正在重新读取状态…",
    `${ACTION_TEXT[cmd] ? ACTION_TEXT[cmd].replace("正在", "").replace("…", "") : "动作"}失败：${full}\n点击展开高级查看各通道详情`
  );
}

// F24：动作已返回、新状态还在路上（release 下这次 status 要十几秒）时，
// 主卡 meta 明确写「正在刷新状态」，不让用户把旧状态当成动作结果。
function markRefreshing(text = "正在刷新状态…") {
  const meta = $("#steam-meta");
  if (meta) meta.textContent = text;
}

// F24（复发·第 2 点）：动作在飞时主卡直接显示进行态。
// 期间不允许 renderSteam 用轮询回来的 partial/enabled 盖掉它——用户会把「部分可用」
// 读成「关闭失败」，而它其实只是通道正被逐个关闭的中间态。
const ACTION_TEXT = {
  steam_enable: "正在开启…",
  steam_disable: "正在关闭…",
};

function renderActioning(cmd, label) {
  const state = $("#steam-state");
  const dot = $("#steam-dot");
  const meta = $("#steam-meta");
  if (dot) dot.className = "dot warn";
  if (state) {
    state.classList.remove("is-error");
    state.classList.add("is-busy");
    state.dataset.tier = "busy";
    state.textContent = ACTION_TEXT[cmd] || `正在${label}…`;
    state.title = "";
  }
  if (meta) meta.textContent = "等待后端返回…";
}

// invoke 返回 ≠ 动作结束：继续盯 status，直到「不再 running 且已反射动作落点」，
// 或到达本次点击的 150 s 总截止。这段时间按钮保持 busy，正是 S10 要堵的重入窗口。
async function waitSteamSettled(cmd, kv, deadline) {
  const op = cmd === "steam_enable" ? "enable" : cmd === "steam_disable" ? "disable" : "";
  let st = await refreshSteam(STEAM_STATUS_TIMEOUT_MS, "读取状态超时（90 秒）");
  if (!op) return st;
  // 后端已给出终态 KV 且 status 不认为自己还在跑时，动作已结束，不必再等
  const hasVerdict = !!(kv && (kv.STEAM_CODE || kv.DL_CODE || kv.STEAM_ENABLED !== undefined));
  while (statusIsRunning(st) || (!hasVerdict && !steamOpSettled(st, op))) {
    const left = deadline - Date.now();
    if (left <= 0) {
      log("steam", "等待状态确认超时（150 秒）：后端可能仍在执行，稍后自检会更新状态", "warn", "ctl");
      break;
    }
    await sleep(Math.min(STEAM_SETTLE_POLL_MS, left));
    st = await refreshSteam(STEAM_STATUS_TIMEOUT_MS, "读取状态超时（90 秒）");
  }
  return st;
}

// 动作互斥：即使按钮被绕过（脚本/键盘），整个等待窗口内也不会并发发起第二次提权
let steamBusy = false;

// 统一动作入口：enable / disable / test / select_cdn / unthrottle（含 CM 兼容别名）
async function steamAction(btn, cmd, label, opts = {}) {
  const tag = opts.tag || "ctl";
  if (steamBusy || steamSettling) {
    log("steam", `已有动作在进行中，忽略重复点击：${label}`, "warn", tag);
    return;
  }
  const deadline = Date.now() + INVOKE_TIMEOUT_MS;
  // 世代号：本次动作开始即推进。动作前发起的在途 status 回来后 epoch 对不上，直接丢弃，
  // 不允许它把动作后的 KV 翻面/终态盖回「部分可用」。
  statusEpoch += 1;
  steamBusy = true;
  steamSettling = true; // 从点击到 status 校正完成：按钮一直禁用
  setSteamBusy(true, btn);
  renderActioning(cmd, label);
  status(`正在${label}…`);
  log("steam", `--- ${label} ---`, "dim", tag);
  // 动作期间 status 一律不渲染（主卡保持进行态），这里攒下最后一笔，收尾时落一次
  let deferredStatus = null;
  let kvVerdict = ""; // ok / partial / error：动作 KV 已落的终态，收尾时防回退
  try {
    const out = await withTimeout(
      invoke(cmd, opts.args),
      INVOKE_TIMEOUT_MS,
      "操作超时（150 秒）：等待后端返回"
    );
    const kv = logKvOutput(out, tag, opts.logOpts || {});
    // 动作返回即再推进一次世代：动作期间 15 s 轮询发起的那次 status（可能观察到 partial）
    // 现在已过期，必须丢弃——否则它晚到 4 s 就能把「未开启」盖回「部分可用」。
    statusEpoch += 1;
    if (opts.after) opts.after(kv, out);

    // F24②（顺序不能反）：先摘掉 actioning/busy（否则主卡被「正在关闭…」钉死），
    // 再按动作 KV **无条件**落三态（ok / partial / error 都不许等 status），
    // 最后才把 meta 标成刷新中并去后台确认。
    steamBusy = false;
    kvVerdict = applyActionVerdict(cmd, kv);
    markRefreshing("动作已返回，正在刷新状态…");
    if (!kvVerdict && (cmd === "steam_enable" || cmd === "steam_disable")) {
      log("steam", `动作未给出可用终态 KV（${label}），等 status 校正`, "warn", tag);
    }
    const st = await waitSteamSettled(cmd, kv, deadline);
    deferredStatus = st; // 动作期间的 status 不渲染，收尾时统一落一次
    const code = kv.STEAM_CODE || kv.DL_CODE || "";

    if (cmd === "steam_enable") {
      const partialNow = st ? st.partial && !st.enabled : code === "partial";
      const failed = st ? !st.enabled && !st.partial : code === "error";
      if (partialNow) {
        const why = kv.STEAM_ERR || (st ? firstFailure(channelsOf(st)) : "") || "部分通道未就绪";
        log("steam", `部分可用：${why}`, "warn", "ctl");
        status(`部分可用：${why}`);
      } else if (failed) {
        const why = kv.STEAM_ERR || (st && st.err) || "总控返回失败";
        log("steam", `开启失败：${why}`, "err", "ctl");
        status("开启失败");
      } else {
        log("steam", "已直连 Steam（社区 + 商店 + 在线 + 下载）", "ok", "ctl");
        status("已直连 Steam");
      }
    } else if (cmd === "steam_disable") {
      if (st && st.err) {
        log("steam", `关闭未完全成功：${st.err}`, "warn", "ctl");
        status("关闭未完全成功，详见日志");
      } else {
        log("steam", "已关闭 Steam 直连", "ok", "ctl");
        status("已关闭 Steam 直连");
      }
    } else if (cmd === "steam_test") {
      const okN = kv.TEST_OK !== undefined ? kv.TEST_OK : "?";
      const total = kv.TEST_TOTAL !== undefined ? kv.TEST_TOTAL : "?";
      log("steam", `自检：${okN}/${total} 条功能通道通过`, Number(okN) === Number(total) ? "ok" : "warn", "ctl");
      status(`自检完成：${okN}/${total} 通过`);
    } else if (code === "error") {
      log("steam", `${label}失败：${kv.STEAM_ERR || kv.DL_ERR || "见上方输出"}`, "err", tag);
      status(`${label}失败`);
    } else if (opts.channel && st) {
      // 单通道动作：动作成功但通道没进预期状态（典型：CM 起来了 hosts 没写）要明确说出来
      const ch = channelsOf(st)[opts.channel];
      const bad = opts.expect === "off" ? ch.enabled : opts.expect === "on" ? !ch.enabled : false;
      if (bad) {
        const why = ch.error || (opts.expect === "on" ? "通道未就绪" : "通道仍在运行");
        log("steam", `${label}未生效：${why}`, "err", tag);
        status(`${label}未生效：${why}`);
      } else {
        log("steam", `${label}完成`, "ok", tag);
        status(`${label}完成`);
      }
    } else {
      log("steam", `${label}完成`, "ok", tag);
      status(`${label}完成`);
    }
  } catch (e) {
    const msg = String(e && e.message ? e.message : e);
    if (msg.includes("操作超时")) {
      // 真超时：后端 120 s 看门狗 + 30 s 余量都过了，它可能仍在跑（例如 UAC 窗口没确认）。
      // 这与「用户拒绝 UAC」不是一回事 —— 拒绝会由后端返回 STEAM_ERR，走上面的 STEAM_CODE 分支。
      log(
        "steam",
        `等待提权/执行超时（后端可能仍在跑，稍后自检会更新状态）：${label}`,
        "err",
        tag
      );
      status("等待提权/执行超时（后端可能仍在跑，稍后自检会更新状态）");
      // F24②：先摘 busy/进行态，再落「状态异常」，最后才去后台校正
      steamBusy = false;
      renderActionFailed(cmd, "等待提权/执行超时（后端可能仍在跑）");
      markRefreshing("动作超时，正在重新读取状态…");
      deferredStatus = await refreshSteam(STEAM_STATUS_TIMEOUT_MS, "读取状态超时（90 秒）");
    } else {
      log("steam", `${label}失败：${msg}`, "err", tag);
      status(`${label}失败`);
      // F24②：失败同次序 —— 清 busy → 主卡「状态异常：…」→ 后台刷新
      steamBusy = false;
      renderActionFailed(cmd, msg);
      markRefreshing("动作失败，正在重新读取状态…");
      deferredStatus = await refreshSteam(STEAM_STATUS_TIMEOUT_MS, "读取状态超时（90 秒）");
    }
  } finally {
    steamBusy = false;
    steamSettling = false;
    setSteamBusy(false, btn);
    // 用动作期间的最后一笔 status 收尾（不再多发一次）；没有就保留 KV 先行结果。
    // 校正只在不冲突时生效：ok 不得被回退成 partial，同态文案不重写。
    if (deferredStatus) correctSteamFromStatus(deferredStatus, kvVerdict);
  }
}

// t47：一键修复残留直连配置（SteamOne.ps1 -Action heal，与 enable 同一条 UAC 路径）
async function steamHeal(btn) {
  if (steamHealing) return;
  steamHealing = true;
  busy(btn, true);
  // t56：按钮文案由「条是否可见 + 是否在修复」同一份状态渲染
  renderHealButton();
  log("steam", "--- 一键修复残留直连 ---", "dim", "ctl");
  status("正在修复残留直连配置…");
  let healed = false;
  try {
    const out = await withTimeout(
      invoke("steam_heal"),
      INVOKE_TIMEOUT_MS,
      "一键修复超时（150 秒）：等待后端返回"
    );
    const kv = logKvOutput(out, "ctl");
    healed = healSucceeded(kv);
    const detail = kv.STEAM_HEAL_DETAIL || kv.STEAM_ERR || "";
    if (healed) {
      // t56：不等下一轮 status —— 本地立即清 stale 并重渲染，琥珀条当场消失
      clearStaleLocally();
      log("steam", `修复完成：${detail || "残留已清理"}`, "ok", "ctl");
      status("残留直连配置已清理");
    } else {
      log("steam", `修复未完成：${detail || "仍有残留，详见日志"}`, "warn", "ctl");
      status("修复未完成，详见合并日志");
    }
    // heal 也是一次动作：先推进世代，丢弃 heal 前发起的 status，再读一笔新的做校正
    statusEpoch += 1;
    const st = await refreshSteam(STEAM_STATUS_TIMEOUT_MS, "读取状态超时（90 秒）");
    if (!st) {
      log(
        "steam",
        healed ? "修复后状态校正失败：告警条保持已隐藏，随后由轮询继续校正" : "修复后状态读取失败，告警条保留",
        "warn",
        "ctl"
      );
    } else if (healed && st.stale) {
      // 校正结果若又说 stale，refreshSteam 已重新渲染出条
      log("steam", "校正发现仍有残留：告警条重新显示", "warn", "ctl");
    }
  } catch (e) {
    log("steam", `修复失败：${e}`, "err", "ctl");
    status("修复失败，详见合并日志");
  } finally {
    steamHealing = false;
    busy(btn, false);
    // t56：不再无条件写回「一键修复」——条可见时保持「重试修复」
    renderHealButton();
  }
}

// 从 status 里取出四通道（统一给 steamAction 的失败原因用）
function channelsOf(st) {
  return {
    community: asChannel(st.community) || legacyCommunity(st),
    cm: asChannel(st.cm) || { enabled: false, error: st.err || "" },
    download: asChannel(st.download) || { enabled: false, error: st.err || "" },
    bond: asChannel(st.bond) || { enabled: false, error: "" },
  };
}

// 下载测试沿用 download_test（multi-fetch.ps1），线程/分片取高级区输入
async function steamDownloadTest(btn) {
  const url = prompt(
    "下载通道测试\n\n留空则用默认镜像（约 20MB）：",
    "https://mirrors.tuna.tsinghua.edu.cn/ubuntu/ls-lR.gz"
  );
  if (!url) return;
  const threads = Number($("#dl-threads").value) || 16;
  const chunk = Number($("#dl-chunk").value) || 4;
  busy(btn, true);
  status("正在测试下载…");
  log("steam", `--- 下载测试 ${url}（${threads} 线程 / ${chunk} MB 分片）---`, "dim", "dl");
  try {
    const out = await invoke("download_test", { url, threads, chunkMb: chunk });
    log("steam", out, "", "dl");
    log("steam", "下载测试完成", "ok", "dl");
    status("下载测试完成");
  } catch (e) {
    log("steam", `下载测试失败：${e}`, "err", "dl");
    status("下载测试失败");
  } finally {
    busy(btn, false);
  }
}

// ==================== 日志 / 下载 ====================

// kind 与后端 open_path 对齐：split / cm / download / steamone / steam(→access.log) / dir
const LOG_TAG = { cm: "cm", download: "dl", steamone: "ctl", steam: "community" };

async function openLog(kind) {
  try {
    await invoke("open_path", { kind });
  } catch (e) {
    if (kind === "split") log("adapters", `打开日志失败：${e}`, "err");
    else if (kind === "dir") log("p2p", `打开日志目录失败：${e}`, "err");
    else log("steam", `打开日志失败：${e}`, "err", LOG_TAG[kind] || "ctl");
  }
}

async function runDownload(btn) {
  const url = prompt(
    "多线程下载测试\n\n留空则用默认镜像（约 20MB）：",
    "https://mirrors.tuna.tsinghua.edu.cn/ubuntu/ls-lR.gz"
  );
  if (!url) return;
  const threads = Number($("#threads").value) || 16;
  const chunk = Number($("#chunk").value) || 4;
  busy(btn, true);
  status("正在下载…");
  log("adapters", `--- 下载 ${url}（${threads} 线程 / ${chunk} MB 分片）---`, "dim");
  try {
    const out = await invoke("download_test", { url, threads, chunkMb: chunk });
    log("adapters", out);
    status("下载完成");
  } catch (e) {
    log("adapters", `下载失败：${e}`, "err");
    status("下载失败");
  } finally {
    busy(btn, false);
  }
}

// ==================== P2P 直连 ====================

// p2p-ctl.ps1 的 status 输出是纯 KEY=VALUE 文本，在这里解析成对象
function parseKv(text) {
  const out = {};
  for (const line of String(text || "").split(/\r?\n/)) {
    const m = line.match(/^([A-Z][A-Z0-9_]*)=(.*)$/);
    if (m) out[m[1]] = m[2].trim();
  }
  return out;
}

const HOLE_TEXT = {
  idle: "未启用",
  waiting: "等待对端",
  punching: "正在打洞",
  connected: "已连通",
  error: "出错",
};
const RELAY_TEXT = {
  idle: "未启用",
  connecting: "连接中",
  connected: "已连接",
  closed: "已断开",
  error: "出错",
};
const TUNNEL_TEXT = {
  idle: "未启用",
  starting: "启动中",
  running: "已启动",
  connected: "已连通",
  stopped: "已停止",
  error: "出错",
};

// 三种状态 → 三种点：已连通=绿、进行中=黄闪、未启用=灰、出错=红
function dotFor(dot, state, live) {
  if (!dot) return;
  if (state === "error") dot.className = "dot err";
  else if (live.includes(state)) dot.className = "dot on";
  else if (state === "idle" || state === "closed" || state === "stopped" || !state)
    dot.className = "dot off";
  else dot.className = "dot busy";
}

function renderP2p(kv) {
  const nat = kv.HOLE_NAT || "";
  $("#p2p-nat").textContent = nat === "symmetric" ? "对称（symmetric）" : nat === "cone" ? "锥形（cone）" : "—";

  // A
  const hs = kv.HOLE_STATE || "idle";
  dotFor($("#hole-dot"), hs, ["connected"]);
  $("#hole-state").textContent = HOLE_TEXT[hs] || hs;
  const rtt = Number(kv.HOLE_RTT || 0);
  $("#hole-meta").textContent =
    `NAT ${nat || "—"} · 延迟 ${rtt ? rtt + " ms" : "—"} · 收 ${kv.HOLE_RX || 0} / 发 ${kv.HOLE_TX || 0}`;

  if (kv.HOLE_INVITE) {
    const detail = kv.HOLE_MAPPING ? `本机映射 ${kv.HOLE_MAPPING}` : "本机映射未知";
    $("#hole-invite").textContent = `邀请码 ${kv.HOLE_INVITE} · ${detail} · 端口 ${kv.HOLE_PORT || "—"}`;
  } else {
    $("#hole-invite").textContent =
      kv.HOLE_ERROR ? `邀请码 — · 错误：${kv.HOLE_ERROR}` : "邀请码 —";
  }

  // B
  const rs = kv.RELAY_STATE || "idle";
  dotFor($("#relay-dot"), rs, ["connected"]);
  $("#relay-state").textContent = RELAY_TEXT[rs] || rs;
  $("#relay-meta").textContent =
    `房间 ${kv.RELAY_ROOM || "—"} · 对端 ${kv.RELAY_PEERS || 0} · 收 ${kv.RELAY_RX || 0} / 发 ${kv.RELAY_TX || 0}`;

  // 账号状态：wrangler 装没装、有没有授权，直接决定 B 能不能用
  const cfLogin = kv.CF_LOGIN === "yes";
  const cfWrangler = kv.CF_WRANGLER === "yes";
  const acct = $("#relay-account");
  if (cfLogin) {
    acct.textContent = `账号 已连接 Cloudflare${kv.CF_WORKER ? ` · Worker ${kv.CF_WORKER}` : " · 还没部署 Worker"}`;
  } else {
    acct.textContent = `账号 未连接 · 点启动会自动打开浏览器授权${cfWrangler ? "" : "（本机还没有 wrangler，会先装）"}`;
  }
  // 一键部署成功后把地址回填到输入框，用户不用复制粘贴
  const workerInput = $("#relay-worker");
  if (kv.CF_WORKER && !workerInput.value) workerInput.value = kv.CF_WORKER;

  // C
  const ts = kv.TUNNEL_STATE || "idle";
  dotFor($("#tunnel-dot"), ts, ["running", "connected"]);
  $("#tunnel-state").textContent = TUNNEL_TEXT[ts] || ts;
  $("#tunnel-meta").textContent = kv.TUNNEL_PUBLIC
    ? `公网地址 ${kv.TUNNEL_PUBLIC}`
    : kv.TUNNEL_ERROR
    ? `公网地址 — · 错误：${kv.TUNNEL_ERROR}`
    : "公网地址 —";
  $("#tunnel-public").textContent = kv.TUNNEL_PUBLIC ? `公网地址 ${kv.TUNNEL_PUBLIC}` : "公网地址 —";
}

async function refreshP2p() {
  try {
    renderP2p(parseKv(await invoke("p2p_status")));
  } catch (e) {
    log("p2p", `状态读取失败：${e}`, "err");
  }
}

// 三通道的开关都走同一个命令，只是 action 不同。
// stateKey 用来看动作结束后通道是不是进了 error —— 否则按钮失败了界面还说「完成」。
async function p2pAction(btn, action, extra, label, stateKey) {
  busy(btn, true);
  status(`正在${label}…`);
  log("p2p", `--- ${label} ---`, "dim");
  try {
    const out = await invoke("p2p_run", { action, ...(extra || {}) });
    if (out && out.trim()) log("p2p", out);
    const kv = parseKv(await invoke("p2p_status"));
    renderP2p(kv);
    if (stateKey && kv[stateKey] === "error") {
      const err = kv[stateKey.replace("_STATE", "_ERROR")] || "未说明原因";
      log("p2p", `${label}失败：${err}`, "err");
      status(`${label}失败`);
    } else {
      log("p2p", `${label}完成`, "ok");
      status(`${label}完成`);
    }
  } catch (e) {
    log("p2p", `${label}失败：${e}`, "err");
    status(`${label}失败`);
    await refreshP2p();
  } finally {
    busy(btn, false);
  }
}

function holeArgs() {
  return {
    port: Number($("#hole-port").value) || 26999,
    peer: $("#hole-peer").value.trim(),
    spray: Number($("#hole-spray").value),
    localUdp: Number($("#hole-local-udp").value) || 0,
    peerUdp: Number($("#hole-peer-udp").value) || 0,
  };
}

// 诊断：问 STUN + 测中继可达性，约 10–20 秒
async function p2pProbe(btn) {
  busy(btn, true);
  status("正在做网络诊断…");
  log("p2p", "--- 网络诊断 ---", "dim");
  try {
    const out = await invoke("p2p_probe");
    log("p2p", out);
    status("诊断完成");
    await refreshP2p();
  } catch (e) {
    log("p2p", `诊断失败：${e}`, "err");
    status("诊断失败");
  } finally {
    busy(btn, false);
  }
}

async function copyInvite(btn) {
  busy(btn, true);
  try {
    const kv = parseKv(await invoke("p2p_status"));
    const inv = kv.HOLE_INVITE;
    if (!inv) {
      log("p2p", "还没有邀请码：先点「启动」，等 A 通道拿到本机映射。", "warn");
      status("暂无邀请码");
      return;
    }
    // 邀请码就是 base64("公网IP:端口|本地端口")，解出来给人看
    let decoded = "";
    try {
      decoded = atob(inv);
    } catch (_) {
      /* 解不开就只给原文 */
    }
    const text = decoded ? `${inv}（${decoded}）` : inv;
    try {
      await navigator.clipboard.writeText(inv);
      log("p2p", `邀请码已复制：${text}`, "ok");
      status("邀请码已复制");
    } catch (_) {
      log("p2p", `邀请码：${text}`, "dim");
      status("复制失败，已打印到日志");
    }
  } catch (e) {
    log("p2p", `读取邀请码失败：${e}`, "err");
  } finally {
    busy(btn, false);
  }
}

async function showWorkerCode(btn) {
  busy(btn, true);
  log("p2p", "--- B 通道部署说明 ---", "dim");
  try {
    const out = await invoke("p2p_worker");
    log("p2p", out);
    status("已打印部署说明");
  } catch (e) {
    log("p2p", `读取失败：${e}`, "err");
  } finally {
    busy(btn, false);
  }
}

async function listTunnels(btn) {
  busy(btn, true);
  status("正在检测本机隧道工具…");
  log("p2p", "--- 隧道工具检测 ---", "dim");
  try {
    const out = await invoke("p2p_tunnels");
    log("p2p", out);
    status("检测完成");
  } catch (e) {
    log("p2p", `检测失败：${e}`, "err");
    status("检测失败");
  } finally {
    busy(btn, false);
  }
}

// 手动触发 bore 的下载安装：不等用户点启动，也能先把工具备齐
async function installBore(btn) {
  busy(btn, true);
  status("正在安装 bore…");
  log("p2p", "--- 安装 bore ---", "dim");
  try {
    const out = await invoke("p2p_run", { action: "tunnel-install", provider: "bore" });
    if (out && out.trim()) log("p2p", out);
    log("p2p", "bore 安装完成", "ok");
    status("bore 安装完成");
    await listTunnelsSilent();
  } catch (e) {
    log("p2p", `安装 bore 失败：${e}`, "err");
    status("安装 bore 失败");
  } finally {
    busy(btn, false);
  }
}

async function listTunnelsSilent() {
  try {
    log("p2p", await invoke("p2p_tunnels"));
  } catch (_) {
    /* 静默 */
  }
}

// Cloudflare 登录 / 部署：都不是通道开关，动作完只要刷新状态即可
async function cfAction(btn, action, label) {
  busy(btn, true);
  status(`正在${label}…`);
  log("p2p", `--- ${label} ---`, "dim");
  try {
    const out = await invoke("p2p_run", { action });
    if (out && out.trim()) log("p2p", out);
    // 授权/部署都可能要等一会儿，刷新一次看新状态
    await refreshP2p();
    log("p2p", `${label}完成`, "ok");
    status(`${label}完成`);
  } catch (e) {
    log("p2p", `${label}失败：${e}`, "err");
    status(`${label}失败`);
    await refreshP2p();
  } finally {
    busy(btn, false);
  }
}

// ==================== UU 本机修复 ====================
// 只在用户打开「UU 修复」栏时读取状态。开启/关闭都会触发 UAC；
// 这里不自动启动 UU、不读取账号、不改 hosts、不接管任何不属于工具箱的进程。

let uuLastStatus = null;
let uuActing = false;

function setUuNotice(notice) {
  const el = $("#uu-action-msg");
  if (!el) return;
  if (!notice || !notice.text) {
    el.textContent = "";
    delete el.dataset.tone;
    return;
  }
  el.textContent = notice.text;
  el.dataset.tone = notice.tone || "info";
}

function renderUu(kv) {
  if (!kv || typeof kv.UU_SUPPORTED === "undefined") return;
  uuLastStatus = kv;
  const view = uuView(kv);
  $("#uu-dot").className = `dot ${view.dotClass}`;
  $("#uu-state").textContent = view.stateText;
  $("#uu-status-meta").textContent = view.metaText;
  $("#uu-engine").textContent = view.engineText;
  $("#uu-mode").textContent = view.modeText;
  $("#uu-service").textContent = view.serviceText;
  $("#uu-service-meta").textContent = view.serviceMeta;
  $("#uu-driver").textContent = view.driverText;
  $("#uu-driver-meta").textContent = view.driverMeta;
  const toggle = $("#btn-uu-toggle");
  toggle.dataset.enabled = view.enabled ? "1" : "0";
  toggle.dataset.action = view.toggleAction;
  toggle.disabled = !view.supported || uuActing;
  toggle.setAttribute("aria-pressed", String(view.enabled));
  $("#uu-toggle-label").textContent = view.toggleLabel;
  $("#uu-toggle-icon").setAttribute("href", view.toggleIcon);
  if (!view.supported) $("#btn-uu-refresh").disabled = true;
}

async function refreshUu() {
  if (uuActing) return false;
  if (!isWindows) {
    const kv = { UU_SUPPORTED: "0", UU_STATE: "unsupported", UU_CODE: "unsupported" };
    renderUu(kv);
    setUuNotice(uuStatusNotice(kv));
    return true;
  }
  try {
    const out = await withTimeout(
      invoke("uu_status"),
      INVOKE_TIMEOUT_MS,
      "读取 UU 修复状态超时：请查看运行输出后重试"
    );
    const kv = parseKv(out);
    if (!kv.UU_SUPPORTED && !kv.UU_STATE) throw new Error("后台未返回 UU 状态字段");
    renderUu(kv);
    const notice = uuStatusNotice(kv);
    setUuNotice(notice);
    if (notice && notice.tone !== "info") log("uu", notice.text, notice.tone === "warn" ? "warn" : "err");
    return true;
  } catch (e) {
    const detail = String(e && e.message ? e.message : e);
    log("uu", `读取状态失败：${detail}`, "err");
    status("UU 修复状态读取失败");
    setUuNotice({ tone: "err", text: `读取状态失败：${detail}` });
    if (!uuLastStatus) {
      $("#uu-dot").className = "dot err";
      $("#uu-state").textContent = "状态读取失败";
      $("#uu-status-meta").textContent = "后台没有返回可用状态；请查看下方运行输出，然后点刷新重试。";
      $("#btn-uu-toggle").disabled = true;
      $("#uu-toggle-label").textContent = "状态不可用";
    }
    return false;
  }
}

async function uuToggle(btn) {
  if (uuActing || !uuLastStatus) return;
  const action = btn.dataset.action === "disable" ? "disable" : "enable";
  const label = action === "enable" ? "开启 UU 本机修复" : "关闭 UU 本机修复";
  const refreshBtn = $("#btn-uu-refresh");
  uuActing = true;
  busy(btn, true);
  refreshBtn.disabled = true;
  setUuNotice({
    tone: "info",
    text: `正在${label}。若弹出 Windows 用户账户控制（UAC），请选择“是”；等待期间不要重复点击。`,
  });
  log("uu", `--- ${label} ---`, "dim");
  status(`正在${label}…`);
  try {
    const out = await withTimeout(
      invoke(action === "enable" ? "uu_enable" : "uu_disable"),
      INVOKE_TIMEOUT_MS,
      `${label}超时（150 秒）：请检查 UAC 提示或下方运行输出`
    );
    log("uu", out && String(out).trim() ? String(out) : "（后台未返回文本）");
    const kv = parseKv(out);
    if (!kv.UU_ACTION) throw new Error("后台未返回 UU 操作结果");
    renderUu(kv);
    const notice = uuActionNotice(kv, action);
    setUuNotice(notice);
    const level = notice.tone === "ok" ? "ok" : notice.tone === "warn" ? "warn" : "err";
    if (notice.tone !== "info") log("uu", notice.text, level);
    status(notice.tone === "ok" ? `${label}完成` : notice.text);
  } catch (e) {
    const detail = String(e && e.message ? e.message : e);
    log("uu", `${label}失败：${detail}`, "err");
    setUuNotice({ tone: "err", text: `${label}失败：${detail}` });
    status(`${label}失败`);
  } finally {
    uuActing = false;
    busy(btn, false);
    refreshBtn.disabled = false;
    if (uuLastStatus) renderUu(uuLastStatus);
  }
}

// ==================== 事件绑定 ====================

$("#btn-detect").addEventListener("click", (e) => detectLinks(e.currentTarget));
$("#btn-probe").addEventListener("click", (e) => probeLinks(e.currentTarget));
$("#btn-split-start").addEventListener("click", (e) => startSplit(e.currentTarget));
$("#btn-split-stop").addEventListener("click", (e) => stopSplit(e.currentTarget));
$("#btn-download").addEventListener("click", (e) => runDownload(e.currentTarget));

// ---------- Steam 单入口：主控三键 ----------
$("#btn-steam-on").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "steam_enable", "一键直连 Steam")
);
$("#btn-steam-off").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "steam_disable", "关闭 Steam 直连")
);
$("#btn-steam-selfcheck").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "steam_test", "自检")
);

// t47：残留告警条（默认 hidden）——在容器上做事件委托，避免重复绑定
$("#steam-stale-bar").addEventListener("click", (e) => {
  if (e.target && e.target.id === "btn-steam-heal") steamHeal(e.target);
});

// ---------- 高级：CM 单通道（§4.6 明示保留的 cm_* 兼容命令，只动 cm-splitter） ----------
$("#btn-cm-enable").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "cm_enable", "单独开启 CM", { tag: "cm", channel: "cm", expect: "on" })
);
$("#btn-cm-disable").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "cm_disable", "单独关闭 CM", { tag: "cm", channel: "cm", expect: "off" })
);
$("#btn-cm-test").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "cm_test", "CM 测速", { tag: "cm" })
);

// ---------- 高级：下载通道 ----------
// 下载通道没有独立启停命令：开启/关闭都走总控（会同时确保/关闭社区与 CM），title 已写明。
$("#btn-dl-enable").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "steam_enable", "开启下载通道（经总控）", { tag: "dl" })
);
$("#btn-dl-disable").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "steam_disable", "关闭下载通道（经总控）", { tag: "dl" })
);
$("#btn-dl-select").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "steam_select_cdn", "CDN 选优", {
    tag: "dl",
    args: { host: null },
    logOpts: { skip: /^DL_HOST_\d+_/ },
    after: (kv) => renderCdnSelection(kv),
  })
);
$("#btn-dl-test").addEventListener("click", (e) => steamDownloadTest(e.currentTarget));
$("#btn-dl-unthrottle").addEventListener("click", (e) =>
  steamAction(e.currentTarget, "steam_unthrottle", "解除下载限速", { tag: "dl" })
);

// ---------- 日志 ----------
$("#btn-steam-log").addEventListener("click", () => openLog("steamone"));
// 高级区里按文件打开的按钮（download / cm / steam），不占 id
document.querySelectorAll("[data-open-log]").forEach((el) =>
  el.addEventListener("click", () => openLog(el.dataset.openLog))
);
// F21：主卡处于「状态异常」时，点标题直接展开高级区看各通道原因
$("#steam-state").addEventListener("click", () => {
  if ($("#steam-state").dataset.tier !== "error") return;
  const adv = $("#steam-advanced");
  if (!adv) return;
  adv.open = true;
  adv.scrollIntoView({ block: "nearest" });
});
$("#btn-clear-log").addEventListener("click", () => ($("#log-adapters").textContent = ""));
$("#btn-clear-steam-log").addEventListener("click", () => {
  $("#log-steam").textContent = "";
  log("steam", "合并日志已清空（只清界面，不动文件）", "dim", "ctl");
});
$("#btn-clear-p2p-log").addEventListener("click", () => ($("#log-p2p").textContent = ""));

// ---------- P2P 直连 ----------
$("#btn-p2p-probe").addEventListener("click", (e) => p2pProbe(e.currentTarget));
$("#btn-p2p-refresh").addEventListener("click", (e) => {
  busy(e.currentTarget, true);
  once("p2p-manual", async () => {
    await refreshP2p();
    status("P2P 状态已刷新");
  }).finally(() => busy(e.currentTarget, false));
});
$("#btn-p2p-dir").addEventListener("click", () => openLog("dir"));

// A · UDP 打洞
$("#btn-hole-start").addEventListener("click", (e) =>
  p2pAction(e.currentTarget, "hole-start", holeArgs(), "启动 A 通道", "HOLE_STATE")
);
$("#btn-hole-stop").addEventListener("click", (e) =>
  p2pAction(e.currentTarget, "hole-stop", {}, "停止 A 通道", "HOLE_STATE")
);
$("#btn-hole-copy").addEventListener("click", (e) => copyInvite(e.currentTarget));

// B · Cloudflare 中继
$("#btn-relay-start").addEventListener("click", (e) => {
  const worker = $("#relay-worker").value.trim();
  // 没填 Worker 也放行：后端会先看账号——没连 Cloudflare 就自动把浏览器拉起来，
  // 已连则提示去点「一键部署」。在这里拦下来反而让用户不知道下一步该干什么。
  p2pAction(
    e.currentTarget,
    "relay-start",
    { worker, room: $("#relay-room").value.trim() },
    "启动 B 通道",
    "RELAY_STATE"
  );
});
$("#btn-relay-stop").addEventListener("click", (e) =>
  p2pAction(e.currentTarget, "relay-stop", {}, "停止 B 通道", "RELAY_STATE")
);
$("#btn-relay-worker").addEventListener("click", (e) => showWorkerCode(e.currentTarget));

// C · 免费 TCP 隧道
$("#btn-tunnel-start").addEventListener("click", (e) =>
  p2pAction(
    e.currentTarget,
    "tunnel-start",
    {
      provider: $("#tunnel-provider").value,
      localPort: Number($("#tunnel-local-port").value) || 25565,
    },
    "启动 C 通道",
    "TUNNEL_STATE"
  )
);
$("#btn-tunnel-stop").addEventListener("click", (e) =>
  p2pAction(e.currentTarget, "tunnel-stop", {}, "停止 C 通道", "TUNNEL_STATE")
);
$("#btn-tunnel-list").addEventListener("click", (e) => listTunnels(e.currentTarget));
$("#btn-tunnel-install").addEventListener("click", (e) => installBore(e.currentTarget));

// B · Cloudflare 账号
$("#btn-cf-login").addEventListener("click", (e) =>
  cfAction(e.currentTarget, "cf-login", "登录 Cloudflare")
);
$("#btn-cf-deploy").addEventListener("click", (e) =>
  cfAction(e.currentTarget, "cf-deploy", "部署 Worker")
);

$$("[data-open-log]").forEach((b) =>
  b.addEventListener("click", () => openLog(b.dataset.openLog))
);

$("#btn-uu-toggle").addEventListener("click", (e) => uuToggle(e.currentTarget));
$("#btn-uu-refresh").addEventListener("click", async (e) => {
  const btn = e.currentTarget;
  if (inflight.has("uu")) return;
  busy(btn, true);
  try {
    await once("uu", async () => {
      const ok = await refreshUu();
      status(ok ? "UU 修复状态已读取" : "UU 修复状态读取失败");
    });
  } finally {
    busy(btn, false);
    if (uuLastStatus && !uuView(uuLastStatus).supported) btn.disabled = true;
  }
});
$("#btn-clear-uu-log").addEventListener("click", () => {
  $("#log-uu").textContent = "";
  status("已清空 UU 修复日志");
});

$("#btn-refresh-all").addEventListener("click", async () => {
  await once("manual", async () => {
    await refreshSplit();
    await refreshSteam();
    await refreshP2p();
    await refreshUu();
  });
  status("状态已刷新");
});

// ==================== t50：程序内更新 ====================
// 后端契约（lib.rs）：
//   check_update() -> {hasUpdate,current,latest,notes,publishedAt,htmlUrl,assets[],source}
//   install_update({assetUrl, expectedSha256}) -> 一句结果文案（下载 + 校验 + 启动安装器）
//   cancel_update()；update_progress() -> {downloaded,total,percent}（进度用轮询，不用事件）
// 视图细节都在 ./update.js 里，那边全程 textContent；这里只管流程与命令调用。
let updateInfo = null;
let updateChecking = false;
let updateDismissed = false;
let updatePoll = null;
let updatePollBusy = false;

async function showVersion() {
  const el = $("#app-version");
  if (!el) return;
  try {
    el.textContent = `v${await getVersion()}`;
  } catch {
    el.textContent = "v—";
  }
}

function startProgressPoll() {
  stopProgressPoll();
  updatePoll = setInterval(async () => {
    if (updatePollBusy) return;
    updatePollBusy = true;
    try {
      const p = await invoke("update_progress");
      renderProgress(document, p);
      // 后端在启动安装器后不再接受取消，按钮要立即反映真实能力。
      if (p && ["launching", "done"].includes(p.stage)) setModalBusy(document, true, false);
    } catch {
      /* 下载已结束或取消：下一轮 install_update 的返回值会给最终态 */
    } finally {
      updatePollBusy = false;
    }
  }, 200);
}

function stopProgressPoll() {
  if (updatePoll) {
    clearInterval(updatePoll);
    updatePoll = null;
  }
}

async function checkUpdate({ manual = false } = {}) {
  if (updateChecking) return;
  updateChecking = true;
  const btn = $("#btn-check-update");
  if (manual) {
    busy(btn, true);
    status("正在检查更新…");
  }
  try {
    // 手动点击总是绕过十分钟缓存；启动后的静默检查沿用缓存，节省 API 配额。
    const info = await withTimeout(
      manual ? invoke("check_update", { force: true }) : invoke("check_update"),
      25000,
      "检查更新超时（25 秒）"
    );
    updateInfo = info;
    if (info.hasUpdate && !updateDismissed) showBar(document, info);
    else hideBar(document);
    if (info.hasUpdate) {
      log("adapters", `发现新版本 v${info.latest}（当前 v${info.current}）`, "dim");
      if (manual) {
        status(`发现新版本 v${info.latest}（当前 v${info.current}）`);
        openUpdate();
      }
    } else {
      status(`已是最新版本 v${info.current}`);
    }
  } catch (e) {
    if (manual) status(`检查更新失败：${e}`);
    log("adapters", `检查更新失败：${e}`, "dim");
  } finally {
    updateChecking = false;
    if (manual) busy(btn, false);
  }
}

function openUpdate() {
  if (!updateInfo) return;
  const picked = openModal(document, updateInfo);
  if (!picked) {
    showMessage(document, "此版本暂未提供可自动安装的官方 x64 安装包，请前往 GitHub Releases 页面手动下载。", "warn");
  }
}

async function runInstall() {
  if (!updateInfo) return;
  const asset = selectedAsset(document, updateInfo.assets, updateInfo.latest);
  if (!asset) {
    showMessage(document, "未找到可自动安装的官方 x64 安装包（或 SHA-256 校验信息不完整），请前往 GitHub Releases 页面手动下载。", "err");
    return;
  }
  setModalBusy(document, true);
  renderProgress(document, {
    downloaded: 0,
    total: Number(asset.size) || 0,
    percent: 0,
    stage: "preparing",
    message: "正在准备下载官方安装包…",
  });
  showMessage(document, `将下载 ${asset.name}（${formatBytes(asset.size)}），校验通过后自动启动安装。`, "info");
  status(`正在更新 network-toolkit → v${updateInfo.latest}`);
  startProgressPoll();
  try {
    // 下载不设前端超时：大型安装包在慢网络下仍需完整下载并校验。
    const text = await invoke("install_update", { assetUrl: asset.url, expectedSha256: asset.digest });
    showMessage(document, String(text || "安装程序已启动，请按向导完成更新。"), "ok");
    renderProgress(document, { downloaded: asset.size || 0, total: asset.size || 0, percent: 100, stage: "launching", message: "安装程序已启动，network-toolkit 即将退出并完成更新…" });
    status("安装程序已启动，正在完成更新");
  } catch (e) {
    const text = String(e ?? "");
    // 「已取消」是用户主动操作，不是错误：按提示色显示，不改用红色
    if (text.includes("已取消")) {
      showMessage(document, text, "warn");
      renderProgress(document, { downloaded: 0, total: Number(asset.size) || 0, percent: 0, stage: "cancelled", message: "已取消更新，可随时重新下载。" });
      status("已取消更新");
    } else {
      showMessage(document, `更新失败：${text}`, "err");
      renderProgress(document, { downloaded: 0, total: Number(asset.size) || 0, percent: 0, stage: "error", message: "更新未完成，当前版本不受影响。" });
      status(`更新失败：${text}`);
    }
  } finally {
    stopProgressPoll();
    setModalBusy(document, false);
  }
}

function dismissUpdate() {
  if (!closeModal(document)) {
    status("更新进行中：请等待安装程序启动，或先取消更新");
  }
}

$("#btn-check-update").addEventListener("click", () => checkUpdate({ manual: true }));
$("#btn-update-open").addEventListener("click", openUpdate);
$("#btn-update-dismiss").addEventListener("click", () => {
  updateDismissed = true;
  hideBar(document);
  status("本次运行不再提示更新");
});
$("#btn-update-close").addEventListener("click", dismissUpdate);
$("#btn-update-later").addEventListener("click", dismissUpdate);
$("#btn-update-releases").addEventListener("click", async () => {
  if (!updateInfo) return;
  try {
    await invoke("open_release_page", { version: updateInfo.latest });
  } catch (e) {
    showMessage(document, `打开浏览器失败：${e}`, "err");
  }
});
$("#btn-update-install").addEventListener("click", runInstall);
$("#btn-update-cancel").addEventListener("click", async () => {
  const cancelBtn = $("#btn-update-cancel");
  cancelBtn.disabled = true;
  showMessage(document, "正在取消更新…", "warn");
  try {
    await invoke("cancel_update");
  } catch (e) {
    showMessage(document, `取消失败：${e}`, "err");
    if (!$("#update-modal").dataset.cancelable || $("#update-modal").dataset.cancelable === "1") {
      cancelBtn.disabled = false;
    }
  }
});
// 点遮罩关闭（点对话框内部不关）
$("#update-modal").addEventListener("click", (e) => {
  if (e.target === e.currentTarget) dismissUpdate();
});
// Esc 关闭
document.addEventListener("keydown", (e) => {
  if (e.key === "Escape") dismissUpdate();
});

// ==================== 防重入 ====================
// 状态查询要起 PowerShell 进程（0.3~2s）。若上一次还没回来就再发一次，
// 命令会排队堆积，界面表现为「未响应」。这里保证同一类查询同时只有一个在跑。

async function once(key, fn) {
  if (inflight.has(key)) return;
  inflight.add(key);
  try {
    await fn();
  } finally {
    inflight.delete(key);
  }
}

// ==================== 启动 ====================

(async function init() {
  log("adapters", `平台：${isWindows ? "Windows" : "macOS / Unix"}`, "dim");
  // t51：启动阶段不发起任何查询——loadPlatform 里的 caddy 探测也可能起子进程，
  // 链路枚举、三项状态全部延后到「用户第一次交互 / 切到对应页签」。
  status("就绪（空闲，按需加载）");

  // t50：版本号来自 tauri.conf.json（getVersion），不手写，避免发版漏改。
  await showVersion();
  // 静默检查：启动 3 秒后一次，且只在「窗口可见 + 在前台」时发——窗口最小化或
  // 在后台时不打网络、不起子进程（t51 的空闲策略对更新检查同样适用）。
  setTimeout(() => {
    if (document.visibilityState !== "visible" || !windowFocused) return;
    checkUpdate();
  }, 3000);

  // 状态轮询：只在「用户交互过 + 当前页签可见 + 窗口在前台/未最小化」时才真正 invoke；
  // 切走页签 / 最小化 / 失焦时定时器空转，不启动任何子进程。
  setInterval(() => {
    if (pollsAllowed() && currentPane() === "adapters") once("split", refreshSplit);
  }, 8000);
  // t59（F44）：Steam 页改为串行自排程（scheduleSteamPoll），不再用固定 15 s 定时器——
  // 后端 status 19–24 s 时定时器只会反复触发、日志刷超时，stale 反而刷不出来。
  // P2P 三条通道的变化比别的快（打洞几秒内就可能连通），轮询密一点
  setInterval(() => {
    if (pollsAllowed() && currentPane() === "p2p") once("p2p", refreshP2p);
  }, 4000);
  // t51：空闲刷新——不在 Steam 页时，若最近状态确认全部未启用，最多 60s 做一次
  // 纯内存级 steam_status（hosts 无 marker 时只读文件、毫秒返回、零子进程）。
  setInterval(() => {
    if (!pollsAllowed() || currentPane() === "steam") return;
    if (!lastSteamStatus || steamAnyEnabled(lastSteamStatus)) return;
    once("steam", refreshSteam);
  }, STEAM_POLL_IDLE_MS);
  // t59：若启动时就停在 Steam 页（或页签状态被恢复），立刻进入串行轮询
  scheduleSteamPoll();
})();
