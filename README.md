# SingScope

为手写 sing-box JSON 的 Mac 用户开发的原生菜单栏工具。当前为只读监控原型，支持 macOS 14+。使用 Swift 6、AppKit、SwiftUI 和 Charts。

![演示](docs/preview.png)

## 使用

双击 dist/SingScope.app。首次启动使用内置演示流量，关闭窗口后点菜单栏重新打开，退出请用菜单栏菜单。演示模式不会连接网络。应用使用本地临时签名。

点击「数据源」，输入本机已运行的 sing-box Clash API 端口和密钥。控制器须仅监听 127.0.0.1，建议设置随机密钥，按需开启 route.find_process。应用不保存密钥，每次启动回到演示模式。不包含内核或特权服务，不改变系统代理、DNS、路由或配置文件。

## 数据含义

- 每秒读取一次 /connections，通过两次采样的累计字节差和实际间隔估算速率。首次读取、计数回退、间隔超过或等于 4 秒时重新建立基线。累计下载来自内核计数器。
- 列表按活跃连接汇总。连接在两次采样之间关闭时，列表可能少计，顶部总量仍采用内核统计。当前窗口隐藏后仍采样，后续需对高连接数的 CPU 和内存做基准测试。
- 进程路径按最外层 .app 名称分组，同名应用会合并。域名和 IP 可能缺失。无法显示 HTTPS 路径。所有统计只在内存中保存。

## 开发

用 Xcode 打开 Package.swift，或执行以下命令。集成测试在本地回环端口运行独立临时 SOCKS 和直连出口，测试结束后关闭内核。无需 sudo。

```sh
swift test
scripts/build.sh
open dist/SingScope.app
dist/SingScope.app/Contents/MacOS/SingScope --preview
# 可选，使用相邻工作区编译集成测试内核
(cd ../sing-box && go build -tags with_clash_api -o ../SingScope/.build/sing-box ./cmd/sing-box)
python3 scripts/integration.py
```

## 后续计划

1. 评估 sing-box 原生 SubscribeConnections 事件能否覆盖短连接、进程路径和结束时的累计值。比较全量采样开销，增加轻量后台模式和 15 分钟回放。
2. 单独开发 launchd 服务和受限 XPC 管理接口。先用非特权本地代理验证独立启动、退出 GUI、重启接管、配置验证与回滚。禁止通过特权接口传入任意二进制、命令和未经验证的配置路径。
3. 接入直接 utun。切换前检查既有隧道和路由冲突，保存自身修改记录，停止时只撤销自身变更。用隔离测试环境验证崩溃清理和 DNS 恢复。
4. 验证睡眠、唤醒、Wi-Fi 切换与离线恢复。等待物理链路稳定，分别检查 DNS、直连和代理，连续失败时按退避策略恢复。记录原因和结果，避免网络本身离线时反复重启。
