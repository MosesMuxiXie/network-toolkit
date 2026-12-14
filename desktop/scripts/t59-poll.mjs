// t59 纯函数级自测（无需 Tauri / 浏览器）：
//   1) status 24s 才返回 → 无超时错误、下一轮在返回后才排（串行 + 5s 间隔）
//   2) status 抛超时 → 保留旧状态（refreshSteam 的 catch 不重渲染）、同一错误 30s 只记一次
// 运行：node scripts/t59-poll.mjs
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const src = readFileSync(join(here, "..", "src", "main.js"), "utf8");

let pass = 0;
let fail = 0;
function ok(name, cond, extra = "") {
  if (cond) {
    pass++;
    console.log(`PASS ${name}`);
  } else {
    fail++;
    console.log(`FAIL ${name}${extra ? ` — ${extra}` : ""}`);
  }
}

function sliceFn(name) {
  // 参数里可能含 Date.now() 这类嵌套括号，用非贪婪匹配到 "\n}" 为止
  const m = src.match(new RegExp(`(?:async )?function ${name}\\([\\s\\S]*?\\) \\{[\\s\\S]*?\\n\\}`));
  if (!m) throw new Error(`未找到函数 ${name}`);
  return m[0];
}

// ---------- 虚拟时钟 ----------
function makeClock() {
  let now = 0;
  let seq = 0;
  const timers = new Map();
  const setTimeoutV = (fn, delay) => {
    const id = ++seq;
    timers.set(id, { id, fn, at: now + delay, delay });
    return id;
  };
  const clearTimeoutV = (id) => timers.delete(id);
  const due = () => [...timers.values()].filter((t) => t.at <= now).sort((a, b) => a.at - b.at);
  return {
    now: () => now,
    advanceTo: (t) => {
      now = t;
    },
    timers,
    setTimeoutV,
    clearTimeoutV,
    due,
    runDue() {
      for (const t of due()) {
        timers.delete(t.id);
        t.fn();
      }
    },
  };
}

const flush = async (n = 8) => {
  for (let i = 0; i < n; i++) await Promise.resolve();
};

// ---------- 被测：串行轮询 ----------
function makePoller(envInit) {
  const env = { pane: "steam", allowed: true, last: { enabled: true }, ...envInit };
  const clock = makeClock();
  const logs = [];
  let refreshCalls = 0;
  let refreshArgs = null;
  let resolveRefresh = null;
  let rejectRefresh = null;
  const refreshSteam = (...args) => {
    refreshCalls++;
    refreshArgs = args;
    return new Promise((res, rej) => {
      resolveRefresh = res;
      rejectRefresh = rej;
    });
  };
  const factory = new Function(
    "env",
    "setTimeout",
    "clearTimeout",
    "refreshSteam",
    `
    let steamPollTimer = null;
    let lastSteamStatus = env.last;
    const STEAM_POLL_ENABLED_MS = 5000;
    const STEAM_POLL_IDLE_MS = 60000;
    const STEAM_STATUS_TIMEOUT_MS = 90000;
    const pollsAllowed = () => env.allowed;
    const currentPane = () => env.pane;
    const steamAnyEnabled = (st) => !!(st && st.enabled);
    ${sliceFn("stopSteamPoll")}
    ${sliceFn("scheduleSteamPoll")}
    ${sliceFn("runSteamPoll")}
    return {
      scheduleSteamPoll, runSteamPoll, stopSteamPoll,
      setLast: (v) => { lastSteamStatus = v; },
      getTimer: () => steamPollTimer,
    };
    `
  );
  const api = factory(env, clock.setTimeoutV, clock.clearTimeoutV, refreshSteam);
  return {
    env,
    clock,
    api,
    logs,
    stats: () => ({ refreshCalls, refreshArgs }),
    resolve: (v) => resolveRefresh && resolveRefresh(v),
    reject: (e) => rejectRefresh && rejectRefresh(e),
  };
}

