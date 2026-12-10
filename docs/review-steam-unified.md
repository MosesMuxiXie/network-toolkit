# Steam 统一入口 · 独立复核报告（t6）

| 项 | 内容 |
| --- | --- |
| 复核对象 | `docs/spec-steam-unified.md` v1.0（923 行，冻结版）+ t8 实现（`SteamOne.ps1` 988 行 / `steam-download.ps1` 1833 行 / `SteamDownloadRelay.cs` 895 行 / `SteamProxy.ps1` 1160 行 / `cm-splitter.ps1` 502 行 / `lib.rs` 1323 行 / `index.html` 354 行 / `main.js` 947 行） |
| 取证来源 | 本人读字节的源码（行号见正文）+ t8 第二轮报告 `docs/verify-steam-unified.md` 的实测证据（A1–A8/B1–B7/C1–C8/D1–D6/L1–L5/R1–R4） |
| 复核角色 | architect（t6），未修改任何实现文件 |
| 结论 | **needs_revision**（3 条契约偏差 K1–K3 需在文档交付前闭环；F6/F7/F8 三条低危项按队长指示不计入本次判定，见 §6） |

---

## 0. 一句话结论

统一入口这件事**在功能与安全主干上是成立的**：单开关、四通道、hosts 三段互不覆盖、单次 UAC、下载中继只做端到端 TCP 透传（不终结 TLS）、未就绪不写死回环、失败不互相阻塞——这些都有代码与离线实测双重支撑。

但**契约层还有 3 处「文档与实现不一致」**（不是崩溃级缺陷，而是「t7 照着写 README 会写错、后续维护者会照着实现反推契约」的风险），另有 8 条工程建议（S1–S8）。按 §10 的门禁，**t7（README/CHANGELOG）应等 K1–K3 与 t10 修完之后再开工**。

---

## 1. 复核方法与边界

- **读字节**：`desktop/resources/*.ps1`、`SteamDownloadRelay.cs`、`desktop/src-tauri/src/lib.rs`、`desktop/index.html`、`desktop/src/main.js`、`docs/spec-steam-unified.md`、`README.md`。所有行号均为当前工作区实际字节。
- **引用**：hosts 字节恒等、三块共存、端口并存、UAC 静态走查等行为证据来自 t8 第二轮报告的实测表（我未重复执行有副作用的步骤，理由：真机 hosts/证书改动属于用户环境，复查一次不增加信息量）。
- **未验证**（本人未取证，报告中一律标「未验证」，不得被后续文档写成已验证）：真实 CDN 选优排名、真实 Steam 下载经中继的吞吐、交互式 UAC 点「是」、UAC 取消的真机路径、双网卡叠加（本机单 WiFi）、Caddy 根证书被浏览器信任后的 HTTPS 页面、长连接/大文件稳定性、`-Unthrottle` 对真实 `config.vdf` 的写入。
- **不修改实现**，只输出本报告。

---

## 2. 需求对照：不变量 I-1…I-12（spec §11，L904–L915）

| 编号 | 结论 | 证据 / 说明 |
| --- | --- | --- |
| I-1 不终结 TLS | **满足** | 数据面是裸 socket 字节搬运：`SteamDownloadRelay.cs:588`（`PickEgress`）、`:687`（`Handle` 取出口）、`:610`（`Bind` 源地址）、`:625`（`IP_UNICAST_IF`=31）；`SslStream` 只出现在 `:218/:223`（握手探测）与 `:266/:277`（Range 测速）两条**测量**路径，`:393 TrustAll` 同属测量；中继路径无证书、无 SNI 读取、无载荷解析。 |
| I-2 只绑 127.0.0.10+ | **满足** | 映射 IP 由 `steam-download.ps1:1198` 生成 `127.0.0.$($BaseIndex+$i)`；中继监听地址随 `MapFile`/状态文件下发，实测 `127.0.0.10:443 pid=43536` 与 Caddy `:::443` 并存（t8 §11 F3）。`SteamProxy.ps1:153-184` 明确把环回绑定排除在「443 冲突」之外。 |
| I-3 hosts 只动自己的段、块外逐字节保留 | **部分满足** | `steam-download.ps1:467-489` 有完整断言（自己的块 + 块外 + 另两段）；`cm-splitter.ps1:234-242` 只校验自己的块；`SteamProxy.ps1:587-593` 只校验「回读里能看到 BeginMark」。→ **K2** |
| I-4 每次 enable/disable 最多一次 UAC | **满足** | `SteamOne.ps1:667-672`（`Test-ElevationNeeded`：非管理员 && 非 `-NoElevate` && 非 `-DryRun` && 非 `-AsChild` && 系统 hosts）、`:674-711`（唯一一次 `Start-Process -Verb RunAs`）、`:725-732`（子进程一律带 `-NoElevate`）、`:725-731` 仅对 `SteamProxy.ps1` 追加 `-NoGui`；三个子脚本各自的提权闸门也复核过：`steam-download.ps1:1271-1281`、`cm-splitter.ps1:313-352`（`Set-HostsState -AllowElevate`，幂等不重复弹窗）、`SteamProxy.ps1:48`（`-EnableQuiet/-DisableQuiet` 置 `$needsAdmin`）+ `:53-55`（`$mayElevate` 统一闸门）。 |
| I-5 不装驱动/路由/全局 DNS/系统代理 | **满足** | 三脚本只写 hosts + 起进程；`lib.rs:268-306`（`run_in`）反而**清掉**继承来的 `HTTP(S)_PROXY/ALL_PROXY` 并置 `NO_PROXY=*`，不污染子进程环境。 |
| I-6 下载通道 IPv4-only、不加 `::1` | **满足** | `steam-download.ps1:1198` 只产出 `127.0.0.x`；IPv6 候选只做统计（`DL_IPV6_SKIPPED`，见 S1）。 |
| I-7 未就绪绝不写 hosts | **满足** | `steam-download.ps1:1614-1652`：只把「实际在听」的 `LocalAddress` 交出的行写进 hosts，否则先删过期块再判错；`:1574-1578` 目标全不可达时**不写**并给出 `HINT`；`SteamProxy.ps1:512-517`（Caddy 未听 443 直接跳过并 `return $false`）。 |
| I-8 失败不互相阻塞、status 恒报部分可用 | **满足（有瑕疵，见 F6）** | `SteamOne.ps1:781-841` 每通道独立 `try/catch` + `Set-ChildFailure`/`Add-ChildFailure`（`:766-780`），继续下一个通道；`lib.rs:755-781` 的 `steam_status` 永不 `Err`，空输出也降级为四通道不可用。 |
| I-9 中继不用系统 DNS | **满足（静态）** | 中继目标只来自状态文件，按 `map` 查表：`steam-download.ps1` 生成 `MapFile`→ 中继 `DialTarget` 用 `127.0.0.x` 反查真实 IP；中继自身不含解析逻辑（`SteamDownloadRelay.cs` 只有 `IPAddress.Parse`）。 |
| I-10 不承诺单条 TCP 叠加 | **满足（文案有一处旧口径，见 S4）** | `SteamOne.ps1:626-663` 的 bond 详情写「N 条链路，单连接不能叠加」；`main.js:336` 单链路时补「单条 TCP 不能叠加」；`index.html:153-158`（带宽叠加行）+ `:194`（高级区提示）口径一致。**但** `lib.rs:107` 的兜底文案仍是 `未启用（分流由独立通道管理）`。 |
| I-11 `KEY=VALUE` 字段名与 §4 完全一致 | **不满足** | 实现自创 5 个字段：`STEAM_REQ`/`STEAM_READY`/`STEAM_REQ_NAMES`（`SteamOne.ps1:560-562`）、`DL_CONFIG_PATH`/`DL_IPV6_SKIPPED`（`steam-download.ps1`，见 S1）。→ **S1** |
| I-12 旧字段/旧命令保留 | **满足** | `lib.rs:968-1006`（`cm_status/cm_enable/cm_disable/cm_test`）、`:1077`（`download_test` → `multi-fetch.ps1`）；`SteamProxy.ps1:6,1027-1032`（`-Test/-EnableQuiet/-DisableQuiet` 别名保留）；`lib.rs:55-80` 的 `SteamStatus` 旧字段 `caddy/hosts/ca/port443/enabled` 全在。 |

