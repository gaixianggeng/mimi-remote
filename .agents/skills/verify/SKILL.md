---
name: verify
description: "通过真实构建、运行与对抗性边界探测，端到端验证 Mimi Remote 的代码改动。修改后端、CLI、iOS/macOS/Windows 客户端、Bridge、协议或脚本行为后，在宣称完成或提交 PR 前使用；纯文档或纯测试改动跳过。"
user-invocable: true
---

# 运行时端到端自验（`/verify`）

**核心原则：验证即运行时观测（Verification is runtime observation）。**
编译通过、静态检查和单测变绿只是基线，不能证明真实入口能跑通；不得用临时 `import-and-call` 脚本冒充端到端验证，不得复用旧轮次输出宣称本轮通过。

## 适用判断

先运行 `bash ./scripts/verify-change.sh --plan` 查看合并后的去重变更路径（覆盖 `origin/main...HEAD`、暂存区、工作区与未跟踪文件）：

- 仅修改文档、注释、Agent 规则或纯测试文件，未改动产品运行时或脚本行为时，直接输出 `Verdict: SKIP` 并说明原因。
- 涉及任意产品源码、CLI、协议契约、Bridge、客户端或 `scripts/*` 可执行脚本改动时，执行以下流程（纯脚本改动除门禁外，还应按真实参数/边界执行一次自验）。

## 步骤

### 1. 确认门禁基线

按 `CONTRIBUTING.md` 使用与 `--plan` 相同的模式执行本地验证（quick 或 full 二选一，不要先 quick 再 full）。记录最新一轮结果；前置静态检查或单测失败时先报告 `FAIL` 或修复，不跳过基线直接宣称运行时通过。

### 2. 按改动栈读取参考手册并做对抗性运行探测

只按需读取受影响栈的手册，构建真实产物并经真实入口驱动到改动代码处：

- Go 后端、`agentd` CLI 或协议契约（`cmd/`、`internal/`、`contracts/`）：见 [go-agentd.md](./references/go-agentd.md)
- iOS / iPadOS 客户端（`ios/MimiRemote/`、`experiments/tailcat/`）：见 [ios.md](./references/ios.md)
- Rust / TypeScript Bridges（`bridges/`）：见 [bridges.md](./references/bridges.md)
- macOS / Windows 宿主（`macos/`、`windows/`）：见 [desktop.md](./references/desktop.md)

除了验证正常主路径，至少主动构造 **2 类针对本次改动的边界/破坏性场景** 试图“弄坏它”：

- 异常、空值或超大输入；
- 操作中途取消、中断或断连重连；
- 同一操作连续重复触发（幂等与并发竞争）；
- 关闭开关、capability 降级或旧版本/缺失依赖场景。

### 3. 结构化汇报与安全红线

- **隔离与设备红线**：不修改或启停用户日常安装的 `agentd` / Mac App，不使用 `agentd setup --force`，不绕过 `scripts/ios-dev.sh` 设备租约，不新建临时 Simulator，不通过关闭审批或 `CLAUDE_BRIDGE_BYPASS_PERMISSIONS` 绕过问题。
- **环境缺失如实标 `BLOCKED`**：缺少目标平台、真机专项条件或运行时凭据时标为 `BLOCKED` 并注明未验范围，不得用 Simulator 或静态分析冒充通过。
- **输出脱敏**：命令输出、日志与截图中的 Token、Cookie、账号、本机路径、设备 UDID、真实 IP 和私有链接必须先脱敏。

最终按以下结构给出结论：

```markdown
- **Verdict**: PASS | FAIL | BLOCKED | SKIP
- **Claim**: 本次改动声称实现或修复的行为
- **Method**: 实际构建的产物、真实调用入口与隔离环境
- **Steps & Edge Cases**: 执行的主路径与破坏性边界用例
- **Evidence & Findings**: 本轮新鲜观测结果（退出码/关键输出/UI 状态）、发现的问题或残留风险
```
