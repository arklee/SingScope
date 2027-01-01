# 原生 TUN · 0.6.0 开发版

当前阶段完成了本机编译、配置检查、路由冲突测试、匿名 XPC 通信和安装包静态检查。尚未执行管理员安装、系统 Mach 服务连接、实际 utun 收发或路由恢复测试。已验证模拟唤醒、切网决策及本机回环连接重置，尚未验证真实唤醒和切网。首次切换应在允许短暂断网的独立环境验证。

## 不切换网络即可检查

打开「配置与启动 → 主配置」。面板会显示当前冲突。「… → 在 Finder 中显示」定位到 `~/Library/Application Support/SingScope/tun.json`，文件不存在时创建仅直连示例。「检查」执行 `sing-box check -c stdin`。这些操作都不创建网卡。「本机试用」可复用出站和规则，仅在回环地址启用 HTTP 和 SOCKS5 代理。不要在 Surge 运行时接管路由。

应用的「安装包」菜单只在 Finder 中定位文件。两个 pkg 均未公证或使用 Developer ID 签名，适用于此本机开发构建。安装程序需要管理员权限。

| 构建产物 | 用途 |
| --- | --- |
| dist/SingScope.app | 原生界面和非特权检查内核 |
| dist/SingScope-Tunnel.pkg | 安装或更新配对的系统服务及专用内核 |
| dist/Remove-SingScope-Tunnel.pkg | 卸载系统服务和专用内核，保留用户配置 |

## 受限的 tun.json

本机试用和 TUN 共用 [主配置](CONFIG.md)，支持受限的 outbounds、route、dns、log 和 [recovery_url](RECOVERY.md)。高级独立内核使用 config.json。不会把本机代理配置直接交给 root。下面是测试结构，192.0.2.10 为文档保留地址，不能作为真实节点。

```json
{
  "outbounds": [
    { "type": "socks", "tag": "edge", "server": "192.0.2.10", "server_port": 1080 },
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "final": "edge",
    "rules": [{ "ip_is_private": true, "outbound": "direct" }]
  }
}
```

- 接受 direct、selector、socks、http、shadowsocks、trojan、vless、vmess、hysteria2、tuic 的部分参数。支持有限的 TLS、uTLS、Reality 和 transport 字段。路由动作支持 route、reject、sniff 和限定范围的 hijack-dns。具体字段见 [TunnelProfile.swift](../Sources/TunnelKit/TunnelProfile.swift)。额外字段、任意文件引用、插件、外部规则集和自定义入站会被拒绝。
- 运行时固定生成 IPv4 / IPv6 双栈 tun 入站，MTU 1400，启用自动出口识别、进程识别及协议嗅探。默认使用系统解析器，不改系统 DNS 设置，不保证 DNS 查询通过远端节点。更具体的路由可能绕过 TUN。
- 控制器仅监听 127.0.0.1:19092。每次启动重新生成密钥。运行配置经 stdin 传入内核。用户的 tun.json 可能包含明文节点凭据，请妥善保管。

## 服务与权限

服务名为 local.arkli.SingScope.tunnel，文件位于 /Library/PrivilegedHelperTools/local.arkli.SingScope.tunnel/，系统任务位于 /Library/LaunchDaemons/local.arkli.SingScope.tunnel.plist。安装包记录构建用户 UID 和配套应用 CDHash。系统服务使用签名要求校验连接，检查当前控制台用户，XPC 接口提供状态、恢复诊断、启动和停止。重新构建后若 CDHash 变化，应先用旧版停止 TUN，再更新配套服务。不要在隧道运行时覆盖应用。

安装服务不会自动启动 TUN。仅在无冲突时，通过「刷新 → 启动 TUN…」并确认接管。确认前检查配置并显示默认出站类型、规则数和探测方式，确认后服务使用同一份配置快照复验。退出 GUI 不会自动停止隧道。停止请使用菜单栏「停止 TUN」或管理面板。服务监测控制台用户和网络冲突，遇到冲突时尝试停止自身内核。无需手工删除其他软件的 utun 或重置整机路由。

## 自动恢复

TUN 启动后，服务在后台区分网络暂时不可用、隧道自身异常和其他代理接管。用户主动停止或检测到冲突后不自动重启。恢复使用本次已验证的配置，不读取磁盘上还未应用的更改。详见 [恢复策略及验证方法](RECOVERY.md)。

## 独立环境验收清单

1. 记录原有路由、DNS 和系统代理。安装后仅检查服务状态，确认无新增隧道。验证不配对的客户端无法连接。
2. 先用默认直连配置启动。确认新 utun 同时持有 0.0.0.0/1、128.0.0.0/1、::/1 和 8000::/1，控制器可读，检查 IPv4、IPv6、DNS、局域网访问和进程归属。
3. 退出 GUI 后检查连接，重新打开确认接管。停止 TUN，对比原有路由、DNS 和系统代理。再用自建节点验证实际出口、UDP 和分流规则。
4. 在可恢复的环境测试内核崩溃、服务退出、用户注销、睡眠唤醒和卸载。出现异常时先停止隧道，核对系统状态，必要时使用配套卸载包。
