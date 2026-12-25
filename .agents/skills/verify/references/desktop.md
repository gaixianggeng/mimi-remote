# macOS / Windows 桌面宿主运行时验证

适用于 `macos/MimiRemoteMac/` 与 `windows/` 的改动。

## macOS 菜单栏 App（`macos/MimiRemoteMac/`）

1. **真实 Scheme 构建与签名防回归**：
   ```bash
   bash ./scripts/test-macos-app.sh
   ```
   该入口会先跑 `scripts/test-macos-installer-signing.sh`，再用无签名配置通过真实 Scheme 编译内嵌二进制并运行单测。
2. **运行时观测与隔离**：
   - 涉及菜单栏交互、服务启停、配对面板或设置持久化改动时，在临时隔离环境下观测构建产物行为（显式覆写 `HOME`、`XDG_CONFIG_HOME` 与 `AGENTD_CONFIG`，并使用随机空闲端口），绝不覆盖用户已安装的日常 App、不触碰生产配置或轮换 Token。
   - 不执行 `tccutil reset`；权限弹窗与登录项审批须由用户确认，缺失时标为 `BLOCKED`。
3. **边界探测**：重复点击启停服务、后端异常退出时的状态刷新、端口占用或配置损坏时的错误提示与恢复。

## Windows 无窗口宿主（`windows/`）

1. **在 Windows 宿主（PowerShell 7）执行完整验证**：
   ```powershell
   ./scripts/test-windows-app.ps1
   ```
   验证锁定依赖恢复、格式、单测、Native AOT 发布以及隔离进程树（含临时目录 fake `agentd` 与交互桌面阳性对照窗口检查，不启停用户已安装服务）。
2. **非 Windows 宿主处理**：
   - 当前工作环境为 macOS / Linux、无法运行 Windows 交互桌面与 Native AOT 时，必须将运行时验证标为 `BLOCKED`，写明待 Windows 本机或 Windows CI 补验，严禁标为 `PASS`。
3. **边界探测（在 Windows 上）**：异常/缺失配置启动、进程树强退清理、重复启动单实例保护。
