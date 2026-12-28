use serde::Serialize;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use tauri::{AppHandle, Manager};

mod updater;

#[cfg(windows)]
use std::os::windows::process::CommandExt;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// S2（spec §4.0 C12）：命令调用的默认上限。用户不点 UAC 时不能无限等。
/// 测试可用环境变量 `SU_CMD_TIMEOUT_SECS` 缩短（spec 要求可配以便 CI）。
const COMMAND_TIMEOUT_SECS: u64 = 120;

fn command_timeout() -> std::time::Duration {
    let secs = std::env::var("SU_CMD_TIMEOUT_SECS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(COMMAND_TIMEOUT_SECS);
    std::time::Duration::from_secs(secs)
}

/// 带看门狗的 `Command::output()`：超时 kill 子进程并返回明确错误串。
fn output_with_timeout(cmd: Command) -> Result<Output, String> {
    output_with_timeout_dur(cmd, command_timeout())
}

pub(crate) fn output_with_timeout_dur(
    mut cmd: Command,
    timeout: std::time::Duration,
) -> Result<Output, String> {
    cmd.stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .stdin(Stdio::null());
    let mut child = cmd.spawn().map_err(|e| format!("启动进程失败：{e}"))?;
    let mut stdout_pipe = child.stdout.take();
    let mut stderr_pipe = child.stderr.take();
    let t_out = std::thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(pipe) = stdout_pipe.as_mut() {
            use std::io::Read;
            let _ = pipe.read_to_end(&mut buf);
        }
        buf
    });
    let t_err = std::thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(pipe) = stderr_pipe.as_mut() {
            use std::io::Read;
            let _ = pipe.read_to_end(&mut buf);
        }
        buf
    });

    let started = std::time::Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break st,
            Ok(None) => {}
            Err(e) => {
                let _ = child.kill();
                return Err(format!("等待进程失败：{e}"));
            }
        }
        if started.elapsed() >= timeout {
            let _ = child.kill();
            let _ = child.wait();
            let _ = t_out.join();
            let _ = t_err.join();
            return Err(format!(
                "等待授权超时（{}s）：操作未完成，可能卡在 UAC 确认或网络等待",
                timeout.as_secs()
            ));
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    };

    let stdout = t_out.join().unwrap_or_default();
    let stderr = t_err.join().unwrap_or_default();
    Ok(Output {
        status,
        stdout,
        stderr,
    })
}

// ==================== 数据结构 ====================

#[derive(Serialize, Clone, Debug)]
pub struct Link {
    pub index: usize,
    pub name: String,
    pub ip: String,
    pub gateway: String,
    pub metric: u32,
    pub physical: bool,
    pub egress: String,
}

#[derive(Serialize, Clone, Debug)]
pub struct PlatformInfo {
    pub os: String,
    pub arch: String,
    pub scripts_dir: String,
    pub caddy_present: bool,
}

#[derive(Serialize, Clone, Debug)]
pub struct SplitStatus {
    pub running: bool,
    pub port: u16,
    pub pid: Option<u32>,
}

#[derive(Serialize, Clone, Debug)]
pub struct CmStatus {
    pub enabled: bool,
    pub pid: u32,
    pub listeners: u32,
    pub dcs: u32,
    pub hosts: bool,
    /// hosts 写入失败的原因（空串表示没出错）
    pub hosts_error: String,
    /// 块存在但内容与当前 DC 表不一致（升级后旧块残留）
    pub hosts_stale: bool,
    /// 当前进程是否有管理员权限
    pub hosts_admin: bool,
}

#[derive(Serialize, Clone, Debug)]
pub struct SteamStatus {
    // ---- 兼容旧前端的社区通道字段（含义不变）----
    pub caddy: bool,
    pub hosts: bool,
    pub ca: bool,
    #[serde(rename = "port443")]
    pub port443: bool,
    pub enabled: bool,

    // ---- 统一入口（spec §4.2.1 / §4.6）----
    /// 任一路未就绪但整体可用
    pub partial: bool,
    /// 当前是否有管理员权限（STEAM_ADMIN）
    pub admin: bool,
    pub community: ChannelState,
    pub cm: ChannelState,
    pub download: ChannelState,
    pub bond: ChannelState,
    /// 社区块三态：0 不存在 / 1 与期望一致 / 2 存在但内容不符
    pub hosts_community: u8,
    pub hosts_cm: u8,
    pub hosts_download: u8,
    /// 合并错误（STEAM_ERR），空串表示没出错
    pub err: String,

    // ---- t46 残留判定 / t45 代理识别 ----
    /// hosts 段还在、但中继端口不通（残留黑洞，可能导致断网）
    pub stale: bool,
    /// 残留通道名（community / cm / download）
    #[serde(rename = "staleChannels")]
    pub stale_channels: Vec<String>,
    /// Steam 本地代理（DL_PROXY），空串表示没走代理
    #[serde(rename = "dlProxy")]
    pub dl_proxy: String,
}

#[derive(Serialize, Clone, Debug, Default)]
pub struct ChannelState {
    pub enabled: bool,
    /// 人话状态，前端直接渲染到通道行
    pub detail: String,
    /// 该通道的失败原因（空串表示没出错）
    pub error: String,
}

impl SteamStatus {
    /// 采集失败 / 非 Windows 时的兜底值：enabled=false 且不报错（spec 验收要求）
    fn unavailable(err: String) -> Self {
        SteamStatus {
            caddy: false,
            hosts: false,
            ca: false,
            port443: false,
            enabled: false,
            partial: false,
            admin: false,
            community: ChannelState::default(),
            cm: ChannelState::default(),
            download: ChannelState::default(),
            bond: ChannelState {
                enabled: false,
                detail: "未启用（分流由独立通道管理）".into(),
                error: String::new(),
            },
            hosts_community: 0,
            hosts_cm: 0,
            hosts_download: 0,
            err,
            stale: false,
            stale_channels: Vec::new(),
            dl_proxy: String::new(),
        }
    }

    /// t51：hosts 里没有任何我方 marker —— 所有通道从未启用过。
    /// 这个状态完全由内存推断（hosts 只读），不 spawn 任何子进程。
    fn idle(admin: bool) -> Self {
        let mut st = Self::unavailable(String::new());
        st.admin = admin;
        st.community.detail = "未启用".into();
        st.cm.detail = "未启用".into();
        st.download.detail = "未启用".into();
        st
    }
}

// ==================== t51 空闲快速路径 ====================

/// 三段 hosts 的 BEGIN marker，必须与 resources/hosts-util.ps1 逐字一致。
const STEAM_MARK_COMMUNITY: &str = "# === SteamCommunity BEGIN ===";
const STEAM_MARK_CM: &str = "# === SteamCM BEGIN ===";
const STEAM_MARK_DOWNLOAD: &str = "# === SteamDownload BEGIN ===";

/// hosts 真身路径（Windows 固定）。
#[cfg(windows)]
const HOSTS_PATH: &str = r"C:\Windows\System32\drivers\etc\hosts";

/// 扫描 hosts 字节里的三段 BEGIN marker（纯内存，毫秒级）。
/// 同时兼容 UTF-8 / UTF-16 LE / UTF-16 BE：marker 全是 ASCII，UTF-16 下按码元取低/高字节即可。
fn scan_hosts_markers(bytes: &[u8]) -> (bool, bool, bool) {
    let mut ascii = Vec::with_capacity(bytes.len());
    if bytes.starts_with(&[0xFF, 0xFE]) {
        ascii.extend(bytes[2..].chunks_exact(2).map(|c| c[0]));
    } else if bytes.starts_with(&[0xFE, 0xFF]) {
        ascii.extend(bytes[2..].chunks_exact(2).map(|c| c[1]));
    } else {
        ascii.extend_from_slice(bytes);
    }
    let find = |needle: &str| {
        let n = needle.as_bytes();
        ascii.windows(n.len()).any(|w| w == n)
    };
    (
        find(STEAM_MARK_COMMUNITY),
        find(STEAM_MARK_CM),
        find(STEAM_MARK_DOWNLOAD),
    )
}

