# 配置

日常只编辑 `~/Library/Application Support/SingScope/config.json`。菜单里的「配置文件 → 编辑 config.json」用系统默认编辑器打开它。没有文件时，只有主动新建或编辑才会创建直连模板。检查和启动不会悄悄补一份空配置。

- 用户维护 sing-box 的 outbounds、dns、route、rule_set、log 等设置。参考 [VLESS Vision](../examples/vless-vision.json) 和下方分流示例。
- 应用在内存中替换 TUN 入站，保留其他入站，必要时补充本机 mixed 入站。应用接管 experimental.clash_api 下的 external_controller、secret。原文保持不变。没有指定时补上 route.find_process，以及 TUN 模式中未指定 default_interface 时的 auto_detect_interface。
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

仅 TUN 模式且配置含非空 dns.servers 时，后台助手会将当前物理网络服务的 DNS 临时设为 172.29.255.2。普通代理和未配置 DNS 的 TUN 保持系统 DNS。应用会将 local 上游在运行副本中改成指向物理解析器的 UDP 上游，避免指回本机隧道。优先读取网络服务 DNS 和 DHCP 信息，找不到可用地址时沿用 223.5.5.5 兜底。未配置 hijack-dns 动作时会补充 TCP 和 UDP 53 端口规则。应用自带的加密 DNS 仍可能绕过这组规则。

验证时用 scutil --dns 检查实际解析器，再检查默认系统解析请求及内核日志。停止后复核原网络服务 DNS。切网、恢复失败和其他程序修改系统设置时的处理见 [恢复策略](RECOVERY.md)。
