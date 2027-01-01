# SingScope 0.6.1 独立审查报告

- 审查对象：SingScope 0.6.1（提交 `e4d3eca`）
- 审查依据：全部源码、测试、打包脚本与 `docs/idle.png`、`docs/preview.png`、`docs/tun.png` 三张预览图

## 一、总体判断

SingScope 0.6.1 在监控核心（`Sources/Monitor`）和最小特权意识上基础扎实，但整体产品形态被开发期的“无侵入试跑”约束严重扭曲：当前演变成了**四套运行/连接入口、两份独立配置、两套后台生命周期、两套校验路径**的工程拼装体。对照预览图可见，`docs/idle.png` 没有直接开关，主按钮只是“导入 / 编辑”；`docs/tun.png` 塞满说明文案且蓝色主按钮竟然是“本机试用…”，核心的“启动 TUN…”反而退居右下角置灰。

更关键的是，原生 TUN 从未完成实机验证，代码中存在多处上线即踩坑的真实缺陷：校验与运行期彻底丢弃 `sing-box` 错误输出、root 进程每 3 秒 `fork/exec` 三次、LAN DNS 绕过 TUN 导致分流配置形同虚设、WPAD 或瞬时锁屏状态永久杀死 TUN、IPv4-only 环境触发重启循环，以及缺失最基本的 macOS 窗口快捷键。建议**直接删掉所有非 TUN 模式，统一为单配置单后台，并重写薄壳 UI**。

---

## 二、入口与模式取舍

| 现存入口 | 决策 | 依据与边界 |
| --- | --- | --- |
| **原生 TUN**（`TunnelDaemon` + `tun.json`） | **保留并升格为唯一模式** | 符合“开关原生 TUN + 监控流量”的唯一日常核心。 |
| **本机试用**（`tun.json` 转 `127.0.0.1:17890`） | **删除** | 开发期规避 Surge 的临时脚手架；抢占主视觉焦点，引入双端口与双进程状态机。 |
| **高级 · 独立内核 / 本机代理**（`CoreService` + `config.json`） | **删除** | 强迫手写 `inbounds` 且禁用 `endpoints`/`services`，与“软件管入站”定位冲突，是配置混乱根源。 |
| **只读连接外部 Clash API** | **删除** | 早期纯监控原型遗留，增加 `managed == nil && source != nil` 分支，无必要保留。 |
| **离线演示**（`Demo`） | **移出产品 UI，仅保留 `--preview` 与单测** | 日常工具首屏不需要常驻“离线演示”按钮；`Monitor.Demo` 留作截图与单测夹具即可。 |

**独立判断**：不需要为了“故障回退”保留一套本机 HTTP/SOCKS 代理模式。对自建 VLESS 的资深用户，出问题时最需要的是**一键停掉 TUN 立刻恢复直连网络**，加上**立刻看到 `sing-box` 报错原因**，而不是切到一个还需手动改应用代理的 `17890` 端口。

---

## 三、十项逐项审查

### 1. 首次使用
- **现状与证据**：`docs/idle.png` 顶部大面积暗色 Banner 无任何操作，中部并列“主配置 · 本机试用与 TUN”与“独立内核”，底部挂着“离线演示”；打开 `docs/tun.png` 后又出现“特权服务未安装”与 Finder 定位 `安装包` 菜单。首次配置、安装特权服务、启动 TUN 三步被拆散在窗口、Sheet、Alert 和 Finder 四个界面里。
- **问题**：用户不知道第一步该点哪里；`ProfileStore.editableFile()` 默认生成的 `TunnelProfile.example` 仅有 `direct` 出站，未提示最小可用结构，也无法在 UI 中直接看到配置文件路径或一键打开编辑器。

### 2. 日常使用
- **现状与证据**：`Sources/SingScope/App.swift` 菜单栏菜单只有“打开 SingScope / 配置与启动… / 停止（仅运行时出现） / 退出”，**没有“启动 TUN”**；`Sources/SingScope/Dashboard.swift` 顶栏也只有“配置与启动”，没有启停按钮；`Sources/SingScope/TunnelPanel.swift` 每次点击“启动 TUN…”都强制弹出阻塞式确认 `Alert`。
- **问题**：日常最高频的“开 TUN”操作需要 4–5 次点击穿越 3 层界面，完全反直觉。且修改 `config.json` 后缺少一键“重载/重启 TUN”，必须先停再启。