/// 读 hosts 并扫 marker；读不到返回 None（保守：仍走脚本路径去判断，绝不误报「全部未启用」）。
#[cfg(windows)]
fn hosts_marker_presence() -> Option<(bool, bool, bool)> {
    std::fs::read(HOSTS_PATH)
        .ok()
        .map(|b| scan_hosts_markers(&b))
}

/// 当前进程是否管理员：IsUserAnAdmin 是纯 API 调用，零子进程。
#[cfg(windows)]
fn is_elevated() -> bool {
    unsafe { windows_sys::Win32::UI::Shell::IsUserAnAdmin() != 0 }
}

#[cfg(not(windows))]
fn is_elevated() -> bool {
    false
}

// ==================== 路径与脚本准备 ====================

/// 脚本落地目录：<app_data>/scripts
fn scripts_dir(app: &AppHandle) -> Result<PathBuf, String> {
    let base = app
        .path()
        .app_data_dir()
        .map_err(|e| format!("取应用数据目录失败：{e}"))?;
    let dir = base.join("scripts");
    std::fs::create_dir_all(&dir).map_err(|e| format!("建目录失败：{e}"))?;
    Ok(dir)
}

/// 把打包进 resources 的脚本复制到可写目录，仅当源更新时覆盖。
fn ensure_scripts(app: &AppHandle) -> Result<PathBuf, String> {
    let dst = scripts_dir(app)?;
    let res = app
        .path()
        .resource_dir()
        .map_err(|e| format!("取资源目录失败：{e}"))?;

    // Tauri v2 的 NSIS 安装器把 resources 放在 <install>/_up_/resources，
    // macOS 的 .app 在 Contents/Resources，dev 模式在 target/debug。
    // 这里把常见落点全列出来，再补一层「resource_dir 下所有子目录」的兜底，
    // 否则安装后脚本目录是空的，点任何按钮都会报「脚本缺失」。
    let mut candidates: Vec<PathBuf> = vec![
        res.clone(),
        res.join("resources"),
        res.join("_up_"),
        res.join("_up_").join("resources"),
        res.join("Resources"),
    ];
    if let Ok(rd) = std::fs::read_dir(&res) {
        for entry in rd.flatten() {
            let p = entry.path();
            if p.is_dir() {
                candidates.push(p.join("resources"));
                candidates.push(p.clone());
            }
        }
    }

    let mut names: Vec<&str> = vec![
        "split-proxy.ps1",
        "multi-fetch.ps1",
        "SteamProxy.ps1",
        "Caddyfile",
        "split-proxy.py",
        "multi-fetch.sh",
        "SteamProxy.sh",
        "cm-splitter.ps1",
        "CmSplitter.cs",
        "steam-download.ps1",
        "SteamDownloadRelay.cs",
        "SteamOne.ps1",
        "hosts-util.ps1",
        "p2p-ctl.ps1",
        "p2p-worker.js",
        "wrangler.toml",
        "uu-ctl.ps1",
        "uu-goodbyedpi.exe",
        "uu-WinDivert.dll",
        "uu-WinDivert64.sys",
        "uu-uu163-blacklist.txt",
        "uu-LICENSE-goodbyedpi.txt",
        "uu-LICENSE-windivert.txt",
        "uu-LICENSE-getline.txt",
        "uu-LICENSE-uthash.txt",
    ];
    // caddy 二进制随包分发，运行时释放到脚本目录
    #[cfg(windows)]
    names.push("caddy.exe");
    #[cfg(not(windows))]
    names.push("caddy");

    for name in names {
        let mut src: Option<PathBuf> = None;
        for c in &candidates {
            let p = c.join(name);
            if p.is_file() {
                src = Some(p);
                break;
            }
        }
        let Some(src) = src else { continue };
        let target = dst.join(name);

        // 判断是否需要覆盖：以内容为准，不能只看 mtime。
        // 升级安装时 resources 里的脚本 mtime 可能比 app_data 里的旧
        // （NSIS 保留归档时间戳、上一版是手动改过、系统时钟回拨……），
        // 只看 mtime 会让旧版本的 cm-splitter.ps1 永久留在用户机器上，
        // 于是修好的 hosts 逻辑根本不会生效——这正是 1.1.0 的真实故障形态。
        // caddy 是外部二进制，体积大且升级不需要校验，仍按 mtime。
        let is_binary = name == "caddy.exe" || name == "caddy";
        let need_copy = match (std::fs::metadata(&src), std::fs::metadata(&target)) {
            (Ok(_), Err(_)) => true,
            (Ok(a), Ok(b)) => {
                if is_binary {
                    match (a.modified().ok(), b.modified().ok()) {
                        (Some(ta), Some(tb)) => ta > tb || a.len() != b.len(),
                        _ => true,
                    }
                } else {
                    match (std::fs::read(&src), std::fs::read(&target)) {
                        (Ok(x), Ok(y)) => x != y,
                        _ => true,
                    }
                }
            }
            _ => false,
        };

        if need_copy {
            std::fs::copy(&src, &target).map_err(|e| format!("复制 {name} 失败：{e}"))?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o755));
            }
        }
    }

    Ok(dst)
}

/// 在脚本目录里找 caddy 可执行文件（安装器可把它放在这里）。
fn caddy_path(dir: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        let p = dir.join("caddy.exe");
        if p.exists() {
            return p;
        }
        PathBuf::from("caddy.exe")
    }
    #[cfg(not(windows))]
    {
        let p = dir.join("caddy");
        if p.exists() {
            return p;
        }
        PathBuf::from("caddy")
    }
}

// ==================== 统一执行入口 ====================

/// Windows PowerShell 5.1 默认按系统 ANSI 写 stdout/stderr（中文机器是 GBK 936），
/// 而这里一直按 UTF-8 读，于是「网关 / 度量 / 物理 / 出口」全变成乱码，
/// parse_links 一条都解析不出来。先试 UTF-8，不合法再退回 GBK。
fn decode_output(bytes: &[u8]) -> String {
    match std::str::from_utf8(bytes) {
        Ok(s) => s.to_string(),
        Err(_) => {
            let (cow, _, _) = encoding_rs::GBK.decode(bytes);
            cow.into_owned()
        }
    }
}
fn run_in(
    dir: &Path,
    program: &Path,
    args: &[&str],
    extra_env: &[(&str, &str)],
) -> Result<String, String> {
    let mut cmd = Command::new(program);
    cmd.args(args).current_dir(dir);

    // 去掉会把本地请求带去外部代理的环境变量
    for k in [
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "http_proxy",
        "https_proxy",
        "all_proxy",
    ] {
        cmd.env_remove(k);
    }
    for (k, v) in extra_env {
        cmd.env(k, v);
    }
    cmd.env("NO_PROXY", "*");
    cmd.env("no_proxy", "*");

    #[cfg(windows)]
    cmd.creation_flags(CREATE_NO_WINDOW);

    let out = output_with_timeout(cmd)?;

    let stdout = decode_output(&out.stdout);
    let stderr = decode_output(&out.stderr);

    if out.status.success() {
        Ok(if stderr.trim().is_empty() {
            stdout
        } else {
            format!("{stdout}\n{stderr}")
        })
    } else {
        Err(format!(
            "退出码 {:?}\n{}{}",
            out.status.code(),
            stdout,
            stderr
        ))
    }
}

