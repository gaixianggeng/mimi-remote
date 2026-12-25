# iOS / iPadOS 客户端运行时验证

适用于 `ios/MimiRemote/`、`experiments/tailcat/` 或影响 iOS 行为的跨栈改动。

## 1. 设备与入口红线

- 日常 `build` / `run` 只走统一入口 `bash ./scripts/ios-dev.sh`，先检查目标与租约：
  ```bash
  bash ./scripts/ios-dev.sh target
  bash ./scripts/ios-dev.sh leases
  bash ./scripts/ios-dev.sh build-evidence
  ```
- 注意默认策略：`ios-dev.sh build/run` 优先选择空闲 USB/局域网真机，全部真机忙时明确失败；不静默切换设备类型。
- 禁止直接调用 `deploy-ipad.sh`、禁止私建临时 Simulator、禁止向仓库或日志写入真实设备 UDID。
- 测试、快照与常规 UI 调试固定使用 `iPad Pro 13-inch (M5)`；本机存在多台同名 M5 时，通过 `ios-dev.sh test-destination` 与 `ios-dev.sh test-derived-data-path` 解析目标，设备忙时按需设置 `IOS_DEVICE_LEASE_WAIT_SECONDS` 等待而不切换机型。
- 兼容性验收通过 `IOS_TARGET_MODE=simulator` 与 `IOS_SIMULATOR_NAME`（`iPhone 17 Pro` / `iPhone 17e`）显式切换，完成后关闭临时机型。

## 2. 运行时观测方法

- **UI 与交互改动**：真正启动 App 并进入受影响界面，检查实际渲染、文字截断、暗色/亮色或横竖屏布局、空态与错误提示，不以编译通过代替渲染观测。
- **定向行为验证**：在 Simulator 或受控测试环境走完真实交互路径（导航、输入、提交、返回、前后台切回），必要时结合定向 XCTest selector 复核。
- **真机端到端走查**：改动涉及相机、通知、Keychain、Tailscale/弱网、性能、发布前验收或 Issue 明确要求真机时，必须使用真机（若本机已安装可选 Codex 技能 `ictrl-real-device-e2e`，可按其租约与清理规范走查）。无可达真机或条件不满足时必须标为 `BLOCKED`，不得用 Simulator 结果代签通过。

## 3. 对抗性边界探测清单

- **极端输入与长内容**：超长消息、多行代码块、空输入、连续快速点击提交或切换会话；
- **中断与恢复**：生成中途取消、网络断开后重连、App 退后台再切回前台的状态一致性；
- **降级与异常态**：服务端不可达、旧协议/未开启 capability、审批拒绝后的界面回落与可恢复性；
- **多语言与布局**：检查中英文案是否溢出、换行错位或出现未本地化 key。

## 4. 收尾

- 确认设备租约已释放；长时间不用或本轮结束前按 `docs/operations/agent-guides/ios.md` 关闭不再需要的 Simulator。
- 截图与控件树证据若包含敏感内容先脱敏，不提交进仓库。
