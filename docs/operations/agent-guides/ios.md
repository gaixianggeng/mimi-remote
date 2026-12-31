# iOS 设备与构建

入口、默认目标、可选覆盖和构建证据都以 `bash ./scripts/ios-dev.sh --help` 为准；直接调用 `deploy-ipad.sh` 会被脚本拒绝，`.xcodebuildmcp/config.yaml` 由 `scripts/check-agent-rules.sh` 检查。

禁止将本机 Simulator 或真机的 UDID 提交进仓库。

### XcodeBuildMCP

- 第一次日常构建或运行前先跑 `bash ./scripts/ios-dev.sh target`、`leases` 并读取 session defaults，然后仍调用统一脚本的 `build` / `run`，不要根据 MCP 里已有的 `simulatorId` 直接走 Simulator workflow。
- Simulator workflow 只用于 `build-for-testing`、`test`、视觉快照、UI 调试和明确的兼容性验收。使用前用 `ios-dev.sh test-destination` 与 `test-derived-data-path` 解析固定 M5 目标，在 session defaults 里同时设置 `simulatorId` 和对应 `derivedDataPath`。
- 会话没有 device workflow 时，选中真机后直接用统一脚本，不改用 Simulator workflow；session 里残留的旧 `simulatorId` 不算日常目标决策。

### 设备用途

- `iPhone 17 Pro` 只用于明确的 iPhone 布局验收，`iPhone 17e` 只用于小屏兼容验收。切换时显式设置 `IOS_SIMULATOR_NAME`，完成后恢复默认 iPad。
- 相机、通知、Keychain、Tailscale/弱网、性能和发布前验证必须用真机；自动回退到 Simulator 时不得把这些专项标为完成。Simulator 通过不代表真机专项完成，真机结果也不替代日常 Simulator 回归。

### 运行约束

- 同一设备的 Xcode、Codex、XcodeBuildMCP 构建与测试必须串行；不同设备各自持有租约并使用独立 DerivedData 时才可并行。
- 日常只保留一台已启动的 Simulator。纯 `build` / `build-for-testing` 不需要开机；连续开发、调试 UI 或跑测试期间保持默认 iPad 开启，长时间不用、当天结束或准备合盖过夜前关闭。
- 切换到兼容性设备前先关闭当前 Simulator，iPhone 验收结束后关闭 iPhone。优先复用现有设备，不为每次任务创建临时 Simulator。
- 固定快照设备忙时先看 `ios-dev.sh leases`，需要等待就设 `IOS_DEVICE_LEASE_WAIT_SECONDS`，不切换机型绕过。
- 遇到高 CPU、安装卡住、睡眠恢复后状态异常或 CoreSimulator 阻塞时，先停止构建，关闭并重启现有 Simulator；不擦除主力设备，也不靠新建设备绕过。