/// 调脚本：按扩展名选解释器
fn run_script(app: &AppHandle, name: &str, args: &[&str]) -> Result<String, String> {
    let dir = ensure_scripts(app)?;
    let script = dir.join(name);
    if !script.is_file() {
        return Err(format!("脚本缺失：{}", script.display()));
    }

    #[cfg(windows)]
    {
        let _ = script;
        let args_owned: Vec<String> = args.iter().map(|s| s.to_string()).collect();
        let mut a: Vec<&str> = vec!["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"];
        let script_s = dir.join(name).to_string_lossy().to_string();
        a.push(&script_s);
        for x in &args_owned {
            a.push(x.as_str());
        }
        let ps = PathBuf::from("powershell.exe");
        run_in(&dir, &ps, &a, &[])
    }

    #[cfg(not(windows))]
    {
        let (program, mut a): (PathBuf, Vec<String>) = if name.ends_with(".py") {
            (PathBuf::from("/usr/bin/python3"), vec![])
        } else {
            (PathBuf::from("/bin/bash"), vec![])
        };
        let script_s = dir.join(name).to_string_lossy().to_string();
        a.push(script_s);
        for x in args {
            a.push((*x).to_string());
        }
        let refs: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
        run_in(&dir, &program, &refs, &[])
    }
}

// ==================== 链路解析 ====================

fn parse_links(output: &str) -> Vec<Link> {
    let mut out = Vec::new();
    for line in output.lines() {
        let t = line.trim();
        if !t.starts_with('[') {
            continue;
        }
        // 形如：[1] Wi-Fi   10.66.82.96  网关 10.66.80.1  度量 35  物理 | 出口 校园网
        let Some(rb) = t.find(']') else { continue };
        let Ok(index) = t[1..rb].trim().parse::<usize>() else {
            continue;
        };
        let rest = t[rb + 1..].trim();

        let Some(gw_pos) = rest.find("网关") else {
            continue;
        };
        let left = rest[..gw_pos].trim();
        let after_gw = rest[gw_pos + "网关".len()..].trim();

        let mut lparts = left.split_whitespace();
        let name = lparts.next().unwrap_or("").to_string();
        let ip = lparts.next().unwrap_or("").to_string();

        let mut parts = after_gw.split_whitespace();
        let gateway = parts.next().unwrap_or("").to_string();

        // 找 "度量 N"
        let mut metric: u32 = 0;
        let mut idx_metric = None;
        let tokens: Vec<&str> = parts.collect();
        for (i, tok) in tokens.iter().enumerate() {
            if *tok == "度量" {
                if let Some(v) = tokens.get(i + 1) {
                    metric = v.parse().unwrap_or(0);
                    idx_metric = Some(i + 1);
                }
                break;
            }
        }
        let start = idx_metric.map(|i| i + 1).unwrap_or(0);
        let tail = tokens.get(start..).unwrap_or(&[]);
        let physical = tail.first().map(|s| *s == "物理").unwrap_or(true);

        let egress = tail
            .iter()
            .position(|s| *s == "出口")
            .and_then(|i| tail.get(i + 1))
            .map(|s| s.to_string())
            .unwrap_or_else(|| "未知".to_string());

        if name.is_empty() || ip.is_empty() {
            continue;
        }

        out.push(Link {
            index,
            name,
            ip,
            gateway,
            metric,
            physical,
            egress,
        });
    }
    out
}

/// 从 `Key：Value` 形式的状态行里取值
#[allow(dead_code)]
fn pick<'a>(text: &'a str, key: &str) -> Option<&'a str> {
    for line in text.lines() {
        let t = line.trim_start_matches(|c: char| {
            c.is_ascii_digit() || c == '[' || c == ']' || c == ':' || c == ' '
        });
        let t = t.trim_start_matches(']').trim();
        if let Some(rest) = t.strip_prefix(key) {
            let rest = rest.trim_start_matches(['：', ':']).trim();
            if !rest.is_empty() {
                return Some(rest);
            }
        }
    }
    None
}

#[allow(dead_code)]
fn yes(v: Option<&str>) -> bool {
    match v {
        Some(s) => {
            s.contains('是') || s.starts_with("已") || s.contains("运行中") || s.contains("True")
        }
        None => false,
    }
}

// ==================== 命令：平台信息 ====================

#[tauri::command]
async fn platform_info(app: AppHandle) -> Result<PlatformInfo, String> {
    let dir = scripts_dir(&app)?;
    let caddy = caddy_path(&dir);
    let caddy_present = caddy.is_file() || {
        let mut c = Command::new(&caddy);
        c.arg("version");
        output_with_timeout(c)
            .map(|o| o.status.success())
            .unwrap_or(false)
    };

    Ok(PlatformInfo {
        os: std::env::consts::OS.to_string(),
        arch: std::env::consts::ARCH.to_string(),
        scripts_dir: dir.to_string_lossy().to_string(),
        caddy_present,
    })
}

// ==================== 命令：链路 ====================

#[tauri::command]
async fn list_links(app: AppHandle) -> Result<Vec<Link>, String> {
    #[cfg(windows)]
    let raw = run_script(&app, "split-proxy.ps1", &["-List"])?;
    #[cfg(not(windows))]
    let raw = run_script(&app, "split-proxy.py", &["--list"])?;

    Ok(parse_links(&raw))
}

#[tauri::command]
async fn probe_links(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        run_script(&app, "split-proxy.ps1", &["-SelfTest"])
    }
    #[cfg(not(windows))]
    {
        run_script(&app, "split-proxy.py", &["--probe"])
    }
}

// ==================== 命令：分流器 ====================

#[cfg(windows)]
fn find_split_pid() -> Option<u32> {
    let mut c = Command::new("powershell.exe");
    c.args([
            "-NoProfile",
            "-Command",
            "@(Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" | Where-Object { $_.CommandLine -like '*split-proxy.ps1*' -and $_.CommandLine -notlike '*Where-Object*' } | Select-Object -First 1 -ExpandProperty ProcessId)",
        ])
        .creation_flags(CREATE_NO_WINDOW);
    let out = output_with_timeout(c).ok()?;
    let s = String::from_utf8_lossy(&out.stdout);
    s.trim().parse::<u32>().ok()
}

#[cfg(not(windows))]
fn find_split_pid() -> Option<u32> {
    let mut c = Command::new("/bin/ps");
    c.args(["-axo", "pid=,command="]);
    let out = output_with_timeout(c).ok()?;
    let s = String::from_utf8_lossy(&out.stdout);
    for line in s.lines() {
        if line.contains("split-proxy.py") && !line.contains("grep") && !line.contains("ps -axo") {
            let pid = line.trim().split_whitespace().next()?;
            if let Ok(p) = pid.parse::<u32>() {
                return Some(p);
            }
        }
    }
    None
}

#[tauri::command]
async fn split_status(app: AppHandle) -> Result<SplitStatus, String> {
    let _ = app;
    let pid = find_split_pid();
    Ok(SplitStatus {
        running: pid.is_some(),
        port: 1080,
        pid,
    })
}

#[tauri::command]
async fn split_start(app: AppHandle, port: u16) -> Result<String, String> {
    if find_split_pid().is_some() {
        return Ok("分流器已在运行".to_string());
    }
    let dir = ensure_scripts(&app)?;
    let port_s = port.to_string();

    #[cfg(windows)]
    {
        let script = dir.join("split-proxy.ps1").to_string_lossy().to_string();
        // t25：日志目录显式传给脚本，确保与 read_log/open_path 的 runtime_dir() 同源，
        // 不依赖脚本自己的默认值（避免两边各猜一次路径而分叉）。
        let log_dir = runtime_dir().to_string_lossy().to_string();
        // 用 Start-Process 脱离父进程，避免 Tauri 退出时把分流器带走
        let cmdline = format!(
            "Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','{}','-Port','{}','-LogDir','{}' -WindowStyle Hidden",
            script, port_s, log_dir
        );
        run_in(
            &dir,
            Path::new("powershell.exe"),
            &["-NoProfile", "-Command", &cmdline],
            &[],
        )?;
    }

    #[cfg(not(windows))]
    {
        let script = dir.join("split-proxy.py").to_string_lossy().to_string();
        // t25：与 read_log/open_path 同一目录（runtime_dir），不再写脚本目录。
        let log_dir = runtime_dir();
        let _ = std::fs::create_dir_all(&log_dir);
        let log = log_dir.join("split-proxy.log");
        let log_s = log.to_string_lossy().to_string();
        // nohup + & 脱离 Tauri 生命周期
        let sh = format!(
            "nohup /usr/bin/python3 '{}' --port {} >> '{}' 2>&1 & echo $!",
            script, port_s, log_s
        );
        run_in(&dir, Path::new("/bin/sh"), &["-c", &sh], &[])?;
    }

    // 等端口起来
    for _ in 0..30 {
        std::thread::sleep(std::time::Duration::from_millis(400));
        if find_split_pid().is_some() {
            return Ok(format!("分流器已启动，端口 {port}"));
        }
    }
    Err("启动超时，请查看日志".to_string())
}