---

## 3. 命令契约逐字对照（spec §4）

### 3.1 `SteamOne.ps1 -Action status|enable|disable|test`

- **字段集**：`SteamOne.ps1:536-625`（`Emit-Summary`）与 spec §4.2.1（L196–L231）**逐行一致**，顺序也一致；`STEAM_CODE` 判定与 L233 一致（`Emit-Summary:545-555`）。
- **§4.2.1 清单核对结果**：`STEAM_ACTION/CODE/ENABLED/PARTIAL/ADMIN/ELEVATED/DRYRUN/HOSTS_PATH/HOSTS_{COMMUNITY,CM,DOWNLOAD}/HOSTS_ERR` ✔；`CH_COMMUNITY_*`（`:575-577`）、`CH_CM_*`（含 PID/LISTENERS/DC，`:579-584`）、`CH_DL_*`（含 PID/LISTENERS/MAPPED，`:586-591`）、`CH_BOND_*`（含 `CH_BOND_LINK_NAMES` csv，`:593-597`）、`STEAM_ERR`（`:606`）、`STEAM_HINT`（`:613`）✔。
- **§4.2.4 test 追加字段**：`:957-967` 的 `TEST_COMMUNITY_{OK,HTTP,MS}`、`TEST_CM_{OK,HIT,TOTAL}`、`TEST_DL_{OK,DIRECT_MBPS,RELAY_MBPS}`、`TEST_OK`、`TEST_TOTAL=3` 全在 ✔；`test` 不改状态（`Invoke-OneTest:910-978` 只读）✔。
- **§4.2.2 顺序**：社区 → CM → 下载（`:815/:820/:825`），汇总重采（`:739-749`）✔。
- **§4.2.3 逆序**：下载 → CM → 社区（`:861/:866/:871`）✔；hosts 未清干净 → `STEAM_ERR` 列出具体段（`:887-889`）✔。
- **偏差**：自创 3 字段（S1）。

### 3.2 `steam-download.ps1`

- spec §4.3 的 37 个 `DL_*` 字段，除 `DL_HOST_<n>_*` 动态族外**全部实现**；实现多出 `DL_CONFIG_PATH`、`DL_IPV6_SKIPPED` 两个（S1）。
- `select` 追加 `DL_HOST_<n>_{IP,MAP,RTT,MBPS,SCORE,STATE,CANDS}`：`steam-download.ps1:1512-1523` ✔（`n` 从 1 起、上限 `MaxHosts`）。
- `disable` 幂等 + 残留必报错：`:1700-1712` ✔。
- `restore-config`：`:1816+` 存在，且 `:1866` 有 SHA256 一致性校验 ✔。
- `-DryRun/-HostsFile/-StateDir/-MapFile/-ListenPort/-NoHosts/-Hosts/-NoProbe/-ProbeBytes/-ProbeRounds/-MaxHosts/-BaseIndex/-IdleSec/-MaxConns/-Unthrottle/-AsChild/-ResultFile/-NoGui` 参数全在（AST 实参表已核）✔。

### 3.3 Rust 命令

- 名单与 spec §4.6 一致：`steam_status:755`、`steam_enable:869`、`steam_disable:882`、`steam_test:894`、`steam_select_cdn:907`、`steam_unthrottle:929` ✔。
- `SteamStatus` 反序列化字段四通道齐备：`lib.rs:55-80`，其中 `port443` 带 `#[serde(rename)]` ✔；`run_in:268-306` 用 `CREATE_NO_WINDOW` ✔。
- `ensure_scripts` 已把三个新文件写进拷贝清单：`lib.rs:170-172` ✔。
- **`read_log` 不满足 spec §4.7**：`lib.rs:1009-1024` 只有 `split`/`cm`/`_ =>` 三分支，`download` 与 `steamone` 会**静默退化成 access.log**。→ **K1**
- `open_path`：`lib.rs:1036-1074` 已覆盖 `download`/`steamone`，且 `target.exists()?target:dir` 兜底 ✔。

### 3.4 UI（spec §3）

- 单开关 + 关闭 + 自检：`index.html:121-130` ✔；四通道状态行 `:134-159` ✔；高级项 `<details id="steam-advanced">` 默认折叠 `:162-209` ✔；合并日志图例 `[社区][CM][下载][带宽][总控]` `:212-227` ✔；旧 CM/社区双卡入口全部消失 ✔。
- 状态语义：`main.js:331-364`（`enabled` 用 `st.enabled`，`partial` 用 `st.partial` 回退到 `ready>0`）与 spec §3.2 一致 ✔；KV 分流 `:384-428`（`tagForKey`/`levelForKey` 覆盖 `STEAM_HOSTS_*`、`CH_*`、`DL_*`）✔；`DL_HOST_n_*` 渲染成一行一机 `:431-457` ✔。
- **缺陷**：`invoke("steam_enable")` 全链路无超时（S2）。

---

## 4. 下载通道方案对照（spec §5）

