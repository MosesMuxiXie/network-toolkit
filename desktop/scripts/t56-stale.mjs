// t56 纯函数级自测（无需 Tauri / 浏览器）：从 src/main.js 抽取状态机函数，
// 在桩 DOM 上验证「heal 成功 → 条立即消失」「healing/失败态文案同源」「轮询分档」。
// 运行：node scripts/t56-stale.mjs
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

// 取顶层函数（函数体内部的闭括号都带缩进，因此首个行首 "}" 即函数结尾）
function sliceFn(name) {
  const m = src.match(new RegExp(`function ${name}\\([^)]*\\) \\{[\\s\\S]*?\\n\\}`));
  if (!m) throw new Error(`未找到函数 ${name}`);
  return m[0];
}

const fnText = ["renderHealButton", "healSucceeded", "clearStaleLocally", "renderStaleBar"]
  .map(sliceFn)
  .join("\n\n");

// 桩 DOM：只实现被引用的三个节点
function makeDom() {
  const els = {
    "#btn-steam-heal": { disabled: false, textContent: "一键修复" },
    "#steam-stale-bar": { hidden: true },
    "#steam-stale-text": { textContent: "" },
  };
  return { els, $: (sel) => els[sel] || null };
}

function makeState() {
  const dom = makeDom();
  const factory = new Function(
    "$",
    `
    let steamHealing = false;
    let lastSteamStatus = null;
    const STALE_LABEL = { community: "社区", cm: "在线", download: "下载" };
    const renderSteam = (st) => renderStaleBar(st);
    ${fnText}
    return {
      setHealing: (v) => { steamHealing = v; },
      getHealing: () => steamHealing,
      setLast: (v) => { lastSteamStatus = v; },
      getLast: () => lastSteamStatus,
      renderStaleBar, renderHealButton, healSucceeded, clearStaleLocally,
    };
    `
  );
  return { dom, api: factory(dom.$) };
}

// 1) 条可见 + 未修复 → 按钮是「重试修复」，不是「一键修复」
{
  const { dom, api } = makeState();
  api.renderStaleBar({ stale: true, staleChannels: ["community", "cm"] });
  ok("stale 可见：条显示", dom.els["#steam-stale-bar"].hidden === false);
  ok("stale 可见：文案含通道名", dom.els["#steam-stale-text"].textContent.includes("社区、在线"));
  ok("stale 可见：按钮=重试修复", dom.els["#btn-steam-heal"].textContent === "重试修复", dom.els["#btn-steam-heal"].textContent);
  ok("stale 可见：按钮可点", dom.els["#btn-steam-heal"].disabled === false);
}

// 2) heal 进行中 → 「正在修复…」且禁用（条仍可见）
{
  const { dom, api } = makeState();
  api.renderStaleBar({ stale: true, staleChannels: ["download"] });
  api.setHealing(true);
  api.renderHealButton();
  ok("healing：按钮=正在修复…", dom.els["#btn-steam-heal"].textContent === "正在修复…");
  ok("healing：按钮禁用", dom.els["#btn-steam-heal"].disabled === true);
  ok("healing：条仍在", dom.els["#steam-stale-bar"].hidden === false);
}

// 3) heal 成功判定（兼容 STEAM_CODE=ok）
ok("healSucceeded STEAM_HEALED=1", apiHeal({ STEAM_HEALED: "1" }) === true);
ok("healSucceeded STEAM_CODE=ok", apiHeal({ STEAM_CODE: "ok" }) === true);
ok("healSucceeded STEAM_HEALED=0", apiHeal({ STEAM_HEALED: "0" }) === false);
ok("healSucceeded STEAM_CODE=error", apiHeal({ STEAM_CODE: "error" }) === false);
ok("healSucceeded null", apiHeal(null) === false);
function apiHeal(kv) {
  return makeState().api.healSucceeded(kv);
}

// 4) heal 返回成功 → 调 clearStaleLocally 后条立即隐藏、按钮回「一键修复」、lastSteamStatus 翻面
{
  const { dom, api } = makeState();
  api.setLast({ stale: true, staleChannels: ["cm"], enabled: true });
  api.renderStaleBar(api.getLast());
  ok("成功前：条可见", dom.els["#steam-stale-bar"].hidden === false);
  api.clearStaleLocally();
  ok("成功即隐藏：条立即 hidden", dom.els["#steam-stale-bar"].hidden === true);
  ok("成功即翻面：stale=false", api.getLast().stale === false);
  ok("成功即清空：staleChannels=[]", Array.isArray(api.getLast().staleChannels) && api.getLast().staleChannels.length === 0);
  ok("成功即回态：按钮=一键修复", dom.els["#btn-steam-heal"].textContent === "一键修复");
}

// 5) 失败（HEALED=0）→ 条保留、按钮不回退「一键修复」
{
  const { dom, api } = makeState();
  api.renderStaleBar({ stale: true, staleChannels: ["community"] });
  api.setHealing(true);
  api.renderHealButton();
  api.setHealing(false);
  api.renderHealButton();
  ok("失败：条保留", dom.els["#steam-stale-bar"].hidden === false);
  ok("失败：按钮=重试修复", dom.els["#btn-steam-heal"].textContent === "重试修复");
}

// 6) 源码级：不再有「无条件写回一键修复」；轮询分档常量存在且被使用
ok("源码：heal 内无无条件写回一键修复", !src.includes('btn.textContent = "一键修复"'));
// t59 起分档常量改名为 STEAM_POLL_IDLE_MS / STEAM_POLL_ENABLED_MS
ok("源码：轮询分档常量", src.includes("STEAM_POLL_IDLE_MS = 60000"));
ok("源码：空闲定时器使用分档常量", /}, STEAM_POLL_IDLE_MS\);/.test(src));

console.log(`\nRESULT ${fail === 0 ? "PASS" : "FAIL"} pass=${pass} fail=${fail}`);
process.exit(fail === 0 ? 0 : 1);