### 3. 故障与回退
- **真实 Bug（P0，排障盲区）**：
  - `Sources/TunnelKit/Control.swift` 的 `CoreCheck.validate` 将 `proc.standardError` 重定向到 `FileHandle.nullDevice`，校验失败永远只报一句笼统的“sing-box 检查未通过，请检查出站和规则”，把原生 `sing-box check` 精确到字段名的报错彻底吞掉。
  - `Sources/TunnelDaemon/Daemon.swift` 启动 `sing-box run -c stdin` 时同样将 `standardOutput`/`standardError` 全部丢进 `FileHandle.nullDevice`。节点连不上、规则集路径错、TLS 握手失败或内核崩溃时，用户无日志可查。
- **真实 Bug（P1，静默停止丢失原因）**：`Daemon.swift` 因冲突自动停止后将原因写入 `report`，但 `TunnelPanel.swift` 的 `syncTunnel()` 发现 `key.isEmpty` 后直接将 `tunnel = false`、`message = "TUN 已停止。"`，主窗口切回 `idle` 视图，`recoveryReport` 被隐藏，用户不知道为何断线。

### 4. 菜单栏与菜单
- **现状与证据**：`Sources/SingScope/App.swift` 固定 `status.length = 84`，用双行 `9.5pt` `attributedTitle` 显示上下行速率。
- **问题**：
  - `bytes()` 在 `<100` 时保留两位小数、`>=100` 时零小数（如 `99.99 KB/s` 与 `100 KB/s`），数字跳动且双行未设置 `cell?.usesSingleLineMode = false` 及垂直对齐校正，在刘海屏/不同缩放下易裁切。
  - 菜单未提供启停开关、重启、重置连接、打开配置、查看日志等日常高频项。

### 5. 仪表盘
- **优点**：`docs/preview.png` 的顶部深色总览卡、60 采样折线图、四维度分段切换和等宽数字对齐清晰克制，**建议保留核心视觉与结构**。
- **真实 Bug 与缺失**：
  - **出口链方向写反**：`Sources/Monitor/Traffic.swift` 注释明确指出 `sing-box` 的 Clash API 返回的 `chains` 是倒序（出口在前、路由决策在后），但 `Flow.outbound` 直接执行 `chains?.joined(separator: " → ")`，导致多层出站显示反向。
  - **渲染与交互缺陷**：`Dashboard.swift` 在 `body` 内每次渲染重算 `frame.rows(...)`；展开大流量应用（如浏览器上百条连接）时 `ForEach(row.flows)` 全量展开卡顿；缺少主窗口直接开关 TUN、复制域名/IP、关闭单条连接的快捷操作；顶部“累计下载”是内核启动至今总量，列表“流量”仅汇总当前活跃连接，口径差异藏在 `.help()` 里不够直白。

### 6. 原生 macOS 交互
- **真实 Bug（P1）**：
  - `Sources/SingScope/App.swift` 自建 `NSApp.mainMenu` 仅含“编辑（a/c/v/x）”，**缺少 `Cmd+W`（关窗）、`Cmd+Q`（退出）、`Cmd+F`（聚焦搜索）、`Cmd+,`（打开配置）**。窗口获焦时按 `Cmd+W` 和 `Cmd+Q` 均无响应。
  - 未设置 `window.setFrameAutosaveName`，每次启动强制重置到 `870x640` 居中。
  - `applicationDidFinishLaunching` 无条件调用 `show()` 抢占前台，且先于 `perform(.restore)` 完成，导致每次启动先闪现“正在检查内核”的空态页再跳监控页。
  - **竞态锁死 Bug（P0）**：`TunnelPanel.swift` 的 `.onAppear { model.operate(.refresh) }` 若恰逢启动期 `model.working == true` 会被 `guard !working else { return }` 静默丢弃，导致 `model.blockers` 永久停留在初始值 `["正在检查网络状态"]`，“启动 TUN…”按钮永久置灰，必须手动点“刷新”。