| 阶段 | 结论 | 证据 |
| --- | --- | --- |
| 5.1 发现真实 CDN 主机名 | 满足（静态） | `steam-download.ps1:832-918`（`Get-CdnHostDiscovery`，`-Hosts` > `-ContentLog`/`logs\content_log.txt` > 兜底列表，`Test-CdnHostName:821-831` 做后缀白名单） |
| 5.2 解析候选 IP | 满足 | `:920-966`（`Resolve-DohHosts` + `New-TargetEntry`） |
| 5.3 并行 Range 测速选优 | 满足（静态）；真值未验证 | `SdProbe.Batch`（`SteamDownloadRelay.cs:65-76`）由脚本按 `ProbeBytes×ProbeRounds` 驱动；`-NoProbe` 可跳过 |
| 5.4 hosts 映射 127.0.0.10+N | 满足 | `:1187-1205`（按 score 降序分配，失败条目排在后面且不占号） |
| 5.5 回环 TCP 透传中继 | 满足 | 见 I-1/I-2 证据；`Handle` 先连上游再碰客户端（`SteamDownloadRelay.cs:687` 段），单连接上限 `:670`，`_maxConns` 夹在 1..1024（`:474`），64 KB 缓冲×2 ⇒ 1024 连接最坏约 128 MB（S7 提示） |
| 5.5.1 按连接轮换网卡 | 满足（代码路径）；双网卡未验证 | `PickEgress:588` 轮询；`DialTarget:610` 优先 `Bind(源地址)`，失败退 `IP_UNICAST_IF(31)`（`:625`），再退默认路由；计数器 `egress_hits` 落盘 `WriteCounters:789` |
| 5.6 同时听 80/443 | 满足 | 实测 `DL_PORTS=443,80` 两路都可透传（t8 §B4） |
| 5.7 config.vdf 解除限速 | 满足且**带回滚** | `:1215-1263`：Steam 在跑就跳过、写前备份、写完回读 `DownloadThrottleKbps="0"` 且长度差 ≤64，失败**自动还原备份**；`:1816+` 另给 `restore-config` |
| 5.9 叠加边界口径 | 满足（除 S4） | 见 I-10 |

---

## 5. 安全与完全回滚专项（spec §6）

### 5.1 已成立的防线

1. **TLS 不被终结**：中继路径无 `SslStream`（I-1 证据），Steam 自带 CA 校验不受影响。
2. **不遮蔽 Caddy 的 443**：`SteamProxy.ps1:153-184` 定义「外来 443 监听」时排除环回与自身进程，`:305-311` 只对真正的外来占用报冲突；反向地，`STEAM_HOSTS` 的社区段只指向 `127.0.0.1`，下载段只指向 `127.0.0.10+`，两套 IP 不重叠。
3. **提权只在最外层发生一次**：`SteamOne.ps1:667-711` + 三子脚本闸门（I-4 证据）；`-AsChild` 时永不二次提权。
4. **hosts 写坏的兜底**：编码按 BOM 判定并原样写回（`SteamOne.ps1:256-281`、`steam-download.ps1:188-216`、`SteamProxy.ps1:470-505`）、只读位清后恢复（H7）、重试 8×500ms（H8）、写后 `ipconfig /flushdns`（H9）、写前备份保留 5 份（H2，`steam-download.ps1:391-404`）。
5. **通道级自回滚**：`SteamProxy.ps1:726-740`（Caddy 起不来/hosts 写不进/证书装不上 → 停 Caddy + 删本次新装的证书 + 删自己的 hosts 段，且**不删开启前就存在的证书** `:731-735`）。
6. **`config.vdf` 有备份 + 回读 + 自动还原**（§5.7）。

### 5.2 K3：根证书口径与 spec 冲突（需决策，不是崩溃）

- spec §6.4（L798）写死：「根证书：社区通道 `disable` **保留**根证书（既有行为）；`uninstall` 才删」。
- 实现相反：`SteamProxy.ps1:1006-1016`（`-Action disable` 分支）在 `Invoke-Disable` 之后**无条件**调用 `Disable-RootCA`。
  这是 t8/t9 为关闭 F2（残留信任锚）而做的强化，属于「实现比契约更安全」，但**契约文本没回填**，且 `Disable-RootCA` 在 disable 路径缺少「开启前已存在则保留」的判断（该判断只存在于 `:731-735` 的回滚分支）。
- 后果：若用户此前手工装过 Caddy 根证书，一键关闭会把他的证书一起删掉；且 t7 若照 spec 写 README，会写成「关闭后证书仍在」，与实际相反。
- 要求：二选一并同步文档——(a) 保留当前强化行为，则改 spec §6.4 + §12 变更记录，并给 `Disable-RootCA` 的 disable 调用加「`CaWasInstalled==0` 才删」的判断；(b) 回到 spec 口径，则删掉 `:1012`，`uninstall` 负责清理。

### 5.3 未验证的真机风险

- `-Unthrottle` 对真实 `config.vdf` 的写入（只做了 DryRun/离线逻辑核对）。
- UAC 点「是」后的真实一次提权链（t8 只做了静态走查 + 1223/740 分支核对）。
- 双网卡时 `Bind` 是否真的按连接落到不同出口（单网卡机器上只能证明「轮换代码被执行、退回默认路由」）。

---

## 6. F6 / F7 / F8 —— 按队长指示：**in repair（t10/t11），不计入本次判定**

| 编号 | 队长口径 | 我在代码里看到的现状 | t11 请据此验收 |
| --- | --- | --- | --- |
| F6 子进程失败原因未冒泡 | 修：子进程 ERR 透传 | **当前字节里 F6① 已经落地**：`SteamOne.ps1:102-108`（`Format-ChildProbeErr`：有 stderr 用 stderr，无 stderr 用「（退出码 N，无 stderr）」），调用点在三个通道的状态采集处 `:422`/`:446`/`:471`；另有 `:766-780` 的 `Set-ChildFailure`/`Add-ChildFailure` 在命令行级兜底（`子进程失败：<stderr 或 退出码N>`，仅当 `$info.Err` 为空时补） | 构造「子进程 exit≠0 但 stdout 仍产出合法 KV」的夹具（例如 `-HostsFile` 指向不可写路径 + 改名 caddy.exe），断言 `CH_x_ERR` 非空且**包含 stderr 首行或退出码**；再跑一遍 F1b 场景，确认 Err 不再为空 |
| F7 子集请求仍判 partial | 修：子集请求全绿判 ok | 代码已按请求子集判定：`SteamOne.ps1:521-534`（`Get-RequestedKinds`/`Test-KindReady`）、`:541-555`（`readyCount==reqCount → ok`、`enabled=1`） | 三组回归：`-NoCm`、`-NoDownload`、`-NoCommunity -NoCm`（仅下载），断言 `STEAM_ENABLED=1`、`STEAM_CODE=ok`、`STEAM_REQ` 与 `STEAM_REQ_NAMES` 相符；若仍复现，落点是 `:563` 的 `STEAM_PARTIAL`（见 S3） |
| F8 通道级回滚不全 | 修：停 Caddy/删根证书/清理自测残留 | `SteamProxy.ps1:726-740` 已覆盖「起不了 Caddy / hosts 写不进 / 证书装不上」三种中途失败；残留进程清理见 t9 §16（listener.ps1 pid 17856 已杀） | 断言失败后：`SP_CADDY=0`、443 无监听、本次新装证书已删且**开启前已存在的证书仍在**（与 K3 的决策一致）、自己的 hosts 段已删、兄弟段字节不变 |

