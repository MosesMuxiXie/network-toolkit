// UU 本机修复的状态投影与提示文案。这里不碰 DOM，便于用 node --test 直接验证。

const field = (kv, key) => String((kv && kv[key]) == null ? "" : kv[key]).trim();

const SERVICE_TEXT = {
  absent: "未加载",
  stopped: "已停止",
  start_pending: "启动中",
  stop_pending: "停止中",
  paused: "已暂停",
  running: "运行中",
};

const ACTION_ERRORS = {
  cancelled: "未获得管理员授权或 UAC 已取消，修复状态没有改变。",
  cleanup_failed: "旧的修复服务或本工具有关的驱动无法清理，请查看运行输出后重试。",
  stop_failed: "修复服务未能停止，请查看运行输出后重试。",
  install_failed: "内置组件释放失败。请检查磁盘空间，或确认安全软件没有拦截运行时文件。",
  service_failed: "Windows 后台服务创建失败，请查看运行输出。",
  verify_failed: "服务启动后引擎或 WinDivert 驱动未全部就绪，已清理；本次没有开启修复。",
  elevation_failed: "提权辅助进程没有管理员权限，修复状态没有改变。",
  unexpected: "后台脚本出现未预期错误，请查看运行输出。",
  unsupported: "当前平台不支持 UU 本机修复，仅 Windows 10/11 x64 可用。",
};

export function uuView(kv) {
  const supported = field(kv, "UU_SUPPORTED") !== "0";
  const enabled = field(kv, "UU_ENABLED") === "1";
  const state = field(kv, "UU_STATE") || (supported ? "off" : "unsupported");
  const service = field(kv, "UU_SERVICE") || "absent";
  const processRunning = field(kv, "UU_PROCESS") === "1";
  const processOwned = field(kv, "UU_PROCESS_OWNED") === "1";
  const driverRunning = field(kv, "UU_DRIVER") === "1";
  const driverOwned = field(kv, "UU_DRIVER_OWNED") === "1";
  const installed = field(kv, "UU_INSTALLED") === "1";
  const degraded = supported && !enabled && (state === "degraded" || (service !== "absent" && service !== "unknown"));

  let tier = "off";
  let stateText = "本机修复未开启";
  let metaText = "开启后只在本机匹配 UU 域名清单；需要管理员授权，不会自动启动或登录 UU。";

  if (!supported) {
    tier = "error";
    stateText = "仅支持 Windows 10/11 x64";
    metaText = "当前平台无法启用本机兼容引擎，其他已有功能不受影响。";
  } else if (enabled) {
    tier = "ok";
    stateText = "本机修复已开启";
    metaText = "后台引擎已就绪。它只处理清单内 UU 域名，不代替账号登录验证。";
  } else if (degraded) {
    tier = "error";
    stateText = "修复服务状态异常";
    metaText = "检测到残留或未完整启动的组件。请先清理并关闭修复，再重新开启。";
  }

  let driverText = "WinDivert · 未运行";
  let driverMeta = "关闭服务时不保留本工具的过滤驱动。";
  if (driverRunning && driverOwned) {
    if (enabled) {
      driverText = "WinDivert · 正在运行";
      driverMeta = "由本工具的后台引擎加载；关闭时会停止服务并尝试卸载自有驱动。";
    } else if (degraded) {
      driverText = "WinDivert · 正在运行（待清理）";
      driverMeta = "检测到本工具加载的驱动仍在运行；请点击“清理并关闭修复”。";
    } else {
      driverText = "WinDivert · 由其他程序占用";
      driverMeta = "检测到其他 goodbyedpi 进程；本工具未强制卸载，待其退出或系统重启后释放。";
    }
  } else if (driverRunning) {
    driverText = "WinDivert · 由其他程序加载";
    driverMeta = "检测到其他程序加载的 WinDivert 驱动；本工具不会停止或卸载它。";
  }

  let processMeta = "关闭服务时会结束本工具创建的引擎进程，不会结束其他 goodbyedpi 进程。";
  if (processRunning) {
    processMeta = processOwned
      ? "检测到本工具的 goodbyedpi 进程；关闭时会停止它，不会结束其他程序的进程。"
      : "检测到其他程序的 goodbyedpi 进程；本工具不会结束或重启它。";
  }

  return {
    supported,
    enabled,
    degraded,
    state,
    tier,
    dotClass: tier === "ok" ? "on" : tier === "error" ? "err" : "off",
    stateText,
    metaText,
    toggleLabel: !supported ? "当前平台不支持" : enabled ? "关闭本机修复" : degraded ? "清理并关闭修复" : "开启本机修复",
    toggleAction: enabled || degraded ? "disable" : "enable",
    toggleIcon: enabled || degraded ? "#i-stop" : "#i-shield",
    serviceText: `NetworkToolkitUU · ${SERVICE_TEXT[service] || service}`,
    serviceMeta: installed
      ? "运行时已释放到 ProgramData；关闭后保留小型缓存以便再次开启。"
      : "运行时尚未释放；首次开启时才写入本机。",
    processText: processRunning ? (processOwned ? "goodbyedpi · 本工具引擎" : "goodbyedpi · 其他程序") : "goodbyedpi · 未运行",
    processMeta,
    driverText,
    driverMeta,
    engineText: field(kv, "UU_ENGINE") || "GoodbyeDPI 0.2.3rc3",
    modeText: field(kv, "UU_MODE") || "-3 -e 48 --wrong-chksum",
  };
}

