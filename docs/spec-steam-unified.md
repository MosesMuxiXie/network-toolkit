# Steam 一键直连 —— 合并规格与下载通道技术方案

| 项 | 值 |
| --- | --- |
| 文档 ID | `spec-steam-unified` |
| 版本 | **1.1（现行）**；1.0 于 2026-12-10 冻结，逐条修订见 §12（v1.0 条目原样保留） |
| 任务 | t1 / architect（首版）；**t12 / architect（v1.1 修订）** |
| 规范路径（唯一权威） | `parallel-network-adaptors/docs/spec-steam-unified.md` |
| 实现根目录 | `parallel-network-adaptors/`（下文所有相对路径均以此为准） |
| 契约地位 | 本文件是 t2 / t3 / t4 / t5 / t6 / t7 / t15 的**唯一契约**。字段名、参数名、marker、返回结构**逐字生效**；v1.1 新增字段（`SP_CA_WAS_PRESENT`、`SP_CA_REMOVED`）同样逐字生效。 |
| 冲突裁决 | 本文件与任务描述、既有脚本、README 冲突时，**以本文件为准**；实现方如认定本文件有技术错误，必须先改本文件（并在 §11 记录），不得在代码里私自偏离。 |

---

## 0. 为什么要有这份文档

Steam 标签页现在是三块互不相干的东西：Caddy 域前置（社区）、CM 分片中继（在线）、多线程下载测试（带宽）。三者各自写 hosts、各自弹 UAC、各自有一套状态字段，用户点了三次开关、可能弹三次 UAC，还不知道到底哪一块生效了。

本规格把三块**合并成一个入口**，并新增第四条通道（真实 CDN 选优 + 回环 TCP 透传中继 + 按连接轮换网卡叠加带宽），并把「可回滚」「单次 UAC」「失败不互相拖累」写成可验收的条款。

`m00001` 的团队目标原文："把 Steam 标签页里分散的「社区反代 / CM 中继 / 分流」合并成一个入口……并保证可回滚、单次 UAC。"

---

## 1. 目标与非目标

### 1.1 目标

- G1 单入口：Steam 页只有一个主开关，一次点击把**社区 / 商店 / 在线(CM) / 下载**四条通道一起拉起；一个「关闭」把四条一起还原；一个「自检」把四条一起体检。
- G2 四通道状态可见：社区商店、在线 CM、下载通道、带宽叠加各有一行独立状态（绿/黄/灰 + 一句人读摘要 + 失败原因）。
- G3 下载通道：从 Steam 自己的 `content_log.txt` 里找出**真实**的 `*.steamcontent.com` 主机名（日志缺失时用内置候选兜底）→ 解析候选 IP → 并行 Range 测速选优 → 每个主机名 hosts 映射到 `127.0.0.10+N` → 每个回环 IP 在 443/80 起**端到端 TCP 透传**中继 → 出站**按连接轮换**绑定不同网卡源地址，让 Steam 的多连接下载跨链路叠加。
- G4 单次 UAC：每次 `enable` / 每次 `disable` **最多一次** UAC 提权。
- G5 完全回滚：hosts 三段精确删除、中继进程停止、`config.vdf` 有备份可还原；不装驱动、不加路由、不改全局 DNS、不改系统代理。
- G6 可测试：所有脚本支持 `-DryRun` 与 `-HostsFile`，可在临时 hosts 与隔离目录上离线验证，不需要管理员、不需要真实 CDN。
- G7 降级不伤：**任何**通道失败只影响自己，其余通道照常；**绝不**给未就绪的通道写 hosts（死回环比不加更糟）。

### 1.2 非目标

- N1 不做代理、不做 VPN、不做流量伪装；下载通道**禁止 TLS 终结、禁止安装任何证书**（Steam 内容下载校验 Valve 自带 CA，本机 MITM 必然失败）。
- N2 不承诺「单条 TCP 提速」。一条 TCP 连接只能走一条链路；叠加只在 Steam 开多连接并发时出现（§5.9）。
- N3 不保证覆盖 Steam 全部 CDN 主机名：hosts 是逐名字映射，Steam 运行时选了没被映射的名字就走直连（良性降级，不阻断）。
- N4 不处理 Steam 登录/api 域名（`steamcommunity.com` 之外的 `api.steampowered.com`、`login.steampowered.com`）的网络问题；社区通道只管 `steamcommunity.com` / `www.steamcommunity.com`（沿用既有 Caddy 配置）。
- N5 不改 `steam-community-proxy/`、`parallel-network-adaptors/steam-community/` 这两份历史副本的脚本；二者不参与打包，`ensure_scripts` 只读 `desktop/resources/`。

---

## 2. 总架构

### 2.1 组件

| 组件 | 文件 | 职责 | 归属任务 |
| --- | --- | --- | --- |
| 统编排 | `desktop/resources/SteamOne.ps1` | 单次提权、按序启停三通道、聚合状态、合并自检、合并日志 | t3 |
| 社区通道 | `desktop/resources/SteamProxy.ps1` | Caddy 起停、根证书、`steamcommunity.com` hosts 块 | t3 增量改造 |
| CM 通道 | `desktop/resources/cm-splitter.ps1` + `CmSplitter.cs` | 分片中继、`SteamCM` hosts 块 | t3 增量改造 |
| 下载通道 | `desktop/resources/steam-download.ps1` + `SteamDownloadRelay.cs` | CDN 发现/选优、`SteamDownload` hosts 块、回环 TCP 透传中继、`config.vdf` 备份还原 | t2 |
| 前端 | `desktop/index.html`、`desktop/src/main.js`、`desktop/src/style.css` | 单入口 UI、四通道状态、折叠高级项、合并日志 | t4 |
| Rust 命令层 | `desktop/src-tauri/src/lib.rs` | 命令契约、脚本落地（`ensure_scripts`）、日志/路径 | t3 |

### 2.2 IP / 端口分配（硬约束）

| 用途 | 监听地址 | 端口 | 说明 |
| --- | --- | --- | --- |
| 社区/商店（Caddy） | `127.0.0.1` | 443 | Caddyfile 里站点名 `https://steamcommunity.com` 经 hosts 解析到 127.0.0.1，故只绑 127.0.0.1，**不得**改绑 `0.0.0.0` |
| 在线 CM（分片中继） | `127.0.0.2` – `127.0.0.25` | 27015–27036 | 既有设计，24 DC × 22 端口 = 528 监听 |
| 下载通道（透传中继） | `127.0.0.10` – `127.0.0.25` | **443 与 80** | 与 CM 的 IP 段重叠是**允许且安全**的：端口集合不相交（443/80 vs 27015–27036） |
| 分流代理（现有功能） | `127.0.0.1` | 1080 | 与本次改动无关 |

**I-2 不变量**：下载中继只允许绑 `127.0.0.x`（x≥10），不得绑 `0.0.0.0`、不得绑 `127.0.0.1`（那是 Caddy 的）。任何实现改动必须重新检查「端口集合不相交」。

`127.0.0.0/8` 在 Windows 上整段都是 loopback，无需 `netsh` 添加地址，这是本方案能零驱动、零残留的前提。

### 2.3 数据流

```
Steam ──DNS(hosts)──► 127.0.0.10:443 ──► SteamDownloadRelay（纯字节 pump）
                                             └─► 出站 socket 按连接轮换 Bind 到 WLAN / 以太网 源 IP
                                                 └─► 真实 CDN IP:443（TLS 由 Steam 自己与 CDN 协商，中继不参与）
```

关键点：中继**只看 TCP**，一个字节都不改，所以 SNI、Host、证书验证全部端到端成立。

---

## 3. 统一入口 UI 规格（t4 契约）

### 3.1 结构（`#pane-steam` 只允许以下结构，不得保留旧的 CM/社区双卡）

```
[总体卡]
  ● 状态灯  #steam-dot
  主标题    #steam-state        已直连 / 部分可用 / 未开启
  副标题    #steam-meta         一句话说明当前生效的通道
[主控按钮]
  #btn-steam-on        一键直连 Steam（社区 + 商店 + 在线 + 下载）
  #btn-steam-off       关闭
  #btn-steam-selfcheck 自检
[四通道行]（每行：灯 + 名称 + 摘要 + 详情）
  #ch-community-dot / #ch-community-state / #ch-community-detail
  #ch-cm-dot        / #ch-cm-state        / #ch-cm-detail
  #ch-dl-dot        / #ch-dl-state        / #ch-dl-detail
  #ch-bond-dot      / #ch-bond-state      / #ch-bond-detail
[折叠高级项] <details id="steam-advanced">
  #btn-cm-enable  #btn-cm-disable  #btn-cm-test
  #btn-dl-enable  #btn-dl-disable  #btn-dl-select  #btn-dl-test
  #chk-dl-unthrottle
  #btn-steam-log  #btn-clear-steam-log
[合并日志]
  #log-steam
```

`<details id="steam-advanced">` 默认折叠。折叠区内的按钮**不得**在主区域重复出现。

### 3.2 状态语义（前端渲染规则，逐条实现）

| 条件 | `#steam-dot` | `#steam-state` | `#steam-meta` |
| --- | --- | --- | --- |
| `status.overall == true` | `dot on` | 已直连 | 社区/商店、在线、下载全部就绪 |
| `status.partial == true` | `dot warn` | 部分可用 | 「N/3 通道就绪 · 第一个失败的通道名:原因」 |
| 其它 | `dot off` | 未开启 | 一键直连 Steam 社区、商店、在线与下载 |

通道行灯：`enabled ? on : (error ? warn : off)`；`#ch-*-detail` 显示 `detail`，`title` 显示 `error`（空则显示 detail）。

通道 ⇄ 字段映射（**字段名以 §4.6 为准**）：

| 通道行 | 来源 | 就绪判定 |
| --- | --- | --- |
| `#ch-community-*` | `status.community` | `enabled` |
| `#ch-cm-*` | `status.cm` | `enabled` |
| `#ch-dl-*` | `status.download` | `enabled` |
| `#ch-bond-*` | `status.bond` | `enabled`（这是**提示性**通道，不计入 `overall`） |

### 3.3 交互规则

- 三个主按钮互斥禁用：任一操作进行中，三个都 `disabled`，完成后恢复。
- `#btn-steam-on` 成功但 `status.partial == true` 时，**不得**显示「完成」；状态栏与日志必须写明「部分可用：<失败通道> <原因>」。
- 轮询：只保留**一个** 15s 定时器拉 `steam_status`；删除原来 CM 的独立 15s 轮询（`refreshCm` 不再单独挂 timer，可由 `renderSteam` 内部顺带渲染兼容字段）。
- 合并日志：单一日志 `#log-steam`，每行前缀来源标签，着色区分：
  - `[社区]` 绿系、`[CM]` 青系、`[下载]` 蓝系、`[带宽]` 紫系、`[总控]` 灰白。
  - 实现方式：`log("steam", "[下载] xxx")`，或 `log("steam", text, level, tag)`；两种都行，但标签必须是上表四个之一或 `[总控]`。
- 高级项动作：
  - `#btn-dl-select` → `invoke("steam_select_cdn", { host: null })`，把返回的 `DL_HOST_n_*` 解析成一张候选表追加到日志。
  - `#chk-dl-unthrottle` → 勾选后 `#btn-dl-enable` 调 `invoke("steam_select_cdn")` 之外，还需把「解除限速」意图传给下载通道：统一走 `steam_enable` 无法带参数，因此**约定**：勾选状态由前端存在 `localStorage["steam.unthrottle"]`，`#btn-dl-enable` 点击时调用**新命令** `steam_enable` 不带参，再单独调 `steam_download_unthrottle`？——**否决**。改为：高级区提供独立按钮 `#btn-dl-unthrottle`（`title`：备份 config.vdf 后清除下载限速键），点击调用 `steam_select_cdn` 之外的专用命令见 §4.6 `steam_unthrottle`。**不做复选框。**
- 日志清空只清 DOM（`#log-steam.textContent = ""`），不动文件。

---

## 4. 命令契约（逐字定义，允许前后端并行）

### 4.0 通用约定（所有脚本、所有命令）

