// 前端更新界面验收：不启动浏览器，用极小 DOM 桩直接断言 src/update.js。
// 覆盖：官方 NSIS 白名单、SHA-256 必填、release notes 纯文本、进度阶段、忙碌锁定。
// 运行：node scripts/test-update-ui.mjs

import {
  pickAsset,
  isInstallableAsset,
  formatBytes,
  formatPublished,
  showBar,
  hideBar,
  openModal,
  closeModal,
  isModalOpen,
  setModalBusy,
  renderProgress,
  showMessage,
  renderAssets,
  selectedAsset,
} from "../src/update.js";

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

class El {
  constructor(tag) {
    this.tagName = tag;
    this.children = [];
    this.className = "";
    this._text = "";
    this.hidden = false;
    this.disabled = false;
    this.style = {};
    this.dataset = {};
    this.parent = null;
  }
  appendChild(c) {
    this.children.push(c);
    c.parent = this;
    return c;
  }
  get firstChild() {
    return this.children.length ? this.children[0] : null;
  }
  removeChild(c) {
    const i = this.children.indexOf(c);
    if (i >= 0) this.children.splice(i, 1);
    return c;
  }
  set textContent(v) {
    this._text = String(v ?? "");
    for (const c of this.children) c.parent = null;
    this.children = [];
  }
  get textContent() {
    return this._text + this.children.map((c) => c.textContent).join("");
  }
  count(tag) {
    let n = this.tagName === tag ? 1 : 0;
    for (const c of this.children) n += c.count(tag);
    return n;
  }
  walk(fn) {
    fn(this);
    for (const c of this.children) c.walk(fn);
  }
}

function makeDoc(ids) {
  const map = new Map();
  for (const id of ids) {
    const node = new El("div");
    if (["update-modal", "update-progress", "btn-update-cancel", "btn-update-releases"].includes(id)) node.hidden = true;
    map.set(id, node);
  }
  const doc = {
    createElement: (tag) => new El(tag),
    querySelector: (sel) => (sel.startsWith("#") ? map.get(sel.slice(1)) || null : null),
    querySelectorAll: (sel) => {
      const out = [];
      if (!sel.startsWith(".")) return out;
      const cls = sel.slice(1);
      for (const el of map.values()) el.walk((n) => n.className.split(/\s+/).includes(cls) && out.push(n));
      return out;
    },
  };
  return { doc, map };
}

const IDS = [
  "update-bar", "update-bar-text", "update-modal", "update-title", "update-meta", "update-notes",
  "update-assets", "update-stage", "update-progress", "update-progress-fill", "update-progress-text",
  "update-msg", "btn-update-install", "btn-update-cancel", "btn-update-close", "btn-update-later", "btn-update-releases",
];

const BASE = "https://github.com/MosesMuxiXie/network-toolkit/releases/download/v1.2.1/";
const HEX = "a".repeat(64);
const GOOD = {
  name: "network-toolkit_1.2.1_x64-setup.exe",
  size: 14449517,
  url: `${BASE}network-toolkit_1.2.1_x64-setup.exe`,
  digest: `sha256:${HEX}`,
};
const ASSETS = [
  { name: "SHA256SUMS.txt", size: 338, url: `${BASE}SHA256SUMS.txt`, digest: "" },
  { name: "network-toolkit_1.2.1_x64-setup.exe.sig", size: 400, url: `${BASE}network-toolkit_1.2.1_x64-setup.exe.sig`, digest: "" },
  { name: "network-toolkit_1.2.1_x64_en-US.msi", size: 20090880, url: `${BASE}network-toolkit_1.2.1_x64_en-US.msi`, digest: `sha256:${HEX}` },
  { name: "network-toolkit-portable_1.2.1_x64.zip", size: 20455696, url: `${BASE}network-toolkit-portable_1.2.1_x64.zip`, digest: `sha256:${HEX}` },
  GOOD,
  { ...GOOD, name: "network-toolkit_1.2.1_x64-setup.exe", url: "https://github.com/MosesMuxiXie/network-toolkit/releases/download/v1.2.1/network-toolkit_1.2.1_x64-setup.exe?download=1" },
];
const NASTY_NOTES = '<script>window.pwned=1</script>\n- 修复 Steam 直连\n<img src=x onerror="window.pwned=2">\n<a href="javascript:alert(1)">点我</a>';
const INFO = {
  hasUpdate: true,
  current: "1.1.0",
  latest: "1.2.1",
  notes: NASTY_NOTES,
  publishedAt: "2026-12-10T10:55:50Z",
  htmlUrl: "https://github.com/MosesMuxiXie/network-toolkit/releases/tag/v1.2.1",
  assets: ASSETS,
  source: "api",
};

