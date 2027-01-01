# 配置

日常只编辑 `~/Library/Application Support/SingScope/config.json`。菜单里的「编辑配置」用系统默认编辑器打开它。没有文件时，只有主动新建或编辑才会创建直连模板。检查和启动不会悄悄补一份空配置。

- 用户维护 sing-box 的 outbounds、dns、route、rule_set、log 等设置。参考 [VLESS Vision](../examples/vless-vision.json) 和下方分流示例。
- 应用在内存里替换整个 inbounds 和 experimental.clash_api 下的 external_controller、secret。原文保持不变。没有指定时补上 route.find_process，以及未指定 default_interface 时的 auto_detect_interface。
- 导入 JSON 或 JSONC 会复制原文，包括注释和字段顺序。运行前用 Foundation 读取 JSON 对象并生成运行副本，再由内置的 sing-box check 检查。仅支持本地普通文件，最大 8 MB。相对路径从主配置目录解析，导入不会复制旁边的规则集。先把依赖文件放好。
- 导入需通过检查并确认。覆盖前备份到 `config.previous.json`，可用「恢复上一版」交换。编辑器直接保存不创建历史版本。运行中的连接继续用旧配置，重启后才读新文件。
- 0.6 升级时，先把同目录旧的 `config.json` 改名为 `config.legacy.json`，再将 `tun.json` 改名为 `config.json`。若备份重名，停止迁移并提示。旧 `tun.previous.json` 在目标不存在时迁为 `config.previous.json`。没有 `tun.json` 时保留现有 `config.json`。所有备份都不参与启动或合并。若手写过旧版扩展字段 `recovery_url`，需删掉这个字段。
- 文件和备份可能含明文凭据。只导入可信配置，运行中的内核有系统权限。日志也可能包含域名和节点信息。

## 国内外分流示例

[示例 JSON](../examples/cn-split.json) 中的地址、UUID、端口和 TLS 域名需要替换。将 [SagerNet 国内域名集](https://github.com/SagerNet/sing-geosite/tree/rule-set) 和 [国内 IP 集](https://github.com/SagerNet/sing-geoip/tree/rule-set) 的二进制文件放在主配置目录下的 rules 子目录。示例使用本地快照，无需启动时联网下载，更新时可自行更换文件。下列命令仅用于在空目录中复现测试数据。

```sh
mkdir -p rules
curl -fL https://raw.githubusercontent.com/SagerNet/sing-geosite/7eae2783c9cbb5e1e8fbf69e65f13f8935583ec9/geosite-cn.srs -o rules/geosite-cn.srs
curl -fL https://raw.githubusercontent.com/SagerNet/sing-geoip/c948ee42f8a031c96bda72b172dc97a9906083d5/geoip-cn.srs -o rules/geoip-cn.srs
```

1. 首先嗅探协议，交给内核处理经过入站的 TCP / UDP 53 端口 DNS 请求。局域网名称和自定义直连域名使用系统 DNS，私有地址直连。
2. 国内域名通过阿里 DoH 解析并直连。其余域名用经 edge 出站的 Cloudflare DoH 查询，使用解析结果匹配国内 IP。已有目标 IP 的连接直接匹配 IP 集。国内 IPv4 和 IPv6 直连。
3. 未命中直连的 QUIC 请求拒绝，其余流量走 edge。出口选择取决于规则集覆盖范围和实际解析结果。应用自己的加密 DNS 和未进入内核的查询不受该 DNS 规则约束。

用 `python3 scripts/test-split.py "$HOME/Library/Application Support/SingScope/rules"` 在仓库中验证示例。脚本使用真实内核、上述规则集、回环模拟出口和固定 DNS 答案，不访问真实节点。

## 系统 DNS 的边界

应用不写 macOS 的 DNS 设置。TUN 的两条 IPv4 半网路由和两条 IPv6 半网路由不会覆盖更具体的局域网路由。若 DHCP 提供的 DNS 是局域网网关，发给网关的请求可能直接走 Wi-Fi。此时 `hijack-dns` 看不到该查询。内核仍能对进入隧道的连接嗅探域名、按 IP 分流，不能据此断言系统解析已按上述规则执行。

验证时先用 `scutil --dns` 查看实际解析器，再用 `route -n get <DNS地址>` 检查路径。可对一个确认路由经过本应用 utun 的公网解析器执行指定服务器的普通 53 端口查询，配合内核日志检查 DNS 分流。该测试只验证经过隧道的请求。另用默认系统解析器测试，分别记录结果。不要把两种结果混用。