| 编号 | 约定 |
| --- | --- |
| C1 | 输出为纯文本 `KEY=VALUE`，每行一条，`KEY` 必须匹配 `^[A-Z][A-Z0-9_]*$`，`VALUE` 内不得含 `\r`/`\n`；多余空白折叠为单个空格；`VALUE` 长度上限 240 字符，超出截断并追加 `…`。 |
| C2 | `KEY=VALUE` 之外**不得**输出任何装饰行（无横幅、无进度点、无「完成」提示）。人读信息一律走 `*_DETAIL` / `*_ERR` / `*_HINT` 字段。 |
| C3 | 字段输出顺序**固定**（按本文表格顺序），便于 diff 与测试。 |
| C4 | 字段名与枚举值必须 ASCII；`*_DETAIL` / `*_ERR` 允许中文（Rust 侧 `decode_output` 已做 UTF-8 → GBK 兜底）。 |
| C5 | `status` / `test` 恒退出码 `0`（参数非法除外）；`enable` / `disable` 成功或「部分成功」`0`，整体失败 `1`。 |
| C6 | 所有脚本 `$ErrorActionPreference = 'Continue'`，顶层 `try/catch` 兜底：任何未捕获异常必须转成 `*_ERR=<可读原因>` 并保证退出码正确，不得抛栈。 |
| C7 | 所有新增/改造脚本必须支持：`-DryRun`（不落盘、不起进程、不提权）、`-HostsFile <path>`（覆盖 hosts 路径）、`-StateDir <path>`（覆盖状态/日志/PID 目录）、`-NoElevate`（禁止自提权）。 |
| C8 | 当 `-HostsFile` 指向非系统 hosts 或给了 `-DryRun` 时，**禁止**尝试提权（测试路径必须无 UAC）。 |
| C9 | 脚本不得硬编码用户目录；一律 `$PSScriptRoot` / `$env:SystemRoot` / `$env:APPDATA` / 注册表读 Steam 路径。 |
| C10 | 所有 `VALUE` 中的路径用完整路径（不缩写）。 |
| C11 | 幂等：重复 `enable` / `disable` 必须返回成功且不产生重复块、不重复弹 UAC。 |
| C12 | **全链路 120 秒超时**（v1.1 新增）：三层都必须有界，任一环节 120 s 未返回即放弃本轮——①**脚本层**：`SteamOne.ps1` 等待每个子脚本 ≤ `-TimeoutSec`（默认 120，参数可缩到 5 用于测超时路径），`steam-download.ps1` 等待中继起/停就绪 ≤ 120 s；②**Rust 层**：每个 `steam_*` 命令 120 s 未结束即返回 `Err`，不得无限 `output()`；③**前端层**：每次 `invoke` 的 `await` 120 s 后放弃并复位按钮，不得永久 busy。 |
| C13 | 超时**不得留半成品**：脚本层超时后走该通道的回滚路径（停本次起的进程、删本次写的块、还原备份），`*_ERR` 以「超时」二字开头并写明环节；Rust/前端超时只放弃等待、不改状态，但必须把「超时」文案显示给用户（§9）。超时**不得**被当成成功，也不得把 `*_HOSTS` 从 `1` 改成 `1`。 |

### 4.1 状态码枚举（`*_HOSTS` 三态，三处共用）

| 值 | 含义 |
| --- | --- |
| `0` | 不存在该块 |
| `1` | 块存在且内容与当前期望**完全一致** |
| `2` | 块存在但内容过期（数量/映射与当前表不符，或块残缺） |

### 4.2 `SteamOne.ps1`（t3 新增）

```powershell
param(
    [ValidateSet('enable','disable','status','test')][string]$Action = 'status',
    [string]$HostsFile  = '',        # 覆盖 hosts 路径（测试）
    [string]$StateDir   = '',        # 覆盖状态/日志目录（测试）
    [switch]$DryRun,                 # 不落盘/不起进程/不提权
    [switch]$NoElevate,              # 禁止自提权
    [switch]$AsChild,                # 提权子进程标记（防递归）
    [string]$ResultFile = '',        # 子进程 KV 回传文件
    [switch]$NoCommunity,            # 高级：跳过社区通道
    [switch]$NoCm,                   # 高级：跳过 CM 通道
    [switch]$NoDownload,             # 高级：跳过下载通道
    [int]$TimeoutSec    = 120,       # v1.1：§4.0 C12 的脚本层上限（每个子进程的等待秒数；测试可缩到 5）
)
```

日志：`<StateDir>\steam-one.log`（默认 `$PSScriptRoot`），每次调用追加一段 `[时间] ACTION ...`，并在段尾追加完整 KV 输出，便于 t5 取证据。

#### 4.2.1 `-Action status` 字段（**逐字**）

| 字段 | 类型 | 取值 | 说明 |
| --- | --- | --- | --- |
| `STEAM_ACTION` | enum | `status`/`enable`/`disable`/`test` | 回显 |
| `STEAM_CODE` | enum | `ok`/`partial`/`error` | 机器可判定的总结果 |
| `STEAM_ENABLED` | 0/1 | | 三条功能通道（社区/CM/下载）全部 `enabled=1` **且** hosts 三段均为 `1` |
| `STEAM_PARTIAL` | 0/1 | | 至少一条功能通道 `enabled=1`，但未全绿 |
| `STEAM_ADMIN` | 0/1 | | 当前进程是否管理员 |
| `STEAM_ELEVATED` | 0/1 | | 本次调用是否为提权子进程 |
| `STEAM_DRYRUN` | 0/1 | | 是否 DryRun |
| `STEAM_HOSTS_PATH` | path | | 实际使用的 hosts 路径 |
| `STEAM_HOSTS_COMMUNITY` | 0/1/2 | | 见 §4.1 |
| `STEAM_HOSTS_CM` | 0/1/2 | | |
| `STEAM_HOSTS_DOWNLOAD` | 0/1/2 | | |
| `STEAM_HOSTS_ERR` | string | | 仅读取/写入 hosts 出错时出现 |
| `CH_COMMUNITY_ENABLED` | 0/1 | | 社区/商店通道就绪 |
| `CH_COMMUNITY_DETAIL` | string | | 例：`Caddy 运行中 PID 1234 · 443 已监听 · 根证书已信任` |
| `CH_COMMUNITY_ERR` | string | | 失败原因（空则不输出） |
| `CH_CM_ENABLED` | 0/1 | | |
| `CH_CM_PID` | int | | 无则 `0` |
| `CH_CM_LISTENERS` | int | | |
| `CH_CM_DC` | int | | |
| `CH_CM_DETAIL` | string | | 例：`监听 528 · DC 24 · 主机已映射` |
| `CH_CM_ERR` | string | | |
| `CH_DL_ENABLED` | 0/1 | | |
| `CH_DL_PID` | int | | |
| `CH_DL_LISTENERS` | int | | 443+80 合计 |
| `CH_DL_MAPPED` | int | | 已映射主机名个数 |
| `CH_DL_DETAIL` | string | | 例：`3 个 CDN 主机 · 6 个监听 · 出口 2 条（WLAN, 以太网）` |
| `CH_DL_ERR` | string | | |
| `CH_BOND_ENABLED` | 0/1 | | 提示性：下载中继在跑 **且** 可用出口网卡 ≥2 **且** 曾观测到 ≥2 条出口各自有字节 |
| `CH_BOND_LINKS` | int | | 可用出口网卡数 |
| `CH_BOND_LINK_NAMES` | csv | | 例：`WLAN,Ethernet 2` |
| `CH_BOND_DETAIL` | string | | 例：`2 条链路，按连接轮换（当前 6 条活动连接）`；单链路时：`只有 1 条链路，单连接不能叠加` |
| `CH_BOND_ERR` | string | | |
| `STEAM_ERR` | string | | 总控级错误（如 UAC 被取消） |
| `STEAM_HINT` | string | | 需要用户动作时的提示（如「需彻底退出 Steam 再启动」） |

`STEAM_CODE` 判定：`STEAM_ENABLED=1` → `ok`；否则 `STEAM_PARTIAL=1` → `partial`；否则 `error`。

#### 4.2.2 `-Action enable`

顺序（**不得**调换）：预检 → 需要则单次提权 → 社区 → CM → 下载 → 汇总。

1. 预检：解析 hosts 路径、检查 `$PSScriptRoot` 下脚本齐备（缺 `SteamProxy.ps1` / `cm-splitter.ps1` / `steam-download.ps1` 各自只关掉对应通道，不整体失败）。
2. 若 `-not $IsAdmin` **且** `-not $NoElevate` **且** `-not $DryRun` **且** hosts 为系统路径：
   - `Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','<本脚本>','-Action','enable','-AsChild','-ResultFile','<tmp>'`，`-Wait`，超时 `TimeoutSec`。
   - 读回 `<tmp>`，原样打印到 stdout，退出码取子进程退出码。
   - `Win32Exception.NativeErrorCode == 1223` → `STEAM_ERR=UAC 授权被取消（1223）：写入 hosts 需要管理员权限`，退出码 `1`；`== 740` → `STEAM_ERR=UAC 无法弹出（740）：当前不在交互桌面`。
   - **这是本次调用唯一的提权点**；子脚本一律以 `-NoElevate` 调用（见 §6.2）。
3. 社区：`SteamProxy.ps1 -Action enable -NoElevate -NoGui [-HostsFile X] [-DryRun]`（`-Action enable` 为 t3 新增别名，等价原 `-EnableQuiet`）。
4. CM：`cm-splitter.ps1 -Action enable -NoElevate [-HostsFile X] [-DryRun]`。
5. 下载：`steam-download.ps1 -Action enable -NoElevate [-HostsFile X] [-StateDir Y] [-DryRun]`。
6. 每步 `try/catch` 包裹，失败写 `CH_x_ERR` 并继续下一步（**I-8**）。
7. 汇总：重新采集一次三通道状态（不重复起进程，直接读脚本 `-Action status`），输出 §4.2.1 全部字段 + `STEAM_HINT=下载通道生效需彻底退出 Steam 再启动`（当 `CH_DL_ENABLED=1` 时）。

`enable` 的 `-DryRun`：完整走完「发现 → 解析 → 选优（可用 `-MapFile` 免网络）→ 计算块」，输出 `STEAM_DRYRUN=1` 与三通道 `*_DETAIL`，不写 hosts、不起进程、不提权。

#### 4.2.3 `-Action disable`

逆序关闭：下载 → CM → 社区 → 汇总。同样**一次**提权（若需要）。要求：

- 必须确认三段 hosts 块全部消失（`STEAM_HOSTS_*=0`），否则 `STEAM_ERR` 说明哪段没删掉。
- 幂等：全关状态下再调一次返回 `STEAM_ENABLED=0`、`STEAM_CODE=ok`、退出码 `0`。
- UAC 被取消时：进程仍尽力停掉同用户的中继（能停就停），但 hosts 未清 → `STEAM_ERR=UAC 授权被取消（1223），hosts 三段未清除`，`STEAM_CODE=partial`，退出码 `1`。

#### 4.2.4 `-Action test`

逐通道自检并汇总，恒退出码 `0`。除 §4.2.1 全部字段外追加：

| 字段 | 取值 | 说明 |
| --- | --- | --- |
| `TEST_COMMUNITY_OK` | 0/1 | 取 `SP_TEST_OK` |
| `TEST_COMMUNITY_HTTP` | int | 本地反代返回码 |
| `TEST_COMMUNITY_MS` | int | 总耗时 ms |
| `TEST_CM_OK` | 0/1 | CM 抽查 `403` 计数 ≥ 一半 |
| `TEST_CM_HIT` | int | CM 抽查命中数 |
| `TEST_CM_TOTAL` | int | CM 抽查总数 |
| `TEST_DL_OK` | 0/1 | 下载中继握手成功数 ≥1 且直连/经中继都不为 0 |
| `TEST_DL_DIRECT_MBPS` | number | 未启用时 `0` |
| `TEST_DL_RELAY_MBPS` | number | |
| `TEST_OK` | int | 通过的通道数（0–3，不含 bond） |
| `TEST_TOTAL` | int | 固定 `3` |

`test` **不得**改动任何状态（不写 hosts、不启停进程）；对未启用的通道输出 `*_OK=0` + `*_DETAIL=未启用，已跳过`。

