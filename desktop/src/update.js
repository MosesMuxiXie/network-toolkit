// 程序内更新的视图层。只渲染 DOM，不发起网络请求、不轮询。
//
// 两条硬约束：
//   1) Release notes 是远端文字，全程用 textContent，不解析 HTML；
//   2) 界面只展示并返回官方仓库的 NSIS x64 安装器，且必须带有效的
//      sha256 摘要。其他资产和后端最终校验一起构成纵深防御。

const OFFICIAL_DOWNLOAD_PREFIX =
  "https://github.com/MosesMuxiXie/network-toolkit/releases/download/";

/**
 * 只接受官方 release 的 Tauri NSIS 安装器：
 *   https://github.com/MosesMuxiXie/network-toolkit/releases/download/
 *     v<major>.<minor>.<patch>/<product>_<version>_x64-setup.exe
 * 同时要求 sha256:<64 hex>；不展示 MSI / ZIP / 校验文件 / 任意 EXE。
 */
export function isInstallableAsset(asset, expectedVersion) {
  if (!asset || typeof asset.name !== "string" || typeof asset.url !== "string") return false;
  const { name, url, digest } = asset;
  if (!/^sha256:[0-9a-fA-F]{64}$/.test(typeof digest === "string" ? digest : "")) return false;
  if (!url.startsWith(OFFICIAL_DOWNLOAD_PREFIX) || /[?#%\\\s]/.test(url)) return false;
  const tail = url.slice(OFFICIAL_DOWNLOAD_PREFIX.length);
  if (tail.split("/").length !== 2) return false;
  const [tag, fileName] = tail.split("/");
  const tagMatch = /^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.exec(tag);
  if (!tagMatch) return false;
  const version = tag.slice(1);
  if (fileName !== name || name.length > 240 || name.endsWith(".")) return false;
  if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name)) return false;
  const lower = name.toLowerCase();
  const suffix = `_${version}_x64-setup.exe`;
  if (!lower.endsWith(suffix)) return false;
  const product = name.slice(0, name.length - suffix.length);
  if (!product || !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(product)) return false;
  if (expectedVersion != null && String(expectedVersion).replace(/^v/i, "") !== version) return false;
  return true;
}

/** 返回唯一可自动安装的官方安装器；没有有效安装器时返回 null。 */
export function pickAsset(assets, expectedVersion) {
  if (!Array.isArray(assets)) return null;
  return assets.find((a) => isInstallableAsset(a, expectedVersion)) || null;
}

export function formatBytes(n) {
  const v = Number(n) || 0;
  if (v <= 0) return "—";
  if (v < 1024) return `${v} B`;
  if (v < 1024 * 1024) return `${(v / 1024).toFixed(1)} KB`;
  return `${(v / 1024 / 1024).toFixed(1)} MB`;
}

/** 发布时间的可读化：解析失败就原样返回，不抛。 */
export function formatPublished(raw) {
  const s = String(raw || "").trim();
  if (!s) return "—";
  const d = new Date(s);
  if (Number.isNaN(d.getTime())) return s;
  const p = (n) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
}

function el(doc, tag, cls, text) {
  const node = doc.createElement(tag);
  if (cls) node.className = cls;
  if (text != null) node.textContent = String(text);
  return node;
}

/** 顶部提示条：有新版本才显示。 */
export function showBar(doc, info) {
  const bar = doc.querySelector("#update-bar");
  if (!bar) return;
  const text = doc.querySelector("#update-bar-text");
  if (text) text.textContent = `发现新版本 v${info.latest}（当前 v${info.current}）`;
  bar.hidden = false;
}

export function hideBar(doc) {
  const bar = doc.querySelector("#update-bar");
  if (bar) bar.hidden = true;
}

function setHidden(doc, sel, hidden) {
  const node = doc.querySelector(sel);
  if (node) node.hidden = hidden;
}

/**
 * 忙碌态：安装中禁用安装/关闭/稍后；只有后端仍可取消的阶段才显示取消按钮。
 * 调用形式：setModalBusy(doc, true) / setModalBusy(doc, true, false) / setModalBusy(doc, false)。
 */
export function setModalBusy(doc, busy, canCancel = !!busy) {
  const modal = doc.querySelector("#update-modal");
  if (modal) {
    modal.dataset.busy = busy ? "1" : "0";
    modal.dataset.cancelable = canCancel ? "1" : "0";
  }
  const install = doc.querySelector("#btn-update-install");
  if (install) install.disabled = !!busy || install.dataset.unavailable === "1";
  const cancel = doc.querySelector("#btn-update-cancel");
  if (cancel) {
    cancel.hidden = !(busy && canCancel);
    cancel.disabled = false;
  }
  const close = doc.querySelector("#btn-update-close");
  if (close) close.disabled = !!busy;
  const later = doc.querySelector("#btn-update-later");
  if (later) later.disabled = !!busy;
}

const STAGE_TEXT = {
  idle: "",
  preparing: "正在准备下载…",
  downloading: "正在下载官方安装包…",
  verifying: "正在校验安装包完整性…",
  launching: "正在启动安装程序…",
  done: "更新包已就绪",
  cancelled: "已取消更新",
  error: "更新未完成",
};

