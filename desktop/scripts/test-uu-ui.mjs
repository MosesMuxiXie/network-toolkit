// UU 本机修复前端投影的纯函数验收（不启动浏览器、不触碰系统服务）。
// 运行：node scripts/test-uu-ui.mjs

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { uuView, uuActionNotice, uuStatusNotice } from "../src/uu.js";

const here = path.dirname(fileURLToPath(import.meta.url));
const desktop = path.resolve(here, "..");
const html = fs.readFileSync(path.join(desktop, "index.html"), "utf8");
const main = fs.readFileSync(path.join(desktop, "src", "main.js"), "utf8");

let pass = 0;
let fail = 0;
function ok(name, cond, extra = "") {
  if (cond) {
    pass++;
    console.log(`PASS ${name}`);
  } else {
    fail++;
    console.log(`FAIL ${name}${extra ? " — " + extra : ""}`);
  }
}

const off = {
  UU_ACTION: "status",
  UU_OK: "1",
  UU_SUPPORTED: "1",
  UU_ADMIN: "0",
  UU_ENABLED: "0",
  UU_SERVICE: "absent",
  UU_PROCESS: "0",
  UU_PROCESS_OWNED: "0",
  UU_DRIVER: "0",
  UU_DRIVER_OWNED: "0",
  UU_INSTALLED: "0",
  UU_STATE: "off",
  UU_CODE: "ok",
};

const offView = uuView(off);
ok("关闭态显示可开启", offView.supported && !offView.enabled && offView.toggleAction === "enable");
ok("关闭态文案", offView.stateText.includes("未开启") && offView.toggleLabel === "开启本机修复");
ok("关闭态不误报驱动", offView.driverText.includes("未运行") && offView.dotClass === "off");
ok("关闭态展示默认引擎和模式", offView.engineText.includes("rc3") && offView.modeText.includes("--wrong-chksum"));
ok("健康状态无需警示", uuStatusNotice(off) === null);

const ready = {
  ...off,
  UU_ENABLED: "1",
  UU_SERVICE: "running",
  UU_PROCESS: "1",
  UU_PROCESS_OWNED: "1",
  UU_DRIVER: "1",
  UU_DRIVER_OWNED: "1",
  UU_INSTALLED: "1",
  UU_STATE: "ready",
};
const readyView = uuView(ready);
ok("运行态可关闭", readyView.enabled && readyView.toggleAction === "disable" && readyView.dotClass === "on");
ok("运行态显示服务与驱动", readyView.stateText.includes("已开启") && readyView.driverText.includes("正在运行"));
ok("运行态区分自有进程和自有驱动", readyView.processText.includes("本工具引擎") && readyView.driverMeta.includes("卸载自有驱动"));
ok("运行态按钮图标切换", readyView.toggleIcon === "#i-stop");
ok("运行态仍声明不代替登录验证", readyView.metaText.includes("不代替账号登录验证"));

const degraded = {
  ...off,
  UU_SERVICE: "stopped",
  UU_INSTALLED: "1",
  UU_STATE: "degraded",
  UU_CODE: "degraded",
};
const degradedView = uuView(degraded);
ok("残留服务显示异常", degradedView.degraded && !degradedView.enabled && degradedView.dotClass === "err");
ok("异常态用关闭动作清理", degradedView.toggleAction === "disable" && degradedView.toggleLabel.includes("清理并关闭"));
ok("异常态给出恢复提示", (uuStatusNotice(degraded) || {}).tone === "warn");

const orphanDriver = {
  ...off,
  UU_DRIVER: "1",
  UU_DRIVER_OWNED: "1",
  UU_STATE: "degraded",
  UU_CODE: "degraded",
};
const orphanDriverView = uuView(orphanDriver);
ok("无服务但自有驱动残留时判为异常并可清理", orphanDriverView.degraded && orphanDriverView.toggleAction === "disable" && orphanDriverView.driverText.includes("待清理"));

const foreignDriver = {
  ...off,
  UU_DRIVER: "1",
  UU_DRIVER_OWNED: "0",
};
const foreignDriverView = uuView(foreignDriver);
ok("不把其他程序的 WinDivert 误报为本工具已开启", !foreignDriverView.enabled && foreignDriverView.dotClass === "off");
ok("不把其他程序的 WinDivert 当作清理目标", foreignDriverView.driverText.includes("其他程序加载") && foreignDriverView.driverMeta.includes("不会停止"));

const foreignProcess = { ...off, UU_PROCESS: "1", UU_PROCESS_OWNED: "0" };
ok("不把其他 goodbyedpi 进程误报为本工具引擎", uuView(foreignProcess).processMeta.includes("不会结束"));

