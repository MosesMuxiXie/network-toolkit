# network-toolkit

一个原生桌面网络工具箱：**双链路并行、Steam 一键直连、P2P 直连，以及 UU 本机修复开关**。四组能力放在同一套界面里，按需单独开关，互不依赖。提供 Tauri 桌面版（Windows / macOS）和旧版 PowerShell 脚本入口。

| 工具 | 解决什么 | 管理员 |
| --- | --- | --- |
| **双链路并行** | 两条出口不同的网卡按连接分流，多线程下载叠加带宽 | 不需要 |
| **Steam 一键直连** | 一个开关同时接管社区/商店、在线 CM、下载通道，最多一次 UAC；带宽叠加由独立分流器管理 | 需要 |
| **P2P 直连** | 两台不同网络的设备接成同一个局域网（打洞 / 自建 relay / 隧道，哪条通走哪条） | 不需要 |
| **UU 本机修复**（Windows x64 · 实验性） | 针对校园网对 UU 登录域名的 SNI 阻断，在本机做定向 TLS 兼容；只处理 UU 认证连接，不是加速器、代理或 VPN | 每次切换需要 |

前三者都**不装驱动、不建虚拟网卡、不改系统路由**；只有可选的 Windows「UU 本机修复」会在开启时装载自有 WinDivert 内核过滤驱动，关闭时停止并清理。当前构建版本为 **v1.4.0**；在线检查以 GitHub 已发布的正式版为准。

---

## 桌面版（推荐）

原生窗口，浅色简洁界面；顶部页签切换四组工具，按钮带图标、状态与悬停说明。

