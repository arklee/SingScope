# SingScope

macOS 14+ 原生菜单栏工具，使用 Swift 6、AppKit、SwiftUI 和 Charts。0.6.1 支持本机 HTTP / SOCKS 代理、用户级后台运行和连接监控。可选的原生 TUN 开发版增加了睡眠唤醒和切网恢复。

![演示](docs/preview.png)

## 一份主配置

点「导入 / 编辑」或「配置与启动 → 主配置」。本机试用和原生 TUN 共用 `~/Library/Application Support/SingScope/tun.json`，可直接用编辑器修改。点「导入配置…」可预览本地 JSON，确认后复制到主配置。不会启动内核。点「… → 恢复上一版」可以撤回上次导入。手动编辑不产生历史记录。

[配置写法与导入范围](docs/CONFIG.md) · [VLESS Vision 示例](examples/vless-vision.json) · [国内外分流示例](examples/cn-split.json)

## 先试用单个节点

0.6.1 可在不接管系统网络的情况下使用 tun.json。打开「导入 / 编辑 → 检查」，检查通过后点「本机试用…」，核对默认出站类型后确认。仅在测试应用内指定 HTTP 或 SOCKS5 代理 `127.0.0.1:17890`。不需要安装 pkg。请勿把 macOS 系统代理指向此端口。其他本机进程也可以使用这个端口。

试用使用同一份出站和规则，保留系统路由，已有 VPN 仍可能处理 DNS 和代理连接。试用不提供全机统计或 TUN 自动恢复。结束时先撤销测试应用内的代理，再点菜单栏「停止本机试用」。退出界面会保留后台内核。更多信息见 [试用范围和切换前验收](docs/TRIAL.md)。

## 原生 TUN

参见 [TUN 配置、权限及验收说明](docs/TUN.md)。仅编译应用不会安装特权服务。Surge 运行或存在隧道冲突时，应用和服务端都会拦截启动。实际系统服务安装和接管尚未验证。

TUN 自动恢复由特权服务执行。默认只做本地检查，用户可以在 tun.json 中指定 HTTPS 探测地址。详见 [恢复策略及验证方法](docs/RECOVERY.md)。本机代理和外部只读模式不执行这些操作。

## 高级 · 独立内核

打开 `dist/SingScope.app`，点击「高级设置」。无运行中的内核时，首页显示未连接。点「离线演示」才会生成模拟流量。菜单栏可重新打开窗口。

1. 点「显示配置」在 Finder 中定位 `~/Library/Application Support/SingScope/config.json`。首次使用会生成示例。默认只在 `127.0.0.1:17890` 提供 HTTP 和 SOCKS 直连，需手动配置客户端使用这个端口。示例没有节点、没有入站认证，本机其他进程也能使用。
2. 编辑自己的原生 JSON，点「检查配置」执行内核检查。仅使用自己信任的配置。支持标准 JSON，不支持注释。相对路径基于配置目录解析。本机模式要求入站使用 127.0.0.1 和独立端口，仅接受 mixed、socks、http，禁用 set_system_proxy、services、endpoints、debug 和 v2ray_api。
3. 点「启动内核」或「应用并重启」。应用先检查配置，再将运行副本交给当前用户的 launchd。重启会断开已有连接。新控制器未就绪时尝试重启上一次运行的配置，编辑文件保持原样。就绪仅代表本地控制器可用，不保证远端节点可达。
4. 退出 GUI 后内核继续运行，重新打开自动接管。菜单栏「停止本机内核」或管理窗口「停止」会卸载当前会话的任务。注销后不自动启动。移除或移动应用前应先停止内核。
5. 也可用「只读连接其他本机内核」查看已有 Clash API。只读模式仅在内存中保留外部密钥，不启动或停止外部进程。

## 本机数据

配置目录权限为 0700。托管模式保留用户定义的本地控制器端口，缺省使用 19091，并在运行副本中替换为随机控制器密钥。请勿分享运行副本、日志或带有凭据的配置。显式停止后移除运行副本，异常关机或注销可能留下文件。默认日志不自动轮转。

| 文件 | 用途 |
| --- | --- |
| config.json | 用户可编辑的源配置 |
| active.json | 运行副本，含节点信息及本次密钥 |
| job.plist | 当前用户的 launchd 任务定义，不注册开机启动 |
| core.log | 内核标准输出和错误输出 |

## 监控边界

- 每秒读取一次 /connections，按实际间隔计算速率。首次读取、计数回退或间隔达到 4 秒时重建基线。累计下载和上传来自内核计数器。
- 列表可按速率或活跃连接的累计流量排序。暂停列表时总览和菜单栏继续采样。短连接可能漏计，顶部总量仍采用内核统计。隐藏窗口时仍采样。
- 进程按最外层 .app 名称分组，同名应用会合并。应用识别受权限影响。域名和 IP 可能缺失，无法显示 HTTPS 路径。统计只保留在内存中。

## 构建与测试

需要 Xcode、Go 和相邻 sing-box 源码仓库。可设置 SINGBOX_SOURCE 指向其他本地源码目录。构建脚本使用本机架构与临时签名，供本地开发；内核及其许可证放在应用包内。更换内核源码后重新运行 scripts/core.sh。

```sh
scripts/core.sh
scripts/build.sh
open dist/SingScope.app
dist/SingScope.app/Contents/MacOS/SingScope --preview

# 单元测试与当前登录会话下的临时 launchd 服务测试
export SINGBOX_BIN="$PWD/dist/SingScope.app/Contents/Helpers/sing-box"
SINGSCOPE_AGENT_TEST="$SINGBOX_BIN" swift test
python3 scripts/integration.py
# 仅检查 TUN 配置和匿名 XPC，不安装服务、不启动 TUN
SINGSCOPE_CHECK="$SINGBOX_BIN" swift test --filter TunnelKitTests
python3 scripts/audit-tunnel.py
python3 scripts/test-recovery.py
python3 scripts/test-vision.py
```

服务测试使用随机标签和临时目录，验证接管、无效配置、端口冲突、失败回滚、密钥更新与停止。流量测试在回环地址建立独立 SOCKS 连接，验证真实采样及错误密钥拒绝。Vision 测试使用本机临时 TLS 服务、模拟凭据和独立端口，检查 HTTP 与 SOCKS5 转发。均无需 sudo。

## 后续计划

- M2 在独立环境验证特权安装、系统 XPC 授权、双栈接管、进程归属、异常清理与卸载。
- M3 在独立环境验证真实休眠、Wi-Fi 切换、断网回连和故障重建。
- M4 评估原生 SubscribeConnections 事件流、短连接覆盖和后台开销，增加历史回放。