---

## 7. 阻塞项（交付前必须闭环）

> 「阻塞」= 契约（spec v1.0 逐字条款）与实现不一致，或存在用户可见的错乱风险。不是崩溃级缺陷，但会让 t7 的文档写错、或让后续维护者按错误契约改代码。

### K1 `read_log` 缺 `download` / `steamone`（spec §4.7 逐字要求）

- 位置：`desktop/src-tauri/src/lib.rs:1009-1024`
- 现状：`match kind` 只有 `"split"`、`"cm"`、`_ => access.log`；`read_log(kind="download")` 会返回 Caddy 访问日志（无报错、静默错文件）。
- 契约：`docs/spec-steam-unified.md:509-531` 明确 `download → steam-download.log`、`steamone → steam-one.log`，并规定不存在时返回空串。
- 影响：当前 UI 只用 `open_path`（`main.js` 的 `data-open-log` 走 `open_path`），所以**今天没有用户可见症状**；但命令是对外暴露的 Tauri 接口，且 spec 是唯一契约。
- 要求：补两个分支（`"download" => "steam-download.log"`、`"steamone" => "steam-one.log"`），保留 `_ => access.log`；`cargo check` + `cargo test` 通过即可。
- 建议同一处加一条单元测试：`read_log` 的 kind→文件名映射表（避免再次漏）。

### K2 三个 hosts 写入者中，只有 1 个满足 H5 的「另两段字节不变」断言

- 契约：`docs/spec-steam-unified.md:758`（H5）——写完必须回读：自己的块逐行一致 **且** 另外两段与写前字节相同，任一不成立 → 该通道 `*_HOSTS_ERR` 并视为失败。
- 现状：
  - `steam-download.ps1:467-489` **完整**（块内逐行 + 块外 `-cne` + 兄弟段 `Get-SegmentText` 比较）——这是范本。
  - `cm-splitter.ps1:234-242`：只比较自己的块内容，未比较兄弟段/块外字节。
  - `SteamProxy.ps1:587-593`：只判断回读文本里「能看到 BeginMark」，连自己块的内容都没逐行比。
- 影响：并发/第三方（UU 加速器、安全软件）同时改 hosts 时，可能把别人的段吃掉而无人发现；t8 的 H11 修复（不 TrimEnd）只保证**正常路径**字节保真，不构成**检测**手段。
- 要求：把 `steam-download.ps1:467-489` 的断言抽成公共片段（或至少复制），在 `SteamProxy`/`cm-splitter` 写完 hosts 后同样比较「块外 + 兄弟段」，失败写 `SP_HOSTS_ERR`/`CM_HOSTS_ERR`。
- 验收：三个脚本各写一次、中间用脚本插入一行第三方注释，断言各自的比较能发现「块外被改动」并报错退出。

### K3 根证书口径与 spec §6.4 相反（且 disable 路径缺「不删既有证书」判断）

- 见 §5.2。要求：先定口径（保留强化 / 回到 spec），再同步 `spec §6.4 L798`、`§12 变更记录` 与 `SteamProxy.ps1:1006-1016`。

---

## 8. 建议项（可与 t10/t11 并行，或延后到下一轮）

- **S1 自创字段违反 I-11**：`SteamOne.ps1:560-562`（`STEAM_REQ`/`STEAM_READY`/`STEAM_REQ_NAMES`）、`steam-download.ps1`（`DL_CONFIG_PATH`、`DL_IPV6_SKIPPED`）。二者都是**有用信息**，建议**回填 spec**（§4.2.1 与 §4.3.1 各加一行，并在 §12 记一条 1.1 变更），而不是删掉——删了 F7 的可观测性会退化。
- **S2 全链路无超时看门狗（用户体验）**：`lib.rs:268-306` 用 `cmd.output()`（无超时）→ `main.js:460-526` 的 `await invoke(...)`（无超时）→ `SteamOne.ps1:674-711`/`steam-download.ps1:1326-1328` 的 `Start-Process -Wait`（无超时）。用户不点 UAC 时按钮会永久 busy（`setSteamBusy` 会同时禁用三个按钮）。建议：`run_in` 给 `steam_enable/disable` 类命令加 60–120 s 上限，超时返回「等待 UAC 超时」；前端加 `withTimeout(invoke(...))` 并在超时后 `setSteamBusy(false)`。
- **S3 `STEAM_PARTIAL` 在 disable 失败路径语义偏**：`SteamOne.ps1:563` 只要 `Code=='partial'` 就置 1，而 `disable` 的 partial 表示「hosts 没清干净、通道其实全关」，前端据此显示「部分可用 N/3 通道就绪」（`main.js:348-351`）会误导。建议：partial 只在 `Action ∈ {enable,status}` 时置 1，或前端对 `STEAM_ACTION=disable` 改文案「未完全关闭」。
- **S4 死代码与旧文案**：`SteamOne.ps1:479-494` 有一个**无参数**的同名 `Get-BondChannel`（后定义 `:626` 生效，前者该死），其 `Detail` 文案 `未启用（分流由独立通道管理）` 仍被 `lib.rs:107` 兜底复用，与 §5.9/I-10 的口径不一致。建议删死函数，并把 `lib.rs:93-116` 的兜底文案改成「未启用」。
- **S5 hosts 写入实现三份拷贝**：`SteamProxy.ps1:470-505`、`cm-splitter.ps1:164-250`、`steam-download.ps1:188-216/339-495` 各自实现「读字节判编码 → 拼接块 → 清只读 → 重试 8 次 → 回读 → flushdns」。K2 修完会出现第三份趋同代码，建议抽 `hosts-util.ps1`（dot-source），三脚本共用；这也是防止「一处修好、另两处回退」的结构性手段。
- **S6 t9 报告有一条证据字符串当前代码里不存在**：t9 §9 F1b 记 `CH_COMMUNITY_DETAIL=状态采集失败：Caddy=1 443=1 hosts=0`，但当前字节由 `SteamOne.ps1:422/446/471`（`Format-ChildProbeErr`）与 `:103-108` 生成，形态只会是 `状态采集失败：<stderr>` 或 `状态采集失败（退出码 N，无 stderr）`，不会带 `Caddy=1 443=1 hosts=0`。可能是早期修订版本的输出被粘进报告。结论（错误没有升级成「已开启」）仍成立，但**建议 t11 在最终报告里贴当前字节对应的原始输出**，否则报告本身不可复现。
- **S7 资源上限提示**：`_maxConns ≤1024` × 64 KB×2 缓冲 ⇒ 极端情况约 128 MB 堆外内存。单机可接受，建议写进 README 的「资源占用」小节（t7），不必改代码。
- **S8 提权命令行引号转义不严谨（低）**：`SteamOne.ps1:111-122`（`Join-ArgLine`）用 `'\"'` 转义双引号，而 PowerShell 5.1 在把 `-File` 参数交给脚本时并不把 `\"` 当转义（它按空白切分、`"` 视为引号定界）。只有「hosts/状态目录路径里含双引号」时才会出错，Windows 路径合法字符几乎用不到 `"`，因此风险极低；若要彻底干净，改成 `'""'`（PS 惯用转义）或改用 `@(...)` 数组直接传给 `-ArgumentList`。

