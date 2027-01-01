# 主配置

打开「配置与启动 → 主配置」，点击「编辑」用默认应用打开 `~/Library/Application Support/SingScope/tun.json`。也可以直接在编辑器里改这份文件。点「检查」验证本机试用和原生 TUN 两份运行配置。当前连接继续使用启动时的快照，手动停止再启动才应用新配置。

## 从现有文件开始

点「导入配置…」选择本地标准 JSON。导入前检查字段和内核兼容性，预览显示默认出站类型、出站数量、路由规则数、DNS 数量和应用接管的字段。只导入可信来源，预览不验证服务器身份或连通性。

- 「保存配置」写入已校验的内容，原文件不动。之后修改原文件不会同步。取消、检查失败或预览期间主配置发生变化，均不覆盖主配置。
- 应用接管 `inbounds`、`experimental.clash_api` 和 `route.auto_detect_interface`，导入时逐项提示并移除。直接编辑主配置时请省略这些字段。其他未支持的配置会报错。
- 替换时保留一版 `tun.previous.json`，可从「… → 恢复上一版」预览并恢复。手动编辑没有自动备份。主配置和备份可能含明文凭据，应用写入时目录权限为 0700，文件权限为 0600。
- 高级独立内核单独读取 `config.json`。需要自行管理本机入站时才使用它，该文件不会交给特权服务。

## 写自己的策略

参照 [VLESS Vision 模板](../examples/vless-vision.json)。示例中的地址、UUID、端口和 TLS 域名需换成自己的值。仅接受标准 JSON，最大 128 KB。无需添加订阅或配置入口端口。

| 字段 | 用法 |
| --- | --- |
| outbounds | 必填，1–32 个，tag 唯一。只有一个出站时可以省略整个 route。 |
| route.final | 多个出站时必填。direct 也算一个出站。 |
| route.rules | 按书写顺序匹配，最多 512 条。支持域名、域名后缀、关键词、IP 网段、私有地址、进程、网络、协议和端口。route 指向出站，reject 拒绝。未写 sniff 时在首部添加协议嗅探，不生成业务分流规则。 |
| route.find_process | 默认 true，关闭后会影响应用识别。 |
| dns | 默认 local。可用 local、udp、tcp、tls、https，最多 16 个。远程 server 填 IP，证书名写 tls.server_name。支持 dns.final 和按域名、查询类型或进程分流的 dns.rules。 |
| route.default_domain_resolver | 用于解析节点等域名。省略时使用 dns.final 或第一个解析器。请选不带 detour 的 DNS，避免先连接节点才能解析节点本身。 |
| log | 可配置 level、disabled 和 timestamp。应用接管日志去向。 |
| recovery_url | 可选，见[自动恢复](RECOVERY.md)。只在 TUN 启用，默认不发外网探测。 |

本机试用使用 127.0.0.1:17890，原生 TUN 使用双栈 utun。DNS 配置控制内核解析，不修改 macOS DNS 设置。若需处理经过内核的普通 DNS 请求，可在路由规则中显式加入 `{"protocol":"dns","action":"hijack-dns"}` 或限定端口 53。该规则不保证所有系统查询都经过隧道。

主配置按 [TunnelProfile.swift](../Sources/TunnelKit/TunnelProfile.swift) 的字段白名单生成运行配置。外部规则集、任意文件路径、插件和完整的 sing-box 扩展暂不支持。不会自动下载规则或推断地域分流。