### 4.3 `steam-download.ps1`（t2 新增）

```powershell
param(
    [ValidateSet('status','enable','disable','test','select','restore-config','run')][string]$Action = 'status',

    # --- 通用（C7）---
    [string]$HostsFile = '',
    [string]$StateDir  = '',
    [switch]$DryRun,
    [switch]$NoElevate,
    [switch]$NoHosts,                # 只起停中继，不碰 hosts（编排层复用）

    # --- 发现 / 选优 ---
    [string]$Hosts      = '',        # 逗号分隔主机名，覆盖自动发现
    [string]$ContentLog = '',        # 覆盖 content_log.txt 路径
    [string]$MapFile    = '',        # 注入 {host,ip,port} 表，测试用；给了就完全跳过网络
    [switch]$NoProbe,                # 跳过测速（只用 RTT/可达性）
    [string]$ProbeUrl   = '',        # Range 测速 URL 模板；缺省从 content_log 抽
    [int]$ProbeBytes    = 4194304,   # 4 MB
    [int]$ProbeRounds   = 4,         # 每主机并行 4 个 Range 分片
    [int]$MaxHosts      = 8,
    [int]$BaseIndex     = 10,        # 127.0.0.10 + N
    [int]$ListenPort    = 443,       # 测试可改 8443（hosts 无法带端口，仅测试用）
    [int]$MaxConns      = 256,
    [int]$IdleSec       = 60,

    # --- Steam 侧 ---
    [switch]$Unthrottle,             # 允许改 config.vdf（备份后清 DownloadThrottleKbps）

    # --- 提权子进程 ---
    [switch]$AsChild,
    [string]$ResultFile = ''
)
```

#### 4.3.1 字段（`status` / `enable` / `disable` 共用；`enable`/`disable` 输出最终态）

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `DL_ACTION` | enum | 回显 |
| `DL_CODE` | enum | `ok`/`partial`/`error` |
| `DL_ENABLED` | 0/1 | 中继进程存活 **且** 至少一个监听在听 |
| `DL_PID` | int | 无则 `0` |
| `DL_LISTENERS` | int | 443 + 80 合计 |
| `DL_PORTS` | csv | 恒为 `443,80`（80/443 均为必需键；任一绑不上 → 整通道回滚，见 §5.6） |
| `DL_HOSTS` | 0/1/2 | 下载块三态（§4.1） |
| `DL_HOSTS_PATH` | path | |
| `DL_HOSTS_ERR` | string | |
| `DL_MAPPED` | int | hosts 里已映射的主机名数 |
| `DL_TARGETS` | int | 状态文件里 `state=ok` 的目标数 |
| `DL_PROBE_MODE` | enum | `range`/`handshake`/`mapfile` |
| `DL_IFACES` | int | 可用出口网卡数 |
| `DL_IFACE_NAMES` | csv | |
| `DL_CONNS` | int | 当前活动连接数 |
| `DL_BYTES_IN` | int | 客户端→CDN 累计字节 |
| `DL_BYTES_OUT` | int | CDN→客户端累计字节 |
| `DL_EGRESS_HITS` | csv | 例：`WLAN=3,Ethernet 2=2`（各出口承接过的连接数） |
| `DL_STATE` | path | 状态文件路径 |
| `DL_LOG` | path | 日志路径 |
| `DL_CONFIG` | enum | `untouched`/`throttled-cleared`/`restored`/`skipped:<原因>` |
| `DL_DRYRUN` | 0/1 | |
| `DL_ERR` | string | |
| `DL_HINT` | string | |

#### 4.3.2 `select` 追加字段（每主机一组，`n` 从 1 开始，最多 `MaxHosts`）

| 字段 | 例 | 说明 |
| --- | --- | --- |
| `DL_HOST_1` | `cache1-hkg1.steamcontent.com` | 主机名 |
| `DL_HOST_1_IP` | `103.28.54.100` | 选中的 CDN IP |
| `DL_HOST_1_MAP` | `127.0.0.10` | 分配的 loopback |
| `DL_HOST_1_RTT` | `38` | 握手 RTT（ms，取 N 次中位数） |
| `DL_HOST_1_MBPS` | `12.34` | Range 实测吞吐；`handshake` 模式为 `0` |
| `DL_HOST_1_SCORE` | `0.812` | 归一化综合分，越大越好 |
| `DL_HOST_1_STATE` | `ok` / `fail:<原因>` / `skip:<原因>` | `skip:ipv6-only`、`skip:no-a-record`、`skip:unreachable`、`skip:overflow` |
| `DL_HOST_1_CANDS` | `4` | 解析到的候选 A 记录数 |

`select` 结束后把结果写入状态文件（§4.4），并在 `DL_CODE=ok` 时**不**自动改 hosts（改 hosts 是 `enable` 的职责）；但若中继已在运行，`select` 必须重启中继以加载新表（重启后仍需 `enable`/`-Action enable -NoHosts` 才落 hosts）。

#### 4.3.3 `test` 字段

| 字段 | 说明 |
| --- | --- |
| `DL_TEST_OK` | 0/1 |
| `DL_TEST_TOTAL` | 尝试的主机数 |
| `DL_TEST_HIT` | 成功数 |
| `DL_TEST_<host>_DIRECT_MBPS` | 不挂 hosts 时的直连吞吐 |
| `DL_TEST_<host>_RELAY_MBPS` | 经 `127.0.0.10+N:443` 的吞吐 |
| `DL_TEST_<host>_STATE` | `ok`/`fail:<原因>` |
| `DL_TEST_ERR` | |

#### 4.3.4 `restore-config`

把最近一份 `config.vdf.bak.*` 复制回 Steam 的 `config.vdf`，校验 SHA256 一致后输出 `DL_CONFIG=restored`、`DL_CONFIG_PATH=<path>`；无备份则 `DL_CODE=error`、`DL_ERR=没有可还原的 config.vdf 备份`。

#### 4.3.5 `run`

内部入口（被 `enable` 以隐藏窗口方式拉起）：加载 `SteamDownloadRelay.cs`、按状态文件建监听、写 PID 文件、死循环。`-DryRun` 时只校验绑定可行并输出计划监听列表后退出。

### 4.4 状态文件（`steam-download.state.json`）

位置：`<StateDir>\steam-download.state.json`。UTF-8 无 BOM。**中继只信这个文件，不查系统 DNS**（§5.5 的 I-9）。

```json
{
  "version": 1,
  "generated": "2026-12-10T09:20:00+08:00",
  "probe_mode": "range",
  "listen_ports": [443, 80],
  "ifaces": [
    { "name": "WLAN", "ip": "10.66.81.134", "ifindex": 12 },
    { "name": "Ethernet 2", "ip": "192.168.0.2", "ifindex": 7 }
  ],
  "hosts": [
    { "host": "cache1-hkg1.steamcontent.com", "ip": "103.28.54.100",
      "port": 443, "map": "127.0.0.10", "rtt_ms": 38, "mbps": 12.34,
      "score": 0.812, "state": "ok" }
  ],
  "config": { "path": "C:\\Program Files (x86)\\Steam\\config\\config.vdf",
              "backup": "C:\\...\\scripts\\config.vdf.bak.20261210-092000",
              "sha256": "…", "action": "untouched" }
}
```

`map` 是**唯一**的「回环 IP → 真实目标」绑定关系；中继必须按自己 bind 的 IP 去查表，而不是按主机名。

### 4.5 `SteamProxy.ps1` / `cm-splitter.ps1` 增量（t3）

两者**保留**现有全部参数与开关（GUI、`-Test`、`-EnableQuiet`、`-DisableQuiet`、`-NoElevate`、`-ResultFile`…），只做以下**追加**，不得改既有行为：

```powershell
# SteamProxy.ps1 追加参数
[string]$Action = ''        # ''|status|enable|disable|test，非空时进入无界面模式
[string]$HostsFile = ''
[switch]$DryRun
[switch]$NoGui
# 既有 -Test / -EnableQuiet / -DisableQuiet 保留为别名：
#   -Test        == -Action test
#   -EnableQuiet == -Action enable
#   -DisableQuiet== -Action disable
```

`SteamProxy.ps1 -Action status` 字段：

| 字段 | 说明 |
| --- | --- |
| `SP_CADDY` | 0/1 进程存活 |
| `SP_PID` | int |
| `SP_PORT443` | 0/1 `127.0.0.1:443` 在听 |
| `SP_CA` | 0/1 根证书在 `LocalMachine\Root` |
| `SP_CA_WAS_PRESENT` | **-1/0/1**，语义**钉死为「本次 `enable` 执行时点」**：在 `enable` 把根证书导入 `LocalMachine\Root` **之前**，store 里是否已存在同一张 authority（按 Subject + Thumbprint 匹配 `Caddy Local Authority`）。`1` = 用户原本就有 / 别的工具装的 / 上次 enable 遗留；`0` = 确实没有、本次要新装。**该事实必须在 enable 时点持久化**到 `%LOCALAPPDATA%\SteamUnified\ca-state.txt`（单字符 `0`/`1`，UTF-8 无 BOM；`-StateDir` 覆盖时随之搬走），`disable` **只读这条记录**，**不得**用「disable 时点 store 里还有没有」反推。记录缺失 / 读不出 → 输出 `-1`（未知），按「保留、不删」处理并在 `disable` 上置 `SP_CODE=partial` + 可读 `SP_HINT`（不猜测、不删除）；`disable` 结束按结果回写或删除该文件，避免跨轮次污染。只有 `enable` / `disable` 输出，`status` 省略（v1.1 新增；v1.1.2 钉死取值来源与记录缺失行为） |
| `SP_CA_REMOVED` | 0/1 本次调用是否**真的**删除了根证书（v1.1 新增；`WAS_PRESENT=1` 时恒为 `0`） |
| `SP_CA_AFTER` | 0/1 删除动作之后回读 `LocalMachine\Root` 的结论（v1.1 起 `disable` 必须输出，用于证明没删错） |
| `SP_HOSTS` | 0/1/2 社区块三态 |
| `SP_HOSTS_PATH` | path |
| `SP_HOSTS_ERR` | |
| `SP_DETAIL` | 一行摘要 |
| `SP_ERR` | |

`SteamProxy.ps1 -Action test` 追加字段：

| 字段 | 取值 | 说明 |
| --- | --- | --- |
| `SP_TEST_SNI` | `blocked`/`open`/`unknown` | 既有 `Test-SniBlocked` 结论 |
| `SP_TEST_IP` | string | 探测到的真实 IP |
| `SP_TEST_HTTP` | int | 本地反代返回码；未取到为 `0` |
| `SP_TEST_TLS_MS` | int | 本地 TLS 握手耗时 ms |
| `SP_TEST_OK` | 0/1 | 社区通道自检总判定 |

`cm-splitter.ps1` 增量：
- `-Action enable` / `-Action disable` 必须**尊重** `-NoElevate`（当前实现里 `-Action enable` 硬编码 `Set-HostsState $true $true`，忽略该开关——这是「单次 UAC」的**必修缺陷**）。
- 追加 `-HostsFile`、`-DryRun`；`-DryRun` 时只计算块与监听计划，不写 hosts、不起子进程。
- 追加 `CM_HOSTS_PATH`、`CM_DRYRUN` 字段（其余 `CM_*` 字段名不变，避免破坏旧前端）。
- **块内容不变**（`# === SteamCM BEGIN/END ===` + 24 行），marker 一个字符都不许改，否则老块变孤儿。

### 4.6 Rust 命令（`desktop/src-tauri/src/lib.rs`，t3）

```rust
#[derive(Serialize, Clone, Debug)]
pub struct ChannelState {
    pub enabled: bool,
    pub detail: String,   // 空串表示无摘要
    pub error: String,    // 空串表示无错误
}

#[derive(Serialize, Clone, Debug)]
pub struct SteamStatus {
    // ---- 旧字段：保留，禁止删除（旧前端/第三方调用仍在用）----
    pub caddy: bool,
    pub hosts: bool,
    pub ca: bool,
    pub port443: bool,
    pub enabled: bool,

    // ---- 新字段 ----
    pub partial: bool,
    pub admin: bool,
    pub community: ChannelState,
    pub cm: ChannelState,
    pub download: ChannelState,
    pub bond: ChannelState,
    pub hosts_community: u8,   // 0/1/2
    pub hosts_cm: u8,
    pub hosts_download: u8,
    pub err: String,           // 总控级错误，空串表示无
}
```