---

## 9. 回归防线建议（针对 t8 暴露的两个真缺陷）

t8 期间出现过的两个真缺陷值得固化成断言，否则下一次重构会重犯：

- **G1 「子进程不许继承 stdout」**：一键 enable 曾因 Caddy 继承 stdout 而永久挂起（修法：`UseShellExecute`）。建议加两条断言——
  1. 静态：`SteamProxy.ps1` 起动 Caddy 的分支不得使用 `RedirectStandardOutput`（或用 AST 检查 `Start-Process` 参数里没有 `-RedirectStandardOutput`）；
  2. 动态：`SteamOne.ps1 -Action enable -NoElevate` 的墙钟时间上限（例如 90 s），超时即失败。
- **G2 「hosts 字节保真」**：曾因 `TrimEnd` 吃掉末尾空行。建议 t11 固化一条端到端断言——同一份 hosts 依次 `community → cm → download → 逆序 disable`，前后整文件 SHA256 **必须相等**，并额外断言「中间插入的第三方注释行在每一步后都逐字节还在」。`steam-download.ps1:467-489` 的快照比较可直接复用。
- **G3 「结论表不得缩水」**：`docs/verify-steam-unified.md` 的「未验证项」清单必须逐轮保留（真实 CDN、真机 UAC、双网卡、长连接…），避免下一轮把「静态全绿」当成「功能已验证」。
- **G4 「只读真机副作用」**：L1–L5 这类真机 hosts 试验后必须回贴 `SYS_HOSTS_B64_IDENTICAL=True` 与证书数 diff（t9 已做，建议写进 t11 验收脚本模板）。

---

## 10. 交付门禁（供 t7 开工时机判断）

| 门禁 | 内容 | 谁修 | 放行判据 |
| --- | --- | --- | --- |
| **G-1** | K1（`read_log` 补齐）+ K2（H5 断言三处一致） | backend | `cargo test` 绿；三脚本各有一条「块外被改 → 报错」的实测输出 |
| **G-2** | K3 口径决策 + `spec §6.4/§12` 回填（若选强化，另加「不删既有证书」判断） | architect 定稿 + backend 落码 | spec 与 `SteamProxy.ps1:1006-1016` 逐字一致 |
| **G-3** | t10 三条（F6/F7/F8）修完 + t11 第三轮取证 | backend + verify | t11 报告给出 §6 表里列的三组验收输出 |
| **G-4** | S1 字段回填（`STEAM_REQ*`、`DL_CONFIG_PATH`、`DL_IPV6_SKIPPED`） | architect 改 spec（1 行×5） | spec §4.2.1/§4.3.1 与实现字段集**双向**无差集 |
| **G-5** | t7 重写 README：现状 `README.md:80/108/122/432` 仍是「三/四标签页」旧描述、没有统一入口、没有下载通道与带宽叠加口径 | t7 | README 不再出现「标签页二：Steam 社区直连」等旧入口；含「单连接不能叠加」边界与「关闭后证书/hosts 已回滚」的准确表述 |

**结论**：G-1～G-4 闭环后，t7 才有可能写出与实现一致的文档。**G-5 不是 t6 的阻塞项**，它是 t7 的交付内容。

---

## 11. 复核结论

- 主干：**通过**。统一入口、四通道状态、hosts 三段互不覆盖、单次 UAC、不终结 TLS、未就绪不写死回环、失败不互阻塞——静态证据链完整，离线实测覆盖 AC-3/4/5/8/9/10。
- 契约：**需修** K1/K2/K3（三处文档与实现不一致，其中 K3 建议先定口径再落码）。
- 字段：**需回填** S1（5 个自创字段，属 I-11 违反，但信息本身有价值）。
- 质量：建议 S2（超时看门狗）优先于 S3–S8——它是唯一会直接影响用户「点了一键没反应」的体验缺陷。
- F6/F7/F8：按队长口径视为 **in repair（t10/t11）**，不构成本次 needs_revision 的理由。补充观察：F6①（`Format-ChildProbeErr`）与 F7 的请求子集判定（`Get-RequestedKinds`/`Test-KindReady`）在当前字节里**已经落地**，t11 应把重心放在回归取证（而不是等修复），并保留 F7 的 `STEAM_PARTIAL` 落点（S3）作为残余风险。

> 本报告只做复核，未修改任何实现文件。行号对应复核时刻的工作区字节（`SteamOne.ps1` 988 行、`steam-download.ps1` 1833 行、`SteamDownloadRelay.cs` 895 行、`SteamProxy.ps1` 1160 行、`cm-splitter.ps1` 502 行、`lib.rs` 1323 行、`spec` 923 行）。

---

## §12 第二轮复核（对应 t13 实现 / t12 契约；architect，attempt `848d48b6`）

> 本节为**追加**内容，§0–§11（t6 首轮复核）一字未改；追加前后前缀字节校验见 §12.9。本轮不修改任何实现文件。

### 12.0 范围、字节快照与行号口径

只判 t13 对 **K1 / K2 / K3 / S2** 的落地，以及与 spec v1.1 的一致性。**F13（qa/t17 提出）不计入本轮判定**，只按快照标注（见 §12.7）。

| 文件 | 字节 | SHA256（前 16） | 本轮状态 |
|---|---|---|---|
| `desktop/src-tauri/src/lib.rs` | 1484 行 | — | 稳定（K1/K1b/S2 面） |
| `desktop/resources/hosts-util.ps1` | 3621 | `804BF6CB5E8E2822` | 稳定 |
| `desktop/resources/SteamProxy.ps1` | 57453 | `6826F382420CFC49` | 稳定 |
| `desktop/resources/cm-splitter.ps1` | 23223 | `89F2ADD34EC71E6C` | 稳定 |
| `desktop/resources/SteamOne.ps1` | 42594 | `0FB404CA2E5EDB04` | 稳定 |
| `desktop/resources/steam-download.ps1` | 90009 → **99988** | `33B84F53…31CB7D5` → `153678C5…F8215D` | **复核期间正被 t18 改写**（13:20:14） |
| `desktop/src/main.js` | — | — | 稳定（S2 前端面） |