/** 进度条：p 来自 update_progress（{downloaded,total,percent,stage,message}）。 */
export function renderProgress(doc, p) {
  const wrap = doc.querySelector("#update-progress");
  const fill = doc.querySelector("#update-progress-fill");
  const text = doc.querySelector("#update-progress-text");
  const stage = doc.querySelector("#update-stage");
  const d = Math.max(0, Number(p && p.downloaded) || 0);
  const t = Math.max(0, Number(p && p.total) || 0);
  let pct = t > 0 ? (d * 100) / t : Number(p && p.percent) || 0;
  if (!Number.isFinite(pct)) pct = 0;
  pct = Math.max(0, Math.min(100, pct));
  // 已进入校验 / 启动阶段说明下载字节已齐；只有取消或失败才保留实际进度。
  if (["verifying", "launching", "done"].includes(p && p.stage)) pct = 100;
  const stageKey = (p && p.stage) || "downloading";
  if (wrap) {
    wrap.hidden = stageKey === "idle";
    wrap.dataset.stage = stageKey;
  }
  if (fill) {
    fill.style.width = `${pct.toFixed(1)}%`;
    fill.dataset.percent = pct.toFixed(1);
    fill.dataset.stage = stageKey;
  }
  if (text) {
    if (t > 0) {
      text.textContent = `${formatBytes(d)} / ${formatBytes(t)}（${pct.toFixed(0)}%）`;
    } else if (d > 0 || stageKey === "downloading") {
      text.textContent = `${d > 0 ? formatBytes(d) : "0 B"}（总大小未知${pct > 0 ? ` · ${pct.toFixed(0)}%` : ""}）`;
    } else {
      text.textContent = "";
    }
  }
  if (stage) {
    stage.textContent = String((p && p.message) || "").trim() || STAGE_TEXT[stageKey] || "";
    stage.dataset.stage = stageKey;
  }
  return { percent: pct, stage: stageKey };
}

export function showMessage(doc, text, level = "") {
  const node = doc.querySelector("#update-msg");
  if (!node) return;
  node.textContent = String(text || "");
  node.className = `update-msg${level ? ` l-${level}` : ""}`;
}

/**
 * 渲染唯一可自动安装的安装器信息卡。重复调用会先清空旧内容。
 * 返回选中的资产，或 null（此时调用方应显示手动下载提示并保持安装按钮禁用）。
 */
export function renderAssets(doc, assets, expectedVersion) {
  const box = doc.querySelector("#update-assets");
  if (!box) return null;
  while (box.firstChild) box.removeChild(box.firstChild);
  const picked = pickAsset(assets, expectedVersion);
  const install = doc.querySelector("#btn-update-install");
  if (!picked) {
    if (install) install.dataset.unavailable = "1";
    setHidden(doc, "#btn-update-releases", false);
    box.appendChild(
      el(
        doc,
        "p",
        "update-asset-hint is-warn",
        "此版本暂未提供可自动安装的官方 x64 安装包，或校验信息不完整。请前往 GitHub Releases 页面手动下载安装。"
      )
    );
    return null;
  }
  if (install) install.dataset.unavailable = "0";
  setHidden(doc, "#btn-update-releases", true);
  const card = el(doc, "div", "update-asset");
  card.appendChild(el(doc, "span", "update-asset-check", "✓"));
  const copy = el(doc, "div", "update-asset-copy");
  copy.appendChild(el(doc, "strong", "update-asset-title", "network-toolkit 安装程序"));
  copy.appendChild(el(doc, "span", "asset-name", picked.name));
  card.appendChild(copy);
  card.appendChild(el(doc, "span", "asset-size", formatBytes(picked.size)));
  box.appendChild(card);
  box.appendChild(
    el(
      doc,
      "p",
      "update-asset-hint",
      "官方 Windows x64 安装器 · 下载后自动校验 SHA-256，再启动安装；应用会退出并在完成后自动更新到新版本。"
    )
  );
  return picked;
}

/** 当前版本只有一个 NSIS 安装器可选，因此直接返回通过校验的官方资产。 */
export function selectedAsset(_doc, assets, expectedVersion) {
  return pickAsset(assets, expectedVersion);
}

/**
 * 打开弹层。notes 用 textContent 整段写入 —— 远端标签只会成为可见文字。
 * 返回可安装资产；无有效资产时返回 null。
 */
export function openModal(doc, info) {
  const modal = doc.querySelector("#update-modal");
  if (!modal) return null;
  const title = doc.querySelector("#update-title");
  if (title) title.textContent = info.hasUpdate === false ? `已是最新版本 v${info.current}` : `发现新版本 v${info.latest}`;
  const meta = doc.querySelector("#update-meta");
  if (meta) {
    meta.textContent = `当前 v${info.current} → 最新 v${info.latest} · 发布于 ${formatPublished(info.publishedAt)}`;
  }
  const notes = doc.querySelector("#update-notes");
  if (notes) notes.textContent = String(info.notes || "").trim() || "（该版本没有填写 release notes）";
  setHidden(doc, "#update-progress", true);
  const fill = doc.querySelector("#update-progress-fill");
  if (fill) {
    fill.style.width = "0%";
    delete fill.dataset.percent;
    delete fill.dataset.stage;
  }
  const ptext = doc.querySelector("#update-progress-text");
  if (ptext) ptext.textContent = "";
  const stage = doc.querySelector("#update-stage");
  if (stage) {
    stage.textContent = "";
    delete stage.dataset.stage;
  }
  showMessage(doc, "");
  const picked = renderAssets(doc, info.assets || [], info.latest);
  setModalBusy(doc, false);
  modal.hidden = false;
  return picked;
}

/** 忙碌时拒绝关闭（取消请走取消按钮）；成功关闭或已关闭返回 true。 */
export function closeModal(doc) {
  const modal = doc.querySelector("#update-modal");
  if (!modal) return true;
  if (modal.dataset.busy === "1") return false;
  modal.hidden = true;
  return true;
}

export function isModalOpen(doc) {
  const modal = doc.querySelector("#update-modal");
  return !!modal && modal.hidden === false;
}