#[tauri::command]
async fn split_stop(app: AppHandle) -> Result<String, String> {
    let _ = app;
    let Some(pid) = find_split_pid() else {
        return Ok("分流器未在运行".to_string());
    };

    #[cfg(windows)]
    {
        let _ = Command::new("taskkill")
            .args(["/PID", &pid.to_string(), "/T", "/F"])
            .creation_flags(CREATE_NO_WINDOW)
            .output();
    }
    #[cfg(not(windows))]
    {
        let _ = Command::new("/bin/kill")
            .args(["-TERM", &pid.to_string()])
            .output();
    }

    for _ in 0..20 {
        std::thread::sleep(std::time::Duration::from_millis(250));
        if find_split_pid().is_none() {
            return Ok(format!("已停止分流器（PID {pid}）"));
        }
    }
    Err(format!("停止超时，PID {pid} 可能仍在运行"))
}

// ==================== 命令：Steam 社区直连 ====================

#[cfg(windows)]
#[allow(dead_code)]
fn port_listening(port: u16) -> bool {
    let out = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-Command",
            &format!(
                "if (@(Get-NetTCPConnection -LocalPort {} -State Listen -ErrorAction SilentlyContinue).Count -gt 0) {{ 1 }} else {{ 0 }}",
                port
            ),
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .output();
    match out {
        Ok(o) => String::from_utf8_lossy(&o.stdout).trim() == "1",
        Err(_) => false,
    }
}

#[cfg(not(windows))]
#[allow(dead_code)]
fn port_listening(port: u16) -> bool {
    let out = Command::new("/usr/sbin/lsof")
        .args(["-nP", &format!("-iTCP:{}", port), "-sTCP:LISTEN"])
        .output();
    match out {
        Ok(o) => o.status.success() && !String::from_utf8_lossy(&o.stdout).trim().is_empty(),
        Err(_) => false,
    }
}

// ==================== Steam 统一入口 ====================

/// 解析脚本输出的 KEY=VALUE（spec §4.1：只认 `[A-Z][A-Z0-9_]*`）
fn parse_kv(output: &str) -> std::collections::HashMap<String, String> {
    let mut map = std::collections::HashMap::new();
    for line in output.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim();
        let mut chars = key.chars();
        let Some(first) = chars.next() else { continue };
        if !first.is_ascii_uppercase() {
            continue;
        }
        if !chars.all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_') {
            continue;
        }
        map.insert(key.to_string(), value.trim().to_string());
    }
    map
}

fn kv_bool(map: &std::collections::HashMap<String, String>, key: &str) -> bool {
    map.get(key).map(|v| v == "1").unwrap_or(false)
}

fn kv_u8(map: &std::collections::HashMap<String, String>, key: &str) -> u8 {
    map.get(key).and_then(|v| v.parse::<u8>().ok()).unwrap_or(0)
}

fn kv_str(map: &std::collections::HashMap<String, String>, key: &str) -> String {
    map.get(key).cloned().unwrap_or_default()
}

fn channel(map: &std::collections::HashMap<String, String>, prefix: &str) -> ChannelState {
    ChannelState {
        enabled: kv_bool(map, &format!("{prefix}_ENABLED")),
        detail: kv_str(map, &format!("{prefix}_DETAIL")),
        error: kv_str(map, &format!("{prefix}_ERR")),
    }
}

fn parse_steam(output: &str) -> SteamStatus {
    let m = parse_kv(output);
    if m.is_empty() {
        return SteamStatus::unavailable(String::new());
    }
    let hosts_community = kv_u8(&m, "STEAM_HOSTS_COMMUNITY");
    // t46：STEAM_STALE_CH 只在 stale=1 时输出，逗号分隔；缺失 / 空串都按「无残留通道」处理
    let stale_channels: Vec<String> = kv_str(&m, "STEAM_STALE_CH")
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    // SteamOne 的统一汇总实际输出 CH_DL_PROXY（下载通道代理）；DL_PROXY 是
    // steam-download.ps1 自身 status 的旧键。优先取前者，并保留旧格式兼容。
    let ch_dl_proxy = kv_str(&m, "CH_DL_PROXY");
    let dl_proxy = if ch_dl_proxy.is_empty() {
        kv_str(&m, "DL_PROXY")
    } else {
        ch_dl_proxy
    };
    SteamStatus {
        caddy: kv_bool(&m, "SP_CADDY"),
        hosts: hosts_community == 1,
        ca: kv_bool(&m, "SP_CA"),
        port443: kv_bool(&m, "SP_PORT443"),
        enabled: kv_bool(&m, "STEAM_ENABLED"),
        partial: kv_bool(&m, "STEAM_PARTIAL"),
        admin: kv_bool(&m, "STEAM_ADMIN"),
        community: channel(&m, "CH_COMMUNITY"),
        cm: channel(&m, "CH_CM"),
        download: channel(&m, "CH_DL"),
        bond: channel(&m, "CH_BOND"),
        hosts_community,
        hosts_cm: kv_u8(&m, "STEAM_HOSTS_CM"),
        hosts_download: kv_u8(&m, "STEAM_HOSTS_DOWNLOAD"),
        err: kv_str(&m, "STEAM_ERR"),
        stale: kv_bool(&m, "STEAM_STALE"),
        stale_channels,
        dl_proxy,
    }
}

/// 与 run_script 相同，但进程非零退出也把输出带回来：
/// SteamOne 的 enable/disable 在 partial 时退出 1，前端仍要拿到完整字段。
#[cfg(windows)]
fn run_script_allow_fail(app: &AppHandle, name: &str, args: &[&str]) -> Result<String, String> {
    let dir = ensure_scripts(app)?;
    let script = dir.join(name);
    if !script.is_file() {
        return Err(format!("脚本缺失：{}", script.display()));
    }
    let script_s = script.to_string_lossy().to_string();
    let mut a: Vec<&str> = vec![
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        script_s.as_str(),
    ];
    a.extend_from_slice(args);
    let mut cmd = Command::new("powershell.exe");
    cmd.args(&a)
        .current_dir(&dir)
        .env_remove("HTTP_PROXY")
        .env_remove("HTTPS_PROXY")
        .env_remove("ALL_PROXY")
        .env_remove("http_proxy")
        .env_remove("https_proxy")
        .env_remove("all_proxy")
        .env("NO_PROXY", "*")
        .env("no_proxy", "*")
        .creation_flags(CREATE_NO_WINDOW);
    let out = output_with_timeout(cmd)?;
    let stdout = decode_output(&out.stdout);
    let stderr = decode_output(&out.stderr);
    if stderr.trim().is_empty() {
        Ok(stdout)
    } else {
        Ok(format!("{stdout}\n{stderr}"))
    }
}