### 7. 配置与迁移
- **过度工程与方言污染**：
  - `Sources/TunnelKit/TunnelProfile.swift` 在 `tun.json` 顶层引入非原生字段 `recovery_url`，破坏原生 `sing-box check -c tun.json` 兼容性，违背“不要配置方言”原则。
  - `Sources/TunnelKit/ProfileStore.swift` 的 `normalize` 用 `JSONSerialization` 重写文件，打乱用户手写 JSON 键序，且拒绝 `sing-box` 原生支持的注释语法。
  - `Sources/CoreService/Profile.swift` 与 `TunnelProfile.swift` 并存，一套强制手写 `inbounds`，一套自动剥离 `inbounds`，用户极易改错文件。
- **真实网络缺陷（P0，DNS 绕过）**：
  - `TunnelProfile.swift` 硬编码 `route_address: ["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"]` 且声明不修改系统 DNS。但在 macOS 常见家庭/办公 Wi-Fi 下，DHCP 分配的 DNS 往往是局域网网关（如 `192.168.1.1`），其子网路由比 `/1` 更具体，导致系统 `mDNSResponder` 的 UDP/53 查询**完全绕过 `utun`**。`examples/cn-split.json` 里的 `hijack-dns` 和国内/代理 DNS 分流在实机上几乎全部失效，仅剩 TLS SNI 嗅探兜底。
  - **务实解法**：不在 Swift 里造 DNS 解析器，而是遵循原生 `sing-box` 能力——在配置边界明确说明“若使用内置 DNS 分流/FakeIP，应通过 `tun` 配合系统 DNS 指向隧道地址（如 `172.29.255.2`，并在停止/异常退出时恢复），或由用户配置 `platform` / 上游 DoH”。具体实现建议由 `TunnelDaemon` 在启动 TUN 时按配置（检测用户 JSON 是否声明了 `dns`）可选接管并托管恢复系统 DNS，或将 `172.29.255.2` 明确纳入最小可控边界；若本版坚持不改系统 DNS，则必须如实修正 `examples/cn-split.json` 和文档，不能给出实际失效的分流方案。

### 8. 权限与后端架构
- **真实 Bug（P0，root 污染用户目录权限）**：
  - `Sources/TunnelDaemon/Daemon.swift` 以 `root` 运行 `sing-box`，且 `currentDirectoryURL` 指向 `~/Library/Application Support/SingScope`，`Umask` 为 `0o077`。只要用户在配置中启用了 `experimental.cache_file`（如 `cache.db`）或 `log.output`，`sing-box` 就会在用户目录生成 `root:wheel 0600` 文件，导致普通用户和非特权 `sing-box check` 后续直接 `EACCES` 报错。
- **真实 Bug（P1，安装升级竞态与签名摩擦）**：
  - `packaging/install/preinstall` 执行 `launchctl bootout` 后不等待旧 `TunnelDaemon` 与子进程退出完毕即覆盖二进制并 `bootstrap`，升级时易竞争失败。
  - `scripts/package-tunnel.sh` 采用临时签名 `--sign -` + `plist` 写死 `CDHash`，导致本地每次重编 App 都破坏 XPC 鉴权，必须重新安装 `.pkg`。
- **架构取舍**：鉴于本工具要求内置原生 `sing-box` CLI 且面向本机/少数用户，继续采用 **LaunchDaemon + XPC** 路线是务实的（不必强上需要特殊审批和 `libbox` 重写的 `NEPacketTunnelProvider`），但应支持可选本地自签代码证书（`SIGN_IDENTITY` 环境变量）稳定签名以消除重编即失配，并在 UI 检测到 `CDHash`/版本不匹配时直接给出清晰提示。