命令与签名（**逐字**）：

| 命令 | 签名 | 行为 |
| --- | --- | --- |
| `steam_status` | `async fn steam_status(app: AppHandle) -> Result<SteamStatus, String>` | 调 `SteamOne.ps1 -Action status`，解析 KV；**解析失败或脚本缺失不得返回 `Err`**，须返回全 `false` 的 `SteamStatus` 且 `err` 写明原因 |
| `steam_enable` | `async fn steam_enable(app: AppHandle) -> Result<String, String>` | 调 `SteamOne.ps1 -Action enable`，返回原始 KV 文本 |
| `steam_disable` | `async fn steam_disable(app: AppHandle) -> Result<String, String>` | 同上 `disable` |
| `steam_test` | `async fn steam_test(app: AppHandle) -> Result<String, String>` | 同上 `test` |
| `steam_select_cdn` | `async fn steam_select_cdn(app: AppHandle, host: Option<String>) -> Result<String, String>` | 调 `steam-download.ps1 -Action select`，`host` 非空则加 `-Hosts <host>` |
| `steam_unthrottle` | `async fn steam_unthrottle(app: AppHandle) -> Result<String, String>` | 调 `steam-download.ps1 -Action enable -NoHosts -Unthrottle`；返回 KV |

解析规则（`parse_steam`）：
- 逐行正则 `^([A-Z][A-Z0-9_]*)=(.*)$`，同名字段**后出现者覆盖前者**。
- 布尔：`"1" => true`，其余 `false`（不接受 `"true"`）。
- 数字：`parse().unwrap_or(0)`，**不得**因解析失败返回 `Err`。
- `detail`/`error` 缺失 → 空串。
- `hosts_*` 缺失 → `0`。

兼容别名（保留，不得删）：`cm_status` / `cm_enable` / `cm_disable` / `cm_test` 继续走 `cm-splitter.ps1`；`download_test` 继续走 `multi-fetch.ps1`。

`ensure_scripts` 的 `names` 追加：`"SteamOne.ps1"`、`"steam-download.ps1"`、`"SteamDownloadRelay.cs"`。复制策略保持现状（文本按内容比对，`caddy(.exe)` 按 mtime/大小）。

### 4.7 `read_log` / `open_path` 扩展（t3）

`read_log(kind: String, tail: usize)`（v1.1：映射与回落写实）：

| `kind` | 文件 | 文件不存在时 | 备注 |
| --- | --- | --- | --- |
| `split` | `split-proxy.log` | 返回空串 | 不变 |
| `cm` | `cm-splitter.log` | 返回空串 | 不变 |
| `download` | `steam-download.log` | 返回空串（**不得**回落到 `access.log`） | v1.1 强调 |
| `steamone` | `steam-one.log` | 返回空串（**不得**回落到 `access.log`） | v1.1 强调 |
| 其它 | `access.log` | 返回空串 | 不变（社区 Caddy 访问日志） |

- **四个已知 kind 必须逐个显式匹配**（Rust 侧 `match` 分支各有其事），`_ =>` 只允许接「真的不认识的字符串」；把 `download`/`steamone` 落进通配分支视为**契约违反**（现象是静默给错文件、无报错）。
- `tail` 语义不变：取文件末尾 N 行；**`tail <= 0` 返回空串**（取末尾 0 行即空串；**不视为 200**）。
- 失败语义：**文件不存在**返回空串（`lib.rs:1094-1096`）；**读取失败**（权限/编码）返回 `Err("读日志失败：<原始信息>")`（`lib.rs:1097`）——`read_log` 不因日志缺失而报错，但会把真读失败如实上报。

`open_path(kind: String)`（v1.1：补 `download`/`steamone` 与统一兜底）：

| `kind` | 目标 | 目标不存在时 |
| --- | --- | --- |
| `dir` | 脚本目录 | — |
| `split` | `split-proxy.log` | 退化为 `dir` |
| `cm` | `cm-splitter.log` | 退化为 `dir` |
| `download` | `steam-download.log` | 退化为 `dir` |
| `steamone` | `steam-one.log` | 退化为 `dir` |
| 其它 | `access.log` | 退化为 `dir` |

非 Windows 分支：`download`/`steamone` 退化为 `dir` 即可（下载通道仅 Windows）。

---

## 5. 下载通道技术方案

### 5.1 阶段一：发现真实 CDN 主机名

来源优先级：

1. `-Hosts` 显式给定（最高优先，逗号分隔）。
2. `-ContentLog` 指定文件；否则自动定位 Steam 安装目录下的 `logs\content_log.txt`。
3. 内置兜底候选（顺序即优先级，取前 `MaxHosts` 个有效者）。

Steam 安装目录解析顺序：注册表 `HKCU\Software\Valve\Steam\SteamPath` → `HKLM\SOFTWARE\WOW6432Node\Valve\Steam\InstallPath` → `%ProgramFiles(x86)%\Steam`。

`content_log.txt` 抽取规则（**宽容优先，不做严格语法假设**——不同客户端版本格式不同）：

- 全文件正则匹配主机名：`(?i)\b((?:cache|st|dl|steamcontent)[a-z0-9.\-]*\.steamcontent\.com)\b`
- 同时接受已知非 `steamcontent` 的 Valve CDN 域：`st\.dl\.eccdnx\.com`、`dl\.steam\.clngaa\.com`、`steamcdn-a\.akamaihd\.net`
- 额外抽取该行出现的 `(ip|ip:)\s*([0-9]{1,3}(\.[0-9]{1,3}){3})` 作为**已知 IP 提示**（不是唯一候选，仍要与 DNS 合并）
- 额外抽取该行出现的完整 `https?://<host>/.+` 作为 **Range 测速 URL 模板**（`ProbeUrl` 缺省时使用）
- 去重，**按出现位置倒序**（越靠后越新）取前 `MaxHosts` 个
- 日志文件不存在 / 为空 / 一个都没匹配到 → 走兜底候选，并输出 `DL_HINT=未在 content_log.txt 中找到 CDN 主机，使用内置候选`（**不报错**）

兜底候选（主机名，非 IP）：

```
cache1-hkg1.steamcontent.com
cache2-hkg1.steamcontent.com
cache1-sgp1.steamcontent.com
st.dl.eccdnx.com
dl.steam.clngaa.com
steamcontent.com
```

> 注：兜底里出现但解析不到 A 记录、或握手不通的名字一律 `skip:`，**不写 hosts**。

### 5.2 阶段二：解析候选 IP

- 默认用 **DoH**（`https://dns.alidns.com/resolve?name=<host>&type=A`，失败退 `https://cloudflare-dns.com/dns-query`），解析结果 = 候选 A 记录（最多取前 6 条）。
- **禁止**对已存在于 `SteamDownload` 块中的主机名调用 `[System.Net.Dns]::GetHostAddresses` / `Resolve-DnsName`——hosts 已把它指向回环，系统解析会返回 `127.0.0.x`，形成自环。若必须用系统解析，先断言该主机名**不在**当前块内。
- 只有 AAAA 没有 A → `DL_HOST_n_STATE=skip:ipv6-only`（本通道 IPv4-only，见 §5.10）。
- 域名不存在 → `skip:no-a-record`。

### 5.3 阶段三：并行 Range 测速选优

**现实约束（必须在实现里正视）**：`*.steamcontent.com` 的根路径不可下载，凭空 `GET /` 拿不到字节。因此：

| 条件 | `DL_PROBE_MODE` | 选优方式 |
| --- | --- | --- |
| 有可用 `ProbeUrl`（`-ProbeUrl` 或从 content_log 抽到） | `range` | 对每个候选 IP：并发 `ProbeRounds` 个 `Range: bytes=0-(ProbeBytes/Rounds-1)` 分片，`ProbeBytes` 默认 4 MB（每片 1 MB × 4），统计总吞吐 + 握手 RTT |
| 无 `ProbeUrl` 或 `-NoProbe` | `handshake` | 对每个候选 IP 做 TLS 握手 ×3 取 RTT 中位数；能握手即视为可达。`DL_HOST_n_MBPS=0` |
| 给了 `-MapFile` | `mapfile` | 完全跳过网络，直接用注入表（测试路径） |

评分（`range` 模式）：

```
rtt_norm   = 1 - (rtt - rtt_min) / max(rtt_max - rtt_min, 1)
mbps_norm  = (mbps - mbps_min) / max(mbps_max - mbps_min, 1e-9)
score      = 0.7 * rtt_norm + 0.3 * mbps_norm
```

`handshake` 模式：`score = rtt_norm`。同一主机名取 `score` 最高的 IP；全部候选都不可达 → `state=fail:unreachable`，该主机名**不写 hosts、不开监听**。

超时：单次握手 8s，单次 Range 15s；整体 `select` 预算 90s（`MaxHosts × 6` 个 IP 并行，受线程池限制）。

**并行度**：同一主机名的候选 IP 之间并行；不同主机名之间并行；总并发 ≤ 32。

### 5.4 阶段四：hosts 映射（127.0.0.10+N）

- 按 `select` 排序结果依次分配 `127.0.0.{BaseIndex+i}`（`i` 从 0 起，`BaseIndex` 默认 10）。
- 超过 `MaxHosts`（默认 8，上限 16）→ `skip:overflow`。
- 只映射 `state=ok` 的主机名；每个主机名一行：`<map> <host>`。
- **hosts 只写主机名映射，不写端口**（hosts 无端口概念），所以中继必须同时听 443 与 80（§5.6）。

### 5.5 阶段五：回环 TCP 透传中继（核心）

**I-1 不变量：不终结 TLS。** 中继只做 `socket → socket` 的字节搬运：不解析、不改写、不注入、不缓存、不记录任何载荷内容（不读 SNI，不记 Host）。

**I-9 不变量：中继绝不使用系统 DNS 解析已映射主机名。** 目标 IP 只能来自状态文件的 `hosts[].ip`，按 `map`（自己 bind 的 loopback IP）查表。

实现（`SteamDownloadRelay.cs`，由 `steam-download.ps1` 用 `Add-Type` 编译）：

```csharp
// 伪代码（实现必须满足下列语义，命名不限）
class SteamDownloadRelay {
    // 每个 map 条目一个监听组：127.0.0.10+N 上的 listen_ports
    // 全局轮换计数器：Interlocked.Increment
    // 每连接：
    //   1) 从表里取本监听器对应的 targetIp/targetPort
    //   2) egress = PickEgress(roundRobin++)          // §5.5.1
    //   3) upstream = Dial(targetIp, targetPort, egress)  // 10s 超时
    //      失败且 egress 不是默认 → 换下一个 egress 重试 1 次
    //   4) 双向 pump：两条线程，64KB 缓冲，任一端 EOF/异常 → 关两端
    //   5) 计数：bytesIn/Out、egressHits[egress]、conns
}
```

硬性要求：

| 编号 | 要求 |
| --- | --- |
| R5.5-1 | 先连上游、再读客户端（避免在未连通时缓冲客户端数据；TLS 握手顺序不受影响） |
| R5.5-2 | `Socket.ReceiveTimeout` / `SendTimeout` = `IdleSec`（默认 60s）；超时即关连接 |
| R5.5-3 | 全局并发上限 `MaxConns`（默认 256）；超限直接关闭新连接（快速失败，不排队） |
| R5.5-4 | `TcpListener` 只绑 `IPAddress.Parse(map)`，`ExclusiveAddressUse = true`，`DualMode = false` |
| R5.5-5 | 监听器启动失败（端口被占/权限）→ **整通道失败并回滚**：记录原因、不写 Download 段、`DL_ROLLBACK=1`。期望键数 = **本段主机数 × 端口数**（默认 8×2=16；`-MaxHosts` 上限 16 ⇒ 最多 32），少任一键即判「监听数不符」（`steam-download.ps1:1996`），**不存在「逐条放弃、其余继续」** |
| R5.5-6 | 进程退出必须关闭所有 socket 并删除 PID 文件；`disable` 用 PID 文件 + 命令行匹配双重保险 |
| R5.5-7 | 日志 `steam-download.log`：每连接两行（open/close），只记 `map → targetIp:port`、egress 名、上下行字节数、耗时；**不记任何载荷** |
| R5.5-8 | 每 10s 把计数快照写到 `<StateDir>\steam-download.counters.json`（供 `status` 读，避免为取计数再起进程） |