#[tauri::command]
async fn steam_status(app: AppHandle) -> Result<SteamStatus, String> {
    // 采集绝不抛错：前端拿 enabled=false + STEAM_ERR 自己决定怎么显示（spec §8）
    #[cfg(windows)]
    {
        // t51：空闲快速路径——hosts 里没有任何我方 marker 就说明从未启用过任何通道。
        // 只读 hosts（毫秒级），不 spawn 任何子进程；hosts 读不到才退回脚本判断（保守，绝不误报）。
        if let Some((false, false, false)) = hosts_marker_presence() {
            return Ok(SteamStatus::idle(is_elevated()));
        }
        match run_script_allow_fail(&app, "SteamOne.ps1", &["-Action", "status", "-NoElevate"]) {
            Ok(out) => {
                let mut st = parse_steam(&out);
                if st.err.is_empty() && st.community.detail.is_empty() {
                    // 脚本没吐任何 KV：按契约返回全 false + 原因，绝不 Err
                    let snippet: String = out.chars().take(400).collect();
                    Ok(SteamStatus::unavailable(format!(
                        "SteamOne.ps1 未返回可解析的 KEY=VALUE：{}",
                        snippet.trim()
                    )))
                } else {
                    // 新汇总已经带 CH_DL_PROXY；只有旧版汇总两者都没给时才补读一次下载状态。
                    // 下载通道已就绪时才补读——未启用时 hosts 没有下载段，代理警示也没有意义。
                    if st.dl_proxy.is_empty() && st.download.enabled {
                        if let Ok(dout) = run_script_allow_fail(
                            &app,
                            "steam-download.ps1",
                            &["-Action", "status", "-NoElevate"],
                        ) {
                            let dkv = parse_kv(&dout);
                            st.dl_proxy = kv_str(&dkv, "DL_PROXY");
                        }
                    }
                    Ok(st)
                }
            }
            Err(e) => Ok(SteamStatus::unavailable(format!("状态采集失败：{e}"))),
        }
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Ok(SteamStatus::unavailable(String::new()))
    }
}

/// 一次 PowerShell 取回三项状态，返回 (caddy 在跑, 443 在听, 根证书已装)
#[cfg(windows)]
#[allow(dead_code)]
fn steam_probe_all() -> (bool, bool, bool) {
    let script = r#"$c=@(Get-Process -Name caddy -ErrorAction SilentlyContinue).Count -gt 0; $p=@(Get-NetTCPConnection -LocalPort 443 -State Listen -ErrorAction SilentlyContinue).Count -gt 0; $a=@(Get-ChildItem Cert:\LocalMachine\Root -ErrorAction SilentlyContinue | Where-Object { $_.Subject -like '*Caddy Local Authority*' }).Count -gt 0; Write-Output "$c $p $a""#;
    let out = Command::new("powershell.exe")
        .args(["-NoProfile", "-Command", script])
        .creation_flags(CREATE_NO_WINDOW)
        .output();
    match out {
        Ok(o) => {
            let s = String::from_utf8_lossy(&o.stdout);
            let parts: Vec<&str> = s.split_whitespace().collect();
            (
                parts.first().map(|v| *v == "True").unwrap_or(false),
                parts.get(1).map(|v| *v == "True").unwrap_or(false),
                parts.get(2).map(|v| *v == "True").unwrap_or(false),
            )
        }
        Err(_) => (false, false, false),
    }
}

#[cfg(windows)]
#[allow(dead_code)]
fn find_caddy_pid() -> Option<u32> {
    let out = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-Command",
            "@(Get-Process -Name caddy -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Id)",
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .ok()?;
    String::from_utf8_lossy(&out.stdout).trim().parse().ok()
}

#[cfg(not(windows))]
fn find_caddy_pid() -> Option<u32> {
    let out = Command::new("/usr/bin/pgrep")
        .args(["-x", "caddy"])
        .output()
        .ok()?;
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .next()?
        .trim()
        .parse()
        .ok()
}

#[allow(dead_code)]
fn read_hosts() -> Result<String, String> {
    #[cfg(windows)]
    let path = PathBuf::from(std::env::var("SystemRoot").unwrap_or_else(|_| "C:\\Windows".into()))
        .join("System32\\drivers\\etc\\hosts");
    #[cfg(not(windows))]
    let path = PathBuf::from("/etc/hosts");

    std::fs::read_to_string(&path).map_err(|e| format!("读 hosts 失败：{e}"))
}

#[allow(dead_code)]
fn ca_trusted(dir: &Path) -> bool {
    #[cfg(windows)]
    {
        let _ = dir;
        let out = Command::new("powershell.exe")
            .args([
                "-NoProfile",
                "-Command",
                "@(Get-ChildItem Cert:\\LocalMachine\\Root | Where-Object { $_.Subject -like '*Caddy Local Authority*' }).Count",
            ])
            .creation_flags(CREATE_NO_WINDOW)
            .output();
        matches!(out, Ok(o) if String::from_utf8_lossy(&o.stdout).trim() != "0")
    }
    #[cfg(not(windows))]
    {
        let _ = dir;
        let out = Command::new("/usr/bin/security")
            .args([
                "find-certificate",
                "-c",
                "Caddy Local Authority",
                "-a",
                "/Library/Keychains/System.keychain",
            ])
            .output();
        matches!(out, Ok(o) if o.status.success())
    }
}

#[tauri::command]
async fn steam_enable(app: AppHandle) -> Result<String, String> {
    // 唯一入口：SteamOne 自己提一次权（UAC），再按顺序拉起三个子通道（I-4）
    #[cfg(windows)]
    {
        run_script_allow_fail(&app, "SteamOne.ps1", &["-Action", "enable"])
    }
    #[cfg(not(windows))]
    {
        Err("Steam 统一入口仅支持 Windows".into())
    }
}

#[tauri::command]
async fn steam_disable(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        run_script_allow_fail(&app, "SteamOne.ps1", &["-Action", "disable"])
    }
    #[cfg(not(windows))]
    {
        Ok("已跳过（非 Windows）".into())
    }
}

/// t46/t47：清理残留直连配置（hosts 段还在但中继没跑）。
/// 与 enable 同一条路：SteamOne.ps1 自己提权（单次 UAC），这里只把 stdout 原样带回。
/// UAC 被拒时脚本会吐 STEAM_CODE=error + STEAM_ERR，这里翻成人话错误，方便前端直接显示。
#[tauri::command]
async fn steam_heal(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        let out = run_script_allow_fail(&app, "SteamOne.ps1", &["-Action", "heal"])?;
        let kv = parse_kv(&out);
        let code = kv.get("STEAM_CODE").map(|s| s.as_str()).unwrap_or("");
        let err = kv.get("STEAM_ERR").map(|s| s.as_str()).unwrap_or("");
        if code == "error" && steam_err_is_elevation(err) {
            return Err(format!("需要管理员权限才能清理残留：{err}"));
        }
        Ok(out)
    }
    #[cfg(not(windows))]
    {
        Err("Steam 统一入口仅支持 Windows".into())
    }
}

/// UAC 取消 / 提权失败的错误文本（Get-ElevationMessage 的几种写法）
fn steam_err_is_elevation(err: &str) -> bool {
    ["UAC", "提权", "管理员权限", "1223", "740", "取消", "拒绝"]
        .iter()
        .any(|k| err.contains(k))
}

#[tauri::command]
async fn steam_test(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        run_script_allow_fail(&app, "SteamOne.ps1", &["-Action", "test", "-NoElevate"])
    }
    #[cfg(not(windows))]
    {
        Err("Steam 统一入口仅支持 Windows".into())
    }
}

/// 重新选优下载 CDN（可选指定主机名），输出 DL_* KEY=VALUE
#[tauri::command]
async fn steam_select_cdn(app: AppHandle, host: Option<String>) -> Result<String, String> {
    #[cfg(windows)]
    {
        let mut args: Vec<String> = vec!["-Action".into(), "select".into()];
        if let Some(h) = host {
            if !h.trim().is_empty() {
                args.push("-Hosts".into());
                args.push(h.trim().to_string());
            }
        }
        let refs: Vec<&str> = args.iter().map(|s| s.as_str()).collect();
        run_script_allow_fail(&app, "steam-download.ps1", &refs)
    }
    #[cfg(not(windows))]
    {
        let _ = (app, host);
        Err("下载通道选优仅支持 Windows".into())
    }
}

