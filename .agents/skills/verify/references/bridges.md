# Rust / TypeScript Bridges 运行时验证

适用于 `bridges/claude/`、`bridges/claude-sdk/`、`bridges/agy-acp/`、`bridges/appserver-kit/` 的改动。

## 1. 先过适配器门禁

- `bridges/claude-sdk`：`bash ./scripts/check-claude-sdk-adapter.sh`
- `bridges/agy-acp`：`bash ./scripts/check-agy-acp-adapter.sh`
- `bridges/claude`（Rust，工作区在仓库根目录）：`cargo test --workspace`

## 2. 构建真实产物并沿真实通道驱动

不要只停留在单元测试，按改动目录构建并真实运行可执行入口：

- **Rust bridge (`bridges/claude`)**：
  在仓库根目录构建真实二进制（包名与二进制名均为 `alleycat-claude-bridge`，另有测试桩 `fake-claude`）：
  ```bash
  cargo build -p alleycat-claude-bridge
  ```
  在临时目录通过真实 stdio JSON-RPC / 子进程管道拉起产物（可配合 `fake-claude` 隔离底层 CLI），发送初始化与会话请求，观察流式响应、stderr 日志与退出码。
- **Claude SDK / AGY ACP 适配器 (`bridges/claude-sdk`、`bridges/agy-acp`)**：
  在对应包目录运行 `bun run build` 编译真实可执行产物（确认打包产物本身能启动，而非仅 `bun test` 通过），再通过隔离的假 CLI 或受控子进程跑通握手、消息流与退出。
- **高风险警示（`bun run acceptance`）**：`bridges/claude-sdk` 的 `bun run acceptance` 默认读取用户真实 `agentd` 配置、在真实 `scan_roots` 创建沙盒并连接正在运行的网关与 `~/.claude`。隔离自验默认**不要运行**它；仅在明确执行真实网关验收或已显式设置隔离 `AGENTD_CONFIG` / `HOME` 时使用。

## 3. 对抗性边界探测清单

- **畸形与超大消息**：半截 JSON、非法 UTF-8/未知方法名、超大单帧输出；
- **中途取消与子进程异常**：turn 进行中发取消/中断信号、底层 CLI 进程非零退出或提前关闭 stdio，确认 bridge 及时向上游报错且不残留孤儿进程；
- **重复请求与状态边界**：同一会话连续发起请求、重复取消或重复关闭；
- **安全边界**：绝不通过设置 `CLAUDE_BRIDGE_BYPASS_PERMISSIONS` 或关闭审批机制绕过运行时报错。

## 4. 清理

- 确认所有测试启动的 bridge 及底层子进程已退出，清理临时目录；日志脱敏，不暴露任何模型 API Key 或 OAuth 凭据。