// 1. 官方 NSIS x64 安装器白名单 + 摘要必填
{
  ok("合法官方 NSIS + sha256 通过", isInstallableAsset(GOOD, "1.2.1") === true);
  ok("摘要可大写", isInstallableAsset({ ...GOOD, digest: `sha256:${"AB".repeat(32)}` }) === true);
  ok("无摘要拒绝", isInstallableAsset({ ...GOOD, digest: "" }) === false);
  ok("短摘要拒绝", isInstallableAsset({ ...GOOD, digest: "sha256:abc" }) === false);
  ok("MD5 摘要拒绝", isInstallableAsset({ ...GOOD, digest: `md5:${HEX}` }) === false);
  ok("MSI 拒绝", isInstallableAsset(ASSETS[2], "1.2.1") === false);
  ok("ZIP 拒绝", isInstallableAsset(ASSETS[3], "1.2.1") === false);
  ok("校验文件拒绝", isInstallableAsset(ASSETS[0], "1.2.1") === false);
  ok("任意 EXE 拒绝", isInstallableAsset({ ...GOOD, name: "anything.exe" }) === false);
  ok("仓库不符拒绝", isInstallableAsset({ ...GOOD, url: GOOD.url.replace("MosesMuxiXie", "attacker") }) === false);
  ok("其它 CDN 主机拒绝", isInstallableAsset({ ...GOOD, url: GOOD.url.replace("github.com", "github.com.evil.test") }) === false);
  ok("HTTP 拒绝", isInstallableAsset({ ...GOOD, url: GOOD.url.replace("https://", "http://") }) === false);
  ok("query 拒绝", isInstallableAsset(ASSETS[5], "1.2.1") === false);
  ok("fragment 拒绝", isInstallableAsset({ ...GOOD, url: `${GOOD.url}#x` }) === false);
  ok("percent-encoding 拒绝", isInstallableAsset({ ...GOOD, url: `${GOOD.url}%2f..` }) === false);
  ok("预发布 tag 拒绝", isInstallableAsset({ ...GOOD, url: GOOD.url.replace("v1.2.1", "v1.2.2-beta.1"), name: GOOD.name.replace("1.2.1", "1.2.2-beta.1") }) === false);
  ok("tag 与文件名版本不符拒绝", isInstallableAsset({ ...GOOD, url: GOOD.url.replace("v1.2.1", "v1.2.2") }, "1.2.2") === false);
  ok("与 latest 不符拒绝", isInstallableAsset(GOOD, "1.2.2") === false);
  ok("文件名前缀非法拒绝", isInstallableAsset({ ...GOOD, name: "-bad_1.2.1_x64-setup.exe", url: `${BASE}-bad_1.2.1_x64-setup.exe` }, "1.2.1") === false);
  ok("url 文件名与资产名不一致拒绝", isInstallableAsset({ ...GOOD, name: "other_1.2.1_x64-setup.exe" }, "1.2.1") === false);
}

// 2. 只有一个可选安装包；任何不合法列表都不会退回到 MSI / ZIP / 任意 EXE
{
  ok("pickAsset 只选合法 NSIS", pickAsset(ASSETS, "1.2.1") === GOOD);
  ok("只有 MSI/ZIP 时返回 null", pickAsset(ASSETS.slice(0, 4), "1.2.1") === null);
  ok("摘要缺失时返回 null", pickAsset([{ ...GOOD, digest: "" }], "1.2.1") === null);
  ok("空列表 / null 返回 null", pickAsset([]) === null && pickAsset(null) === null);
}