### 9. 恢复策略
- **过度工程与真实 Bug**：
  - **硬编码竞品检测（P0，必须删）**：`Sources/TunnelKit/Guard.swift` 用 `/usr/bin/pgrep -ix Surge` 硬拦截并自动杀隧道，必须彻底移除。
  - **误杀正常网络（P0）**：`Guard.swift` 将 `ProxyAutoDiscoveryEnable`（WPAD）和 `ProxyAutoConfigEnable`（PAC）视为致命冲突；`Daemon.swift` 在 `SCDynamicStoreCopyConsoleUser` 瞬时返回 `nil` 时 `consoleUID()` 返回 `0 != owner`；`Recovery.swift` 对 `conflict` 零防抖直接 `stopped = true` 永久停机。在公司 Wi-Fi 或睡眠唤醒瞬间极易误杀 TUN。
  - **IPv4-only 环境重启风暴（P1）**：`Guard.swift` 要求自有 `utun` 同时持有 4 条分段路由（`owned.count == 4`），且对任意 `utun` 前缀 `<= 8` 判冲突；一旦设备关闭 IPv6 或存在企业分流 `utun`，将触发持续重启循环或拒绝启动。
  - **无探测时的“假活”盲区**：未配 `recovery_url` 时，唤醒/切网只做一次 `DELETE /connections` 就永久标记健康；若内核出口卡死但控制器存活，不会自动重建。建议删除 `recovery_url` 方言，默认保持“睡眠/切网后防抖 2s -> 重置连接 + 检查进程/网卡/控制器”，并在菜单栏提供一键“重启 TUN”，把极少数需要主动探测的需求留到以后用独立应用偏好项（而非写进 `sing-box` JSON）处理。

### 10. 性能与测试
- **真实性能 Bug（P0/P1）**：
  - **每 3 秒 3 次 root 子进程派发**：`Daemon.swift` 的 3 秒循环每次都调用 `TunnelGuard.inspectNetwork`，反复执行 `pgrep` + 两次 `netstat -rn`（每天约 8.6 万次 root `fork/exec`），严重耗电。
  - **关窗后仍全量轮询与重绘**：`window.isReleasedWhenClosed = false` 导致关闭监控窗口后，`Model.swift` 仍每秒拉取全量 `/connections` JSON 并驱动 SwiftUI + `Charts` 重绘，`Dashboard.swift` 的 `.task` 仍每 5 秒新建并销毁一次特权 `NSXPCConnection` 拉取诊断。
- **测试缺口**：
  - 现有单测和回环集成测试质量不错，但**真实特权安装、系统 Mach XPC、真实 `utun` 双栈/IPv4-only 收发、真实 LAN DNS 行为、真实合盖唤醒与卸载均未验证**。
  - `SingScope` App 目标没有任何状态机单测（`restore` 竞态、配置迁移、关窗降频均无覆盖）。

---

## 四、重写边界、界面结构与主操作文案

### 1. 代码重写与裁剪边界
- **删除**：`Sources/CoreService/` 全部文件、`Tests/CoreServiceTests/`、`Sources/SingScope/ServicePanel.swift`、`Sources/SingScope/TunnelPanel.swift`、`scripts/test-vision.py`（迁为普通配置校验）、`docs/TRIAL.md`。
- **保留并小改**：
  - `Sources/Monitor/Traffic.swift`（修 `chains` 反转、补 `/traffic` 流式读取供关窗菜单栏使用）。
  - `Sources/Monitor/Controller.swift`（补 `/traffic` 与单连接关闭 `DELETE /connections/:id`）。
  - `Sources/SingScope/Dashboard.swift`（保留顶部深色总览卡、折线图、四维度列表；重写顶栏、空态与配置抽屉/弹窗）。
- **核心改造**：
  - `Sources/TunnelKit/`：合并为 `ConfigStore.swift`（管理单一 `config.json` 与备份/迁移）、`TunnelProfile.swift`（仅管入站与控制器，删除 `recovery_url` 与 `localTrial`）、`Guard.swift`（去 Surge/WPAD 硬拦截，改按需调用）、`Control.swift`（`CoreCheck` 捕获并返回 `sing-box` stderr，XPC 增加日志读取）。
  - `Sources/TunnelDaemon/`：`Daemon.swift` 捕获 `sing-box` 最近日志（环形缓冲或受控日志文件）、隔离 root 运行缓存目录、事件驱动替代 3 秒 `netstat` 轮询、`consoleUID` 校验防抖。
  - `Sources/SingScope/App.swift` & `Model.swift`：补齐原生菜单与快捷键、窗口可见性感知、单一清晰状态机。