#### 5.5.1 出口网卡枚举与按连接轮换

枚举（复用 `split-proxy.ps1` 的既有语义，在 PowerShell 侧完成，结果写进状态文件 `ifaces`）：

```powershell
Get-NetAdapter -Status Up
  → Get-NetIPAddress -AddressFamily IPv4（排除 127.*、169.254.*）
  → Get-NetRoute -DestinationPrefix '0.0.0.0/0'（该 ifIndex 必须有默认路由）
  → 标记 Virtual（InterfaceDescription 匹配 TAP|TUN|Wintun|Tunnel|VirtualBox|Hyper-V|vEthernet|WSL|Loopback|Npcap|WireGuard|Bluetooth|Miniport）
  → 池 = 物理网卡；物理为空时退化为全部
  → 按 (Virtual, Metric, Name) 升序
```

轮换（在 C# 中）：

```csharp
int k = Interlocked.Increment(ref _rr) & 0x7FFFFFFF;
var eg = _ifaces[k % _ifaces.Length];         // 全局计数器，所有监听器共享
```

绑定策略（**首选 Bind，失败退 IP_UNICAST_IF，再退默认路由**）：

1. `socket.Bind(new IPEndPoint(IPAddress.Parse(eg.ip), 0))` —— 直接锁定源地址，Windows 据此选网卡。这是首选，因为 CDN 看到的就是这条链路的公网出口。
2. `Bind` 抛 `SocketException` → `socket.SetSocketOption(SocketOptionLevel.IP, (SocketOptionName)31, ifIndexBytes)`（`IP_UNICAST_IF`，与 `split-proxy.ps1` 同款）。
3. 两者都失败 → 不绑定，走系统默认路由，并计入 `egressHits["default"]`。

连接尝试失败（`SocketException` / 超时）时，**立即用下一个 egress 重试一次**；仍失败才判定该连接失败。这条规则保证「一块网卡掉线」不会让下载卡死。

#### 5.5.2 为什么每主机一个 loopback IP

hosts 是「主机名 → IP」，端口由客户端决定。要给不同主机名分别绑定不同目标，就必须用不同 loopback IP 区分监听器——中继无法从 TCP 层得知客户端想要哪个主机名（除非解析 TLS SNI，而**禁止**）。因此：

- 一个主机名 ↔ 一个 `127.0.0.10+N`
- 同一主机名上的所有 Steam 连接落在**同一个**监听器 → 在该监听器内部按连接轮换网卡 → 一条主机名也能跨链路铺开

### 5.6 为什么同时听 80 和 443

Steam 内容 CDN 的下载 URL 既可能是 `https://` 也可能是 `http://`（随客户端版本/地区/网络策略变化）。若只监听 443，而 Steam 实际走 80，则连接被 `RST/拒绝` → **下载直接不可用，比不加 hosts 更糟**。因此：

- 每个 `127.0.0.10+N` 上同时监听 **443 与 80**；
- 80 与 443 都是**必需键**（`steam-download.ps1:560` `Get-PlanPorts` 恒返回 `@(443,80)`，`DL_PORTS` 恒为 `443,80`）：任一端口绑不上即**整通道失败并回滚**，不做「只留 443」的降级；
- 443 或 80 绑定失败 → 整通道回滚（停中继、不写 Download 段、`DL_ROLLBACK=1`、`DL_ERR=监听数不符：期望 N 个，实绑 M 个，缺 <key>`）。

### 5.7 `config.vdf`：解除限速（可选，默认不动）

- 路径：`<Steam>\config\config.vdf`（Steam 路径见 §5.1）。
- 目标键：`"DownloadThrottleKbps"`；把其值改为 `"0"`。
- 前置：`Get-Process steam` 存在 → **拒绝修改**，输出 `DL_CONFIG=skipped:steam-running`、`DL_HINT=请先彻底退出 Steam 再解除限速`。
- 备份：写前 `Copy-Item config.vdf config.vdf.bak.<yyyyMMdd-HHmmss>`（保留最近 5 份），并记录 SHA256 到状态文件。
- 修改方式：**纯文本键值替换**（正则 `("DownloadThrottleKbps"\s*)"[^"]*"` → `$1"0"`），不得重新序列化整个 VDF（会破坏 Steam 的格式与注释）；写完回读校验：目标键为 `0` 且文件大小变化 ≤ 64 字节。
- 还原：`-Action restore-config` 复制最近备份回来，SHA256 校验一致后输出 `DL_CONFIG=restored`。
- 只有 `-Unthrottle` 才执行；`disable` **不**自动还原（还原是用户显式动作，避免反复弹权限）。

### 5.8 端口/资源上限汇总

| 项 | 默认 | 上限 |
| --- | --- | --- |
| 主机名数 `MaxHosts` | 8 | 16 |
| 监听器 | `MaxHosts × 2` | 32 |
| 全局并发连接 `MaxConns` | 256 | 1024 |
| 单连接缓冲 | 64 KB | — |
| 空闲超时 `IdleSec` | 60 s | 600 |
| `select` 总预算 | 90 s | — |
| 测速分片 `ProbeBytes` / `ProbeRounds` | 4 MB / 4 | 16 MB / 8 |

### 5.9 带宽叠加的真实边界（写进 UI 文案与 README，不得夸大）

- 一条 TCP 只能走一条链路；叠加发生在 **Steam 同时开多条连接** 时。
- Steam 内容下载通常并发 4–8 条连接 → 轮换能把它们铺到不同网卡 → 总吞吐 ≈ 各链路之和。
- 若某 CDN 走 HTTP/2 单连接多路复用，则轮换无效（无收益，也无害）。
- 因此 `CH_BOND_ENABLED` 只在「≥2 条可用出口 **且** 观测到 ≥2 条出口上有字节」时为 `1`；否则如实显示「只有 1 条链路，单连接不能叠加」。

### 5.10 IPv6 与 hosts 的边界

Windows 解析同一名字会同时返回 A 与 AAAA，并优先 IPv6。hosts 只能加 A 映射：

- 有 AAAA 的主机名 → 可能走 IPv6 直连（**绕过中继**）→ 良性降级：不加速，但不阻断。
- 实现不得为此添加 `::1` 映射（多个主机名映射到同一 `::1` 会导致无法区分目标）。
- 若某主机名**只有** AAAA → `skip:ipv6-only`，并在 `DL_HINT` 里累计出现 `DL_IPV6_SKIPPED=<n>`（仅当 n>0 时输出）。

---

## 6. hosts 三段块规范

### 6.1 marker（**逐字**，一个字符都不能改）

```
# === SteamCommunity BEGIN ===      # === SteamCommunity END ===
# === SteamCM BEGIN ===             # === SteamCM END ===          （既有，禁止改动）
# === SteamDownload BEGIN ===       # === SteamDownload END ===
```

历史 marker 的清理责任（沿用既有行为，不得回退）：

- `SteamProxy.ps1` 负责清 `# === SteamProxy BEGIN/END ===` 与 `# === Steam Community … / # === end Steam Community ===`。
- `cm-splitter.ps1` 负责清自身残缺块（有 BEGIN 无 END → 从 BEGIN 截到文件末尾）。
- `steam-download.ps1` 负责清自身残缺块与**游离的旧下载块**（同上规则）。

块内容**只允许**是映射行（+ marker），**不得**包含时间戳/注释行——否则「过期检测」无法用逐行比较实现：

```
# === SteamDownload BEGIN ===
127.0.0.10 cache1-hkg1.steamcontent.com
127.0.0.11 cache2-hkg1.steamcontent.com
# === SteamDownload END ===
```

### 6.2 互不覆盖规则（互不覆盖 = 只动自己的块）

| 编号 | 规则 |
| --- | --- |
| H1 | 每个脚本只允许增删改**自己那一段**；块外内容（含另外两段、UU 加速器写的段、系统注释）必须**逐字节保留**。 |
| H2 | 写前必须备份：`hosts.bak.<yyyyMMdd-HHmmss>` 落在 `<StateDir>`，保留最近 5 份。 |
| H3 | 写前读取原文件字节，按 BOM 判定编码（UTF-8 BOM / UTF-16 LE / UTF-16 BE / 否则系统 ANSI 代码页）；写回必须用**同一编码**。禁止用 `Encoding::Default`（pwsh 7 下是 UTF-8，会写坏 ANSI hosts）。 |
| H4 | 换行风格保持原文件：原文含 `\r\n` 则用 `\r\n`，否则 `\n`。 |
| H5 | 写完必须**回读校验**（v1.1 写实「兄弟段字节不变」）：①自己的块与期望**逐行一致**；②另外两段在写后文件中**逐字节等于写前快照**——快照定义为写前文件里该段 `BEGIN…END` 的全部行（含 marker 与行尾、含块内空行）；③兄弟段在写前**不存在** ⇒ 写后也不得出现（「不变」= 不存在→仍不存在；凭空冒出即失败）；④三处实现（`SteamProxy.ps1` / `cm-splitter.ps1` / `steam-download.ps1`）**用同一套断言**，允许抽 `hosts-util.ps1` 共用（比对函数、错误文案、重试策略都归一处）；⑤任一不成立 → 该通道 `*_HOSTS_ERR` 写明是哪一段被动过，并**视为该通道失败**（不得静默成功）。 |
| H6 | 幂等：目标状态已满足 → 不写、不提权（`*_HOSTS=1` 直接返回）。 |
| H7 | 只读属性：写前清 `ReadOnly` 位，写后恢复。 |
| H8 | 写失败重试 8 次（间隔 500 ms）；仍失败输出失败原因（含 `ACL`/`占用` 等原始信息）。 |
| H9 | 写成功后执行 `ipconfig /flushdns`（失败忽略）。 |
| H10 | 段顺序固定：Community → CM → Download；新段追加在文件末尾最后一个非空行之后，前面空**一行**。 |
| H11 | 只删自己的块时，若删除后文件以多于一个空行结尾，收敛为单个换行（不触碰其余内容）。 |
| H12 | **绝不为未就绪的通道写块**（I-7）：中继未监听、Caddy 未起、443 未听 → 该块不写；已存在的过期块在 `enable` 时先删后判。 |

### 6.3 单次 UAC 提权路径（逐字）

```
用户点「一键直连」
  └─ steam_enable (Rust) → powershell SteamOne.ps1 -Action enable        [中完整性]
       ├─ 探测管理员：非管理员 && !DryRun && hosts==系统路径 && !NoElevate
       │    └─ Start-Process powershell.exe -Verb RunAs -Wait
       │         '-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden',
       │         '-File','<SteamOne.ps1>','-Action','enable','-AsChild','-ResultFile','<tmp>'
       │         ← 这一次、且仅这一次 UAC
       └─ [子进程 · 高完整性] 依次调用三个子脚本，全部带 -NoElevate
            SteamProxy.ps1  -Action enable -NoElevate -NoGui
            cm-splitter.ps1 -Action enable -NoElevate
            steam-download.ps1 -Action enable -NoElevate
            （三者都在已是管理员的进程里，直接写 hosts，不再弹窗）
       └─ 子进程把 §4.2.1 全部字段写入 <tmp>，父进程读回并原样打印
```

- 防递归：`-AsChild` 存在时**永不**再尝试提权（即使 `Test-Admin` 为假，也只写 `STEAM_ERR` 退出）。
- 防进程炸弹：子进程命令行里带 `-AsChild`，父进程在启动后 2 秒内检查子进程是否又派生了同名进程（可选加强项，非必须）。
- `disable` 走同一条路径（同样最多一次 UAC）。原因：`enable` 时中继由高完整性进程拉起，中完整性进程无法 `Stop-Process` 掉它。
- UAC 被拒（1223/740）：`STEAM_ERR` 明确写原因，`STEAM_CODE=partial`（若仍能停掉同用户进程）或 `error`，退出码 `1`；**不得**静默成功。

