# 主配置

在「配置与启动 → 主配置」中点击「编辑」，或直接编辑 `~/Library/Application Support/SingScope/tun.json`。本机试用和 TUN 使用同一份标准 JSON，文件上限 8 MB。点「检查」调用内置的 `sing-box check`。已启动的内核继续使用本次启动时的配置，修改主配置后需停止再启动。

## 应用负责的字段

- 本机试用生成本地 mixed 入站 127.0.0.1:17890，TUN 使用双栈 utun。应用管理 `inbounds`、`experimental.clash_api.external_controller` 和 `experimental.clash_api.secret`。
- 在未显式设置时启用 `route.find_process`。TUN 未指定自动出口识别或默认接口时补充 `route.auto_detect_interface`。嗅探由用户在路由中显式设置。
- 可选的 [recovery_url](RECOVERY.md) 仅由应用使用。启用时 TUN 增加一个直连探测出站。
- 出站、DNS、规则集和其他策略交由当前 sing-box 内核解析。相对路径均从 tun.json 所在目录开始。TUN 内核以 root 运行，只使用自己信任的配置及引用文件。

「导入配置」只复制所选 JSON，预览中会列出被接管的字段。不会复制引用文件，原文件后续更改不会同步。替换时保留一版 tun.previous.json，可从「… → 恢复上一版」恢复。手动编辑不产生备份。高级独立内核使用另一份 config.json。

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