### 2. 具体界面结构

**A. 菜单栏图标与菜单（唯一高频入口）**
- 图标态：
  - 未运行：单色波形图标（`waveform.path.ecg`）；异常：`exclamationmark.triangle`。
  - 运行中：紧凑等宽双行速率（`↓ 1.2 MB/s` / `↑ 128 KB/s`，单行宽度动态或 1 位小数定宽，不跳动）。
- 菜单结构（`NSMenu`）：
  1. 状态行（禁用态，如 `TUN 运行中 · 默认出口 edge`）
  2. **`启动 TUN`** / **`停止 TUN`**（顶格唯一主开关）
  3. **`重置连接`**、**`重启 TUN`**（仅运行中显示）
  4. 分割线
  5. **`打开流量监控`**（`Cmd+O`）
  6. **`编辑配置 (config.json)`**（`Cmd+,`）、**`检查配置`**、**`导入配置…`**
  7. **`查看内核日志`**
  8. 分割线
  9. **`退出 SingScope`**（运行中显示 `退出界面（TUN 保持运行）`，按住 Option 切换为备用项 `停止 TUN 并退出`）

**B. 主窗口（Dashboard，不再套多层 Sheet）**
- **顶栏（单行工具栏）**：左侧 `SingScope` + 状态圆点与简短状态；右侧依次为：`配置`（菜单按钮：编辑 `config.json` / 检查配置 / 导入配置 / 恢复上一版 / 查看日志）、**主按钮（`启动 TUN` / `停止 TUN`）**。
- **异常/前置条件提示条（按需出现，平时隐藏）**：
  - 未安装服务：单行黄色横幅 `未安装 TUN 系统服务` + 右侧按钮 `查看安装包` / `刷新状态`。
  - 检测到路由冲突或系统代理：单行提示条，明确具体网卡或原因，不堆大段文档。
  - 配置错误或启动失败：可折叠等宽字报错块，直接展示 `sing-box` 原生 stderr，附 `编辑配置` 与 `查看日志` 按钮。
- **内容区**：
  - 运行中：保留 `docs/preview.png` 的深色总览卡 + 维度/排序/暂停/搜索栏 + 连接列表；展开项支持复制域名/IP 和关闭单条连接。
  - 未运行：精简为空态卡片，只展示两件事——当前 `config.json` 摘要（如 `默认出站 edge (VLESS) · 9 条规则 · 3 个 DNS`）+ `启动 TUN`（主按钮）与 `编辑配置` / `导入配置…`（次按钮）。无大段说明，无“离线演示”。

### 3. 主操作与状态文案规范

| 运行状态 | 顶栏/菜单状态文案 | 主按钮文案 | 辅助提示/动作 |
| --- | --- | --- | --- |
| 未安装特权服务 | `未安装系统服务` | `启动 TUN`（禁用） | 横幅：`需安装 SingScope-Tunnel.pkg 后启用 TUN` + `显示安装包` |
| 配置无效 | `配置错误` | `检查配置` | 展示 `sing-box check` 原始报错首行（可展开）+ `编辑配置` |
| 已停止（就绪） | `已停止` | `启动 TUN` | 副文本：`config.json · 默认出站 edge (VLESS)` |
| 启动/重启中 | `正在启动 TUN…` | `启动中…`（禁用） | 菜单栏与顶栏显示小型进度指示 |
| 运行中 | `TUN 运行中` | `停止 TUN` | 菜单栏显示实时速率；底栏简洁显示上次恢复事件（如有） |
| 唤醒/切网恢复中 | `正在恢复网络…` | `停止 TUN`（可用） | 保持可随时手动停止，不锁死停止按钮 |
| 异常/冲突停止 | `TUN 已停止（原因摘要）` | `重新启动 TUN` | 保留具体原因横幅 + `查看日志` |