// 3. notes 纯文本；界面只渲染一个安装器卡片且没有可切换的 radio
{
  const { doc, map } = makeDoc(IDS);
  const picked = openModal(doc, INFO);
  const notes = map.get("update-notes");
  ok("弹层打开", map.get("update-modal").hidden === false && isModalOpen(doc));
  ok("notes 文本与原文逐字相同", notes.textContent === NASTY_NOTES);
  ok("notes 无任何子元素", notes.children.length === 0);
  ok("notes 无 script/img/a", notes.count("script") + notes.count("img") + notes.count("a") === 0);
  ok("标题含新版本", map.get("update-title").textContent === "发现新版本 v1.2.1");
  // 发布时间按本机时区展示；CI（UTC）与开发机（UTC+8）的墙钟不同，不能硬编码 18:55。
  ok(
    "meta 含当前、最新版本与本地化发布时间",
    map.get("update-meta").textContent === `当前 v1.1.0 → 最新 v1.2.1 · 发布于 ${formatPublished(INFO.publishedAt)}` &&
      /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$/.test(formatPublished(INFO.publishedAt)),
    map.get("update-meta").textContent
  );
  ok("返回并与 selectedAsset 一致", picked === GOOD && selectedAsset(doc, ASSETS, "1.2.1") === GOOD);
  ok("只渲染一个安装器卡片", doc.querySelectorAll(".update-asset").length === 1);
  ok("不渲染任何单选 radio", doc.querySelectorAll(".asset-radio").length === 0);
  ok("卡片展示官方文件名", doc.querySelectorAll(".asset-name")[0].textContent === GOOD.name);
  ok("提示 SHA-256 自动校验与退出", /SHA-256/.test(map.get("update-assets").textContent) && /退出/.test(map.get("update-assets").textContent));
  ok("有效安装器时安装按钮可用", map.get("btn-update-install").disabled === false);
  ok("有效安装器时不显示手动发布页入口", map.get("btn-update-releases").hidden === true);
  ok("初始无忙碌、取消按钮隐藏", map.get("update-modal").dataset.busy === "0" && map.get("btn-update-cancel").hidden === true);
  closeModal(doc);
  ok("空闲时 closeModal 隐藏并返回 true", map.get("update-modal").hidden === true && !isModalOpen(doc));
  let injected = 0;
  for (const el of map.values()) injected += el.count("script") + el.count("img") + el.count("a");
  ok("整个弹层不注入 script/img/a", injected === 0);
}

// 4. 空 notes 兜底
{
  const { doc, map } = makeDoc(IDS);
  openModal(doc, { ...INFO, notes: "" });
  ok("空 notes 显示占位文案", map.get("update-notes").textContent.includes("没有填写 release notes"));
}

// 5. 顶部提示条
{
  const { doc, map } = makeDoc(IDS);
  showBar(doc, INFO);
  ok("有新版本提示条可见", map.get("update-bar").hidden === false);
  ok("提示条含新旧版本", map.get("update-bar-text").textContent === "发现新版本 v1.2.1（当前 v1.1.0）");
  hideBar(doc);
  ok("hideBar 隐藏提示条", map.get("update-bar").hidden === true);
}

// 6. 无可用安装器时保持禁用，不提供手动替代安装
{
  const { doc, map } = makeDoc(IDS);
  const picked = openModal(doc, { ...INFO, assets: ASSETS.filter((a) => a !== GOOD && !a.url.includes("?")), latest: "1.2.1" });
  ok("无合法安装器返回 null", picked === null);
  ok("显示手动下载说明", map.get("update-assets").textContent.includes("GitHub Releases") && map.get("update-assets").textContent.includes("手动下载"));
  ok("无可用安装器时提供官方发布页入口", map.get("btn-update-releases").hidden === false);
  ok("安装按钮保持禁用", map.get("btn-update-install").disabled === true && map.get("btn-update-install").dataset.unavailable === "1");
  setModalBusy(doc, false);
  ok("退出忙碌后仍保持禁用", map.get("btn-update-install").disabled === true);
  const d2 = makeDoc(IDS).doc;
  ok("空资产 renderAssets 返回 null", renderAssets(d2, [], "1.2.1") === null);
}