**行号口径**：`steam-download.ps1` 的结论一律带快照：`33B84F53`（90009 B，= t17 报告 §19 表格那一版）与 `153678C5`（99988 B，t18 在途）。其余文件行号唯一。凡 F13 落地后需要按增量复核的，都集中在 §12.2 的两处接线。

### 12.1 K1 `read_log` / `open_path` 两 kind —— **通过**（附一处 spec 错，K4）

- 映射：`lib.rs:1082-1090` `log_file_name()` 四个已知 kind 显式匹配（`split` / `cm` / `download`→`steam-download.log` / `steamone`→`steam-one.log`），只有真未知串走 `_ => "access.log"`；`read_log_file()`（`1082-1101`）文件不存在返回 `Ok(String::new())`，**不回落** access.log；`read_log` 命令（`1103-1107`）原样透传 kind。
- `open_path`：`open_target()`（`1110-1124`）与 `read_log` 同一套映射 + `dir` 与「文件不存在退脚本目录」兜底，`open_path`（`1126-1130`）直接复用。
- 单测（`lib.rs:1396-1455`）：四 kind 映射逐条断言（含 `whatever` / `""` → access.log）；写 `access.log` 哨兵 `SENTINEL` 后断言四个已知 kind 均返回空串、`nope` 返回 `SENTINEL`；`tail` 取末 N 行。**独立复跑 9 passed / 0 failed**（§12.9）。
- **K4（低，spec 侧错）**：spec v1.1 §4.7 写「`tail<=0` 视为 `200`」，但 `read_log`（`1103-1107`）不裁剪，`read_log_file` 与单测 `log_tail_returns_last_lines`（`1439-1443`）都表现为 **`tail=0` → 空串**。v1.0 从未规定过 tail 语义，v1.1 是新增却写成「语义不变」——判 **spec 错**，建议把该句改为「`tail=0` 返回空串；不设上限」，并在 README 按实现描述。
- 补充：`main.js` 只调 `open_path`（`main.js:591`），**UI 当前没有 `read_log` 入口**；该命令目前由契约 + 单测覆盖，README 需写明这一点，避免读者以为界面里有对应按钮。

### 12.2 K2 兄弟段字节不变断言 —— **接线到位，缺「缺件即失败」闸门（F14）**

共用实现（`hosts-util.ps1`，纯函数、无副作用）：
- `Get-HostsBlockRaw`（`20-33`）：取 `BEGIN` 行首到 `END` 行尾**含行尾换行**，返回 `$null` 区分「没有」与「空段」；注释明确「不往前多吃上一行的换行」，避免把「前一段有无结尾换行」算进比较。
- `Test-HostsSiblingUnchanged`（`37-51`）：`-cne` 逐字节比较，四态齐全（都在→比较、都无→通过、凭空新增→点名、被删→点名），错误串形如 `hosts 兄弟段校验失败：<段名> <原因>`。
- 三段 marker 与三个脚本逐字一致：`hosts-util.ps1:8-12` ↔ `SteamProxy.ps1:117-118`（SteamCommunity）、`cm-splitter.ps1:27-28`（SteamCM）、`steam-download.ps1:85-86`（SteamDownload，两版同）。

三处接线（写后立即断言，失败即该通道失败）：
| 脚本 | enable 侧 | disable 侧 |
|---|---|---|
| `SteamProxy.ps1` | `L630-635`（`SelfKind 'community'`，失败 → `HostsErr` + 返回 `$false`） | `L657-662` |
| `cm-splitter.ps1` | `L254-258`（`SelfKind 'cm'`） | `L363` |
| `steam-download.ps1` | `33B84F53`: `L1860-1863`；`153678C5`: `L2034-2035` | `33B84F53`: `L1914-1920`；`153678C5`: `L2088-2091` |

**缺口（F14）**：三处调用唯一的不一致在「缺件」分支——
- `SteamProxy.ps1` / `cm-splitter.ps1` 调用点**不设** `Test-Path` 闸门：缺 `hosts-util.ps1` 时直接抛 `CommandNotFoundException` → 该函数中止、上层判失败（fail-closed，代价是文案是英文异常原文，不是 `*_HOSTS_ERR`）。
- `steam-download.ps1` 把 dot-source 包在 `if (Test-Path) { try { . } catch { } }`（`33B84F53: L98-101`；`153678C5: L101-104`），**调用点又各加一次 `Test-Path` 闸门**（见上表）→ 缺件时断言**整体跳过**，enable 继续落到 `Enabled=1 / Code=ok`。即 **fail-open**，与 H5 ⑤「任一不成立即该通道失败」相悖。
- 第二情形（文件在但 dot-source 抛错）：闸门为真而函数未定义 → 调用抛异常 → 顶层 `catch`（`153678C5: L2427-2444`）只置 `Code=error`，**不调用 `Invoke-DlRollback`** → 中继在跑、hosts 有段、退出码非 0 的脏状态（与 C13「超时/失败不得留半成品」的精神相悖）。
- 判级：**中**。`hosts-util.ps1` 已在 `lib.rs:234-247` 的 ensure_scripts 清单里（`L247`），正常安装必复制，触发条件是用户手工删改/缺件复制，属罕见路径 → **不阻塞本轮门禁**；但修法只有 3 行（dot-source 失败即 `throw 'hosts 校验组件不可用：hosts-util.ps1'`，与另两脚本对齐），收益是「验收面不可被静默关闭」。

### 12.3 K3 证书条件删除 —— **通过**（附 1 条低危口径问题，S12）

- 指纹口径统一：`Get-RootCrtThumbprint`（`SteamProxy.ps1:203-210`）读 Caddy `root.crt` 的 `Thumbprint`；`$script:CaThumb`（`L115`）= `7267A3CF…F3EA4C`（40 hex = SHA-1），与 `$cert.Thumbprint` 同口径，**不存在 v1/v2 混用**。
- 判定与删除只用指纹、`OrdinalIgnoreCase`，**不按 Subject / 友好名**（`212-239`、`440-479`）→ 同名无关证书不会被误删。
- 持久化：`%LOCALAPPDATA%\SteamUnified\ca-state.txt`（`L131`）+ `Read-CaWasPresent` / `Write-CaWasPresent`（`241-256`）；`Invoke-CaDisableGuard`（`849-874`）：有记录按记录，**无记录且当前装了就当「本来就有」保留**（`855-857`），并把计数归一为 0/1（`863`），`CaAfter` 回读（`870-873`）。
- 三值自洽：`SP_CA_WAS_PRESENT` / `SP_CA_REMOVED` / `SP_CA_AFTER`（`1050-1052`）；`WAS_PRESENT=1` 分支显式 `REMOVED=0`，`AFTER` 回读（`864-869`），与 spec v1.1 §6.4 一致。
- disable 分支无论 `Invoke-Disable` 是否抛异常都会执行 guard（`1108-1109`），CA 清理不会被 hosts/Caddy 的失败连带跳过。
- 残留清理有出口：`Invoke-Uninstall`（`962`，入口 `1241`），`L868` 的文案指向它，不是悬空提示。
- **S12（低）**：`Test-RootCaInstalled` 在 X509Store 与 `Cert:` 都取不到时 `return $false`（`226-235`），此时 `AFTER=0`（报「已移除」）而证书实际仍在；`Invoke-CaDisableGuard` 无记录 + 探测失败会走「删除」分支却一张也删不掉，最终三值可能 `0/0/0`（自洽但不真实）。建议把「探测失败」与「不存在」分开（例如探测异常时 `AFTER` 输出 `2`/留空并写 `CA_ERR`）。