### 6.4 完全回滚清单

| 项 | 回滚动作 | 校验 |
| --- | --- | --- |
| hosts 三段 | 删 `SteamCommunity` / `SteamCM` / `SteamDownload` 三段及历史 marker | 三段 `*_HOSTS=0`；文件其余部分与原文件逐字节一致（用备份 diff） |
| 下载中继 | `Stop-Process`（PID 文件 + 命令行双匹配） | `DL_PID=0`、`DL_LISTENERS=0`、`127.0.0.1x:443/80` 无监听 |
| CM 中继 | 同上（`cm-splitter.pid`） | `CM_PID=0`、`CM_LISTENERS=0` |
| Caddy | `Stop-Process -Name caddy`；删自启任务 | `SP_CADDY=0`、`SP_PORT443=0` |
| 根证书（**v1.1.2 钉死判据**） | 社区通道 `disable` **只移除本次 `enable` 由本工具新导入**的 Caddy 根证书；`enable` **开始前就已存在**的根证书**保留**（用户自己装的、别的工具装的、上次 enable 遗留的都算「已存在」）。判据只看 **enable 时点写下的 `ca-state.txt`**，不看 disable 时点的 store 现状：记录 `0` → 必须删；记录 `1` → 一律保留；记录缺失（`-1`）→ **不删** + `SP_CODE=partial` + `SP_HINT`（说明「无 enable 记录、未删除，如确认是本工具装的请手动删 `<thumbprint>`」）。守卫必须在**所有** disable 入口上生效（`-Action disable`、`-DisableQuiet`、GUI「关闭」/「卸载」），不得只在其中一条路径调用。真正彻底的清理仍归 `uninstall`。 | 三值自洽：`SP_CA_WAS_PRESENT`、`SP_CA_REMOVED`、`SP_CA_AFTER` 必须同时满足——`REMOVED=1 ⇒ WAS_PRESENT=0 ∧ SP_CA_AFTER=0`；`WAS_PRESENT=1 ⇒ REMOVED=0 ∧ SP_CA_AFTER=1`；`WAS_PRESENT=-1 ⇒ REMOVED=0 ∧ SP_CA_AFTER=1`（记录缺失一律不删）。`disable` 后 `SP_CA` 与 `SP_CA_AFTER` 必须一致。 |
| `config.vdf` | `-Action restore-config` 还原最近备份 | SHA256 与备份一致，`DownloadThrottleKbps` 恢复原值 |
| 状态/日志 | 保留（诊断用），不进回滚路径 | — |
| 驱动/路由/全局 DNS/系统代理 | **从未修改**，无需回滚 | — |

---

## 7. 可测试性要求（t2/t3 必须满足，t5 依赖）

| 参数 | 语义 | 强制 |
| --- | --- | --- |
| `-DryRun` | 完整计算、打印计划（KV + 块内容摘要），**不写任何文件、不起任何进程、不提权** | 是（全部脚本） |
| `-HostsFile <path>` | 读写指定 hosts；指向非系统路径时**禁止提权** | 是（全部脚本） |
| `-StateDir <path>` | 状态/日志/PID/备份全部落此目录（默认 `$PSScriptRoot`） | 是（SteamOne / steam-download / cm-splitter） |
| `-NoElevate` | 禁止自提权；写不进 hosts 就报错 | 是（全部脚本） |
| `-MapFile <json>` | 注入 `[{host,ip,port}]`，完全跳过网络（含 DNS） | 是（steam-download） |
| `-NoProbe` | 跳过 Range 测速，只做可达性 | 是（steam-download） |
| `-NoHosts` | 只起停运行时，不碰 hosts（编排层复用） | 是（steam-download、cm-splitter） |
| `-ListenPort <n>` | 覆盖监听端口（默认 443/80），仅供测试 | 是（steam-download） |
| `-NoCommunity` / `-NoCm` / `-NoDownload` | 跳过通道（高级项/测试） | 是（SteamOne） |
| `-TimeoutSec <n>` | 脚本层等待上限（秒，默认 120，见 §4.0 C12；测试时可缩到 5 秒以复现超时分支）。**只有 `SteamOne.ps1` 有这个参数**；`steam-download.ps1` 的「等中继起/停就绪」上限固定 120 s，不额外开参数 | 是（SteamOne） |

**全链路 120 秒超时（v1.1）与它的可测形式**：

| 层 | 位置 | 上限 | 超时后的必须行为 | 可测方式 |
| --- | --- | --- | --- | --- |
| 脚本层 | `SteamOne.ps1` 每子进程、提权子进程 | `-TimeoutSec`（默认 120） | 记 `*_ERR=超时（120s）：<环节>`，走该通道回滚，继续下一个通道 | `-TimeoutSec 5` + 夹具里让子脚本 `Start-Sleep 30`，断言错误串以「超时」开头且 `STEAM_CODE=partial` |
| Rust 层 | `lib.rs` 的 `run_in` / `run_script` | 120 s | 返回 `Err("超时（120s）：<命令名>")`，**不**阻塞后续命令 | 夹具脚本 `Start-Sleep 30`，断言命令在 ~120 s 内返回 `Err` 而不是挂住（CI 里可把上限做成常量便于缩短） |
| 前端层 | `main.js` 每次 `invoke` 的 `await` | 120 s | 显示「操作超时（120 秒）：…」、`setSteamBusy(false)` 复位按钮、状态回读一次 | 把超时常量临时调成 3000 ms（建议命名 `STEAM_TIMEOUT_MS`，便于测试注入），断言按钮可再点、不出现永久禁用 |

t5 必须能**离线**完成的最小闭环（三个脚本都不碰真实 hosts、不需要管理员、不需要真实 CDN）：

```powershell
$tmp = Join-Path $env:TEMP ('hosts-' + [guid]::NewGuid().ToString('N') + '.txt')
Copy-Item "$env:SystemRoot\System32\drivers\etc\hosts" $tmp
$map = Join-Path $env:TEMP 'map.json'   # [{host:"cdn.test.invalid", ip:"127.0.0.1", port:18443}]
powershell -File steam-download.ps1 -Action enable -HostsFile $tmp -MapFile $map -NoElevate -StateDir $sd -ListenPort 8443
#   → 断言 DL_HOSTS=1、DL_ENABLED=1、$tmp 出现 SteamDownload 段且只有一行映射
powershell -File steam-download.ps1 -Action disable -HostsFile $tmp -NoElevate -StateDir $sd
#   → 断言 DL_HOSTS=0、$tmp 与原文件逐字节相同
```

`SteamOne.ps1 -Action enable -DryRun -NoElevate -HostsFile $tmp -StateDir $sd` 同理，用于验证三段块一次性算对且不互相覆盖。

---

## 8. 每通道验收标准与失败降级

### 8.1 验收标准（t5 逐条取证）

| ID | 通道 | 命令 | 通过条件 |
| --- | --- | --- | --- |
| AC-1 | 社区/商店 | `SteamProxy.ps1 -Action enable -NoElevate` → `-Action status` | `SP_CADDY=1`、`SP_PORT443=1`、`SP_CA=1`、`SP_HOSTS=1`；`-Action test` 的 `SP_TEST_OK=1` 且 `SP_TEST_HTTP ∈ {200,301,302,403}` |
| AC-2 | 在线 CM | `cm-splitter.ps1 -Action enable -NoElevate` → `-Action status` | `CM_ENABLED=1`、`CM_LISTENERS ≥ 24*22-24`、`CM_HOSTS=1`；`-Action test` 的 `CM_TEST_OK ≥ 2` |
| AC-3 | 下载通道（离线） | `steam-download.ps1 -Action enable -HostsFile tmp -MapFile map -NoElevate -ListenPort 8443 -StateDir sd` | `DL_ENABLED=1`、`DL_HOSTS=1`、`DL_MAPPED=1`、`DL_LISTENERS≥1`；临时 hosts 仅多出 Download 段；`disable` 后逐字节还原 |
| AC-4 | 下载通道（在线） | `steam-download.ps1 -Action select` | `DL_CODE=ok`、`DL_TARGETS ≥ 1`、`DL_PROBE_MODE ∈ {range,handshake}`、每主机 `DL_HOST_n_STATE=ok` 且 `DL_HOST_n_IP` 为公网 IPv4 |
| AC-5 | 透传正确性 | 本地起 TCP echo（127.0.0.1:18443），`MapFile` 指向它，`ListenPort 8443` | 连 `127.0.0.12:8443` 发送 N 字节，回显完全一致（含二进制）；不出现 TLS 握手或证书相关日志 |
| AC-6 | 叠加 | `-Action status` 在下载进行中 | `DL_EGRESS_HITS` 出现 ≥2 个不同出口（仅 ≥2 网卡时要求）；单网卡机器要求 `CH_BOND_DETAIL` 明确写「只有 1 条链路」 |
| AC-7 | 单次 UAC | 手工：非管理员开 `SteamOne.ps1 -Action enable` | 整个流程只出现 **1** 次 UAC 提示；`STEAM_ELEVATED=1`；子脚本没有各自弹窗 |
| AC-8 | 完全回滚 | `SteamOne.ps1 -Action disable` 后 | `STEAM_HOSTS_*=0`（三段）、`CH_*_PID=0`、`DL_LISTENERS=0`、hosts 与备份 diff 为空 |
| AC-9 | 失败不相互阻塞 | 改名 `caddy.exe` 后 `SteamOne.ps1 -Action enable` | `CH_COMMUNITY_ENABLED=0` + `CH_COMMUNITY_ERR` 非空，但 `CH_CM_ENABLED=1`、`CH_DL_ENABLED=1`、`STEAM_CODE=partial`、退出码 `0` |
| AC-10 | 死映射禁令 | 让所有候选 CDN IP 不可达（`MapFile` 指向 127.0.0.1:1） | `DL_ENABLED=0`、`DL_HOSTS=0`（**不得**写出 Download 段）、`STEAM_CODE=partial` |

### 8.2 失败与降级矩阵

| 失败场景 | 影响面 | 必须的行为 | 用户可见 |
| --- | --- | --- | --- |
| 缺 `caddy.exe` / 443 被占 | 仅社区 | 不写 Community 段；其余通道继续 | `CH_COMMUNITY_ENABLED=0` + 原因 |
| 根证书装不上 | 仅社区 | **整通道回滚**：停 Caddy、按 `CaWasInstalled` 决定删不删证书、清 Community 段（`SteamProxy.ps1:813-816` → `Invoke-EnableRollback '根证书安装失败'`，`SpError=已回滚：根证书安装失败`，`SP_EXIT=1`） | `CH_COMMUNITY_ENABLED=0` + `CH_COMMUNITY_ERR` |
| `CmSplitter.cs` 编译失败 / 端口被占 | 仅 CM | 不写 CM 段 | `CH_CM_ERR` |
| 无 `content_log.txt` | 仅下载（降级） | 用兜底候选；`DL_HINT` 说明 | `DL_PROBE_MODE` 照常 |
| 所有候选 CDN 不可达 | 仅下载 | **不写 Download 段**（I-7）；下载走直连 | `CH_DL_ENABLED=0` + `DL_HOST_n_STATE=fail:*` |
| 443 绑不上（被占） | 整条下载通道 | 整通道回滚：不写 Download 段、`DL_ROLLBACK=1` | `CH_DL_ENABLED=0` + `DL_ERR=监听数不符：期望 16 个，实绑 15 个，缺 127.0.0.x:443` |
| 80 绑不上 | 整条下载通道 | 同上（80 也是必需键，无「只留 443」降级） | `DL_PORTS` 仍为 `443,80`，`DL_ERR` 点名缺的键 |
| 只有 1 张网卡 | 仅叠加提示 | 中继照跑（单链路），`CH_BOND_ENABLED=0` | `CH_BOND_DETAIL=只有 1 条链路，单连接不能叠加` |
| UAC 被取消 | 全局 | 不写任何 hosts；停掉已起的同用户进程 | `STEAM_ERR=UAC 授权被取消（1223）`，退出码 1 |
| hosts 写失败（ACL/占用） | 仅该通道 | 重试 8 次后报错；该通道 `enabled=0` | `*_HOSTS_ERR` |
| Steam 正在运行 | 仅 `config.vdf` | 拒绝改配置 | `DL_CONFIG=skipped:steam-running` |
| 非 Windows | 下载/CM | 返回 `*_ERR=仅支持 Windows` | 前端按 `enabled=0` 渲染 |