---

## 五、分优先级改造清单与验收方法

### 本次必须改（P0 · 上线阻塞）

1. **删除多余模式与统一单配置 `config.json`**
   - 位置：`Sources/CoreService/`、`Sources/SingScope/ServicePanel.swift`、`Sources/SingScope/TunnelPanel.swift`、`Sources/TunnelKit/ProfileStore.swift`、`Sources/TunnelKit/TunnelProfile.swift`
   - 改法：删除 `CoreService`、本机试用、独立内核、只读外部 API 和 UI 离线演示；主配置定名为 `~/Library/Application Support/SingScope/config.json`。迁移逻辑：首次启动若存在 `tun.json` 且无 `config.json` 则原子重命名；若两者并存则先备份旧 `config.json` 为 `config.legacy.json` 再迁移 `tun.json`；若旧 `gui/<uid>/local.arkli.SingScope.core` 任务仍在运行，提示或清理后切换。移除 `recovery_url` 非原生字段，改 `ProfileStore` 导入时尽量保持原文件（仅对用户明确需剥离的 `inbounds`/`clash_api` 做最小改动，且不阻断原样编辑）。
   - 验收：空目录启动生成单份 `config.json`；带旧版 `tun.json` + `config.json` 启动不丢失任何节点；用原生 `sing-box check -c config.json`（补入站后）无未知字段报错。

2. **透传 `sing-box` 校验报错与守护进程运行日志**
   - 位置：`Sources/TunnelKit/Control.swift`（`CoreCheck.validate`）、`Sources/TunnelDaemon/Daemon.swift`
   - 改法：`CoreCheck.validate` 捕获 `stderr` 末尾 2 KB 拼入错误返回；`Daemon.swift` 将 `sing-box` 的 `stdout`/`stderr` 写入受限大小环形缓冲（或权限 `0640` / 独立目录日志文件），并在 `TunnelControl` XPC 增加 `recentLog(reply:)`；`sing-box` 运行目录与缓存隔离，避免以 `root 0600` 污染用户配置目录。
   - 验收：故意在 `config.json` 写入拼错字段或不存在的 `.srs` 路径，UI 直接显示 `sing-box` 原始行号/字段报错；启用 `cache_file` 运行 TUN 后，用户目录不产生普通用户不可读的 root 属主文件。

3. **清理竞品检测与危险自动停机逻辑**
   - 位置：`Sources/TunnelKit/Guard.swift`、`Sources/TunnelDaemon/Daemon.swift`、`Sources/TunnelDaemon/Recovery.swift`
   - 改法：删除 `pgrep -ix Surge`；将 `ProxyAutoDiscoveryEnable`/`ProxyAutoConfigEnable` 移出阻断条件，HTTP/SOCKS 系统代理改为非阻断提醒；`consoleUID()` 变更需连续 2 次确认且排除 `nil` 返回的 `0` 瞬态；`missingRoutes` 按系统当前实际具备的协议族（IPv4 必检，IPv6 仅在物理接口存在全局 IPv6 或 TUN 配有 IPv6 路由时检查）校验，避免 IPv4-only 环境循环重启。
   - 验收：在开启系统代理、WPAD 或关闭 IPv6 的环境下，TUN 可正常启动且唤醒后不被误杀；单测覆盖 `consoleUID == 0` 瞬态与 IPv4-only 路由表。

4. **重写菜单栏主控与精简主窗口，消除启动竞态**
   - 位置：`Sources/SingScope/App.swift`、`Sources/SingScope/Model.swift`、`Sources/SingScope/Dashboard.swift`
   - 改法：按第四节结构重写菜单与主窗口，提供菜单栏与顶栏一键启停（取消日常启动确认弹窗）；修复 `onAppear` 与 `working` 冲突导致的永久置灰 bug；启动时先静默同步守护状态，已有 TUN 运行时不强弹空态闪烁。
   - 验收：点击菜单栏 1 步启动/停止 TUN；启动过程中打开配置不出现“正在检查网络状态”卡死。