const unsupported = { UU_SUPPORTED: "0", UU_STATE: "unsupported", UU_CODE: "unsupported" };
const unsupportedView = uuView(unsupported);
ok("非支持平台禁用开关", !unsupportedView.supported && unsupportedView.toggleLabel === "当前平台不支持");
ok("非支持平台不宣称已修复", unsupportedView.dotClass === "err" && !unsupportedView.enabled);
ok("非支持平台保留说明", (uuStatusNotice(unsupported) || {}).tone === "info");

const cancelled = uuActionNotice({ ...off, UU_OK: "0", UU_CODE: "cancelled" }, "enable");
ok("UAC 取消给出明确提示", cancelled.tone === "err" && cancelled.text.includes("UAC"));
const verifyFailed = uuActionNotice({ ...off, UU_OK: "0", UU_CODE: "verify_failed" }, "enable");
ok("启动未就绪不误报成功", verifyFailed.tone === "err" && verifyFailed.text.includes("没有开启修复"));
const firstEnable = uuActionNotice({ ...off, UU_ACTION: "enable", UU_OK: "1", UU_ENABLED: "1", UU_STATE: "ready", UU_CODE: "ok" }, "enable");
ok("首次开启提醒手动重开 UU", firstEnable.tone === "ok" && firstEnable.text.includes("手动验证"));
const alreadyOn = uuActionNotice({ ...ready, UU_ACTION: "enable", UU_OK: "1", UU_CODE: "already_on" }, "enable");
ok("重复开启幂等", alreadyOn.tone === "ok" && alreadyOn.text.includes("无需重复"));
const oddEnable = uuActionNotice({ ...off, UU_ACTION: "enable", UU_OK: "1", UU_CODE: "ok" }, "enable");
ok("语义不一致时不宣布成功", oddEnable.tone === "warn");
const disabled = uuActionNotice({ ...off, UU_ACTION: "disable", UU_OK: "1", UU_CODE: "ok" }, "disable");
ok("关闭后确认清理服务与自有驱动", disabled.tone === "ok" && disabled.text.includes("原始网络设置") && disabled.text.includes("自有驱动"));
const disableShared = uuActionNotice({ ...off, UU_ACTION: "disable", UU_OK: "1", UU_CODE: "ok", UU_DRIVER: "1", UU_DRIVER_OWNED: "1", UU_PROCESS: "1", UU_PROCESS_OWNED: "0" }, "disable");
ok("驱动被其他进程占用时不误报完全卸载", disableShared.tone === "warn" && disableShared.text.includes("仍被其他进程占用"));
const alreadyOff = uuActionNotice({ ...off, UU_ACTION: "disable", UU_OK: "1", UU_CODE: "already_off" }, "disable");
ok("重复关闭幂等", alreadyOff.tone === "ok" && alreadyOff.text.includes("原本未开启"));
const unknown = uuActionNotice({ ...off, UU_OK: "0", UU_CODE: "unexpected", UU_ERROR: "detail" }, "enable");
ok("未知错误提示查看运行输出", unknown.tone === "err" && unknown.text.includes("运行输出"));

ok("新增独立 UU 标签", html.includes('id="tab-uu"') && html.includes('data-tab="uu"') && html.includes('aria-controls="pane-uu"'));
ok("新增独立 UU 面板与开关", html.includes('id="pane-uu"') && html.includes('id="btn-uu-toggle"') && html.includes('id="btn-uu-refresh"'));
ok("面板包含六条边界说明", (html.match(/class="uu-limits-grid"/g) || []).length === 1 && (html.slice(html.indexOf('id="pane-uu"'), html.indexOf("</main>")).match(/<article>/g) || []).length === 6);
ok("面板说明覆盖关键限制", ["9 个", "SNI", "UAC", "不保证", "不会自动", "先关闭"].every((text) => html.includes(text)));
ok("存在 UU 专属日志区", html.includes('id="log-uu"') && main.includes('uu: "#log-uu"'));
ok("切页与手动刷新均接入后端", main.includes("await once(\"uu\", refreshUu)") && main.includes('invoke("uu_status")') && main.includes('"uu_enable"') && main.includes('"uu_disable"'));
ok("仅在切到 UU 栏时查询状态", main.includes('} else if (name === "uu") {') && !main.includes("refreshUu();\n\n(async function init"));

console.log(`\nUU UI tests: ${pass} passed, ${fail} failed`);
if (fail) process.exit(1);