**总原则（I-8）**：任一通道 `catch` 后**必须**继续下一个通道，`status` 永远能报出「哪几条可用」。

---

## 9. 错误码与用户文案（前后端共用的固定串）

| 场景 | 串 |
| --- | --- |
| UAC 拒绝 | `UAC 授权被取消（1223）：写入 hosts 需要管理员权限` |
| 非交互桌面 | `UAC 无法弹出（740）：当前不在交互桌面` |
| hosts 被占 | `写入 hosts 失败：<原始异常>` |
| 中继未就绪 | `中继未启动（本机 0 个监听），已跳过 hosts 写入` |
| CDN 不可达 | `候选 CDN 全部不可达，已跳过 hosts 写入（下载走直连）` |
| 单链路 | `只有 1 条链路，单连接不能叠加` |
| 需重启 | `下载/在线通道生效需彻底退出 Steam 再启动（托盘右键退出）` |
| 超时 · 脚本层（v1.1） | `超时（120s）：<脚本名>` |
| 超时 · 提权子进程（v1.1） | `提权子进程超时（120s）：UAC 提示可能未确认` |
| 超时 · Rust 命令（v1.1） | `超时（120s）：<命令名>`（`steam_*` 的 `Err` 串，前端原样显示） |
| 超时 · 前端等待（v1.1） | `操作超时（120 秒）：可能是 UAC 提示未确认或网络探测无响应` |

**文案变体（v1.1.1 实测）**：`cm-splitter.ps1:288` 实际串为 `UAC 授权被取消（错误 1223）：写入 hosts 需要管理员权限`（比本表多「错误」二字）；`SteamOne.ps1:734` 与 `steam-download.ps1:1655` 与本表逐字一致。前端一律按「UAC 授权被取消」前缀匹配，不要逐字比对。

**超时串的统一约定（v1.1）**：一律以「超时」二字开头，便于 `grep 超时` 与测试断言；`*_ERR` 里除这两字外必须带**环节名**（脚本名/命令名）与 `120s` 字样；前端不得把 `Err` 吞成「未知错误」。

---

## 10. 交付物与任务映射

| 任务 | 交付物 | 本规格条款 |
| --- | --- | --- |
| t2 backend | `desktop/resources/steam-download.ps1`、`desktop/resources/SteamDownloadRelay.cs` | §4.3、§4.4、§5、§6.1–6.2、§7、AC-3/4/5/6/10 |
| t3 backend | `desktop/resources/SteamOne.ps1`；改 `cm-splitter.ps1`、`SteamProxy.ps1`、`desktop/src-tauri/src/lib.rs`（含 `ensure_scripts`） | §4.2、§4.5、§4.6、§4.7、§6.3 |
| t4 frontend | `desktop/index.html`、`desktop/src/main.js`、`desktop/src/style.css` | §3、§4.6（消费字段） |
| t5 qa | `docs/verify-steam-unified.md` | §7、§8.1 |
| t6 architect | `docs/review-steam-unified.md` | 全文 |
| t7 architect | `README.md` Steam 章节、`CHANGELOG` | §5.9、§8.2 |
| t12 architect | 本文件 v1.1（根证书口径 / `read_log` / H5 / 120 s 超时） | §4.0、§4.2、§4.5、§4.7、§6.2、§6.4、§7、§9、§11、§12 |

---

## 11. 不变量清单（复核时逐条打勾）

| ID | 不变量 |
| --- | --- |
| I-1 | 下载通道**不终结 TLS**、不装证书、不读 SNI、不改载荷 |
| I-2 | 下载中继只绑 `127.0.0.10+`，不绑 `0.0.0.0` / `127.0.0.1` |
| I-3 | hosts 只增删改自己的段；块外内容逐字节保留 |
| I-4 | 每次 `enable` / `disable` **最多一次** UAC（`-AsChild` 不再提权） |
| I-5 | 不装驱动、不加路由、不改全局 DNS、不改系统代理 |
| I-6 | 下载通道 IPv4-only；不添加 `::1` 映射 |
| I-7 | 未就绪的通道**绝不**写 hosts（禁止死回环） |
| I-8 | 任一通道失败不阻塞其余；`status` 始终能报部分可用 |
| I-9 | 中继绝不用系统 DNS 解析已映射主机名（只信状态文件） |
| I-10 | 不承诺单条 TCP 叠加；UI/文档口径与 §5.9 一致 |
| I-11 | 所有 `KEY=VALUE` 字段名与 §4 完全一致，实现不得自创 |
| I-12 | 旧字段/旧命令保留（`caddy/hosts/ca/port443/enabled`、`cm_*`、`download_test`、`-Test/-EnableQuiet/-DisableQuiet`） |
| I-13 | 根证书的删/留**只由 enable 时点持久化的记录决定**，可判定表述：`ca-state.txt=0`（enable 前没有）⇒ `disable` **必须删除**并把 `SP_CA_AFTER` 回读为 `0`、`SP_CA_REMOVED=1`；`ca-state.txt=1`（enable 前已有）⇒ **必须保留**、`SP_CA_REMOVED=0`、`SP_CA_AFTER=1`；记录缺失 ⇒ 不删 + `SP_CODE=partial` + `SP_HINT`。判据**不得**用 disable 时点的 store 现状推断，**不得**用证书 `NotBefore` 反推（`NotBefore` 只反映 `root.crt` 的创建日，与「谁在什么时候装的」无关），也**不得**用「十一月 / 预置 / 上次遗留」这类时间推断。`uninstall` 是唯一例外：按用户明确意图做彻底清理（v1.1 立此条，v1.1.2 改为可判定式） |
| I-14 | 脚本子进程等待、Rust 命令、前端 `await` 三层都有 120 s 上限；超时不改状态、不留半成品、不永久 busy（v1.1；§4.0 C12/C13） |

### 11.1 已知风险与限制（v1.1.1；不计入不变量，故不阻塞交付）

| 编号 | 风险 | 触发条件 | 后果 | 用户自证 |
| --- | --- | --- | --- | --- |
| S12 | 根证书「装没装」的判据是 `Cert:\LocalMachine\Root` 的一次查询结果，`SP_CA_AFTER` 在 `enable` 末尾写死 | 非管理员上下文查询失败、注册表/证书存储视图差异、企业在 `enable` 与 `disable` 之间手动装卸同名证书、或 `Test-RootCaInstalled` 抛错被吞 | `disable` 报「已移除」但证书仍在（或反之）；`SP_CA_AFTER` 与实际不符，`SP_CA=0` 被误读为「已清理干净」 | `Get-ChildItem Cert:\LocalMachine\Root \| Where-Object { $_.Subject -like '*Caddy Local Authority*' } \| Select-Object Thumbprint, NotAfter`；与 `SP_CA_AFTER` 对照即可自证 |

> 口径：S12 是**可观测性/判据**风险，不改变 I-13 的语义（I-13 仍是硬不变量）；出现该风险时按「`SP_CA_*` 可能失真」处理，以证书库实查为准。

---

## 12. 变更记录

| 版本 | 日期 | 变更 | 作者 |
| --- | --- | --- | --- |
| 1.0 | 2026-12-10 | 首版冻结：统一入口 UI、四通道命令契约、下载通道方案、hosts 三段、单次 UAC、可测试性、验收与降级 | architect（t1） |
| 1.1 | 2026-12-10 | 按 t6 复核对 K1/K2/K3 的裁定修订（**只改文档，不动实现**）：①根证书口径（§6.4 + §4.5 + §11 I-13）；②`read_log`/`open_path` 映射与回落写实（§4.7）；③H5「兄弟段字节不变」断言写实（§6.2）；④全链路 120 s 超时（§4.0 C12/C13 + §4.2 默认值 + §7 + §9 + §11 I-14）。v1.0 全部条目**保留未删**；被替换的句子在 §12.1「v1.0 原文」列逐字保留（`docs/` 目录当前未纳入 git，无历史可查，故 §12.1 就是唯一对照源） | architect（t12） |
| 1.1.1 | 2026-12-10 | 按 t20 做**实现对照勘误**（只改文档，不动实现）：E1/E2 `read_log` 的 `tail<=0` 与失败语义、E3 `监听数不符` 改为整通道回滚、E4 80 端口无「只留 443」降级、E5 根证书装不上即回滚、E6 `cm-splitter` 1223 文案变体；新增 §11.1 已知风险（S12）。逐条见 §12.3 | architect（t20） |
| 1.1.2 | 2026-12-10 | **F18 口径勘误**（只改文档，不动实现）：①`SP_CA_WAS_PRESENT` 取值来源钉死为「enable 执行时点」并**必须持久化**到 `ca-state.txt`，`disable` 只读记录、不得重查 store（§4.5、§6.4）；②补「记录缺失 ⇒ `-1` / 不删 / `partial`+`HINT`」与 `WAS_PRESENT=-1 ⇒ REMOVED=0 ∧ AFTER=1` 自洽式（§4.5、§6.4、§11 I-13）；③I-13 改写为可判定式并剔除 `NotBefore` / 时间推断（§11）；④新增 §12.4 记 F18 两条成因、QA §22.3 实测与修复后期望 | architect（t32） |

### 12.1 v1.1 修订明细（原文 → 新文，逐条可追溯）

> 原则：**不删原文**，只把口径写实；被替换的 v1.0 句子在下面逐条引用，便于 t15 复核引用时对照。

| # | 位置 | v1.0 原文（被替换） | v1.1 新文 | 依据 |
| --- | --- | --- | --- | --- |
| R1 | §6.4 回滚表 | 「社区通道 `disable` **保留**根证书（既有行为）；`uninstall` 才删」 | 「`disable` 只移除**本次 enable 由本工具新导入**的证书；enable 前已存在则保留；判据 `SP_CA_WAS_PRESENT`」 | t6 K3；实现 `SteamProxy.ps1:736` 的 enable 回滚已是此口径，disable 分支（`:1017`）未同步 → 以本口径统一 |
| R2 | §4.5 `SP_*` 字段表 | 只有 `SP_CA` | 追加 `SP_CA_WAS_PRESENT` / `SP_CA_REMOVED` / `SP_CA_AFTER` 三个字段及其自洽约束 | 同上；三值用于证明「没删错」 |
| R3 | §4.7 `read_log` | 「`download`/`steamone` 新增」一行了事，未写回落 | 已知 kind 逐个显式匹配；文件不存在返回空串；`_` 只接未知串；`tail<=0` 视为 200 | t6 K1（`lib.rs:1009-1024` 当时只有 `split`/`cm`/`_`） |
| R4 | §6.2 H5 | 「另外两段与写前**字节相同**」（未定义快照与「不存在」情形） | 兄弟段快照 = 写前该段 `BEGIN…END` 全部行；不存在→仍不存在；三处实现同一套断言、允许 `hosts-util.ps1` | t6 K2（`SteamProxy.ps1:587-593` 只判 marker、`cm-splitter.ps1:234-242` 只比自己的块） |
| R5 | §4.0 / §4.2 / §7 / §9 / §11 | 无超时约定；`-TimeoutSec` 默认 240 且只有脚本层用 | 三层 120 s（脚本子进程 / Rust 命令 / 前端 await）+ C12/C13 + I-14 + §9 四条超时串 | t6 建议 S2（`lib.rs:268-306 cmd.output()`、`main.js:460-526 await` 无界 ⇒ 不点 UAC 时按钮永久 busy） |

### 12.2 由 v1.1 派生、但**不在本文件范围**的实现变更（交给 t10/t11）