/// 解除/恢复 Steam 下载限速（只改备份后的 config.vdf，restore-config 可一键还原）
#[tauri::command]
async fn steam_unthrottle(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        run_script_allow_fail(
            &app,
            "steam-download.ps1",
            &["-Action", "enable", "-NoHosts", "-Unthrottle"],
        )
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Err("下载通道仅支持 Windows".into())
    }
}

// ==================== 命令：日志与下载 ====================

fn parse_cm(output: &str) -> CmStatus {
    let get = |k: &str| -> Option<String> {
        let prefix = format!("{k}=");
        output
            .lines()
            .find(|l| l.starts_with(&prefix))
            .map(|l| l[prefix.len()..].trim().to_string())
    };
    CmStatus {
        enabled: get("CM_ENABLED").map(|v| v == "1").unwrap_or(false),
        pid: get("CM_PID").and_then(|v| v.parse().ok()).unwrap_or(0),
        listeners: get("CM_LISTENERS")
            .and_then(|v| v.parse().ok())
            .unwrap_or(0),
        dcs: get("CM_DC").and_then(|v| v.parse().ok()).unwrap_or(0),
        hosts: get("CM_HOSTS").map(|v| v == "1").unwrap_or(false),
        hosts_error: get("CM_HOSTS_ERR").unwrap_or_default(),
        hosts_stale: get("CM_HOSTS_STALE").map(|v| v == "1").unwrap_or(false),
        hosts_admin: get("CM_HOSTS_ADMIN").map(|v| v == "1").unwrap_or(false),
    }
}

#[tauri::command]
async fn cm_status(app: AppHandle) -> Result<CmStatus, String> {
    if !cfg!(windows) {
        return Ok(CmStatus {
            enabled: false,
            pid: 0,
            listeners: 0,
            dcs: 0,
            hosts: false,
            hosts_error: String::new(),
            hosts_stale: false,
            hosts_admin: false,
        });
    }
    let out = run_script(&app, "cm-splitter.ps1", &["-Action", "status"])?;
    Ok(parse_cm(&out))
}

#[tauri::command]
async fn cm_enable(app: AppHandle) -> Result<String, String> {
    if !cfg!(windows) {
        return Err("CM 直连中继目前仅支持 Windows".into());
    }
    run_script(&app, "cm-splitter.ps1", &["-Action", "enable"])
}

#[tauri::command]
async fn cm_disable(app: AppHandle) -> Result<String, String> {
    if !cfg!(windows) {
        return Ok("已跳过（非 Windows）".into());
    }
    run_script(&app, "cm-splitter.ps1", &["-Action", "disable"])
}

#[tauri::command]
async fn cm_test(app: AppHandle) -> Result<String, String> {
    if !cfg!(windows) {
        return Err("CM 直连中继目前仅支持 Windows".into());
    }
    run_script(&app, "cm-splitter.ps1", &["-Action", "test"])
}
/// S13：运行期产物目录。四个 PowerShell 脚本的默认 StateDir/LogDir 与本函数同口径 ——
/// `%LOCALAPPDATA%\SteamUnified`，取不到回退 `%TEMP%\SteamUnified`。
/// 日志/备份不再写进 `resources/`（打包资源目录），这里必须拼同一个目录才算读到。
fn runtime_dir() -> PathBuf {
    let base = std::env::var_os("LOCALAPPDATA")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir);
    base.join("SteamUnified")
}

/// 日志文件映射（spec v1.1 §4.7 / K1）：四个已知 kind 显式匹配，未知字符串才回落 access.log。
/// 已知 kind 但文件不存在时由 `read_log_file` 返回空串，绝不回落 access.log（K1b）。
fn log_file_name(kind: &str) -> &'static str {
    match kind {
        "split" => "split-proxy.log",
        "cm" => "cm-splitter.log",
        "download" => "steam-download.log",
        "steamone" => "steam-one.log",
        _ => "access.log",
    }
}

fn read_log_file(dir: &Path, kind: &str, tail: usize) -> Result<String, String> {
    let p = dir.join(log_file_name(kind));
    if !p.is_file() {
        return Ok(String::new());
    }
    let text = std::fs::read_to_string(&p).map_err(|e| format!("读日志失败：{e}"))?;
    let lines: Vec<&str> = text.lines().collect();
    let start = lines.len().saturating_sub(tail);
    Ok(lines[start..].join("\n"))
}

#[tauri::command]
async fn read_log(_app: AppHandle, kind: String, tail: usize) -> Result<String, String> {
    let dir = runtime_dir();
    read_log_file(&dir, &kind, tail)
}

/// K1b：open_path 与 read_log 用同一套 kind 映射；文件不存在时退到脚本目录。
fn open_target(dir: &Path, kind: &str) -> PathBuf {
    let path = match kind {
        "dir" => dir.to_path_buf(),
        "split" => dir.join("split-proxy.log"),
        "cm" => dir.join("cm-splitter.log"),
        "download" => dir.join("steam-download.log"),
        "steamone" => dir.join("steam-one.log"),
        _ => dir.join("access.log"),
    };
    if path.exists() {
        path
    } else {
        dir.to_path_buf()
    }
}

#[tauri::command]
async fn open_path(_app: AppHandle, kind: String) -> Result<(), String> {
    // S13：与 read_log 同一个运行期目录；目录不存在时先建出来，避免 explorer 打开失败。
    let dir = runtime_dir();
    let _ = std::fs::create_dir_all(&dir);
    let target = open_target(&dir, &kind);
    #[cfg(windows)]
    {
        Command::new("explorer")
            .arg(target)
            .creation_flags(CREATE_NO_WINDOW)
            .spawn()
            .map_err(|e| format!("打开失败：{e}"))?;
    }
    #[cfg(not(windows))]
    {
        Command::new("/usr/bin/open")
            .arg(target)
            .spawn()
            .map_err(|e| format!("打开失败：{e}"))?;
    }
    Ok(())
}

#[tauri::command]
async fn download_test(
    app: AppHandle,
    url: String,
    threads: u32,
    chunk_mb: u32,
) -> Result<String, String> {
    #[cfg(windows)]
    {
        let t = threads.to_string();
        let c = chunk_mb.to_string();
        let port = "1080";
        run_script(
            &app,
            "multi-fetch.ps1",
            &["-Url", &url, "-Threads", &t, "-ChunkMB", &c, "-Proxy", port],
        )
    }
    #[cfg(not(windows))]
    {
        let t = threads.to_string();
        let c = chunk_mb.to_string();
        run_script(
            &app,
            "multi-fetch.sh",
            &[
                "--url",
                &url,
                "--threads",
                &t,
                "--chunk-mb",
                &c,
                "--proxy",
                "127.0.0.1:1080",
            ],
        )
    }
}

// ==================== 命令：P2P 直连 ====================

/// 统一调用 p2p-ctl.ps1。所有开关参数都是可选的，只把给了的拼进命令行。
/// 输出是 `KEY=VALUE` 形式的纯文本，由前端解析，Rust 侧不关心字段含义。
#[cfg(windows)]
#[allow(clippy::too_many_arguments)]
fn p2p_call(
    app: &AppHandle,
    action: &str,
    peer: Option<String>,
    port: Option<u16>,
    spray: Option<u16>,
    local_udp: Option<u16>,
    peer_udp: Option<u16>,
    worker: Option<String>,
    room: Option<String>,
    provider: Option<String>,
    local_port: Option<u16>,
) -> Result<String, String> {
    let mut owned: Vec<String> = vec!["-Action".to_string(), action.to_string()];

    let mut push_num = |flag: &str, v: Option<u16>| {
        if let Some(n) = v {
            owned.push(flag.to_string());
            owned.push(n.to_string());
        }
    };
    push_num("-Port", port);
    push_num("-Spray", spray);
    push_num("-LocalUdp", local_udp);
    push_num("-PeerUdp", peer_udp);
    push_num("-LocalPort", local_port);

    let mut push_text = |flag: &str, v: Option<String>| {
        if let Some(s) = v {
            let t = s.trim().to_string();
            if !t.is_empty() {
                owned.push(flag.to_string());
                owned.push(t);
            }
        }
    };
    push_text("-Peer", peer);
    push_text("-Worker", worker);
    push_text("-Room", room);
    push_text("-Provider", provider);

    let refs: Vec<&str> = owned.iter().map(|s| s.as_str()).collect();
    run_script(app, "p2p-ctl.ps1", &refs)
}