// 7. 进度阶段与百分比
{
  const { doc, map } = makeDoc(IDS);
  renderProgress(doc, { downloaded: 524288, total: 1048576, percent: 50, stage: "downloading", message: "" });
  ok("下载 50% 写入 width", map.get("update-progress-fill").style.width === "50.0%");
  ok("进度条可见且标记阶段", map.get("update-progress").hidden === false && map.get("update-progress").dataset.stage === "downloading");
  ok("进度文案含 50% 与总量", /50%/.test(map.get("update-progress-text").textContent) && /1\.0 MB/.test(map.get("update-progress-text").textContent));
  ok("默认下载阶段文案", map.get("update-stage").textContent === "正在下载官方安装包…");
  const unknown = renderProgress(doc, { downloaded: 1024, total: 0, percent: 0, stage: "downloading" });
  ok("total=0 时提示总大小未知", map.get("update-progress-text").textContent.includes("总大小未知") && unknown.percent === 0);
  const unknownPct = renderProgress(doc, { downloaded: 1024, total: 0, percent: 37.5, stage: "downloading" });
  ok("total=0 时可使用后端 percent", unknownPct.percent === 37.5 && map.get("update-progress-text").textContent.includes("38%"));
  renderProgress(doc, { downloaded: 500, total: 1000, percent: 50, stage: "verifying", message: "正在校验 SHA-256…" });
  ok("校验阶段强制 100% 并显示消息", map.get("update-progress-fill").style.width === "100.0%" && map.get("update-stage").textContent === "正在校验 SHA-256…");
  const cancelled = renderProgress(doc, { downloaded: 250, total: 1000, percent: 25, stage: "cancelled", message: "" });
  ok("取消阶段保留实际进度并显示文案", cancelled.percent === 25 && map.get("update-stage").textContent === "已取消更新" && map.get("update-progress-fill").dataset.stage === "cancelled");
  renderProgress(doc, { downloaded: 0, total: 0, percent: 0, stage: "error", message: "更新未完成" });
  ok("失败阶段可见且文案正确", map.get("update-stage").textContent === "更新未完成" && map.get("update-progress").hidden === false);
  renderProgress(doc, { downloaded: 0, total: 0, percent: 0, stage: "idle", message: "" });
  ok("idle 阶段隐藏进度条", map.get("update-progress").hidden === true);
}

// 8. 忙碌锁定：安装中不可关闭；启动阶段不可取消
{
  const { doc, map } = makeDoc(IDS);
  openModal(doc, INFO);
  setModalBusy(doc, true);
  ok("忙碌时安装按钮禁用", map.get("btn-update-install").disabled === true);
  ok("可取消阶段显示取消按钮", map.get("btn-update-cancel").hidden === false && map.get("btn-update-cancel").disabled === false);
  ok("忙碌时关闭与稍后按钮禁用", map.get("btn-update-close").disabled === true && map.get("btn-update-later").disabled === true);
  ok("忙碌时 closeModal 拒绝关闭", closeModal(doc) === false && isModalOpen(doc));
  setModalBusy(doc, true, false);
  ok("启动阶段隐藏取消按钮", map.get("btn-update-cancel").hidden === true && map.get("btn-update-close").disabled === true);
  setModalBusy(doc, false);
  ok("空闲后恢复按钮与关闭能力", map.get("btn-update-install").disabled === false && map.get("btn-update-close").disabled === false && map.get("btn-update-later").disabled === false && map.get("btn-update-cancel").hidden === true);
  ok("空闲后 closeModal 成功", closeModal(doc) === true && map.get("update-modal").hidden === true);
}

// 9. 消息样式
{
  const { doc, map } = makeDoc(IDS);
  showMessage(doc, "校验失败：SHA-256 不匹配", "err");
  ok("错误消息与级别类", map.get("update-msg").textContent.includes("SHA-256 不匹配") && map.get("update-msg").className === "update-msg l-err");
  showMessage(doc, "已启动安装器", "ok");
  ok("成功级别类", map.get("update-msg").className === "update-msg l-ok");
  showMessage(doc, "");
  ok("空消息无级别类", map.get("update-msg").className === "update-msg");
}

// 10. 工具函数与重复渲染不叠加
{
  ok("formatBytes(0) 占位", formatBytes(0) === "—");
  ok("formatBytes(1MB)", formatBytes(1048576) === "1.0 MB");
  ok("formatBytes(20455696)", formatBytes(20455696) === "19.5 MB");
  ok("formatPublished 本地可读", /^2026-12-10 \d{2}:\d{2}$/.test(formatPublished("2026-12-10T10:55:50Z")));
  ok("formatPublished 坏值原样", formatPublished("not-a-date") === "not-a-date");
  ok("formatPublished 空值占位", formatPublished("") === "—");
  const { doc, map } = makeDoc(IDS);
  const a1 = renderAssets(doc, ASSETS, "1.2.1");
  const a2 = renderAssets(doc, ASSETS, "1.2.1");
  ok("重复渲染返回同一安装器", a1 === GOOD && a2 === GOOD);
  ok("重复渲染只有一张卡片和一条提示", doc.querySelectorAll(".update-asset").length === 1 && map.get("update-assets").children.filter((c) => c.className.includes("update-asset-hint")).length === 1);
  ok("重复渲染无累计 radio", doc.querySelectorAll(".asset-radio").length === 0);
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