export function uuActionNotice(kv, action) {
  const code = field(kv, "UU_CODE");
  const ok = field(kv, "UU_OK") === "1";
  if (!ok) {
    const known = ACTION_ERRORS[code];
    const raw = field(kv, "UU_ERROR");
    return {
      tone: "err",
      text: known || (raw ? `操作未完成：${raw}` : "操作未完成，请查看运行输出。"),
    };
  }
  if (action === "enable") {
    if (field(kv, "UU_ENABLED") === "1") {
      return {
        tone: "ok",
        text:
          code === "already_on"
            ? "本机修复已经在运行，无需重复开启。"
            : "后台服务与驱动已就绪。请重新打开 UU，并手动验证能否登录。",
      };
    }
    return { tone: "warn", text: "后台返回成功，但修复尚未处于运行状态；请点“重新检查”。" };
  }
  if (action === "disable") {
    if (field(kv, "UU_ENABLED") !== "1") {
      if (code !== "already_off" && field(kv, "UU_DRIVER_OWNED") === "1") {
        return {
          tone: "warn",
          text: "修复服务已停止，但本工具释放的 WinDivert 仍被其他进程占用，未强制卸载；待占用退出或重启后再释放。",
        };
      }
      return {
        tone: "ok",
        text:
          code === "already_off"
            ? "本机修复原本未开启，无需清理。"
            : "已停止并移除本机修复服务，并清理本工具自有驱动。重新打开 UU 即可回到原始网络设置。",
      };
    }
    return { tone: "warn", text: "后台返回成功，但修复服务仍在运行；请点“重新检查”。" };
  }
  return { tone: "info", text: "" };
}

export function uuStatusNotice(kv) {
  if (!kv || typeof kv !== "object") return null;
  if (field(kv, "UU_SUPPORTED") === "0") {
    return { tone: "info", text: "当前平台不提供本机修复；下面的限制说明仍可查看。" };
  }
  if (field(kv, "UU_CODE") === "degraded") {
    return { tone: "warn", text: "检测到修复服务未完整运行。请点击“清理并关闭修复”，再重新开启。" };
  }
  if (field(kv, "UU_OK") !== "1") {
    return { tone: "err", text: ACTION_ERRORS[field(kv, "UU_CODE")] || field(kv, "UU_ERROR") || "状态读取失败。" };
  }
  return null;
}