### 12.4 S2 三层超时 —— **通过**（附阈值双计，S10）

| 层 | 实现 | 证据 |
|---|---|---|
| 脚本 | `SteamOne.ps1 -TimeoutSec`（默认 120）；子进程看门狗 | 提权/子进程调用统一 `Invoke-Child` 限时收流 |
| Rust | `COMMAND_TIMEOUT_SECS: u64 = 120`（`lib.rs:14`）、`command_timeout()`（`16-23`，读 `SU_CMD_TIMEOUT_SECS`，过滤 0）、`output_with_timeout`（`26`）/`_dur`（`30-50`，stdout+stderr 双线程 take pipe，超时强杀） | `run_in`（`343-379`）与 `run_script`（`382-400`）**全部**走它；caddy 版本探测、`find_split_pid` 亦然 |
| 前端 | `INVOKE_TIMEOUT_MS = 120000`（`main.js:82`）、`withTimeout`（`84-89`）、所有 steam 动作 `await withTimeout(...)`（`480`） | 超时分支（`534-543`）复位按钮 + 可读文案，`finally setSteamBusy(false)`（`545`） |

- **S10（低-中）**：前后端**同值 120 s**，前端因 `invoke` 往返总先到 → 典型表现是后端成功（hosts 已写、Caddy 已起）而前端已 reject，且 catch 分支**不重新拉 status**，要等下一次 15 s 轮询（`main.js:1042-1045`）才纠正 → 判**体验问题**（自愈）。但复位后按钮立刻可点、Rust 看门狗稍后才杀进程 → **连续点击可并发两次提权、两次写 hosts（无单实例锁）**，这一项按正确性风险记。建议：前端阈值 150 s，或 Rust 侧对 `steam_*` 串行化 / SteamOne 加 named mutex。

### 12.5 spec v1.1 四处口径对照

| 口径 | 实现 | 结论 |
|---|---|---|
| §6.4 根证书（I-13 + 三值） | 见 §12.3 | **一致** |
| §4.7 `read_log` / `open_path` | 见 §12.1 | 映射一致，**tail 一句 spec 错（K4）** |
| §6.2 H5（兄弟段字节不变） | 见 §12.2 | 语义一致，**缺件分支漏了「视为失败」（F14，代码侧）** |
| §4.0 C12 / C13（三层 120 s + 不留半成品） | 见 §12.4；C13 的「失败不留半成品」在脚本层靠各通道回滚，但 `steam-download.ps1` 顶层 `catch`（`153678C5: L2427-2444`）不回滚 | 三层**一致**；C13 在「意外异常」路径**未闭合** → 并入 F14 |

**没有发现「代码靠文档妥协」**：本轮四处口径里，唯一的口径偏差是 spec §4.7 的 tail 一句（多写了实现没有的行为），其余均为实现已做、文档已写，方向一致。

### 12.6 四个边角问题（逐条回答）

**a) `steam-download.ps1` dot-source 包在 `try{}catch{}`：文案问题还是 fail-open？—— 部分 fail-open，成立。**
`33B84F53: L98-101` / `153678C5: L101-104` 的 `if (Test-Path) { try { . $HostsUtilPath } catch { } }` 吞掉 dot-source 失败；调用点再各加一次 `Test-Path`（`L1860/L1914` ↔ `L2034/L2088`）→ **文件缺失时断言整体跳过，enable 仍以 `Enabled=1/Code=ok` 收尾**，hosts 与中继都已落地。这与另两个脚本（缺件即抛、fail-closed）不一致，是**验收面被静默关闭**，比「文案变差」严重。第二种情形（文件在但 dot-source 抛）会抛 `CommandNotFoundException`，顶层 `catch` 只置 `error` 且**不回滚**（脏状态）。→ 标 **F14**。
最小改法（推荐①，与另两脚本语义对齐）：
1. dot-source 失败立即 `throw 'hosts 校验组件不可用：hosts-util.ps1'`，并在顶层 `catch` 里补 `Invoke-DlRollback`；
2. 或调用点前置检查 `Get-Command Test-HostsSiblingUnchanged -ErrorAction SilentlyContinue`，缺失则写 `*_HOSTS_ERR='hosts 校验组件缺失：hosts-util.ps1'` 并判该通道失败（不静默跳过）。

**b) K3 是否只依赖指纹比对？同名无关证书 / v1-v2 口径会不会「该删没删 / 不该删删了」？—— 不会误删；口径统一；真正的风险在反方向。**
- 只比 `Thumbprint`（SHA-1，两侧同源），不认 Subject/友好名 → **同名但不同证书不会被删**；同一张证书的重复安装会一并删掉（正是要的）。
- `want` = 内置 `CaThumb` + 当前 `root.crt` 指纹，覆盖「Caddy 重新生成过根证书后旧那张仍能认出」→ 不会「该删没删」。
- 唯一隐患是**探测失败被当成「不存在」**（`226-235`）导致 `AFTER` 语义误报（S12），而非删错。

**c) K2 三处接线是否覆盖「提权后子进程重写 hosts」的复检？—— 覆盖了「提权进程内这一次」，但全链只有这一层。**
`SteamOne.ps1` 用 `Invoke-Child`（`L439 / L463 / L488`）以**不提权**方式拉起三个子脚本，子脚本各自 `Invoke-SelfElevate` 后**在提权进程内**写 hosts 并立即断言（`SteamProxy.ps1:630`、`cm-splitter.ps1:254`、`steam-download.ps1` 两处）。父进程拿到 KV 后用 `Get-CommunityHostsTri / Get-CmHostsTri / Get-DlHostsTri`（`SteamOne.ps1:312-336`）**优先信 KV**，只有 KV 缺键才重读 hosts 做 `Get-BlockTri`（`292-310`）的**段存在性/期望行**复查；`SteamOne.ps1` 未 dot-source `hosts-util.ps1`（`Select-String hosts-util` 零命中），**不做字节比对**。
→ 结论：提权写完即复检这一点**达标**；但父进程与最终 `STEAM_ENABLED` 都看不到字节级问题，且下载通道那层可被 (a) 跳过 —— 复检链实际只有一层，且在缺件场景可归零。