5. **核实并解决 macOS LAN DNS 绕过 TUN 问题**
   - 位置：`Sources/TunnelKit/TunnelProfile.swift`、`Sources/TunnelDaemon/Daemon.swift`、`examples/cn-split.json`、`docs/CONFIG.md`
   - 改法：在实机 LAN DHCP DNS（如 `192.168.1.1`）环境中实测 `examples/cn-split.json`。若要原生 `dns` 分流真正生效，由 `TunnelDaemon` 在用户配置含 `dns` 段时可选启用标准 DNS 接管（将物理服务 DNS 指向 TUN 地址并在 `stop`/异常退出时恢复），否则删改误导性的 `hijack-dns` 宣传并给出真正经过 `utun` 的配置指引。
   - 验收：实机抓包或 `scutil --dns` + 监控列表验证，国内域名命中直连、海外域名经 `edge` 解析，停用 TUN 后原 DNS 100% 还原。

### 本次必须改（P1 · 稳定与原生体验基线）

6. **消除后台空转与高频进程派发**
   - 位置：`Sources/TunnelDaemon/Daemon.swift`、`Sources/TunnelDaemon/Link.swift`、`Sources/SingScope/Model.swift`、`Sources/SingScope/Dashboard.swift`
   - 改法：守护进程改由 `SCDynamicStore` 监听 `Global/IPv4`、`Global/IPv6` 及接口变化触发检查，常规心跳只做进程内 `child.isRunning` + `getifaddrs` + `/version`，彻底去掉每 3 秒 `netstat` 子进程；主窗口关闭时停止 `.diagnostics` XPC 轮询，菜单栏改读轻量的 Clash API `/traffic` 流且不再触发隐藏窗口的 SwiftUI 重绘。
   - 验收：关窗静置 10 分钟，Activity Monitor 观测 `SingScope` 与 `TunnelDaemon` CPU 占用趋近 `0%`，`dtrace`/日志确认无周期性 `netstat` 进程产生。

7. **修补原生 macOS 细节、连接链顺序与安装脚本竞态**
   - 位置：`Sources/SingScope/App.swift`、`Sources/Monitor/Traffic.swift`、`packaging/install/preinstall`、`scripts/package-tunnel.sh`
   - 改法：补全标准应用菜单与快捷键（`Cmd+W`/`Cmd+Q`/`Cmd+,`/`Cmd+F`）和 `setFrameAutosaveName`；修正 `Flow.outbound` 为 `chains?.reversed().joined(separator: " → ")`；`preinstall` 在 `bootout` 后轮询等待旧守护退出再继续安装；`package-tunnel.sh` 支持 `SIGN_IDENTITY` 复用本机证书，减少重编重装。
   - 验收：窗口获焦按 `Cmd+W` 仅关窗不退进程、`Cmd+Q` 正常退出；双层出站链路按“策略 → 节点”正序显示；运行中覆写安装 `.pkg` 无 `bootstrap` 报错。

8. **补齐真机最小闭环验收**
   - 改法：在可断网测试机执行一次完整闭环：安装 `.pkg` → 导入真实 VLESS `config.json` → 启动 TUN → 验证双栈/IPv4-only 流量、进程识别、DNS、局域网互访 → 关窗看菜单栏速率 → 合盖休眠 5 分钟唤醒 + 切 Wi-Fi/热点 → 验证恢复与一键停止 → 卸载 `.pkg` 后核对路由表与 DNS 无残留。

### 以后可做（P2 · 明确暂缓）

- **连接流式监控与短连接历史**：评估 `sing-box` 原生事件流（WebSocket `/connections` 或日志流），解决 1 秒轮询漏计极短连接的问题，按需保留最近数分钟的已关闭连接记录。
- **可选主动健康探测**：若实机唤醒后仍遇到“内核活着但节点卡死”，再在应用自身偏好设置中增加可选探测 URL，经 XPC 参数传入守护进程，绝不污染 `config.json`。
- **SMAppService 迁移**：若后续使用稳定的 Developer ID 签名，可将 `.pkg` 替换为 `SMAppService.daemon`，在应用内一键注册与升级系统服务，彻底摆脱 Finder 找安装包流程。