从 [GitHub Releases](https://github.com/MosesMuxiXie/network-toolkit/releases) 下载最新安装包：

| 平台 | 文件 |
| --- | --- |
| Windows 10/11 x64 | `network-toolkit_<版本>_x64-setup.exe`（NSIS，推荐）或 `.msi` |
| macOS 11+ Apple Silicon | `network-toolkit_<版本>_aarch64.dmg` |
| macOS 11+ Intel | `network-toolkit_<版本>_x64.dmg` |

安装包自带运行所需的脚本，`caddy` 二进制由构建时打进包内（Windows 为 `caddy.exe`，macOS 为 `caddy`）。旧版留下的应用数据目录与 Bundle Identifier 保持不变，升级后已有脚本和配置继续可用。

> **v1.4.0 新增：UU 本机修复开关（Windows x64，实验性）**：桌面端新增独立「UU 修复」页签，专门启停只针对 9 个 UU 认证域名的 GoodbyeDPI 兼容引擎；包含 UAC 提权、状态核对、专属运行日志和六类边界说明。开启/关闭会创建或移除独立的 `NetworkToolkitUU` 按需服务，关闭时还会清理本工具自有且无人占用的 WinDivert 驱动，详见下文「工具四」。**它是针对已实测 SNI 阻断的本机兼容修复，不是 VPN、加速器或账号解锁工具，也不保证所有校园网、所有时间都能登录。** 前端回归为 `node desktop/scripts/test-uu-ui.mjs`。
>
> **v1.3.1 修复**：v1.3.0 中 `SteamOne.ps1` 与 `steam-download.ps1` 被保存成了无 BOM 的 UTF-8，Windows PowerShell 5.1 在中文系统上会按 GBK 误解码并报语法错误，导致 Steam 一键直连、自检均失败。现已固定为 UTF-8 with BOM，构建前自动校验/补齐，并在 CI 用真正的 Windows PowerShell 5.1 解析全部脚本。同时修复一键直连返回后的前端状态水合：卡片直接显示真实的社区 / CM / 下载明细，带宽叠加不再被误报为已就绪，状态确认完成后立即清除「正在刷新状态…」占位；回归测试为 `node desktop/scripts/t60-action-hydration.mjs`。

### 检查更新 / 自动升级

点击窗口右上角的 **「检查 / 更新」**：

1. 应用向官方仓库查询最新正式版，并比较版本；当前已是最新时在底部状态栏提示。
2. 有新版本时弹出更新面板，显示当前版本、最新版本与发布说明，并自动选中唯一受支持的 Windows x64 NSIS 安装器。
3. 点击安装后后台下载，实时显示进度，可取消；下载完成先校验官方 `SHA256SUMS.txt` 中的 SHA-256，再启动安装器并正常退出应用，由安装器完成覆盖升级与重启。
4. 校验失败、取消或下载出错时清理临时安装包并显示原因；若该发布没有可用的 NSIS 安装器或摘要，则禁用自动安装并提供官方发布页入口。

只接受 `MosesMuxiXie/network-toolkit` 官方 Release 的正式 SemVer 标签和 `*_x64-setup.exe`（NSIS x64）；拒绝预发布、降级、MSI/ZIP、任意 EXE、非官方来源、带 query/fragment 的地址以及摘要缺失或不匹配的包。GitHub 未登录 API 触发限流时，版本查询会回退到官方 `releases/latest` 重定向，并按构建流程的固定文件名取安装器与校验清单，仍可完成自动更新。

> **从旧版一次性升级**：早期「并行网络工具箱」没有内置更新器，无法由旧程序自己下载新包。首次请从前述官方 Release 手动安装一次新版；此后版本检查、下载、校验、安装与重启都在应用内完成。发布新版时由维护者在通过检查后推送 `vX.Y.Z` 标签触发 `.github/workflows/build.yml`，生成资产和校验清单后更新才会生效。

### 从源码构建

```bash
cd desktop
pnpm install
pnpm build          # 前端构建校验
pnpm tauri build    # 生成 Windows 的 exe、MSI、NSIS 安装器；macOS 生成对应产物
```

名称、版本、Bundle Identifier 集中在 [desktop/package.json](desktop/package.json)、[desktop/src-tauri/Cargo.toml](desktop/src-tauri/Cargo.toml) 与 [desktop/src-tauri/tauri.conf.json](desktop/src-tauri/tauri.conf.json)；更新后端位于 [desktop/src-tauri/src/updater.rs](desktop/src-tauri/src/updater.rs)，界面逻辑位于 [desktop/src/update.js](desktop/src/update.js)。构建前可运行 `node tools/check-release-version.mjs v1.4.0` 检查版本与名称的一致性，更新器前端测试为 `node desktop/scripts/test-update-ui.mjs`，UU 开关前端回归为 `node desktop/scripts/test-uu-ui.mjs`，PowerShell 编码回归为 `node desktop/scripts/test-powershell-encoding.mjs`。

**macOS 首次打开**：未签名/未公证的包会被 Gatekeeper 拦下，右键 →「打开」。桌面版 Steam 页在 macOS 上只有社区反代可用（`SteamProxy.sh`）；统一入口、CM 中继与下载通道为 Windows 实现。

---

## 旧版 PowerShell 脚本入口（Windows）

适合直接阅读或修改 PowerShell 的场合。与桌面版共享功能思路，但安装、快捷方式与界面各自独立；日常使用推荐上面的桌面版。

```powershell
powershell -ExecutionPolicy Bypass -File .\installer\install.ps1
```

安装脚本会把脚本复制到 `%LOCALAPPDATA%\ParallelNetworkToolkit`（沿用旧目录以兼容卸载/升级），准备 `caddy.exe`，并创建名为 **network-toolkit** 的桌面与开始菜单快捷方式。卸载脚本位于同一安装目录下的 `installer\uninstall.ps1`。

---
## 界面说明（每个按钮是干什么的）

窗口分四个标签页：双链路、Steam 一键直连、P2P、UU 修复。Steam 页内部只有一个总开关加四行通道状态；UU 页只有一个本机修复总开关，日常不需要动别的。**鼠标悬停在任何按钮上也会显示同一段说明。**

### 顶栏

| 控件 | 作用 |
|---|---|
| 平台标签 | 显示当前识别到的系统（Windows / macOS）；决定走 `.ps1` 还是 `.sh` / `.py` |
| **刷新状态** | 重新读三项状态。每次都要起一次 PowerShell，约 1 秒 |
| 状态栏（底部） | 显示当前正在做什么、上一次操作的结果 |

### 标签页一：双链路并行

把多条网卡同时在一条本地 SOCKS5 端口上并行出口。**不需要管理员，不改路由，不装驱动。**

| 控件 | 作用 |
|---|---|
| **重新检测链路** | 枚举网卡，只保留「已启用 + 有 IPv4 + 有默认网关」的，标出物理 / 虚拟与出口归属（校园网 / 手机蜂窝 / ICS 共享…） |
| **链路自检** | 让每条链路各下载 500 KB，验证它**真的能出网**，并报出速度。链路表里有不代表能上网 |
| **启动分流** | 在 `127.0.0.1:1080` 起 SOCKS5。新连接按网卡轮询分发 |
| **停止分流** | 停掉并释放 1080 |
| **打开分流日志** | 打开分流器自己的日志文件 |
| **用代理重启选中进程** | 给选中的程序设 `HTTP_PROXY` / `ALL_PROXY` 后重启它 —— 只有走系统代理的程序才吃得到这套分流 |
| **线程数** | 分片下载的并发线程数，默认 16。线程越多越容易吃满多条链路，小文件收益有限 |
| **分片（MB）** | 每个分片多大，默认 4 MB。文件要被切成这么多份才能并行下载 |
| **多线程下载测试** | 按上面两个参数跑一次真实下载，验证带宽是否真的叠加 |

**这个工具解决什么**：单条 TCP 只能走一条网卡，所以一条连接再快也压不满两条线。只有多线程 / 分片这类并发场景，才能把两条线的带宽加在一起。

### 标签页二：Steam 一键直连

一个按钮同时管四条通道，每条通道在界面上有自己的一行状态：

| 控件 | 作用 |
|---|---|
| **一键直连 Steam** | 提权一次（UAC）→ 社区/商店 → 在线 CM → 下载通道，逐条开启并写三段 hosts。**任一条失败只标该条，其余继续** |
| **关闭** | 同一份提权，**逆序**停下载 → CM → 社区，删三段 hosts、停进程、删开机自启；根证书只在「本次开启时新导入」的情况下才移除 |
| **自检** | 逐通道只读检查：社区拉一次页、CM 抽查握手、下载通道直连与经中继各测一次吞吐，不改任何状态 |
| 四行状态 | 社区 / 商店、在线 CM、下载通道、带宽叠加 —— 每行「亮」的判据写在下面工具二里，不是单看进程在不在 |
| 高级（默认折叠） | 单通道排障：CM 单独启停与测速、下载通道 CDN 选优 / 下载测试 / 解除限速、四个日志入口 |
| 合并日志 | 按 `[社区] [CM] [下载] [带宽] [总控]` 分行标注；「清空」只清界面，不动磁盘上的日志 |

**点一次要等多久**：一次 UAC + 三条通道串行 —— **开启约 76 秒、关闭约 27 秒**（社区 ~16 s + CM ~3 s + 下载 ~4 s）。前端等待上限 150 秒。注意「秒级」这个词在这里指**动作返回（RESULT）之后主卡落终态**那一段：判据 ≤1.5 s，实测 disable **740 ms**（§28）/ **513 ms**（§29），文案依次 已直连 → 正在关闭… → 未开启；它**不是**开关总耗时。超时只说明前端不再等，提示里会写明「后端可能仍在跑」—— 此时别连点，先看四行状态。

**这个工具解决什么**：原本三张卡片各管一段网络（社区反代 / CM 中继 / 分流），三套 hosts 段、三次 UAC、三处日志。现在它们是一个总开关下的三条独立通道，加上一条下载通道：社区/商店走本机反代，在线 CM 走分片中继，下载走真实 CDN 选优 + 回环透传，双网卡时再按连接轮换出口把带宽叠起来。

### 标签页三：P2P 直连

把两台不同网络里的设备接成**同一个局域网** —— 文件共享、Minecraft 局域网房间这类需要「互相看得见」的场景才能用。三条通道互补，哪条通走哪条。

| 通道 | 成本 | 能干什么 | 不能干什么 |
|---|---|---|---|
| **A · UDP 打洞** | ¥0 | 两端直连，流量不经过任何服务器；延迟就是两端之间的 RTT | 两端**都在校园网内**时打不通（网关代理 ARP + NAT 不环回） |
| **B · Cloudflare 中继** | ¥0（Workers 免费额度） | 补上 A 打不通的那一半：两端同网也能通，且绕开境外 DERP 的 300ms | 要自己部署一个 Worker（见下） |
| **C · 免费 TCP 隧道** | ¥0 | 把本机一个 TCP 端口暴露到公网，别人直接连（Minecraft 25565） | 只解决单端口；不做局域网发现；拿不到 445 这类特权端口 |

**A 通道怎么用**

1. 两端都点「启动」。卡片会从`未启用`→`等待对端`，并显示**邀请码**（= `base64(公网IP:端口|本地端口)`）。
2. 一端点「复制邀请码」发给对方；对方把邀请码解出来的 `IP:端口` 填到**对端**一栏，再点「启动」。
3. 命中后两端都变成`已连通`，卡片上能看到 RTT 与实际收发字节数。
4. 要走 UDP 应用（基岩版 19132 之类），把**本地 UDP**和**对端 UDP**都填上，才会开端口转发。

对称 NAT 下对方的真实端口会在预测值附近漂移，所以「喷射」默认 64：启动后向 `端口±64` 全扫一遍，命中即停。这个网络实测端口**单调递增**（步长 15–40），所以盲扫命中率很高。

**B 通道怎么用**

1. 点「登录 Cloudflare」——本机没装 wrangler 会先自动 `npm i -g wrangler`，然后拉起浏览器走 OAuth 授权（`wrangler login` 自己打开授权页）。
2. 授权完成后点「一键部署」：把 `p2p-worker.js` + `wrangler.toml` 复制到脚本目录下的 `tools\relay\`，跑 `wrangler deploy`，成功后**自动把 `https://p2p-relay.<子域>.workers.dev` 填进 Worker 一栏**。
3. 两端填**同一个房间名**（留空则自动生成，记得把生成的那个发给对方），各自「启动」。

没连账号时直接点「启动」也行：会先发现未登录，自动打开浏览器授权，并把「还没连上 Cloudflare 账号」写进状态卡，而不是丢一句看不懂的连接失败。

服务端只做房间内转发，看不到内容；同房间的所有连接互为对端。

**C 通道怎么用**

选服务商、填本地端口、点「启动」。**bore 免注册、单文件，没装会自动下载配好**——`https://github.com/ekzhang/bore/releases` 的 660 KB 压缩包直接解出 `bore.exe` 放到脚本目录的 `tools\` 下，随后立即启动并在卡片上显示 `bore.pub:端口`。也可以先点「安装 bore」只装不启动。

cpolar / ngrok / cloudflared / frpc 都要注册或登录，装不了就是装不了，界面会写明原因，不假装在忙。

**A 通道实测（当前校园网）**

| 项目 | 值 |
|---|---|
| NAT 类型 | 对称（同一 socket 对 5 个 STUN 拿到不同映射端口） |
| 端口分配 | 单调递增，20 次连续分配步长 15–40（均值 26.7） |
| 映射存活 | >90 秒（同一 socket 同一目的 90 秒内不变） |
| NAT 环回 | 不支持（发给自己公网映射无回应） |
| 跨 socket 注入 | 不成立（两端互相打对方映射收不到） |

结论：**对外打洞可行，校园网内部两台设备之间打不通** —— 后者只能走 B。

### 标签页四：UU 本机修复（仅 Windows x64，实验性）

这一页解决的是另一类问题：校园网对 UU 的**登录认证连接**做域名级阻断，客户端因此卡在登录或认证。它不是加速页面，也不控制 UU 的节点、会员或游戏加速。

| 控件 | 作用 |
|---|---|
| **开启本机修复 / 关闭本机修复** | 每次切换都会请求一次管理员授权（UAC）。开启后核对自有服务、引擎进程与驱动都已就绪；关闭会停止并移除服务，并清理本工具自有且无人占用的内核驱动 |
| **重新检查** | 只读查询当前状态，不修改系统，也不会补充权限 |
| **清空** | 只清空这一页的运行输出，不影响其他标签页 |

页面上固定写明六类边界：仅限本机 Windows x64；只处理已经测到的 SNI 触发的连接重置；不是 VPN、代理或提速器；需要管理员授权且会装载内核驱动；只清理本工具自己的服务与被释放的驱动，不结束其他 DPI / UU / 代理进程；必须退出 UU → 切换开关 → 重开并验证，不代替人工账号登录。

## 工具一：双链路并行

把 Windows 上两条**互相独立**的链路（比如 校园网 Wi-Fi + 手机 USB 共享）按连接分流，让支持代理的软件同时使用两条线路。

> 它做的是**连接级分流**，不是带宽聚合：一条 TCP 连接只能走一条链路，只有多连接下载（多线程 / 分片）才可能叠加。

### 原理

1. 本机起一个 SOCKS5 + HTTP CONNECT 代理（默认 `127.0.0.1:1080`）；
2. 每进来一条连接，用 Windows 的 `IP_UNICAST_IF`（socket 选项 31）**强制指定出口网卡**，再按连接轮询；
3. 因为是在 socket 层指定网卡，**不需要管理员权限、不改系统路由、不干扰 VPN / TUN**；
4. 下载器把文件切成多段 → 每段各自命中不同网卡 → 两条链路同时跑。

### 图形界面

双击 `gui\AdaptersGUI.ps1`，或从工具箱启动器进入。

- **重新检测链路**：列出所有 Up 状态、有默认网关的网卡，标出物理/虚拟与出口归属
- **链路自检**：每条链路各下载约 500 KB，看到两行 OK 才算通
- **启动 / 停止分流**：在 `127.0.0.1:1080` 起停代理
- **用代理重启选中进程**：列出有窗口的进程，双击即用代理环境重启
- **多线程下载测试**：调 `multi-fetch.ps1`，看叠加效果

命令行模式（不开窗口）：

```powershell
powershell -ExecutionPolicy Bypass -File .\gui\AdaptersGUI.ps1 -Status
powershell -ExecutionPolicy Bypass -File .\gui\AdaptersGUI.ps1 -StartQuiet
powershell -ExecutionPolicy Bypass -File .\gui\AdaptersGUI.ps1 -StopQuiet
```

### 脚本清单

| 文件 | 作用 |
| --- | --- |
| `split-proxy.ps1` | 分流代理（SOCKS5 + HTTP CONNECT），自动探测网卡；`-Probe` 自检、`-List` 查看链路 |
| `multi-fetch.ps1` | 多线程分段下载器（IDM 原理），支持 `-Proxy` |
| `dl.ps1` | 一键：自动检查并启动分流器 + 多线程下载 |
| `app-split.ps1` | 列出有窗口且联网的进程，选择后用代理环境重启它 |
| `app-split.bat` | 双击入口：先自检链路，再选择软件 |

### 环境要求

- Windows 10 / 11，PowerShell 5.1+
- 两条**物理**且**出口不同**的链路（例如 校园网 Wi-Fi + 手机 USB 共享）
- 手机必须是 **USB 共享**；「手机开 Wi-Fi 热点让电脑连」不行 —— 一块无线网卡不能同时关联两个 Wi-Fi

### 快速开始

双击 `app-split.bat` → 自动自检 → 输入编号选择要分流的软件。

命令行方式：

```powershell
# 查看当前可用链路
powershell -ExecutionPolicy Bypass -File .\split-proxy.ps1 -List

# 链路自检（每条链路下载 500 KB，通过返回 0，失败返回 1）
powershell -ExecutionPolicy Bypass -File .\split-proxy.ps1 -Probe

# 双线下载
powershell -ExecutionPolicy Bypass -File .\dl.ps1 -Url https://example.com/big.iso -Threads 16
```

自检输出示例：

```
自检目标: mirrors.tuna.tsinghua.edu.cn (101.6.15.130)，每条约 500 KB
  [主] WLAN        10.66.81.134 ... 连接  145 ms | 下载  0.51 MB/s | OK
  [副] 以太网 2     192.168.0.2  ... 连接  191 ms | 下载  0.50 MB/s | OK
自检通过
```

### 软件支持度与验证

#### 列表里的标记

| 标记 | 来源 | 含义 |
| --- | --- | --- |
| `[支持]` / `[部分]` / `[不支持]` | 内置名单 | 已人工确认过的常见软件 |
| `[支持*]` | 静态扫描 | EXE 导入了 `winhttp`/`wininet`/`libcurl`，或属于 Electron/Chromium/CEF |
| `[很可能*]` | 静态扫描 | Qt Network 程序，通常跟随系统代理 |
| `[未知*]` | 静态扫描 | 只看到 `ws2_32`，或读不到导入表（加壳/动态加载） |
| `[不支持*]` | 静态扫描 | 没有网络导入表 |

带 `*` 的只是静态推断，不代表一定能用。

#### 启动后实测（自动）

选好软件并启动后，脚本会观察 12 秒：

- 统计经过代理端口的连接峰值——有连接说明它确实走了代理；
- 同时统计两条网卡各自的峰值速率——两边都有流量才算真的双线。

```
正在观察 12 秒：确认是否真的走代理、两条链路是否都在动 ...
  实测：经代理的连接峰值 8 条 → 该软件确实走了代理
  WLAN: 峰值 212.6 Mbps
  以太网 2: 峰值 24.7 Mbps
```

也可以手动触发：`app-split.ps1 -Verify -Port 1080`。

> 当检测到 DNS 返回 `198.18.x`（Clash TUN 的 fake-IP）时，代理会用 DoH 重新解析真实 IP，避免连到假地址。

### 链路出口识别

`-List` 会按网段标出每张网卡的出口归属，避免把蜂窝链路当成校园网：

```
可用链路（按优先级排序）：
  [1] WLAN      10.66.81.134 网关 10.66.80.1  度量 30 物理 | 出口 校园网
  [2] 以太网 2   192.168.0.2  网关 192.168.0.1 度量 35 物理 | 出口 手机共享
```

内置网段：校园网 `10.66.80.0/21`、iPhone 蜂窝 `172.20.10.0/28`、手机共享 `192.168.42/43/49.0/24`、ICS `192.168.137.0/24`。

`multi-fetch` 不带 `-Proxy` 时会强制直连（`--noproxy *`），不会误走系统代理。

### 实测参考

同一台机器、校园网 Wi-Fi + 手机 USB 共享：

| 配置 | 速度 |
| --- | --- |
| 单走 Wi-Fi，8 线程 | 50.4 Mbps |
| 单走手机 USB，4 线程 | 30.9 Mbps |
| 两条分流，8 线程 | 59.6 Mbps |

叠加后的上限约等于两条链路之和（50 + 31 ≈ 80 Mbps），不是翻倍。

### 限制

| 限制 | 说明 |
| --- | --- |
| 单连接不会变快 | 一条 TCP 流只能走一条链路 |
| 非代理型软件用不了 | Steam、游戏启动器、Windows Update 需要 `/32` 路由或双 WAN 路由器 |
| 仅 Windows | 依赖 `IP_UNICAST_IF` |
| 只处理 TCP | UDP / QUIC 不走代理（浏览器会自动回落 TCP） |
| 手机流量计费 | 第二条链路走蜂窝网络会产生流量费用 |

`mac/` 下另有一份 macOS 实现（Python + Shell），原理相同，用 `SO_BINDTODEVICE` 替代。

---

## 工具二：Steam 一键直连（社区 / 商店 / 在线 CM / 下载）

Steam 的四件事各有各的断法，现在收进一个开关：

| 通道 | 断在哪 | 本工具怎么解 | 代价 |
| --- | --- | --- | --- |
| **社区 / 商店** | ClientHello 里的 SNI 命中黑名单，连接立刻被 RST | 本机 Caddy 终结 TLS，再用 `steampowered.com` 做域前置转发 | 独占 443 + 装一张本地根证书 |
| **在线 CM** | TCP 握手放行、明文放行，ClientHello 一发出去就 RST | 本机中继把首包切成 20 字节一段、间隔 3 ms 写出（该网络 DPI 不做流重组） | 528 个本地监听 + 一次重启 Steam |
| **下载通道** | CDN 主机名解析到不可达或很慢的节点 | 从真实内容日志取 `*.steamcontent.com` → 并行 Range 测速选优 → 回环 443 端到端透传 | 只绑 127.0.0.10–25，不终结 TLS |
| **带宽叠加** | 一条 TCP 连接只能走一条网卡 | 中继出站**按连接**轮换绑定不同网卡的源地址 | 至少两条可用链路，且下载本身要多连接 |

**最多一次 UAC**：总控 `SteamOne.ps1` 自己提权一次，三个子脚本一律带 `-NoElevate` 运行；关闭同样只提权一次。任何一条失败只写该条的 `*_ERR`，其余通道继续。

### 一、点一次「一键直连」到底做了什么

1. 提权（一次 UAC）；
2. **社区 / 商店**：起 Caddy(443) → 根证书不存在才导入 → 写 `# === SteamCommunity ===` 段 → 验证一次 → 注册开机自启；
3. **在线 CM**：起分片中继（528 监听）→ 写 `# === SteamCM ===` 段 → 刷 DNS 缓存；
4. **下载通道**：CDN 选优 → 起回环透传中继（127.0.0.10–25:443）→ 实测绑定 → 写 state 并回读 → 写 `# === SteamDownload ===` 段 → 后置校验；
5. 合并成一份 `KEY=VALUE` 交给界面渲染四行状态（**不看退出码**：`partial` 的退出码也是 0）。

顺序固定「社区 → CM → 下载」，关闭时逆序。每段 hosts 写完都做**兄弟段字节比对**：只准动自己那段，另外两段逐字节不许变。

### 二、四行状态怎么算「亮」

| 行 | 亮 = 这些条件同时成立 |
| --- | --- |
| **社区 / 商店** | Caddy 在跑 ∧ 443 在听 ∧ 本段 hosts 就位 |
| **在线 CM** | 中继进程在 ∧ 监听数与计划一致 ∧ CM 段与当前 DC 表一致 |
| **下载通道** | `DL_ENABLED=1 ∧ DL_LISTENERS>0` ∧ 段就位 ∧ state 可解析 |
| **带宽叠加** | 下载通道可用 ∧ ≥2 条物理链路 ∧ 出口命中 ≥2 |

少哪一条，`CH_*_DETAIL` / `CH_*_ERR` 会逐项指名（例如「社区未就绪：Caddy=0 443=0 hosts=1」），而不是只丢一句「未启用」。

### 三、通道一：社区 / 商店（域前置）

校园网 / 企业网里 `steamcommunity.com` 常被按 **SNI 字符串**阻断：TLS ClientHello 里的 Server Name 命中黑名单，连接立刻被 RST。所有依赖该域名的页面（社区、市场、创意工坊、个人资料）全部打不开。

本通道**不依赖代理、不建虚拟网卡**，只在本机做一件事：**终结 TLS，再用 Akamai 域前置转发**。

1. 把 `steamcommunity.com` 的 hosts 指向 `127.0.0.1`；
2. 本机 Caddy 在 443 监听，用自签根证书对浏览器出示 `steamcommunity.com` 的证书；
3. Caddy 再向上游发起**真正的 TLS**，但：
   - `SNI = steampowered.com`（未被封的 Valve 白名单域名）
   - `Host = steamcommunity.com`
4. Akamai 校验通过这张 Valve 多域名证书（一张证书覆盖 47 个 Valve 域），按 `Host` 把请求路由到社区源站，回包照原路返回。

**为什么 SNI 再封也能用**：它从头到尾都不用 `steamcommunity.com` 作为 SNI。

| 情况 | 结果 |
| --- | --- |
| SNI 解封 | 可用，多一跳本地转发（约 +0.1s） |
| SNI 重新封 | 可用 —— 这正是它的设计目标 |
| `steampowered.com` 也被拉黑 | 才会失效，把 Caddyfile 里的上游换成 `steam.tv` 或 `steamgames.com`（同一张证书覆盖） |

实测（Caddy 的 `access.log` 里能看到 Steam 客户端自己的请求；历史实测时该文件还跟着 Caddyfile 的工作目录落在 `resources\`，t27 起改落运行期目录，见 §十二 F17）：

```
Caddy 进程：运行中 PID 8832
443 监听：是
hosts 指向：127.0.0.1
根证书：已信任
本机反代：HTTP 200，耗时 0.483s
浏览器加载：DOM 174,192 字符，title=[Steam Community]
```

```
"User-Agent": ["Mozilla/5.0 (Windows NT 10.0; Win64; x64; Valve Steam Client/default/1792618285) ..."]
"uri": "/gid/.../ajaxgetvanityandclanid/?origin=https://steamloopback.host"
"status": 200
```

即 **Steam 客户端内嵌浏览器也走通了**，不只是系统浏览器。

**已知限制**：

1. **登录仍需临时开代理**：`login.steampowered.com` 的域前置被 Akamai 返回 403（它校验 SNI 与 Host 一致性）。登录时开一次代理，登录完关掉。
2. **部分 API 模块可能空白**：`api.steampowered.com` 同理。社区主页、市场、创意工坊、个人资料不受影响。
3. **443 端口独占**：本通道占用本机 443。装了 IIS 或其他 HTTPS 服务需先让出（下载通道用的是 127.0.0.10–25:443，不与 `0.0.0.0:443` 抢）。
4. **hosts 偶被占用**：脚本已做重试，仍失败会在日志里明确报错。

---

### 四、通道二：在线 CM（TLS 分片）

Steam 底部状态栏显示 **NO CONNECTION**，库里能看、头像能显示，但好友和聊天一直掉线。这不是商店或社区的问题，是 **CM（连接管理器）** 连不上。

Steam 的 CM 走自己的 TCP 协议（27015–27036 端口，WebSocket 走 443），**不读系统代理**（注册表 `HKCU\Software\Valve\Steam` 的 `ProxyMode` 是空的），所以 Clash 之类设了系统代理也管不到它。

实测该网络对 CM 的处理是：**TCP 三次握手放行，ClientHello 一发出去就回 RST**。24 个 CM 域名 × 23 个端口 = 552 个组合，TLS 成功 0 个；但同一批 IP 的 80 端口明文 HTTP 是 404 正常。也就是说封的是 **TLS 握手**，不是 IP 也不是端口。

关键发现：**这台网络的 DPI 不做 TCP 流重组**，只在单个 TCP 段内匹配 ClientHello 的特征。于是把首包切开分几次发出去就能过：

| 每段字节 | 段间延迟 | 结果 |
|---|---|---|
| 1 | 30 ms | OK（TLS 1.2 握手成功）|
| 3 | 10 ms | OK |
| 10 | 5 ms | OK |
| 50 | 2 ms | OK |
| 1000（不分片）| 0 | **RST** |

所以不需要任何代理：本机起一个转发器，把 Steam 发给 CM 的字节切成 20 字节一段、间隔 3 ms 写出去，CM 回来的数据原样转发。全程走本地回环，**不经过任何境外节点**。

**结构**：`cm-splitter.ps1`（启停 / 状态 / 测速 / 维护 hosts）+ `CmSplitter.cs`（转发器本体，`TcpListener` + 分片写 + 双向 `Pump`）。24 个 CM 域名指向 `127.0.0.2`–`127.0.0.25`，每个 IP 监听 22 个端口（27015–27036），共 **528 个监听**；hosts 里由 `# === SteamCM BEGIN ===` / `# === SteamCM END ===` 包住，关闭时整段删除。

**实测**：

```
CH_CM_ENABLED=1  CH_CM_PID=23100  CH_CM_LISTENERS=528  CH_CM_DC=24

cmp1-hkg1  403  0.414s   （含 TLS 握手）
cmp2-hkg1  403  0.400s
cmp1-sgp1  403  0.760s
```

同一条 `cmp1-hkg1:27018` 走 SOCKS5 代理要 3.47 s，分片中继 **0.41 s**，快 8 倍，而且不消耗节点流量。Steam 侧日志确认：

```
ConnectionCompleted() (127.0.0.2:27020, WebSocket)
[Connected, 4, 7] Logging on [U:1:...]
[Logged On, 4, 7] processing complete
```

**已知限制**：24 个 DC 里约 18 个可用（`cmp1/2-tyo3`、`ext1/2-bom2`、`ext1/2-maa2` 是 IP 本身路由不通，不是 DPI 问题）；需要 528 个监听端口，防火墙弹窗要允许；开过 UU 加速器后它会改写 hosts，重新点一次「一键直连」即可覆盖回来。开启后要**彻底退出 Steam 再启动**（托盘右键退出，不是关窗口），CM 才会重新解析域名。

### 五、通道三：下载通道（真实 CDN 选优 + 回环透传）

Steam 下载慢通常不是带宽不够，而是被解析到了一个不可达或很挤的 CDN 节点。这条通道做四件事：

1. **取真实主机名**：从 Steam 自己的 `logs\content_log.txt` 里抓 `*.steamcontent.com` 主机名（最近出现过的、按出现次数排序），抓不到就用内置兜底列表；
2. **选优**：对每个主机名解析出候选 IP，然后用 **4 MB × 4 段并发 Range 请求**实测吞吐，取最快的一个（`-ProbeBytes` / `-ProbeRounds` 可调）；
3. **映射**：把选中的主机名前 N 个（`-MaxHosts`，默认 8，上限 16）逐条写进 `# === SteamDownload ===` 段，指向 `127.0.0.10`、`.11`、…；
4. **透传**：本机中继在 `127.0.0.10`–`127.0.0.25` 里为每个主机名各起 **443 与 80 两个**监听（主机数默认 8、上限 16 ⇒ **监听键数 = 主机数 × 端口数**，默认 16、最多 32），把 Steam 发来的字节**端到端**转给该主机名的真实 IP，回程原样交回。

**三条硬约束（不做就会坏事）**：

- **不终结 TLS、不装证书**：中继只是 TCP 转发，证书仍是 Valve 自己签发的真证书，Steam 用自带 CA 校验，端到端信任链不断。这也是它与通道一（必须终结 TLS）的根本区别。
- **只绑回环**：`127.0.0.10+`，不绑 `0.0.0.0`、不占 `0.0.0.0:443`，与社区通道的 443 不冲突。
- **只写自己那一段**：写前后都比对另外两段 hosts 的字节，变了就回滚。

**出口轮换 = 叠加的前提**：中继每接一条新连接，就按轮询选下一块物理网卡，用 `bind` 把出站 socket 绑到那块的源地址上（绑不上再退 `IP_UNICAST_IF`，再退系统默认）。Steam 下载本身是多连接并发的，于是不同连接落在不同网卡上 —— 单连接仍然只走一条，但整体带宽可以叠加。`DL_IFACES` / `DL_EGRESS_HITS` 就是每块网卡被选中了几次。

**降级行为**：候选 CDN 全部不可达时（校园网常见），下载通道自己标 `DL_ENABLED=0`、`DL_ERR=候选 CDN 全部不可达`，**社区与 CM 不受影响**，整体状态是 `partial`。这时可以过一会儿重试，或用 `-MapFile` 手工指定要映射的主机名/IP。

**实测吞吐**：本机单链路 **24.9 MB/s（≈199 Mbps）**，吃满 200 M 的线路，中继单连接不劣化。双链路「≈2× 叠加」**仍未实测**（需要两张物理网卡），见本文件 §八「未验证」。

**批量导入 MapFile 的三种形态**（`-MapFile <json>`）：

```json
[{ "host": "cache1.example.steamcontent.com", "ip": "1.2.3.4" },
 { "host": "cache2.example.steamcontent.com", "ip": "1.2.3.5" }]
```

也支持单个对象 `{ "host": …, "ip": … }` 与 `{ "hosts": [ … ] }` 两种写法；条目里可带 `"port"`。

### 六、通道四：带宽叠加（判决与前提）

| 项 | 说明 |
| --- | --- |
| 判据 | 下载通道可用 ∧ ≥2 条物理链路 ∧ 出口命中 ≥2，`CH_BOND_ENABLED=1` |
| 前提 | 下载本身必须**多连接**；单连接只能走一块网卡，任何方案都叠不了 |
| 只有一块网卡时 | 行内会明说「1 条链路，单连接不能叠加」，不会假装已叠加 |
| 上限 | 接近各链路之和，不是翻倍；受 CDN 侧连接数限制 |

### 七、高级区保留的单通道排障命令

日常只需要总开关；下面这些用于单独定位某一条通道。

| 命令 | 作用 |
| --- | --- |
| `SteamOne.ps1 -Action status \| enable \| disable \| test` | 总控。`-NoCm` / `-NoDownload` / `-NoCommunity` 只动子集 |
| `SteamProxy.ps1 -Action enable \| disable \| status \| test` | 只动社区/商店（Caddy + 证书 + SteamCommunity 段） |
| `cm-splitter.ps1 -Action enable \| disable \| status \| test` | 只动 CM 中继 + SteamCM 段 |
| `steam-download.ps1 -Action status \| enable \| disable \| test \| select \| restore-config` | 只动下载通道；`select` 只跑选优，`restore-config` 用最新备份还原 `config.vdf` |

```powershell
# 总控（桌面端点的就是这个）
powershell -ExecutionPolicy Bypass -File SteamOne.ps1 -Action enable
powershell -ExecutionPolicy Bypass -File SteamOne.ps1 -Action status

# 只测下载通道：重新选优 + 直连/经中继各测一次
powershell -ExecutionPolicy Bypass -File steam-download.ps1 -Action test

# 解除下载限速（先备份 config.vdf，回读失败自动还原）
powershell -ExecutionPolicy Bypass -File steam-download.ps1 -Action enable -Unthrottle
```

**输出契约（`KEY=VALUE`，桌面端按字段渲染；`status` 恒 0 退出）**：

| 前缀 | 关键字段 | 含义 |
| --- | --- | --- |
| `STEAM_` | `ACTION` / `CODE` / `ENABLED` / `REQ` / `READY` / `PARTIAL` / `ADMIN` / `ELEVATED` / `HOSTS_COMMUNITY` / `HOSTS_CM` / `HOSTS_DOWNLOAD` / `ERR` / `HINT` | 总控：请求了几条、就绪几条、是否部分可用 |
| `CH_COMMUNITY_` | `ENABLED` / `DETAIL` / `ERR` | Caddy ∧ 443 ∧ hosts |
| `CH_CM_` | `ENABLED` / `PID` / `LISTENERS` / `DC` / `DETAIL` / `ERR` | 中继 ∧ 监听数 ∧ 段一致 |
| `CH_DL_` | `ENABLED` / `PID` / `LISTENERS` / `MAPPED` / `DETAIL` / `ERR` | 中继 ∧ 实测绑定 ∧ 段 ∧ state |
| `CH_BOND_` | `ENABLED` / `LINKS` / `LINK_NAMES` / `DETAIL` / `ERR` | 带宽叠加判据 |
| `DL_` | `ENABLED` / `LISTENERS` / `HOSTS` / `STATE_OK` / `MAPPED` / `TARGETS` / `IFACES` / `EGRESS_HITS` / `ROLLBACK` / `ERR` / `HINT` | 下载通道自身 |
| `SP_` | `CADDY` / `PORT443` / `HOSTS` / `CA` / `CA_WAS_PRESENT` / `CA_REMOVED` / `CA_AFTER` / `ROLLBACK` / `EXIT` | 社区自身（`CA_*` 三值见「回滚」） |

`CODE` 三态：`ok`（请求的都就绪）/ `partial`（部分就绪，退出码仍是 0）/ `error`（退出码 1）。

### 八、已验证 / 未验证（诚实分栏）

**已验证**（本仓库的验证报告 `docs/verify-steam-unified.md` 里逐条记录了命令与输出）：

| 项 | 结果 |
| --- | --- |
| 三通道 `enable → status → disable` 全链 | 每轮都跑，退出码与字段自洽 |
| hosts 逐字节还原 + 四形状（F30，§29） | 三种通道 `enable → disable` 后系统 hosts 的 Base64 恒等（`DQo=` = `0D 0A`），三段 markers 归零；§29 四种形状（段在 EOF 且基线末行有 CRLF / 段在中间 / 段在 EOF 无换行 / 完全无段）全部 PASS，聚合往返 `2 B → 1476 B → 2 B` |
| 证书条件删除两场景 | 新装：`WAS_PRESENT=0 / REMOVED=1 / AFTER=0` 且证书消失；预存：`1 / 0 / 1` 且证书保留 |
| 回环透传字节一致 | 11,600 B 进出完全相同（不经 TLS 改写） |
| 真实 CDN 一次可达时 | 8 个主机名映射成功、`DL_LISTENERS`=16（8 主机 × 443/80）且与实际绑定键数一致 |
| 失败回滚 | 社区起不来 → `SP_ROLLBACK=1`；下载少绑 → `DL_ROLLBACK=1`；三处都不留 hosts 段与孤儿进程 |
| 兄弟段断言 | 负例能逐字点名「社区段 字节被改动」/「CM 段 在本通道写入时被删除」，三个写 hosts 的脚本都接了这个断言（t19 §20） |
| 三态判定 | 请求 1 条成功 = `partial`、全失败 = `error`、未请求 = `ok` |
| MapFile 五形态解析（F13） | 对象数组 ×2 / ×1、单对象、`{hosts:[…]}`、单条数组都按条目数解析（2/1/1/2 条）；空数组与坏数组各有一条负例并逐条点名缺哪个字段；产品 `-SelfTest` 6/6 PASS（t19 §20） |
| 运行期产物清脏（S13） | 默认目录实测：`steam-download.log` 559 B、state 1095 B、pid、counters 都在 `%LOCALAPPDATA%\SteamUnified\`，`inResources=False`，`resources` 无 log/bak（t19 §20） |
| 监听收敛与写盘 BOM（F11/F12） | 三轮全新 `StateDir` 均 16 监听、`disable` 后 0 残留；state/计划文件写盘采样 625 次，0 次非 BOM（t19 §20） |
| `CH_DL_ENABLED` 三条件（N2） | 杀中继 → 0（`listeners=0`）；删下载段 → 0（`state=0`）；删 state → 0（`state=2`），`status` 全程 exit 0（t19 §20） |
| 失败即回滚（F14） | util 缺失 / 非法 hosts 路径 / 不可写 `StateDir` 三种中途异常都是 exit 1 + `DL_ROLLBACK=1` + 零残留（t19 §20） |
| 分流器日志落运行期目录（F15，t25 已修） | `split-proxy.ps1 -LogDir` 默认 `%LOCALAPPDATA%\SteamUnified`，与 Rust `runtime_dir()` 同目录同文件名；实测 5 s 产出首行日志（t19 §20） |
| 社区 `access.log` 落运行期目录（F17，t27 已修） | t27 终态字节（`03CEF9825834…` / 63899B）上：`resources` 17→17、`new_files=0`、FileSystemWatcher `events=0`，运行期出现 `access.log` 与 `Caddyfile.runtime`，caddy 的 PEB cwd 实测在 `%LOCALAPPDATA%\SteamUnified\`（t28 §21） |
| 静态回归 | 与本工具链相关的六份 `.ps1`（`SteamOne` / `SteamProxy` / `cm-splitter` / `steam-download` / `hosts-util` / `split-proxy`）AST 解析 0 错、UTF-8 BOM 全在；`node --check`、`pnpm build`、`cargo check` 全绿；`cargo test --lib` 连跑 3 次均 12 passed |
| 证书按 `ca-state.txt` 撤销（F18，t29 已修） | 四场景独立复跑（t34 §24）：干净 `57→58→57`；预置则 `58` 不变（`1/0/1`）；拒绝注册表写权限 → `partial` + `SP_ERR` + exit 1 且证书保留、无 `.tmp`；删 `ca-state.txt` → `WAS_PRESENT=-1` + `partial` + `SP_HINT` 且不删 |
| 主卡「状态异常」分级（F21，t33 已修） | 桩测 15/15：`error` 显示「状态异常：<首个异常原因>」+ 红点 + `title` 全文 + 点击展开高级；`STEAM_ENABLED=1` 带错仍显示「已直连」+「已生效，但有通道异常」，绝不回落「未开启」；t34 造「Caddy 在跑 + hosts 未映射」实机复现成立 |
| release exe 无 dev-server 可启动（t34） | 未起 vite，`target/release/parallel-network-toolkit.exe` 双击即渲染（pid 53896，标题「并行网络工具箱」），7 项断言全 True；自检 71.4 s 后 footer 显示「自检：0/3 条功能通道通过」、日志 `STEAM_CODE=ok` |
| 单测隔离（F16，t26 已修） | 断言改到 `%TEMP%` 后，`cargo test --lib` 连跑 3 次均 12 passed，运行期 `split-proxy.log` 跑前跑后同 hash、`su-split-log-*` 零遗留（t34 §24） |
| 主卡 RESULT 后即时落终态（F24②，§28/§29） | 判据 ≤1.5 s：动作返回即落终态，实测 **740 ms**（§28）/ **513 ms**（§29）；关闭全程 ~27 s，两者不可混为一谈 |
| 发布形态：exe + `resources\` 整体分发（§29.1） | `--no-bundle` 产物 = exe + 同目录 `resources\`（18 条目 / 53,535,947 B）；首次启动 12 s 内把 app_data 脚本刷成新字节，落点核对通过 |
| 下载通道单链路吞吐 | 本机 **24.9 MB/s（≈199 Mbps）**，吃满 200 M 单链路；中继单连接不劣化（双链路叠加仍未实测，见下表） |

**未验证**（不要在别处当成「已支持」）：

| 项 | 现状 |
| --- | --- |
| **双网卡带宽叠加实测** | 只做到「判据与轮换代码就位 + 单网卡不劣化」，**两支链路同时下载的叠加数据还没有** |
| 真机 Steam 下载速率 | 本环境 `*.steamcontent.com` 全不可达；回环透传（11,600 B 字节一致）与降级路径验过，Steam 客户端真实下载速率没有样本 |
| 真实 `content_log.txt` 驱动的 CDN 选优 / 节点可用性 | 用夹具与内置兜底验证过解析与选优逻辑，未用真实内容日志做过端到端选优，也没有多节点可用性统计 |
| `docs/spec-steam-unified.md` §10 的 AC-4 / AC-6 真机项 | 未执行，条目定义见 spec |
| GUI 真机手测（仅静态推演/缩短常量） | UAC 安全桌面点「否」（只映射过 1223）、前端真等满 120 s、两个通道同时改写 hosts 的竞态 —— 这三项没有真机样本，判断时别当已验 |

> **CDN 可达性单独说明**：`*.steamcontent.com` 的可达性随网络与时间波动。同一台机器上本轮全部不可达、下一轮可能可达 —— 所以下载通道的 `partial` 不一定是代码问题，先看 `DL_ERR` 与 `DL_TARGETS`。

### 九、高网速的可复现实测步骤

目的：把「中继有没有开销」和「双网卡能不能叠加」分开测，别把两者混成一句「变快了」。

**第 0 步：准备一个真实下载地址**

```powershell
# 从 Steam 内容日志里取最近用过的 CDN 主机名（真实、与你所在网络匹配）
Select-String -Path "$env:ProgramFiles(x86)\Steam\logs\content_log.txt" `
              -Pattern 'https://([\w\.\-]+\.steamcontent\.com)' -AllMatches |
  ForEach-Object { $_.Matches } | ForEach-Object { $_.Groups[1].Value } |
  Sort-Object -Unique | Select-Object -First 8
```

再去 Steam 客户端里下一个小游戏，记下 `content_log.txt` 里出现的那条完整 `https://<host>/depot/...` 地址（steamcontent 的路径带 depot/chunk 参数，直接拿来 curl 即可）。

**第 1 步：直连基线（单连接）**

```powershell
curl.exe -s -o NUL --max-time 60 `
  -w "direct  %{speed_download} B/s  %{time_total}s`n" $url
```

**第 2 步：同一地址走中继（不动 hosts，用 --resolve 指到回环）**

```powershell
$host = ([uri]$url).Host
curl.exe -s -o NUL --max-time 60 `
  --resolve "$host`:443:127.0.0.10" `
  -w "relay   %{speed_download} B/s  %{time_total}s`n" $url
```

判据：**单网卡时中继速率应落在直连的 ±10% 内**，只证明「不劣化」；持续低于直连 20% 以上说明中继有瓶颈（先看 `DL_IFACES` 是否只有一块、`DL_CONNS` 是否真的在涨）。

**第 3 步：多连接（叠加的必要条件）**

```powershell
# 16 条并发，看总吞吐（PowerShell 5.1 用 Start-Job）
$jobs = 1..16 | ForEach-Object {
  Start-Job { param($u) curl.exe -s -o NUL --max-time 60 -w "%{speed_download}" $u } -ArgumentList $url
}
$jobs | Wait-Job | Receive-Job | Measure-Object -Sum
$jobs | Remove-Job
```

**第 4 步：记录指标（每次对比都要这五项）**

| 指标 | 取法 |
| --- | --- |
| 起止时间 | 记录本地时钟，跑满 60 秒或下完为止 |
| 平均速率 | 上面 `%{speed_download}`，16 并发取 `Sum` |
| 连接数 | `curl` 并发数；中继侧看 `DL_CONNS` |
| 网卡分布 | 前后各取一次 `Get-NetAdapterStatistics -Physical \| Select Name,ReceivedBytes`，算增量速率 |
| 出口命中 | `DL_EGRESS_HITS`（形如 `{以太网 2=8;WLAN=8}`） |

**第 5 步：只有双网卡才谈叠加**

```powershell
Get-NetAdapter -Physical | Where-Object Status -eq 'Up' |
  Select-Object Name,InterfaceDescription,LinkSpeed
```

两块物理网卡都 Up、出口不同（校园网 + 手机 USB 共享之类），再跑第 3 步：总吞吐明显高于单卡上限才算叠加成功；**只有一块网卡时，任何结果都不能证明叠加**，最多证明「走中继没变慢」。

### 十、回滚与安全边界

**关闭（或失败回滚）做了什么**：

1. 逆序停：下载中继 → CM 分片中继 → Caddy；
2. 删三段 hosts（逐段定位删除，不重写整个文件）；
3. 删开机自启项；
4. 按条件删根证书：**只删「本次 enable 由本工具新导入」的那一张**，开启前就存在的一律保留。判据是证书指纹（SHA-1），不看名字；
5. `config.vdf` 只在「解除限速」时动过，且写前有备份（见下）。

| 对象 | 边界 |
| --- | --- |
| **根证书** | 三值自洽：`SP_CA_WAS_PRESENT=0` 才可能 `SP_CA_REMOVED=1`，此时 `SP_CA_AFTER=0`；预存证书 → `1 / 0 / 1`，绝不删 |
| **hosts 三段** | `SteamCommunity` / `SteamCM` / `SteamDownload` 各自 BEGIN/END，互不覆盖；其它行（含 UU 加速器写的段）逐字节保留；三通道 `enable → disable` 往返后整份 hosts **逐字节还原**（B64 相等），§29 四形状全 PASS |
| **hosts 备份** | 写前备份到 `%LOCALAPPDATA%\SteamUnified\hosts.bak.yyyyMMdd-HHmmss`（保留最近 5 个），**安装包里不再带运行期日志与备份** |
| **config.vdf** | 「解除限速」前备份 `config.vdf.bak.*`（同目录），回读失败自动还原；要手工还原用 `steam-download.ps1 -Action restore-config` |
| **进程** | `disable` 后 443/80 无监听、无 caddy/relay/cm 残留；state 目录保留（下次复用），不删 |
| **失败即回滚** | 社区失败 → `SP_ROLLBACK=1`（停 Caddy + 删本次证书 + 清本段）；CM 失败 → `CM_ROLLBACK=1`；下载失败 → `DL_ROLLBACK=1`（停中继 + 删计划 + 删 state + 清段）。**只回滚失败的那一条** |
| **不做的事** | 不装驱动、不建虚拟网卡、不改路由、不改系统代理、不接管 Steam 的 `ProxyMode` |

### 十一、常见故障

| 现象 | 原因 / 处理 |
| --- | --- |
| 开启时提示 443 被占 | 社区通道要独占 `0.0.0.0:443`（IIS、Skype、其它 HTTPS 服务先让出）。下载通道只绑回环 `127.0.0.10–25` 的 **443 与 80**，判据是**监听键数**：**期望键数 = 本段主机数 × 端口数**（默认 8 主机 × 443/80 = **16**；`-MaxHosts` 上限 16 → 最多 32）。若某个回环 IP 的某个端口被别的程序预占，会报「监听数不符：期望 16 个，实绑 15 个，缺 127.0.0.15:443」并自动回滚 |
| 浏览器仍报证书不受信任 | 看 `SP_CA` / `SP_CA_AFTER`：`CA=0` 说明根证书没进 `LocalMachine\Root`；杀软拦截证书导入时会在 `SP_ERR` 里写原因。手工确认：`Get-ChildItem Cert:\LocalMachine\Root \| Where Subject -like '*Caddy*'` |
| 下载通道 `partial`、`CH_DL_ERR=候选 CDN 全部不可达` | CDN 侧不可达，与代码无关；稍后重试或用 `-MapFile` 指定。其余通道不受影响 |
| 开了没生效 | Steam 必须**彻底退出**再启动（托盘右键退出），否则 hosts 与连接缓存都不刷新 |
| hosts 没写进去 | `*_HOSTS_ERR` 会点名是哪一段；UU 加速器改写 hosts 后重新点一次「一键直连」 |
| 一键开启直接失败并回滚 | **搬动或删改过 `resources` 里的脚本**（例如只留一部分文件、改了行尾）会导致 `hosts-util.ps1` 缺失或断言不可用，此时按设计**失败即回滚**（复核项 F14：原来的 fail-open 已修成失败即回滚），不再是「跳过校验照报成功」。用安装包重装或还原原文件即可 |
| 脚本保存后 PowerShell 报满屏 `ParserError`（实测一次 126 条） | **`.ps1` 必须带 UTF-8 BOM**，这不是风格偏好而是运行时硬要求：不带 BOM 时 PowerShell 5.1 按 GBK 解析中文注释，语法直接崩。t27 期间就出现过一次「编辑器原子保存成无 BOM」的中间态（`5AA1BD31…` / 63896B）。改完脚本先确认前 3 字节是 `EF BB BF`（`Format-Hex -Count 3 .\SteamOne.ps1`），再谈别的 |
| 校园网限速 | 中继只做「选更快的 CDN + 多连接叠加」，不改运营商策略；单连接提速无解 |
| 点了「一键直连」很久没反应 | 开启约 76 s、关闭约 27 s 属正常，前端 150 s 才放弃等待。超时提示只说前端不等了，后端可能仍在跑：先看四行状态，别再连点（会再弹一次 UAC） |
| 证书状态偶尔显示未安装 | 已知误报（复核项 S12）：探测证书存储本身失败时会被当成「未安装」（`SP_CA_AFTER=0`）。以 `certlm.msc` 里 `Caddy Local Authority` 是否存在为准 |

### 十二、交付快照（SHA256）

> 取样时刻 **2026-12-10 18:12（本地）**，**最终交付版（t44 收口）**。下表每个文件的 size 与 SHA256 都用下面「现取命令」重算过；脚本类另标注 UTF-8 BOM 要求。

| 文件 | 说明 | sha256（前 12…） | SIZE | BOM |
| --- | --- | --- | --- | --- |
| `desktop/resources/SteamOne.ps1` | 总控（单次 UAC + 四通道编排） | `A00A713C7905…` | 47057 | 是 |
| `desktop/resources/SteamProxy.ps1` | 社区/商店（Caddy 域前置 + 根证书守卫） | `8B1C652CB9F7…` | 66922 | 是 |
| `desktop/resources/cm-splitter.ps1` | CM 分片中继 | `19A3E51EDE29…` | 24733 | 是 |
| `desktop/resources/steam-download.ps1` | 下载通道（选优 + 回环映射） | `12EFCDA08876…` | 103964 | 是 |
| `desktop/resources/hosts-util.ps1` | 三段 hosts 兄弟段断言（被上面三个脚本共用） | `321C9A21749F…` | 5117 | 是 |
| `desktop/resources/split-proxy.ps1` | 双链路分流（P2P 标签页共用） | `7C40317D0CBB…` | 20834 | 是 |
| `desktop/resources/SteamDownloadRelay.cs` | 透传中继本体（TCP 转发 + 出口轮换） | `06A4C2B7CFA1…` | 31120 | 是 |
| `desktop/src/main.js` | 前端：总开关、四通道状态、error 分级、合并日志、动作后即时刷新 | `846B10FA4FAE…` | 52737 | 否（`.js` 无 BOM 要求） |
| `desktop/src/style.css` | 前端样式（含 F21「状态异常」态与 F24 进行中文案） | `529C5160ADB8…` | 15006 | 否 |
| `desktop/src-tauri/src/lib.rs` | Tauri 命令（`steam_*` / `read_log` / `open_path` / `ensure_scripts`） | `65543EAE8B60…` | 51283 | 否（Rust 源码，无 BOM） |
| `docs/spec-steam-unified.md` | 统一入口规格 **v1.1.2**（前后端唯一契约，含 §12.5 验收附录） | `ABD399FE78E7…` | 77388 | 否 |
| `docs/verify-steam-unified.md` | 验证记录（命令、输出、证据；§24–§29 = t34 第八轮 → t40 末轮） | `D112411E918E…` | 175786 | 否 |
| `docs/review-steam-unified.md` | 独立复核（K/S 问题清单与交付门禁） | `9668A096CEAA…` | 44885 | 否 |

**构建产物（不进 git，由 `pnpm build` + `pnpm tauri build` 打出；换机器重编哈希必变，只用于本机本次交付比对）**：

| 产物 | 说明 | sha256 | SIZE |
| --- | --- | --- | --- |
| `desktop/src-tauri/target/release/parallel-network-toolkit.exe` | release 主程序，前端已内嵌，**双击即用** | `EA031062C5E4D7C96B37CF69BC00EA5BB37AFD69CAA0987EBA2D42C5D06360C6` | 3429376 |
| `desktop/dist/assets/index-CD8GpMej.js` | 打进 exe 的前端 bundle | `45E3BD65918F68A2A51A5797FBE06D246D4647735F607A918ABB99B940AAB655` | 27812 |
| `desktop/dist/assets/index-DHJGtUUH.css` | 同上（样式） | `228576ABF5F5562ECC87E09B7A618A5C92B184073F27163CF119E2EF3DEA9813` | 11751 |
| `desktop/dist/index.html` | 同上（壳） | `2F7DFFB72F7AF8D94F563BAA29B3D193EBB53246EFA8F3ED4762792D5598AD61` | 20775 |

> 三处容易混的地方，一次说清：
> - **表里不再有留白**：`SteamProxy.ps1` 随 t29（F18）定稿，`8B1C652CB9F7…` / 66,922 B 就是本次交付版本；七个脚本/中继源文件全部带 BOM，逐个复算过（F13/F14/F17 修完后各长一段，比 t35 那版更大）。
> - **`main.js` 与 `dist/assets/index-*.js` 不是同一个文件**：源文件 52,737 B（`846B10FA…`），内嵌进 exe 的 bundle 27,812 B（`45E3BD65…`）。核源码看主表，核产物看构建产物表，别把一个数当另一个用。
> - **exe / dist 是构建产物**：重编即换哈希；`lib.rs` / `main.js` 这类源文件的哈希才是可复现的那一档（t26 把单测挪到 `%TEMP%` 后连跑 3 次 `cargo test --lib` 均 12 passed，运行期 `split-proxy.log` 跑前跑后同 hash）。

校验方式（PowerShell 5.1 可直接跑）：

```powershell
Get-FileHash .\desktop\resources\*.ps1, .\desktop\resources\SteamDownloadRelay.cs -Algorithm SHA256 |
  Select-Object Path, Hash
```

所有 `.ps1` 必须带 **UTF-8 BOM**：不带 BOM 时 PowerShell 5.1 会按 GBK 解析中文注释并抛 `ParserError`（安装包里的文件都是带 BOM 的，改完记得另存为 UTF-8 with BOM）。

**运行期路径与日志口径**（t21 之后的口径；`resources` 里只放脚本与配置，日志/备份/state 一律不落回仓库）：

- **脚本从哪跑**：安装包把 `desktop/resources/` 原样装到 `<安装目录>\resources\`；桌面端用绝对路径 `-File <安装目录>\resources\SteamOne.ps1` 起总控，`SteamOne.ps1` 再用 `$PSScriptRoot` 起 `SteamProxy.ps1` / `cm-splitter.ps1` / `steam-download.ps1`（以及编译后的中继）。**不要手工搬动或删改 `resources` 里的文件**——`hosts-util.ps1` 缺失或断言不可用时，开启会按设计失败即回滚（见上一节最后一行）。
- **默认运行期目录**：`%LOCALAPPDATA%\SteamUnified\`；`LOCALAPPDATA` 取不到时回退 `%TEMP%\SteamUnified`。四份带 `-StateDir`/`-LogDir` 的脚本各自内联同一段默认化逻辑，互不依赖。

| 产物 | 落点 | 写入方 / 说明 |
| --- | --- | --- |
| `steam-one.log` | `LogDir` | 总控自己的编排日志（含子进程失败摘要） |
| `steam-community.log` | `LogDir` | **新增**：社区通道 enable/disable 起止、回滚原因、status 快照；只追加，写失败静默，不影响通道动作 |
| `cm-splitter.log`、`cm-splitter.pid` | 日志 → `LogDir`，pid → `StateDir` | CM 分片中继（`-Action run` 起的 daemon 也写这里） |
| `steam-download.log` | `LogDir` | 下载通道；`state`、`steam-download.pid`、`steam-download.counters.json` 落 `StateDir` |
| `split-proxy.log` | `LogDir`（默认同 `%LOCALAPPDATA%\SteamUnified\`） | 分流器；`-LogDir` 可换，`-List` 模式不产日志 |
| `hosts.bak.yyyyMMdd-HHmmss` | `StateDir` | 社区段与 CM 段写前备份，保留最近 5 个（下载通道用临时 `-HostsFile` 时才在 hosts 同目录备份） |
| `ca-state.txt` | `%LOCALAPPDATA%\SteamUnified\ca-state.txt` | 脚本内固定该路径，用于「本次 enable 是否新导入证书」的判据（`SP_CA_WAS_PRESENT`） |
| `config.vdf.bak.*` | 与 `config.vdf` 同目录（Steam 安装目录） | 只在「解除限速」时写，回读失败自动还原 |

**覆盖参数**：`SteamOne.ps1` / `SteamProxy.ps1` / `cm-splitter.ps1` / `steam-download.ps1` 都接受 `-StateDir` 与 `-LogDir`（`steam-download.ps1` 的 `-LogDir` 只管日志，state 仍看 `-StateDir`）；`split-proxy.ps1` 只有 `-LogDir`。**只有显式传参才会向下透传**——不传时每个脚本各自取默认运行期目录，`SteamOne.ps1` 不会覆盖子脚本的默认值。想整体换盘就四个都传同一个目录。

**前端口径**（桌面端 `read_log` / `open_path` 与上表同源）：

| `kind` | 打开的文件 | 说明 |
| --- | --- | --- |
| `download` | `steam-download.log` | 文件不存在 → 空串（**不回落** `access.log`） |
| `steamone` | `steam-one.log` | 同上 |
| `cm` | `cm-splitter.log` | 同上 |
| `split` | `split-proxy.log` | 同上 |
| 其它（含空串） | `access.log` | 只有未知 kind 才回落 |

`tail<=0` 一律返回空串（不是「整份」）；`open_path` 的 `dir` 打开运行期目录本身，文件尚未生成时也退到该目录，不会去猜 `resources`。

> **F17（低-中）：t27 已修，t28 §21 实测 PASS**。原缺陷是 `Caddyfile` 第 15 行写了相对路径 `output file access.log`，而 `SteamProxy.ps1` 起 caddy 时把工作目录设成脚本所在的 `resources`（`:373` 与提权分支 `:696`），于是 `access.log` 落在**安装目录的 `resources\`**；安装目录只读时 Caddy 打不开日志文件，还可能连累通道启动。
>
> t27 的改法是：运行期生成绝对路径的 Caddy 配置（`Caddyfile.runtime`）+ 把 caddy 的工作目录挪出 `resources`。t28 §21 在 t27 终态字节（`03CEF9825834…` / 63899B）上实测：`resources` 文件数 17→17、`new_files=0`、FileSystemWatcher `events=0`；运行期目录里出现 `access.log` 与 `Caddyfile.runtime`，且 caddy 进程的 **PEB cwd 实测**在 `%LOCALAPPDATA%\SteamUnified\`。所以现在按上表「未知 kind → `access.log`」直接去运行期目录找即可。
>
> **F18（中，已修 / t29）：`disable` 不撤销根证书 —— 「可回滚」在 CA 维度曾经是假的**。
>
> **成因两条**：① `SteamProxy.ps1:975-985` 的 `Invoke-Disable` 只停 Caddy、撤 hosts、注销自启、删运行期配置，**没有调用 `:951` 的 `Invoke-CaDisableGuard`**（当时该守卫只挂在 GUI「卸载」流程），于是 `-Action disable` 永远不删证书；② 即使接上守卫也会误判：`SP_CA_WAS_PRESENT` 原本在 **disable 时点**查 store，证书还在就必然读成 `1`，守卫按「本来就有」保留。两条叠加＝「删不掉 + 报 `ok`」。
>
> **修法**：`enable` 在装证书**之前**把事实持久化到 `ca-state.txt`；`disable` **只读这条记录**——记录 `0` 才删、`1` 一律保留、记录缺失（`-1`）不删并置 `SP_CODE=partial` + `SP_HINT`；删除失败同样 `partial` + `SP_ERR` + exit 1。`-Action disable`、`-DisableQuiet`、GUI「关闭」/「卸载」、`SteamOne.ps1 -Action disable` 全部落到同一个守卫上，不再有旁路。
>
> **四场景实测**（t29 + t34 §24 独立复跑，全程临时 hosts、系统 hosts 恒 `DQo=`）：干净 `57 → 58 → 57`（`WAS=0 / REMOVED=1 / AFTER=0`、`SP_CODE=ok`）；预置 `ca-state=1` 则 `58` 不变（`1 / 0 / 1`、`ok`）；拒绝注册表写权限 → `partial` + `SP_ERR` + exit 1、证书保留、无 `.tmp`，解除后回 `57`；删掉 `ca-state.txt` → `WAS_PRESENT=-1` + `partial` + `SP_HINT`、不删，`SteamOne` 侧 `STEAM_CODE=partial` 且 `CH_COMMUNITY_DETAIL` 带上游原文。
>
> **方法论一条**：`NotBefore` 只反映 `root.crt` 的创建日，**不能**用来判断「证书是不是本来就存在」——预置夹具和本次安装的 `root.crt` 时间可以一样。判「预置」只能靠 `enable` 时点写下的记录。这条是 QA 在验证报告 §22 抓出来的，留在这里防止以后再犯。

**相关文档**：[统一入口规格 v1.1.2](docs/spec-steam-unified.md) · [验证记录](docs/verify-steam-unified.md) · [独立复核与门禁](docs/review-steam-unified.md)

## 工具四：UU 本机修复（Windows x64 · 实验性）

> **一句话**：只在本机修复「UU 登录域名被校园网按 TLS SNI 重置」这一种阻断，让 UU 客户端有机会重新完成登录。它不是给游戏加速，不提供 VPN / 代理，也不绕过校园网账号认证或计费。

### 为什么需要它

2026-12-28 在本机校园网出口复现：直连 `login.uu.163.com:443` 发送 TLS ClientHello 时被重置（RST / EOF）；连接到同一入口 IP 和端口，仅把 SNI 换成不被针对的名称则可完成握手。这支持「中间网络读取 TLS 握手中的明文 SNI，并对 UU 认证域名注入重置」的判断，而不是单纯 DNS 污染或 IP:端口完全不可达。探测脚本、抓包与逐项结果属于本地诊断资料，不打进安装包。

同一份诊断中，多个常见 GoodbyeDPI 参数组合没有稳定通过；本机最终采用固定组合 **GoodbyeDPI 0.2.3rc3，`-3 -e 48 --wrong-chksum --blacklist <清单>`**。这里的 `--blacklist` 是上游工具的参数名，语义是**只对清单列出的主机及其子域执行规避**，不是封禁名单。

### 工作方式与开关做了什么

- **平台**：仅 Windows 10/11 x64。macOS 和其他平台不会启用按钮，也无法调用该功能。
- **内置组件**：`uu-goodbyedpi.exe`、`WinDivert.dll`、`WinDivert64.sys`、`uu-uu163-blacklist.txt`，均随应用打包；对应许可证见 `desktop/resources/uu-LICENSE-*.txt`。
- **目标清单（9 个）**：`uu.163.com`、`login.uu.163.com`、`win.uu.163.com`、`service.uu.163.com`、`activity.uu.163.com`、`archive.uu.163.com`、`log.uu.163.com`、`ab-win.uu.163.com`、`tglg.uu.163.com`。仅这些主机及其子域的匹配流量会交给 GoodbyeDPI 的兼容逻辑；不会接管整机流量。
- **开启**：点击后请求 UAC；把内置组件释放到 `%ProgramData%\NetworkToolkit\UU\`；创建并启动按需（Manual）服务 `NetworkToolkitUU`，以固定参数启动引擎并加载其 WinDivert 驱动；随后核对服务在运行、引擎进程属于本工具、驱动已加载，才报告已开启。应用不会自动启动 UU，也不会读取、保存或代填账号密码。
- **关闭**：停止并删除 `NetworkToolkitUU`，结束本工具创建的 `goodbyedpi.exe`，并在没有其他 `goodbyedpi` 进程时停止、移除映像位于本工具运行目录的自有 WinDivert 驱动。不结束 UU、代理进程或其他 DPI 工具，不停止其他程序加载的 WinDivert。若检测到其他 `goodbyedpi` 进程共用驱动，本工具会保留驱动，界面会提示由其他程序占用，待其退出或系统重启后释放。
- **保留内容**：关闭只清理服务和驱动，引擎/驱动文件及清单仍作为约 0.24 MB 的运行时缓存留在 `%ProgramData%\NetworkToolkit\UU\`，便于下次开启；这是一项本机改动，不会随关闭自动删除。应用本体卸载时不会代为删除该可选运行时目录，可在确认没有启用修复后手动清理。
- **不改动**：不设置系统代理，不改 DNS、hosts、默认路由、TUN 网卡，不改 UU 安装目录，不安装根证书，不改 UU 的节点、带宽、账号、会员或游戏加速状态。

### 使用顺序

1. **完全退出 UU**（包括托盘退出，不只是关窗口）。
2. 在工具箱切到「UU 修复」，点「开启本机修复」，在 Windows UAC 中选择「是」，等待界面显示服务、引擎和驱动均已就绪。
3. 重新打开 UU，**手动登录并确认实际页面确实已进入已认证状态**。若 UU 已有缓存登录态，可能无需重新输入凭据，这不能单独证明账号认证请求已成功。
4. 需要恢复原始网络设置时，先退出 UU，再点「关闭本机修复」，等待界面显示 `NetworkToolkitUU` 未加载且 `WinDivert` 未运行。每次切换前先退出 UU，避免在加速或对局期间变更连接。

### 明确限制与失效条件

| 限制 | 说明 |
|---|---|
| 只针对已测的一种阻断 | 只帮助“按 SNI 识别并重置 UU 登录 TLS 连接”的情形。若校园网改用 IP/端口封禁、DNS 污染、UDP/QUIC 优先、DoH 路径变化、基于 ECH 的不可见 SNI、账号风控或认证协议升级，可能无效，需要重新抓包诊断，不能靠多开几次解决。 |
| 只保证在这台机器和已复现的校园网环境测试过 | 其他学校、运营商、系统版本、UU 版本、代理/VPN/防火墙组合未作兼容性承诺；固定参数失败时本工具不会自动切换激进模式。 |
| 只覆盖 9 个域名及其子域 | UU 更新后可能改用清单外的新认证域名或新协议，届时登录仍可能失败。清单变更必须依据新的诊断证据，不能把所有 `163.com` 或整机 HTTPS 都纳入规避。 |
| 驱动与提权成本 | 开启/关闭都需要管理员权限和 UAC；会释放并启动本机后台服务，装载内核过滤驱动，可能触发 EDR/杀毒软件询问或拦截；与 VPN、其他 DPI 工具或流量过滤软件同用时可能冲突。即使服务参数是定向的，内核驱动本身就属于系统级组件。 |
| 清理边界 | 只按运行时路径和服务名管理本工具自有组件。若服务名被其他程序占用、驱动文件被锁定、WFP/安全软件拦截，或第三方共用本工具释放的驱动，清理可能失败或延后到重启；界面会报告异常，不会伪报已完全关闭。 |
| 不代替人工登录验收 | 开关显示“就绪”只表示本机服务和引擎已启动，不表示 UU 服务器接受账号。必须是退出 UU → 切换 → 重开并手动登录；本工具不猜测凭据、不解验证码、不绕过账号验证、受信任设备校验或校内认证/计费。 |
| 合规与安全软件 | 使用前确认所在校园网允许的终端配置；该功能只解除自己电脑上的客户端登录兼容性问题，不用于访问未授权系统或规避网络管理。 |

### v1.4.0 实际验收范围

- 前端纯函数与接线回归：36 项通过；PowerShell 5.1 编码/语法检查 14 个脚本通过；更新器回归 79 项通过。
- 开发版桌面实机（当前 Windows 主机）：真实点击开启后 `NetworkToolkitUU=Running`、自有 `goodbyedpi.exe` 存在、自有 `WinDivert` 加载且状态为 `ready`；真实点击关闭后服务不存在、进程退出、自有 `WinDivert` 已卸载移除，状态回到 `off`。重复“关闭 → 再开启 → 再关闭”通过。
- 诊断阶段验证过定向参数可使被重置的 `login.uu.163.com` TLS 探测不再被重置，并观察到 UU 在校验状态下可进入已登录界面。**本版本未在用户退出账号后执行一次全新的口令/短信登录，也没有证明所有账号或后续每次会话都能登录**；因此它仍是“本机兼容开关”，不是登录成功率保证。

## 目录结构

```
.
├── split-proxy.ps1 / .py      双链路分流代理（原独立工具）
├── multi-fetch.ps1 / .sh      多线程分段下载
├── dl.ps1                     一键下载
├── app-split.ps1 / .bat       进程级分流
├── desktop/                   桌面端（单入口）
│   ├── resources/             PowerShell 实体 —— 统一入口的所有动作都在这里
│   │   ├── SteamOne.ps1           总控：单次 UAC + 四通道编排（enable/disable/status/test）
│   │   ├── steam-download.ps1     下载通道：CDN 选优 + 回环映射 + 限速开关
│   │   ├── SteamDownloadRelay.cs  透传中继：TCP 端到端转发 + 出口按连接轮换
│   │   ├── SteamProxy.ps1         社区/商店：Caddy 域前置 + 根证书
│   │   ├── Caddyfile              反代规则（443 站点）
│   │   ├── cm-splitter.ps1        CM 分片中继 + hosts CM 段
│   │   ├── CmSplitter.cs          分片转发器本体（20 B × 3 ms）
│   │   ├── hosts-util.ps1         三段 hosts 的兄弟段断言（三个脚本共用）
│   │   ├── split-proxy.ps1 / .py  双链路分流（P2P 标签页用）
│   │   ├── p2p-ctl.ps1 / p2p-worker.js  P2P 中继控制与 worker
│   │   ├── uu-ctl.ps1             UU 本机修复开关：状态查询、UAC、服务/驱动创建与清理
│   │   ├── uu-goodbyedpi.exe / uu-WinDivert*.dll|sys / uu-uu163-blacklist.txt  内置兼容引擎与 9 域名清单
│   │   ├── uu-LICENSE-*.txt       GoodbyeDPI / WinDivert / uthash / getline 许可证文本
│   │   └── multi-fetch.ps1        多线程分段下载
│   ├── src/                   前端：Steam 标签页、四通道状态、合并日志；uu.js 为 UU 状态投影
│   ├── scripts/test-uu-ui.mjs UU 开关前端纯函数回归
│   └── src-tauri/             Rust 壳：steam_* / uu_status / uu_enable / uu_disable / read_log / open_path
├── docs/
│   ├── spec-steam-unified.md   统一入口规格（v1.1.2，前后端契约）
│   ├── verify-steam-unified.md 验证记录（命令、输出、证据）
│   └── review-steam-unified.md 独立复核（问题清单 K/S 与交付门禁）
├── gui/                       旧工具箱启动器（保留，不是单入口主路径）
├── steam-community/           旧社区反代目录（脚本已迁入 desktop/resources）
├── mac/                       macOS 实现（仅社区反代，无 CM / 下载通道）
└── installer/                 打包与安装
```

`caddy.exe`（约 51 MB）不进仓库，安装时按需下载或从本地复制。

**运行期文件不在仓库里**：日志、hosts 备份、下载通道 state 统一落在 `%LOCALAPPDATA%\SteamUnified\`，安装包也不再携带这些文件（`desktop/resources` 里只应有脚本与配置）。社区通道的 Caddy `access.log` 自 t27（F17）起也落在这里——Caddy 以运行期目录为工作目录、用绝对路径的 `Caddyfile.runtime` 输出日志（t28 §21 实测 PEB cwd 与文件落点，成因见 §十二）。

---

## 排错

| 现象 | 位置 / 处理 |
| --- | --- |
| 一键开启失败并回滚 | `%LOCALAPPDATA%\SteamUnified\steam-one.log`，先看 `STEAM_ERR` 与 `SP_ROLLBACK`/`CM_ROLLBACK`/`DL_ROLLBACK` |
| 社区、商店打不开 | `steam-one.log`（同目录）+ `access.log`（Caddy 请求日志；**t27 起在运行期目录**，见 §十二 F17）；再确认 `LocalMachine\Root` 里有 `Caddy Local Authority` |
| 好友/聊天掉线 | 同目录 `cm-splitter.log`；先看 `CH_CM_LISTENERS` 是否为 528、`CH_CM_DC` 是否为 24 |
| 下载慢、通道显示 partial | 同目录 `steam-download.log`；看 `DL_TARGETS`、`DL_ERR`、`DL_IFACES`，CDN 不可达时属网络侧 |
| hosts 某一段异常 | 同目录 `hosts.bak.yyyyMMdd-HHmmss`（保留最近 5 个）；`*_HOSTS_ERR` 会点名是哪一段 |
| 证书状态可疑 | `certlm.msc` → 受信任的根证书，看 `Caddy Local Authority` 是否在；`SP_CA_AFTER` 偶发误报以它为准 |
| 分流器启不来 | `%LOCALAPPDATA%\SteamUnified\split-proxy.log`（`LOCALAPPDATA` 取不到时回退 `%TEMP%\SteamUnified\split-proxy.log`），或 GUI 里点「打开分流日志」 |
| release exe 打开是空白窗 | 你双击的多半是 `target\debug\` 的 dev 构建：它的前端靠 vite dev-server，没跑 `pnpm dev` 就是白窗。改开 `target\release\parallel-network-toolkit.exe`（前端已内嵌）。若 release 也白，先看杀软是否拦了 `resources` 的释放 |
| 只找到一条链路 | 确认手机 USB 共享已连接且分配了 IPv4 默认网关 |
| 端口被占用 | 分流器换 `-Port`；Steam 侧检查 443 |
| Steam 页面白屏 | 旧路径 `steam-community\access.log` 已停用；先看 `steam-one.log` 与 Caddy 的 `access.log`（**t27 起在运行期目录**，见 §十二 F17） |

---

## 许可

MIT

---

## 最终交付摘要（§十二 收口）

**一句话**：Steam 页从三个标签页收成一个开关 —— **「一键直连 Steam」**打开后，社区/商店（Caddy 域前置 + 本机根证书）、在线 CM（分片中继）、下载通道（真实 CDN 选优 + `hosts` → `127.0.0.10+N` + 端到端 TCP 透传，不终结 TLS、不装额外证书，出站按连接轮换网卡）同时生效；一次 UAC，一条关闭命令全撤。**能力边界**：本机单链路 24.9 MB/s（≈199 Mbps）吃满 200 M 线路；「双链路 ≈2× 叠加」需要两张物理网卡，**未实测**。

### 绑定字节（本机交付版）

| 对象 | 尺寸 | sha256 |
| --- | --- | --- |
| `target/release/parallel-network-toolkit.exe` | 3,429,376 B | `EA031062C5E4D7C96B37CF69BC00EA5BB37AFD69CAA0987EBA2D42C5D06360C6` |
| `target/release/resources\`（整体分发，18 条目） | 53,535,947 B | 逐文件见 §十二 主表 |
| `steam-download.ps1` | 103,964 B | `12EFCDA08876…` |
| `SteamProxy.ps1` | 66,922 B | `8B1C652CB9F7…` |
| `cm-splitter.ps1` | 24,733 B | `19A3E51EDE29…` |
| `hosts-util.ps1` | 5,117 B | `321C9A21749F…` |
| `SteamOne.ps1` | 47,057 B | `A00A713C7905…` |
| `split-proxy.ps1` / `SteamDownloadRelay.cs` | 20,834 / 31,120 B | `7C40317D0CBB…` / `06A4C2B7CFA1…` |
| `main.js` / `style.css` / `lib.rs` | 52,737 / 15,006 / 51,283 B | `846B10FA4FAE…` / `529C5160ADB8…` / `65543EAE8B60…` |
| `dist/assets/index-CD8GpMej.js` / `index-DHJGtUUH.css` / `index.html` | 27,812 / 11,751 / 20,775 B | `45E3BD65…` / `228576AB…` / `2F7DFFB7…` |

### 验收项 → 报告章节

| 验收面 | 结论 | 证据位置（`docs/verify-steam-unified.md`） |
| --- | --- | --- |
| 门禁 G-1..G-5（单入口 / 三通道 / 下载通道 / 高网速能力与边界 / 可回滚） | PASS | §24 门禁快照 |
| UAC 拒升 / 单次提权 / `partial` + `STEAM_ERR` 呈现 | PASS | §25 |
| 强杀父进程的 5 种情形（服务态 / 卡死 / 双启 / UAC 未批 / 中途 kill） | PASS | §26 |
| 中文路径与自定义 hosts / 路径（真跑） | PASS | §27 |
| 真实场景：Steam 开着、登录态、UAC 拒绝、重复 enable | PASS | §28（含 disable 740 ms 口径） |
| hosts 四形状 + 逐字节还原（F30） | PASS | §29（聚合 2 B → 1476 B → 2 B） |
| 动作返回后主卡落终态（F24②） | PASS | §28 / §29 |
| 发布形态：exe + `resources\` 整体分发 | PASS（首次启动刷新 app_data 脚本） | §29.1 |

### 部署形态

1. 构建：`pnpm build` + `pnpm tauri build --no-bundle`（**不要**只用裸 exe）。
2. 分发：`parallel-network-toolkit.exe` **加同目录 `resources\` 整个目录**（18 个条目，含 `caddy.exe`）。缺了 `resources` 就等于回到「用 app_data 旧脚本」的状态 —— `ensure_scripts`（`lib.rs:206-292`）只从 `resource_dir()` 取脚本。
3. 首启：12 s 内把 app_data 里的脚本按内容比对刷成新字节（实测），无需手工清缓存。
4. 回滚：`SteamOne.ps1 -Action disable`（或 UI 关闭开关）→ 三段 hosts 块删除并**逐字节还原**、Caddy/中继进程停止、`config.vdf` 若有备份则还原。

### 已知限制（照实写，不弱化）

- **F54 已知限制（CM 不自动重建）**：`heal` 会把「段缺失、但我们仍拥有」的**社区**（`SteamProxyAutostart` 在）与**下载**（`hosts-meta-download.json` 在）通道自动重建回来；**CM 通道不自动重建** —— 它一次要开 528 个监听（`127.0.0.2-25` × `27015-27036`），看门狗自动拉起代价过大且易与旧进程抢端口，需要用户在界面上手动再 Enable 一次。

- **F31（low）**：`Remove-HostsBlockText -ReclaimSeparator` 依 `state` 的 `hostsSepAdded` 记账回收换行；若 `state` 与实际 hosts 不一致（例如手工改过），会**静默少一字节**。我方写入路径不产生该形状。
- **F34（low）**：主卡在动作返回瞬间落终态属**乐观翻面**；若随后通道失败（如 CA 权限不足导致 `partial`/exit 1），主卡会短暂显示终态，再由 `correctSteamFromStatus` 校正。
- **关闭非原子**：三通道串行，任一通道 `disable` 失败会回滚已完成的通道，并以 `code=partial|error` + `STEAM_ERR` 呈现原因。
- **双链路叠加未实测**：需两张物理网卡；单链路已接近线路上限（24.9 MB/s），叠加收益取决于运营商与对端。