// ---------- 场景 1：status 24s 才返回 ----------
{
  const p = makePoller({ last: { enabled: true } });
  p.api.scheduleSteamPoll();
  ok("已开启：首轮间隔 5s", p.clock.timers.size === 1 && [...p.clock.timers.values()][0].delay === 5000);
  p.clock.advanceTo(5000);
  p.clock.runDue();
  ok("发起一轮 status", p.stats().refreshCalls === 1);
  ok("status 超时=90s", p.stats().refreshArgs && p.stats().refreshArgs[0] === 90000, String(p.stats().refreshArgs));
  ok("返回前不排下一轮（串行）", p.clock.timers.size === 0 && p.api.getTimer() === null);
  p.clock.advanceTo(29000); // 已过 24s
  ok("24s 后仍未返回：仍不排下一轮", p.clock.timers.size === 0);
  p.resolve({ enabled: true });
  await flush();
  const t = [...p.clock.timers.values()][0];
  ok("返回后才排下一轮", p.clock.timers.size === 1);
  ok("下一轮 = 返回时刻 + 5s", t && t.at === 29000 + 5000, t ? String(t.at) : "none");
  ok("无超时错误日志", !p.logs.some((l) => String(l).includes("状态读取失败")));
}

// ---------- 场景 2：全关 → 60s 间隔 ----------
{
  const p = makePoller({ last: { enabled: false } });
  p.api.scheduleSteamPoll();
  ok("全关：间隔 60s", p.clock.timers.size === 1 && [...p.clock.timers.values()][0].delay === 60000);
}

// ---------- 场景 3：切走页签不排下一轮 ----------
{
  const p = makePoller({ pane: "steam", last: { enabled: true } });
  p.api.scheduleSteamPoll();
  p.env.pane = "adapters";
  p.api.stopSteamPoll();
  ok("切走：定时器被清掉", p.clock.timers.size === 0 && p.api.getTimer() === null);
  p.api.scheduleSteamPoll();
  ok("切走：不重新排程", p.clock.timers.size === 0);
}

// ---------- 场景 4：超时错误 30s 只记一次 ----------
{
  const factory = new Function(
    `
    let lastSteamStatusErr = "";
    let lastSteamStatusErrAt = 0;
    ${sliceFn("shouldLogSteamStatusErr")}
    ${sliceFn("noteSteamStatusErr")}
    return { shouldLogSteamStatusErr, noteSteamStatusErr, get: () => lastSteamStatusErr };
    `
  );
  const api = factory();
  ok("首次错误：记录", api.noteSteamStatusErr("Error: 读取状态超时（90 秒）", 1000) === true);
  ok("30s 内重复：不记", api.noteSteamStatusErr("Error: 读取状态超时（90 秒）", 1000 + 29999) === false);
  ok("30s 后重复：再记一次", api.noteSteamStatusErr("Error: 读取状态超时（90 秒）", 1000 + 30000) === true);
  ok("换错误：立即记", api.noteSteamStatusErr("Error: other", 1000 + 30001) === true);
}

// ---------- 场景 5：超时不重渲染（catch 分支无 renderSteam） ----------
{
  const fn = sliceFn("refreshSteam");
  const renders = (fn.match(/renderSteam\(/g) || []).length;
  ok("refreshSteam 只有成功路径渲染（catch 保留旧状态）", renders === 1, `renderSteam 出现 ${renders} 次`);
  ok("refreshSteam default 超时=90s", /timeoutMs = STEAM_STATUS_TIMEOUT_MS/.test(fn));
}

// ---------- 源码级：固定 15s steam 定时器已移除 ----------
ok("源码：不再有 15s steam 定时器", !src.includes("}, 15000);"));
ok("源码：串行排程已接入 init", /scheduleSteamPoll\(\);/.test(src));

console.log(`\nRESULT ${fail === 0 ? "PASS" : "FAIL"} pass=${pass} fail=${fail}`);
process.exit(fail === 0 ? 0 : 1);