| 编号 | 实现需要做的事 | 对应条款 | 验收 |
| --- | --- | --- | --- |
| A1 | `SteamProxy.ps1` 的 `disable` 分支加 `CaWasInstalled -eq 0` 守卫（与 enable 回滚一致），并输出 `SP_CA_WAS_PRESENT` / `SP_CA_REMOVED` / `SP_CA_AFTER` | §6.4 R1、§4.5 R2 | 用户已有 Caddy 根证书时 `disable` 后 `SP_CA=1`、`SP_CA_REMOVED=0` |
| A2 | `lib.rs` `read_log` 补 `download`/`steamone` 显式分支（`_` 只接未知串） | §4.7 R3 | 四个 kind 各返回对应文件；未知 kind 落 `access.log` |
| A3 | 三处 hosts 写入共用一套「兄弟段字节不变」断言（抽 `hosts-util.ps1` 或等价） | §6.2 H5 R4 | 用临时 hosts 造「兄弟段被改动」的夹具 → 该通道 `*_HOSTS_ERR` 非空且 `enabled=0` |
| A4 | `SteamOne.ps1` `-TimeoutSec` 默认 240→120；`lib.rs` 三个 `steam_*` 命令 120 s；`main.js` `await` 120 s + 按钮复位 | §4.0 C12/C13、§7 R5 | 夹具脚本 `Start-Sleep 30` + `-TimeoutSec 5` ⇒ 错误串以「超时」开头；前端不会永久 busy |

**兼容性说明**：`SP_CA_AFTER` 已由实现输出（既有多出字段，回填进本表即消除「自创字段」争议）；`SP_CA_WAS_PRESENT` / `SP_CA_REMOVED` 为 v1.1 新增字段，**未实现前不得视为通过**（t15 按本表逐条核对）。
### 12.3 v1.1.1 勘误记录（实现对照；t20）

> 范围：只改本文件。除 §4.7 `tail` 一行（E1/E2，被替换原句已在本表逐字抄录）外，全部为**纯插入**；v1.0/v1.1 的既有行文与 §12.1/§12.2 表格未改。
> **§12.1 R3 的「v1.1 新文」列按历史记录保留原样**（其中含 `tail<=0` 视为 200），最终口径以本节为准。

| # | 位置 | v1.1 原文（错） | v1.1.1 更正 | 依据（文件:行号） |
| --- | --- | --- | --- | --- |
| E1 | §4.7 `read_log` | 「`tail <= 0` 视为 `200`」 | 「`tail <= 0` **返回空串**，不视为 200」 | `desktop/src-tauri/src/lib.rs:1099` `let start = lines.len().saturating_sub(tail);`（`tail=0 ⇒ start=len ⇒ 空串`）；单测 `lib.rs:1443` 断言的正是 `read_log_file(&dir,"download",0) == ""` |
| E2 | §4.7 `read_log` | 「读文件失败一律返回空串，不返回 `Err`」 | 「**文件不存在**返回空串；**读取失败**返回 `Err("读日志失败：<原始信息>")`」 | `lib.rs:1094-1096`（`NotFound`/不存在 → `Ok(String::new())`）与 `lib.rs:1097`（`map_err(|e| format!("读日志失败：{e}"))`） |
| E3 | §5.5 R5.5-5、§8.2「443 绑不上」行 | 「该 map 条目整条放弃（不写 hosts），其余条目继续」 | 「**整通道失败并回滚**；期望键数 = 本段主机数 × 端口数（默认 8×2=16，`-MaxHosts` 16 ⇒ 最多 32），少任一键即判监听数不符」 | `steam-download.ps1:1996` `Invoke-DlRollback $ctx ('监听数不符：期望 ' + $desiredKeys.Count + ' 个，实绑 ' + $bound.Count + ' 个，缺 ' + …)`；键生成 `:939-948` `Get-DesiredListenerKeys` = `Map + ':' + Port`；端口 `:560` `@(443, 80)`；`-MaxHosts` 默认 `:50`、上限 `:117`；t17 实测 `DL_ROLLBACK=1`、`DL_ERR=监听数不符：期望 16 个，实绑 15 个，缺 127.0.0.15:443` |
| E4 | §4.3.1 `DL_PORTS`、§5.6、§8.2「80 绑不上」行 | 「80 绑不上 → 只留 443（`DL_PORTS=443`）」 | 「80 与 443 都是必需键，`DL_PORTS` 恒为 `443,80`；任一绑不上即整通道回滚，**无「只留 443」降级**」 | `steam-download.ps1:560` `Get-PlanPorts` 恒 `@(443,80)`；`:1356` `Ports = (Get-PlanPorts)`；`:1996` 缺键即回滚（无按端口裁剪的分支） |
| E5 | §8.2「根证书装不上」行 | 「Caddy 照起；`SP_HOSTS` 仍可写」 | 「**整通道回滚**：停 Caddy、按 `CaWasInstalled` 删证书、清 Community 段，`SpError=已回滚：根证书安装失败`、`SP_EXIT=1`」 | `SteamProxy.ps1:813-816`（`if (-not (Enable-RootCA)) { Invoke-EnableRollback '根证书安装失败'; return }`）；回滚体 `:778-792`（`Stop-CaddyService` + `CaWasInstalled -eq 0` 才 `Disable-RootCA` + `Set-HostsOff`） |
| E6 | §9 固定串表 | 只给了 `UAC 授权被取消（1223）：…` 一种写法 | 补「文案变体」注：`cm-splitter` 为 `UAC 授权被取消（错误 1223）：…`；前端按前缀匹配 | `cm-splitter.ps1:288` vs `SteamOne.ps1:734`、`steam-download.ps1:1655` |
| S12 | 新增 §11.1 | —（v1.1 未记录） | 记为**已知风险**：根证书判据依赖一次证书库查询，`SP_CA_AFTER` 可能失真；给出用户自证命令 | `SteamProxy.ps1` 的 `Test-RootCaInstalled` / `SP_CA_AFTER` 写入路径；t17 未能构造「同名无关证书」夹具 |

**对下游的影响（请 t19/t23 与 QA 同步）**：
1. `read_log(kind, tail=0)` 的契约是**空串**（不是 200 行、不是 `Err`）；断言「tail=0 返回 200 行」的用例需改。
2. 下载通道**没有**「某个端口/某条 map 失败就降级继续」的路径：任何期望监听键缺失 = 整通道回滚、不写 Download 段。判断「部分可用」时只能落在**通道之间**（社区/CM/下载），不能落在下载通道内部。
3. `SP_CA_AFTER` 之外不要新增根证书字段；`SP_CA_*` 三值仍以 §4.5 的自洽约束为准，S12 只是说明其可能失真。
### 12.4 F18：`disable` 不撤销根证书（v1.1.2 记录）

**现象**（QA `docs/verify-steam-unified.md` §22.3 场景 1，修复前字节）：基线 `roots=57`、无 `ca-state.txt`；`enable` 后 `roots=58`、`SP_CA_WAS_PRESENT=0`、`ca-state.txt=1`；随后 `disable` 退出 0，但 `roots` 仍是 58、`SP_CA_WAS_PRESENT=1`、`SP_CA_REMOVED=0`、`SP_CA_AFTER=1`，且 `SP_CODE=ok`、无 `SP_HINT` —— **「可回滚」在 CA 维度不成立，还被绿色状态掩盖**。场景 2（预置 `roots=58` + `ca-state=1`）证书留着是对的，但当时是「因为根本不删」才对，不是判据正确。

**成因两条**：

1. `SteamProxy.ps1:975-985` 的 `Invoke-Disable` 只做 `Stop-CaddyService` → `Set-HostsOff` → `Unregister-Autostart` → `Remove-RuntimeCaddyfile`，**没有调用 `:951` 的 `Invoke-CaDisableGuard`**（该守卫当时只挂在 GUI「卸载」流程 `:1213`），所以 `-Action disable` 永远不删证书。
2. 即使接上守卫也会误判：disable 侧的 `SP_CA_WAS_PRESENT` 取的是「**当前 store 里有没有**」，不是「**enable 前有没有**」。证书还在 ⇒ 读成 `1` ⇒ 守卫按「本来就有」保留 ⇒ 仍然不删。两条叠加，症状就是「删不掉 + 报成功」。

**修复后的期望（验收锚点）**：

- 场景 1（enable 前没有）：`roots 57 → 58 → 57`；`SP_CA_WAS_PRESENT=0`、`SP_CA_REMOVED=1`、`SP_CA_AFTER=0`；删掉的只有本次导入那张（集合断言 `set_equal=True`、`removed=0 added_back=0`）。
- 场景 2（enable 前已存在）：`roots 58 → 58`；`1 / 0 / 1`；`ca-state.txt` 不被误改。
- 删除失败（权限 / 占用）：`SP_CODE=partial` + 可读原因，不得报 `ok`。
- 三条路径（删成功 / 保留 / 记录缺失）各跑一次，三值都满足 §4.5 的自洽约束。

**当前实现状态**（`SteamProxy.ps1` SHA `FC32FD42D206EA008211AA5EA538EC64A874F0551F048C5805AC44327C935525` / 64866 B —— 该值为 t32 时点快照，最终交付字节见 §12.5）：`ca-state.txt` 读写（`Read-CaWasPresent` / `Write-CaWasPresent`）、`Invoke-CaDisableGuard`、以及 dispatch `disable` 处的调用都已就位，上面两条成因已消除。仍留两处**非阻塞**尾巴：① `Invoke-Disable` 本体仍不调守卫，旧开关 `-DisableQuiet` 走的路径因此不会删证书 —— I-13 已要求「所有 disable 入口都过守卫」；② 记录缺失时静默按「已存在」保留，未置 `partial` / `HINT`，与本版新增的 `-1` 语义待对齐。

### 12.5 最终交付字节与末轮限制（t44 验收附录，不改正文契约）

本附录只记录**绑定字节**与**末轮已知限制**；正文（§1–§11）与 §12.1–§12.4 均为历史契约，保持原样。

**最终绑定字节（2026-12-10 18:12 本地取样，`Get-FileHash` 现取）**

| 对象 | SIZE | SHA256 |
| --- | --- | --- |
| `desktop/src-tauri/target/release/parallel-network-toolkit.exe` | 3429376 | `EA031062C5E4D7C96B37CF69BC00EA5BB37AFD69CAA0987EBA2D42C5D06360C6` |
| `target/release/resources\`（18 个条目，必须与 exe 同目录整体分发） | 53535947 | 逐文件见下 |
| `desktop/resources/SteamOne.ps1` | 47057 | `A00A713C7905…` |
| `desktop/resources/SteamProxy.ps1` | 66922 | `8B1C652CB9F7…` |
| `desktop/resources/steam-download.ps1` | 103964 | `12EFCDA08876…` |
| `desktop/resources/cm-splitter.ps1` | 24733 | `19A3E51EDE29…` |
| `desktop/resources/hosts-util.ps1` | 5117 | `321C9A21749F…` |
| `desktop/resources/split-proxy.ps1` | 20834 | `7C40317D0CBB…` |
| `desktop/resources/SteamDownloadRelay.cs` | 31120 | `06A4C2B7CFA1…` |
| `desktop/src/main.js` / `style.css` / `src-tauri/src/lib.rs` | 52737 / 15006 / 51283 | `846B10FA4FAE…` / `529C5160ADB8…` / `65543EAE8B60…` |

> 发布形态：`--no-bundle` 产物必须 **exe + 同目录 `resources\`** 一起分发。`ensure_scripts`（`lib.rs:206-292`）从 `resource_dir()` 取脚本、按内容比对后复制到 app_data；早期 `target\release\resources` 只含 `icon.ico`，等于 release 一直在用 app_data 旧脚本。实测首次启动 12 s 内完成刷新。

**末轮已知限制（不计入 §11 不变量，故不阻塞交付）**

- **F31（low）**：`Remove-HostsBlockText -ReclaimSeparator` 依赖 `state` 中 `hostsSepAdded` 的记账来回收换行；`state` 与实际 hosts 不一致（人工改过）时会静默少一字节。我方写入路径不产生该形状。
- **F34（low）**：主卡在动作返回瞬间落终态属乐观翻面；若通道随后失败（CA 权限不足致 `partial` / exit 1），主卡会短暂显示终态，再由 `correctSteamFromStatus` 校正。

**口径更正（供后续复核引用）**：`disable` 的「秒级翻面」指**动作返回（RESULT）后主卡落终态**，判据 ≤1.5 s（实测 740 ms / 513 ms，见验证报告 §28 / §29）；开关总耗时约 开启 76 s、关闭 27 s（三通道串行），两者不可混用。