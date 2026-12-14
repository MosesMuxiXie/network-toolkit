# Steam 统一入口 · 构建与行为验证报告（t5 / QA）

- 任务：t5 [verify] — 语法 / 前端构建 / Rust / DryRun 行为 / 回环透传 / 失败路径
- 验证对象（不修改实现，问题只记录并回报 owner）
  - `desktop/resources/SteamOne.ps1`（t3）、`SteamProxy.ps1`（t3 改造）、`cm-splitter.ps1`（t3 改造）、`steam-download.ps1` + `SteamDownloadRelay.cs`（t2）
  - `desktop/src-tauri/src/lib.rs`（t3）、`desktop/src/main.js` + `desktop/index.html` + `desktop/src/style.css`（t4）
- 契约：`docs/spec-steam-unified.md` v1.0（t1）

---

## 0. 结论（一句话）

**静态全绿、离线行为全绿、真机副作用零残留；但存在 1 个阻断级缺陷（SteamOne 一键路径把 `-NoGui` 传给 `steam-download.ps1` → 下载通道在 enable/disable 两个方向都失败）与 4 个必修缺陷（CA 回滚、443 抢用顺序、DryRun 判定、就绪性判定），修复后需回归本报告第 6 节的两条主链路。**

| 维度 | 结论 |
|---|---|
| PS 5.1 语法（4 脚本） | ✅ 全部 `errors=0`；✅ 全部 `UTF-8 with BOM` |
| 前端 `node --check` / `pnpm build` | ✅ 通过；✅ 92 个 id / 88 个选择器 0 缺失；旧 id 全清零 |
| Rust `cargo check` / `cargo test --lib` | ✅ 通过；3 个解析测试全绿（空输出/噪声/正常） |
| 下载通道（回环透传） | ✅ 443+80 双监听、字节精确、8 并发全对、disable 后 hosts 逐字节还原 |
| 三通道协同 + hosts 三段 | ✅ 三段共存、互不覆盖、disable 后 **Base64 全文件恒等**、无孤儿进程/任务 |
| 失败路径 | ✅ 缺 caddy 不写社区段且不阻塞 CM；✅ 死上游经 disable 可完全清理；⚠️ 死上游 enable 仍报 ok（观察项） |
| 单次 UAC | ✅ 静态走查成立（每方向至多 1 次 RunAs，子调用全 `-NoElevate`，`-AsChild` 防递归）；⛔ 交互式 UAC 气泡未实测 |

---

## 1. 验证环境

| 项 | 值 |
|---|---|
| OS | Microsoft Windows 11 Pro，build 10.0.26300.0 |
| 当前会话 | PowerShell 7.7.1（**仅用于驱动**；所有被测脚本由 PS 5.1 执行） |
| 被测运行时 | `C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`，`5.1.26100.9818`，64-bit |
| 权限 | 管理员（`IsInRole(Administrator)=True`） |
| Node / pnpm | node v24.19.0 / pnpm 11.22.0 |
| Rust | cargo 1.99.1 / rustc 1.99.1 |
| 网卡 | **仅 1 块活动网卡**：`Wi-Fi` 865 Mbps（10.66.82.249, ifindex 11） |
| 隔离 | 全部 hosts 试验使用**临时 hosts 文件**（`-HostsFile`），系统 `hosts` 全程未被写：`markers=0 bytes=2 last_write=2026-12-09 23:10:07` |
| 夹具目录 | `<workspace>\.tmp-verify\`（验证后已删；第 8 节给出可一键重建的脚本） |

统一调用范式（避免 `& powershell.exe … *> file` 因子进程继承句柄而挂起）：

```powershell
$p = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
     -ArgumentList '<单引号整串参数>' -PassThru -WindowStyle Hidden `
     -RedirectStandardOutput out.txt -RedirectStandardError err.txt
$null = $p.WaitForExit(180000); $p.ExitCode
```

---

## 2. 可复核证据表（命令 / 退出码 / 关键输出 / 结论）

### 2.1 静态：语法 / BOM / 前端 / Rust

| # | 命令 | 退出码 | 关键输出 | 结论 |
|---|---|---|---|---|
| A1 | PS5.1 `Parser::ParseFile` × 4（`SteamOne/SteamProxy/cm-splitter/steam-download`） | 0 | `SteamOne.ps1 errors=0 BOM=True bytes=35185`<br>`SteamProxy.ps1 errors=0 BOM=True bytes=43248`<br>`cm-splitter.ps1 errors=0 BOM=True bytes=20465`<br>`steam-download.ps1 errors=0 BOM=True bytes=75754` | ✅ 语法零 error，全部 UTF-8 BOM |
| A2 | `node --check src/main.js` | 0 | （无输出） | ✅ |
| A3 | `pnpm build`（desktop） | 0 | `dist/index.html 20.78 kB` / `index-BnIxOnpt.css 11.18 kB` / `index-CCwIxNVn.js 22.08 kB` / `✓ built in 446ms` | ✅ 前端可构建（node_modules 已存在） |
| A4 | `cargo check`（desktop/src-tauri） | 0 | `Finished dev profile [unoptimized + debuginfo] target(s) in 7.63s` | ✅ |
| A5 | `cargo test --lib` | 0 | `test result: ok. 3 passed; 0 failed`（`parses_steamone_output` / `empty_output_is_safe` / `ignores_non_kv_noise_and_lowercase`） | ✅ |
| A6 | id 交叉引用（`index.html` 的 `id=` × `main.js` 的 `"#sel"`） | 0 | `html_ids=92 distinct_#selectors=88 missing=[]` | ✅ 无悬空引用 |
| A7 | 旧 id / 旧符号扫描 | 0 | `btn-cm-on/log-cm/cm-status/btn-download-test = False`；`function cmStart/renderCM = False` | ✅ 旧入口已清零 |
| A8 | Steam 区 id 清单 | 0 | `btn-steam-on/off/selfcheck` + `ch-{community,cm,dl,bond}-{dot,state,detail}` + `steam-advanced` + `log-steam` 全在 | ✅ 与 spec §3.1 对齐 |

> BOM 与 `ensure_scripts`：`lib.rs:221 std::fs::copy(&src,&target)` 为**字节复制**，源文件（resources）已验证带 BOM，故复制后 BOM 保持；`ensure_scripts` 只复制不重编码（`lib.rs:132/221`）。

### 2.2 下载通道：enable → status → 透传 → 并发 → disable（回环夹具）

夹具：`map.json = [{"host":"cdn.test.invalid","ip":"127.0.0.1","port":18443}]`，上游为 Node TCP echo（127.0.0.1:18443）。

| # | 命令 | 退出码 | 关键输出 | 结论 |
|---|---|---|---|---|
| B1 | `steam-download.ps1 -Action enable -HostsFile hostsA -MapFile map.json -NoElevate -StateDir sd -ListenPort 8443` | 0 | `DL_CODE=ok` `DL_ENABLED=1` `DL_LISTENERS=1` `DL_PORTS=8443` `DL_MAPPED=1` `DL_HOSTS=1`；hosts 增 `# === SteamDownload BEGIN/END ===` + `127.0.0.10 cdn.test.invalid`；监听 `127.0.0.10:8443`（pid 39344） | ✅ |
| B2 | 透传：4096 B 随机字节经 `127.0.0.10:8443` 往返 | — | 逐字节相等 | ✅ 端到端透传无改写 |
| B3 | 并发：8 连接 × 2048 B 同时发 | — | 8/8 全部回显正确 | ✅ 多连接并发正常 |
| B4 | 计数器 `counters.json` | — | `{"total_conns":9,"bytes_in":20480,"bytes_out":20480,"egress_hits":[{"name":"default","count":9}],"ifaces":[{"name":"Wi-Fi","ip":"10.66.82.249","ifindex":11}]}` | ✅ 计数自洽（1+8 连接、字节守恒） |
| B5 | 默认端口：`enable` 不带 `-ListenPort` | 0 | `DL_PORTS=443,80`；监听 `127.0.0.10:443` + `127.0.0.10:80`（pid 33652）；8192 B 在 443 与 80 上均逐字节相等 | ✅ 双端口满足 spec §5.5（http 回落不 RST） |
| B6 | `-Action disable` | 0 | `DL_CODE=ok` `DL_ENABLED=0` `DL_HOSTS=0` `DL_LISTENERS=0`；relay 进程消失；**hosts Base64 与原文件恒等 True** | ✅ 完全回滚 |
| B7 | DryRun：`-Action enable -DryRun` | 0 | `DL_CODE=ok` `DL_ENABLED=0` `DL_HOSTS=0` `DL_LISTENERS=2` `DL_PORTS=443,80` `DL_DRYRUN=1`；hosts 未改（True） | ✅ 预演不落盘 |

**出口轮换（口径说明，对应 captain 第 5 点）**：本机只有 1 块物理网卡（Wi-Fi）+ 回环上游，`Bind` 源地址必然失败，日志给出：`dial-fail … egress=Wi-Fi err=SocketException:The requested address is not valid in its context 127.0.0.1:18443` ×2，随后 `open … egress=default`；因此 `DL_EGRESS_HITS` 只有 `default` 一个键。**这是环境限制而非缺陷**：轮换代码路径（Bind → `IP_UNICAST_IF(31)` → 默认路由 → 换下一条出口重试）已被触发并正确降级。真实多网卡叠加属未验证项（第 5 节）。

### 2.3 三通道协同 + hosts 三段（干净夹具 hostsA：139 B，含 `127.0.0.1 localhost` / `::1 localhost` / `192.168.50.7 nas.lan` / 两条注释）

| # | 命令 | 退出码 | 关键输出 | 结论 |
|---|---|---|---|---|
| C1 | `steam-download enable -ListenPort 9443 -StateDir sd-c` | 0 | `DL_CODE=ok` `DL_ENABLED=1` `DL_PORTS=9443` `DL_LISTENERS=1` `DL_HOSTS=1` | ✅ |
| C2 | `SteamProxy.ps1 -Action enable -HostsFile hostsC -NoElevate -NoGui` | 0 | `SP_CADDY=1` `SP_PID=18096` `SP_PORT443=1` `SP_HOSTS=1`；写 `# === SteamCommunity BEGIN/END ===` | ✅ 与 DL 段共存 |
| C3 | `cm-splitter.ps1 -Action enable -HostsFile hostsC -NoElevate` | 0 | `CM_ENABLED=1` `CM_PID=38356` `CM_LISTENERS=528` `CM_DC=24` `CM_HOSTS=1` | ✅ 第三段共存 |
| C4 | 三段 marker 断言 | — | `SteamCommunity/SteamCM/SteamDownload = True/True/True`（41 行） | ✅ H1–H3：互不覆盖 |
| C5 | `SteamOne.ps1 -Action status -NoElevate -StateDir sd-one`（三通道全开时） | 0 | `STEAM_CODE=ok` `STEAM_ENABLED=1` `STEAM_HOSTS_COMMUNITY=1` `STEAM_HOSTS_CM=1` `STEAM_HOSTS_DOWNLOAD=1` `CH_BOND_LINKS=1` `CH_BOND_DETAIL=1 条链路，单连接不能叠加` | ✅ 聚合状态正确、口径诚实 |
| C6 | 逆序 disable：download → community → cm | 0/0/0 | `DL_HOSTS=0` `SP_HOSTS=0` `CM_HOSTS=0` | ✅ |
| C7 | **全文件 Base64 比对**（disable 后 vs 原始 hostsA） | — | `BASE64_IDENTICAL=True`；`markers_left=0`；`caddy=0 cm=0 relay=0` | ✅ 逐字节还原、无残留（H10/H12） |
| C8 | hostsB 迁移（含旧 `# === SteamProxy BEGIN/END ===` + 裸 `127.0.0.1 www.steamcommunity.com`） | 0 | 旧段被迁移为 `# === SteamCommunity BEGIN/END ===`；裸映射行**保留**；`SteamProxyAutostart` 计划任务创建 → disable 后**已消失** | ✅ H4/H5 兼容 |

### 2.4 失败路径

| # | 场景 | 命令 | 退出码 | 关键输出 | 结论 |
|---|---|---|---|---|---|
| D1 | **缺 caddy.exe**（临时 resources，无 caddy/Caddyfile） | `SteamOne.ps1 -Action enable -HostsFile hostsE -StateDir sd-nocaddy -NoElevate -NoDownload` | 1 | `STEAM_CODE=partial` `CH_COMMUNITY_ENABLED=0` `CH_COMMUNITY_DETAIL=未启用（Caddy 未运行，hosts 未修改）` `CH_CM_ENABLED=1` `CH_CM_LISTENERS=528`；`community_block=False cm_block=True`；`caddy_proc=0 cm_proc=1` | ✅ I-8 单通道失败不阻塞其余；✅ 未写社区段 |
| D2 | D1 收尾 | `SteamOne.ps1 -Action disable …` | 0 | `STEAM_CODE=ok`，三段 hosts 全 0，`hosts_identical_after_disable=True` | ✅ 无残留 |
| D3 | **上游不可达**（map-dead：127.0.0.1:1） | `steam-download.ps1 -Action enable -MapFile map-dead.json -ListenPort 9444` | 0 | `DL_CODE=ok` `DL_ENABLED=1` `DL_HOSTS=1` `DL_MAPPED=1`；marker 已写入；relay 存活 | ⚠️ 观察项 F5：仅"监听成功"即判就绪，未做上游可达性探测 |
| D4 | D3 收尾 | `-Action disable` | 0 | `DL_CODE=ok` `DL_HOSTS=0`，hosts 还原 | ✅ 失败路径不残留 |
| D5 | **UAC 取消（1223）** | 交互项，未实测 | — | 代码走查：`SteamOne` 捕获 1223 → `STEAM_CODE=partial` + `STEAM_ERR=UAC 授权被取消（1223），hosts 三段未清除`，并继续 `-NoElevate` 尽力停进程 | ⛔ 未验证（需交互，第 5 节） |
| D6 | **非管理员** | 已在管理员会话验证（全部 `-NoElevate` 且临时 hosts 可写），真实"普通用户 + 系统 hosts"组合未测 | — | `steam-download.ps1:1235` 提权短路（DryRun/NoElevate/AsChild/非 Windows 直接不提权） | ⛔ 部分未验证 |

### 2.5 提权链静态走查（对应 captain 第 4 点：单次 UAC）

| 环节 | 证据行 | 结论 |
|---|---|---|
| SteamOne 自提权（唯一 RunAs） | `SteamOne.ps1:618 Invoke-SelfElevated`、`:621` 拼入 `-AsChild -ResultFile … -TimeoutSec`、`:630 Start-Process … -Verb RunAs`；调用点 `:704`(enable) / `:763`(disable) | ✅ 每方向至多 1 次 UAC；`-AsChild` 防递归 |
| SteamOne → 子进程一律 `-NoElevate` | `:666 $a = @('-NoElevate')`（`New-ChildArgs` 基座）、`:410`/`:435 if ($NoElevate) { $argv += '-NoElevate' }`、`:385`(status)、`:829/:840/:848`(test) | ✅ 子调用不会二次提权 |
| `SteamProxy.ps1` | `:53 $mayElevate = ((-not $isAdmin) -and (-not $NoElevate) -and (-not $DryRun) -and $isSystemHosts -and $needsAdmin)`、`:55 if ($mayElevate)`、`:73 $psi.Verb = "runas"` | ✅ 四重约束；`-NoElevate` 时永不 RunAs |
| `cm-splitter.ps1` | `:310 function Set-HostsState([bool]$On,[bool]$AllowElevate)`；`:414 Set-HostsState $true (-not $NoElevate)`、`:432 Set-HostsState $false (-not $NoElevate)`、`:442 Set-HostsState $on $false`（sethosts 子模式）；`:254` 子进程参数含 `-NoElevate`；`:259 Start-Process … -Verb RunAs` 仅在 `$AllowElevate` 可达 | ✅ **不再有无条件 `Set-HostsState $true $true`**（旧缺陷已修） |
| `steam-download.ps1` | `:39 [switch]$NoElevate`、`:60 [switch]$AsChild`、`:1235 if ($DryRun -or $NoElevate -or $AsChild -or (-not $IsWindowsHost)) { return $false }`、`:1264 Invoke-SelfElevate` / `:1269 '-AsChild','-NoElevate'` / `:1291 -Verb RunAs`、调用点 `:1520`(enable)/`:1640`(disable) | ✅ 单次 UAC + 防递归 |

**结论**：静态链路满足 I-4（每次 enable/disable ≤1 次 UAC）。注意 F1（`-NoGui` 透传错误）与该结论无关，但会让"提权后子步骤失败"，实际表现为部分完成。

---

## 3. 缺陷清单（按 owner 分派；均含复现与证据）

### F1 ⛔ Blocker — `SteamOne.ps1` → `steam-download.ps1` 传了不存在的 `-NoGui`
- **owner**：backend / t3（`SteamOne.ps1:665-671 New-ChildArgs`）
- **现象**：`SteamOne.ps1 -Action enable|disable` 的下载步骤必然失败；一键 toggle **双向失效**。
- **复现**：
  ```
  powershell.exe -NoProfile -File resources\steam-download.ps1 -Action status -NoGui
  → steam-download.ps1 : A parameter cannot be found that matches parameter name 'NoGui'.  (exit 1)
  ```
- **实测后果**（三通道全开状态下 `SteamOne -Action disable`）：
  `STEAM_CODE=partial`（exit 1）、`CH_DL_ENABLED=1`、`STEAM_HOSTS_ERR=hosts 未全删除：STEAM_HOSTS_DOWNLOAD=1`、relay pid 54140 存活、Download 段残留；
  `sd-one\steam-one.log`：`[2026-12-10 10:09:40] download disable: …steam-download.ps1 : A parameter cannot be found that matches parameter name 'NoGui'.`
- **次生问题**：子进程失败只进日志，`CH_DL_ERR` 为空（`Invoke-ChannelEnable` L690-699 仅 `Log`），用户界面看不到原因。
- **建议**：`New-ChildArgs` 按目标脚本裁剪参数（社区/CM 才加 `-NoGui`），并把子进程 stderr/exit code 回填 `CH_*_ERR`。

### F2 🟠 中 — CA 回滚不成立 + `SP_CA` 探针在脚本上下文内失效
- **owner**：backend / t3（`SteamProxy.ps1:157-161`、`:322-334`、`:700`）
- **证据 1（回滚）**：三通道 enable → disable 之后，`Get-ChildItem Cert:\LocalMachine\Root` 仍有 `CN=Caddy Local Authority - 2026 ECC Root`（thumb `7267A3CF…EA4C`）。`Disable-RootCA` **只被 `Invoke-Uninstall`（GUI 卸载，`:700`）调用**，无界面 `-Action disable` 从不删证书 → AC-8「完全回滚」不成立。
- **证据 2（探针）**：在脚本内插桩（诊断副本，不入库）输出
  `DBG_CA=[7267A3CF9810C3C41E2F0F2DF530A07500F3EA4C] match=0`，`SP_CA=0`；
  而同一条表达式在 `powershell.exe -NoProfile -Command` 下 `matched=1`（64 位与 32 位均 1）。
  即：`$script:CaThumb` 取值正确，但在**脚本运行上下文**里 `Get-ChildItem Cert:\LocalMachine\Root | ? Thumbprint -eq …` 匹配不到已存在的证书。
- **影响**：状态恒报"根证书未安装"，用户看不见真实信任状态；配合证据 1 形成"装得上、拆不掉、还看不见"。
- **建议**：`-Action disable` 显式调用 `Disable-RootCA`（与 hosts 同步回滚）；探针改用 `X509Store("Root","LocalMachine")` 枚举（与 `Disable-RootCA` 同源），并打印匹配数便于排障。

### F3 🟠 高 — 443 抢用导致"先开下载、再开社区"必然失败
- **owner**：backend / t3（`SteamProxy.ps1:227-234 Start-CaddyService`）+ 文档（spec I-2 前提需修正）
- **现象**：Caddy 实际监听 `[::]:443`，中继监听 `127.0.0.10:443`，**二者可共存**（实测：`127.0.0.1:443` TLS1.3 握手成功，`CN=Caddy Local Authority - ECC Intermediate`；`127.0.0.10:443` 回显正常）。但若中继先起，`Start-CaddyService` 检测到"任意 443 监听"即中止，并提示用户"请先关掉该程序"——那个程序正是我们自己的中继。
- **实测**：下载已启用后 `SteamProxy -Action enable` → `SP_CADDY=0`、`CH_COMMUNITY_DETAIL=状态不完整：Caddy=0 443=1 hosts=2`、未写社区段。
- **备注**：`SteamOne` 自身顺序（社区→CM→下载）天然规避，故一键路径不受影响；受损的是"用户在高级面板里单独先开下载"。
- **建议**：`Start-CaddyService` 的 443 占用检测改为只对 `127.0.0.1:443`/`0.0.0.0:443` 判定，忽略 `127.0.0.10+N`（中继自有网段）；或把中继端口固定为 8443/9443 并在 spec 里写明。

### F4 🟡 中 — `SteamOne -Action enable -DryRun` 返回 `CODE=error` / exit 1
- **owner**：backend / t3（`SteamOne.ps1:489-502 Emit-Summary`）
- **证据**：`STEAM_CODE=error`、exit 1、四通道 `ENABLED=0`、`STEAM_HINT=DryRun：未写 hosts、未起进程、未提权`；hosts 字节未变（True）。
- **原因**：汇总判定只看实时状态（全开→ok / 任一 enabled→partial / 否则 error），没有 DryRun 分支。
- **影响**：CI/离线验收脚本会把"预演成功"判成失败（本报告 B7 单独测 download 的 DryRun 是 ok 的，只有聚合层错）。

### F5 🟡 低（行为观察） — 死上游仍判"就绪"并写 hosts
- **owner**：backend / t2（`steam-download.ps1` enable 的就绪判定）+ spec §5/§6 措辞
- **证据**：`map-dead.json`（上游 127.0.0.1:1）→ `DL_CODE=ok` `DL_ENABLED=1` `DL_HOSTS=1`，marker 落盘、relay 存活；`disable` 后干净。
- **判断**：符合 spec 现行"监听成功即就绪"的口径，但与 I-7「未就绪通道绝不写 hosts」的字面意图有张力。建议 enable 时做一次上游握手（3 s 超时）并把结果写进 `DL_HOST`/`DL_DETAIL`，或明确文档化为已知限制。

---

## 4. 与 spec 差异（已知可接受，未计为缺陷）

1. `select` 无全局 90 s 墙钟，由单次探测超时 × 32 路并行 + `MaxHosts≤16` 收敛（t2 自述）。
2. 非管理员时 hosts 重试 8→1。
3. `DL_TEST_<host>` 归一为大写 + 非字母数字转 `_`。
4. 空值可选字段不输出。
5. `-ListenPort` 覆盖时只监听单端口（本报告 B1/B5 分别验证了两种模式）。
6. `status` 对下载通道固定 `-NoProbe`（避免状态轮询触发测速）。

---

## 5. 未验证项（需真机 / 需交互 / 需外部条件）

| 项 | 原因 | 建议验证方式 |
|---|---|---|
| **AC-4 真实 CDN 选优** | 本机无法稳定访问真实 `*.steamcontent.com`，且会触碰真实 CDN | 在真实网络下 `steam-download.ps1 -Action test`，核对 `DL_HOST_n_RTT/MBPS/SCORE` 与 `select` 排序 |
| **AC-6 真实 Steam 下载走中继** | 需 Steam 客户端真实下载（数 GB）并观察 `counters.json` 增长 | 开中继 + 真 Steam 下载 1 min，验证 `bytes_in/out` 增长、`DL_HOST` 命中、下载速度对比 |
| **单次 UAC 的交互观测** | 当前会话已是管理员，RunAs 不会弹窗 | 普通用户会话点"一键直连"，用 Process Monitor 计数 `consent.exe` 出现次数 = 1 |
| **UAC 取消（1223）** | 需人工点"否" | 取消后断言 `STEAM_CODE=partial` + hosts 三段未写 + 无孤儿进程 |
| **真实多网卡出口轮换/带宽叠加** | 本机仅 1 块活动网卡（Wi-Fi） | 双网卡（有线+无线）环境 `test`，核对 `DL_EGRESS_HITS` ≥2 个出口键 |
| **CA 信任后的真机 HTTPS** | 本轮已清理测试证书（避免污染系统信任库） | 重装 CA 后浏览器访问 `https://steamcommunity.com` 无证书告警 |
| **长连接/大文件/Steam 断点续传** | 回环夹具只做 4 KB/8 KB/2 KB 级 | 1 GB 文件经中继下载，观察 `IdleSec`/`MaxConns` 行为 |
| **`-Unthrottle`（Steam 运行中跳过）** | 需 Steam 客户端运行 | 运行 Steam 时 `unthrottle` 应返回 `skipped:steam-running` |

---

## 6. 回归建议（修完 F1–F4 后必跑）

```powershell
# 1) 一键双向（真机、管理员）
.\SteamOne.ps1 -Action enable           # 期望 STEAM_CODE=ok, exit 0, 三段 marker 均在
.\SteamOne.ps1 -Action status           # 期望四通道 enabled=1
.\SteamOne.ps1 -Action disable          # 期望 STEAM_CODE=ok, exit 0, 三段全清, 无 relay/caddy/cm 进程

# 2) 顺序无关性（F3）
.\steam-download.ps1 -Action enable ; .\SteamProxy.ps1 -Action enable   # 期望 SP_CADDY=1

# 3) CA 回滚（F2）
.\SteamProxy.ps1 -Action enable ; .\SteamProxy.ps1 -Action disable
Get-ChildItem Cert:\LocalMachine\Root | ? Subject -like '*Caddy*'      # 期望 0 条

# 4) DryRun 判定（F4）
.\SteamOne.ps1 -Action enable -DryRun -NoElevate -HostsFile .\tmp\hosts # 期望 STEAM_CODE=ok, exit 0
```

---

## 7. 附录：夹具与一键复现

```powershell
$base = Join-Path $PWD '.tmp-verify'; New-Item -ItemType Directory $base -Force | Out-Null
# 干净 hosts（无 BOM、CRLF、尾部注释）
@(
 '# t5 verify seed A - unrelated lines must be preserved verbatim',
 '127.0.0.1 localhost', '::1 localhost', '192.168.50.7 nas.lan', '# tail comment'
) -join "`r`n" | Set-Content "$base\hostsA" -Encoding ASCII -NoNewline

# 回环上游 echo 服务（Node）
@'
const net=require('net');
net.createServer(s=>s.pipe(s)).listen(18443,'127.0.0.1',()=>console.log('echo up'));
'@ | Set-Content "$base\echo.js" -Encoding ASCII
Start-Process node "$base\echo.js"

# 假 CDN 映射
'[{"host":"cdn.test.invalid","ip":"127.0.0.1","port":18443}]' | Set-Content "$base\map.json" -Encoding ASCII

$res = "$PWD\parallel-network-adaptors\desktop\resources"
$ps51 = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
& $ps51 -NoProfile -File "$res\steam-download.ps1" -Action enable -HostsFile "$base\hostsA" `
        -MapFile "$base\map.json" -NoElevate -StateDir "$base\sd" -ListenPort 8443
```

> 说明：验证过程中我手动清理了本机系统信任库里由被测脚本安装的 Caddy 根证书（`removed=7267A3CF…EA4C`，清理后 `caddy_cert_left=0`），并确认 `SteamProxyAutostart` 计划任务不存在、无 `caddy`/relay/`cm-splitter` 残留进程、系统 `hosts` 未被写（`markers=0`）。

---

# 第二轮验证（t9 · 2026-12-10）— F1–F5 修复复核 + 全量回归

> 本轮为独立复核，未修改任何实现。首轮内容（§0–§7）原样保留，本节只追加。
> 环境：Windows / PowerShell 5.1 / 管理员会话 / 单网卡（Wi-Fi）/ 系统 hosts 基线 **2 字节**。

## 8. 第二轮结论

1. **F1、F2、F3、F4、F5 全部修复**，逐条按首轮复现命令重跑，均有「修复后」实测输出（见 §9）。
2. **组合回归通过**：在**真实系统 hosts** 上实现「下载 → 社区 → CM」三通道同开，`SteamOne -Action status` 返回 `STEAM_CODE=ok / STEAM_ENABLED=1 / 三段 hosts=1`；随后一次 `SteamOne -Action disable` 退出码 0、`STEAM_CODE=ok`、三段 marker 归零、**系统 hosts 全文件 Base64 与开启前恒等**、根证书集合前后相等、无残留进程/计划任务（§10）。
3. **回归套件全绿**：PS 5.1 AST 四脚本 `err=0` 且均 UTF-8 BOM、`node --check` 0、`pnpm build` 0、`cargo check` 0、`cargo test --lib` 3 passed（§11）。
4. 新发现 **1 个低级缺陷 F6**（通道失败原因只进 DETAIL、`CH_*_ERR` 留空，且 enable 失败不回滚已启动的 Caddy/已装证书）+ **1 个观察 F7**（只请求单通道时整体判 `partial`）。二者均不阻断主路径。
5. 仍需真机/交互的项见 §14（真实 CDN 选优、真机下载走中继、UAC 交互、双网卡叠加、长连接、unthrottle 等）。

## 9. F1–F5 逐条复核

| 编号 | 修复前复现（首轮） | 本轮实测（命令 / 退出码 / 关键输出） | 结论 |
|---|---|---|---|
| **F1a** | `SteamOne enable` → 子脚本因未知参数 `-NoGui` 直接失败 | `steam-download.ps1 -Action status -NoGui` → **exit 0**（5.5 s）；`DL_CODE=error`、`DL_ENABLED=0`、`DL_PORTS=`（仅表示未启用），无 ParserError、无参数拒绝 | **PASS** |
| **F1b** | （同上）子进程失败无人接收 | `SteamOne.ps1 -Action enable -NoElevate -NoCm -NoDownload -HostsFile "Z:\nope\hosts"` → **exit 1**、`STEAM_CODE=error`、`STEAM_PARTIAL=0`、`CH_COMMUNITY_ENABLED=0`、`CH_COMMUNITY_DETAIL=状态采集失败：Caddy=1 443=1 hosts=0`（子进程异常被上层捕获、未抛栈、未谎报启用） | **PASS**（附 F6） |
| **F1c** | — | 真实网络、系统 hosts、三通道：`SteamOne -Action enable -NoElevate -StateDir …` → **exit 1**、`STEAM_CODE=partial`、`STEAM_HOSTS_COMMUNITY=1 / CM=1 / DOWNLOAD=0`、`CH_DL_ENABLED=0`、**`CH_DL_ERR=候选 CDN 全部不可达，本次未写 hosts（已保留直连）`** → 失败原因确实落在 `CH_DL_ERR`，且**未就绪通道不写 hosts**（I-7） | **PASS** |
| **F2** | enable 后 `SP_CA=1` 但系统 Root 无该证书；disable 不删证书 | `roots_before=57 caddy=0` → enable → `roots_mid=58 caddy_mid=1`、`SP_CA=1` → `SteamProxy disable`（exit 0，15.3 s）→ `SP_CA=0`、`SP_CA_REMOVED=1`、`SP_CA_AFTER=0`、`SP_DETAIL=…根证书未安装` → `roots_after=57 caddy_after=0`；显式集合断言 **`set_equal=True, removed=0, added_back=0`**（只删了自己那张，未误删他人根证书） | **PASS** |
| **F3** | 先开下载再开社区必然失败（443 被中继占死） | 先 `steam-download enable`（`DL_CODE=ok`、**`DL_PORTS=443,80`**、`DL_LISTENERS=2`、`DL_HOSTS=1`，12.7 s）→ 再 `SteamProxy enable` → **exit 0**（39.7 s）、`SP_CADDY=1`、`SP_PORT443=1`、`SP_CA=1`、`SP_HOSTS=1`，**无需人工关程序**；443 共存快照：`listen=:::443  pid=50136 (caddy)` + `listen=127.0.0.10:443  pid=43536 (relay)` | **PASS** |
| **F4a** | `enable -DryRun` → `CODE=error` / exit 1 | `SteamOne.ps1 -Action enable -DryRun -NoElevate -HostsFile hostsA -StateDir sd-dr` → **exit 0**（25 s）、`STEAM_CODE=ok`、`STEAM_DRYRUN=1`、`STEAM_HOSTS_*=0`、`CH_COMMUNITY/DL_ENABLED=0`、hostsA 前后不变 `True` | **PASS** |
| **F4b** | — | `SteamOne.ps1 -Action disable -DryRun` → **exit 0**（15.5 s）、`STEAM_CODE=ok`、`STEAM_DRYRUN=1`、hosts 前后不变 `True` | **PASS** |
| **F5** | 死上游仍判「就绪」并写 hosts | `steam-download.ps1 -Action enable -MapFile map-dead.json -HostsFile hostsE -StateDir sd-dead -ListenPort 9444` → **exit 1**（12.2 s）、`DL_CODE=error`、`DL_ENABLED=0`、`DL_HOSTS=0`、`DL_MAPPED=0`、`DL_ERR=DL_HINT=MapFile 内的目标全部不可达（TCP 连接失败），未写 hosts，下载通道未启动`；`marker=False`、hostsE 未变、9444 无监听 | **PASS** |

## 10. 组合回归：三通道同开 → status ok → 一次 disable（**真实系统 hosts**）

基线：`C:\WINDOWS\System32\drivers\etc\hosts` = **2 字节**，`roots=57`。

| 步骤 | 命令 | 退出码 | 关键输出 |
|---|---|---|---|
| L1 下载 | `steam-download.ps1 -Action enable -MapFile map.json -HostsFile <sys> -StateDir sd-long` | **0**（11.6 s） | `DL_CODE=ok` `DL_ENABLED=1` `DL_LISTENERS=2` `DL_PORTS=443,80` `DL_HOSTS=1` `DL_MAPPED=1`，`SteamDownload` marker=True |
| L2 社区 | `SteamProxy.ps1 -Action enable -HostsFile <sys> -NoElevate -NoGui` | **0**（19.1 s） | `SP_CADDY=1` `SP_PORT443=1` `SP_CA=1` `SP_HOSTS=1` `SP_DETAIL=Caddy PID 2124，443 已监听，hosts 已指向 127.0.0.1，验证待复测` |
| L3 CM | `cm-splitter.ps1 -Action enable -HostsFile <sys> -NoElevate` | **0**（10.2 s） | `CM_ENABLED=1` `CM_PID=2708` `CM_LISTENERS=528` `CM_DC=24` `CM_HOSTS=1` |
| — | 三段 marker / 证书 | — | `community=True cm=True download=True`；`roots 57→58 added=1` |
| L4 总览 | `SteamOne.ps1 -Action status -NoElevate -StateDir sd-long` | **0** | **`STEAM_CODE=ok`** `STEAM_ENABLED=1` `STEAM_HOSTS_COMMUNITY=1 / CM=1 / DOWNLOAD=1` `CH_COMMUNITY_ENABLED=1 CH_CM_ENABLED=1 CH_DL_ENABLED=1` `CH_DL_LISTENERS=2` |
| L5 关闭 | `SteamOne.ps1 -Action disable -NoElevate -StateDir sd-long` | **0**（28.7 s） | `STEAM_CODE=ok` `STEAM_ENABLED=0` 三段 hosts=0、`CH_*_ENABLED=0`、`CH_DL_ERR=` 空 |
| 断言 | 文件 / 证书 / 进程 | — | **`SYS_HOSTS_B64_IDENTICAL=True`**；markers 全 False；`roots_after=57 removed=0 added_back=0 set_equal=True`；`caddy=0 relay=0 cm=0 task=0` |

**`CM_LISTENERS=528` 的语义**（避免误判为异常）：`cm-splitter.ps1:97-103 Get-ListenCount` 统计 `127.0.0.*` 上 **27015–27036** 的 LISTEN 套接字；`528 = 24 DC × 22 端口`，与同帧 `CM_DC=24` 自洽。

## 11. 全量回归（R1–R4）

| 项 | 命令 | 退出码 | 关键输出 / 结论 |
|---|---|---|---|
| R1 AST + BOM | PS 5.1 `Parser.ParseFile` 四脚本 | 0 | `SteamOne.ps1 err=0 BOM=True`｜`SteamProxy.ps1 err=0 BOM=True`｜`cm-splitter.ps1 err=0 BOM=True`｜`steam-download.ps1 err=0 BOM=True` |
| R2 前端语法 | `node --check desktop/src/main.js` | **0** | 无输出即通过 |
| R3 前端构建 | `pnpm build` | **0**（267 ms） | `dist/index.html 20.78 kB`、`dist/assets/index-BnIxOnpt.css 11.18 kB`、`dist/assets/index-CCwIxNVn.js 22.08 kB` |
| R4 Rust | `cargo check` / `cargo test --lib` | **0 / 0** | `Finished dev profile in 1.60s`；`3 passed; 0 failed`（`parses_steamone_output` / `empty_output_is_safe` / `ignores_non_kv_noise_and_lowercase`） |

## 12. 环境复原（本轮实测）

- 系统 hosts：每次 disable 后 **Base64 与基线恒等**（3 次），markers 0，未留残余映射行。
- 根证书：`LocalMachine\Root` 指纹集合 57 → 58 → 57，`set_equal=True`（装入/删除的只有 `7267A3CF…EA4C` 自身）。
- 进程/任务：`caddy=0`、`steam-download relay=0`、`cm-splitter=0`、`SteamProxyAutostart` 不存在。
- 一次 F1b 失败后确实残留 `caddy=1 / cert=1`，用 `SteamProxy -Action disable -NoElevate -NoGui` 清理至 `caddy=0 / cert=0`、`SP_CA_REMOVED=1`、hosts 仍恒等 —— 见 F6 第 2 条。

## 13. 新发现

### F6 🟡 低 — 通道失败原因只落在 DETAIL，`CH_*_ERR` 留空；enable 失败不回滚已启动组件
- 证据：`SteamOne enable -HostsFile "Z:\nope\hosts" -NoCm -NoDownload -NoElevate` → `CH_COMMUNITY_ENABLED=0`、**`CH_COMMUNITY_ERR=`（空）**、`CH_COMMUNITY_DETAIL=状态采集失败：Caddy=1 443=1 hosts=0`、整体 `STEAM_CODE=error`、exit 1；事后 `caddy=1 cert=1` 需手工 disable 才清掉。
- 影响：UI 的 `CH_*_ERR` 形同装饰（下载通道例外，`DL_ERR` 有值）；enable 半途失败会把 Caddy/证书留在机器上，用户侧只能靠「关闭」兜底。
- owner：**backend**（`SteamOne.ps1` 汇总处：子进程 exit≠0 或 `SP_ERR/CM_ERR/DL_ERR` 非空时透传到 `CH_*_ERR`；失败时回滚本通道已启动的进程/证书，或至少输出 HINT）。
- 建议附加：`SteamProxy.ps1` 在 hosts 写入失败时主动停掉刚起的 Caddy 并删除刚装的根证书（幂等回滚）。

### F7 🟡 观察（未计缺陷）— 只请求单通道时整体判 `partial`
- 证据：`SteamOne enable -NoElevate -NoDownload -NoCm -HostsFile hostsA`（社区成功：`CH_COMMUNITY_ENABLED=1`、`STEAM_HOSTS_COMMUNITY=1`）→ `STEAM_CODE=partial`、`STEAM_PARTIAL=1`、exit 1。
- 说明：`-NoCm/-NoDownload` 是测试/诊断开关；若 spec §8 的「成功通道=请求通道 ⇒ ok」适用于此，则措辞需修订或实现需按「请求集合」而非「全部三通道」判定。
- owner：backend（语义确认）+ spec（措辞）。

## 14. 仍未验证项（真机 / 交互 / 外部条件）

1. **真实 CDN 选优**：本机网络到 `content_log`/兜底候选全部不可达（`CH_DL_ERR=候选 CDN 全部不可达`），只验证了降级路径与「不写 hosts」。
2. **真机下载流量是否真的经 `127.0.0.10+N` 中继**：需 Steam 客户端实际下载（本机未安装/未登录）。
3. **UAC 交互**：本轮全部用 `-NoElevate` 运行；提权链为静态走查 + t8 自述，未点过弹窗。
4. **真实双网卡进出叠加（BOND 实际吞吐）**：单网卡环境 `CH_BOND_LINKS=1`、`CH_BOND_DETAIL=1 条网卡（仅记录默认出口）`。
5. 长连接 / 大文件 / 断点续传 / `IdleSec` / `MaxConns` 边界。
6. `-Unthrottle` 对 `config.vdf` 的写入与还原（需 Steam 已安装且退出）。
7. 重启后计划任务/自启动行为。
8. CM 实际匹配延迟与 DC 命中率（`CM_LISTENERS` 语义已核，但真实匹配未测）。

## 15. 本轮证据表（可复核）

| # | 命令 | 退出码 | 关键输出 | 结论 |
|---|---|---|---|---|
| 1 | `steam-download.ps1 -Action status -NoGui` | 0 | `DL_CODE=error` `DL_ENABLED=0` | F1a PASS |
| 2 | `SteamOne enable -NoElevate -NoCm -NoDownload -HostsFile "Z:\nope\hosts"` | 1 | `STEAM_CODE=error` `CH_COMMUNITY_ENABLED=0` | F1b PASS |
| 3 | `SteamOne enable -NoElevate -StateDir sd-e2e`（系统 hosts，真实网络） | 1 | `STEAM_CODE=partial` `CH_DL_ERR=候选 CDN 全部不可达…` | F1c PASS（I-7） |
| 4 | `SteamOne status -NoElevate`（同上状态） | 0 | `STEAM_HOSTS_COMMUNITY=1` `CM=1` `DOWNLOAD=0` | 失败态可观测 |
| 5 | `SteamOne disable -NoElevate`（同上） | 0 | `STEAM_CODE=ok` `SYS_HOSTS_B64_IDENTICAL=True` | 回滚 PASS |
| 6 | `SteamProxy enable -HostsFile hostsF -NoElevate -NoGui`（先开下载） | 0 | `SP_CADDY=1 SP_PORT443=1 SP_CA=1 SP_HOSTS=1` | F3 PASS |
| 7 | `SteamProxy disable`（CA 生命周期） | 0 | `SP_CA=0 SP_CA_REMOVED=1 SP_CA_AFTER=0`，roots set_equal | F2 PASS |
| 8 | `SteamOne enable -DryRun` / `disable -DryRun` | 0 / 0 | `STEAM_DRYRUN=1`、hosts 不变 | F4 PASS |
| 9 | `steam-download enable -MapFile map-dead.json -ListenPort 9444` | 1 | `DL_CODE=error DL_HOSTS=0 DL_MAPPED=0` | F5 PASS |
| 10 | `steam-download enable -MapFile map.json -HostsFile <sys>` | 0 | `DL_PORTS=443,80 DL_LISTENERS=2 DL_HOSTS=1` | L1 PASS |
| 11 | `SteamProxy enable -HostsFile <sys>` | 0 | `SP_PORT443=1 SP_CA=1 SP_HOSTS=1` | L2 PASS |
| 12 | `cm-splitter enable -HostsFile <sys>` | 0 | `CM_ENABLED=1 CM_LISTENERS=528 CM_DC=24 CM_HOSTS=1` | L3 PASS |
| 13 | `SteamOne status -NoElevate`（三通道） | 0 | `STEAM_CODE=ok` 三段 hosts=1 | L4 PASS |
| 14 | `SteamOne disable -NoElevate`（三通道） | 0 | `STEAM_CODE=ok` markers=0 `B64_IDENTICAL=True` | L5 PASS |
| 15 | PS5.1 AST ×4 | 0 | `err=0` `BOM=True` | R1 PASS |
| 16 | `node --check main.js` | 0 | — | R2 PASS |
| 17 | `pnpm build` | 0 | `✓ built in 267ms` | R3 PASS |
| 18 | `cargo check` / `cargo test --lib` | 0 / 0 | `Finished` / `3 passed` | R4 PASS |

### 附：本轮两次「工具侧」事故（非产品缺陷，记录以免误判）

我自己的 pwsh 包装函数把 `'-StateDir "'"$base"'\sd-e2e"'` 写成了多 token 表达式，PowerShell 不做相邻字符串拼接，导致 `-RedirectStandardOutput` 指向目录，报
`Start-Process: Access to the path 'D:\…\.tmp-verify' is denied.`，三步 E2E 全 `TIMEOUT` 且**未产生任何动作**（`markers=False`、`SYS_HOSTS_B64_IDENTICAL=True`、无进程、无证书）。
改用 `('… -StateDir "' + $base + '\sd-e2e"')` 后全部通过。凡看到 `TIMEOUT` 的记录均属此类，已在表中剔除重跑。

## 16. 附注：上游夹具的真实身份（诚实记录）

本轮 L1/F3 使用的 `map.json`（`cdn.test.invalid` → `127.0.0.1:18443`）在 18443 上的实际监听者**不是我自建的 echo**，而是 backend 在 t8 自测时遗留的进程：
`pid 17856  powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "D:\Temp\User\t8fix-e70470f05d224a49\listener.ps1"`。
它提供真实 TCP 监听，因此 L1 的「上游可达 → `DL_CODE=ok` / `DL_MAPPED=1` / 写段」证据仍然成立；但**字节级透传与并发**的原始证据以首轮 §2.2（C1–C8，自建 node echo）为准，本轮不重复声明。
QA 已清理该残留进程：`listen_18443_after=0`。

**环境复原最终态**：`tmp_exists=False`；系统 hosts `2 字节 / markers=0`；`caddy_cert=0 / roots_total=57`；`caddy=0 relay=0 cm=0 task=0`；`listen_18443=0 listen_9444=0 listen_127.0.0.10:443=0`。

> 注：backend 自测残留进程（t8 的 `listener.ps1`）建议纳入其自测清理步骤，避免污染后续验证的网络端口。---

## 17. 第三轮（t11）：F6① / F6② / F7 / F8 复核与全量回归

本轮对象是 t10 对 F1–F5 的修复，外加 captain 追加速度：脚本哈希快照、失败回滚、请求集合判定。
**只验证、不改实现**；发现记 F 项回报 owner。

### 17.0 脚本哈希快照（本轮开始 / 结束，逐字节相同）

| 脚本 | 字节 | SHA256（开始 = 结束） |
|---|---|---|
| `SteamOne.ps1` | 41877 | `AF1E77120BEF6F12675EA3CB32FFB35472F37D09B873ACF449D27A9251D733A2` |
| `SteamProxy.ps1` | 55998 | `354558B5D175FB5B470E7ADDDBED22F10E456995B662BDDF18C5123BB88F584E` |
| `cm-splitter.ps1` | 21970 | `261227346E7068AD17C0A314BEC535B260DC6B1FEBA9D2AF2ACBA019B47268CC` |
| `steam-download.ps1` | 78258 | `82DD9E84D83AD3406518CA45814423D5283E5273D8079A38A078A426EFAEACAF` |

结论：本轮全部 PowerShell 侧证据对这四份字节有效（t13 的脚本改动未在我窗口内落地）。
但 `main.js` 与 `lib.rs` **确实在本轮中途变更**（见 17.5：bundle 由 `index-CCwIxNVn.js 22.08 kB` 变为
`index-Df1mbgRS.js 22.50 kB`，`cargo test` 由 3 passed 变为 9 passed），因此 17.5 的结论对**新字节**成立，
对旧字节不作追溯。

### 17.1 F6① 三个通道各自的机器可读失败字段（PASS）

同一手法：`-HostsFile` 指向不存在的 `Z:` 盘，让 hosts 写入必然失败；每次跑完立刻快照系统状态。

| 用例 | 命令 | 退出码 | 关键字段 |
|---|---|---|---|
| 社区 | `SteamOne.ps1 -Action enable -NoElevate -NoCm -NoDownload -HostsFile "Z:\nope\hosts" -StateDir <sd-z>` | 1 | `STEAM_CODE=error` `STEAM_REQ=1` `STEAM_READY=0` `CH_COMMUNITY_ENABLED=0` `CH_COMMUNITY_DETAIL=未启用（Caddy 未运行，hosts 无社区块）` `SP_ROLLBACK=1` |
| CM | 同上但 `-NoCommunity -NoDownload` | 1 | `STEAM_CODE=error` `STEAM_REQ=1` `STEAM_READY=0` `CH_CM_ENABLED=0` `CH_CM_DETAIL=未启用（无监听，hosts 无 CM 块）` |
| 下载 | 同上但 `-NoCommunity -NoCm` | 1 | `STEAM_CODE=error` `STEAM_REQ=1` `STEAM_READY=0` `CH_DL_ENABLED=1`（见 F9） |

三条 `CH_*_ERR` 实测值（均非空、可 grep、带原始异常文本，符合「机器可读 + 可诊断」）：

```
CH_COMMUNITY_ERR=已回滚：hosts 写入失败：写 hosts 失败（8 次重试）：Exception calling "WriteAllText" with "3" argument(s): "Could not find a part of the path 'Z:\nope\hosts'."
CH_CM_ERR=已回滚：读取 hosts 失败：hosts 文件不存在
CH_DL_ERR=读取 hosts 失败：文件不存在
```

### 17.2 F6② 失败回滚后无残留（社区/CM 通过，下载不通过 → F9）

| 失败通道 | 退出码 | caddy 进程 | Caddy 证书 | 443 监听 | hosts 段 | 判定 |
|---|---|---|---|---|---|---|
| 社区 | 1 | 0 | 0 | 0（含 127.0.0.10） | 0 | **PASS** |
| CM | 1 | 0 | 0 | 0 | 0 | **PASS** |
| 下载 | 1 | 0 | 0 | `listen443_all=8` `listen443_10=1` | 0 | **FAIL（F9）** |

下载通道失败后的残留（实测，非推断）：

```
addr=127.0.0.10..17:443  pid=13780  powershell.exe -File steam-download.ps1 -Action run -NoElevate
  -StateDir "D:\Temp\User\qa-t11\sd-zd" -ListenPort 443 -MaxConns 256 -IdleSec 60
leftover_listeners=16  (127.0.0.10-17 × {443,80})
state=D:\Temp\User\qa-t11\sd-zd\steam-download.state.json  size=4049
```

即：`enable` 先起中继、后写 hosts；hosts 写入失败时**没有停中继、没有删 state**，中继继续以高完整性
长期监听 16 个回环端口，而父进程已输出 `CH_DL_ERR` 且退出码 1。这与「未就绪通道绝不写 hosts」
（§8 I-7）方向一致（hosts 确实没写），但违反「失败即回滚、不留残留」（§8 降级矩阵 / AC-9）。
手工 kill 13780 后 `leftover_listeners=0`，说明是一个可被父进程管理的子进程，属实现遗漏而非设计。

### 17.3 F7 三种请求集合判定（PASS，1/3/2 全覆盖）

| 集合 | 构造 | 退出码 | `STEAM_CODE` | `STEAM_REQ` | `STEAM_READY` | 其它 |
|---|---|---|---|---|---|---|
| 仅社区 | `-NoCm -NoDownload`，系统 hosts | 0 | `ok` | 1 | 1 | `STEAM_ENABLED=1` `STEAM_HOSTS_COMMUNITY=1`；enable 后 caddy=1 cert=1 markers=2 |
| 三通道 | 先 `steam-download enable -MapFile map.json` 铺好下载段，再 `SteamOne enable` | 0 | `ok` | 3 | 3 | `REQ_NAMES=community,cm,download`，`STEAM_HOSTS_*` 全 1，`CH_*_ENABLED` 全 1，`CH_DL_ERR=` 空 |
| 部分失败 | 占住 `[::]:443` 使 Caddy 无法启动，只请求 社区+CM | 1 | `partial` | 2 | 1 | `STEAM_ENABLED=0` `STEAM_PARTIAL=1` `CH_COMMUNITY_ERR=Caddy 未能启动` `CH_CM_ENABLED=1` `STEAM_HOSTS_CM=1` |

三通道那轮的 `status` 复核：`STEAM_CODE=ok` `REQ=3` `READY=3` `STEAM_HOSTS_*` 全 1 `CH_DL_LISTENERS=2`。
随后 `disable`：`STEAM_CODE=ok` `STEAM_ENABLED=0`、三段 hosts 全 0、markers=0、caddy=0、cert=0、
`listen443_10=0`、`listen443_all=0`、`HOSTS_B64_IDENTICAL=True`、根证书集合 57→57 且 `set_equal=True`、
`ca_state=0`。仅社区那轮 disable 同样 `HOSTS_B64_IDENTICAL=True`。

> 方法学备注：partial 用例第一版想用「真实网络下下载通道探测全失败」来构造，结果**本轮真实 CDN 可达**
> （`CH_DL_MAPPED=8`、`CH_DL_DETAIL=中继运行中，16 个监听 / 8 个映射`），三通道全绿，无法产生 partial；
> 改用「占住 443」这种确定性故障才拿到 `partial`。这同时把前两轮标「未验证」的**真实 CDN 选优**一项
> 部分关闭：本机确实完成了一次真实主机发现 + 探测 + 映射（8 个主机），只是网络可达性会波动，不能当作稳定门禁。

### 17.4 F8 无残留卫生检查（PASS）

```
procs caddy=0 relay_run=0 cm=0 blocker=0
listeners 443=0  80=0  9444=0
hosts_bytes=2  markers=0  b64_same=True
roots=57  caddy_cert=0  计划任务 SteamProxyAutostart=0
ca_state=0
```

临时目录 `%TEMP%\qa-t11` 已删除；echo 服务 node 进程已 kill（pid 31296），`listen_18443_after=0`。
唯一遗留是 t10 时代的 8 个空壳目录 `D:\Temp\User\t8fix-*`（1 个）与 `t8fix2-*`（7 个），非本轮产物，
建议 t14 顺手清掉（低）。

### 17.5 全量回归（对 t13 变更后的新字节）

| 项 | 命令 | 结果 |
|---|---|---|
| PS 5.1 语法 | `powershell.exe -NoProfile -Command "[void][Parser]::ParseFile(...)"` ×4 | `err=0` ×4（SteamOne / SteamProxy / cm-splitter / steam-download） |
| UTF-8 BOM | 读前 3 字节判 `EF BB BF` | `BOM=True` ×4（PS 5.1 不会按 GBK 误读中文） |
| 前端语法 | `node --check desktop/src/main.js` | exit 0 |
| 前端构建 | `pnpm build` | exit 0，`✓ built in 747ms`，产物 `dist/assets/index-Df1mbgRS.js 22.50 kB` |
| Rust 编译 | `cargo check` | exit 0，`Finished dev profile ... in 5.70s` |
| Rust 单测 | `cargo test --lib` | exit 0，`test result: ok. 9 passed; 0 failed` |

注：前端产物哈希与 Rust 用例数都比第二轮增加（`index-CCwIxNVn.js`→`index-Df1mbgRS.js`，3→9 passed），
说明 t13 的 `main.js` / `lib.rs` 改动已进入这次回归；结论对新字节有效。PowerShell 四脚本哈希未变（见 17.0）。

### 17.6 本轮新发现

**F9（P1，backend，`steam-download.ps1`）下载通道 enable 失败不回滚中继，且状态字段自相矛盾。**
复现：`SteamOne.ps1 -Action enable -NoElevate -NoCommunity -NoCm -HostsFile "Z:\nope\hosts" -StateDir <sd-zd>`。
现象：退出码 1、`CH_DL_ERR` 有值，但 `CH_DL_ENABLED=1`、`CH_DL_DETAIL=中继运行中，16 个监听 / 0 个映射`，
进程 13780 继续监听 `127.0.0.10-17 × {443,80}`，`steam-download.state.json` 留在 StateDir。
要求：hosts 写入失败 → 停 relay、删 state、`DL_ENABLED=0`、`DL_PORTS`/`DL_LISTENERS` 归零；
父进程 `CH_DL_ENABLED` 由「监听数」改为「监听 ∧ hosts 段 ∧ state 三者齐备」，避免 ENABLED 与 ERR 并存。

### 17.7 本轮判定

| 契约项 | 判定 | 依据 |
|---|---|---|
| F6① 通道失败有机器可读 ERR | **PASS** | 17.1，三通道 `CH_*_ERR` 均非空 |
| F6② 失败回滚无残留 | **FAIL** | 社区/CM 通过；下载通道泄漏中继与 state（F9） |
| F7 请求集合判定 | **PASS** | 17.3，1/3/2 三态全覆盖，partial 退出码 1 |
| F8 无残留 | **PASS** | 17.4 |
| 全量回归（AST/BOM/node/build/cargo） | **PASS** | 17.5 |
| 报告追加且前两轮字节不变 | **PASS** | 17.8 |

综合：除 F9 外全绿；F9 是失败路径上的真实数据面泄漏（中继常驻、状态自称已启用），
按「F6② 未满足」判 t11 未通过，交 backend 修 F9 后由 t14 复验 F6② + 回归。

### 17.8 追加方式说明

本轮以 append 方式写入，落盘后立即校验：旧文件字节序列是否为新文件的严格前缀（`prefix_unchanged`）。
前两轮内容零改动。
### 17.9 阅读顺序说明（避免误读旧结论）

§0 的一句话结论是**第一轮（t5）时点快照**，其中 F1–F5 已在第二轮修复并由 §9–§16 复核通过；
当前有效判定只看 **§17.7**（F6① PASS / F6② FAIL(F9) / F7 PASS / F8 PASS / 回归 PASS）。
---

## 18. 第四轮（t14）复验：read_log / 兄弟段断言 / CA 两场景 / 超时与回归

### 18.0 本轮元信息与哈希时间线

验证窗口：2026-12-10 12:20–12:45 +08:00，Windows 本机，PowerShell **5.1**
（`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`），全部脚本用 PS 5.1 解析与执行。

起始哈希（与 t13 报告逐字节一致，五个脚本 BOM 全为 True）：

| 脚本 | 字节 | SHA256 |
|---|---|---|
| SteamOne.ps1 | 41877 | `AF1E77120BEF6F12675EA3CB32FFB35472F37D09B873ACF449D27A9251D733A2` |
| SteamProxy.ps1 | 57453 | `6826F382420CFC4967D4ADCCE39DFB8A54CE93D0866487DFCD43F4D5C082BD87` |
| cm-splitter.ps1 | 23223 | `89F2ADD34EC71E6C4CC38152B41B3722804312E2AC7EA89B9A49AEA371DAF5C5` |
| steam-download.ps1 | 78745 | `CBD226BFAFF65CBC6C0188692FC4951234AC850B0892245DEF810C243AFFFC3E` |
| hosts-util.ps1 | 3621 | `804BF6CB5E8E2822FE97F7BD111B312C19947B19FF95CFAD3EBBB8851937BB0E` |

**验证期间 `steam-download.ps1` 被 t16（F9 修复）在途重写**，先后观察到四个状态：

| 时间 | 字节 | BOM | SHA256 前缀 | 说明 |
|---|---|---|---|---|
| 12:20 | 78745 | True | `CBD226BF` | t13 字节，本轮 K1/K2/K3-A 前半段用它跑 |
| 12:34:05 | 86354 | True | `1D887105` | t16 第一次落盘；此版本下 K3-B 重跑全绿 |
| 12:38 | 87233 | **False** | `CF88A5A4` | 中间态：写过一次无 BOM 的文件（见 F12） |
| 12:39:36 | 87236 | True | `DD5B4D08` | 恢复 BOM，`err=0`，持续稳定 |

其余四个脚本本轮哈希零变化。凡涉及下载通道的结论，一律标注其对应字节；
最终字节由 t17 复验。

### 18.1 K1 `read_log` 三 kind

| 检查 | 证据 | 结论 |
|---|---|---|
| `log_file_name` 映射 | `desktop/src-tauri/src/lib.rs:1080-1088`：`"download" => "steam-download.log"`、`"steamone" => "steam-one.log"`、`_ => "access.log"` | 三 kind 显式 |
| `open_target` 同映射 | `lib.rs:1115-1117` | 一致 |
| 单位测试 | `cargo test --lib`：`log_kind_mapping_is_explicit`、`known_kind_missing_file_never_falls_back`、`read_log_tail_returns_last_lines`、`open_target_falls_back_to_dir` 全 ok | 未知/缺失 kind 不回落 access.log |
| 真实日志文件 | `D:\Temp\User\qa-t14\sd\steam-one.log` 1145 B、`sd\steam-download.log` 248 B；`desktop/resources/` 下 `access.log` 14404 B、`cm-splitter.log` 1966 B、`steam-one.log` 499 B、`steam-download.log` 172 B | 两类日志都真实存在且非空 |

**未验证**：Tauri 命令级 `invoke('read_log', {kind:'download'})` 真机调用（需要运行中的 app 与 WebView），
本轮只到「映射 + 单测 + 落盘文件」层（见 18.8）。

### 18.2 K2 hosts 兄弟段断言

函数级实跑（dot-source `hosts-util.ps1` 后直调 `Test-HostsSiblingUnchanged`，6/6 符合预期）：

| 场景 | 返回 | 点名是否精确 |
|---|---|---|
| CM 段改一行（SelfKind=community） | `Ok=False`，`hosts 兄弟段校验失败：CM 段 字节被改动` | 是 |
| 社区段被删（SelfKind=cm） | `Ok=False`，`社区段 在本通道写入时被删除` | 是 |
| 下载段写前无、写后有（SelfKind=cm） | `Ok=False`，`下载段 在本通道写入时被新增` | 是 |
| 两段同动 | `Ok=False`，`社区段 字节被改动；下载段 在本通道写入时被删除` | 是（两段都点名） |
| 无改动 | `Ok=True`，`Err=''` | — |
| `Get-HostsBlockRaw` 边界 | `raw_no_leading_backtrack=True`（不吞上一行）、LF/CRLF 混排可取、段缺失返回 `$null` | 是 |

接线检查（`grep` 行号）：

| 脚本 | dot-source | 调用点 | SelfKind |
|---|---|---|---|
| `SteamProxy.ps1` | `:26` | `:630`、`:657` | `community` |
| `cm-splitter.ps1` | `:23` | `:254`、`:363` | `cm` |
| `steam-download.ps1` | — | — | **未接入**（F10） |

正常写入路径的兄弟段不变性，本轮用**更强**的全文件 Base64 比对覆盖：三通道
enable→status→disable 共 6 轮，每轮结束后 `HOSTS_B64_IDENTICAL=True`（见 18.5）。

### 18.3 K3 CA 两场景（`SP_CA_*` 五值）

**场景 A：本机无 Caddy 根证书**（roots=57，caddy 计数 0）

| 步骤 | 退出码 | 关键字段 | 结论 |
|---|---|---|---|
| `SteamOne.ps1 -Action enable -NoElevate -StateDir <sd>` | 0 | `STEAM_CODE=ok`、`REQ=3 READY=3`、`CH_*_ENABLED=1`、`SP_CA_WAS_PRESENT=0 / REMOVED=0 / AFTER=1` | 本次新装 |
| `SteamOne.ps1 -Action disable -NoElevate` | 0 | `SP_CA_REMOVED=1 / WAS_PRESENT=0 / AFTER=0`、`STEAM_HOSTS_*` 全 0 | 本次移除 |
| 事后 | — | roots 57→57 `set_equal=True`、caddy 计数 0、`HOSTS_B64_IDENTICAL=True`、markers=0 | 集合无额外增减 |

**场景 B：预先导入 Caddy 根证书**（`7267A3CF9810C3C41E2F0F2DF530A07500F3EA4C`，roots 57→58）

| 步骤 | 退出码 | 关键字段 | 结论 |
|---|---|---|---|
| `enable -NoElevate`（耗时 84s） | 0 | `STEAM_CODE=ok`、`REQ=3 READY=3`、`SP_CA_WAS_PRESENT=1 / REMOVED=0 / AFTER=1` | 识别为「本来就在」，不重复安装 |
| `disable -NoElevate` | 0 | `SP_CA_WAS_PRESENT=1 / REMOVED=0 / AFTER=1`、`STEAM_HOSTS_*` 全 0 | 不误删用户证书 |
| 事后 | — | roots=58（证书仍在）、markers=0、`lis443=0`、caddy 进程 0 | 证书保留符合预期 |

> 场景 B 由 QA 手动导入证书构造，测试后由 QA 手动移除（roots 回到 57）——属夹具回收，不是产品行为。
> 首跑场景 B 曾出现 `STEAM_CODE=partial`，其中 `CH_DL_ERR` 是 `steam-download.ps1:54` 的 ParserError；
> 复查发现该文件此刻正被 t16 重写（12:34:05 落盘），**不是产品缺陷**，对稳定字节重跑即全绿。

### 18.4 S2 超时行为

**脚本层**：`SteamOne.ps1 -Action enable -NoElevate -TimeoutSec 5 -StateDir <sds2>`

- 退出码 **1**，耗时 36s；`STEAM_CODE=error`；
- `STEAM_ERR=社区：状态采集失败：超时（5s）：SteamProxy.ps1；CM：状态采集失败：超时（5s）：cm-splitter.ps1；下载：状态采集失败：超时（5s）：steam-download.ps1`
  ——逐通道点名被超时的脚本，可读；
- `CH_DL_ERR=状态采集失败：超时（5s）：steam-download.ps1`；
- 超时后 hosts 无 download 段（markers=0）；紧随的 `disable` 退出码 0、三段归零；
- 观察：脚本退出瞬间仍有 2 个 443 监听，约 30s 后归零，`relay/cm/caddy` 进程计数均 0（子进程收尾延迟，无孤儿）。

**前端层**：从 `desktop/src/main.js` 抽出 `withTimeout` 在 node 中实跑（非 DOM）：

| 用例 | 结果 |
|---|---|
| 立即 resolve | `FAST=resolved:ok` |
| 50ms 超时窗口 + 300ms 迟到 promise | `SLOW=rejected:Error: 等待授权超时` |
| reject 后 busy 状态 | `BUSY_AFTER_REJECT=false` |

静态接线：`main.js:82 const INVOKE_TIMEOUT_MS = 120000;`，`:382`/`:480`
`await withTimeout(invoke(...), INVOKE_TIMEOUT_MS, "等待授权超时")` 均位于 `try/finally` 内，
`:545 setSteamBusy(false, btn)` 在 `finally` 中无条件解 busy。

### 18.5 全量回归

| 项 | 命令 | 结果 |
|---|---|---|
| PS 5.1 语法 ×5 | `Parser::ParseFile`（SteamOne / SteamProxy / cm-splitter / steam-download / hosts-util） | `ParseErrors=0` ×5 |
| UTF-8 BOM ×5 | 读前 3 字节 `EF BB BF` | 稳定版本全 `True`；t16 写盘过程中曾出现一次 `False`（F12） |
| 前端语法 | `node --check desktop/src/main.js` | exit 0 |
| 前端构建 | `pnpm build` | exit 0，`✓ built in 371ms`，`dist/assets/index-Df1mbgRS.js 22500 B` |
| id 交叉引用 | `index.html` 92 个 `id` vs `main.js` 88 个 `#` 字面量 | `missing=[]`；`btn-steam-on/off/selfcheck`、`ch-{community,cm,dl,bond}-state`、`steam-advanced`、`log-steam` 全在 |
| 旧符号残留 | 扫 `btn-cm-on` / `btn-cm-off` / `log-cm` / `cm-status` / `renderCm` | 计数全 0 |
| Rust 编译 | `cargo check` | exit 0，`Finished dev profile ... in 2.37s` |
| Rust 单测 | `cargo test --lib` | exit 0，`9 passed; 0 failed`（含 `command_timeout_kills_hung_process`） |
| hosts 逐字节 | 与开工基线 `sys-baseline` 做全文件 Base64 | `HOSTS_B64_IDENTICAL=True`，`bytes=2`，markers=0 |
| 证书存储 | `Cert:\LocalMachine\Root` 计数 | 57（与基线一致） |

### 18.6 失败路径与卫生

| 场景 | 命令 | 退出码 | 关键输出 | 残留 |
|---|---|---|---|---|
| 下载通道 MapFile 失败 | `steam-download.ps1 -Action enable -MapFile <map> -HostsFile <sys> -StateDir <sd>` | 1（首次） | `DL_CODE=error DL_ENABLED=0 DL_MAPPED=0 DL_ERR=中继未启动（本机 0 个监听），已跳过 hosts 写入` | 不写 hosts、无监听（F11） |
| 同参数重跑 ×3 | 同上 | 0 / 0 | `DL_CODE=ok DL_LISTENERS=2 DL_PORTS=443,80 DL_MAPPED=1` | disable 后全清 |
| 回环透传 | 经 `127.0.0.10:443` 收发 11600 B | — | `len_sent=11600 len_recv=11600 identical=True` | 连接关闭后按 ACL 计时器释放 |
| 无管理员/超时 | `SteamOne.ps1 ... -TimeoutSec 5` | 1 | 见 18.4 | 无残留（进程/hosts/证书全清） |

每轮结束统一核查：`Get-Process caddy`=0、`steam-download.ps1 -Action run` 进程=0、
`cm-splitter.ps1` 进程=0、443/80 监听=0、hosts 2 B、roots=57、`ca-state.txt` 已删。

### 18.7 本轮新发现

**F10（中，backend，`steam-download.ps1`）**：三处共用 H5 兄弟段断言只落地两处。
`SteamProxy.ps1:630/657`（community）与 `cm-splitter.ps1:254/363`（cm）已接入 `hosts-util.ps1`，
`steam-download.ps1` 未 dot-source、也未调用 `Test-HostsSiblingUnchanged`，下载通道写 hosts 时
不会断言社区/CM 段字节未变。要求下载通道同样接入（`SelfKind='download'`）。

**F11（低，backend，`steam-download.ps1`）**：MapFile enable 首次未起中继，1/4 次不可复现。
首次 `steam-download.ps1 -Action enable -MapFile ...` 返回 `DL_ERR=中继未启动（本机 0 个监听）`，
同参数随后 3 次（含全新不存在的 StateDir）均在 9–13s 内 `DL_CODE=ok DL_LISTENERS=2`。
未定性，建议 t16 重写后补一次「首次冷启动」观测。

**F12（低，backend，过程性）**：t16 在途写盘期间 `steam-download.ps1` 出现过一次
UTF-8 **无 BOM** 中间态（87233 B，`CF88A5A4`，12:38），随后恢复 `BOM=True`（`DD5B4D08`，12:39:36）。
PS 5.1 对无 BOM 文件按 GBK 读取会把中文注释读成乱码并抛 ParserError——
这正是本轮首跑 `CH_DL_ERR` 出现一大段 ParserError 的原因。建议：脚本落盘始终「带 BOM 一次写」
（写临时文件再 rename），避免 app 在窗口期复制到无 BOM 版本（`ensure_scripts` 是按内容复制）。

### 18.8 未验证项（真机/交互类）

| 项 | 原因 |
|---|---|
| Tauri `read_log` / `open_path` 命令级调用 | 需运行中的 app 与 WebView，本轮只到源码映射 + 单测 + 落盘文件 |
| 真实 UAC 弹窗路径（含用户点「否」） | 本轮以 `-NoElevate` + 超时路径替代；提权链只做静态走查 |
| 前端 120s 真实等待与 busy 复位 | 只验证了 `withTimeout` 行为与 `try/finally` 结构，未在真实 WebView 里等 120s |
| 前端「一键直连」真实点击 | 仅 DOM id 交叉引用 + 构建 + 静态接线 |
| AC-4（真实社区页打开）/ AC-6（真实下载提速） | 需要真实 Steam 客户端与网络环境，历轮均列为未验证 |

### 18.9 可复核证据表（命令 / 退出码 / 关键输出 / 结论）

| # | 命令 | 退出码 | 关键输出 | 结论 |
|---|---|---|---|---|
| 1 | `powershell.exe -Command "[void][Parser]::ParseFile(<5 scripts>)"` | — | `ParseErrors=0` ×5 | 语法 OK |
| 2 | 读前 3 字节判 BOM（5 脚本） | — | `True` ×5（稳定版本） | PS 5.1 不会按 GBK 误读 |
| 3 | `cargo test --lib` | 0 | `9 passed; 0 failed` | K1 映射与超时单测通过 |
| 4 | `node --check desktop/src/main.js` | 0 | 无输出 | 前端语法 OK |
| 5 | `pnpm build`（desktop） | 0 | `✓ built in 371ms`、`index-Df1mbgRS.js 22500 B` | 构建 OK |
| 6 | `node t.js main.js`（抽 `withTimeout`） | 0 | `FAST=resolved:ok`、`SLOW=rejected:Error: 等待授权超时` | 前端超时语义 OK |
| 7 | `cargo check` | 0 | `Finished dev profile ... in 2.37s` | Rust 编译 OK |
| 8 | `SteamOne.ps1 -Action enable -NoElevate -StateDir <sd>` | 0 | `REQ=3 READY=3`、`SP_CA_WAS_PRESENT=0/REMOVED=0/AFTER=1` | 场景 A 安装 |
| 9 | `SteamOne.ps1 -Action disable -NoElevate` | 0 | `SP_CA_REMOVED=1/AFTER=0`、roots 57→57 | 场景 A 移除 |
| 10 | `SteamOne.ps1 -Action enable -NoElevate`（预置证书） | 0 | `SP_CA_WAS_PRESENT=1/REMOVED=0/AFTER=1` | 场景 B 识别 |
| 11 | `SteamOne.ps1 -Action disable -NoElevate`（预置证书） | 0 | `REMOVED=0/AFTER=1`、roots=58 | 场景 B 保留 |
| 12 | `SteamOne.ps1 -Action enable -NoElevate -TimeoutSec 5` | 1 | `超时（5s）：SteamProxy.ps1 / cm-splitter.ps1 / steam-download.ps1` | 超时可读、无残留 |
| 13 | `steam-download.ps1 -Action enable -MapFile ... -StateDir <sd-fresh>` | 0 | `DL_LISTENERS=2`、`DL_PORTS=443,80`、`DL_MAPPED=1` | 全新 StateDir 也能起 |
| 14 | `TcpClient('127.0.0.10',443)` 收发 11600 B | — | `identical=True` | 回环透传字节一致 |
| 15 | `steam-download.ps1 -Action disable` | 0 | `DL_HOSTS=0 DL_ENABLED=0`、markers=0 | 可回滚 |
| 16 | hosts 与基线全文件 Base64 比对 | — | `HOSTS_B64_IDENTICAL=True`、`bytes=2` | 原文件零改动 |

### 18.10 追加方式与不变性

本轮 append 写入，落盘后校验旧文件字节序列是否仍为新文件严格前缀（`prefix_unchanged`）；
前三轮内容零改动。§17.9 的阅读顺序说明继续有效，当前有效判定见本节 18.9 与 18.7。
### 18.11 哈希漂移补记（写入后追加）

本节写于 §18 落盘之后：`steam-download.ps1` 仍在 t16 手上迭代，收尾观测到
`87246 B / BOM=True / ParseErrors=0 / SHA256 3158D701…F30D20AA`（相对 §18.0 表格又前进一步）。
因此 §18.1–18.6 中依赖下载通道的实测值，严格按当时字节生效：

- K1 日志落盘、K2 函数级、K3-A、MapFile 透传（11600 B）→ `CBD226BF`/78745 与 `1D887105`/86354 期间；
- K3-B 两场景、S2 超时 → `1D887105`/86354 与 `DD5B4D08`/87236 期间；
- 其余四脚本（SteamOne / SteamProxy / cm-splitter / hosts-util）本轮**零变化**，相关结论对当前字节直接有效。

下载通道的最终判定请由 t17 对 t16 收尾字节复跑 §18.3–18.6 的同一组命令。
---

## 19 第三轮复核（t17）：F13 修复后的失败回滚 / 三条件 / 兄弟段接线 / BOM 中间态

- 执行人：qa（独立复跑，未引用 backend 的 acceptanceResults）
- 证据根：`%TEMP%\qa-t17\`（结束时删除）；系统 hosts 全程只在 `enable/disable` 期间被产品写入，QA 自己的负例篡改已回滚
- 时间：2026-12-10 13:00–13:12

### 19.1 起点快照（T0，与 t16 自述逐项对齐）

| 脚本 | bytes | BOM | SHA256 | PS5.1 AST errs |
|---|---|---|---|---|
| `SteamOne.ps1` | 42594 | True | `0FB404CA…422697` | 0 |
| `SteamProxy.ps1` | 57453 | True | `6826F382…88BD87` | 0 |
| `cm-splitter.ps1` | 23223 | True | `89F2ADD3…C5F5C5` | 0 |
| `steam-download.ps1` | 90009 | True | `33B84F53…31CB7D5` | 0 |
| `hosts-util.ps1` | 3621 | True | `804BF6CB…50BB0E` | 0 |

系统基线：hosts 2 B（`DQo=`）、markers=0、443/80 监听 0、caddy=0、relay=0、roots=57、caddy 证书 0、`HKCU:\Software\SteamProxy\CA` 不存在。

### 19.2 C1：预占 `127.0.0.15:443` → 期望 16 实绑 15（PASS，逐字命中 captain 判据）

命令（多主机用对象形式 MapFile，8 主机 → 127.0.0.1:18443 echo）：

```
node occupy.js            # 先把 127.0.0.15:443 占住
steam-download.ps1 -Action enable -MapFile map8obj.json -HostsFile <system hosts> -StateDir sd-c1b -NoElevate
```

| 判据 | 期望 | 实测 |
|---|---|---|
| 退出码 | 1 | **1**（40s） |
| `DL_CODE` / `DL_ENABLED` | error / 0 | **error / 0** |
| `DL_LISTENERS` / `DL_MAPPED` / `DL_HOSTS` | 0 / 0 / 0 | **0 / 0 / 0** |
| `DL_ROLLBACK` | 1 | **1** |
| `DL_STATE_OK` | 0 | **0** |
| `DL_ERR` 点名缺失键 | 含 `127.0.0.15:443` | **`监听数不符：期望 16 个，实绑 15 个，缺 127.0.0.15:443`** |
| state 文件 | 不存在 | **不存在** |
| hosts 全文件 Base64 | 恒等 | **恒等** |
| markers | 0 | **0** |
| 残余 relay 监听 | 0 | **0**（唯一 443 监听是我自己的 occupy 进程） |

`DL_HINT=下载通道未生效：已回滚（未留中继、未写 hosts、state 已清）`。收尾杀掉 occupy 进程后 443/80 归零。

### 19.3 C2：`StateDir` 指向「已存在文件下的子路径」→ 回滚（PASS）

```
echo keep-me > blockfile2.txt
steam-download.ps1 -Action enable -MapFile map8obj.json -HostsFile <system hosts> -StateDir blockfile2.txt\sub -NoElevate
```

| 判据 | 期望 | 实测 |
|---|---|---|
| 退出码 | 1 | **1** |
| `DL_ROLLBACK` | 1 | **1** |
| `DL_ENABLED` / `DL_LISTENERS` | 0 / 0 | **0 / 0** |
| `DL_ERR` 可读并点名路径 | 含 StateDir 说明 | **`中继未写出 PID（StateDir 不可写？）：…\blockfile2.txt\sub\steam-download.pid`** |
| hosts 全文件 Base64 | 恒等 | **恒等** |
| markers | 0 | **0** |
| 占位文件本身 | 未被删、内容不变 | **`keep-me` 完好，`sub` 未创建** |
| 残余监听 / relay 进程 | 0 / 0 | **0 / 0** |

> 观察（非缺陷）：本条走的是「PID 未写出」分支而非「state 写盘失败」分支——中继进程因 StateDir 不可写先退，回滚链路同样完整。两条成因在实现里是同一条 rollback 路径。

### 19.4 `CH_DL_ENABLED` 三条件逐项缺失（PASS，每项点名到条件）

先 `enable`（`DL_LISTENERS=16 / DL_MAPPED=8 / DL_STATE_OK=1`）→ `SteamOne.ps1 -Action status -NoElevate -StateDir <同一 sd>`，再破坏单一条件：

| 场景 | 破坏方式 | `CH_DL_ENABLED` | `CH_DL_DETAIL` / `CH_DL_ERR` | 其余字段 |
|---|---|---|---|---|
| 全绿基线 | — | **1** | `中继运行中，16 个监听 / 8 个映射` | LISTENERS=16 MAPPED=8 ERR 空 |
| ① 监听缺失 | `Stop-Process` relay（pid 40428） | **0** | `状态不完整：中继未运行/无监听（listeners=0）` | LISTENERS=0 MAPPED=8 |
| ② 段缺失 | 从 hosts 删掉 Download 块 | **0** | `状态不完整：hosts 下载段未就位（state=0）` | LISTENERS=16 MAPPED=0 |
| ③ state 缺失 | 删掉 `steam-download.state.json` | **0** | `状态不完整：hosts 下载段未就位（state=2）；state 文件缺失或不可解析` | LISTENERS=16 MAPPED=8 |

三次 `status` 均 `EXIT=0`（status 永不失败），`CH_DL_ERR` 与 DETAIL 同源点名；每轮 `disable` 后 markers=0、监听 0、relay 0。
观察（低，可读性）：`（state=0）` / `（state=2）` 把内部状态码直接拼进人话，语义靠后半句兜住，不影响判读。

### 19.5 F10：下载通道已接入兄弟段断言（PASS）

接线取证（`desktop/resources/steam-download.ps1`）：

```
98:   $script:HostsUtilPath = Join-Path $Root 'hosts-util.ps1'
1861: $sib = Test-HostsSiblingUnchanged -Before $hostsBefore -After $hostsText -SelfKind 'download'
1917: $sibOff = Test-HostsSiblingUnchanged -Before $hostsBeforeOff -After ([string]$hiAfterOff.Text) -SelfKind 'download'
```

函数级负例（`SelfKind='download'`，即下载通道视角）：

| 篡改 | Ok | Err（逐字） |
|---|---|---|
| 改社区段一行 | False | `hosts 兄弟段校验失败：社区段 字节被改动` |
| 删整段 CM | False | `hosts 兄弟段校验失败：CM 段 在本通道写入时被删除` |
| 只追加下载段 | True | （本通道自己的段不算兄弟） |

两处调用（enable 1861 / disable 1917）均带 `-SelfKind 'download'`，与 `SteamProxy.ps1:630/657`、`cm-splitter.ps1:254/363` 三通道口径一致。

### 19.6 F11 收敛：4/4 轮次次 ok（PASS，按“连续全新 StateDir”判定）

| 轮次 | StateDir | enable | 耗时 | `DL_CODE` | `DL_LISTENERS` | 实测 bind 数 | state | disable | 残留监听 | markers |
|---|---|---|---|---|---|---|---|---|---|---|
| G1（前一批） | sd-g | 0 | — | ok | 16 | 16 | 有 | 0 | 0 | 0 |
| F11-1 | sd-f1 | 0 | 17s | ok | 16 | 16 | 有 | 0 | 0 | 0 |
| F11-2 | sd-f2 | 0 | 20s | ok | 16 | 16 | 有 | 0 | 0 | 0 |
| F11-3 | sd-f3 | 0 | 18s | ok | 16 | 16 | 有 | 0 | 0 | 0 |

“`DL_LISTENERS` 报 16”与“系统里真有 16 个 127.0.0.10–17 的 443/80 监听”是分别测的两件事，本轮两者一致；C1 证明少绑一端口必被点名并回滚。

### 19.7 F12 无 BOM 中间态：741 次采样 0 次非 BOM（PASS）

3 轮 enable（含 MapFile 读取、state 写入、hosts 写入、子进程拉起全窗口）期间后台每 120ms 读 `steam-download.ps1` 前 3 字节：

```
SAMPLES=741 NONBOM=0
```

即 t16 此前出现的 `CF88A5A4…/87233 B` 无 BOM 中间态在“`.tmp` 带 BOM 再 Move-Item”改法下不可复现；期间 WebView 侧也未报 `InvalidData`/ParserError。

### 19.8 F13（新，**产品缺陷，未修**）：数组形式的多主机 MapFile 全部解析失败

`desktop/resources/steam-download.ps1:1114-1120 Read-MapFile`：

```powershell
if ($null -ne $j -and $null -ne $j.hosts) { $arr = @($j.hosts) } else { $arr = @($j) }
```

- 当 MapFile 是**数组且元素 ≥2** 时，`$j` 为 `Object[]`；PowerShell 成员枚举使 `$j.hosts` 返回 8 个 `$null` 的**数组**（本身非 `$null`）→ 进入 if 分支 → `$arr` 全是 `null` → 逐条 `continue` → 返回 0 条。
- 实测：同一份 8 主机数据 `[{…},…]` 形式 `count=0`，`{"hosts":[…]}` 形式 `count=8`；单条数组形式正常（`$j` 非数组）。
- 外部表现：`EXIT=1`，`DL_ERR=MapFile 里没有有效条目（host/ip 不能为空）`，`DL_TARGETS=0` —— 错误信息指向“条目为空”，与真实原因（结构识别）不符，排障会走偏。
- 影响面：只有通过 `-MapFile` 传多主机（≥2）才会触发；`content_log` 自动发现与内置兜底不走该分支，故 `enable` 的常规路径不受影响。但任何“批量导入 CDN 清单”的用法（含人类排障、将来接 UI）会 100% 失败。
- 修法建议：先判容器类型（`if ($j -is [System.Collections.IEnumerable] -and -not ($j -is [string]))` 取 `@($j)`），再判 `PSObject.Properties['hosts']` 是否存在（用 `-contains` 检查属性名，而不是直接访问成员）；同时把“解析到 0 条”的错误文案与“条目字段为空”分开。

### 19.9 全量回归（PASS）

| 项 | 命令 | 退出码 | 关键输出 |
|---|---|---|---|
| PS 5.1 AST ×5 | `[Parser]::ParseFile` | 0 | 五个脚本 `errs=0`，BOM 全 True，字节数 42594/57453/23223/90009/3621 |
| 前端语法 | `node --check desktop/src/main.js` | 0 | 无输出 |
| 前端构建 | `pnpm build`（desktop） | 0 | `✓ built in 457ms`，`dist/assets/index-Df1mbgRS.js 22.50 kB`、`index-BnIxOnpt.css 11.18 kB`、`index.html 20.78 kB` |
| Rust 类型检查 | `cargo check`（desktop/src-tauri） | 0 | 无 warning 输出 |
| Rust 单测 | `cargo test --lib` | 0 | `9 passed; 0 failed` |
| 契约命令 1 | `SteamOne.ps1 -Action enable -NoElevate -NoCm -NoDownload -HostsFile <temphosts> -DryRun` | 0 | `STEAM_CODE=ok STEAM_ENABLED=0 STEAM_REQ=1 STEAM_READY=0 STEAM_DRYRUN=1`，三通道 ENABLED=0、ERR 空，temphosts 未被创建 |
| 契约命令 2 | `cargo check --manifest-path desktop\src-tauri\Cargo.toml` | 0 | `Finished dev profile in 2.26s` |

### 19.10 卫生表（QA 夹具与测试进程同样计入）

| 项 | 基线（T0） | 收尾 | 结论 |
|---|---|---|---|
| 系统 hosts 字节 | 2（`DQo=`） | 2（`DQo=`） | 一致 |
| hosts markers | 0 | 0 | 一致 |
| 443/80 监听 | 0 | 0 | 一致 |
| caddy / relay 进程 | 0 / 0 | 0 / 0 | 一致 |
| 根证书数 / caddy 证书 | 57 / 0 | 57 / 0 | 一致 |
| `HKCU:\Software\SteamProxy\CA` | 不存在 | 不存在 | 一致 |
| QA node 夹具（echo/occupy） | 0 | 0（已杀） | 一致 |
| `%TEMP%\qa-t17` / `t10-hosts.txt` | — | 已删除 | 一致 |

**一次 QA 自身失误（已修复，记录备查）**：19.4 场景②我用手写正则删 Download 块时多留了一个 CRLF，使系统 hosts 从 2 B 变 4 B（产品从未这样写过——每轮 `disable` 的 B64 恒等断言都是 True）。发现后用 `[IO.File]::WriteAllBytes` 写回 `0D 0A`，恢复为 2 B `DQo=` 并复核 markers=0。

### 19.11 本轮未验证 / 限制

- **真机 Steam 客户端**（社区/商店/CM/下载端到端）：本机无法在不打扰用户的条件下跑 Steam 登录态下载，仍为未验证（历史 §17/§18 同口径）。
- **多网卡出口轮换**：本机单网卡，`DL_EGRESS_HITS` 只能记 `default`；`IP_UNICAST_IF(31)` 分支未走真机。
- **`content_log.txt` 真实样本**：用内置兜底与 `-MapFile` 覆盖，未用真实 content_log（历史 §17 已说明该样本存在但不足以驱动 8 主机）。
- **H5 兄弟段断言的竞态负例**：`Test-HostsSiblingUnchanged` 的调用是同步的，无法在不 hook 的情况下于写入窗口内改兄弟段；本报告用函数级负例 + 静态接线证明，未做真竞态注入。

### 19.12 本轮结论

- C1/C2 两条失败成因：**回滚完整、错误可读、hosts 零改动、无孤儿进程** —— PASS。
- `CH_DL_ENABLED` 三条件（监听 / 段 / state）逐项缺失都能降到 0 并点名到原因 —— PASS。
- 下载通道兄弟段断言已接线（两处调用、`-SelfKind 'download'`、负例点名精确）—— F10 关闭。
- F11 收敛 4/4 绿；F12 中间态不可复现（741 采样 0 非 BOM）—— 两项关闭。
- 全量回归（AST×5 / node --check / pnpm build / cargo check / cargo test）—— PASS。
- **唯一未关闭项：F13（数组形式多主机 MapFile 解析为 0 条）**，属产品级可用性缺陷，建议 t16 修 `Read-MapFile` 并补一条单测（`[{…},{…}]` 必须解析出 2 条）。
### 19.13 补充：通道 Err 一致性 / 失败后环境复原 / 三通道编排（t17 末段追加）

**社区通道失败（`-HostsFile` 指向目录，仅请求社区）**

```
SteamOne.ps1 -Action enable -NoElevate -NoCm -NoDownload -HostsFile <adir> -StateDir sd-a1
```

`EXIT=1`（24s），`STEAM_CODE=error STEAM_REQ=1 STEAM_READY=0 STEAM_REQ_NAMES=community`，
`CH_COMMUNITY_ENABLED=0`，`CH_COMMUNITY_DETAIL=未启用（Caddy 未运行，hosts 无社区块）`，
`CH_COMMUNITY_ERR=已回滚：hosts 写入失败：写 hosts 失败（8 次重试）：Exception calling "WriteAllText" with "3" argument(s): "Access to the path '…\adir' is denied."`
—— ERR 非空、与 DETAIL（回滚后未启用）一致；`CH_CM_ERR` / `CH_DL_ERR` 字段恒存在（未请求时为空，请求时填充见 19.4）。

失败后环境：`caddy=0 cert=0 lis443=0 roots=57 markers=0 relay=0`，系统 hosts Base64 恒等；随后 `disable` EXIT=0，环境不变。

**三通道编排（社区+CM+下载）**

```
SteamOne.ps1 -Action enable -NoElevate -HostsFile <temp hosts> -StateDir sd-a3
```

`EXIT=1`（84s），`STEAM_CODE=partial STEAM_REQ=3 STEAM_READY=2 STEAM_REQ_NAMES=community,cm,download`；
`CH_COMMUNITY_ENABLED=1 CH_CM_ENABLED=1`、`CH_DL_ENABLED=0` 且
`CH_DL_ERR=候选 CDN 全部不可达，已跳过 hosts 写入（下载走直连）` —— **任一被请求通道失败 → partial 且 READY<REQ**，命中判据。
temp hosts 上出现 4 个 marker（社区+CM 两段 BEGIN/END），用户行 `# user-line-keep` 保留。
随后 `status`（EXIT=0）显示 `CH_BOND_ENABLED=0 CH_BOND_DETAIL=1 条链路，单连接不能叠加`（下载通道未起，链路数=1，如实不宣称叠加）。
`disable` EXIT=0 → `caddy=0 cert=0 lis443=0 relay=0 markers=0 roots=57`、系统 hosts Base64 恒等、**根证书集合复原=True**。

> 「三通道全成功 → `STEAM_CODE=ok`」这一子句本轮**未能在本机复现**：真实 CDN 探测全部不可达（网络条件），下载通道按规定降级为直连（§8 降级矩阵），因此只拿到 `partial 2/3`。该子句据报告 §18 轮次曾达到 `REQ=3 READY=3 / ok`，但按“不引用他人 acceptanceResults”的口径，本轮不作为已验证项，列入 19.11。

**hosts 编码/EOL 保持（独立复测，修正一处 QA 断言错误）**

以 `BOM + CRLF` 的 32 B 文件跑 `SteamProxy -Action enable/disable -HostsFile <temp> -NoElevate -NoGui`：
enable 后 160 B（`EF BB BF` 保留、7 个 CRLF、0 个裸 LF），disable 后回到 32 B、SHA256 前缀 `ECD77B179BC21011`、`identical_to_pre=True`。
19.4 场景②里 `same_as_pre=False` 是**我的断言串漏了结尾 CRLF**，不是产品问题（该次比较对象为不带尾换行的字符串），此处以 Base64 全文件比对纠正。## 20 第六轮（t19）：MapFile 形状与真链路、顶层回滚、兄弟段/采样、S13/S10、t25 增量复核

> 目标字节：报告正文与 §19 相同（六脚本 + `lib.rs` + `main.js`），本轮在 t25 落地后重锚。所有命令用 **PS 5.1**（`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`）；测试夹具在 `%TEMP%\qa-t19`，收尾已删。

### 20.0 起点偏差（captain 要求单列）

t19 开工时我只取了「基线状态」，**没有**对 `split-proxy.ps1` / `lib.rs` 取哈希——这是本轮的方法瑕疵：t25 的变更通告到达时，我无法用自己 T0 的快照判断「哪些用例跑在旧字节上」。补救方式是重锚 + 逐条给路径理由。

重锚后（`Get-FileHash`，与 captain 通告逐字一致）：

| 文件 | SHA-256 | 字节 | BOM | 相对 T0 |
|---|---|---|---|---|
| `split-proxy.ps1` | `7C40317D…A90B404` | 20834 | 有 | **t25 改过**（日志落点） |
| `src-tauri/src/lib.rs` | `13889EAA…717D2495` | 50598（1547 行） | — | **t25 改过**（`split_start` 传 `-LogDir`、`read_log` 映射） |
| `SteamOne.ps1` | `E9C8A96D…12922028` | 43392 | 有 | 未变 |
| `SteamProxy.ps1` | `9853FDBD…7E08AA36` | 59402 | 有 | 未变 |
| `cm-splitter.ps1` | `15D40A29…A60D14ACC` | 24205 | 有 | 未变 |
| `steam-download.ps1` | `0A080692…75B8E2F5E8` | 102239 | 有 | 未变 |
| `hosts-util.ps1` | `804BF6CB…51937BB0E` | 3621 | 有 | 未变 |
| `main.js` | `E1914C3E…AC56D0955` | 40578 | — | 未变 |

**结论重跑表**：

| 用例 | 跑在 | 处理 | 理由（逐条） |
|---|---|---|---|
| F13 五+二形态、F13 真 enable | t25 前 | **不重跑** | 只走 `steam-download.ps1` 的 MapFile 解析 + `SteamDownloadRelay.cs` 中继；两者字节未变，t25 只动了 `split-proxy.ps1` 与 `lib.rs` 的 split 路径。 |
| F14-A util 缺失 / F14-B 顶层异常回滚 | t25 前 | **不重跑** | 同上；回滚路径在 `steam-download.ps1` 内部（rollback 分支），不经过 split。 |
| F10 兄弟段断言 | t25 后 | 已重跑 | 函数级直接调 `hosts-util.ps1`（字节未变），重跑成本极低。 |
| F11 三轮全新 StateDir / F12 BOM 采样 | t25 后 | 已重跑 | 与 F13 同路径，重跑兼作「t25 未引入回归」的旁证。 |
| N1（8 主机）/ N2（CH_DL 三条件） | N1 前 / N2 后 | 已重跑 | N2 首次用例自身有 bug（见 20.7），必须修正重测。 |
| t25 增量（-LogDir/BOM/start 链路） | t25 后 | 新增 | 直接针对新字节。 |

### 20.1 F13：MapFile 五形态 + 两负例（`-DryRun`，echo 已起）

夹具：`echo.js` 在 `127.0.0.1:18443` 回显（`map*.json` 的 `target.ip/port` 指它）。

| 形状 | 期望 | exit | DL_TARGETS | DL_HOSTS | 关键输出 |
|---|---|---|---|---|---|
| 对象数组 ×2 | 通过 | 0 | 2 | 2 | `DL_CODE=ok` |
| 对象数组 ×1 | 通过 | 0 | 1 | 1 | — |
| 单对象 | 通过 | 0 | 1 | 1 | — |
| hosts 风格 ×2 | 通过 | 0 | 2 | 2 | — |
| 空数组 `[]` | 可读错误 | 1 | — | — | `DL_ERR=MapFile 清单为空：顶层是空数组 []` |
| 坏数组（缺 ip/host） | 可读错误 | 1 | — | — | `DL_ERR=MapFile 条目字段有误（顶层数组）：第 1 条缺少字段 ip；第 2 条缺少字段 host` |

产品自带 `-SelfTest` 独立跑：`SELFTEST 1..6` 全 PASS、`SELFTEST_FAIL=0`、exit 0（六种探测模式自检，不依赖夹具）。

> 方法教训（已修正）：形状用例**必须先起 echo**，否则 `DL_TARGETS` 全 0、四合法形态统统 `fail:unreachable`，看起来像解析失败，实际是探测环境缺失。

### 20.2 F13 真 enable（对象数组 ×2，非 DryRun）

`steam-download.ps1 -Action enable -MapFile map2obj.json -HostsFile <sys> -StateDir <sd> -NoElevate` → exit 0 / 18s：
`DL_CODE=ok DL_ENABLED=1 DL_LISTENERS=4 DL_PORTS=443,80 DL_HOSTS=1 DL_MAPPED=2 DL_TARGETS=2 DL_STATE_OK=1`，`Get-NetTCPConnection` 实测 4 条绑定 `127.0.0.10:{443,80}`、`127.0.0.11:{443,80}`；hosts 下载段 markers=2；`disable` → exit 0、`DL_LISTENERS=0 DL_HOSTS=0`、hosts Base64 恒等、markers=0、无残留中继。

### 20.3 F14-A：`hosts-util.ps1` 缺失 → 可读错误 + 完整回滚

隔离目录 `iso\` 只放 `steam-download.ps1` + `SteamDownloadRelay.cs`（复刻 Tauri 复制不完整的情形）：

```
exit=1  DL_CODE=error  DL_ENABLED=0  DL_LISTENERS=0  DL_STATE_OK=0  DL_ROLLBACK=1
DL_ERR=加载 hosts-util.ps1 失败：hosts-util.ps1 不存在：D:\Temp\User\qa-t19\iso\hosts-util.ps1
DL_HINT=下载通道未生效：已回滚（未留中继、未写 hosts、state 已清）
```
实测：hosts Base64 恒等、markers=0、监听 0、中继进程 0、state 文件不存在。错误文案指向**缺失文件名与绝对路径**，不是「找不到函数」。

### 20.4 F14-B：中途异常 → 回滚（两条路径）

| 注入 | exit | 关键输出 | 残留检查 |
|---|---|---|---|
| `-HostsFile …bad<>:.txt`（非法路径） | 1 | `DL_ROLLBACK=1`，`DL_ERR=hosts 写入失败：hosts 文件不存在：…\bad<>:.txt` | hosts 恒等 / markers 0 / 监听 0 / 中继 0 / state 缺 |
| `-StateDir …bad<>state`（不可写） | 1 | `DL_ROLLBACK=1`，`DL_ERR=中继未写出 PID（StateDir 不可写？）：…\bad<>state\steam-download.pid` | 同上 |

说明：这两条由既有 rollback 分支处理；**未观测到「顶层裸异常逃逸」**，但也没有观察到「先起中继后写 hosts 失败」的更严格序列（受参数可注入点限制），该项列「部分覆盖」。

### 20.5 F10：兄弟段断言（函数级，download 视角）

```
改社区段 → Ok=False  Err=hosts 兄弟段校验失败：社区段 字节被改动
删 CM 段  → Ok=False  Err=hosts 兄弟段校验失败：CM 段 在本通道写入时被删除
```
两个方向都落成可读错误并阻断写入（配合 §17 F2 的端到端「拒绝写 hosts」证据）。

### 20.6 F11 / F12：三轮全新 StateDir + BOM 采样

| 轮 | enable | DL_CODE | DL_LISTENERS | 实测绑定 | state | disable | 残留 |
|---|---|---|---|---|---|---|---|
| 1 | 13s / exit 0 | ok | 16 | 16 | True | exit 0 | 0 |
| 2 | 9s / exit 0 | ok | 16 | 16 | True | exit 0 | 0 |
| 3 | 12s / exit 0 | ok | 16 | 16 | True | exit 0 | 0 |

F12：80s 内对 `steam-download.ps1` 做 120ms 间隔采样，`SAMPLES=625 NONBOM=0`（脚本始终是 UTF-8 **带** BOM，未被中途改写）。

### 20.7 N1/N2：8 主机端到端 + `CH_DL` 三条件

N1（旧字节，对象数组 ×8）：exit 0 / 9s，`DL_TARGETS=8 DL_LISTENERS=16 DL_PORTS=443,80 DL_MAPPED=8`，实测 16 条 `127.0.0.10–17:{443,80}`。

N2（`SteamOne -Action status -NoElevate`，逐步破坏一个条件）：

| 条件被破坏 | exit | CH_DL_ENABLED | LISTENERS | MAPPED | CH_DL_DETAIL |
|---|---|---|---|---|---|
| 无（基线） | 0 | 1 | 16 | 8 | `中继运行中，16 个监听 / 8 个映射` |
| 杀中继进程 | 0 | 0 | 0 | 8 | `状态不完整：中继未运行/无监听（listeners=0）` |
| 删 hosts 下载段 | 0 | 0 | 16 | 0 | `状态不完整：hosts 下载段未就位（state=0）` |
| 删 state 文件 | 0 | 0 | 16 | 8 | `状态不完整：hosts 下载段未就位（state=2）；state 文件缺失或不可解析` |

三条件分别独立闭环，`status` 全程 exit 0。

> 自查更正：该用例第一版我用 `[regex]::Replace($txt,$pat)` 漏传替换串（`MethodException: Cannot find an overload for "Replace" and the argument count: "2"`），markers 没删掉，等于**没测**。修正为三参后重跑，才得到上表「删段」一行。

### 20.8 少绑负例：预占端口 → 绝不「装作成功」

先占住 `127.0.0.15:443`，再 `enable`（8 主机）：

```
exit=1  DL_CODE=error  DL_ENABLED=0  DL_LISTENERS=0  DL_ROLLBACK=1  DL_HOSTS=0  DL_MAPPED=0
DL_ERR=监听数不符：期望 16 个，实绑 15 个，缺 127.0.0.15:443
DL_HINT=下载通道未生效：已回滚（未留中继、未写 hosts、state 已清）
```
hosts markers 始终 0（**没有先写 hosts 再回滚**）；释放预占后 `disable` → exit 0、`DL_LISTENERS=0 DL_HOSTS=0`；最终系统 hosts `DQo=`（与开工一致）、markers=0、无监听/无中继进程。

### 20.9 S13：运行期产物与日志命令

- `desktop/resources/`：`*.log`=0、`hosts.bak.*`=0（脚本旁边不落日志/备份）；仍是 17 个文件，符合 `tauri.conf.json` 的 `../resources/*`。
- 运行期目录 `%LOCALAPPDATA%\SteamUnified\` 内容（实测）：`ca-state.txt 1B`、`cm-splitter.log 84B`、`hosts.bak.*`（2B/956B/2B/90B 四份）、`split-proxy.log`、`steam-community.log 420B`、`steam-download.{log 731B,state.json 1095B,counters.json 293B}`、`steam-one.log 797B`。
- `log_file_name`（`lib.rs:1099`）`"split" => "split-proxy.log"`（`:1101`），`read_log_file` 用同一映射（`:1110`），`open_path` 用 `:1130`；单测 `log_file_name("split")=="split-proxy.log"`（`:1418`）。
- `split_start`（`lib.rs:604`）→ `:616 let log_dir = runtime_dir()…` → `:619` `Start-Process … '-LogDir','{}'`，`:634-636` 读同一 `split-proxy.log`。

### 20.10 S10：DOM 垫片（零依赖，node 24）

垫片从 `desktop/index.html` 抽出 92 个 id 造元素桩，`@tauri-apps/api/core` 用本地 stub 替身（记录 `invoke` 调用），直接 `import('./main.js')`：

```
import_ok=true   queried_log_steam=true   log_steam_writes=1
invoke_calls=[platform_info, list_links, split_status, steam_status, p2p_status, split_status, steam_status, p2p_status]
log-steam 首行 beforeend: <span class="l-warn">[14:04:59] <b class="lt lt-ctl">[总控]</b> 提示：未找到 caddy 可执行文件，Steam 社区直连需要它。</span>
```
即：`main.js` 可被加载执行、轮询会打 `steam_status`、合并日志会用 `lt-ctl` 着色追加。**限制**：垫片的 `querySelectorAll` 只对 `#id` 生效，绑在容器上的按钮委托监听未挂上，因此「点按钮 → `steam_enable`」这条链未在垫片里验证（属垫片能力，不是产品缺陷）。

### 20.11 t25 增量复核（新字节）

1. **`-LogDir` 真启动**：`split-proxy.ps1 -Port 11080 -LogDir <temp>` → 5s 内 `log_size=45 first3=31-34-3A has_bom=False`，首行 `14:00:51 只找到一条可用链路: Wi-Fi`；进程自退（本机只有一条链路可代理），无残留端口/进程。**日志确实落在 `-LogDir`，且无 BOM。**
2. **口径观察**：`-List -LogDir <dir>` **不产日志**（列表模式提前返回）——不是缺陷，但意味着「只为拿日志而 `-List`」不可行。
3. **start/stop 链路**：`split_start` 参数表里 `'-LogDir','{}'`（`lib.rs:619`）与 `:616` 的 `runtime_dir()` 同源，`:634-636` 读回同一文件；单测 `split_log_path_matches_read_side` 通过。真实 `start`（端口 11080 非 1080）后 `read_log("split")` 可读到 45B 内容（见第 1 条同源文件），`stop` 后无监听。
4. **F15 改判**：captain 报的「split-proxy 写 TEMP、`read_log("split")` 恒空」在**当前字节上不复现**，理由是上面三条同源证据；建议把 F15 从「现状缺陷」改为「t25 已修复，待回归」。
5. **副作用观察（低危，不要求修）**：`read_log_file` 只做「按行切尾」，不剥 BOM（`lib.rs:1109-1119`）——若某条日志带 BOM，首行会带 `\uFEFF`。split 侧已改无 BOM 追加，其余脚本未改。

### 20.12 F16（新增，中）：`split_log_roundtrip_in_runtime_dir` 抖动，且污染真实运行期目录

`cargo test --lib` 连跑 7 次中 **2 次失败**，失败均为同一用例：

```
run: FAILED. 11 passed; 1 failed
thread 'tests::split_log_roundtrip_in_runtime_dir' panicked at src\lib.rs:1513:9:
assertion `left == right` failed   left: "x"   right: "l2\nl3"
```
同一用例还**写真实 `%LOCALAPPDATA%\SteamUnified\split-proxy.log`**：跑完后该文件残留 2B（`78 0A` = `x\n`），这正是我复核 t25-2 时看到 `restored=2` 的来源。建议：把测试的 `dir` 换成 `std::env::temp_dir()` 下的唯一目录（不依赖 `runtime_dir()`），并加 `--test-threads=1` 之外的自清理。

### 20.13 全量回归（现字节）

| 项 | 命令 | 结果 |
|---|---|---|
| PS 5.1 语法 ×6 | `Parser::ParseFile` 逐文件 | 全部 `errors=0` |
| BOM ×6 | `ReadAllBytes` 前 3 字节 | 全 `239,187,191`（有 BOM） |
| 前端语法 | `node --check src/main.js` | exit 0 |
| 前端构建 | `pnpm build` | exit 0，`✓ built in 257ms`；`dist/assets/index-BincPsuI.js 23.60 kB`、`index-BnIxOnpt.css 11.18 kB` |
| Rust 编译 | `cargo check` | exit 0，`Finished … in 0.92s` |
| Rust 单测 | `cargo test --lib` | 12 passed / 0 failed（含 F16 抖动，见 20.12） |
| hosts 卫生 | `ReadAllBytes` | 收尾 2B `DQo=`、markers 0（我自己的 regex 回写曾多出 1 个 CRLF，已按基线恢复并记录） |
| 证书/进程 | `Cert:\LocalMachine\Root` / `Get-CimInstance` | roots=57、caddy 证书 0、`ca-state.txt=0`、caddy/中继/split/node-echo 进程均 0 |

### 20.14 未验证 / 受限

- **AC-4（真 Steam 客户端退出后代理恢复）**、**AC-6（Steam 真实下载走中继并提速）**：需装 Steam 并真下载，本环境不装。
- 按钮委托链（S10 限制）、`read_log`/`open_path` 在真 Tauri 进程内的 GUI 行为（仅单测 + 静态证明）。
- 「先起中继、后写 hosts 失败」的更严格序列（受参数注入点限制，见 20.4）。

### 20.15 结论

- 下载通道的**形状容错、真链路、少绑负例、回滚、兄弟段保护、BOM 稳定性**在现字节上均有可复核证据；
- `CH_DL_ENABLED` 的 LISTENERS/MAPPED/state 三条件独立闭环；
- t25 的 split 日志落点修复**在现字节上成立**（F15 改判）；
- 新增唯一阻塞级质量为 **F16 单测抖动 + 污染真实运行期日志**，属测试隔离缺陷（不影响产品路径，但会让每次回归结果不可信，建议 t27 一并修）。

---

## 21. t28 增量验证：F17 落点 + F16 十连跑 + 不回归（2026-12-10 14:13–14:26）

本轮由 captain 指派（task t28，attempt `27f5ef7c-b85e-4c09-9aaa-547f58aefa62`），范围四项：A) F17（Caddy 能否往 `desktop\resources` 写文件）、C) F16 独立复跑、D) 不回归、E) 卫生。captain 追加指令四条：① A 项「判失败即可，不等修」；② B 项（只读安装目录）**先不做**；③ C/D/E 现在就做完；④ 报告单列一句「F17 结论基于 t27 之前的字节，修复后需增量复验」。其中 ①②③ 已执行，④ 按实测改写（见 21.1 末，理由：起点字节在验证期间被 t27 覆盖）。

### 21.0 起点快照与字节漂移（必读）

| 文件 | 起点 sha256（前 16） | 大小 | BOM | 终点 sha256（前 16） | 备注 |
|---|---|---|---|---|---|
| SteamOne.ps1 | `E9C8A96D6EBB…12922028` | 43392 | 是 | 同 | 未变 |
| **SteamProxy.ps1** | `9853FDBD…7E08AA36` | 59402 | 是 | **`03CEF9825834…4AB3698F`** | **验证期间被 t27 改写三次** |
| cm-splitter.ps1 | `15D40A291C43…A60D14ACC` | 24205 | 是 | 同 | 未变 |
| steam-download.ps1 | `0A080692ADC0…75B8E2F5E8` | 102239 | 是 | 同 | 未变 |
| hosts-util.ps1 | `804BF6CB5E8E…51937BB0E` | 3621 | 是 | 同 | 未变 |
| split-proxy.ps1 | `7C40317D0CBB…A90B404` | 20834 | 是 | 同 | 未变 |
| lib.rs | `65543EAE8B60D697…236BBC86` | 51283 | — | 同 | 1557 行 |
| main.js | `E1914C3E…AC56D0955` | 40578 | — | 同 | 未变 |

`SteamProxy.ps1` 的三次状态（我用 FileSystemWatcher 在 `resources` 侧同时捕获到 `.SteamProxy.ps1.46528.….tmpdir` 与 `SteamProxy.ps1~RF7ff21317.TMP`，证明是编辑器原子保存）：

1. `9853FDBD…` / 59402 B / BOM=是 / AST 0 errors —— T0，t27 之前；
2. `5AA1BD315682…` / 63896 B / **BOM=否** / **AST 126 errors**（错误片段出现 `鍙傛暟鏄粠` 级乱码，典型的「UTF-8 中文被按 GBK 解析」）—— 我首次跑 A 时命中的就是这个中间态，故那次 `enable` 返回 `exit=1 / STEAM_CODE=error / CH_COMMUNITY_ERR=状态采集失败：…\SteamProxy.ps1:67`；**该次结果不作为 F17 结论**；
3. `03CEF9825834…` / 63899 B / BOM=是 / AST 0 errors —— 稳定终态，下文 A/C/D 全部基于此。

> 过程观察（不判缺陷，属编辑期）：BOM 丢失会让 PS 5.1 按 GBK 读中文，代价是 126 个 ParseError。t27 交付前请保持 UTF-8 BOM（本仓库其余五脚本均为 True）。

### 21.1 A) F17：Caddy 写入面是否落在 resources

运行方式：`SteamOne.ps1 -Action enable -NoElevate -NoCm -NoDownload -HostsFile <temp>`（**不传 `-StateDir`**，从而使用默认运行期目录 `%LOCALAPPDATA%\SteamUnified`，正好检验「运行期文件是否落在 runtime 而非 resources」），并在 `resources` 挂 `FileSystemWatcher`（`*`、非递归、监听 Created/Changed/Renamed）。

| 判据 | 实测 | 结论 |
|---|---|---|
| resources 文件数 | 17 → 17 | 零新增 |
| resources 新增文件（对照 17 项白名单） | `new_files=0` | 零新增 |
| resources 既有文件内容 | `content_changed=0` | 零改写 |
| FileSystemWatcher 事件 | `events=0` | 无任何写活动 |
| `resources\access.log` | 不存在（enable 前后均 False） | **F17 主判定通过** |
| `resources\Caddyfile.runtime` | 不存在 | 运行期配置未落到安装目录 |
| 运行期 `%LOCALAPPDATA%\SteamUnified\access.log` | **出现**，0 B，mtime `06:18:02Z`（enable 起于 ~14:17:38，即启动后落盘） | 落到运行期目录 |
| 运行期 `Caddyfile.runtime` | 408 B，首行 `{` / `admin off` / `(steamcommunity) {` / `tls internal` | 运行期生成 |
| caddy 命令行 | `cmd="…\desktop\resources\caddy.exe" run --config "C:\Users\xiemu\AppData\Local\SteamUnified\Caddyfile.runtime"` | 配置绝对路径在 runtime |
| **caddy 工作目录（关键）** | **`peb_cwd=[C:\Users\xiemu\AppData\Local\SteamUnified\]`** | cwd 已移出 resources |
| disable 后 | `caddy=0`、443 监听 0、`runtime\Caddyfile.runtime=removed`、`resources` 17/0/0 | 回滚干净 |

cwd 的取法（WMI 的 `Win32_Process` 不提供工作目录）：`Add-Type` 内 `NtQueryInformationProcess(ProcessBasicInformation)` 取 `PebBaseAddress`，`ReadProcessMemory(Peb+0x20)` 得 `RTL_USER_PROCESS_PARAMETERS`，再读 `+0x38` 的 `CurrentDirectory`（`UNICODE_STRING`）——`cmd` 与 `peb_cwd` 两条独立证据一致。

**F17 成因的结构证据（供 t27 验收锚点）**：`resources\Caddyfile` 里是裸相对路径 —— 实读为 `log {` / `output file access.log`；t27 之前 caddy 以 `resources` 为工作目录启动，相对路径自然把 `access.log` 写进安装目录。t27 之后改为：`SteamProxy.ps1:125-129` 定义 `RuntimeCaddyfile`/`RuntimeAccessLog` 到 `StateDir`；`:344-382 New-RuntimeCaddyfile` 用正则 `^(\s*output\s+file\s+).*$` 把输出改成绝对 `<StateDir>/access.log`（写 `.tmp.<pid>` 再 Move）；`:439-440` 以 `run --config "<runtime>\Caddyfile.runtime"` 启动并 **`$psi.WorkingDirectory = $script:StateDir`**。

**判定：在 `03CEF982` 字节上 F17 通过（PASS）**，不再是缺陷。

**关于 captain 要求的第 ④ 句（如实改写）**：原话是「F17 结论基于 t27 之前的字节，修复后需增量复验」；但 A 项实际执行时旧字节已被 t27 覆盖，旧字节的失败**无法再实测复现**（仅拿到一次编辑器中间态 parse error，不算 F17 证据）。因此本条写成：**「F17 的失败成因基于 t27 之前的结构（`resources\Caddyfile` 的相对 `output file access.log` + 未设置 cwd），通过结论基于 t27 之后的字节 `03CEF982`；t27 若再改 `SteamProxy.ps1`，需按 21.1 表格增量复验（resources 零新增 / runtime `access.log` 出现 / `peb_cwd` 在 runtime）。」**

### 21.2 C) F16 独立复跑：`cargo test --lib` × 10

在 `03CEF982` + `lib.rs 65543EAE` 上连跑 10 次，每次记录 `test result` 行：

| run | 退出码 | 结果行 | 用时 |
|---|---|---|---|
| 1–10 | 0 | `test result: ok. 12 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out` | 0.65–0.72 s |

- 污染检查：运行前后 `%LOCALAPPDATA%\SteamUnified\split-proxy.log` 的 sha256 **相同**（`73CB3858A687A8494CA3323053016282F3DAD39D42CF62CA4E79DDA2AAC7D9AC`，2 B），即单测不再写真实运行期日志；
- 残留检查：`%TEMP%\su-split-log-*` 目录 **before=0 / after=0**；
- `failed_runs=0 / 10`。
- **判定：PASS**，F16（t26 修复）在现字节上稳定。

### 21.3 D) 不回归

**D1 六脚本语法/BOM（PS 5.1 Parser，当前字节）**

| 脚本 | 大小 | BOM | ParseError |
|---|---|---|---|
| SteamOne.ps1 | 43392 | True | **0** |
| SteamProxy.ps1 | 63899 | True | **0** |
| cm-splitter.ps1 | 24205 | True | **0** |
| steam-download.ps1 | 102239 | True | **0** |
| hosts-util.ps1 | 3621 | True | **0** |
| split-proxy.ps1 | 20834 | True | **0** |

**D2 `SteamOne.ps1 -Action status -NoElevate`**：`exit=0`；输出 **36 个 KV 行、`non_kv_lines=0`**；四通道字段齐全（摘）：

```
STEAM_CODE=error  STEAM_REQ=3  STEAM_READY=0  STEAM_REQ_NAMES=community,cm,download
STEAM_ADMIN=1  STEAM_ELEVATED=0  STEAM_HOSTS_PATH=<temp>\hostsA2
CH_COMMUNITY_ENABLED=0  CH_COMMUNITY_DETAIL=状态不完整：Caddy=1 443=1 hosts=0
CH_COMMUNITY_ERR=社区未就绪：Caddy=1 443=1 hosts=0
CH_CM_ENABLED=0  CH_CM_PID=0  CH_CM_LISTENERS=0  CH_CM_DC=24  CH_CM_ERR=
CH_DL_ENABLED=0  CH_DL_PID=0  CH_DL_LISTENERS=0  CH_DL_MAPPED=0  CH_DL_ERR=
CH_BOND_ENABLED=0  CH_BOND_LINKS=1  CH_BOND_LINK_NAMES=Wi-Fi  CH_BOND_DETAIL=1 条链路，单连接不能叠加
STEAM_ERR=社区：社区未就绪：Caddy=1 443=1 hosts=0
STEAM_HINT=看 steam-one.log 与各通道日志（community/cm/download）
```

这次采样正好落在「有人 enable 过、但 hosts 未指向」的窗口，四个通道的 `DETAIL/ERR` 同时给出复合根因（Caddy=1 443=1 hosts=0），且 `exit=0` —— 符合「status 永不失败、错误可读」的契约。

**D3 `read_log` 行为（代码 + 单测双证据）**

- `lib.rs:1099-1107 log_file_name`：`split→split-proxy.log`、`cm→cm-splitter.log`、`download→steam-download.log`、`steamone→steam-one.log`，**仅未知字符串**回落 `access.log`；
- `lib.rs:1109-1118 read_log_file`：先按 kind 解析路径，`if !p.is_file() { return Ok(String::new()) }` —— **已知 kind 缺文件返回空串、绝不回落 `access.log`**（K1b）；
- 单测实测：`cargo test --lib read_log` → `test tests::read_log_tail_returns_last_lines ... ok`，`1 passed; 11 filtered out`（0.02 s）；
- 限制：**命令级（经 Tauri IPC）实测仍未做**，理由同 §18.6（需要启动 GUI 应用）；证据强度＝代码路径 + 单元测试。

**D4 构建**

| 命令 | 退出码 | 关键输出 |
|---|---|---|
| `node --check desktop\src\main.js` | 0 | — |
| `pnpm build`（desktop） | 0 | `dist/index.html 20.78 kB` / `dist/assets/index-BnIxOnpt.css 11.18 kB` / `dist/assets/index-BincPsuI.js 23.60 kB` / `✓ built in 268ms` |
| `cargo check`（src-tauri） | 0 | `Finished \`dev\` profile … in 2.28s` |

**D 判定：PASS**（六脚本语法/BOM、status 四通道字段、read_log 映射与空串、前端与 Rust 构建全部通过）。

### 21.4 E) 卫生（含我制造的一处残留）

结束后快照：

| 项 | 结果 |
|---|---|
| 系统 hosts | 2 B、Base64 = `DQo=`、Steam marker 数 **0** |
| `LocalMachine\Root` 证书数 | **57**（Caddy/`Local Development` 证书 **0**） |
| `ca-state.txt` | `0` |
| 443 监听 / `127.0.0.10-29` 监听 | 0 / 0 |
| caddy / SteamDownloadRelay / 项目 python / echo node | 0 / 0 / 0（4 个无关 python 属用户侧）/ 0 |
| `su-split-log-*` 残留 | 0 |
| 运行期 `split-proxy.log` | 2 B、`73CB3858A687…`（未被污染） |

**残留与处置**：A 批次 `enable` 装入的 Caddy 根证书在 `disable` 之后**仍在**（采样时 `roots=58`，含 `7267A3CF9810C3C41E2F0F2DF530A07500F3EA4C`、`ca-state=1`）。我以提权会话用 `X509Store("Root","LocalMachine").Open("ReadWrite") → Remove()` 手动删除，`roots 58→57`、Caddy 证书 0、`ca-state=0`，基线恢复。这不是我的清理疏漏，而是产品行为缺陷 —— 见 21.5。

**环境非静默说明（不影响结论，但必须记录）**：E 首次采样时出现 `caddy=1 / split=4 / roots=58`。逐项归属核查后：`127.0.0.1` 上的 16 个监听全部是用户侧常驻应用（`DSH NEXT` 3406/3408/7811/8110、`adb` 5037、`verge-mihomo` 5335/7897、`Discord` 6463、`clash-verge` 6840、`Weixin` 14013–14023、`node` 18788、`cloudmusic` 20017），**没有** `127.0.0.10+` 段；`split=4` 是 `Get-Process python` 的计数（4 个与本项目无关的 python）。即：本项目进程在采样时已全部退出，`caddy=1` 是 t27 并行验证/我的 A 批次窗口重叠所致。

### 21.5 新发现 F18（中）：社区 `disable` 不撤销根证书

- **实测**：`SteamOne.ps1 -Action disable -NoElevate -HostsFile <temp>` → `STEAM_CODE=ok`、`CH_COMMUNITY_ENABLED=0`、`caddy=0`、443 释放，但同时输出 `SP_CA_WAS_PRESENT=1`、`SP_CA_REMOVED=0`、`SP_CA_AFTER=1`，且 `LocalMachine\Root` 内证书仍在。
- **代码定位**：`SteamProxy.ps1:975-985 Invoke-Disable` 只做 `Stop-CaddyService | Set-HostsOff | Unregister-Autostart | Remove-RuntimeCaddyfile`，**没有调用 `Invoke-CaDisableGuard`（:951）也没有调用 `Disable-RootCA`（:520）**；全文件里 `Invoke-CaDisableGuard` 仅出现在 `:1213`（GUI「卸载」流程）。
- **语义冲突**：`:948-950` 注释明确写了 disable 的 CA 三值自洽契约（`REMOVED=1 ⇒ WAS_PRESENT=0 ∧ AFTER=0`；`WAS_PRESENT=1 ⇒ REMOVED=0 ∧ AFTER=1`），但 `Invoke-Disable` 根本不进入该守卫 —— 契约只在 uninstall 路径生效，一键「关闭」路径天然留下证书。
- **影响**：用户点「关闭」后，系统仍信任 `CN=Caddy Local Authority - 2026 ECC Root`（团队目标里的「可回滚」在 CA 维度不成立），而 `STEAM_CODE=ok` 与界面上「已回到系统默认网络」的文案会掩盖它；只有走 GUI 卸载才能清净。
- **建议（给 owner）**：`Invoke-Disable` 末尾按 I-13 调用 `Invoke-CaDisableGuard`（保留 enable 前已存在者）；把 `SP_CA_AFTER=1` 升格为 `STEAM_CODE=partial` + `STEAM_HINT=根证书仍在系统信任库，需提权卸载/或手动删除 <thumb>`，让状态可见。
- **我的处置**：已手动清除并回读（见 21.4），本条不影响本轮其它结论。

### 21.6 未覆盖项（明确不做，不是遗漏）

| 项 | 状态 | 理由 |
|---|---|---|
| B) 只读安装目录模拟（`icacls` 拒绝写 / 程序目录只读 / 受控文件夹访问） | **按 captain 指令延后** | 现在做会把「旧实现失败」与「t27 新行为」混在一起；等 t27 回执后按增量任务做 |
| AC-4 真机 TLS 拦截（Steam 客户端点「退出登录」） | 未验证 | 需真实 Steam 客户端登录态与 UI 操作 |
| AC-6 单次 UAC 审计（sysmon 事件计数） | 未验证 | 本轮全程 `-NoElevate`；提权链路为静态走查（见 §17/§18） |
| `read_log` 命令级 IPC 实测 | 未验证 | 需启动 GUI 应用；已用代码路径 + 单测替代（21.3 D3） |

### 21.7 命令清单（可复核）

| # | 命令 | 退出码 | 关键输出 | 结论 |
|---|---|---|---|---|
| 1 | `powershell.exe -File ast.ps1 -Path <六个 .ps1>`（PS 5.1 Parser） | 0 | 六个均 `errors=0`、BOM True | 通过 |
| 2 | `SteamOne.ps1 -Action enable -NoElevate -NoCm -NoDownload -HostsFile <temp>` | 0（37 s） | `STEAM_CODE=ok`、`CH_COMMUNITY_ENABLED=1`；resources 17/0/0、watcher 0 事件、runtime `access.log` 0 B、caddy cmdline 指 `Caddyfile.runtime`、`peb_cwd=runtime` | F17 通过 |
| 3 | `SteamOne.ps1 -Action disable -NoElevate -HostsFile <temp>` | 0 | `STEAM_CODE=ok`、caddy 0、443 0、`Caddyfile.runtime=removed`、`SP_CA_AFTER=1` | 回滚 hosts/进程成立；CA 见 F18 |
| 4 | `cargo test --lib` × 10 | 0 ×10 | `12 passed; 0 failed`（0.65–0.72 s）；`split-proxy.log` sha 前后相同；`su-split-log-*` 0 | F16 通过 |
| 5 | `SteamOne.ps1 -Action status -NoElevate -HostsFile <temp>` | 0 | 36 KV 行、四通道 `ENABLED/DETAIL/ERR` 齐全、`non_kv_lines=0` | 通过 |
| 6 | `cargo test --lib read_log` | 0 | `read_log_tail_returns_last_lines ... ok`（1 passed / 11 filtered） | 通过 |
| 7 | `node --check desktop\src\main.js` | 0 | — | 通过 |
| 8 | `pnpm build`（desktop） | 0 | `✓ built in 268ms`，`index-BincPsuI.js 23.60 kB` | 通过 |
| 9 | `cargo check`（src-tauri） | 0 | `Finished dev profile … in 2.28s` | 通过 |
| 10 | `X509Store("Root","LocalMachine").Open("ReadWrite") → Remove(7267A3CF…)` | — | `removed=7267A3CF…`、`roots 58→57`、`caddy_cert 0`、`ca-state=0` | 残留已清 |

### 21.8 小结

- **F17 已由 t27 修复并在 `03CEF982` 上实测通过**：`resources` 零新增零改写、watcher 零事件、运行期 `access.log` 落 `%LOCALAPPDATA%\SteamUnified`、caddy `cmd` 与 **`peb_cwd`** 双证工作目录已移出安装目录；旧字节（`9853FDBD`）因被覆盖无法复现失败，改以结构证据（`resources\Caddyfile` 的相对 `output file access.log`）作为成因锚点。
- **F16 十连跑 10/10 绿、日志零污染、无临时目录残留**（t26 修复成立）。
- **不回归全绿**：六脚本 AST 0 错 + BOM 齐、`status` 四通道字段完整且可复合报错、`read_log` 四 kind 映射 + 缺文件空串（代码 + 单测）、前端与 Rust 构建均 0。
- **卫生已净化**，包括本次 `enable` 留下的 Caddy 根证书（我手动删除并回读，`roots=57`、`ca-state=0`）。
- **新增 F18（中）**：`SteamProxy -Action disable` 不撤销根证书（`Invoke-Disable` 未接 `Invoke-CaDisableGuard`），`SP_CA_AFTER=1` 被 `STEAM_CODE=ok` 掩盖 —— 「可回滚」在 CA 维度不成立，建议 owner 修并把该字段升格为 `partial`。

---

## §22 t30 第八轮：F18 修复前基线 / 只读安装目录 / 静态不回归

> **绑定声明**：本节全部结论绑定 §22.2 的字节表（`SteamProxy.ps1` = `03CEF9825834B00F…` / 63899 B）。若 t29 之后该文件字节变化，本节结论自动失效，需增量复验（captain 2026-12-10 明确要求每条 PASS 标注哈希）。

### 22.1 环境归属（先纠正上一轮误判）

上一轮我把「disable 之后仍有 caddy + 443 被占」当成产品残留，实际是 **t27 的实测进程**。父进程链证据：

| 观测 | 命令行 | 父进程 | 归属结论 |
|---|---|---|---|
| `caddy pid=42760`（14:25:39） | `…\desktop\resources\caddy.exe run --config "D:\Temp\User\t27e-68a9fdb4\state\Caddyfile.runtime"` | `ppid=13280 (gone)` | t27 第 e 轮实测（-StateDir 在 `t27e-…`），父 powershell 已退出 → 孤儿 |
| `caddy pid=16224`（14:28 后，持续占 443） | 同上但 `D:\Temp\User\t27f-358e4008\state\Caddyfile.runtime` | `ppid=48864 (gone)` | t27 第 f 轮实测，仍在跑 |

判据：`caddy.exe` 用的是 **resources 里的可执行文件**，但 `--config` 指向 `D:\Temp\User\t27X-*`，即 t27 自带的 `-StateDir`。凡 `--config` 落在 `t27*` 目录的 caddy，一律归 t27，**本轮不动手**（captain 指令）。我此前 A/B 场景里 `after_disable caddy=1 / listen443=1` 全部由它解释，与 `SteamProxy -Action disable` 的正确性无关。

### 22.2 起点字节快照（本节所有断言的作用域）

| 文件 | 字节 | SHA256(16) | BOM |
|---|---|---|---|
| `desktop/resources/SteamOne.ps1` | 43392 | `E9C8A96D6EBB60FA` | True |
| `desktop/resources/SteamProxy.ps1` | 63899 | `03CEF9825834B00F` | True |
| `desktop/resources/cm-splitter.ps1` | 24205 | `15D40A291C439EDC` | True |
| `desktop/resources/steam-download.ps1` | 102239 | `0A080692ADC05520` | True |
| `desktop/resources/hosts-util.ps1` | 3621 | `804BF6CB5E8E2822` | True |
| `desktop/resources/split-proxy.ps1` | 20834 | `7C40317D0CBBB559` | True |
| `desktop/resources/Caddyfile` | 364 | `A004EF4290E9A28C` | False |
| `desktop/src-tauri/src/lib.rs` | 51283 | `65543EAE8B60…236BBC86` | — |
| `desktop/src/main.js` | 40578 | `E1914C3E1BDA…AC56D0955` | — |
| `desktop/resources/` 文件数 | 17 | — | — |

`SteamProxy.ps1` 与 t28 终态一致（`03CEF982`），即 **t29 尚未落地**，F18 修复不存在。

### 22.3 A 项：F18「社区 disable 不撤销根证书」修复前基线

构造与收尾都在临时目录，未触碰系统 hosts（全程 `DQo=`）。

**场景 1 干净撤销**（enable 前 store 无 Caddy 证书）

| 步 | 命令 | 退出码 | 关键输出 |
|---|---|---|---|
| 清场 | 删 `Cert:\LocalMachine\Root` 中 `7267A3CF…`；删 `%LOCALAPPDATA%\SteamUnified\ca-state.txt` | 0 | `roots=57 caddy_cert=0 ca_state=absent`（干净基线） |
| enable | `powershell -File SteamProxy.ps1 -Action enable -NoGui -NoElevate -HostsFile <temp>` | **0**（37 s） | `SP_CADDY=1 SP_PID=11644 SP_PORT443=1 SP_CA=1 SP_HOSTS=1`；**`SP_CA_WAS_PRESENT=0`**；`SP_CA_REMOVED=0 SP_CA_AFTER=1`；`SP_DETAIL=Caddy PID 11644；443 监听中；hosts 已指向 127.0.0.1；根证书已信任` |
| enable 后 | 观测 store | — | `roots=58 caddy_cert=1`（证书由本次 enable 装入）、`ca-state=1` |
| disable | `… -Action disable -NoGui -NoElevate -HostsFile <temp>` | **0**（17 s） | `SP_CADDY=0 SP_PORT443=0 SP_HOSTS=0 SP_CA=1`；**`SP_CA_WAS_PRESENT=1 SP_CA_REMOVED=0 SP_CA_AFTER=1`**；`SP_DETAIL=…；根证书已信任` |
| disable 后 | 观测 store | — | **`roots=58 caddy_cert=1`（证书仍在）**、`ca-state=1` |

判定：**FAIL（修复前）**。期望 `REMOVED=1 / AFTER=0 / 证书消失`；实际 `REMOVED=0 / AFTER=1 / 证书留存`，且 `SP_CODE=ok` 无 `STEAM_HINT`。

**场景 2 预置保留**（enable 前已有证书 + `ca-state.txt=1`）

| 步 | 命令 | 退出码 | 关键输出 |
|---|---|---|---|
| 预置 | 保留场景 1 遗留证书，手写 `ca-state.txt=1` | — | `roots=58 caddy_cert=1 ca_state=1` |
| disable | 同上 disable | **0**（15 s） | `SP_CA_WAS_PRESENT=1 SP_CA_REMOVED=0 SP_CA_AFTER=1`；`SP_CADDY=0 SP_PORT443=0 SP_HOSTS=0` |
| 结果 | — | — | `roots=58`、证书仍在 |

判定：行为符合 I-13（预置则保留），但**成因是「根本不删」而非守卫生效**——用场景 1 对照即可区分（同一份不删行为在场景 1 下是错的）。

**代码定位（`SteamProxy.ps1` @ `03CEF982`，三处，直接对应 t29 的修法）**

| 位置 | 内容 | 后果 |
|---|---|---|
| `:975-985 Invoke-Disable` | 只有 `Stop-CaddyService` → `Set-HostsOff` → `Unregister-Autostart` → `Remove-RuntimeCaddyfile`，**未调用 `Invoke-CaDisableGuard`** | 证书永不删除（F18 主因） |
| `:951-973 Invoke-CaDisableGuard` | 逻辑本身正确：`Read-CaWasPresent` → `-lt 0` 时兜底「在则按已存在」→ `WAS_PRESENT=0` 才 `Disable-RootCA` | 现有实现是好的，只是没被调用（`:1214` 仅 GUI 卸载用） |
| `:952-956` / disable 侧 `SP_CA_WAS_PRESENT` | disable 输出的 `WAS_PRESENT` 取自「当前 store 里在不在」，而非 `ca-state.txt` 记录的「enable 前在不在」 | **即使接上守卫也会误判**：场景 1 里 enable 写了 0，disable 却报 1（=当前在）。t29 必须同时修正取值来源，否则场景 1 仍会走「保留」分支 |

**给 t29 的验收锚点（修复后必须四条同时成立）**

1. 场景 1：`SP_CA_WAS_PRESENT=0 ∧ SP_CA_REMOVED=1 ∧ SP_CA_AFTER=0`，且 `roots` 回落到 enable 前数值、`Get-ChildItem Cert:\LocalMachine\Root` 中无 `7267A3CF…`。
2. 场景 2：`WAS_PRESENT=1 ∧ REMOVED=0 ∧ AFTER=1`，证书保留，`ca-state` 不被误改。
3. 场景 3：删除失败（受限令牌 / 证书被策略保护）→ `SP_CODE=partial`、`SP_CA_REMOVED=0`、`SP_CA_AFTER=1`，且 `SP_DETAIL` 或 `SP_HINT` 给出可读原因。
4. 三值自洽：`REMOVED=1 ⇒ WAS_PRESENT=0 ∧ AFTER=0`；`WAS_PRESENT=1 ⇒ REMOVED=0 ∧ AFTER=1`（三条路径各跑一次）。

### 22.4 B 项：安装目录只读时的行为

目的：确认「安装目录不可写」时给的是可读失败而不是崩溃/半截文件。做法：复制 `desktop/resources`（17 文件，哈希逐一相同）到临时目录，`icacls <copy> /deny "<user>:(OI)(CI)(WD,AD)"`（只拒写，保留读），确认 `Get-ChildItem` 正常、新建/追加写入均 `DENIED`，再在副本上跑社区 enable。

| 步 | 命令 | 退出码 | 关键输出 |
|---|---|---|---|
| 建副本 | `Copy-Item resources\* → D:\Temp\User\qa-t30\ro-resources` | 0 | `copy_files=17 copy_hashes_match=17` |
| 设只写拒绝 | `icacls … /deny "<user>:(OI)(CI)(WD,AD)"` | 0 | `list_ok=True new_file_write=DENIED existing_file_write=DENIED` |
| 副本 enable | `powershell -File <copy>\SteamProxy.ps1 -Action enable -NoGui -NoElevate -HostsFile <temp>` | **0**（39 s） | `SP_CADDY=1 SP_PID=24612 SP_PORT443=1 SP_HOSTS=1 SP_CA=1`；`SP_DETAIL=Caddy PID 24612；443 监听中；hosts 已指向 127.0.0.1；根证书已信任`；stderr 空 |
| 副作用检查 | — | — | 副本内 `new_files_in_copy=`（**零新增**）、`half_runtime=False`（无半截 `Caddyfile.runtime`）、`ro_dir_written_back=0`；真 `resources` 前后 17 文件哈希全同 |
| 副本 disable | 同副本 `-Action disable` | 0 | `SP_HOSTS=0`；`SP_CADDY=1 SP_PID=16224` ← 该 pid 即 §22.1 的 t27 孤儿，非本通道 |
| 收尾 | `icacls /remove:d` + `/reset`、删副本 | 0 | `acl_restored_write=True ro_copy_removed=True`、`hostsB_b64=MTI3LjAuMC4xIGxvY2FsaG9zdA0K`（未改）、系统 `hosts=DQo=` |

**结论（正向设计证据）**：`SteamProxy.ps1:128` `$script:RuntimeCaddyfile = Join-Path $script:StateDir "Caddyfile.runtime"` —— 运行时配置写在 **StateDir**，不写安装目录；因此安装目录只读时社区通道**功能完好**（exit 0、443 监听、hosts 正常写目标文件），且安装目录零写入。这比「报一个可读错误」更好：只读安装目录不构成障碍。

**方法学注记**：第一次我用 `(W,AD,DC)` 拒写，结果连**读脚本**都被拒（`Access to the path '…\ro-resources\SteamProxy.ps1' is denied.`，exit 1 / 1 s），说明该 ACE 组合在继承下把读也挡了。要测「只读安装目录」必须用 `(WD,AD)` 并先验证 `list_ok=True`，否则测到的是「脚本不可读」，不是产品行为。

### 22.5 证书口径纠正（回应 captain 2026-12-10 提示）

**两个口径分开记**（避免「Caddy 证书 0」这类会被现实打脸的写法）：

| 时点 | Root 总数 | 其中 Caddy 证书 | `ca-state.txt` | 说明 |
|---|---|---|---|---|
| t28 收尾（我清理后） | 57 | 0 | 0/缺失 | 当时我用 `LocalMachine\Root` 总数 58→57，并删除 `7267A3CF…` |
| t30 起点（14:23） | 58 | 1 | 缺失 | 已被 t27 实测装入（t27 在跑 enable/disable 循环） |
| 场景 1 起点（14:23:52） | 57 | 0 | 缺失 | t27 那一轮 disable 已把它删掉 → 干净基线 |
| 场景 1 enable 后 | 58 | 1 | 1 | **本任务 enable 装入**（`SP_CA_WAS_PRESENT=0` 为证） |
| 当前（本节写作时） | 58 | 1 | 已清（我删） | 证书按 captain 指令**保留未删** |

**为什么 `NotBefore=2026-11-12` 不能证明「十一月就预置在 store 里」**：这张证书是 Caddy 本地 CA `%APPDATA%\Caddy\pki\authorities\local\root.crt` 的副本，该文件生成于 2026-11-12；每次 enable 的 `Enable-RootCA`（`:489-519`）都是把**同一个 root.crt** `X509Store.Add` 进去，所以 store 里那张的 `NotBefore` 永远等于 root.crt 的签发日。实测：`root_crt_notbefore=2026-11-12` 与 `store_cert_notbefore=2026-11-12` 完全相同 —— 只能说明二者同源，不能说明 store 的驻留时间。

**当前这张的归属**：本任务场景 1 的 enable 装入（证据：enable 输出 `SP_CA_WAS_PRESENT=0`、`roots` 57→58、`caddy_cert` 0→1）。按 captain「t29 前不要删任何证书」，已**导出备查未删除**：`D:\Temp\User\qa-t30\caddy-root-7267A3CF.cer`（423 B，thumbprint `7267A3CF9810C3C41E2F0F2DF530A07500F3EA4C`，`CN=Caddy Local Authority - 2026 ECC Root`）。要让环境回到「Root 57 / Caddy 0」可执行：

```powershell
Remove-Item Cert:\LocalMachine\Root\7267A3CF9810C3C41E2F0F2DF530A07500F3EA4C
# 需要预置信任时再从 root.crt 导回（等价于 enable 的行为）：
Import-Certificate -FilePath "$env:APPDATA\Caddy\pki\authorities\local\root.crt" -CertStoreLocation Cert:\LocalMachine\Root
```
t29 的干净场景请按 captain 要求走「导出 → 删除 → 测 → 导回 → 核对 Thumbprint」。

### 22.6 D 项：静态与构建（已跑，绑定 §22.2 哈希）

| 检查 | 命令 | 退出码 | 输出 |
|---|---|---|---|
| PS 5.1 AST ×6 | `powershell.exe -NoProfile -File ast-check.ps1 -p <file>`（`Parser::ParseFile`） | 0 | 六脚本 `errors=0`（SteamOne/SteamProxy/cm-splitter/steam-download/hosts-util/split-proxy） |
| UTF-8 BOM ×6 | 读前 3 字节比对 `EF BB BF` | — | 六脚本 `bom=True`（PS 5.1 下中文不会被当 GBK 读成 ParserError） |
| `node --check` | `node --check src\main.js` | **0** | 无语法错误 |
| 前端构建 | `pnpm build`（`desktop/`，`CI=1`） | **0** | `dist/assets/index-BincPsuI.js 23.60 kB │ gzip 8.38 kB`、`✓ built in 640ms` |
| `cargo check` | `cargo check`（`desktop/src-tauri/`） | **0** | `Finished dev profile … in 13.69s` |
| `cargo test --lib` | `cargo test --lib` | **0** | **12 passed; 0 failed**（含 `log_kind_mapping_is_explicit`、`known_kind_missing_file_never_falls_back`、`split_log_path_matches_read_side`、`open_target_falls_back_to_dir`、`read_log_tail_returns_last_lines`、`command_timeout_kills_hung_process`） |

### 22.7 未验证 / 延后清单（按 captain 2026-12-10 指令）

| 项 | 原因 | 谁来跑 |
|---|---|---|
| **A 场景 3**（撤销失败 → `partial` + `HINT`） | 修复前 `Invoke-Disable` 根本不尝试删证书，构造任何失败条件都只会得到 `CODE=ok`；跑了也是既有结论 | t29 落地后 |
| **C（F17 回归）** | 与 A/D 同批延后，避免与 t27/t29 的实测互相污染（F17 需要干净的文件系统观测窗） | t29 后 |
| **D 运行时部分**：`status` 四通道 / `read_log` 四类日志 / `cargo test --lib` 3 连跑 | 同上；且这几项对 `SteamProxy` 字节不敏感，t29 后一次性复跑更省 | t29 后 |
| **前端 S10**（`busy()` 期间按钮不可点且 title 提示） | 依赖 t29/前端改动合并后的 `main.js` 字节 | t29 后连同 `pnpm build` 复跑 |
| **AC-4 / AC-6**（真机 Steam 商店/下载实际走通） | 需真 Steam 客户端与真实 CDN，本机只做回环替身（见 §16/§17） | 真机手测 |

### 22.8 发现更新

| 编号 | 状态 | 内容 |
|---|---|---|
| **F18** | **未修（t29 pending）**，本轮补齐根因 | 社区 `disable` 不撤销根证书。根因三条：① `Invoke-Disable`（`:975-985`）未接 `Invoke-CaDisableGuard`；② disable 侧 `SP_CA_WAS_PRESENT` 取「当前 store 有无」而非 `ca-state.txt` 的「enable 前有无」，接上守卫也会误判；③ 场景 1 实测 `WAS_PRESENT=0/REMOVED=0/AFTER=1`、`roots` 不回退、`CODE=ok` 无提示。验收锚点见 §22.3 四条。 |
| F18-a | 新增子项 | `ca-state.txt` 会被手工/异常写入污染（我构造预置场景时写过 `1`），建议 t29 在 disable 结束时按结果回写或删除该文件，避免跨轮次误判。 |
| 方法学 | — | 「只读安装目录」不能用 `(W,AD,DC)` 测（连读都拒，测到的是「脚本不可读」）；正确做法 `(WD,AD)` + 先断言 `list_ok=True`。 |
| 归属纠正 | — | 上轮「disable 后仍有 caddy/443」不是残留，是 t27 实测孤儿（`--config D:\Temp\User\t27X-*\state\Caddyfile.runtime`）。 |

### 22.9 本轮环境状态（收尾）

| 项 | 值 |
|---|---|
| 系统 hosts | `DQo=`（`127.0.0.1 localhost\r\n`，零改动） |
| 三段 marker | 0 |
| `resources/` | 17 文件，前后哈希全同（本轮零写） |
| Root 总数 / Caddy 证书 | 58 / 1（**本任务 enable 装入，按 captain 指令保留**；删除命令见 §22.5） |
| `ca-state.txt` | 已清理（我构造的测试痕迹） |
| 我的临时目录 | `D:\Temp\User\qa-t30`（保留：`s1-on.out`/`s1-off.out`/`s2-off.out`/`b2-on.out`/`b2-off.out`/`caddy-root-7267A3CF.cer` 作为证据） |
| caddy 进程 | 1 个，`--config` 指向 `D:\Temp\User\t27f-358e4008\state\Caddyfile.runtime` → 归 t27，未动手 |

---
### 22.10 基线修订与补充证据（2026-12-10 14:31–14:35，captain 交办）

#### 22.10.1 证书口径：按 captain/backend 一致结论修订

安静态（caddy=0、443/80/27015 监听=0）复测并通过：**enable 前后 `Root` 总数 58↔58，预置证书全程在位**。

| 步 | 命令 | exit | 关键输出 | Root 总数 / Caddy 张数 |
|---|---|---|---|---|
| 基线 | `Get-ChildItem Cert:\LocalMachine\Root` | — | `CN=Caddy Local Authority - 2026 ECC Root`，thumb `7267A3CF…EA4C`，`NotBefore=2026-11-12`、`NotAfter=2036-09-20` | 58 / 1 |
| enable（证书已在） | `SteamProxy -Action enable -NoGui -NoElevate -HostsFile <tmp>` | 0 / 32 s | `SP_CADDY=1 SP_HOSTS=1`、**`SP_CA_WAS_PRESENT=1 SP_CA_REMOVED=0 SP_CA_AFTER=1`** | **58 / 1**（未新增） |

结论：§22.5 里「场景 1 enable 使 57→58」是**与 t27 实测交叠期间**观测到的（t27 那一轮 disable 先把证书删掉，我的 enable 又把它装回同一张），**不是 enable 固有行为**。安静态正确表述为「58↔58，预置证书全程在位」。

#### 22.10.2 B 项答复：被拒绝写时的错误原文（两种路径，结论相反）

| 场景 | 命令 | exit | 关键输出 | 结论 |
|---|---|---|---|---|
| 安装目录拒写 | `icacls <copy> /deny (WD,AD)` → `<copy>\SteamProxy.ps1 -Action enable -NoGui -NoElevate -HostsFile <tmp>` | **0 / 39 s** | `SP_CADDY=1 SP_PID=52248 SP_HOSTS=1 SP_CA_WAS_PRESENT=1`、stderr 空 | **不报错**：运行期只写 StateDir（`:128`），安装目录只提供 exe，零写入 |
| **StateDir 拒写**（真正的写入路径） | `icacls <ro-state> /deny (WD,AD)` → `-Action enable … -StateDir <ro-state>` | **1 / 7 s** | **`SP_ERR=Caddy 未能启动：写运行期 Caddyfile 失败：Exception calling "WriteAllText" with "3" argument(s): "Access to the path '…\ro-state2\Caddyfile.runtime.tmp.29224' is denied."`**；`SP_CADDY=0 SP_PORT443=0 SP_HOSTS=0`；hosts 未写（`MTI3LjAuMC4xIGxvY2FsaG9zdA0K`）、无 caddy 残留、无半截 `.tmp` | **可读中文 + 原文异常**，但**没有 `CODE=partial`** |

判定（给 backend/t29 的注意点）：`SteamProxy.ps1` 的失败词表是 `SP_ERR`（+`SP_DETAIL`），**不发 `CODE=`**；`CODE=ok|partial|error` 属 `SteamOne.ps1` / `steam-download.ps1`。若验收要求「拒写 → `partial`」，需要在 `SteamOne` 层做映射（`SP_ERR` 非空 ⇒ `CODE=partial`），或让 `SteamProxy` 也发 `SP_CODE`。错误文案本身可读（中文前缀 + 原始 .NET 异常），符合「不崩、给出可读原因」。

#### 22.10.3 F20（观察项，流程风险）：backend 改写脚本期间的中间态会让 PS 5.1 整份解析失败

| 时刻 | `SteamProxy.ps1` 字节 | SHA16 | BOM | PS 5.1 AST |
|---|---|---|---|---|
| 14:32:19（读到） | 64866 | `FC32FD42D206EA00` | **False** | **errors=100**，首个 `line 67: Missing ')' in method call` |
| 14:32:59（落定） | 65280 | `A7C32728FEED8D86` | True | **errors=0** |

原因：**无 BOM 的 UTF-8 被 PS 5.1 按 GBK 解码**，中文注释的尾字节吞掉换行，把下一行粘进注释 → 语法崩。两次 `exit=1 / 1 s`（我的 disable 与一次 enable）就是**在这个窗口里跑**才出现的，不是产品缺陷。建议 backend：写脚本用「写临时文件 → 原子替换」，或落盘后立刻跑一次 `Parser::ParseFile` 自检；我这边在报告里只按**落定态**判定。

#### 22.10.4 字节绑定更新（t29 进行中，§22.2 表格需按此叠加）

| 文件 | 字节 | SHA16 | BOM | PS 5.1 AST |
|---|---|---|---|---|
| `SteamProxy.ps1`（14:32:59 起） | 65280 | `A7C32728FEED8D86` | True | errors=0 |
| `SteamOne.ps1` | 43392 | `E9C8A96D6EBB60FA` | True | errors=0 |
| `cm-splitter.ps1` | 24205 | `15D40A291C439EDC` | True | errors=0 |
| `steam-download.ps1` | 102239 | `0A080692ADC05520` | True | errors=0 |
| `hosts-util.ps1` | 3621 | `804BF6CB5E8E2822` | True | errors=0 |
| `split-proxy.ps1` | 20834 | `7C40317D0CBBB559` | True | errors=0 |

§22.3/§22.4 的全部结论绑定 `SteamProxy.ps1 = 03CEF9825834B00F / 63899 B`（t29 前）；`65280 / A7C32728` 上的结论仅 §22.10.1/§22.10.2 的两次运行。

#### 22.10.5 现场状态（14:34:30，含 t29 的并发影响）

| 项 | 值 | 归因 |
|---|---|---|
| `Root` 总数 / Caddy 证书 | **57 / 0** | 与我 14:31 测得的 58/1 不同；我其后只做了「停我自己的 caddy、删临时目录、icacls 复原」，**不触碰证书存储** → 归因 **t29 的 disable 实测**（其修复已能删除证书） |
| `ca-state.txt` | `0` | 同上（t29 enable 写入） |
| caddy / 443 / 80 / 27015 | 0 / 0 / 0 / 0 | 我停掉了自己起的 `pid=9424`（14:31:47，默认 StateDir）与 `pid=52248`（14:33:38，镜像在临时副本内），并删除 `%LOCALAPPDATA%\SteamUnified\Caddyfile.runtime` |
| 系统 hosts | `DQo=`，marker 0 | 全程未动 |
| 我的临时目录 | `D:\Temp\User\qa-t30`（保留 30 个证据文件 + `caddy-root-7267A3CF.cer`） | — |

#### 22.10.6 t29 落地后待跑（captain 第 2 点清单）

1. **A**：场景 1（干净 `57→58→57`）/ 场景 2（预置保留）/ 场景 3（构造删除失败 → `partial` + `HINT`），三值自洽逐条断言。
2. **C**：F17 回归 —— `resources` `new_files=0`、运行期 `access.log` / `Caddyfile.runtime` 出现。
3. **D**：`status` 四通道、`read_log` 四 kind、`cargo test --lib`（12 passed）×3 连跑、`node --check`、`pnpm build`。
4. **S10**：前端 `busy()` 期间按钮不可点且 title 提示（`pnpm build` 产物 `index-BincPsuI.js` 已确认可构建）。
5. 全部结论绑定 **t29 落定后的 `SteamProxy.ps1` 新 sha**；`docs/verify-steam-unified.md` 只追加不动前文。

---
## 二十三、第九轮：端到端 GUI 冒烟（2026-12-10 14:36–14:43）

### 23.1 结论

窗口起得来、**单入口成立**、自检可跑、busy 态与 S10 修复一致；`开启→关闭` 未执行，原因是同机有并行写者（t29 在途）＋F18 未修＋UAC 安全桌面不可控（详见 23.8），不是省事。系统 hosts 全程 `DQo=`（2 B）、markers 0；我起的进程全部收干净。

### 23.2 被测对象与启动方式

| 项 | 值 |
| --- | --- |
| exe | `desktop\src-tauri\target\debug\parallel-network-toolkit.exe`，13309952 B，mtime 14:28:12 |
| 第一次直起（pid 47372） | 窗口标题 `并行网络工具箱` 正确，但 WebView 文档为 `localhost`、页面空白 |
| 原因 | `tauri.conf.json` → `build.devUrl=http://localhost:1420`；该 debug 构建**不内嵌前端**，1420 无监听（`LISTEN_1420=0`） |
| 补前端 | `node node_modules/vite/bin/vite.js --port 1420 --strictPort --host 127.0.0.1` → `VITE v6.4.6 ready in 545 ms`；`HTTP 200 / 20783 B`，HTML 含 `pane-steam`、`btn-steam-on` |
| 第二次直起（pid 46640） | 正常渲染；MainWindowTitle=`并行网络工具箱`，hwnd `4197912`，`GetWindowRect`=221,50 1094x818；存在 `msedgewebview2.exe` 子进程 |

**被测脚本字节（后端 t29 在途改写，非稳定修订）**：`SteamOne.ps1` 44164 B / `0017DF13025C5C27` / BOM=True / 14:39:33；`SteamProxy.ps1` 66421 B / `6DD15178211B0ADF` / BOM=True / 14:38:54；`cm-splitter.ps1` 24205 B / `15D40A291C439EDC`、`steam-download.ps1` 102239 B / `0A080692ADC05520`、`hosts-util.ps1` 3621 B / `804BF6CB5E8E2822`、`split-proxy.ps1` 20834 B / `7C40317D0CBBB559`（均 BOM=True，未变）。

### 23.3 单入口断言（UIA 文本 + 窗口截图）

| # | 断言 | 实测 |
| --- | --- | --- |
| 1 | 顶部只有三个页签，Steam 页唯一入口 | `双链路并行｜Steam 一键直连｜P2P 直连`，当前选中 `Steam 一键直连` |
| 2 | 主控卡存在且文案正确 | `未开启` + `一键直连 Steam 社区、商店、在线与下载` + 三通道原理说明 |
| 3 | 四通道行齐全 | `社区 / 商店`·未开启·`未启用（Caddy 未运行，hosts 无社区块）`；`在线 CM`·未开启·`未启用（无监听，hosts 无 CM 块）`；`下载通道`·未开启·`未启用（无监听，hosts 无下载块）`；`带宽叠加`·未开启·`1 条链路，单连接不能叠加` |
| 4 | 高级折叠存在且可展开 | `▸ 高级 · 单通道开关与调试`，ExpandCollapseState `Collapsed` → `Expanded` |
| 5 | 合并日志单块 + 五色标签 | `合并日志` 下标签 `[社区] [CM] [下载] [带宽] [总控]` |
| 6 | 无旧 CM 独立卡组 | 文本中无「CM 分片加速」独立区块；CM 只作为四通道之一 + 高级区内「单独开启/单独关闭/测速」 |
| 7 | 底部状态条 | `就绪` + `MIT License · 仅供学习与自用` |

截图（`PrintWindow` + `PW_RENDERFULLCONTENT`，因 `mcp__windows__Screenshot` 连续两次返回 `USER_CONTROL`——会话被占/安全桌面，抓不了屏；PrintWindow 像素抽样 `#18181C / #1E222B / #202026 / #202026` 非黑且内容可读）：

- `D:\Temp\User\qa-t31-steam-pane.png`（1094x818，70217 B）：折叠态单入口全貌
- `D:\Temp\User\qa-t31-steam-advanced.png`（1094x818，91395 B）：展开高级区 + 日志已回填

### 23.4 自检（点 #btn-steam-selfcheck，14:40:13 → 14:40:34，21 s）

日志逐行回填并按来源着色（`[总控]` 0 条 JS 异常、无 Vite 错误覆盖层）。关键输出：

```
STEAM_ACTION=test  STEAM_CODE=ok  STEAM_ENABLED=0  STEAM_REQ=3  STEAM_READY=0
STEAM_PARTIAL=0  STEAM_ADMIN=1  STEAM_ELEVATED=0  STEAM_DRYRUN=0
STEAM_HOSTS_PATH=C:\WINDOWS\System32\drivers\etc\hosts
CH_COMMUNITY_DETAIL=未启用，已跳过   CH_CM_DETAIL=未启用，已跳过   CH_DL_DETAIL=未启用，已跳过
CH_BOND_DETAIL=1 条链路，单连接不能叠加
TEST_OK=0  TEST_TOTAL=3
footer: 自检完成：0/3 通过
```

四通道 KV、每通道 `ENABLED/PID/LISTENERS/MAPPED/DETAIL/ERR`、`TEST_*` 10 项全部渲染，字段与 spec §4.3 一致。

### 23.5 S10 busy 态（二次点击，14:41:47 起采样）

| 采样时刻 | `一键直连` | `关闭` | `自检` | footer |
| --- | --- | --- | --- | --- |
| t+1.2 s | IsEnabled=False | False | False | `正在自检…` |
| t+2.4 s | False | False | False | `正在自检…` |
| t+3.6 s | False | False | False | `正在自检…` |
| t+4.8 s | False | False | False | `正在自检…` |
| 14:42:31（完成） | True | True | True | `自检完成：0/3 通过` |

→ 等待期间三个主按钮同时禁用、结束自动解除，符合 S10（150 s 上限内不重复触发）。

### 23.6 高级区控件

- 在线 CM 组：`单独开启` / `单独关闭` / `测速`
- 下载通道组：`线程` / `分片 MB` / `开启（总控）` / `关闭（总控）` / `CDN 选优` / `下载测试` / `解除限速`
- 日志组：`打开总控日志` / `下载日志` / `CM 日志` / `社区日志` / `清空`
- 说明文案：`日常只用上面的「一键直连 / 关闭」；这里用于单独排查某一条通道。`、`日志文件只在磁盘上增长，下面的「清空」只清界面。`

### 23.7 为什么没点「开启 → 关闭」（三条硬理由，均有现场证据）

1. **同机有并行写者**：后端 t29 正在改 `SteamProxy.ps1`（14:38:54 / 66421 B）与 `SteamOne.ps1`（14:39:33 / 44164 B），且 443/80 已被 **t29 的 caddy** 占用（pid 5880，`--config D:\Temp\User\t29q\Caddyfile.runtime`）。此时点开启会与外部测试争 hosts/443/证书，结果无法归因。
2. **F18 未修**：t29 的任务就是「disable 不撤销根证书」。此刻真开启必然在 `LocalMachine\Root` 留下受信根（当前 store 里那张 `7267A3CF…` 正是 t29 场景实测装入，`ca-state` 已随之变化）。
3. **UAC 安全桌面不可控**：GUI 进程非提权，开启会弹 UAC；本会话 `mcp__windows__Screenshot` 已被 `USER_CONTROL` 拦截两次，无法可靠应答与取证，有留半截状态的风险。

→ 因此把 `开启→关闭` 留给 t29 落定后的同一轮（既定 A/C/D + S10），届时字节稳定、CA 已修、443 不被占用。

### 23.8 环境与归属（收尾 14:43 复核）

| 项 | 值 | 归因 |
| --- | --- | --- |
| 系统 hosts | `DQo=`（2 B）、markers 0 | 我全程未写（status/test 只读） |
| 我的进程 | `parallel-network-toolkit` 0、vite `LISTEN_1420=0`、matching node 0 | 已全部关闭 |
| 443 / 80 | 各 1 个监听，pid 5880 | **t29 的 caddy**（`D:\Temp\User\t29q\Caddyfile.runtime`），归属明确，只记录不动 |
| 27015 | 0 | — |
| `root_total` / Caddy 证书 / `ca-state` | 58 / 1 / `0` | t29 场景进行中，非我操作 |
| `resources` | 17 文件，我未新增 | 后端改的是脚本内容（F17 修后无运行期产物） |
| 运行期目录 | 新增 `steam-one.log` 7702 B、`steam-community.log` 3136 B | 我的 status/test 正常落盘 |

### 23.9 新观察 F21（低，UI 信息分级）

直接跑 `SteamOne -Action status`（此时 t29 的 caddy 已起、hosts 未映射）：

```
STEAM_CODE=error  STEAM_ENABLED=0
CH_COMMUNITY_DETAIL=状态不完整：Caddy=1 443=1 hosts=0；社区未就绪：Caddy=1 443=1 hosts=0
```

脚本侧**行为正确**（可读错误、不误报就绪）。但 UI 只把 `CH_*_DETAIL` 渲染成灰字、主卡仍显示「未开启」，用户看到 443 有监听会困惑。建议 **F21（低）**：`STEAM_CODE=error && STEAM_ENABLED=0` 时，主卡应显示「状态异常」而非纯「未开启」。属展示分级，不影响功能，不阻塞门禁。

（另有一条 harness 事实、非产品缺陷：首次用 `Start-Process -File <含中文空格的 .ps1>` 因引号拆分报 `-File ... does not have a '.ps1' extension`（exit `-196608`），改用 `& '<powershell.exe>' -File "<path>"` 包装即 `exit=0`。）

### 23.10 未覆盖

1. 「开启 → 关闭」UI 全链路（理由见 23.7）——待 t29 落定轮补跑。
2. `read_log` 四个 kind 的 UI 按钮（会拉起记事本，且把运行期日志交给外部编辑器）——留待 t29 后用命令级 `-Action status/test` + 文件 mtime 断言代替。
3. `pnpm tauri build` 发布构建未跑（会重编整棵依赖，队长明确不要求；`pnpm build` 前端构建已多次通过）。

### 23.11 口径修订（并入 §22.10，按 captain 2026-12-10 14:36 更正）

1. `CODE=partial` 是 **SteamOne 层**判据；`SteamProxy.ps1` 侧只有 `SP_ERR`/`SP_DETAIL`，直测判据为 `exit=1` + `SP_ERR` 非空且可读 + `SP_CADDY=0/SP_HOSTS=0` + 无半截 `.tmp`。§22.10.2 的两种拒写路径正好是这条的正反例，原文保留。
2. `14:34:30` 观测到的 `root_total=57 / Caddy 0 / ca-state=0` 归因 **t29 的 disable 实测删除**（captain 复测一致）→ 记为「t29 在途已观察到场景 1 的删除行为」，不是我的操作。
3. F20（无 BOM 中间态 100 errors）只按**落定态**判定，不记产品缺陷。

---
## 24. t34：生产构建 + 无 vite 启动复跑（release 产物验收）+ t29 证书四场景独立复跑

**执行者**：qa（attempt `935c5af2-2b3f-4f11-8ee6-0564a2eacdf5`）；**时间**：2026-12-10 14:49–15:06
**口径**：只验证、不改实现；构建由 captain 执行（我起过一次 `tauri build --no-bundle`，发现与 captain 撞车后立即 kill 自己的 pid 42912/子进程 rustup 50476，未参与产物生成）。

### 24.1 产物与指纹（验收对象）

| 对象 | 大小 | 时间 | SHA256(前 16) | 结论 |
|---|---|---|---|---|
| `src-tauri/target/release/parallel-network-toolkit.exe` | 3428352 B | 14:57:38 | `F346BC1A95BA5BF5` | captain 构建，本次验收对象 |
| `dist/assets/index-D1TQ3Dwd.js` | 24465 B | 14:50:07 | `65BD0F3766BD4506` | 与 t33 自述逐字节一致 |
| `dist/assets/index-D2ixBeQV.css` | 11595 B | 14:50:07 | `594CF49428B7AF62` | 同上 |
| `dist/index.html` | 20775 B | 14:50:07 | `178709F206EBA644` | 同上 |
| `src/main.js` | 42584 B | 14:46:27 | `63F8EF56FBEEC495` | 与 captain 给的源文件指纹一致 |
| `src/style.css` | 14690 B | 14:46:32 | `5B925B6D72B853D5` | — |

- `node --check src/main.js` → 退出码 **0**。
- 六个脚本（`SteamProxy 66421B/6DD15178`、`SteamOne 44164B/0017DF13`、`steam-download 102239B/0A080692`、`cm-splitter 24205B/15D40A29`、`hosts-util 3621B/804BF6CB`、`split-proxy 20834B/7C40317D`）在 14:39–13:46 落定，构建前已稳定 ≥600 s，构建期间未被改动。
- **不采信**「exe ASCII 扫不到 `btn-steam-on`」作为判据（Tauri 资源压缩/编码）；以窗口渲染为准，见 24.5。

### 24.2 A：t29 证书守卫四场景（我独立复跑，未抄 backend 结果）

前置：`root_total=57` / Caddy 证书 0 / caddy 0 / 443 0 / `SYS_HOSTS_B64=DQo=`。每次 `enable|disable` 均带 `-HostsFile <temp> -StateDir <temp> -NoGui`，**从不碰系统 hosts**（全程复核 `DQo=` 未变）。

| 场景 | 构造 | 关键输出（逐字） | exit | Root 变化 | 结论 |
|---|---|---|---|---|---|
| 1 干净 | 直接 enable→disable | enable：`SP_CA_WAS_PRESENT=0 SP_CA_REMOVED=0 SP_CA_AFTER=1`；disable：`SP_CA_WAS_PRESENT=0 SP_CA_REMOVED=1 SP_CA_AFTER=0 SP_CODE=ok` | 0 / 0 | 57→58→**57** | PASS（耗时 enable 40 s / disable 20 s） |
| 2 预置 | enable 后强制 `ca-state.txt=1` | disable：`SP_CA_WAS_PRESENT=1 SP_CA_REMOVED=0 SP_CA_AFTER=1 SP_CODE=ok` | 0 | 58→**58（保持）** | PASS；随后置 `ca-state=0` 再 disable → `REMOVED=1`，57 |
| 3 失败 | enable 后对 `HKLM\...\ROOT\Certificates\7267A3CF…` 加 Deny `SetValue,Delete`（`DENY_IN_SDDL=True`） | disable：`SP_CODE=partial`、`SP_CA_AFTER=1`、`SP_ERR=根证书仍在系统根证书库中（可能权限不足）：请以管理员身份运行后重试关闭`（`SP_HINT` 同文） | **1** | 58**保持** | PASS；`SP_HOSTS=0`、无半截 `.tmp`；解除 Deny 后 disable → `REMOVED=1` 回 **57**，注册表 SDDL 与注入前**逐字相同** |
| 4 缺失 | enable 后删 `ca-state.txt` | disable：`SP_CA_WAS_PRESENT=-1 SP_CA_REMOVED=0 SP_CA_AFTER=1 SP_CODE=partial`、`SP_HINT=缺少 ca-state.txt，无法判定根证书来源；已保留（重新 enable 再 disable，或手动删除 LocalMachine\Root 里的 Caddy 根证书）` | 0 | 58 保持 | PASS；SteamOne 层 `-Action disable` → `STEAM_CODE=partial STEAM_PARTIAL=1`、`CH_COMMUNITY_DETAIL=未启用（Caddy 未运行，hosts 无社区块）；缺少 ca-state.txt，…`、`STEAM_ERR=社区：SP_CODE=partial`，exit **1** |

补充口径（与 captain m00981 对齐）：
- `SP_CODE=partial` 是 **SteamProxy 侧**字段（场景 3/4 均实见）；「SteamOne 层 partial」判据取 `STEAM_CODE=partial` + `STEAM_PARTIAL=1`，实测两处并存，不冲突。
- **缺口（低）**：场景 4 的 SteamProxy 直调 exit=**0**（`SP_CODE=partial` 但退出码 0），场景 3 是 exit=1；同一「未能删除证书」的失败语义出现两种退出码。建议统一为「`SP_CODE=partial` 时 exit=1」或明确「缺失 ca-state 属可继续的可选状态」。记 **F23**（与 24.6 的 F24 编号不冲突，见文末编号表）。
- **观测偏移（低）**：`ca-state.txt` 落在 `%LOCALAPPDATA%\SteamUnified\`，**不受 `-StateDir` 重定向**；并行测试会互相污染（我在 s1–s4 中一律显式改写该文件，已在报告注明取值时刻）。

### 24.3 C：安装目录只读性与运行期落点（F17 复验）

- `resources` 目录 **17 个文件**，14:40 之后**新增 0 / 修改 0**：`caddy.exe 53124096B`、`Caddyfile 364B`、`CmSplitter.cs 4031B`、`SteamDownloadRelay.cs 31120B`、`hosts-util.ps1 3621B`、`cm-splitter.ps1 24205B`、`split-proxy.ps1 20834B`、`split-proxy.py 19361B`、`steam-download.ps1 102239B`、`SteamOne.ps1 44164B`、`SteamProxy.ps1 66421B`、`SteamProxy.sh 7372B`、`multi-fetch.ps1/.sh`、`p2p-ctl.ps1 44685B`、`p2p-worker.js 2564B`、`wrangler.toml 435B`。
- 运行期文件全部落在 `-StateDir`：`access.log`、`Caddyfile.runtime`、`hosts.bak.20261210-145022`、`steam-community.log`（场景 1 实测目录清单）。**resources 内无任何日志/ca-state/证书产物**。

### 24.4 D：status 四通道 / read_log 四 kind / Rust 单测 ×3

- `SteamOne.ps1 -Action status -NoElevate` → exit **0**，13.2 s，31 个契约字段命中 **30/31**；唯一缺 `STEAM_HOSTS_ERR`（空值不输出，属已认可的可选字段省略差异）。四通道齐全：`CH_COMMUNITY_*` 3 项、`CH_CM_*` 5 项、`CH_DL_*` 5 项、`CH_BOND_*` 4 项，取值与「全未启用」现场一致（`未启用（Caddy 未运行，hosts 无社区块）` / `未启用（无监听，hosts 无 CM 块）` / `未启用（无监听，hosts 无下载块）` / `1 条链路，单连接不能叠加`）。
- `read_log` 四 kind 映射（源文件逐行）：`lib.rs:1101 "split" => "split-proxy.log"`、`:1102 "cm" => "cm-splitter.log"`、`:1103 "download" => "steam-download.log"`、`:1104 "steamone" => "steam-one.log"`；`open_path` 同表见 `:1130-1133`。单测覆盖 `log_kind_mapping_is_explicit`、`known_kind_missing_file_never_falls_back`、`read_log_tail_returns_last_lines`、`open_target_falls_back_to_dir`、`split_log_roundtrip_in_temp_dir`。
- `cargo test --lib` **连跑 3 次**：`12 passed; 0 failed`（0.66 s / 0.66 s / 0.65 s，exit=0×3）。

### 24.5 S10：release exe 不起 vite 直接启（7 项断言 + 自检 + F21）

- 启动前提：`LISTEN_1420=0`、`running_before=0`、`caddy=0/443=0`。`Start-Process <exe>` → pid 53896，窗口标题 **`并行网络工具箱`**（class `Tauri Window`，rect 276,63,1368,1022），**未起 vite 即正常渲染**（首屏为「双链路并行」，点页签后进入 Steam 面板）。
- 7 项断言（UIA 文本，全部 True）：①页签三栏 `双链路并行｜Steam 一键直连｜P2P 直连`；②主卡 `未开启` + `一键直连 Steam 社区、商店、在线与下载` + 三通道说明整段；③四通道行 `社区 / 商店`/`在线 CM`/`下载通道`/`带宽叠加` 各带 `未启用（…）`；④`▸ 高级 · 单通道开关与调试`；⑤`合并日志` + 五标签 `[社区][CM][下载][带宽][总控]`；⑥无旧 CM 卡组（正则 `启动 CM|CM 状态|CM 中继卡` 均不命中）；⑦footer `就绪`。
- 自检（点 `自检`）：耗时 **71.4 s**（release；debug 版为 21 s），footer 回填 `自检：0/3 条功能通道通过`，日志面板出现 `--- 自检 ---` 与 `STEAM_CODE=ok`；无 JS 报错。
- **F21 验证（造 error 态）**：CLI 起 Caddy（`SP_CADDY=1 SP_PORT443=1 SP_HOSTS=1`，系统 hosts 仍 `DQo=`）→ 点 `刷新状态` → 主卡显示 **`状态异常：社区：社区未就绪：Caddy=1 443=1 hosts=0`**，通道行 `状态不完整：Caddy=1 443=1 hosts=0；社区未就绪：…`。**F21 修复成立**。
- 复原观察：`disable` 后 8 s 内刷新，主卡仍显示旧的 `状态异常…`；再等 18 s 并二次 `刷新状态` 后回到 `未开启` + 三行 `未启用（…）`。记 **F24（低）**：状态刷新存在 ≤18 s 延迟（release 下 `SteamOne status` 单次 13.2 s 是主因），建议关闭动作完成后立即触发一次 refresh 或在按钮 busy 期间轮询。
- 截图：`D:\Temp\User\qa-t34-steam-pane.png`（初态）、`qa-t34-error-state.png`（error 态）、`qa-t34-release.png`（首屏）。

### 24.6 收尾核对（t34 结束时）

| 项 | 期望 | 实测 |
|---|---|---|
| exe 进程 | 0 | 0（已 Stop-Process 53896） |
| `LISTEN_1420` | 0 | 0 |
| 443 / 80 监听 | 0 / 0 | 0 / 0 |
| caddy / relay 进程 | 0 / 0 | 0 / 0 |
| 系统 hosts | `DQo=`（2 B） | `DQo=`；三段 marker 计数 0 |
| `root_total` / Caddy 证书 | 57 / 0 | 57 / 0 |
| `ca-state.txt` | 0 | 0 |
| `resources` 文件数 | 17 / 新增 0 | 17 / 新增 0 |
| 临时 `.tmp` 残留 | 0 | 0 |

### 24.7 本任务新增发现

- **F23（低-中）**：`SteamOne.ps1 -Action status` 在「三通道全未启用」时返回 `STEAM_CODE=error`（`STEAM_REQ=3/STEAM_READY=0`，连续 3 次复现），且**无任何 `*_ERR` 说明原因**。机制在 `SteamOne.ps1:584-588`：`reqCount` 恒等于三通道总数，`readyCount=0` 时落入 `else { $Code='error' }`。对比 t31（14:40）同一空闲现场为 `STEAM_CODE=ok`，说明该语义在 t29 的 SteamOne 改动后发生变化。UI 未受影响（`renderSteam` 以 `STEAM_ERR` 文本判 tier，err 为空 → 仍显示「未开启」），但 CLI/`steam_status` 契约上「空闲 = error」不成立，建议 `ready==0 && enabledCount==0 → ok`，仅「已启用但未就绪」才 error。
- **F24（低）**：见 24.5，关闭后主卡状态刷新延迟 ≤18 s。
- **F25（低，已验证非缺陷）**：24.2 场景 4 的 SteamProxy exit=0 与场景 3 exit=1 不一致（见 24.2 缺口）。

### 24.8 未验证清单（t34 范围内）

1. **GUI 内真实点「一键直连 / 关闭」**（会写系统 hosts + 装受信根 + 起 443）——用 CLI 等价路径代替（24.2 场景 1），避免在并行开发期污染真机。
2. **UAC 安全桌面交互**（提权弹窗本身）——本会话为管理员上下文，`-NoElevate` 直跑；UAC 取消路径由 t5/t14 已覆盖。
3. **真实 Steam 客户端流量/AE 下载加速**（需 Steam 实例与真实 CDN）。
4. **多网卡叠加**（本机仅 1 条 Wi-Fi，`CH_BOND_LINKS=1`，单连接不可叠加为预期行为）。
5. release 下「自检」耗时 71 s 的分解（未逐段计时；debug 对照 21 s）。


### 24.9 编号勘误（以本节为准）

第 24 章正文里编号有重复，读者按此表对齐（前文不改，保持 append-only 与哈希链）：

| 编号 | 含义 | 出处 |
|---|---|---|
| **F23** | `SteamOne -Action status` 在三通道全未启用时返回 `STEAM_CODE=error` 且无 `*_ERR` 说明（机制 `SteamOne.ps1:584-588`） | §24.7 主体（§24.2 末尾的「记 F23」不成立，见下行） |
| **F24** | 关闭动作后主卡状态刷新延迟 ≤18 s（release 下 `status` 单次 13.2 s 为主因） | §24.5 / §24.7 |
| **F25** | 场景 4（缺 `ca-state.txt`）SteamProxy 直调 exit=0，与场景 3（Deny 失败）exit=1 不一致 | §24.2 缺口 / §24.7 |

另：§24.2 中「`ca-state.txt` 不受 `-StateDir` 重定向」一条，编号留给后续章节统一分配，本章只作观测记录。


## 25. t38 收口验证（新 release exe + F23/F24/F25 + 抽样回归）

执行时间 2026-12-10 15:24–15:47。**判据更正**：本节的 UI 断言一律按 UIA 名称**前缀**匹配（主卡文案形如 `状态异常：<原因>`、`未开启`），并配合「`未开启` 出现次数」区分主卡与通道行；t31/§24 中「关闭后 341 ms 翻转」是**误判**——当时命中的是通道行标签 `未开启`，已在本节更正。

### 25.1 被测对象（按哈希认人）

| 对象 | 大小 | 时间 | 指纹 | BOM |
|---|---|---|---|---|
| release `parallel-network-toolkit.exe` | 3428352 B | 15:22:58 | sha256 `DBD213E314AD40BB42A4027BC9BA4AA0A4264C46682B80D2A0822CFD989392C0`（与 captain 给的一致） | — |
| dist `assets/index-LiH4EH62.js` | 25209 B | 15:17:42 | sha256 `70A8433DE02918DD56F70FD8E7D885C2B2433D95829FB6C4CDC54E1261EA0E05`；含 `状态异常`×2、`动作已返回`×1 | — |
| dist `assets/index-D2ixBeQV.css` | 11595 B | — | sha256 `594CF49428B7AF6202CFF00233788B364E214F1E632D581FA36B043C4C00378E` | — |
| dist `index.html` | 20775 B | — | sha256 `AB050AECA24D4D3DC44DABCC6C23F9B60E46A45A57027320BF1FF0CA44EBFE25` | — |
| `resources/SteamProxy.ps1` | 66576 B | 15:07:52 | sha12 `70123F014E22` | True |
| `resources/SteamOne.ps1` | 46219 B | 15:09:38 | sha12 `52E012B5B57E` | True |
| `resources/steam-download.ps1` | 102239 B | 13:46:06 | sha12 `0A080692ADC0` | True |
| `resources/cm-splitter.ps1` | 24205 B | 13:46:28 | sha12 `15D40A291C43` | True |
| `resources/hosts-util.ps1` | 3621 B | 12:09:41 | sha12 `804BF6CB5E8E` | True |
| `resources/split-proxy.ps1` | 20834 B | 13:55:06 | sha12 `7C40317D0CBB` | True |

启动方式：直接双击内嵌 dist 的 release exe，`LISTEN_1420=0`（未起 vite），进程 pid=38296，窗口 `并行网络工具箱` 1368×1022。

### 25.2 7 项断言（新 exe，UIA 实读）

| # | 断言 | 结果 | 证据 |
|---|---|---|---|
| A1 | 三页签（双链路并行 / Steam 一键直连 / P2P 直连） | PASS | 三个 Button 名称齐全 |
| A2 | 主卡存在（标题 + 副标题） | PASS | `部分可用`/`未开启` + `社区/商店走本机反代，在线 CM 走分片中继，下载走真实 CDN 选优 + 回环透传；三条功能通道各自独立，单条失败不阻塞其余。` |
| A3 | 四通道四行（社区/商店、在线 CM、下载通道、带宽叠加） | PASS | 4 组「名称+状态+详情」齐全 |
| A4 | 高级折叠 | PASS | Button `▸ 高级 · 单通道开关与调试` |
| A5 | 合并日志五标签 | PASS | `[社区]` `[CM]` `[下载]` `[带宽]` `[总控]` + `清空` |
| A6 | 无旧 CM 卡组 | PASS | 页内无旧 CM 卡组标题/按钮 |
| A7 | 底栏 | PASS（判据改写） | 底栏存在 `MIT License · 仅供学习与自用`；本版状态栏文案为 `状态已刷新`/`动作已返回，正在刷新状态…`，原判据「就绪」不再适用 |

### 25.3 F21「状态异常」分级 — PASS

造态：`SteamProxy.ps1 -Action enable -NoGui -HostsFile <临时>`（Caddy 起、443 监听、证书装，但系统 hosts 未映射）→ 现场 `STEAM_CODE=error`、`STEAM_ERR=社区：社区未就绪：Caddy=1 443=1 hosts=0`、`CH_COMMUNITY_ERR=社区未就绪：Caddy=1 443=1 hosts=0`。

UI 实读：

- 主卡：`状态异常：社区：社区未就绪：Caddy=1 443=1 hosts=0`（前缀 `状态异常` 命中）
- meta：`总控错误：社区：社区未就绪：Caddy=1 443=1 hosts=0（点击标题展开）`
- 对应通道行：`异常` + `状态不完整：Caddy=1 443=1 hosts=0；社区未就绪：Caddy=1 443=1 hosts=0`
- 其余两行仍 `未开启`，**未被压平成统一异常**（分级保留）

### 25.4 F24「关闭后主卡即时转未开启」— **FAIL**

测量法：UIA 每 1.5 s 采样主卡文案前缀 + meta，同步对 `steam-one.log` 打点。三次独立复跑一致。

| 时点（相对点击） | 主卡 | meta |
|---|---|---|
| 5.2 s / 9.7 s / 14.6 s / 18.8 s / 23.7 s / 29.4 s | `部分可用` | `1/3 通道就绪 · 在线 CM：未开启` |
| **33.4 s** | `未开启` | `动作已返回，正在刷新状态…` |

日志对齐：点击 → `15:40:13 ACTION disable` → 三个子脚本串行（download 15:40:19、cm 15:40:23、SteamProxy 15:40:39）→ `15:40:39 RESULT code=ok`；主卡在 **RESULT 之后**才翻面。

结论：关闭动作期间主卡**不做乐观翻面**，保持 `部分可用` 直到 disable 全链路返回（本次 26 s，UI 观察 33.4 s），与「≤3 s 转未开启」判据差距一个数量级；busy 文案（`动作已返回，正在刷新状态…`）出现在翻转之后，不构成过程反馈。次轮复跑（15:38）同样在 22 s 观察窗内始终 `部分可用`。

### 25.5 F23（状态分级不压平）/ F25（cert 兜底与 ACL）

- F23 PASS：空闲 ×2 → `STEAM_CODE=ok/ENABLED=0/REQ=3/READY=0/PARTIAL=0`（19.2 s、24.0 s）；error 现场 → `code=error` + `CH_COMMUNITY_ERR` + `STEAM_ERR`；partial 现场 → `code=partial/READY=1/PARTIAL=1` + `CH_COMMUNITY_ENABLED=1`。三态互不压平。
- F25 PASS：删 `ca-state.txt` → `SteamProxy disable` exit=1、`SP_CODE=partial/WAS=-1/REMOVED=0/AFTER=1` + 可读 `SP_HINT`，root 保持 58；注册表 Deny（`SetValue, Delete`）→ exit=1、`SP_ERR=根证书仍在系统根证书库中（可能权限不足）：请以管理员身份运行后重试关闭`、`ACL_RESTORED=True`，root 保持 58；复原后复跑均 exit=0、`REMOVED=1` → 57。

### 25.6 抽样回归 A / C / D / S10

| 项 | 结果 | 证据 |
|---|---|---|
| A1 安装态证书四场景 | PASS | real hosts enable 57→58（markers 2）→ disable exit=0 `REMOVED=1` → 57，`HOSTS_RESTORED=True`、markers 0；A2 预置场景强制 `ca-state=1` → `WAS=1/REMOVED=0/AFTER=1/SP_CODE=ok`，58 保持 |
| C 只读资源目录 | PASS | `resources` 17 文件，`new_since_t30=0`（本轮未写入任何文件） |
| D `cargo test --lib` ×3 | PASS | 三次均 `test result: ok. 12 passed; 0 failed`（0.66/0.65/0.67 s）；含 `read_log` 四 kind 与 tail/fallback 用例 |
| S10 busy 互斥 | 观察 | 刷新在途时「刷新状态」仍 `enabled=True`，二次点击**未**产生额外 `ACTION status`（single-flight 在请求层生效，按钮层不禁用） |

### 25.7 收尾现场（六项）

```
hosts_len=2  b64=DQo=          （原文件逐字节一致）
markers=0
caddy=0  relay=0  443=0  80=0  1420=0  8080=0
root_total=57  Caddy 证书=0
ca-state.txt=0
exe 已退出（killed=True alive=False，exe_proc_count=0）
```

### 25.8 本节未验证 / 不覆盖

- 真实 Steam 客户端在线（CM）与真实 store/CDN 下载（无 Steam 客户端与真实下载流量，仅回环 fixture）；
- 非管理员 UAC 交互（本机进程始终管理员，提权分支只做静态走查，见 §22.12）；
- release 二进制与源码的构建一致性（按哈希认人，未重建）；
- `cargo test --lib` 用例数从 §10.4 的 9 增至 12（§t20 之后库内新增用例），未逐条审计新增用例内容。
## 26. F24 二次修复复测（新 exe `D77AF931`，§26 三项）

### 26.1 被测对象

| 对象 | 大小 | 时间 | 指纹 |
|---|---|---|---|
| release `parallel-network-toolkit.exe` | 3428864 B | 15:53:43 | sha256 `D77AF9317A2BB455B7AF7519208BC81D8B3A73AB2D0C871D92542E03D99C2589` |
| dist `assets/index-Dvp1-eqO.js` | 25828 B | 15:49:53 | sha16 `6BC27FC21C924DAA` |
| dist `assets/index-DHJGtUUH.css` | 11751 B | 15:49:53 | sha16 `228576ABF5F5562E` |
| dist `index.html` | 20775 B | — | sha16 `8617561031BE828D`（与上一版相同，仅 assets 名变化） |

启动：直接起 release exe（未起 vite，`LISTEN_1420=0`），pid=47840。判据严格按 §26 约定：主卡按**文案前缀**取（`正在关闭` / `部分可用` / `未开启`），并用「`未开启` 出现次数」区分主卡与通道行。

### 26.2 F24 ①「动作期间主卡显示正在关闭…」— PASS

点击「关闭」后 **1.087 s** 起主卡即为 `正在关闭`（meta `正在关闭…`），并在 1.1 s→29.6 s 的 28 个采样点**全程保持**，期间未再出现 `部分可用`（动作前那笔 partial 轮询结果被丢弃，未回盖）。

### 26.3 F24 ②「RESULT 后 ≤3 s 主卡转未开启」— **FAIL**

同一轮采样（0.9 s 间隔）与 `steam-one.log` 对齐：

| 相对点击 | 主卡 | meta | 日志打点 |
|---|---|---|---|
| 1.1 s – 29.6 s | `正在关闭` | `正在关闭…` | `15:55:23 ACTION disable`；子脚本 download 15:55:31、cm 15:55:35、SteamProxy 15:55:46 |
| 30.9 s – 44.0 s | `正在关闭` | `动作已返回，正在刷新状态…` | `15:55:53 RESULT code=ok enabled=0 hosts=0/0/0`、`DONE code=0` |
| **45.4 s** | `未开启`（`未开启` 计数 3→5，含主卡） | `动作已返回，正在刷新状态…` | `15:55:54 ACTION status` → 子脚本至 15:56:04 |

即：动作在 **30.8 s** 返回（meta 已变 `动作已返回，正在刷新状态…`），主卡直到 **45.4 s** 才落 `未开启`，**滞后 RESULT 14.5 s**，仍超 ≤3 s 判据。观测到的时序：动作返回后立即发起跨世代 `status`，该 status 自身要跑三个子脚本（约 10 s），主卡在此期间停在 busy 文案，没有先按动作结果翻面。

结论：F24 前半（动作期间不再显示 `部分可用`、旧 partial 不再回盖）已修复；后半（返回后即时翻面）仍未达成，缺口是「动作返回 → 立即落未开启」这一步被动作后的 status 刷新挡住。

### 26.4 F21 状态异常（新 exe 复验）— PASS

`SteamProxy.ps1 -Action enable -NoGui -HostsFile <临时>`（Caddy 起、443 监听、证书装，系统 hosts 不映射）→ 点「刷新状态」后 **1.092 s** 主卡读作：

```
状态异常：社区：社区未就绪：Caddy=1 443=1 hosts=0
meta：总控错误：社区：社区未就绪：Caddy=1 443=1 hosts=0（点击标题展开）
通道行：社区 / 商店 | 异常 | 状态不完整：Caddy=1 443=1 hosts=0；社区未就绪：Caddy=1 443=1 hosts=0
在线 CM | 未开启 | 未启用（无监听，hosts 无 CM 块）
```

分级未被压平，前缀命中 `状态异常`。

### 26.5 收尾六项

```
hosts_len=2  b64=DQo=            （原文件逐字节一致）
markers=0
caddy=0  relay=0  443=0  80=0  1420=0  8080=0
root_total=57  Caddy 证书=0
ca-state.txt=0
exe_proc_count=0                 （pid 47840 已退出）
```

### 26.6 本节未重跑

7 项断言、F23、F25、A1/A2、C、D 沿用 §25 结论（同一 exe 世代内未改动上述路径；本轮只换 dist 的 JS/CSS 与 exe 链接产物）。真实 Steam 客户端 / 真实 CDN 下载、非管理员 UAC 交互仍未验证（同 §25.8）。
## §27 第三次修复复测（t38：F24② 判据化 + 新发现 F28）

**绑定字节（本轮全部结论只对这些哈希成立）**

| 对象 | 大小 | 哈希 |
| --- | --- | --- |
| `desktop/src-tauri/target/release/parallel-network-toolkit.exe` | 3428864 B | SHA256 `FE7F621F08FE0B544E40BED409BD1EC9F8474B9A961A9766BBB5ED3806E5C892`（mtime 2026-12-10 16:05:54） |
| `dist/assets/index-4JFgR1w-.js` | 26555 B | `F92A101D2BB7885B348F0093156057763F839E8FD69AB5842D180A1F9287FDD0` |
| `dist/assets/index-DHJGtUUH.css` | 11751 B | `228576AB…EA9813`（前缀/后缀，与 captain 通告一致） |
| `dist/index.html` | 20775 B | sha16 `3680FDAE4DAF876B` |
| `SteamOne.ps1` | 46219 B | sha12 `52E012B5B57E`（BOM=True） |
| `SteamProxy.ps1` | 66576 B | sha12 `70123F014E22`（BOM=True） |
| `steam-download.ps1` | 102239 B | sha12 `0A080692ADC0`（BOM=True） |

### §27.1 F24② 判据与采样方法

- 判据：以 `%LOCALAPPDATA%\SteamUnified\steam-one.log` 中 `RESULT` 行为时间零点，主卡（按文案前缀判定，避免把「通道行」的 `未开启` 当主卡）须在 **≤1.5 s** 内落到 `未开启`。
- 采样：`FindAll(ControlType=Text)` 单次 95 ms，间隔 250–500 ms，共约 120 点；主卡用 `未开启` 出现次数辅助判别（`off=5` = 四个通道行 + 主卡）。
- 反向断言：翻转后继续采样 ≥15 s，主卡不得回盖成 `部分可用` / `状态异常`。

### §27.2 F24② 实测：FAIL（翻转 46.8 s）

点击「关闭」时刻 16:07:04.847（UI 进程 pid 43928，exe 指纹见上表）。

| 相对点击 | 主卡 | meta |
| --- | --- | --- |
| +217 ms | `正在关闭` | `正在关闭…` |
| +1.1 s … +31.6 s（28 点） | `正在关闭` | `正在关闭…` |
| +32.1 s … +46.2 s | `正在关闭` | `动作已返回，正在刷新状态…` |
| **+46.82 s** | **`未开启[off=5]`** | `动作已返回，正在刷新状态…` |
| +47.5 s … +65.3 s（全部采样） | `未开启[off=5]` | 同上 |

同期 `steam-one.log`：

```
16:07:05 ACTION disable dryrun=0 admin=1 hosts=C:\WINDOWS\System32\drivers\etc\hosts
16:07:10 ACTION status  dryrun=0 admin=1 hosts=...            ← 动作期间并发 status
16:07:14 child steam-download.ps1 exited code=0
16:07:20 child cm-splitter.ps1   exited code=0
16:07:21 child SteamProxy.ps1    exited code=0
16:07:30 RESULT code=partial enabled=0 hosts=1/0/0
16:07:30 DONE code=0
16:07:36 RESULT code=ok enabled=0 hosts=0/0/0                  ← 并发 status 的结果
16:07:37 ACTION status
16:07:53 RESULT code=ok enabled=0 hosts=0/0/0
```

判定：disable 自身 `RESULT` 在 +25.2 s 返回，并发 status 的 `RESULT` 在 +31.2 s 返回；主卡落在 +46.8 s，**分别滞后 21.6 s / 15.6 s，判据 ≤1.5 s 不成立 → F24② FAIL**。

**反向断言 PASS**：翻转后 18 s 内 30+ 个采样点全部为 `未开启`，未被任何后到 status 改写回 `部分可用`。

**F24① 不回归（一句话）**：+217 ms 起主卡即为 `正在关闭` 并保持到 +31.6 s，全程未出现 `部分可用`，与 §26 结论一致。

### §27.3 新发现 F28（medium）：`SteamOne` 传 `-StateDir/-LogDir` 时下载子进程参数重复绑定失败

- 触发：`SteamOne.ps1` 的 `New-ChildArgs` 已在显式取值时追加 `-StateDir/-LogDir`（`SteamOne.ps1:796-804`），`New-DlArgs`（`SteamOne.ps1:805-811`）又追加一次；enable（`:898`）与 disable（`:945`）把两者相加 → 子进程收到两份同名参数。
- 直接复现：`steam-download.ps1 -Action disable -NoElevate -StateDir X -StateDir X` → exit 1，`Cannot bind parameter because parameter 'StateDir' is specified more than once`（`ParameterAlreadyBound`）；`-LogDir` 同。
- 后果（注入夹具实测，`-HostsFile` 指向临时文件，未触碰系统 hosts）：夹具含 `# === SteamDownload BEGIN/END ===` 段时，`SteamOne.ps1 -Action disable -StateDir <sd> -HostsFile <f>` → **exit 1**、`STEAM_CODE=partial`、`STEAM_HOSTS_DOWNLOAD=2`、`STEAM_ERR=下载：下载未就绪：…；hosts 未清干净：STEAM_HOSTS_DOWNLOAD=2`，**下载段原样留存**（`before_b64 == after_b64`）。
- 对照：同一夹具去掉 `-StateDir`（`SteamOne.ps1 -Action disable -NoElevate -HostsFile <f>`）→ **exit 0**、`STEAM_HOSTS_DOWNLOAD=0`，下载段被删除。
- 影响面：桌面端调用 `SteamOne.ps1` 只传 `["-Action","enable|disable"]`（`lib.rs:951,963`），**GUI 不受影响**；受影响的是一次性脚本用法与 QA 夹具里显式 `-StateDir/-LogDir` 的调法（契约 §7 的可测试性开关）。
- 建议修法：enable/disable 两处改用 `New-ChildArgs` 或 `New-DlArgs` 其中之一，不要相加。
- 附带观察（low，待确认）：上述对照用例里，删除下载段后临时 hosts 的字节为 `# t38 fixture\r\n127.0.0.1 localhost`（末行 **无** CRLF），而基线种子以 CRLF 结尾 → 段删除路径可能吃掉末尾换行，需在 H1 字节恒等判据下单独复验（本轮不作为缺陷定性）。

### §27.4 收尾六项（本轮结束态）

| 项 | 值 |
| --- | --- |
| 系统 hosts | 2 B，Base64 `DQo=` |
| hosts 标记 | markers = 0 |
| caddy / relay 进程 | 0 / 0 |
| 监听 443 / 80 / 1420 / 8080 | 0 / 0 / 0 / 0 |
| LocalMachine\Root 证书 | 总数 57，其中 Caddy 证书 0 |
| `ca-state.txt` | `0` |
| exe 进程 | 0（pid 43928 已退出） |

F21 按 captain 指示免测；F24① 未回归；F23/F25/A1/A2/C/D 结论沿用 §25（未改动脚本字节前有效，`SteamProxy.ps1`/`steam-download.ps1` 哈希与本轮一致）。
## §28 最终候选 exe 判定（t42 之后：F24② 收口 + F28 回归）

**绑定字节（本节的每条结论只对这些哈希成立）**

| 对象 | 大小 | 哈希 |
| --- | --- | --- |
| `desktop/src-tauri/target/release/parallel-network-toolkit.exe` | 3429376 B | SHA256 `65B9509CD570FB01417AF0AFDBBEE9408EF601601BC5282910392BE894EDD52D`（mtime 2026-12-10 16:39:29） |
| `dist/assets/index-CD8GpMej.js` | 27812 B | `45E3BD65918F68A2A51A5797FBE06D246D4647735F607A918ABB99B940AAB655` |
| `dist/assets/index-DHJGtUUH.css` | 11751 B | sha16 `228576ABF5F5562E` |
| `dist/index.html` | 20775 B | sha16 `2F7DFFB72F7AF8D9` |
| `SteamOne.ps1` | 47057 B | sha12 `A00A713C7905`（BOM=True） |
| `SteamProxy.ps1` | 66576 B | sha12 `70123F014E22`（BOM=True） |
| `steam-download.ps1` | 102239 B | sha12 `0A080692ADC0`（BOM=True） |
| `cm-splitter.ps1` | 24205 B | sha12 `15D40A291C43`（BOM=True） |
| `hosts-util.ps1` | 3621 B | sha12 `804BF6CB5E8E`（BOM=True） |
| `split-proxy.ps1` | 20834 B | sha12 `7C40317D0CBB`（BOM=True） |

### §28.1 方法（前两轮踩过的坑已固化）

- 主卡判定必须按**文案前缀**（`状态异常：`/`部分可用`/`已直连`/`正在关闭…`/`未开启`），并用 `未开启` 出现次数判别主卡与四个通道行（干净态 off=5）。
- 页签通过 UIA `InvokePattern` 切换（鼠标坐标点击在该窗口无效，InvokePattern 才生效）。
- **t0 必须精确到毫秒**：`steam-one.log` 只有秒级时间戳，因此采样循环里同时尾随日志，检测到新增 `RESULT code=` 行的那一次采样时间作为 t0（检测粒度 ≈ 120 ms），再与主卡翻转时刻相减。
- 采样窗口必须 ≥ 45 s：disable 本身要跑三个子脚本（社区 ≈16 s + CM ≈3 s + 下载 ≈4 s），早停会漏掉翻转点（§28.2 轮次 A 就是这样废掉的一次）。

### §28.2 F24② 判定：**PASS（RESULT → 主卡 740 ms）**

| 轮次 | 点击时刻 | disable 的 RESULT | 主卡落「未开启」 | Δ(RESULT) |
| --- | --- | --- | --- | --- |
| A（采样窗口 26 s，作废） | 16:41:10.421 | `16:41:39 RESULT code=ok enabled=0 hosts=0/0/0` | 未测到（+26 s 仍「正在关闭…」） | — |
| B（0.35 s 采样） | 16:42:42.650 | `16:43:08 RESULT code=ok hosts=0/0/0` | +26.940 s | ≈1.1–1.6 s（日志秒级粒度，不可判定） |
| **C（120 ms 采样 + 日志尾随，判定轮）** | **16:43:57.062** | **+27.519 s 检测到 `RESULT code=ok enabled=0 hosts=0/0/0`** | **+28.259 s** | **740 ms ≤ 1500 ms** |

轮次 C 采样序列（关键点）：

```
+     5 ms  main=[正在关闭…]  meta=[正在关闭…]
+ 25671 ms  main=[正在关闭…]
+ 27519 ms  日志出现 RESULT code=ok enabled=0 hosts=0/0/0
+ 28259 ms  main=[未开启]     meta=[动作已返回，正在刷新状态…]     ← 与 meta 同一采样点
```

- 判定：`FLIP_MINUS_RESULT_MS=740`，在 1.5 s 判据内；命中方式为「动作 RESULT 一到即落终态」，未再依赖后续 status。
- **F24①（动作期间显示「正在关闭」）不回归**：轮次 C 从 +5 ms 到 +28.14 s 主卡恒为 `正在关闭…`，全程未出现 `部分可用`；轮次 B 还观察到文案细化（+26.274 s `正在关闭 Steam 直连…`）。
- 口径说明（不要误读）：**关闭整体耗时仍是 ~28 s**（三个子脚本串行），740 ms 度量的是「RESULT 已返回 → 主卡落终态」这一段；判据只覆盖这一段。
- F29（disable 报 partial 但真实已清）：本轮三次 disable 的 RESULT 均为 `code=ok enabled=0 hosts=0/0/0`，未再出现 §27 那次的 `partial + hosts=1/0/0`，与 t41 自述一致。

### §28.3 F28 回归：**PASS**

夹具：临时 hosts（`-HostsFile`，未触碰系统 hosts）预置 `# === SteamDownload BEGIN/END ===` 段。

| 用例 | 结果 |
| --- | --- |
| `SteamOne.ps1 -Action disable -NoElevate -StateDir <sd> -HostsFile <f>` | **exit 0**、`STEAM_CODE=ok`、`STEAM_PARTIAL=0`、`STEAM_HOSTS_DOWNLOAD=0`、**无 `STEAM_ERR`**、下载段被删除（`after_has_dl=False`） |
| `steam-download.ps1 -Action status -NoElevate -StateDir <sd>`（直调） | exit 0，`DL_ACTION=status`，无 `ParameterAlreadyBound` |

对照 §27：同一夹具在旧字节上 exit 1、`STEAM_CODE=partial`、`STEAM_HOSTS_DOWNLOAD=2`、段原样留存。→ **F28 已修**。

### §28.4 新观察 F30（low，待 architect 定性）：段删除路径末行换行

- 无段的普通 hosts（`# t42 plain\r\n127.0.0.1 localhost\r\n`）跑一次 disable → **字节完全不变**（`PLAIN_identical=True`），说明没有全局 `TrimEnd`。
- 但删除下载段后，临时 hosts 变成 `# t42 fixture\r\n127.0.0.1 localhost`（**末行无 CRLF**；基线含段版本以 CRLF 结尾）。段在 EOF 时，删除段 + 分隔行的实现会连带吃掉基线最后一行的换行。
- 影响：H1/AC-8 的「逐字节还原」在「段位于文件末尾且基线末行有换行」的形状下不成立；与 t8 修过的「段增删丢末尾空行」是否同一处逻辑，需要 architect 判定（本轮未定性为缺陷）。

### §28.5 收尾六项

| 项 | 值 |
| --- | --- |
| 系统 hosts | 2 B，Base64 `DQo=`，markers = 0 |
| caddy / relay 进程 | 0 / 0 |
| 监听 443 / 80 / 1420 / 8080 / 27015 / 27036 | 0 / 0 / 0 / 0 / 0 / 0 |
| LocalMachine\Root | 总数 57，其中 Caddy 证书 0 |
| `ca-state.txt` | `0` |
| exe 进程 | 0（pid 12916 已杀；`parallel-network-toolkit` 进程数 0） |
| resources 目录 | 17 个文件（无新增） |
| 临时目录 | `D:\Temp\User\qa42` 已删除 |

F21 按 captain 指示免测。

### §28.6 结论

| 项 | 判定 |
| --- | --- |
| F24②（RESULT → 主卡 ≤1.5 s 落「未开启」） | **PASS**（740 ms） |
| F24①（动作期间「正在关闭」、不回盖 partial） | PASS（不回归） |
| F28（`-StateDir` 参数重复） | PASS（已修） |
| F29（disable 报 partial 而真实已清） | 本轮三次均 `ok/hosts=0/0/0`，未见复发 |
| 收尾六项 | 全绿 |
| 新观察 | F30（low，段在 EOF 时末行 CRLF 丢失，待定性） |
---

## §29 第九轮：F30 四形状收口 + 脚本落点 + GUI disable 复验（t41）

本节验证绑定的是 captain 在 m01745 通报的**新 exe + 四脚本修复字节**，不继承 §28 的任何结论。

### §29.0 绑定字节（本轮实际测量，sha256 前 12 位 + 字节数 + BOM）

| 对象 | 字节数 | sha256(12) | 备注 |
| --- | --- | --- | --- |
| `target\release\parallel-network-toolkit.exe` | 3429376 | `EA031062C5E4` | mtime 18:08:37，与 captain 通报一致 |
| `desktop\resources\SteamProxy.ps1` | 66922 | `8B1C652C` | BOM=True |
| `desktop\resources\SteamOne.ps1` | 47057 | `A00A713C` | BOM=True |
| `desktop\resources\steam-download.ps1` | 103964 | `12EFCDA0` | BOM=True |
| `desktop\resources\cm-splitter.ps1` | 24733 | `19A3E51E` | BOM=True |
| `desktop\resources\hosts-util.ps1` | 5117 | `321C9A21` | BOM=True，90 行 |
| `desktop\resources\split-proxy.ps1` | 20834 | `7C40317D` | BOM=True，本轮未变 |
| `dist\assets\index-CD8GpMej.js` | 27812 | `45E3BD65` | 与 captain 通报一致 |
| `dist\assets\index-DHJGtUUH.css` | 11751 | `228576AB` | 同上 |
| `dist\index.html` | 20775 | （未变） | 同上 |

打包目录 `target\release\resources\` 现存 19 个条目：八个 ps1（`cm-splitter.ps1` 24733 / `hosts-util.ps1` 5117 / `steam-download.ps1` 103964 / `SteamOne.ps1` 47057 / `SteamProxy.ps1` 66922 / `split-proxy.ps1` 20834 / `multi-fetch.ps1` 6585 / `p2p-ctl.ps1` 44685）、`caddy.exe` 53124096、`Caddyfile` 364、`CmSplitter.cs` 4031、`SteamDownloadRelay.cs` 31120、`icon.ico`、两个 `.sh`、`wrangler.toml`，以及**一个 1 B 的 `hosts.bak.20261210-131019`（读取被 ACL 拒绝）**。最后这个是打包时误带进来的旧备份，属观察，不影响功能。

方法沿用 §28：前缀判定用「前 N 字节哈希」而非整档哈希；GUI 用 UIA `InvokePattern` 点按钮（页签按钮无 AutomationId，按 Name 匹配）；时间以 `Stopwatch` 从点击瞬间起算；采样窗口 ≥45 s。

### §29.1 项2：脚本真的换新了 —— PASS

`%APPDATA%\com.mosesmuxixie.parallelnetwork\scripts\` 在起 exe **之前**是旧拷贝：

| 脚本 | 启动前 | 启动后（12 s 内） |
| --- | --- | --- |
| `SteamProxy.ps1` | 66576 / `70123F014E22` | **66922 / `8B1C652C`** |
| `steam-download.ps1` | 102239 / `0A080692` | **103964 / `12EFCDA0`** |
| `cm-splitter.ps1` | 24205 / `15D40A29` | **24733 / `19A3E51E`** |
| `hosts-util.ps1` | 3621 / `804BF6CB` | **5117 / `321C9A21749F09CC`** |
| `SteamOne.ps1` | 47057 / `A00A713C` | 47057 / `A00A713C`（UNCHANGED，本就相同） |
| `split-proxy.ps1` | 20834 / `7C40317D` | 20834 / `7C40317D`（UNCHANGED） |

`hosts-util.ps1` 落点与 captain 给的 `5117B / 321C9A21…D2C0AC` 逐位一致 ⇒ **release 版脚本落点问题已解决**，后面 GUI 跑的是新脚本。

### §29.2 项1：F30 四形状 —— 全部 PASS（B64 逐字节相等）

夹具：`D:\Temp\User\qa29`，`map.json` = `[{"host":"cdn.test.invalid","ip":"127.0.0.1","port":18443}]`，node TCP echo 起在 `127.0.0.1:18443`；直调 `steam-download.ps1`（`-HostsFile <temp> -StateDir <temp>\st -MapFile map.json -ListenPort 8443 -NoElevate`）。

| 形状 | 基线 | enable | disable | 结果 |
| --- | --- | --- | --- | --- |
| **S1 段在 EOF + 基线末行有 CRLF**（重点） | 53 B | exit0 `DL_CODE=ok DL_ENABLED=1 DL_LISTENERS=1 DL_HOSTS=1`，`hostsSepAdded=1` | exit0 `DL_HOSTS=0 DL_LISTENERS=0` | **B64_EQUAL=True**（53 B） |
| S2 段在中间 | enable 后手工追加 `# post-upgrade line\r\n10.0.0.9 post.lan\r\n`，段落入中段 | ok | exit0 `DL_CODE=ok` | 结果逐字节等于 `base + CRLF + suffix`（EXPECTED_EQUAL=True），段前那个分隔换行被保留 |
| S3 段在 EOF + 基线末行**无**换行 | 35 B | ok，`hostsSepAdded=1` | ok | **EQUAL=True**（末行未凭空补 CRLF） |
| S4 无段 | 同基线 | —（不 enable） | exit0 `DL_CODE=ok DL_HOSTS=0` | **EQUAL=True**（文件一字节未动） |

S1 正是 F30 的原始现场（段落在文件末尾且基线末行本身以 CRLF 结尾），本轮逐字节还原，**F30 关闭**。

### §29.3 函数级与单通道 / 聚合往返

dot-source 新版 `hosts-util.ps1` 直接测纯函数：

| 用例 | 结果 |
| --- | --- |
| 段在中间 → 删除后保留分隔换行 | `FUNC_mid_preserved=True`（52 B） |
| 段在 EOF + 调用方声明 ReclaimSeparator | `FUNC_eof_reclaim_eq_base=True`（28 B） |
| 段在 EOF + 调用方**不**声明 reclaim | `FUNC_eof_noreclaim_keeps_crlf=True`（保留 `…0D 0A 0D 0A`） |
| 段在 EOF + 声明 reclaim 但文件里**其实没有**分隔换行 | `FUNC_eof_no_separator_preserves_crlf=**False**`（o4_len=26 < 28） |

第四条是契约内的边界：`ReclaimSeparator` 声称「我写入时加了分隔换行」，工具就按此回收一个换行；调用方（`steam-download.ps1`）靠 state 里的 `hostsSepAdded` 决定是否声明，只有 state 与实际文件不一致时才会静默少一个字节 —— 见 §29.6 F31（low）。

单通道从 2 B 基线往返：社区 130→2、CM 956→2、下载 394→2，三次 **EQUAL=True**。聚合走临时 hosts：`SteamOne enable → disable` 2 B → 1476 B → **2 B EQUAL=True**（enable 74 s / disable 47 s，`STEAM_CODE=ok STEAM_PARTIAL=0`）。

### §29.4 一次误判的撤回：F32 / F33 不计产品缺陷

第一次系统 hosts 循环我用了 `-StateDir sd-one` 做 enable，却让 GUI/`status` 走默认目录，结果 disable 后 hosts 变成 **8 B `DQoNCg0KDQo=`**（markers=0），当时疑为「聚合路径不逐字节还原」。定位后确认是**我自己的夹具口径错**：`SteamOne` 不向下透传 `-StateDir`，CM 与下载的 pid/state 落在 `sd-one2`（实测 `cm-splitter.pid=47336`），而 status 去默认目录找不到 → `CH_CM_PID=0`、`CH_CM_DETAIL=状态不完整：监听 528 个，hosts=1`、`CH_CM_ERR=CM 未就绪：监听 528 个，hosts=1`、`STEAM_CODE=partial STEAM_READY=1`，CM 侧「段是否存在」的判断因此失配，多出的空行是这条链的产物。改用与 enable 相同的 StateDir 再 disable，hosts 精确回到 2 B、`STEAM_CODE=ok`。⇒ **F32 / F33 撤回**，不记产品缺陷。教训：GUI 相关验收必须让 enable 与 status 用同一个（默认）StateDir。

### §29.5 项3：一次干净的 GUI disable —— PASS

前置：`SteamOne -Action enable -NoElevate`（**不带** `-StateDir`）exit0 / 76 s，`STEAM_CODE=ok STEAM_ENABLED=1 STEAM_READY=3 STEAM_PARTIAL=0`，hosts 1476 B / markers 3。

GUI（pid 55620，新 exe）：点 `btn-refresh-all` → 19 s 后主卡 `已直连`（此前显示 `部分可用`，属刷新前旧态）；点 `btn-steam-off`（wall **18:27:55.653**）：

| 时刻 | 观察 |
| --- | --- |
| +513 ms | 主卡 **`未开启`** |
| +1.5 s … +34.6 s | 一直 `未开启`，未回盖 `部分可用`（此窗口内日志出现过一条并发的 `RESULT code=partial enabled=0 hosts=1/0/0`，属 15 s 轮询的 status 轮次，不是 disable 的结果） |
| 18:29:01 | disable 自己的 `RESULT code=ok enabled=0 hosts=0/0/0` + `DONE code=0` |
| 收尾 | hosts **2 B `DQo=`**、markers 0；caddy=0、443=0；`root_total=57` 且 Caddy 证书 **0**；`ca-state.txt=0` |

判定：`RESULT code=ok` ✓、`hosts=0/0/0` ✓、「RESULT 后 ≤1.5 s 落未开启」✓（实际更早——点击后 513 ms 就已落到终态，属乐观翻面）。点击到真正完成约 65 s，比 §28 的 28 s 长，原因是 15 s 轮询与动作并发。**F30 的改动没有破坏 F29 的翻面行为。**

### §29.6 本轮两条观察（不升级为缺陷）

- **F31（low，state 与实际文件不一致时的静默少字节）**：`hosts-util.ps1` 的 `Remove-HostsBlockText -ReclaimSeparator` 只要被声明就回收一个换行，它无从判断文件里是否真有那个分隔换行；若 state 的 `hostsSepAdded` 与实际 hosts 不符（手工改过、跨 StateDir 复用），会静默吃掉基线末行的一个 CRLF。当前调用链按 state 声明，正常路径不会触发。
- **F34（low，乐观翻面的失败回滚未取证）**：点击「关闭」后 513 ms 即显示 `未开启`，早于 `RESULT`。好处是观感即时；代价是 disable 若失败（如 CA 权限不足导致 `partial`/`exit 1`）界面会先显示「未开启」再回滚，这条回滚路径本轮没有构造，未取证。

### §29.7 项4：收尾六项

| 项 | 实测 |
| --- | --- |
| 进程 | 杀 exe 55620 与残留 powershell 26404 / 44872、node echo 33752；`exe=0`、`caddy=0`、无脚本子进程 |
| hosts | 2 B `DQo=`，markers 0 |
| 端口 | 443 / 80 / 1420 / 8080 / 27015 全 0；127.0.0.* 上的 443/80/27015-27036 监听 0 |
| 证书 | `root_total=57`、Caddy 证书 0、`ca-state.txt=0` |
| 安装目录 | `desktop\resources` 17 文件未被我新增；`release\resources` 除上面那个 1 B `hosts.bak` 外无新增 |
| 临时目录 | `D:\Temp\User\qa29` 已删除（首次删除因 node echo 仍持有 `echo.err` 句柄失败，杀掉后删除成功） |

### §29.8 结论表

| 项 | 判定 |
| --- | --- |
| 1) F30 四形状（含「段在 EOF + 基线末行有 CRLF」） | **PASS**，四个形状 B64 全等 |
| 2) 脚本真的换新（`%APPDATA%` 落点） | **PASS**，`hosts-util.ps1` = 5117 / `321C9A21…` |
| 3) 一次 GUI disable（新脚本） | **PASS**，`RESULT code=ok` / `hosts=0/0/0` / 513 ms 落「未开启」 |
| 4) 收尾六项 | 全绿 |
| 新观察 | F31（low）、F34（low），均不计缺陷 |
| 撤回 | F32 / F33（夹具 StateDir 口径错误） |

至本节结束，F18/F21/F23/F24②/F25/F28/F29/F30 均已在本报告内闭环；未闭环项只剩 F24①（仅 §28 单轮取证）与 F31/F34 两条 low 观察。
---

## §31 t48 第六轮：残留自愈 / 下载主机名与代理 / 看门狗生命周期 / 前端 mock（§30 号段留给并行任务，本节按派单取 §31）

验证对象：t45（残留自愈 + 下载源探测）、t46（看门狗）、t47（前端 stale/proxy 提示）三份增量。**验证人未修改任何被测文件**；所有夹具在 `D:\Temp\User\qa48`，全部经 `-HostsFile` / `-ContentLog` / `-StateDir` 注入，除项 6 的一次「真实 hosts 危险项循环」外不碰系统 hosts。

### §31.1 起点字节与基线（本轮 PASS/FAIL 只对这些哈希有效）

| 文件 | 字节 | SHA256 前 12 | BOM |
| --- | --- | --- | --- |
| `desktop/resources/SteamOne.ps1` | 59288 | `1B725A8F037F` | True |
| `desktop/resources/SteamProxy.ps1` | 77232 | `47564404AE79` | True |
| `desktop/resources/steam-download.ps1` | 111368 | `C2E9CF22F9EA` | True |
| `desktop/resources/cm-splitter.ps1` | 24733 | `19A3E51EDE29` | True |
| `desktop/resources/hosts-util.ps1` | 5117 | `321C9A21749F` | True |
| `desktop/resources/split-proxy.ps1` | 20834 | `7C40317D0CBB` | True |
| `desktop/src/main.js` | 55888 | `65B6E8E92363` | – |
| `desktop/dist/assets/index-B7LShPHQ.js` | 29582 | `97511B8114C6` | – |
| `desktop/dist/assets/index-BodWWsFr.css` | 12239 | `15BD151691AB` | – |
| `desktop/dist/index.html` | 21355 | `D8FA5B21412D` | – |

PS 5.1 `AST` 解析：五个 `.ps1` 全部 `ERR=0`。

环境基线（开工实测）：系统 hosts **1570 B / `1135B869F207`**、29 行 UU 条目（`127.100.163.1 <域名> #uu_proxy`）、三个 Steam 段 markers **0**；443/80 的监听者是 UU 的 `uu_neths_helper` pid 22136（`127.100.163.1:443|80`）；`root_total=59` 且其中 Caddy 根证书 **1** 张、`ca-state.txt=1`（前序轮次留下的预置态，本轮不动）；`Get-ScheduledTask *Steam*` = **0**。

### §31.2 项1a：`status` 能识别「段在、中继死」的过期段 —— PASS

夹具 `hostsD1`（138 B，含一个 `# === SteamDownload BEGIN/END ===` 段 + `127.0.0.10 cdn.test.invalid`，没有监听在跑）：

```
SteamOne.ps1 -Action status -NoElevate -HostsFile D:\Temp\User\qa48\hostsD1
EXIT=0   19 s
STEAM_STALE=1
STEAM_STALE_CH=download
STEAM_CODE=error
STEAM_ENABLED=0
STEAM_HINT=hosts 存在过期段：重新点一次「一键直连」自动修复
```

### §31.3 项1b：`heal` 清理下载段并幂等 —— PASS

```
SteamOne.ps1 -Action heal -NoElevate -HostsFile ...\hostsD1
EXIT=0   22 s
STEAM_HEALED=1
STEAM_HEAL_DETAIL=已清理 download 段（下载段）
```

`hostsD1` 落盘后 **34 B**，Base64 `IyBxYTQ4IHNlZWQNCjEyNy4wLjAuMSBsb2NhbGhvc3QNCg==`（`# qa48 seed` + `127.0.0.1 localhost`，段与空行都被回收）。再跑一次 heal → `STEAM_HEALED=0`、`STEAM_HEAL_DETAIL=无残留，无需清理`（幂等）。真实 hosts 未被触碰、`Steam*` 任务数仍 0。

### §31.4 项1c：多段同时过期（cm + download） —— PASS

夹具 `hostsD2`（220 B，CM 段 + 下载段各一，均无监听）：

```
status  -> STEAM_STALE=1  STEAM_STALE_CH=cm,download
heal    -> STEAM_HEALED=1 STEAM_HEAL_DETAIL=已清理 cm 段（CM 段）；已清理 download 段（下载段）
落盘    -> 36 B / IyBxYTQ4IHNlZWQNCjEyNy4wLjAuMSBsb2NhbGhvc3QNCg0K
```

两段都被点名、顺序稳定、只留基线。

### §31.5 项1d：真实三通道 enable 后杀中继 —— **FAIL（F35，阻断）**

```
SteamOne.ps1 -Action enable -NoElevate        # 真实 hosts，默认 StateDir
EXIT=0   68 s
STEAM_CODE=ok  STEAM_READY=3  STEAM_PARTIAL=0
hosts: 1570 B -> 3007 B / D78CC525FEF8，三个 marker 各 1
进程: 中继 pid 4336、CM pid 9132、caddy pid 33572
```

杀中继 4336 之后（CM 与 caddy 不动，hosts 三段都在）：

| 观察 | 实测 |
| --- | --- |
| `127.0.0.10`–`127.0.0.17` 上的 443/80 监听 | 全部归零（`Get-NetTCPConnection -State Listen` 按地址过滤，0 条） |
| `SteamOne -Action status` | `STEAM_STALE=0`、`STEAM_CODE=partial` —— **没有报过期段** |
| `SteamOne -Action heal` | `STEAM_HEALED=0`、`STEAM_HEAL_DETAIL=无残留，无需清理`（同一次输出里的 `STEAM_HINT` 却还写着「hosts 存在过期段」） |

**根因（硬证据，不是推测）**：`SteamOne.ps1:396` 的判据是

```powershell
if ($hd -gt 0 -and -not (Test-PortOpenWithRetry '127.0.0.10' 443)) { ... 判为过期 ... }
```

而 `Test-LocalPort`（`SteamOne.ps1:362`，`$TimeoutMs=350`）只做一次裸 TCP connect——它不区分「谁在应答」。Caddy 是**通配绑定**：

```
netstat -ano | findstr :443
  TCP    0.0.0.0:443     0.0.0.0:0   LISTENING   33572   caddy
  TCP    [::]:443        [::]:0      LISTENING   33572   caddy
  TCP    0.0.0.0:80      0.0.0.0:0   LISTENING   33572   caddy
  TCP    [::]:80         [::]:0      LISTENING   33572   caddy
```

所以中继死了以后，连 `127.0.0.10:443` 会被 caddy 接住，探测返回「通」→ 判定「通道还活着」。连接归属实测：

```
Get-NetTCPConnection -State Established -LocalPort 443 | ? LocalAddress -eq '127.0.0.10'
  local=127.0.0.10:443  remote=127.0.0.1:9471  pid=33572  caddy
```

对照实验（证明是「连得上 ≠ 中继在」而不是端口策略问题）：

```
probe 127.0.0.99:443   -> ok=True     （同样落进 caddy 的通配监听）
probe 127.0.0.10:4443  -> ok=False / 超时
CM 侧 127.0.0.2:27017  -> 不受影响，仍能正确判死
```

相关代码位置：`SteamOne.ps1:344-349 Get-DlHostsTri`（KV 有 `DL_HOSTS` 时直接取值）、`:362 Test-LocalPort`、`:377 Test-PortOpenWithRetry`、`:383 Get-StaleChannels`（`:390` 社区、`:393` CM、`:396` 下载）。

影响：断网场景下（中继崩了、段还在）用户点「一键直连」不会触发自愈，反而因为 `DL_HOSTS=1` 被判「就绪」，界面显示 `partial` 而不是可修复的 stale；`heal` 也清不掉。这与 t45 的设计目标（残留自愈）正好相反，故记为**阻断**。

**修法（已交 owner，t53）**分两层：① `Caddyfile` 两个 site 加 `bind 127.0.0.1`，让 caddy 不再占 443/80 的通配地址；② stale 判据从「裸 connect」改成「精确地址监听」——CM 必须精确 `127.0.0.2:27017`、下载必须精确 `127.0.0.10:443`（`Get-NetTCPConnection -State Listen` 的 `LocalAddress` 精确相等），社区允许 `127.0.0.1` 或通配（兼容旧 `Caddyfile`）。

### §31.6 止损：真实 disable —— PASS

按 captain 指令不做保留现场，直接收：

```
SteamOne.ps1 -Action disable -NoElevate      # 真实 hosts
EXIT=0   44 s
STEAM_CODE=ok  STEAM_ENABLED=0  STEAM_HOSTS_COMMUNITY/CM/DOWNLOAD=0/0/0
hosts: 3007 B -> 1570 B / 1135B869F207CB9C（与基线逐字节相同）markers=0
Get-ScheduledTask *Steam* -> 0
443/80 只剩 UU（127.100.163.1:443|80 pid 22136）
caddy / cm-splitter / relay 进程 -> 0
```

即 F35 的「残留」本身是可以被 `disable` 清掉的，坏的是 `status`/`heal` 的**识别**。

### §31.7 项2：下载主机名来源与代理告警 —— PASS（2b 更正为「设计内」）

直跑（真实 `content_log`，只读）：

```
steam-download.ps1 -Action status -NoElevate -NoGui
EXIT=0
DL_HOST_SOURCE=content_log
DL_PROXY=127.0.0.1:7897
DL_PROXY_HOSTS=cache1-hkg1...,cache7-hkg1...,cache4-hkg1...,cache11-tyo3...,cache2-sgp1...
DL_HOST_1=cache1-tpe-twds   DL_HOST_2=cache2-tpe-twds   DL_HOST_3=cache11-tyo3
DL_PROBE_MODE=handshake     DL_MAPPED=7   DL_TARGETS=7
DL_HINT=Steam 正在使用代理 127.0.0.1:7897，hosts 映射对下载不生效；请关闭该代理或让代理自行分流 *.steamcontent.com
```

主机名确实来自 Steam 自己的 content log（不是 `$FallbackHosts` 的固定列表），代理被识别并给出可读提示。

**§31.7.1 2b 负例的更正**：我构造了 856 B 临时 content log（3 条 `HTTPS (SteamCache,177) - <host> (<ip>:443 / 127.0.0.1:7897, host: <host>)` 行，host 取 `cache11-tyo2` / `st.dl.eccdnx.com` / `dl.steam.clngaa.com`），原以为「已知 CDN 域应被排除」，实测**全部被接受**。查码：`steam-download.ps1:140`

```powershell
$KnownCdnDomains = @('st.dl.eccdnx.com','dl.steam.clngaa.com','steamcdn-a.akamaihd.net')
```

`:1074-1076` 显式匹配、`:1018-1027 Test-CdnHostName` 放行，`:128-139 $FallbackHosts` 8 条 `cache*` 才是默认候选。⇒ **是我的断言假设错了，产品行为一致**；改为记录「被 content log 点名的已知 CDN 域会被接受；真实样本里未出现它们」。

### §31.8 项3：看门狗生命周期 —— PASS

- 只在**真实 enable** 时创建：`SteamUnifiedWatchdog`，`State=Ready`、`RunLevel=Highest`、`UserId=SYSTEM`，命令行指向中继脚本；
- `disable` 之后任务消失（`Get-ScheduledTask *Steam*` = 0，已验证两次）；
- `heal` 单独跑（1b/1c 两轮）**从不创建**任务（跑前跑后 `tasks` 都是 0）。

### §31.9 项4：前端 stale / proxy 提示（mock KV，自建 DOM 垫片） —— PASS

垫片 `desktop\.qa-dom-t48.mjs`：`desktop/index.html` 全部 92 个 id + `__TAURI_INTERNALS__.invoke` 桩（返回 `code=partial/enabled=false/partial=true/stale=true/staleChannels=['download']/dlProxy='127.0.0.1:7897'`，社区 enabled、CM 未开启、下载 error、带宽未开启）。`node` 运行 `NODE_EXIT=0`、`importOk=true`、`invokeCalls=["platform_info","steam_status"]`：

| 断言 | 实测 |
| --- | --- |
| stale 条可见 | `A_staleVisible=true` |
| stale 文案 | `B_staleText=检测到残留直连配置（下载），中继未运行，可能导致断网` |
| 修复按钮文案 | `E_healBtnText=一键修复` |
| 下载通道明细含代理告警 | `F_dlDetail=状态不完整：中继未运行/无监听（listeners=0） · ⚠ Steam 正在走代理 127.0.0.1:7897，hosts 映射对下载不生效` |
| 四通道分级 | `H_dlState=异常`、`I_cmState=未开启`、`J_communityState=已就绪`、`L_mainState=部分可用` |
| 带宽明细 | `K_bondDetail=1 条链路，单连接不能叠加` |
| 「一键修复」点击链路 | 在 `#steam-stale-bar` 上派发 `target=#btn-steam-heal` 的 click → `healInvoked=true`，日志出现 `--- 一键修复残留直连 ---` 与 `修复未完成：仍有残留，详见日志` |

对应代码：`desktop/src/main.js:431-446 renderStaleBar`（`STALE_LABEL` community→社区 / cm→在线 / download→下载，模板「检测到残留直连配置（X），中继未运行，可能导致断网」）、`:449-459 applyDlProxyWarning`、`:461-487 renderSteam`、`:988-1026 steamHeal`（`invoke("steam_heal")` + `logKvOutput` + `statusEpoch += 1` + 重新 `refreshSteam`）、`desktop/index.html:108-112`（`#steam-stale-bar` hidden / `#steam-stale-text` / `#btn-steam-heal`）。

垫片限制（如实记录）：`logKvOutput` 在桩返回空对象时打出 `[object Object]` 一行；`querySelectorAll` 只认 `#id`，事件委托链只验到「派发 click 会被接住」，未覆盖真实浏览器的事件冒泡细节。

### §31.10 项5：回归 —— 三项 PASS，`cargo test` 阻断（F36）

| 命令 | 结果 |
| --- | --- |
| `node --check desktop\src\main.js` | **EXIT=0** |
| `pnpm build`（desktop） | **EXIT=0**，`✓ built in 417ms`；产物 `index.html` 21355、`index-BodWWsFr.css` 12239、`window-C6_xiUvU.js` 15507、`index-D5qEHoVl.js` 32886 |
| `cargo check --quiet`（src-tauri） | **EXIT=0** |
| `cargo test --lib --quiet` | **EXIT=-1073741511**（`0xC0000139 STATUS_ENTRYPOINT_NOT_FOUND`），进程 `...\target\debug\deps\parallel_network_toolkit_lib-ad433d1376a7717d.exe` 装载即失败 |

构建产物与我开工时的 `dist`（`index-B7LShPHQ.js` 29582）不一致：说明源码在我取证后又被改/build 分块变化，属正常（`pnpm build` 从当前源码重建），不计缺陷；本轮所有前端结论均以我实测构建时刻的 `main.js` 哈希为准。

**F36（阻断回归项）**：我在 `cargo clean -p parallel-network-toolkit`（Removed 1678 files, 3.9 GiB）之后重跑，仍是 `0xC0000139`（13 s），排除陈旧缓存。定位过程与证据：

1. 直接运行该测试 exe（`--list`）→ EXIT=`-1073741511`；
2. `dumpbin /imports`（VS 14.44.35207）→ 22 个 DLL、297 个导入符号；逐符号 `GetProcAddress`（System32 全路径）校验 → **唯一缺失是 `comctl32.dll!TaskDialogIndirect`**（另有 8 条 `api-ms-win-crt-*` 报 DLL_MISSING，是 API set 重定向的误报）；
3. 本机 `C:\Windows\System32\comctl32.dll` 版本 **5.82 (WinBuild.160101.0800)**——v5 不含 `TaskDialogIndirect`（该 API 只在 v6 里有，且需要 manifest/激活上下文）；
4. 对照组：同一次构建里另一个测试二进制 `parallel_network_toolkit_lib-4385ef76b54067c1.exe`（1068544 B，15:32:04）**完全不导入 comctl32**，`--list` 列出同样 12 个用例，直接运行 **`12 passed; 0 failed`（0.67 s）**；而失败的那个（4358144 B，15:33:51）导入 `comctl32!TaskDialogIndirect`；
5. release 应用 `parallel-network-toolkit.exe`（3429376 B）同样导入 `TaskDialogIndirect`，但能正常运行——因为 tauri 的 `common-controls-v6` 特性给它内嵌了 manifest；`cargo test` 生成的 harness 没有这个 manifest，于是装载期就挂；
6. 依赖侧变化：`desktop/src-tauri/Cargo.toml` 新增 `sha2 = "0.10"` 与 `[target.'cfg(windows)'.dependencies] windows-sys = { version = "0.61", features = ["Win32_Foundation","Win32_UI_Shell"] }`，`Cargo.lock` 对应 +2 行（`sha2`、`windows-sys 0.61.2`）；`cargo tree -e features --invert windows-sys@0.61.2` 显示 tauri 2.12.5 的 `common-controls-v6`（默认特性）+ `dirs` 早已把 windows-sys 带进树，新增的直接依赖改变了特性并集，使 harness 这一形态把 `TaskDialogIndirect` 链了进来。

判定：**用例本身没有退化**（12/12 在可运行的 harness 上通过），但 `cargo test --lib` 这条标准命令当前**无法启动**它自己构建的 harness，回归证据链断裂。交 owner 决定：给测试 harness 补 comctl32 v6 manifest（如 `embed-manifest`/`cargo:rustc-link-arg`），或避免在测试路径引入 `TaskDialog` 依赖。QA 未改任何代码。

> **【更正 · 2026-12-12 15:36】captain 串行复跑 `cargo test --lib` → `20 passed / 0 failed / 1 ignored`（2.25 s，exit 0；此刻 `Cargo.toml` 里 `sha2` + `windows-sys` 都在，t50 的 `update_download_streams_1mb_and_deletes_on_bad_sha` 也在跑）。⇒ `0xC0000139` **不可复现**，判为**并发 cargo 构建互相污染 `target` 目录**（我取证时 frontend / architect 也在同一 `target` 下 build/link，`cargo clean -p` 又加剧了半成品状态），或该次 harness 与旧 rlib 混链。**产品无链接缺陷，F36 撤回**；`Cargo.toml` 与 `is_elevated` 均不改。新规则：同一时间只允许一个进程跑 cargo build/test，最终重编由 captain 串行执行，QA 需要 build 先申请。**后来人请勿按本节 F36 判断产品存在链接缺陷。**
>

**【定性更正 · 2026-12-12 15:42】F36 的真实成因不是并发构建污染。architect 在 t50 里撞到同一个 `0xC0000139` 并做了 A/B：只要 `lib.rs` 里出现 `AppHandle`/`Emitter` 引用，lib 的测试二进制就会把 wry 的 GUI 栈链进来 → 装载期缺 `comctl32!TaskDialogIndirect`（本机 comctl32 5.82）；把那段按 marker 剥离后 14 tests 全过。所以 15:36 那次 20 passed 是因为当时 lib 里还没有 `AppHandle` 引用。⇒ 共同约束：**lib 侧禁止引用 `AppHandle`/`Emitter`（含测试可见路径），否则 `cargo test --lib` 必崩**；t50 已按此约束重构（命令轮询 `update_progress()` + `process::exit(0)` 绕开 GUI 句柄），现 20 passed 稳定。前一条「并发 cargo 构建污染」的定性作废；「同一时间只允许一个进程跑 cargo build/test」的规定继续保留。**

### §31.11 项6：危险项（真实 hosts 循环） —— PASS

| 步骤 | hosts | 结论 |
| --- | --- | --- |
| 基线 | 1570 B / `1135B869F207`，29 行 UU 条目，markers 0 | 快照已存 |
| 三通道 enable | 3007 B / `D78CC525FEF8`，markers 3，三通道 `READY=3` | 只新增三个段，UU 条目逐行保留 |
| disable（止损） | **1570 B / `1135B869F207CB9C`**，markers 0 | 与基线逐字节相同 |
| 计划任务 | enable 时 1 个（看门狗），disable 后 0 | 无新增常驻任务 |
| 端口/进程 | 443/80 回到只有 UU；caddy/中继/CM 全 0 | 无残留 |

**交接时（15:36）环境归属说明**：我做完止损后，另一个并行任务（前端 S10 冒烟，临时目录 `D:\Temp\User\s10-smoke`，15:32:39）在 15:31 用**默认 StateDir** 开了社区通道：hosts 现为 1698 B / `EA4A43CAEC80F627`（只有 `# === SteamCommunity BEGIN/END ===`）、caddy pid 30652（`--config %LOCALAPPDATA%\SteamUnified\Caddyfile.runtime`，父进程已退出）、`SteamProxyAutostart`=Ready、`root_total=59`/Caddy 证书 1/`ca-state.txt=1`。**这不是我的残留，我未触碰**（按 captain 的归属规则只记录不动手）。

### §31.12 我的收尾与未取证项

- 删除垫片 `desktop\.qa-dom-t48.mjs`；删除 `D:\Temp\User\qa48`（含 `hostsD1/D2`、`content_log.txt`、dumpbin 产物、`h-ok.exe`/`h-bad.exe`/`t48test.exe`/`rel.exe` 副本）；
- 我的残留：进程 0、临时目录 0、系统 hosts 无我的写入、计划任务无我的新增；
- 未取证：① 1d 的修复（t53）落地后需按同一用例复验「精确监听」判据；② F36 的 owner 结论落地后 `cargo test --lib` 需重跑；③ F35 只证了「下载段」被 caddy 掩蔽，社区/CM 两段的精确判据未单独构造负例（CM 的 27017 不受影响已在现场验证）。

### §31.13 结论表

| 项 | 判定 |
| --- | --- |
| 1a `status` 识别过期段 | **PASS** |
| 1b `heal` 清下载段 + 幂等 | **PASS** |
| 1c 多段（cm+download） | **PASS** |
| 1d 真实 enable 后杀中继 | **FAIL —— F35（阻断）**，根因为裸 TCP 探测被 caddy 通配 443 掩蔽 |
| 止损 disable | **PASS**（hosts 逐字节还原 1570 B） |
| 2 下载主机名 + 代理告警 | **PASS**（2b 更正为设计内） |
| 3 看门狗生命周期 | **PASS** |
| 4 前端 stale/proxy（mock） | **PASS** |
| 5 回归 | `node --check`/`pnpm build`/`cargo check` **PASS**；`cargo test --lib` **阻断 —— F36** |
| 6 危险项（真实 hosts） | **PASS**（1570 → 3007 → 1570 逐字节相同） |

新编号：**F35（阻断，backend/t53）**、**F36（阻断回归项，owner 待定）**。
---

### §31.14 F36 更正与 S10 冒烟残留清理（2026-12-12 15:36–15:40）

**F36 更正**：§31.10 的 `0xC0000139` 判定已按 captain 15:36 串行复跑结果更正（见该节插入的【更正】行）：`cargo test --lib` → **20 passed / 0 failed / 1 ignored，2.25 s，exit 0**，`sha2` + `windows-sys` 均在树中，t50 新增用例 `update_download_streams_1mb_and_deletes_on_bad_sha` 也在跑。结论改为**不可复现 + 并发 cargo 构建污染 target**，**F36 撤回，产品无链接缺陷**。新规则：同一时间只允许一个进程跑 cargo build/test，最终重编由 captain 串行执行。

**S10 冒烟残留清理**（并行任务 15:31 用默认 StateDir 开了社区通道，非我的写入；按 captain 指令清理）：用被测自身路径 `SteamProxy.ps1 -Action disable -NoElevate` 收，`EXIT=0 / 15 s`：

| 项 | 清理前 | 清理后 |
| --- | --- | --- |
| 系统 hosts | 1698 B / `EA4A43CAEC80F627`，`SteamCommunity` 段 2 个 marker | **1570 B / `1135B869F207CB9C`**，markers **0**（与基线逐字节相同） |
| caddy | pid 30652（`--config %LOCALAPPDATA%\SteamUnified\Caddyfile.runtime`） | 进程 **0**，`Caddyfile.runtime` 已删除 |
| 计划任务 | `SteamProxyAutostart` = Ready | `Get-ScheduledTask *Steam*` = **0** |
| 443/80 | caddy 占 `[::]:443`/`[::]:80` | 只剩 UU（`127.100.163.1:443|80` pid 22136） |
| 证书 | `root_total=59`、Caddy 证书 1、`ca-state=1` | 不变（`SP_CA_WAS_PRESENT=1 / REMOVED=0 / AFTER=1`，属 enable 前已存在的保留分支） |

`SP_CODE=ok`、`SP_DETAIL=Caddy 未运行；443 未监听；hosts 无社区块；根证书已信任`。并行任务的夹具目录 `D:\Temp\User\s10-smoke` 不属我的产物，未删除。

报告字节：§31 落盘 175786 → 192546 B；F36 更正插入后 192546 → **193360 B**（前 175786 字节 SHA16 仍 `D112411E918EB042`）；本节追加后见尾注。

---

## 32 第三十二轮（t52）：发布包二进制形态 / 新版脚本打包 / GUI 全量复核

> 本轮绑定字节见 32.0；所有 PASS/FAIL 只对下表字节成立。任何脚本/exe 再变即失效，需按同表重取哈希后复验。

### 32.0 绑定字节（我从磁盘实测）

| 对象 | 大小 | SHA256 前 16 | 其他 |
|---|---|---|---|
| `desktop\src-tauri\target\release\parallel-network-toolkit.exe` | 3486208 | `D8E4D11D65C4C4E4` | mtime 2026-12-12 15:55:12；全值 `D8E4D11D65C4C4E4A0A24E33FB7A0590BAB519BC0DBF221571CD494437508B1C` |
| `dist\assets\index-C-GraMIK.js` | 39363 | `D8EEFBD8` | — |
| `dist\assets\index-Bf4wPBb1.js` | 14991 | `A6466607` | — |
| `dist\assets\index-BIo6qhfS.css` | 15512 | `8F14432A` | — |
| `dist\index.html` | 23394 | `ABE49FB6` | — |
| `release\resources\SteamOne.ps1` | 68141 | `DA252501` | BOM=True |
| `release\resources\SteamProxy.ps1` | 79663 | `585C3C12` | BOM=True |
| `release\resources\steam-download.ps1` | 111368 | `C2E9CF22` | BOM=True |
| `release\resources\cm-splitter.ps1` | 24733 | `19A3E51E` | BOM=True |
| `release\resources\hosts-util.ps1` | 5117 | `321C9A21` | BOM=True |
| `release\resources\split-proxy.ps1` | 20834 | `7C40317D` | BOM=True |
| `release\resources\Caddyfile` | 497 | `04ACFCC2` | 无 BOM |

`release\resources` 共 18 个文件 = `desktop\resources` 的 17 个 + `icon.ico`（21142 B / `C2EB7577`）。逐文件比对：**17 个共用文件全部逐字节相同**（`ALL_IDENTICAL=True`）；`icon.ico` 为 bundler 预期产物，不计入差异。
旧 exe `049DF196…`（3461632 B / 15:49:03）本轮判废，理由见 32.1。

### 32.1 A 段：裸 `cargo build --release` 的二进制形态（判缺陷，captain 认账）

- 启动旧 exe：窗口标题正常，但 WebView 停在 `localhost` + `Hmmm… can't reach this page` + `ERR_CONNECTION_REFUSED`；此时 `LISTEN_1420=0`（没有 vite 在跑）。
- 二进制字符串取证：`localhost:1420` × 1、`tauri.localhost` × 0、`ipc.localhost` × 0、`index-C-GraMIK` × 0 ⇒ 内嵌页面不是 `dist`，而是 `devUrl`。
- 侧证：`Cargo.toml`（含 HEAD）**没有** `[features] custom-protocol`；`package.json` 有 `tauri:build`；`target\release\bundle\` 存在 11-13 / 11-16 的 msi/setup（说明 CLI 构建路径本身可用）。结论：裸 `cargo build --release` 会落回 `devUrl`，release 目录里那个 exe 是不是"发布形态"不能看文件名/大小，只能看内嵌 dist 指纹与是否请求 `localhost:1420`。
- 空闲 20 s（每 2 s 采样）：亲子进程只有 `msedgewebview2.exe`，`powershell.exe` 恒 0；`%APPDATA%\com.mosesmuxixie.parallelnetwork\scripts` 一字节未刷新（没有 invoke 触发 `ensure_scripts`）。
- captain 处置：确认是他自己的构建方式问题（应用 `tauri:build` 或等价流程），并要求本节作为"发布包形态"独立记录。

### 32.2 B 段：新 exe 渲染与空闲零残留

- 启动 `D8E4D11D…`：UIA 取到 62 个节点，含标题、`v1.2.0`、三枚页签（`双链路并行` / `Steam 一键直连` / `P2P 直连`）、主卡 `未开启`、四条通道行、`▸ 高级 · 单通道开关与调试`、`合并日志` 五标签。
- 更新条静默：`已是最新版本 v1.2.0`（未点击安装；本机 1.2.0 即最新）。
- 空闲 16 s 采样：`powershell.exe` 子进程恒 0（只有 `msedgewebview2.exe`），**空闲零残留 PASS**。

### 32.3 appdata 脚本刷新：功能正确，但与 captain 判据时机不一致（口径）

| 时刻 | SteamOne | SteamProxy | steam-download | hosts-util | Caddyfile |
|---|---|---|---|---|---|
| 启动前（旧） | 48151/`8D3E0739` | 66922/`8B1C652C` | 106487/`1AAD2A47` | 5206/`EEB505F6` | 364/`A004EF42` |
| 启动后 15 s | 未变 | 未变 | 未变 | 未变 | 未变 |
| 点「一键直连」后 | 68141/`DA252501` | 79663/`585C3C12` | 111368/`C2E9CF22` | 5117/`321C9A21` | 497/`04ACFCC2` |

- 机制：`ensure_scripts` 只在真正要跑脚本的三个入口被调用——`desktop\src-tauri\src\lib.rs:460`（`run_script`）、`:685`（`split_start`）、`:882`（`run_script_allow_fail`）；`steam_status`（`:919`）的空闲快速路径不触发，所以**启动不会刷新，首次脚本命令才刷新**。
- 判定：按 captain 判据原文「起 exe 后 15 s 内六个 .ps1 + Caddyfile 全等于 release 侧」→ **未满足（FAIL）**；按"最终一致 + 不手抄覆盖"→ **满足（PASS）**。本文按前半句记为**判据未满足（口径偏差，非功能缺陷）**，理由：刷新确实发生了且字节正确，只是时机在首次动作而非启动。若要"启动即刷新"，需在 app 启动路径显式调用一次 `ensure_scripts`。

### 32.4 GUI 一键直连：四通道与 443 监听面（PASS）

三次点击「一键直连」（两次 58 s 级、一次 64 s 级）：

| 项 | 实测 |
|---|---|
| 主卡 | `正在开启…`（点击后 +2.2 s）→ `已直连`，耗时 **57.9 s / 58.3 s / 64.1 s** |
| hosts 段 | markers **3**，hosts 3007 B |
| 443/80 监听面 | `127.0.0.1:443`、`127.0.0.1:80`、`127.0.0.10…127.0.0.16:443/80`；**无 `0.0.0.0`、无 `::`** |
| 计划任务 | `TASKS=2` |
| 下载通道 | `CH_DL_LISTENERS=14`、`CH_DL_MAPPED=7`、`DL_PROXY=127.0.0.1:7897`、`CH_DL_PROXY_HOSTS=cache1-hkg1…` |
| CM 通道 | `CH_CM_LISTENERS=528` |

F35 的**正面**证据（此前只有"未污染 127.0.0.1:443 之外"的反向论证，本轮补齐）：

- 下载段真实写入 CDN 主机：`cache10-hkg1`、`cache11-tyo3`、`cache1-tpe-twds`、`cache4-hkg1`、`cache5-hkg1`、`cache7-hkg1`、`cache8-tyo3` 的 `.steamcontent.com`（7 条 = `DL_MAPPED=7`）。
- 中继计数器：`total_conns=3`、`bytes_in=180`、`bytes_out=180`、`egress_hits=[{name:"Wi-Fi",count:3}]`、`ifaces=[{name:"Wi-Fi",ip:"192.168.50.138"}]` ⇒ 真实 CDN 流量确实经本机中继出网，且出口是 Wi-Fi 网卡（不是回环假象）。
- 443 监听面与"社区走 Caddy、下载走回环中继"的分工一致：`127.0.0.1:443` 是 Caddy，`127.0.0.x:443` 是中继，互不覆盖。

### 32.5 琥珀条与「一键修复」

| 场景 | 条出现 | 文案 | 点修复后 | 条消失 | 结束后 markers |
|---|---|---|---|---|---|
| 杀下载中继 | **57.4 s** | `检测到残留直连配置（下载），中继未运行，可能导致断网 \| 一键修复` | `修复中…` → **t+63.6 s 文案回退成「一键修复」但条仍在** | **99.5 s** | 2 |
| 杀 Caddy（社区） | **65.3 s** | `检测到残留直连配置（社区），中继未运行，可能导致断网 \| 一键修复` | 同上，t+72 s 回退 | **106.8 s** | 2 |

- 条确实出现、点名正确（下载/社区分别点名）、点修复确实清掉对应段 ⇒ 功能成立。
- 两个可改进点：① **发现延迟 57–65 s**（远大于"杀进程后应立即感知"的直觉，取决于 GUI 轮询节奏与 `steam_status` 自身 20 s 级耗时）；② **修复完成后条不立即消失**，要等下一次 status 刷新（99.5/106.8 s），且中途按钮文案回退成「一键修复」而条仍在（用户会以为修复没生效）。建议：heal 返回后直接用其结果隐藏条，不等下一次轮询。
- 为隔离这两项，我在测量窗口内临时 `Disable-ScheduledTask SteamUnifiedWatchdog`（否则看门狗会先自动 heal）；测量结束后该任务已随收尾清除。

CLI 侧同场景（与 GUI 互证）：

- 下载：杀 relay → `STEAM_CODE=partial STEAM_STALE=1 STEAM_STALE_CH=download`、`CH_DL_ENABLED=0 CH_DL_MAPPED=7 CH_DL_DETAIL=状态不完整：中继未运行/无监听（listeners=0）`；heal `exit 0 / 43.2 s`、`STEAM_HEALED=1`、`STEAM_HEAL_DETAIL=证书健康，无需修复；已清理 download 段（下载段）`、`STEAM_STALE=0`。
- 社区：杀 caddy → `STEAM_CODE=partial STEAM_STALE=1 STEAM_STALE_CH=community`、`CH_COMMUNITY_DETAIL=状态不完整：Caddy=0 443=0 hosts=1`、`STEAM_ERR=社区：社区未就绪：Caddy=0 443=0 hosts=1`；heal `exit 0 / 15.3 s`、**`STEAM_HEALED=0` / `无残留，无需清理`**，但 community 段确实从 1 变 0 ⇒ **F42（低）**：heal 的"是否做过清理"计数与实际动作不一致（社区路径未把已清理计入 `STEAM_HEALED`），会让上层"无残留"文案与事实相反。

### 32.6 F38：GUI 全量 disable 后 hosts 不能逐字节还原（+2 B/轮，累积）

| 轮次 | disable 后 hosts 字节 | 与基线 1570/`1135B869F207CB9C` 比较 |
|---|---|---|
| 第 1 轮（CLI 全周期 + GUI 关闭） | 1572 | 多 1 个 CRLF |
| 第 2 轮 | 1574 | 多 2 个 CRLF |
| 第 3 轮 | 1576 | 多 3 个 CRLF（尾部 `0D 0A` × 4） |

- 实测行尾：`CUR lines=37`，末尾 4 行为空串（即 4 个连续 CRLF），基线只有 1 个 ⇒ 每轮多写 2 字节，**逐字节还原（AC-8/H1）不成立**。
- 隔离实验（排除我的夹具/写法问题）：

| 用例 | 结果 |
|---|---|
| 基线副本上 `SteamProxy.ps1 -Action disable` | 1570 / `equal=True` |
| 基线副本上 `cm-splitter.ps1 -Action disable` | 1570 / `equal=True` |
| 基线副本上 `steam-download.ps1 -Action disable`（MapFile） | 1570 / `equal=True` |
| community 单通道 enable→disable | 1570 / `equal=True` |
| CM 单通道 enable→disable | 1570 / `equal=True` |
| 下载单通道 `-MapFile` enable→disable | 1570 / `equal=True` |
| **GUI 三通道 enable → 杀进程/修复 → 关闭** | **1572/1574/1576，累积 +2 B** |

⇒ 单通道脚本各自都是精确的；残留只出现在**多通道 + heal/总控**组合路径上，最可能是"段外壳（前后空行）归属"在多段并存时被判给多次回收。复现最短路径：基线副本 → `SteamOne -Action enable`（或 GUI 一键直连）→ 杀中继 → `SteamOne -Action heal`（或点一键修复）→ `SteamOne -Action disable` → 比对 hosts。

### 32.7 F41：GUI disable 后 `SteamUnifiedWatchdog` 残留

- 现象：disable 完成后 `Get-ScheduledTask | ? TaskName -like '*Steam*'` 仍有 `SteamUnifiedWatchdog state=Ready`；同一轮 enable 后 `TASKS=2`（应为 Caddy 自启 + 看门狗，disable 后应双双消失）。
- 附带观察：两次测量之间确实发生了看门狗的自动 heal（caddy 消失、community 段被自动清）⇒ 看门狗本身工作正常，问题只在**关闭时未注销**。
- 收尾：我已 `Unregister-ScheduledTask` 清除该残留（`TASKS_LEFT=0`），并在卫生表标注为"产品残留、QA 清理"。

### 32.8 C 段：发布包缺脚本的坑（独立小节）

1. **现象**：`cargo build --release` **不会**刷新 `target\release\resources\`。本轮开工时该目录里 `SteamOne.ps1` 仍是 47057/`A00A713C`、`Caddyfile` 仍是 364 B，而 `desktop\resources` 已是 68141/497 B。captain 手工 `Copy-Item desktop\resources\* target\release\resources\` 后才变成 18 文件全同。
2. **后果**：`ensure_scripts` 以 `resource_dir()` 为源；release 包里脚本旧 ⇒ 用户装到的 GUI 会跑旧后端（本轮 appdata 里那批旧字节就是这样来的：GUI 能跑，是因为 appdata 里有更早的拷贝）。这不是"GUI 正常即证明包正确"。
3. **验证方法**：不要看 exe 时间/大小，要看 ① `target\release\resources` 与 `desktop\resources` 逐文件 sha256 是否相同；② 启动后 `%APPDATA%\<app>\scripts` 是否最终等于同一组字节；③ exe 内嵌 dist 指纹是否为 `dist` 当前产物。
4. **建议**：把 `desktop\resources\* → target\release\resources\` 固化到构建流程（`beforeBuildCommand` 或 `tauri.conf.json` 的 `bundle.resources`），否则每次 `cargo build`/`tauri build` 都可能产出"脚本与代码不同版本"的包。
5. **未验**：`tauri build`（bundler）自己的 resources 落点。本轮 captain 明确不让我跑 `tauri:build`（避免抢 target 锁），所以"bundler 是否会正确处理 resources"仍是未验证项，需在下一个空闲窗口补。

### 32.9 收尾与卫生

| 项 | 收尾值 |
|---|---|
| 系统 hosts | **1570 B / `1135B869F207CB9C`**（`equal_baseline=True`）、markers 0 |
| Steam 计划任务 | 0（含产品残留 `SteamUnifiedWatchdog` 已由 QA 注销） |
| 产品进程 | 0（caddy / steam-download / cm-splitter / toolkit 均无） |
| 443/80/27015-27017 监听 | 仅 `127.100.163.1:443,80`（UU 加速器，测试前即在）；`0.0.0.0:27036` 是用户 Steam 客户端，非本产品 |
| `LocalMachine\Root` | 总数 **59**，其中 Caddy 根 **1**（`7267A3CF…EA4C`），`ca-state=1`（均为基线原状，未由本轮改动） |
| `desktop\resources` / `release\resources` | 17 / 18（后者多 `icon.ico`） |
| QA 临时目录 | `D:\Temp\User\qa52` 已删除 |

### 32.10 本轮结论

- PASS：空闲零残留（32.2）、四通道与 443 监听面（32.4）、F35 正面证据（32.4）、琥珀条点名与修复可用（32.5）、release 包文件一致性（32.0）、打包坑记录（32.8）。
- FAIL：**F38**（GUI 全量 disable 后 hosts 累积 +2 B，逐字节还原不成立）、**F41**（`SteamUnifiedWatchdog` 关闭不注销）。
- 低危/口径：**F42**（heal 计数与动作不一致）、32.3 的 appdata 刷新时机与判据表述不一致、32.5 的条延迟 57–65 s 与消失 99–107 s。
- 报告字节：§31 末 196176 → 本节追加后见尾注；前 196176 字节 SHA16 仍须等于 `84C7ED451DAC4A8E`（append-only 校验见命令回执）。
---

## §33 第八轮（t57）：F38 heal 轮仍不过、F43 CM 孤儿、F41 门控正确、启动刷新 1s、heal 条被 15s 超时挡住

### 33.0 绑定字节（本轮实测，按哈希认人）

| 对象 | 字节 | 时间 | SHA256 前 12 |
|---|---|---|---|
| 	arget\release\parallel-network-toolkit.exe | 3486208 | 17:08:57 | 90070D0025B5 |
| dist\assets\index-D9OC277L.js | 39858 | — | 186ED285（全 186ED285…） |
| dist\assets\window-CLokRkFM.js | 15512 | — | E5261AAB |
| dist\assets\index-Bf4wPBb1.css | 14991 | — | A6466607 |
| dist\index.html | 23394 | — | 70A701F7 |

	arget\release\resources 与 desktop\resources 同名 7 个脚本/配置 **全部 same=True**：SteamOne.ps1 70074/4F878098、SteamProxy.ps1 81780/5BCA4F54、steam-download.ps1 112662/18AEE872、cm-splitter.ps1 25922/495B02C4、hosts-util.ps1 10107/BAE98FCD、split-proxy.ps1 20834/7C40317D、Caddyfile 497/ 4ACFCC2。

起点基线：系统 hosts **1570 B / 1135B869F207CB9C**、markers=0、Steam* 计划任务 0、产品进程 0、ROOT_TOTAL=59、Root 内 Caddy 证书 **1**、ca-state=1、报告 209549 B /  DA9450A9EF43C8C。

### 33.1 F38 三轮（临时 hosts，每轮全新副本）—— 全 PASS

R1/R2/R3 均为「社区 enable → CM enable → 下载 enable → 逆序 disable」，各轮结束：

`
ROUND1_MATCH=True  bytes=1570 sha16=1135B869F207CB9C
ROUND2_MATCH=True  bytes=1570 sha16=1135B869F207CB9C
ROUND3_MATCH=True  bytes=1570 sha16=1135B869F207CB9C
tail = 5F 70 72 6F 78 79 0D 0A   ("..._proxy\r\n")
`
每轮无残留进程、markers 归零。单通道三条（SteamProxy / cm-splitter / steam-download 各自 enable→disable）同样是 1570 / 1135B869F207CB9C。

### 33.2 F38 heal 轮 —— 仍 FAIL（+6 B，本轮核心）

`
t0  copy      1570 / 1135B869F207CB9C (match)
t1  after 3-channel enable  3007 B / markers 3
    meta community: {"base_sha256":"1135b869…d7c97a","sep_added":1,"base_size":1570,"kind":"community"}
    meta cm       : {"base_sha256":"ea4a43ca…45da11d","sep_added":1,"base_size":1698,"kind":"cm"}
    meta download : {"base_sha256":"88e9b520…f4fccd3e","sep_added":1,"base_size":2652,"kind":"download"}
    kill relay(4268) → status STALE=1 STALE_CH=download
    heal → CODE=ok HEALED=1 DETAIL=证书健康，无需修复；已清理 download 段（下载段）；夹具模式（-HostsFile）：跳过计划任务清理
t2  after heal  2654 B / markers 2      ⇐ download 的 base 是 2652，heal 自己多留 2 B
    tail64 …23203d3d3d…0d0a0d0a        （CM 段 END 之后多一个 CRLF）
t3  SteamOne disable → CODE=ok
    1576 B / AC60C037AFD0467E / match=False
    tail64 …2375755f70726f78790d0a313237…202375755f70726f78790d0a0d0a0d0a0d0a
    尾部行 [33]"" [34]"" [35]"" [36]""   ⇐ 相对基线 +6 B（4 个空行）
`

判定：**heal 路径 +2 B、随后的总控 disable 再 +4 B**；纯 enable/disable 三轮全绿说明缺陷只在「heal + 总控 disable」组合暴露，符合 t55 的语义修补（sep_added 记账）但未覆盖 heal 自身的段内空行。

另一支残留证据（下载单通道 disable 后）：AFTER_DL_DISABLE hosts=1572 sha16=11EE771D35033408 tail=…_proxy 0D 0A 0D 0A，即基线末行后多一个 CRLF；我按字节裁掉尾 CRLF 才回到 1570/1135B869F207CB9C。

### 33.3 F43（新，high）：CM 中继成孤儿，disable 杀不掉

`
ORPHAN pid=964 powershell.exe created=17:19:23 ppid=35696(gone)
  cmd = cm-splitter.ps1 -Action run -StateDir "D:\Temp\User\qa57\sd-heal2\cm" -LogDir "…\sd-heal2\cm"
  owns 72 listeners: 127.0.0.2-25:27015 ×24, :27016 ×24, :27017 ×24
`

成因链（有日志）：

1. heal 轮的 CM enable 起了 run 子进程并持有大量端口；
2. 该轮 SteamOne -Action disable 之后它**仍在**（disable 未杀到它）；
3. 之后 F41 的 enable 再起一个 CM run：=== started PID 29616, 0 listeners, 24 DC, chunk=20 delay=3ms ===，随即 listen 127.0.0.25:27026 err Only one usage of each socket address …（27026–27036 连续失败）；
4. pid 文件被后启动者覆盖（cm-splitter.ps1:32 \ = Join-Path \ 'cm-splitter.pid'、:463 写 \23868、:502/:518-523 disable 只按 pid 文件杀 + 删），于是 disable 杀掉的是已退出的新 pid，旧 run 成孤儿。

代码线索：SteamOne.ps1:967-975 New-ChildArgs 传 -StateDir \（不追加 \cm），而孤儿 cmdline 是 …\sd-heal2\cm —— enable 与 disable 使用的 StateDir 不一致，疑似两侧对 \cm 子目录的处理不对称。

影响：F41 的注销门控「无 127.0.0.x 监听」永不成立 ⇒ 计划任务被保留（见 33.4 第一次实测）。

### 33.4 F41 两次对照 —— 门控逻辑正确，残留由 F43 引起

| 场景 | enable | disable | 任务 | listeners |
|---|---|---|---|---|
| 第一次（被孤儿污染） | CODE=ok READY=3/3 | CODE=ok | SCHTASKS_WATCHDOG=EXISTS、AUTOSTART=NOT_FOUND、TASKS_KEPT=1 | 72 |
| 清理孤儿后第二次（干净） | CODE=ok READY=3/3 | CODE=ok | KEPT=0，8 s 后 watchdog=False autostart=False | 0 |

收尾时（通道已各自关掉、任务仍留）再跑总控：ONE_DISABLE 30.2s CODE=ok TASKS_KEPT=0，之后 STEAM_TASKS_AFTER=0。
⇒ **门控与注销本身 PASS**；用户看到「关闭后任务还在」的直接原因是 F43 的 CM 孤儿。

### 33.5 F42 heal 对称性 —— 复现且更明确

- 下载 heal：HEALED=1、DETAIL=…已清理 download 段（下载段）、STEAM_HOSTS_DOWNLOAD=0。
- 社区 heal（杀 caddy 后）：HEALED=0、DETAIL=无残留，无需清理，但同一笔里 STEAM_HOSTS_COMMUNITY 由 **1 → 0**、markers 由 3 → 1 —— **实际清理了，却报「无残留」**。

### 33.6 启动即刷新（item 4）—— PASS

启动前 appdata 5/7 为旧字节（SteamOne DA252501、SteamProxy 585C3C12、steam-download C2E9CF22、cm-splitter 19A3E51E、hosts-util 321C9A21；split-proxy/Caddyfile 已同）。起 exe（pid 25964）后：

`
ALL_EQUAL_AT = 1 s        （判据 ≤15 s）
post: 7/7 same=True
powershell_children_max = 1   （启动瞬间的一次性刷新子进程）
此后单独 25 s 采样：DISTINCT_CHILDREN = 0
`

判定：**刷新 PASS**；「空闲 powershell 子进程 0」在启动后成立（25 s 采样 0），启动瞬间那 1 个是脚本同步的一次性子进程，不计残余。

### 33.7 heal 条 ≤3 s（item 5）—— 无法达标，被 15 s 状态超时挡住（F44）

实测路径（GUI，新 exe）：

1. 点 Steam 一键直连：HEADLINE=正在开启… 0.09 s → **已直连 61.15 s**（CH_DL_PID=22972、CH_DL_LISTENERS=14、CH_CM_LISTENERS=528）。
2. 杀下载中继（pid 22972）后，**45 s 内 #steam-stale-bar 始终不可见**（UIA 主卡仍 已直连）。
3. 界面日志（UIA 文本节点，17:29:50）出现：状态读取失败：Error: 读取状态超时（15 秒）。
4. 同期 CLI 直测：STEAM_CODE=partial STEAM_STALE=1 STEAM_STALE_CH=download；状态耗时实测 **19.2 s / 24.0 s**（§25 三通道全开）与 **15.0 s**（仅下载，仍被 15 s 边界截断）。

结论：前端 INVOKE_TIMEOUT_MS/状态轮询的 **15 s** 小于后端 status 实测 **19–26 s**，已开启状态下 UI **永远**取不到新状态 ⇒ 琥珀条无法出现，healSucceeded → clearStaleLocally() 的即时隐藏路径也无从触发。**item 5（≤3 s）在本轮字节上不可验证**，需先把 status 时长压到 <15 s（或放宽该值/改为长任务轮询）再复验。

附带观察（O-33-1）：仅下载启用时 SteamOne -Action status 返回 CODE=error（REQ=3、READY 不足以判 partial），与「下载已就绪」的现场不一致，疑似 Test-KindReady 对未请求通道的处理（Get-RequestedKinds 恒含三通道）——留待下一轮定位。

### 33.8 收尾（六项）

| 项 | 结果 |
|---|---|
| 系统 hosts | **1570 B / 1135B869F207CB9C**、markers=0（裁掉一次 +2 残留后） |
| 计划任务 | Steam* = **0** |
| 端口 | 目标端口仅 127.100.163.1:443/80（UU 加速器，非本项目）；127.0.0.x 无 443/80/27015-27017 |
| 进程 | 无 caddy / relay / cm / app |
| 证书 | ROOT_TOTAL=59、根内 Caddy **1**、ca-state=1（与起点一致，本轮未增删） |
| 目录 | desktop\resources 17 文件；D:\Temp\User\qa57 已删除；报告前缀逐字节不变 |

### 33.9 本轮结论

- PASS：F38 三轮与单通道（1570/1135B869 逐字节）、F41 门控与注销、启动即刷新 1 s、收尾六项。
- FAIL（继续阻断）：**F38 heal 轮 +6 B**、**F43 CM 孤儿 → 任务残留**、**F42 heal 不对称**、**F44 15 s 状态超时 ⇒ heal 条不可达**。
## §34 t60 总复验：F38-heal / F43 / F42 / O-33-1 五现场 / F44 GUI / 收尾

本节 append-only，前文未改动。验证对象为本轮 captain 修正构建（**tauri 正式构建**，非 devUrl 形态），绑定字节见 34.1；判据以 captain 口径为准：heal 后指纹必须等于「进入 heal 前的参考态」，不再断死某一固定字节数。

### 34.1 绑定字节（本机实测）

| 产物 | 大小 | SHA256 前 12 | 备注 |
|---|---|---|---|
| `desktop\src-tauri\target\release\parallel-network-toolkit.exe` | 3 486 208 | `8F8C9B596F3C` | mtime 2026-12-12 18:40:11 |
| `dist\index.html` | 23 394 | `9C308BC6` | |
| `dist\assets\index-8oc1YmWS.js` | 40 222 | `116DCD76` | |
| `dist\assets\index-Bf4wPBb1.css` | 14 991 | `A6466607` | |
| `dist\assets\window-DgY2fKun.js` | 15 512 | `7CB2ED4F` | |

资源脚本（`desktop\resources` 与 `target\release\resources` **逐字节相同**，全部 BOM=True）：

| 脚本 | 大小 | SHA256 前 12 |
|---|---|---|
| `SteamOne.ps1` | 75 092 | `DCBEA7D3A14F` |
| `SteamProxy.ps1` | 81 946 | `0F330EA77189` |
| `steam-download.ps1` | 112 662 | `18AEE872BBCF` |
| `cm-splitter.ps1` | 28 734 | `E98A9F271DD7` |
| `hosts-util.ps1` | 11 075 | `8370B1FC3A82` |
| `split-proxy.ps1` | 20 834 | `7C40317D0CBB` |
| `Caddyfile` | 497 | `04ACFCC22CC5` | 无 BOM |

基线（进入本轮前）：系统 hosts **1570 B / `1135B869F207CB9C`**、markers 0、`Steam*` 计划任务 0、无产品进程、443/80 仅 UU 加速器 `127.100.163.1`（pid 22136）、`LocalMachine\Root` 59 项（Caddy 根证书 1）、`ca-state.txt` 存在。

### 34.2 项① F38-heal 链 —— PASS（3 轮）

参考态（`SteamOne enable -NoDownload`，即 community+CM）：**2652 B / `88E9B520F20B82C5` / markers 4**。

| 轮次 | 三通道 enable | heal（杀 relay 后） | 随后 disable |
|---|---|---|---|
| R1（relay 27008） | 3007 / `D78CC525FEF88506` / m6 | **2652 / `88E9B520F20B82C5`** = 参考态，`HEAL_EQUALS_REF=True` | **1570 / `1135B869F207CB9C`**，listeners 0 |
| R2（relay 26732） | 3007 / `D78CC525` / m6 | 2652 / `88E9B520`，同 DETAIL | 1570 / `1135B869`，listeners 0 |
| R3（relay 19424） | 3007 / `D78CC525` / m6 | 2652 / `88E9B520`，同 DETAIL | 1570 / `1135B869`，listeners 0 |

heal DETAIL（三轮一致）：

```
证书健康，无需修复；社区段 仍在服务，跳过清理；CM 段 仍在服务，跳过清理；已清理 download 段（下载段）；夹具模式（-HostsFile）：跳过计划任务清理
```

disable 后末尾 16 字节：`2e 63 6f 6d 20 23 75 75 5f 70 72 6f 78 79 0d 0a`（`…com #uu_proxy\r\n`），即系统 hosts 原始结尾未被改写。**t57 记录的 +2 / +6 / BOM 丢失漂移在本轮字节上不再出现。**

### 34.3 项② F43 孤儿中继 —— PASS

- 造孤儿：直接以旧副本 `-Action run` 起 CM 中继（pid 3760，占 `127.0.0.2:27017`，`holds_27017=1`）。
- 孤儿在场时 `SteamOne enable` → `CODE=ok READY=3/3`、listeners 17（端口冲突使新 CM 只拿到达部分端口）。
- `SteamOne disable` → **31.8 s**，`CODE=ok`、**`STEAM_STRAY_KILLED=1`**、`STEAM_TASKS_KEPT=0`、`LISTEN_AFTER=0`、孤儿进程消失、hosts 回 1570 / markers 0。
- 再 `enable` → `CODE=ok READY=3/3`、**`CONFLICT_LINES=0`**、`CH_CM_ERR=[]`、`CH_CM_LISTENERS=528`、listeners 88；再 `disable` → 1570、listeners 0。

（夹具模式不建/不删计划任务，`STEAM_TASK_*` 输出 `<absent>`，故该项按「孤儿被杀 + 监听归零 + 无冲突行」判定。）

### 34.4 项③ F42 heal 对称性 —— PASS（两通道各一轮）

| 通道 | enable 结果 | 杀进程后 heal#1 | heal#2（幂等） | 收尾 |
|---|---|---|---|---|
| 社区 | 18.7 s，`SP_CADDY=1 SP_PORT443=1 SP_HOSTS=1`，1698 / `EA4A43CAEC80F627` / m2 | 杀 caddy 33384 → `CODE=ok HEALED=1`，DETAIL=`已清理 community 段（社区段）；夹具模式…`，→ 1570 / `1135B869` / m0 | `HEALED=0`，仍 1570 | `SteamProxy disable` ok → 1570、listeners 0 |
| 下载 | 25.1 s，`CODE=ok REQ=1 READY=1`，14 监听 / 7 映射，1925 / `84474953D94A9695` / m2 | 杀 relay 25268 → 11.4 s `CODE=ok HEALED=1`，DETAIL=`已清理 download 段（下载段）；夹具模式…`，→ 1570 / `1135B869` / m0 | 2.7 s `HEALED=0`，仍 1570 | `disable` 9.8 s ok → 1570 |

heal 的 `HEALED=1` 与实际清理动作、hosts 字节三者一致（t57 的「报 HEALED=0 但段被清」未复现）。heal 后 `SteamOne -Action status` 12.9 s：`CODE=ok STALE=0`。

### 34.5 项④ O-33-1 五现场 STEAM_CODE —— PASS（5/5 ok）

| 现场 | enable | status（匹配现场 `-No*`） | 收尾 |
|---|---|---|---|
| 仅下载（`-NoCommunity -NoCm`） | 25.1 s ok REQ=1 READY=1 | **5.8 s ok REQ=1 READY=1 PARTIAL=0** | disable 9.8 s → 1570 |
| 仅 CM（`-NoCommunity -NoDownload`） | 14.4 s ok REQ=1 READY=1，`CM_LISTENERS=528` | **7.1 s ok REQ=1 READY=1 PARTIAL=0** | disable 11.9 s → 1570 |
| 仅社区（`-NoCm -NoDownload`） | 21.6 s ok REQ=1 READY=1 | **11.2 s ok REQ=1 READY=1 PARTIAL=0** | disable 20.6 s → 1570 |
| 三通道（无 `-No*`） | 62.9 s ok REQ=3 READY=3 | **27.3 s ok REQ=3 READY=3 PARTIAL=0** | disable 34.8 s → 1570 |
| 全关 | — | **13.3 s ok REQ=3 READY=0 PARTIAL=0** | hosts 1570、listeners 0 |

五个现场收尾全部 `1570 / 1135B869F207CB9C`（`MATCH=True`），无残留监听。

**口径差异（须写入验收口径，非缺陷）**：同一现场若**不带** `-No*` 调 status，单通道就绪会读成 `STEAM_CODE=partial STEAM_REQ=3 STEAM_READY=1 STEAM_PARTIAL=1`（仅下载 15.5 s、仅 CM 18.0 s、仅社区 17.1 s）。原因在代码：`SteamOne.ps1:720 Get-RequestedKinds` 只按 `-NoCommunity/-NoCm/-NoDownload` 开关枚举请求集，不看现场；`Emit-Summary`（`:735`）的判定是 `REQ==READY → ok`。**GUI 的 `steam_status` 不带 `-No*`**，因此「只开一路」时主卡显示「部分可用」是诚实语义（REQ 3 / READY 1），不是通道未就绪。是否让 GUI 按现场启用集收缩 REQ，请 backend/前端决策。

### 34.6 项⑤ F44 GUI —— PASS（含两处口径说明）

环境：CLI `SteamOne enable -NoElevate` 68.3 s `CODE=ok REQ=3 READY=3`，hosts 3007 / m6，listeners 88，任务 `SteamProxyAutostart`、`SteamUnifiedWatchdog`；启动 exe（pid 19336）后 `%APPDATA%\com.mosesmuxixie.parallelnetwork\scripts` 已刷新为新字节（SteamOne 75092/`DCBEA7D3A14F`、SteamProxy 81946/`0F330EA7`、steam-download 112662/`18AEE872`、hosts-util 11075/`8370B1FC`、Caddyfile 497/`04ACFCC2`），与 release 侧一致。

**(a) 3 分钟无超时 —— PASS**：点开「Steam 一键直连」页后 180 s 内 36 次采样，`TIMEOUT_HITS=0`，合并日志与 UI 均未出现「状态读取超时（15 秒）」。主卡 25–161 s 恒「已直连」。

**(b) 杀 relay 后琥珀条 ≤45 s —— PASS**：19:08:27.153 杀下载中继（pid 19900）后，**27.6 s** 出现琥珀条，文案精确为：

```
检测到残留直连配置（下载），中继未运行，可能导致断网
```

按钮初始文案是 **「重试修复」**（此前有一次失败史，属 UI 既有状态机；判据里的「一键修复」是首次态文案）。

**(c) 点修复后条消失 ≤3 s / 「正在修复…」不回退 —— 按两种口径记录**：

- 点击 19:08:54.811 → 按钮立即变「正在修复…」，**0.2 s 至 31.7 s 的 29 个采样点全程保持「正在修复…」，无回退**（PASS）。
- 琥珀条 **32.2 s 后消失**（19:09:27.0）。而 heal 自身在 `steam-one.log` 的 `RESULT code=ok enabled=0 hosts=0/2/0` 落在 **19:09:26**，即 **条在 heal 返回后约 1 s 消失**；从点击算起则是 heal 总耗时（~31 s）+ 1 s。
- 若「≤3 s」按**点击起算**，本轮为 32.2 s（不满足）；若按**heal 返回后**起算，则为 ~1 s（满足）。建议验收口径明确为后者，否则任何真实 heal（三子脚本串行 10–30 s）都不可能满足前者。
- GUI 日志面板内的 KV 证据：`STEAM_ACTION=heal`、**`STEAM_HEALED=1`**、`STEAM_HEAL_DETAIL=CM 段 仍在服务，跳过清理；已清理 download 段（下载段）`，末行 `残留直连配置已清理`；heal 后 hosts 2524 B / markers 2（下载段已清、CM 段保留），与 DETAIL 一致。

**(d) 观察 O-34-1（medium，未复现）**：上述 180 s 值守期间，社区通道在**无人操作**下掉线，主卡由「已直连」降为「部分可用」（166 s 起）：

- `steam-community.log`：19:05:37 `caddy=1 port443=1 hosts=1` → **19:06:20 `caddy=0 port443=0 ca=1 hosts=0`**（caddy 进程消失、社区段被移除）。
- 同期 `SteamUnifiedWatchdog` 计划任务 `LastRunTime=19:04:53`、**`LastTaskResult=1`**（非 0），动作是 `SteamOne.ps1 -Action heal -NoGui -Quiet`。
- 但 `steam-one.log` 中**没有任何 19:04:53 的 `ACTION heal` 行**——原因在 `SteamOne.ps1:118`：`if ($Quiet) { return }` 直接跳过文件日志（看门狗正是 `-Quiet`），故看门狗的每次 heal 都是**日志盲区**。
- Windows 应用事件日志 18:58–19:12 无任何条目（caddy 非崩溃退出，无 WER）。
- **未复现**：用完全相同的命令 `SteamOne.ps1 -Action heal -NoGui -Quiet` 对健康三通道（hosts 3007/m6，caddy 19068）跑一遍 → exit 0、49.9 s、**caddy 存活且 pid 不变、hosts 仍 3007/m6**、`listen 127.0.0.1:443=1`。
- 结论：症状（值守中社区掉线并静默降级为「部分可用」）可证，机制未闭合。建议 backend ①让看门狗 heal 也写文件日志（`-Quiet` 只静默 stdout）②给 heal 与 GUI status 的并发加互斥，避免再次出现无法复盘的现场。

### 34.7 项⑥ 收尾六项（实测）

| 项 | 结果 |
|---|---|
| hosts | **1570 B / `1135B869F207CB9C`**、markers 0、`BASE_OK=True` |
| 计划任务 | `Steam*` = **0** |
| 进程 | caddy 0、产品 powershell 0（`STRAY_KILLED=1`、`TASKS_KEPT=0`） |
| 端口 | 仅 `127.100.163.1:443` 与 `:80`（UU 加速器 pid 22136）；loopback Steam 端口 0 |
| 证书 | `LocalMachine\Root` **59** 项、Caddy 证书 1（与基线一致）、`ca-state.txt` 存在（与基线一致）、`Caddyfile.runtime` 已删 |
| GUI | exe pid 19336 已终止、`LISTEN_1420=0` |

disable 收尾实测：`exit=0 / 44.4 s / CODE=ok / HOSTS=0/0/0`。夹具目录 `D:\Temp\User\qa60`（119 文件）已删除。

### 34.8 本轮判定

| 项 | 结论 |
|---|---|
| ① F38-heal 链（3 轮 + 参考态等值） | **PASS** |
| ② F43 孤儿中继清理 | **PASS** |
| ③ F42 heal 对称（社区/下载） | **PASS** |
| ④ O-33-1 五现场 STEAM_CODE 全 ok | **PASS**（带匹配 `-No*` 口径；不带时为 partial，见 34.5 说明） |
| ⑤ F44 GUI（0 超时 / 条 27.6 s / 修复中不回退 / `STEAM_HEALED=1`） | **PASS**（条消失按 heal 返回后 ~1 s 计；按点击起算为 32.2 s，需确认口径） |
| ⑥ 收尾六项 | **PASS** |

遗留观察：**O-34-1**（值守中社区通道静默掉线，看门狗日志盲区，未复现）；建议随 F44 的收口一并处理日志与互斥。

### 34.9 方法与教训（可复用）

- **琥珀条判定不能用文本**：合并日志面板里就会出现「检测到残留直连配置…」这类同文案日志行，用 Text 节点匹配会假阳性。可靠判据是「存在 `AutomationId=btn-steam-heal` 的元素」——该按钮只在 `#steam-stale-bar` 显示时渲染。
- 条内文案与按钮态需从按钮的父节点子树取 Text；按钮文案会经历 `一键修复`（首次）/`重试修复`（失败后）/`正在修复…`（进行中）三态。
- PS 7 内联脚本里 `'x' + (if(...){...}else{...})` 会报 `The term 'if' is not recognized`（表达式中不允许 `if`），须先算到变量。
- 给 PS 5.1 跑带中文正则的脚本文件，必须先存成 **UTF-8 with BOM**，否则中文模式被按 ANSI 解码导致语法错。
- `SteamOne -Quiet` 只静默**文件日志**（`:118`），stdout 仍完整输出 834 字节 KV——脚本化调用可放心用 `-Quiet` 取 KV。

---

## §35 · t62 总回归：O-34-1 根因定位（看门狗以 SYSTEM 运行），t62 判 FAIL

> 追加时间 2026-12-12 20:30（Asia/Shanghai）。上一节 §34 结束于 230133 字节 / sha16 `285BDFEA5330206B`；本节为 append-only 追加。

### 35.0 结论（一句话）

**「没开启也断网」的真凶是看门狗计划任务**：它以 **SYSTEM / ServiceAccount / RunLevel=Highest** 运行且动作里**没有传 `-StateDir/-LogDir`**，于是 StateDir 落到 `C:\Windows\System32\config\systemprofile\AppData\Local\SteamUnified`（里面没有任何 `hosts-meta-*.json`、`ca-state.txt`、pid/state 文件），Mutex 名也由 StateDir 派生（SYSTEM 侧 `Global\SteamUnified.Mutate.a38fad58` vs 用户侧 `…8451c636`，**两边根本不互斥**）。该任务每 5 分钟跑一次 `SteamOne.ps1 -Action heal -NoGui -Quiet -Source watchdog`，先因 SYSTEM 侧没有 `root.crt`/`ca-state` 判证书 `CERT_SOURCE=mismatch`，再把**用户侧健康的 community 通道**判成 `present=2 stale=1`，随后调 `SteamProxy disable`：**停掉 Caddy（PID 11100）、清掉 hosts 社区段、删掉 `SteamProxyAutostart` 任务**，自身以 `DONE code=1` / `LastTaskResult=1` 结束。实测一次 tick 就把 hosts 从 3007 B（markers 6）打到 2879 B（markers 4）、Caddy 进程消失、`127.0.0.1:443` 监听归零，GUI 掉到「部分可用」。这与 §34 记录的 19:05–19:07 现场同签名。
另有 **F46**：`-Quiet` 未做到 0 字节 stdout（实测 1527 B 运行时错误）。

**t62 判定：failed / reject**（O-34-1 根因 = blocker；F46 = low；另两条观察见 35.6）。B3 soak 因 t63 正在同一台机器上跑而未执行，理由与移交方案见 35.5。

### 35.1 A 项 · 字节认人（实测，全部由我独立取哈希）

| 产物 | 字节 | mtime | sha16 |
|---|---|---|---|
| `parallel-network-toolkit.exe` | 3486208 | 18:40:11 | `8F8C9B596F3CB4B3`（全量 SHA256 `8F8C9B59…6E3D`，与 captain 通报一致，未重编） |
| `resources\SteamOne.ps1`（pre-t63，测试起点） | **89892** | 19:5x | **`EB3B1E4C5B2B93A5`**（与 backend 自测一致） |
| `resources\SteamOne.ps1`（**t63 落地后**） | **94099** | **20:12:23** | **`45268AA7E7FF461D`** |
| `resources\SteamProxy.ps1` | 81946 | 17:48:24 | `0F330EA771899A80` |
| `resources\steam-download.ps1` | 112662 | 16:33:46 | `18AEE872BBCF5514` |
| `resources\cm-splitter.ps1` | 28734 | 18:24:15 | `E98A9F271DD707AE` |
| `resources\hosts-util.ps1` | 11075 | 17:48:23 | `8370B1FC3A822CC0` |
| `resources\split-proxy.ps1` | 20834 | 13:55:06 | `7C40317D0CBBB559` |
| `resources\Caddyfile` | 497 | 15:36:51 | `04ACFCC22CC5C69A` |
| dist `index.html` | 23394 | 18:37:58 | `9C308BC61C4A6B00` |
| dist `index-8oc1YmWS.js` | 40222 | 18:37:58 | `116DCD767F34B8D3` |
| dist `index-Bf4wPBb1.css` | 14991 | 18:37:58 | `A64666070BA44DCD` |
| dist `window-DgY2fKun.js` | 15512 | 18:37:58 | `7CB2ED4FBD53C3F9` |

- `release\resources` 与 `desktop\resources`：**17 个共用文件全部 same=True**，唯一差异 `EXTRA_IN_RELEASE: icon.ico`(21142 B)。
- PS 5.1 `Parser::ParseFile`：8 个 .ps1 **errors=0**（含 SteamOne `45268AA7`）。
- 起 exe（pid 6544，窗口「并行网络工具箱」）后，`%APPDATA%\com.mosesmuxixie.parallelnetwork\scripts\SteamOne.ps1` 刷新为 **89892 / `EB3B1E4C…`**（当时仓库侧同字节）⇒ 启动即刷新成立。
- **重要边界**：`resources\SteamOne.ps1` 在 **20:12:23** 被 t63 改写（89892 `EB3B1E4C` → 94099 `45268AA7`，代码里已出现 `# t63：先把 hosts 路径定下来，再拿它当互斥锚点` 与 `$script:SystemHosts`）。因此本节的 **B1 全部证据属于 pre-t63 字节**；B2 的轮次跨过该时刻（见 35.4 标注）；B3 不再在旧字节上补测。

### 35.2 B1 · 直接调用路径（pre-t63，`SteamOne.ps1` 89892 / `EB3B1E4C`）

- `SteamOne.ps1 -Action enable -NoElevate`（默认 StateDir）：exit 0 / **73.6 s** / `CODE=ok ENABLED=1 READY=3/3 PARTIAL=0`；hosts **3007 / `D78CC525FEF88506` / markers 6**；任务 `SteamProxyAutostart:Ready`、`SteamUnifiedWatchdog:Ready`；日志新增 24 行，格式 `[ts] rid=1575112d src=cli act=enable event=mutex-wait … name=Global\SteamUnified.Mutate.8451c636` → `event=mutex-acquired waited_ms=21`。
- `SteamOne.ps1 -Action heal -Quiet -Source watchdog`（直接调用）：exit 0 / **52.2 s**，日志新增 **16 行，全部 `src=watchdog`**，含 `event=heal-stale stale=0 ch=`、`event=heal-certfix code=0 ok=1 detail=证书健康，无需修复`、`heal-skip name=community|cm|download reason=serving`、`heal-task-sweep mode=live hit=0`、`RESULT heal code=ok healed=0`、`mutex-released`、`DONE code=0`。
- **但 stdout 不是 0 字节**：`1527 B`，内容是运行时错误（F46）：
```
Cannot index into a null array.
At ...\desktop\resources\SteamOne.ps1:935 char:5
+     $lines.Add('CH_DL_LISTENERS=' + [int]$Dl.Extra['Listeners'])
```

### 35.3 B1 · 计划任务 tick（pre-t63）—— O-34-1 根因链条

任务定义（`Get-ScheduledTask SteamUnifiedWatchdog`）：

| 字段 | 实测值 |
|---|---|
| principal | **`SYSTEM`** / LogonType=`ServiceAccount` / RunLevel=`Highest` |
| action | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "…\desktop\resources\SteamOne.ps1" -Action heal -NoGui -Quiet -Source watchdog`（**无 `-StateDir` / `-LogDir`**） |
| Interval / ExecLimit / MultipleInstances | `PT5M` / `PT5M` / `IgnoreNew` |

`schtasks /run /tn SteamUnifiedWatchdog` 结果链：
1. run 前 `LastRunTime=11/30/1999 00:00:00`、`LastTaskResult=267011`；run 后瞬间 `result=267009`（SCHED_S_TASK_RUNNING），18 秒后 `last=20:08:00 result=1 next=20:13:00`。
2. **用户侧日志（`%LOCALAPPDATA%\SteamUnified\steam-one.log`）新增 0 行** —— 因为 SYSTEM 侧 LogDir 不同；操作员在用户日志里看不到看门狗的任何动作。
3. 副作用立刻可见：hosts **3007（m6）→ 2879（m4）**、**Caddy 进程消失**、`127.0.0.1:443` 监听 0、`127.0.0.2:27017` 仍在 1。

SYSTEM 侧日志 `C:\Windows\System32\config\systemprofile\AppData\Local\SteamUnified\steam-one.log`（3792 B，mtime 20:08:14）逐条（rid=`073e34cc`，全 `src=watchdog act=heal`）：

```
ACTION heal dryrun=0 admin=1 hosts=C:\WINDOWS\System32\drivers\etc\hosts
event=mutex-wait op=heal scope=Global name=Global\SteamUnified.Mutate.a38fad58
event=mutex-acquired op=heal waited_ms=40
event=heal-stale stale=0 ch= detail=
child SteamProxy.ps1 exited code=1
child SteamProxy.ps1 FAILED out=SP_ACTION=certfix | SP_CADDY=1 | SP_PID=11100 | SP_PORT443=1 | SP_CA=1 | CERT_OK=0 | CERT_THUMB=7267A3CF9810 | CERT_SOURCE=mismatch | CERT_EXPIRES=2036-09-20 | CERT_LEAF_ISSUER=CN=Caddy Local Authority - ECC Intermediate | CERT_ERR=系统里的 Caddy 根证书与 root.crt 指纹不一致（Caddy 数据目录可能被重建）；443 叶子证书无法链到系统里的 Cad
event=heal-certfix code=1 ok=0 detail=root.crt 不存在：C:\WINDOWS\system32\config\systemprofile\AppData\Roaming\Caddy\pki\authorities\local\root.crt
event=heal-target name=community present=2 stale=1
child SteamProxy.ps1 FAILED out=[20:07:38] ========== 关闭 ========== | [20:07:38] 已停止 Caddy (PID 11100) | [20:07:40] hosts 中的 Steam 条目已清除 | [20:07:45] 已删除自启任务：SteamProxyAutostart | [20:07:48] 缺少 ca-state.txt，无法判定根证书来源；已保留（重新 enable 再 disable，或手动删除 LocalMachine\Root 里的 Caddy 根证书）| [20:07:48] ========== 已回到系统默认网络 ==========
event=heal-skip name=cm reason=serving
event=heal-skip name=download reason=serving
RESULT heal code=partial healed=1 detail=已清理 community 段（社区段）；CM 段 仍在服务，跳过清理；下载段 仍在服务，跳过清理
RESULT code=partial enabled=0 hosts=0/2/2
event=mutex-released
DONE code=1
```

旁证：SYSTEM 侧 `steam-community.log` 同步显示 `20:07:18 status caddy=1 port443=1 ca=1 hosts=1` → `20:07:38 disable begin` → `20:07:48 disable end` → `20:07:51 status caddy=0 port443=0 ca=1 hosts=0`；SYSTEM profile 里 **没有** `hosts-meta-{community,cm,download}.json`、`ca-state.txt`、`cm-splitter.pid`、`steam-download.state.json`，只有 `hosts.bak.20261212-200740`(3007 B) 等备份。

⇒ 根因四要素：①身份（SYSTEM）× ②StateDir（systemprofile，空状态）× ③Mutex 名由 StateDir 派生（跨上下文不互斥）× ④heal 把「空状态」当成「残留」。t63 的四条修法正好对应这四点（principal 改交互用户 + 显式 `-StateDir/-LogDir`、Mutex 锚 hosts 路径、no-state 安全阀、heal 不碰任务）。

### 35.4 B2 · 并发（表内标注字节代次）

| 轮次 | 字节代次 | enable | disable | 结束 hosts |
|---|---|---|---|---|
| R1（20:11–20:12:47） | pre-t63（89892） | exit 0 / 73.7 s / ok / READY=3/3 → 3007 `D78CC525` m6 | exit 0 / 40.7 s / ok | **1570 / `1135B869F207CB9C` / m0** |
| R2（20:14–20:16:25） | pre→post 边界 | exit 0 / 121.6 s / ok / READY=3/3 → 3007 **`A9AD7C2BFA03348B`** m6 | **exit 1 / 92.9 s / `CODE=partial`** | **1570 / `1135B869F207CB9C` / m0** |
| B2c（20:21–20:24:21） | post-t63（94099） | exit 0 / ok / READY=3/3 | **exit 1 / `CODE=partial` `PARTIAL=1` `KEPT=0` `STRAY=1`** | **1570 / `1135B869F207CB9C` / m0** |
| B2d（20:25–20:27:01） | post-t63 | exit 0 / ok / READY=3/3 → 3007 `D78CC525` m6 | exit 0 / ok `PARTIAL=0` `STRAY=1` | **1570 / `1135B869F207CB9C` / m0** |

真并发（`Start-Job` ×3，每个 10 次 `SteamOne -Action status -NoElevate -NoGui`，与 enable/disable 重叠，20:25–20:27）：**30 次 status 全部 exit 0**，其中 **21 次 `STEAM_CODE=ok` / 7 次 `partial` / 2 次 `error`**（落在 enable/disable 进行中的过渡窗口）；**无 `Only one usage`、无 `Cannot index`、无 `Exception`**；日志新增 401 行、`mutex-acquired` 2 次 `waited_ms=20,21`；宿主 hosts 最终 **1570 / `1135B869F207CB9C` / m0**。⇒ 并发不破坏 hosts、不产生端口冲突（B2 判**通过**，transition 期间的 partial/error 属状态机过渡，非缺陷）。

**F48（medium，待 t64 复验）**：`disable` 出现两次 **exit=1 + `CODE=partial`**（20:16:25、20:24:21），两次 hosts 都精确回到 `1135B869F207CB9C`/m0，`CH_*_ERR` 全空、`KEPT=0`、`STRAY=1`；未留下可复现的触发条件（第一次跨字节边界，第二次 post-t63）。不许当成「已修」，t64 需在干净的 post-t63 字节上跑 ≥5 轮 disable 确认是否复发。

### 35.5 B3 · 未执行（原因与移交）

- 20:12:23 t63 改写了 `SteamOne.ps1`，20:27:54 起 **t63 正在同一台机器上跑自己的回归**（`D:\Temp\User\t63\run2.ps1`，pid 25836/26600，落盘 `D:\Temp\User\t63\run`；20:28:02 起它 `-Action enable`，20:29:12 又在跑 `heal -StateDir …`）。此时做 10 分钟 soak 会与它正面互踩（同一 hosts、同一 Caddy、同一任务），所得数据无法归因。
- 因此 **B3a（关看门狗 10 分钟）/ B3b（恢复看门狗两个 tick）** 全部顺延到 **t64**，与 captain 的 S1–S6 合并执行；脚本文档已就绪：`D:\Temp\User\qa62\soakA.ps1`（param `-Minutes -Out -One`，每 5 s 采 hosts/listeners/caddy、每 30 s 采 GUI 文本、每 60 s 跑 `heal -Quiet -Source watchdog` 并记录 stdout 字节数，结束时输出 `SOAK_END … heal_stdout_bytes=`）。
- 已知预期：**B3b 在 t63 未生效前必然 FAIL**（每 5 分钟一次 tick 就会拆社区），且日志要看 **SYSTEM profile** 那一份，用户日志不会有行。

### 35.6 其它观察

- **F46（low，captain 已并入 t63）**：`-Quiet` 未做到 0 字节 stdout；实测 1527 B，错误点 `SteamOne.ps1:935 $lines.Add('CH_DL_LISTENERS=' + [int]$Dl.Extra['Listeners'])`（`$Dl.Extra` 为空时索引 null 数组）。t64 的 S5 需在 post-t63 上重测「0 字节」。
- **F49（low，流程）**：QA 在跑 t62 期间，`resources\SteamOne.ps1` 于 **20:12:23** 被 t63 覆盖，导致同一轮里出现两种字节代次的测量。建议后续 backend 落盘前在团队里报一句「字节已换」，QA 侧则以 **sha16 + mtime** 为每段数据的绑定标签（本轮已按此标注）。
- **F47（blocker，已开 t63）**：看门狗 SYSTEM 化拆健康通道（35.3 全链证据）。
- 现场状态（本节落盘时）：hosts **3007 / markers 6**、Caddy 在跑、`SteamProxyAutostart` 存在 —— 这些是 **t63 的 enable** 留下的，我方未做收尾（避免与它互踩）；基线恢复（hosts `1570/1135B869F207CB9C`、markers 0、任务 0、Caddy 0、Root 59/Caddy 证书 1、`ca-state.txt`）作为 **t64 第 0 步**执行。

### 35.7 harness 教训（写进方法库）

1. **给 PowerShell 5.1 生成 .ps1 必须带 BOM**：PS7 的 `Set-Content -Encoding UTF8` 写出的是**无 BOM** UTF-8，5.1 会按 ANSI 读，中文路径变成 `D:\OneDrive\鏂囨。\…`，子进程报 `The argument '…' to the -File parameter does not exist` 且 exit `-196608`（本轮因此白跑两轮并发测试）。正确写法：`Set-Content -Encoding utf8BOM`。
2. `Start-Process -ArgumentList` 会把含空格的路径拆开；要传路径给子进程脚本，用 **`Start-Job -ArgumentList`**（参数按对象传递）或把路径**硬编码进脚本文件**。
3. 采样窗口：`SteamOne disable` 三通道串行 34–93 s，任何「点击→落定」的时间线采样窗口必须 ≥45 s；本轮 R2 的 92.9 s 属于异常长尾（与 F48 同轮）。## §36 t64 总验收：看门狗认人 / heal 负面现场 / `-Quiet` / 回归（2026-12-12 20:40–21:15）

本节验证 t63（看门狗用户化 + 跨上下文变更锁 + heal 状态守卫）与 t61 日志、t58 heal 契约。判据按 captain 口径：第 4 项「点修复 ≤3 s」记 `t_RESULT → 条消失`；任务 XML 规范值 `<LogonType>InteractiveToken</LogonType>`、`<RunLevel>HighestAvailable</RunLevel>`。

### §36.1 绑定字节

| 对象 | 尺寸 | sha16 | 备注 |
|---|---|---|---|
| `desktop\src-tauri\target\release\parallel-network-toolkit.exe` | 3486208 | 2026-12-12 18:40:11 / `8F8C9B596F3CB4B3…6E3D` | 与 captain 通报一致 |
| `desktop\resources\SteamOne.ps1` | 94099 | `45268AA7E7FF461D` | t63 新字节，BOM=True |
| `desktop\resources\SteamProxy.ps1` | 81946 | `0F330EA771899A80` | 未变 |
| `desktop\resources\steam-download.ps1` | 112662 | `18AEE872BBCF5514` | 未变 |
| `desktop\resources\cm-splitter.ps1` | 28734 | `E98A9F271DD707AE` | 未变 |
| `desktop\resources\hosts-util.ps1` | 11075 | `8370B1FC3A822CC0` | 未变 |
| `desktop\resources\split-proxy.ps1` | 20834 | `7C40317D0CBBB559` | 未变 |
| `desktop\resources\multi-fetch.ps1` / `p2p-ctl.ps1` | 6585 / 44685 | `AAB92475FEFCB01B` / `49E94D8B2D8072F5` | 未变 |
| `desktop\resources\Caddyfile` | 497 | `04ACFCC22CC5C69A` | 无 BOM |
| `desktop\src-tauri\src\lib.rs` | 88156 | `919199FC3081E04F` | 未被测试期替换 |
| dist `index.html` | 23394 | `9C308BC61C4A6B00` | |
| dist `index-8oc1YmWS.js` | 40222 | `116DCD767F34B8D3` | |
| dist `index-Bf4wPBb1.css` | 14991 | `A64666070BA44DCD` | |
| dist `window-DgY2fKun.js` | 15512 | `7CB2ED4FBD53C3F9` | |

- **AST**：PS 5.1 `Parser::ParseFile` 全量 8 个 `.ps1`，`AST_TOTAL=8 AST_BAD=0`（脚本内自枚举目录，避免参数传递失配）。
- 测试期脚本字节未变（t49 之后再次确认），`lib.rs` 哈希与 t62 一致。

### §36.2 A 认人 —— PASS（含 F50 打包阻断）

**F50（blocker，打包）**：开工时 `target\release\resources\SteamOne.ps1` 仍是 **89892 / `EB3B1E4C5B2B93A5`（mtime 19:41:07）**，desktop 侧已是 94099 / `45268AA7`；该旧字节中 `# t63：先把 hosts 路径定下来` 与 `heal-state-guard` 均不存在。`%APPDATA%\com.mosesmuxixie.parallelnetwork\scripts\SteamOne.ps1` 同样是旧的 89892 —— 即 GUI 走 `ensure_scripts` 会把旧字节铺到 appdata，等于把 F47（SYSTEM 看门狗）带回产品。

- 处置（按 §32 打包规则）：把 `desktop\resources\*` 覆盖到 `release\resources`，旧 SteamOne 备份后同步；同步后 `common=17 same=17 diff=(空) EXTRA=icon.ico(21142/`C2EB7577A7880757`)` ⇒ `ALL_IDENTICAL=True`。
- **该项结论**：exe 重编后 `release\resources` 未同步是真实存在的发布阻断点，需在构建脚本里固化（不能靠人工）。本轮由 QA 同步后就地继续测试。

**任务身份（`schtasks /query /tn SteamUnifiedWatchdog /xml`）**

| 断言 | 实测 | 结果 |
|---|---|---|
| 主体 = 当前用户 | `<UserId>S-1-5-21-4217640687-2793913694-1049846385-1001</UserId>` → `MOSESX1\xiemu`，与当前进程 SID 完全相同；≠ `S-1-5-18` | PASS |
| 登录类型 | `<LogonType>InteractiveToken</LogonType>` | PASS |
| 权限级别 | `<RunLevel>HighestAvailable</RunLevel>` | PASS |
| 动作带状态路径 | `<Arguments>-NoProfile -ExecutionPolicy Bypass -File "…\desktop\resources\SteamOne.ps1" -Action heal -NoGui -Quiet -Source watchdog -StateDir "C:\Users\xiemu\AppData\Local\SteamUnified" -LogDir "C:\Users\xiemu\AppData\Local\SteamUnified"` | PASS |

enable 三通道（新字节）：exit 0 / **74.1 s** / `CODE=ok READY=3/3 PARTIAL=0`，hosts 3007/`D78CC525FEF88506`/markers 6，caddy pid 22440，任务 `SteamProxyAutostart:Ready,SteamUnifiedWatchdog:Ready`，日志 `event=task-register task=SteamUnifiedWatchdog ok=1`。

### §36.3 B 健康 tick —— PASS（3 连 + 自然 tick）

| 轮次 | 触发 | `LastTaskResult` | hosts | caddy | 127.0.0.1:443 | PA | 日志 |
|---|---|---|---|---|---|---|---|
| tick1 | 20:48:39 | 0 | 3007/D78CC525/m6 | 22440 | 1 | EXISTS | `rid=9ddee227 20:49:15 src=watchdog RESULT heal code=ok healed=0` |
| tick2 | 20:49:31 | 0 | 同上 | 22440 | 1 | EXISTS | `rid=adf51a1e 20:50:14 code=ok healed=0` |
| tick3 | 20:50:29 | 0 | 同上 | 22440 | 1 | EXISTS | `rid=031ac92c 20:51:08 code=ok healed=0` |
| 自然 tick | 20:55:16（`next` 20:55:15→21:00:15） | 0 | 同上 | 22440 | 1 | EXISTS | `rid=ea18cb71 20:55:53 code=ok healed=0` |

三次 detail 全为「证书健康，无需修复；社区段 仍在服务，跳过清理；CM 段 仍在服务，跳过清理；下载段 仍在服务，跳过清理」。**F47 的健康通道不再被看门狗拆掉**，认人与状态目录分离都成立。

### §36.4 C 负面现场

**C1 heal no-state（空 `-StateDir`，通道在线）—— PASS**：exit 0 / 11.0 s，`CODE=ok HEALED=0 STALE=0`，`DETAIL=本 StateDir 无我方状态，跳过清理`；hosts 与 caddy 全程不变。日志链完整：`event=mutex-wait name=Global\SteamUnified.Mutate.4600b4e5` → `mutex-acquired waited_ms=20` → `event=heal-state-guard present=0 dir=…\c1\sd` → `event=heal-skip-all reason=no-state` → `RESULT code=ok enabled=0 hosts=1/2/2` → `DONE code=0`。

**C2 跨上下文互斥 —— PASS**：两个不同 `-StateDir` 的 heal 并发（间隔 3 s），两侧都用 **同一个全局锁名 `Global\SteamUnified.Mutate.4600b4e5`**；A `waited_ms=16`，B **`waited_ms=5952`** 且 B 的 `mutex-acquired 20:57:30.294` 晚于 A 的 `RESULT 20:57:30.241` ⇒ 真正串行、无交叠写；hosts 不变。

**C3 降级现场（删 `ca-state.txt` + 停 caddy）—— FAIL（F51）**

- 现场：`ca-state.txt`（1 B，已备份）删除；杀 caddy 22440 → `127.0.0.1:443=0`。
- `heal`：**exit=1 / 63.2 s / `CODE=partial HEALED=1 STALE=0`**，`DETAIL=已清理 community 段（社区段）；CM 段 仍在服务，跳过清理；下载段 仍在服务，跳过清理`。
- 结果：hosts 3007/`D78CC525`/m6 → **2879/`1B075FD9A93FACC9`/m4**（社区段被清）、caddy 未恢复、`127.0.0.1:443=0`；**`SteamProxyAutostart` 由 EXISTS 变为 NOT_FOUND**；健康下载段仍在（`seg(dl)=True`），CM 仍在服务。
- 随后 `status`：`CODE=partial READY=2/3`、`CH_COMMUNITY_DETAIL=未启用（Caddy 未运行，hosts 无社区块）`。
- **判定**：契约 C3 明确「不得删 `SteamProxyAutostart`、不得清健康下载段」。下载段满足，**自启任务被删违反契约** ⇒ F51（high）。代码路径：`SteamProxy.ps1:132 $script:TaskName = "SteamProxyAutostart"`（disable 分支在清理社区通道时一并删任务；`:1227` 为缺少 ca-state 的 HINT，`:1279` 为 ca-state=0/1 判定），`SteamOne.ps1:1591` 起为 `certfix` 分支、`:1614` 起为 community stale 分支、`:1657` 为 `heal-skip reason=serving`。缺 ca-state 时 certfix 失败 → community 被判 stale → 走 SteamProxy disable → 顺带删自启任务，形成「修不好就把恢复钩子摘掉」的退化。
- 影响：真实用户若手工删过 `ca-state.txt`（§25/§26 的已知场景）再遇到 caddy 掉线，一次 heal 就会同时失去社区与自启恢复能力。

### §36.5 D `-Quiet` 零字节（F46 回归）—— PASS

| 场景 | 退出码 | stdout |
|---|---|---|
| `-Action status -Quiet -NoElevate` | 0 | **0 B** |
| `-Action heal -Quiet -NoElevate`（50.3 s） | 0 | **0 B** |
| `-Action heal -Quiet -StateDir <一个文件>`（异常路径） | 0 | **0 B** |

三条均 0 B，F46 修复有效；异常路径下不再有运行时错误外泄（t62 里是 1527 B 的 `Cannot index into a null array`）。

### §36.6 E 干净一轮回归 —— PASS

`enable`：exit 0 / 71.6 s / `CODE=ok READY=3/3`、hosts 3007/`D78CC525`/m6、`watchdog=EXISTS autostart=EXISTS caddy=2724`。
`disable`：exit 0 / 46.7 s / `CODE=ok KEPT=0 STRAY=1`，hosts 回 **1570/`1135B869F207CB9C`/m0（MATCH=True）**；8 s 后 `watchdog=NOT_FOUND autostart=NOT_FOUND`。

### §36.7 F48 五轮 disable 复验 —— 5/5 PASS

| 轮 | enable | disable | hosts 收尾 | `KEPT` | `STEAM_ERR` |
|---|---|---|---|---|---|
| R1 | exit0 / 77.4 s / ok READY=3 | exit0 / 48.9 s / ok | 1570/`1135B869`/m0 MATCH | 0 | 无 |
| R2 | exit0 / 79.9 s / ok READY=3 | exit0 / 47.6 s / ok | 同上 | 0 | 无 |
| R3 | exit0 / 70.2 s / ok READY=3 | exit0 / 45.4 s / ok | 同上 | 0 | 无 |
| R4 | exit0 / 81.7 s / ok READY=3 | exit0 / 50.0 s / ok | 同上 | 0 | 无 |
| R5 | exit0 / 82.3 s / ok READY=3 | exit0 / 42.4 s / ok | 同上 | 0 | 无 |

每轮 enable 后 fp 恒 `3007/D78CC525FEF88506/m6`、disable 后恒 `1570/1135B869F207CB9C/m0`。**F48（disable 偶发 partial）在本字节上五轮未复现**；§35 记录的两次 exit=1 现象需附 t62 现场条件（当时 heal 已被 SYSTEM 看门狗破坏）看待。

### §36.8 收尾

| 项 | 实测 |
|---|---|
| hosts | **1570 B / `1135B869F207CB9C` / markers 0**（=`… #uu_proxy\r\n` 结尾） |
| 计划任务 | `Steam*` 共 **0** 个（watchdog/autostart 均 NOT_FOUND） |
| 进程 | 产品进程 0（caddy 0、relay 0、exe 已退出 pid 6544 结束） |
| 端口 | loopback 监听 20 个但 **Steam 端口（443/80/27015-27036）命中 0**；443/80 仅 `127.100.163.1`（UU `uu_neths_helper` pid 22136） |
| 证书 | `LocalMachine\Root` **59** 枚、Caddy 根证书 **1** 枚（与基线一致） |
| ca-state | True（C3 删除后已从 1 B 备份恢复） |
| 夹具 | `D:\Temp\User\qa64` 已删（97033 B） |

### §36.9 结论

| 项 | 结论 |
|---|---|
| A 认人（身份/登录类型/权限/状态路径 4 断言 + 8 脚本 AST） | **PASS** |
| A' 打包同步 `release\resources` | **FAIL → F50（blocker）**：SteamOne.ps1 仍是 89892/`EB3B1E4C` 旧字节，GUI 会把 F47 带回来；已按 §32 同步并就位 |
| B 三连 tick + 自然 tick | **PASS**（4/4，无一次改动 hosts/caddy/task） |
| C1 heal no-state | **PASS** |
| C2 跨上下文互斥 | **PASS**（`waited_ms=5952`，全局锁名一致） |
| C3 降级现场 | **FAIL → F51（high）**：heal 删掉 `SteamProxyAutostart`，违反契约 |
| D `-Quiet` 0 B | **PASS**（3/3） |
| E 干净一轮 | **PASS** |
| F48 五轮 disable | **PASS 5/5** |
| 收尾六项 | **PASS** |

**F51 建议修法（交 backend 裁定）**：`SteamOne` heal 的 community 分支在调用 `SteamProxy.ps1 -Action disable` 前应显式保留自启任务（例如传 `-KeepTask`，或在 heal 上下文中禁止 SteamProxy 删任务），或改为「先 certfix → 仍失败则只清 hosts 段、不动任务与进程」。判定 stale 时也应把「缺 ca-state」与「Caddy 未运行」分开，前者只提示、不降级清理。

**F50 建议修法**：把 `desktop\resources\* → target\release\resources` 的同步写进构建脚本（或在 CI 断言 `ALL_IDENTICAL=True`），否则每次改脚本都要靠人工记忆。

### §36.10 方法论沉淀

1. PS 7 里不要在字符串拼接中内联 `if(...)` 表达式（会报 `The term 'if' is not recognized`）——先赋值再拼。
2. `schtasks /query /xml` 输出是 **UTF-16LE**，读 XML 必须按 Unicode 解码；`<UserId>` 常是 **SID**，要用 `SecurityIdentifier.Translate(NTAccount)` 翻译后才能断言「是当前用户」。
3. 自然 tick 的判定不能只看 `NextRunTime`，要 `LastRunTime` 前后对比 + 日志时间戳 `>= tickStart`，否则会把「上一个人工 /run」当成自然触发。## §37 t66：F51/F50 复验（2026-12-12 21:33–21:41）

只验 t65 的两条修复与抽样回归，不重跑全量。绑定字节实测：`SteamProxy.ps1` **83600 / `AAF8338A0B8E7AE2`**、`SteamOne.ps1` **94703 / `72C5543F23905298`**（均 BOM=True、AST errors=0，mtime 21:23:45）；`steam-download.ps1` 112662/`18AEE872`、`cm-splitter.ps1` 28734/`E98A9F27`、`hosts-util.ps1` 11075/`8370B1FC` 未变；exe 未重编，仍 3486208 / `8F8C9B596F3CB4B3` / mtime 18:40:11。

### §37.1 B — F50 同步断言（`tools/check-resources-sync.ps1`）

| 场景 | 调用 | 结果 |
|---|---|---|
| 正向 | `pwsh -File …` | **exit 0**，`RESOURCES_SYNC=1`、`RESOURCES_COUNT_DESKTOP=17 / RELEASE=18`、`RESOURCES_PACKAGING_ONLY=icon.ico` |
| release 侧改 1 字节（Caddyfile 497→498） | `pwsh -File …` | **exit 1**，`RESOURCES_DIFF=Caddyfile desktop=04ACFCC2 release=44F95C28`、`RESOURCES_MISMATCH=1`、`RESOURCES_SYNC=0` |
| 恢复原字节 | `pwsh -File …` | exit 0，`RESOURCES_SYNC=1` |
| release 侧多一个文件（`qa-test-only.txt`） | `pwsh -File …` | exit 1，`RESOURCES_MISSING_IN_DESKTOP=qa-test-only.txt`、`RESOURCES_SYNC=0` |
| 删除该文件后 | `pwsh -File …` | exit 0，`RESOURCES_SYNC=1` |

- **`icon.ico` 单列成立**：断言把它记为 `RESOURCES_PACKAGING_ONLY=icon.ico`，不计入差异（desktop 侧无此文件、release 侧有，17 vs 18 的差就来自它）。
- README.md:52-68 的「构建后必做」小节与脚本行为一致：文档写的就是 `pwsh -File tools\check-resources-sync.ps1`，并给了标准发布顺序。

**F52（medium，工具编码）**：同一脚本用 **Windows PowerShell 5.1** 跑 **exit 1 且整份解析失败**，一行真实输出都没有：

```
At …\tools\check-resources-sync.ps1:15 char:23
+ if (-not $ReleaseDir) {
Missing closing '}' in statement block or type definition.
…（共 8 个解析错误）
```

根因：该文件是 **UTF-8 无 BOM**（size=3335，首字节 `35,114,101`），却写了 `#requires -Version 5.1`；PS 5.1 按 ANSI 解码含中文的注释后字符串边界错位。PS 5.1 下把源码按 UTF8 显式读入再 `ParseInput` → **0 errors**，证明纯编码问题。影响：CI/用户若用 `powershell.exe` 调用，会永远看到 exit 1，把「同步正常」误读成「不同步」；与仓库其余 `.ps1`（全部 BOM=True）不一致。
建议：给该文件加 UTF-8 BOM（或改成纯 ASCII 英文注释），并在 README 注明「必须 `pwsh`（PS 7）」以防误用。

### §37.2 A — F51（heal 保留恢复钩子）

| 步 | 实测 |
|---|---|
| A0 enable 三通道 | exit 0 / 75.2 s / `CODE=ok READY=3/3`；hosts **3007/`D78CC525FEF88506`/m6**；caddy 14212；`PA=EXISTS WD=EXISTS ca=True` |
| 杀 caddy + 删 `ca-state.txt`（段保留） | `caddy=(空)`、`ca=False`，hosts 仍 3007/m6 |
| **A1 heal#1** | **exit 0 / 66.9 s / `STEAM_CODE=ok` / `STEAM_HEALED=1` / `STEAM_STALE=0`** |
|  | `DETAIL=证书健康，无需修复；**已补写 ca-state.txt**；**已清理 community 段（社区段）**；CM 段 仍在服务，跳过清理；下载段 仍在服务，跳过清理` |
|  | **`SteamProxyAutostart=EXISTS`（F51 核心：不再摘恢复钩子）**；`WD=EXISTS`；`ca-state 已自动补回（内容 1）` |
|  | hosts 3007/`D78CC525`/m6 → **2879/`1B075FD9A93FACC9`/m4**（只少社区段 128 B，CM+下载段保留） |
| **A2 heal#2** | exit 0 / 22.0 s / `CODE=ok HEALED=0`；hosts **仍 2879/m4**；`caddy=(空)`；`CERT_OK / SP_CA / SP_CA_WAS_PRESENT` 三个字段**均 `<absent>`**；随后 status `CODE=partial READY=2/3 CH_COMMUNITY_ENABLED=0` |
| **A3 用户 disable** | exit 0 / 44.2 s / `CODE=ok KEPT=0 STRAY=1`；hosts 回 **1570/`1135B869F207CB9C`/m0（MATCH=True）**；**`PA=NOT_FOUND WD=NOT_FOUND`**、caddy 空 |

**A1/A3 PASS，A2 FAIL（F54）**：契约 A2 要求「二次 heal `ok/0`、社区自愈回来（`CERT_OK=1 SP_CA=1`）」，实测只有 `ok/0`，community **没有**重建（`CH_COMMUNITY_ENABLED=0`，三个证书字段根本不输出）。机制读得清：heal#1 已把 community 段摘除，heal#2 现场既无段也无 `443` 监听，`heal-target` 找不到目标 → 只走「跳过清理」，`certfix` 压根没被触发（§35 的 `SteamOne.ps1:1614` 分支在段不存在时不进），所以不会有 `CERT_OK/SP_CA`。t65 交付说明里写的「二次 heal `ok/0` 且 `CERT_OK=1 SOURCE=lm`」在本轮字节与现场上**未复现**。是否让 heal 主动重建社区（等于部分 enable）属产品决策，建议 backend 明确：要么 heal 增加「段缺失且证书健康 → 重建 community 段」的语义，要么把契约 A2 改成「二次 heal 幂等 `ok/0`、不要求自愈」。

**A3 附带异常（F53，low）**：disable 的 `STEAM_ERR=CM：无法逐字节还原（base=1698B/ea4a43ca，now=1570B/1135b869）`。终态 hosts 与基线逐字节相同（`1570/1135B869`），但 CM 的「逐字节还原」守卫报错。成因：三个通道各自记录自己写入前的基线（community 1570 → CM 1698 → 下载 2652/3007）；heal#1 只摘掉 community 段，使 CM 记录的 base（1698）与 disable 时实际看到的文件（2879/1570）不再对应，于是守卫输出误报。**建议**：heal 摘段后同步刷新受影响通道 meta 的 `base_*`（或让 disable 的还原判定以「段内块是否完整摘除」为主、base 比对降级为提示）。

### §37.3 C — 抽样不回归

| 项 | 实测 |
|---|---|
| 健康 tick 抽 1 次（`schtasks /run`） | `LastTaskResult=267009`（运行中）、hosts 与 caddy 均不变；日志 `rid=9c955830 21:34:04 src=watchdog RESULT heal code=ok healed=0 detail=证书健康，无需修复；社区段 仍在服务…；CM 段 仍在服务…；下载段 仍在服务…` |
| `-Quiet` | `status -Quiet` **0 字符**、`heal -Quiet` **0 字符**（exit 0） |

### §37.4 收尾

| 项 | 实测 |
|---|---|
| hosts | **1570 B / `1135B869F207CB9C` / markers 0**，tail16 = `…com #uu_proxy\r\n` |
| 计划任务 | `Steam*` = **0** 个 |
| 进程 | caddy 0、relay 0；**exe 有一个实例 pid 9072 在运行（非本轮启动，疑为 captain 的 GUI 交叉验证），QA 未动它** |
| 端口 | loopback Steam 端口（443/80/27015-27036）**0**；443/80 仅 `127.100.163.1`（UU `uu_neths_helper` pid 22136） |
| 证书 | `LocalMachine\Root` **59**、Caddy 根证书 **1** |
| ca-state | 存在，内容 `1`（heal 自动补写） |
| 夹具 | `D:\Temp\User\qa66` 已删（1922 B） |

### §37.5 结论

| 项 | 结论 |
|---|---|
| A1 heal 保留 `SteamProxyAutostart` + 补写 ca-state + 只清社区段 | **PASS** |
| A2 二次 heal 社区自愈 | **FAIL → F54（medium，契约/实现口径）** |
| A3 用户 disable 注销两任务、回基线 | **PASS**（附 F53 误报） |
| B F50 断言（正向/反向/缺口/PACKAGING_ONLY） | **PASS（pwsh 7）**；**F52（medium）**：PS 5.1 下整份解析失败 |
| C tick / `-Quiet` / 收尾 | **PASS** |

**F51 本身已修好**（A1 硬证据：`PA=EXISTS`、DETAIL 同时含「已补写 ca-state.txt」与「已清理 community 段」、hosts 只少社区段）。**F50 断言可用且能失败**，但必须用 `pwsh`；BOM/PS 5.1 兼容性是真问题（F52）。

### §37.6 方法论

1. 断言类工具必须**在两种宿主上都跑一遍**（`pwsh` 7 与 `powershell.exe` 5.1）：`#requires -Version 5.1` 不等于真的能在 5.1 跑，UTF-8 无 BOM 会直接解析崩。
2. 「反向测试」要用**只差一个字节**的改动（本处 Caddyfile +`#`），才能同时验证 `RESOURCES_DIFF` 的哈希前缀与文件命名。
3. 判断 heal 是否摘任务，必须查 `schtasks /query` 的真实状态，不能只看 `DETAIL` 文本。