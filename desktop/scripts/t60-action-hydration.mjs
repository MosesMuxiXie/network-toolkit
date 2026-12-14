// t60：一键直连返回后的「真实状态水合」回归。
// 覆盖两个真实故障：
//   1. 动作 KV 已包含逐通道明细，但旧前端把四个卡片一律伪造成已就绪、详情为空；
//   2. 收尾的 status 与动作 KV 同为 ok 时被提前 return 丢弃，主卡永久停在
//      「动作已返回，正在刷新状态…」，卡片详情一直显示占位「—」。
// 运行：node scripts/t60-action-hydration.mjs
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
  const m = src.match(new RegExp(`(?:async )?function ${name}\\([\\s\\S]*?\\) \\{[\\s\\S]*?\\n\\}`));
  if (!m) throw new Error(`未找到函数 ${name}`);
  return m[0];
}

const parser = new Function(
  "renderSteam",
  "paintMainCard",
  "steamFromActionKV",
  "clipText",
  `
  ${sliceFn("applyActionVerdict")}
  return { applyActionVerdict };
  `
);
const statusApi = new Function(
  `
  ${sliceFn("asChannel")}
  ${sliceFn("legacyCommunity")}
  ${sliceFn("firstErrorChannel")}
  ${sliceFn("clipText")}
  ${sliceFn("channelsOf")}
  ${sliceFn("statusMainView")}
  ${sliceFn("correctSteamFromStatus")}
  ${sliceFn("statusIsRunning")}
  ${sliceFn("steamOpSettled")}
  ${sliceFn("statusMainView")}
  ${sliceFn("actionPreviewChannel")}
  ${sliceFn("steamFromActionKV")}
  const FUNCTIONAL_CHANNELS = ["community", "cm", "download"];
  const CH_LABEL = { community: "社区/商店", cm: "在线 CM", download: "下载通道", bond: "带宽叠加" };
  return { statusMainView, correctSteamFromStatus, steamFromActionKV, steamOpSettled };
  `
);
const api = statusApi();

// 取自真实 SteamOne.ps1 -Action enable 的终态键与中文值（只截保留回归需要的行）。
const enableKv = {
  STEAM_ACTION: "enable",
  STEAM_CODE: "ok",
  STEAM_ENABLED: "1",
  STEAM_REQ: "3",
  STEAM_READY: "3",
  STEAM_PARTIAL: "0",
  STEAM_ADMIN: "1",
  STEAM_STALE: "0",
  STEAM_HOSTS_COMMUNITY: "1",
  STEAM_HOSTS_CM: "1",
  STEAM_HOSTS_DOWNLOAD: "1",
  CH_COMMUNITY_ENABLED: "1",
  CH_COMMUNITY_DETAIL: "Caddy 运行中，443 已监听，hosts 已指向 127.0.0.1",
  CH_COMMUNITY_ERR: "",
  CH_CM_ENABLED: "1",
  CH_CM_PID: "27884",
  CH_CM_LISTENERS: "528",
  CH_CM_DETAIL: "中继运行中，528 个监听",
  CH_CM_ERR: "",
  CH_DL_ENABLED: "1",
  CH_DL_PID: "37752",
  CH_DL_LISTENERS: "16",
  CH_DL_MAPPED: "8",
  CH_DL_DETAIL: "中继运行中，16 个监听 / 8 个映射",
  CH_DL_ERR: "",
  CH_DL_PROXY: "127.0.0.1:7897",
  CH_BOND_ENABLED: "0",
  CH_BOND_LINKS: "1",
  CH_BOND_LINK_NAMES: "Wi-Fi",
  CH_BOND_DETAIL: "1 条链路，单连接不能叠加",
  CH_BOND_ERR: "",
  STEAM_HINT: "下载通道生效需彻底退出 Steam 再启动",
};

const preview = api.steamFromActionKV(enableKv, true);
ok("动作 KV：总控启用", preview.enabled === true && preview.partial === false && preview.err === "");
ok("动作 KV：社区卡片带真实明细", preview.community.enabled === true && preview.community.detail === enableKv.CH_COMMUNITY_DETAIL);
ok("动作 KV：CM 卡片带真实明细", preview.cm.enabled === true && preview.cm.detail === enableKv.CH_CM_DETAIL);
ok("动作 KV：下载卡片带真实明细", preview.download.enabled === true && preview.download.detail === enableKv.CH_DL_DETAIL);
ok("动作 KV：叠加不是一键直连的一部分，保持未开启", preview.bond.enabled === false && preview.bond.detail === enableKv.CH_BOND_DETAIL);
ok("动作 KV：保留本地代理告警数据", preview.dlProxy === "127.0.0.1:7897");

const disabledKv = {
  STEAM_CODE: "ok",
  STEAM_ENABLED: "0",
  STEAM_PARTIAL: "0",
  CH_COMMUNITY_ENABLED: "0",
  CH_COMMUNITY_DETAIL: "未启用（Caddy 未运行，hosts 无社区块）",
  CH_CM_ENABLED: "0",
  CH_CM_DETAIL: "未启用（无监听，hosts 无 CM 块）",
  CH_DL_ENABLED: "0",
  CH_DL_DETAIL: "未启用（无监听，hosts 无下载块）",
  CH_BOND_ENABLED: "0",
  CH_BOND_DETAIL: "1 条链路，单连接不能叠加",
};
const off = api.steamFromActionKV(disabledKv, false);
ok("关闭 KV：总控关闭", off.enabled === false);
ok("关闭 KV：三张功能卡都未开启", [off.community, off.cm, off.download].every((c) => c.enabled === false));
ok("关闭 KV：社区明细为未启用原因", off.community.detail.startsWith("未启用"));
ok("关闭 KV：叠加仍为未开启", off.bond.enabled === false);

