# SingScope

macOS 14+ 菜单栏工具，管理内置的 sing-box CLI 和原生 TUN。0.7.1 是本地开发版，真实隧道接管、DNS 和唤醒还需在可切换网络的 Mac 上验收。

![监控窗口，使用模拟数据](docs/preview.png)

## 使用

1. 打开 `dist/SingScope.app`。首次使用可导入 JSON，或新建一份直连配置再编辑。旧版用户的 `tun.json` 会迁移为 `config.json`，不必重复导入。
2. 点「安装系统服务…」，在系统安装器中授权。安装包需和应用放在同一文件夹。装好后返回应用，如有必要点「刷新状态」。
3. 确认可以切换系统网络后，点「启动 TUN」。从菜单栏或窗口直接停止。改完配置后点「重启 TUN」，新配置通过检查后才会断开现有隧道。若启动阶段失败，旧隧道不会自动重启。
4. 关窗保留菜单栏和隧道。退出界面后隧道仍运行。按住 Option 可选择「停止 TUN 并退出」。

⌘O 打开监控，⌘F 搜索，⌘, 编辑配置，⌘W 关窗，⌘Q 退出界面。出错时可复制界面的内核报错或查看最近的内核输出。

[配置与迁移](docs/CONFIG.md) · [安装与验收](docs/TUN.md) · [休眠和切网](docs/RECOVERY.md) · [AGY 原始评审](docs/AGY-REVIEW.md) · [改动与验证记录](docs/REVIEW-FOLLOWUP.md)

## 监控范围

打开窗口时每秒读取一次 `/connections`。按最外层 .app、域名、IP 或连接分组。展开连接后可右键复制域名、IP 或断开单条连接。列表只汇总当前活跃连接，可能漏掉很短的连接。总量来自内核计数器，重启内核后重新累计。进程或域名可能缺失，无法显示 HTTPS 请求路径。

暂停列表时总览仍会更新。关闭或最小化窗口时只订阅 `/traffic`，重新打开后重建图表和连接采样基线。统计只保留在内存中。

## 本地构建与测试

需要 Xcode、Go 和相邻 sing-box 源码仓库，可用 SINGBOX_SOURCE 指定目录。更换内核源码后重新执行 scripts/core.sh。应用包含内核与其许可证。以下命令不安装服务或启动 TUN。

```sh
scripts/core.sh
scripts/build.sh
export SINGBOX_BIN="$PWD/dist/SingScope.app/Contents/Helpers/sing-box"
SINGSCOPE_CHECK="$SINGBOX_BIN" swift test
python3 scripts/integration.py
python3 scripts/test-window.py
python3 scripts/test-vision.py
python3 scripts/audit-tunnel.py
# 需先准备 CONFIG.md 中的两个本地规则集
python3 scripts/test-split.py "$HOME/Library/Application Support/SingScope/rules"
```