#[tauri::command]
async fn p2p_status(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        p2p_call(
            &app, "status", None, None, None, None, None, None, None, None, None,
        )
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Ok(String::new())
    }
}

/// 问 STUN 拿公网映射 + 判断 NAT 类型 + 测中继可达性。约 10–20 秒。
#[tauri::command]
async fn p2p_probe(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        p2p_call(
            &app, "probe", None, None, None, None, None, None, None, None, None,
        )
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Err("P2P 直连目前仅支持 Windows".into())
    }
}

#[tauri::command]
async fn p2p_tunnels(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        p2p_call(
            &app,
            "tunnel-list",
            None,
            None,
            None,
            None,
            None,
            None,
            None,
            None,
            None,
        )
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Err("P2P 直连目前仅支持 Windows".into())
    }
}

#[tauri::command]
async fn p2p_worker(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        p2p_call(
            &app,
            "worker-code",
            None,
            None,
            None,
            None,
            None,
            None,
            None,
            None,
            None,
        )
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Err("P2P 直连目前仅支持 Windows".into())
    }
}

/// 三通道的开关统一走这里：action ∈ hole-start / hole-stop / relay-start /
/// relay-stop / tunnel-start / tunnel-stop / status / probe / tunnel-list
#[tauri::command]
#[allow(clippy::too_many_arguments)]
async fn p2p_run(
    app: AppHandle,
    action: String,
    peer: Option<String>,
    port: Option<u16>,
    spray: Option<u16>,
    local_udp: Option<u16>,
    peer_udp: Option<u16>,
    worker: Option<String>,
    room: Option<String>,
    provider: Option<String>,
    local_port: Option<u16>,
) -> Result<String, String> {
    #[cfg(windows)]
    {
        p2p_call(
            &app, &action, peer, port, spray, local_udp, peer_udp, worker, room, provider,
            local_port,
        )
    }
    #[cfg(not(windows))]
    {
        let _ = (
            &app, action, peer, port, spray, local_udp, peer_udp, worker, room, provider,
            local_port,
        );
        Err("P2P 直连目前仅支持 Windows".into())
    }
}

// ==================== UU 本机修复 ====================

#[cfg(windows)]
fn uu_call(app: &AppHandle, action: &str) -> Result<String, String> {
    run_script_allow_fail(app, "uu-ctl.ps1", &["-Action", action])
}

#[tauri::command]
async fn uu_status(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        uu_call(&app, "status")
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Err("UU 本机修复仅支持 Windows 10/11 x64".into())
    }
}

#[tauri::command]
async fn uu_enable(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        uu_call(&app, "enable")
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Err("UU 本机修复仅支持 Windows 10/11 x64".into())
    }
}

#[tauri::command]
async fn uu_disable(app: AppHandle) -> Result<String, String> {
    #[cfg(windows)]
    {
        uu_call(&app, "disable")
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Err("UU 本机修复仅支持 Windows 10/11 x64".into())
    }
}