const legacy = api.steamFromActionKV({ STEAM_CODE: "ok", STEAM_ENABLED: "1" }, true);
ok("旧后端退回估算：三通道按方向就绪", [legacy.community, legacy.cm, legacy.download].every((c) => c.enabled === true));
ok("旧后端缺字段：叠加不得虚报已就绪", legacy.bond.enabled === false);
const legacyOff = api.steamFromActionKV({ STEAM_CODE: "ok", STEAM_ENABLED: "0" }, false);
ok("旧后端关闭：三通道都关闭", [legacyOff.community, legacyOff.cm, legacyOff.download].every((c) => c.enabled === false));

const staleKv = { STEAM_CODE: "partial", STEAM_ENABLED: "1", STEAM_STALE: "1", STEAM_STALE_CHANNELS: "cm,download" };
const stalePreview = api.steamFromActionKV(staleKv, true);
ok("残留通道 KV 转为数组", stalePreview.stale === true && stalePreview.staleChannels.join(",") === "cm,download");

// renderSteam 的直接消费：动作返回瞬间不再写占位「—」。
let painted = null;
let paintedMain = null;
const verdictApi = parser(
  (st) => { painted = st; },
  (...args) => { paintedMain = args; },
  api.steamFromActionKV,
  (s, n = 42) => String(s).slice(0, n)
);
ok("applyActionVerdict ok 分支接回执行", verdictApi.applyActionVerdict("steam_enable", enableKv) === "ok");
ok("动作返回同帧即渲染真实 KV 快照", painted && painted.cm.detail === enableKv.CH_CM_DETAIL && painted.bond.enabled === false);
ok("动作返回同帧不伪造部分/错误主卡", paintedMain === null);

// 同态收尾不再丢真实 status：这是「动作已返回，正在刷新状态…」卡死的直接原因。
let rendered = null;
let logs = [];
const state = { dataset: { tier: "ok" }, textContent: "已直连" };
const hydrate = new Function(
  "$",
  "renderSteam",
  "log",
  `
  ${sliceFn("asChannel")}
  ${sliceFn("legacyCommunity")}
  ${sliceFn("firstErrorChannel")}
  ${sliceFn("clipText")}
  ${sliceFn("channelsOf")}
  ${sliceFn("statusMainView")}
  ${sliceFn("correctSteamFromStatus")}
  const FUNCTIONAL_CHANNELS = ["community", "cm", "download"];
  const CH_LABEL = { community: "社区/商店", cm: "在线 CM", download: "下载通道", bond: "带宽叠加" };
  return { correctSteamFromStatus };
  `
)(() => state, (st) => {
  rendered = st;
  state.dataset.tier = st.enabled ? "ok" : st.partial ? "partial" : "off";
}, (...args) => logs.push(args));

const actual = {
  enabled: true,
  partial: false,
  err: "",
  community: { enabled: true, detail: enableKv.CH_COMMUNITY_DETAIL, error: "" },
  cm: { enabled: true, detail: enableKv.CH_CM_DETAIL, error: "" },
  download: { enabled: true, detail: enableKv.CH_DL_DETAIL, error: "" },
  bond: { enabled: false, detail: enableKv.CH_BOND_DETAIL, error: "" },
  dlProxy: "127.0.0.1:7897",
};
hydrate.correctSteamFromStatus(actual, "ok");
ok("同态 ok 收尾仍渲染真实 status（清掉刷新中/占位）", rendered === actual);
ok("同态水合不重复写校正日志", logs.length === 0);
ok("真实 status：总览判为 ok", api.statusMainView(actual).tier === "ok");

rendered = null;
logs = [];
const partialDrift = { ...actual, enabled: false, partial: true, cm: { enabled: false, detail: "", error: "中继未就绪" } };
hydrate.correctSteamFromStatus(partialDrift, "ok");
ok("动作已确认 ok：后台 status 回退成 partial 时仍拒绝覆盖", rendered === null);
ok("拒绝回退会留下校正日志", logs.some((l) => String(l[1]).includes("后台校正被跳过")));

rendered = null;
logs = [];
state.dataset.tier = "partial";
hydrate.correctSteamFromStatus(actual, "partial");
ok("动作 partial、随后 status 已 ok：允许升级为 ok", rendered === actual);
ok("跨档校正写日志", logs.some((l) => String(l[1]).includes("后台校正：已直连")));

rendered = null;
logs = [];
hydrate.correctSteamFromStatus({ ...actual, enabled: true, cm: { enabled: false, detail: "", error: "" } }, "ok");
ok("总控 enabled=true 时以总控为准（不再按通道数量误判 partial）", api.statusMainView({ ...actual, cm: { enabled: false, detail: "", error: "" } }).tier === "ok");

ok("源码：applyActionVerdict 不再伪造四张已就绪卡", !src.includes('community: { enabled: on, detail: "", error: "" }'));
ok("源码：收尾保留动作成功不得回退的保护", sliceFn("correctSteamFromStatus").includes('verdict === "ok" && view.tier !== "ok"'));

console.log(`\nRESULT ${fail === 0 ? "PASS" : "FAIL"} pass=${pass} fail=${fail}`);
process.exit(fail === 0 ? 0 : 1);