**d) 120 s 与前端 `withTimeout` 是否双计？体验还是正确性？—— 主要是体验（误报 + 15 s 自愈），但带一个可升级为正确性的重入窗口。**
前后端同为 120 s 且前端先计时：后端最终成功而前端已 reject 时，`catch` 只记「等待授权超时」并复位按钮，不重拉状态；下一次 15 s 轮询才纠正。判**体验问题**。但复位后按钮立即可点、后端仍可能在跑到看门狗上限才被杀 → 用户重试即**并发两次提权 / 两次写 hosts**，这一项记为 **S10**，建议前端 150 s + Rust 侧串行化。

### 12.7 F13 / F14 与「是否阻塞发布」（单列，不混入 K1/K2/K3/S2 通过面）

| 编号 | 来源 | 内容 | 是否阻塞发布 |
|---|---|---|---|
| **F13** | qa / t17，t18 修复中 | `Read-MapFile` 的 `$null -ne $j.hosts` 被成员枚举命中，顶层数组且元素 ≥2 时解析成 0 条 → 批量导入 CDN 清单失效 | **本轮不判**（按要求）。快照里已见 `Read-MapFileEx`（`153678C5: L1135`）与 `Read-MapFile`（`L1257`）双实现 + F13 注释，属 t18 在途；以 t19 复验为准。凡 `steam-download.ps1` 的结论都以 33B84F53 / 153678C5 为界，**F13 落地后需对增量复核 §12.2 的两处接线**（行号会再移） |
| **F14** | 本轮新增（architect），中 | 缺件/坏件时 H5 校验静默失效 + 异常路径不回滚（§12.2、§12.6a） | **发布前必修，但可不阻塞本轮门禁**：`hosts-util.ps1` 随包必复制（`lib.rs:247`），触发仅限手工删改；修法 3 行。若要求「零 fail-open」，则升级为阻塞 |

### 12.8 本轮新记账

| 编号 | 级别 | 内容 | 建议 |
|---|---|---|---|
| K4 | 低（spec 错） | §4.7 的 `tail<=0 → 200` 实现不存在，且与单测冲突 | 改 spec 一句，README 按实现写 |
| S9 | 低 | H5 只比较三段**之间**，不保证段外字节（文件头/尾、用户自定义行）不变——t8「吃掉末尾空行」那类缺陷 H5 捕不到 | `hosts-util.ps1:37-51` 加可选全文模式：把 self 段替换成占位符后整份 `-cne` 比较（即队长要的「hosts 字节保真断言」） |
| S10 | 低-中 | 前后端 120 s 同值 + 超时后立即可重入 → 并发提权窗口 | 前端 150 s；或 Rust `steam_*` 串行化 / SteamOne named mutex |
| S11 | 低 | `main.js:480` 文案「等待授权超时」与 spec §9 的「操作超时（120 秒）：…」不一致，且不以「超时」开头 | 判 **spec 侧回填**（实现文案更好）：把 §9 前端串改为「等待授权超时（120 秒）：<label>」 |
| S12 | 低 | 证书探测失败当「未安装」，`SP_CA_AFTER` 可能误报 | 区分「探测失败」与「不存在」，加 `CA_ERR` |
| S13 | 低 | 运行期产物落在 `desktop/resources/`：现有 `hosts.bak.20261210-1312xx`×5、`access.log`、`steam-one.log`、`cm-splitter.log`、`steam-download.log` 都在资源目录，会打进安装包并随运行累积（Program Files 下还可能写失败） | 备份与日志统一落 `%LOCALAPPDATA%\SteamUnified\`；现有 5 个 bak 清掉 |

### 12.9 独立复算与抽查（不引用 qa / backend 的 acceptanceResults）

1. **`cargo test --lib`**（`desktop/src-tauri`，本轮重跑）：**9 passed / 0 failed / 0.65 s**。含 `log_kind_mapping_is_explicit`、`known_kind_missing_file_never_falls_back`、`read_log_tail_returns_last_lines`、`command_timeout_is_bounded_and_configurable`、`command_timeout_kills_hung_process`、`open_target_falls_back_to_dir`。
2. **hosts Base64 断言复算**：`C:\Windows\System32\drivers\etc\hosts` 当前 = **2 字节 `0D 0A`，Base64 `DQo=`**，三个 marker 全 `False` → 与 verify §18.5/§18.10 声称的 `bytes=2 / B64=DQo= / markers=0` **一致**，且本机处于已回滚态（无残留段）。
3. **报告前缀**：`docs/review-steam-unified.md` 追加前为 26576 B / 214 行、SHA256 `777B1319…2EF72AA`、无 BOM，与 t6 交付字节相同（mtime 11:38:13）→ t6 原文未被改动；追加后前缀 SHA256 仍为 `777B1319…2EF72AA`。

### 12.10 门禁 G-1…G-5 与 t7 开工结论

| 门 | 结论 | 依据 |
|---|---|---|
| **G-1** K1 | **通过**（附 K4，spec 错） | §12.1；9 passed 独立复跑 |
| **G-2** K2 | **条件通过** | §12.2：三处接线齐全、共用一套实现、四态齐全；缺件闸门使下载侧可静默跳过 → F14（按 §12.7 不阻塞） |
| **G-3** K3 | **通过** | §12.3；残留 S12 |
| **G-4** t10 + t11 全绿 | **通过（口径更新）** | t11 当时 reject 的 F9 已由 t16 修复、t17 验证通过（verify §19，73382 B）；t14 对 K1/K2/K3/S2 判 pass |
| **G-5** README | **未满足** | `parallel-network-adaptors/docs/` 只有 `spec-steam-unified.md` / `review-steam-unified.md` / `verify-steam-unified.md`，无 README → t7 尚未产出 |

**t7（README）开工结论：可以开工。** G-1/G-2/G-3/G-4 已可判通过，G-5 本身就是 t7 的产出、不是它的前置。开工时带两条约束：
1. 「日志」小节按**实现**写 tail 语义（`tail=0` 返回空串），并同步改掉 spec §4.7 那句（K4），避免 README 抄错；
2. 「下载通道」小节写明 `hosts-util.ps1` 是随包文件、别手工删（F14 的触发条件），并把 F13 涉及的「批量导入清单」标为 t18/t19 收口项。

**本轮结论：K1 / K2 / K3 / S2 四条主项全部落地，无「代码靠文档妥协」；阻塞面为零，记账为 K4（spec 错）+ F14（中，发布前修）+ S9–S13（低）。**