// ==================== 入口 ====================

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![
            platform_info,
            list_links,
            probe_links,
            split_status,
            split_start,
            split_stop,
            steam_status,
            steam_enable,
            steam_disable,
            steam_test,
            steam_heal,
            read_log,
            open_path,
            download_test,
            steam_select_cdn,
            steam_unthrottle,
            updater::check_update,
            updater::install_update,
            updater::cancel_update,
            updater::update_progress,
            updater::open_release_page,
            cm_status,
            cm_enable,
            cm_disable,
            cm_test,
            p2p_status,
            p2p_probe,
            p2p_tunnels,
            p2p_worker,
            p2p_run,
            uu_status,
            uu_enable,
            uu_disable,
        ])
        .setup(|app| {
            // 启动即刷新：只做文件比对/复制，不启动任何子进程。
            if let Err(err) = ensure_scripts(app.handle()) {
                eprintln!("[startup] 刷新内置脚本失败: {err}");
            }
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("启动 Tauri 应用失败");
}
#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str =
        "SP_CADDY=1\r\nSP_PID=1234\r\nSP_PORT443=1\r\nSP_CA=1\r\nSTEAM_ACTION=status\r
STEAM_CODE=partial\r
STEAM_ENABLED=0\r
STEAM_PARTIAL=1\r
STEAM_ADMIN=1\r
STEAM_DRYRUN=0\r
STEAM_HOSTS_COMMUNITY=1\r
STEAM_HOSTS_CM=2\r
STEAM_HOSTS_DOWNLOAD=0\r
CH_COMMUNITY_ENABLED=1\r
CH_COMMUNITY_DETAIL=Caddy 运行中\r
CH_COMMUNITY_ERR=\r
CH_CM_ENABLED=0\r
CH_CM_DETAIL=未启用\r
CH_DL_ENABLED=0\r
CH_DL_DETAIL=未启用\r
CH_BOND_ENABLED=0\r
STEAM_ERR=CM：hosts 段过期\r
";

    #[test]
    fn parses_steamone_output() {
        let st = parse_steam(SAMPLE);
        assert!(st.caddy);
        assert!(st.hosts);
        assert!(!st.enabled);
        assert!(st.partial);
        assert!(st.admin);
        assert!(st.community.enabled);
        assert_eq!(st.community.detail, "Caddy 运行中");
        assert_eq!(st.hosts_cm, 2);
        assert_eq!(st.hosts_download, 0);
        assert!(st.err.contains("hosts 段过期"));

        // t47：残留 / 代理字段（t46 真实 KV：STEAM_STALE=1 / STEAM_STALE_CH=download；t45：DL_PROXY）
        let stale =
            parse_steam("STEAM_STALE=1\nSTEAM_STALE_CH=download\nDL_PROXY=127.0.0.1:7897\n");
        assert!(stale.stale);
        assert_eq!(stale.stale_channels, vec!["download".to_string()]);
        assert_eq!(stale.dl_proxy, "127.0.0.1:7897");

        // 真实 SteamOne 汇总键是 CH_DL_PROXY；不能被空 DL_PROXY 或旧键覆盖。
        let live = parse_steam("CH_DL_ENABLED=1\nCH_DL_PROXY=127.0.0.1:7897\nCH_DL_PROXY_HOSTS=cache10-hkg1.steamcontent.com\n");
        assert_eq!(live.dl_proxy, "127.0.0.1:7897");
        let both = parse_steam("CH_DL_PROXY=127.0.0.1:7897\nDL_PROXY=127.0.0.1:1080\n");
        assert_eq!(both.dl_proxy, "127.0.0.1:7897");
        let only_legacy = parse_steam("DL_PROXY=127.0.0.1:1080\n");
        assert_eq!(only_legacy.dl_proxy, "127.0.0.1:1080");
    }

    #[test]
    fn empty_output_is_safe() {
        let st = parse_steam("");
        assert!(!st.enabled);
        assert!(!st.partial);
        assert!(st.err.is_empty());
        assert_eq!(st.hosts_community, 0);
        // t47：缺失字段不能 panic，按无残留 / 无代理处理
        assert!(!st.stale);
        assert!(st.stale_channels.is_empty());
        assert!(st.dl_proxy.is_empty());
    }

    #[test]
    fn ignores_non_kv_noise_and_lowercase() {
        let st = parse_steam("乱七八糟的行\nfoo=bar\nCH_DL_ENABLED=1\n说明：STEAM_ENABLED=1\n");
        assert!(st.download.enabled);
        assert!(!st.enabled);
    }

    // K1：四个已知 kind 显式映射，未知才回落 access.log。
    #[test]
    fn log_kind_mapping_is_explicit() {
        assert_eq!(log_file_name("split"), "split-proxy.log");
        assert_eq!(log_file_name("cm"), "cm-splitter.log");
        assert_eq!(log_file_name("download"), "steam-download.log");
        assert_eq!(log_file_name("steamone"), "steam-one.log");
        assert_eq!(log_file_name("whatever"), "access.log");
        assert_eq!(log_file_name(""), "access.log");
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let mut dir = std::env::temp_dir();
        dir.push(format!(
            "su-test-{}-{}-{}",
            tag,
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).expect("建临时目录失败");
        dir
    }

    // K1b：已知 kind 文件不存在 → 空串，且绝不回落 access.log。
    #[test]
    fn known_kind_missing_file_never_falls_back() {
        let dir = temp_dir("log-missing");
        std::fs::write(dir.join("access.log"), "SENTINEL\n").unwrap();

        assert_eq!(read_log_file(&dir, "download", 10).unwrap(), "");
        assert_eq!(read_log_file(&dir, "steamone", 10).unwrap(), "");
        assert_eq!(read_log_file(&dir, "cm", 10).unwrap(), "");
        assert_eq!(read_log_file(&dir, "split", 10).unwrap(), "");
        // 未知 kind 才回落 access.log
        assert_eq!(read_log_file(&dir, "nope", 10).unwrap(), "SENTINEL");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn read_log_tail_returns_last_lines() {
        let dir = temp_dir("log-tail");
        std::fs::write(dir.join("steam-download.log"), "a\nb\nc\n").unwrap();
        assert_eq!(read_log_file(&dir, "download", 2).unwrap(), "b\nc");
        assert_eq!(read_log_file(&dir, "download", 0).unwrap(), "");
        let _ = std::fs::remove_dir_all(&dir);
    }

    // open_path：已知 kind 文件不存在时退到脚本目录，不抛错。
    #[test]
    fn open_target_falls_back_to_dir() {
        let dir = temp_dir("open-target");
        assert_eq!(open_target(&dir, "download"), dir);
        assert_eq!(open_target(&dir, "steamone"), dir);
        assert_eq!(open_target(&dir, "dir"), dir);
        std::fs::write(dir.join("steam-one.log"), "x").unwrap();
        assert_eq!(open_target(&dir, "steamone"), dir.join("steam-one.log"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    // S13：read_log/open_path 与四个脚本共用同一个运行期目录（%LOCALAPPDATA%\SteamUnified）。
    #[test]
    fn runtime_dir_ends_with_steamunified() {
        let d = runtime_dir();
        assert_eq!(d.file_name().and_then(|s| s.to_str()), Some("SteamUnified"));
        assert!(!d.as_os_str().is_empty());
    }

    // t26/F16：临时目录守卫——测试无论成功还是 panic，都会在作用域结束时删掉整棵临时目录，
    // 失败路径也不留垃圾；绝不再碰 %LOCALAPPDATA%\SteamUnified（真实运行期目录）。
    struct TempDirGuard(std::path::PathBuf);
    impl Drop for TempDirGuard {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn unique_temp_dir(tag: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        std::env::temp_dir().join(format!("su-{tag}-{}-{nanos}", std::process::id()))
    }

    // t25/t26：split 日志写入与读取必须同源（runtime_dir + split-proxy.log）。
    // 纯路径断言：不做任何目录 I/O，尤其不创建/改动真实 runtime_dir。
    #[test]
    fn split_log_path_matches_read_side() {
        let dir = runtime_dir();
        let expected = dir.join("split-proxy.log");
        assert_eq!(log_file_name("split"), "split-proxy.log");
        assert_eq!(dir.join(log_file_name("split")), expected);
    }

    // t26/F16：split 日志读取语义（尾 N 行 / tail=0 空串 / 文件不存在空串且不回落 access.log）。
    // 只在 std::env::temp_dir() 下的唯一子目录里往返，结束后由 TempDirGuard 删除；
    // 同目录放一个 access.log 诱饵，证明缺失 split-proxy.log 时读的是空串而不是 access.log。
    #[test]
    fn split_log_roundtrip_in_temp_dir() {
        let dir = unique_temp_dir("split-log");
        let _guard = TempDirGuard(dir.clone());
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("access.log"), "DECOY").unwrap();
        let p = dir.join("split-proxy.log");
        std::fs::write(&p, "l1\nl2\nl3\n").unwrap();
        assert_eq!(read_log_file(&dir, "split", 2).unwrap(), "l2\nl3");
        assert_eq!(read_log_file(&dir, "split", 0).unwrap(), "");
        std::fs::remove_file(&p).unwrap();
        assert_eq!(read_log_file(&dir, "split", 5).unwrap(), "");
        // 诱饵仍在：split 缺失时没有回落 access.log（K1b）。
        assert_eq!(read_log_file(&dir, "access", 5).unwrap(), "DECOY");
    }

    // S2：超时看门狗可用环境变量缩短（默认常量 120s）。
    #[test]
    fn command_timeout_is_bounded_and_configurable() {
        assert_eq!(COMMAND_TIMEOUT_SECS, 120);
        let d = command_timeout();
        assert!(d.as_secs() >= 1 && d.as_secs() <= COMMAND_TIMEOUT_SECS);
    }

    // S2：看门狗真的会 kill 掉不返回的进程，并给出「等待授权超时」。
    #[test]
    #[cfg(windows)]
    fn command_timeout_kills_hung_process() {
        let mut c = Command::new("powershell.exe");
        c.args(["-NoProfile", "-Command", "Start-Sleep -Seconds 10"]);
        let started = std::time::Instant::now();
        let r = output_with_timeout_dur(c, std::time::Duration::from_millis(600));
        assert!(r.is_err(), "应当超时失败");
        let msg = r.unwrap_err();
        assert!(
            msg.contains("等待授权超时"),
            "错误串应含等待授权超时：{msg}"
        );
        assert!(
            started.elapsed() < std::time::Duration::from_secs(8),
            "看门狗应在超时后尽快返回，实际 {:?}",
            started.elapsed()
        );
    }

    // t51：hosts marker 扫描是空闲快速路径的唯一判据——必须准确、纯内存。
    #[test]
    fn hosts_marker_scan_detects_each_block() {
        let none = "# hosts\r\n127.0.0.1 localhost\r\n";
        assert_eq!(scan_hosts_markers(none.as_bytes()), (false, false, false));

        let all = format!(
            "{}\n{}\n{}\n",
            STEAM_MARK_COMMUNITY, STEAM_MARK_CM, STEAM_MARK_DOWNLOAD
        );
        assert_eq!(scan_hosts_markers(all.as_bytes()), (true, true, true));
        assert_eq!(
            scan_hosts_markers(STEAM_MARK_CM.as_bytes()),
            (false, true, false)
        );

        // hosts 可能是 UTF-16 LE：按码元取低字节后仍应命中
        let mut utf16 = vec![0xFF, 0xFE];
        for b in STEAM_MARK_DOWNLOAD.as_bytes() {
            utf16.push(*b);
            utf16.push(0);
        }
        assert_eq!(scan_hosts_markers(&utf16), (false, false, true));
    }

    // t51：空闲快速路径返回的状态必须是「全未启用 + 无残留 + 无代理」，且带上廉价 admin。
    #[test]
    fn idle_status_is_all_disabled_and_cheap() {
        let st = SteamStatus::idle(true);
        assert!(st.admin);
        assert!(!st.enabled);
        assert!(!st.caddy && !st.hosts && !st.port443 && !st.ca);
        assert!(!st.community.enabled && !st.cm.enabled && !st.download.enabled);
        assert!(!st.stale);
        assert!(st.stale_channels.is_empty());
        assert!(st.dl_proxy.is_empty());
        assert!(st.err.is_empty());
    }
}
