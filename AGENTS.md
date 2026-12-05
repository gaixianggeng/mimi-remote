# 项目协作约定

可机检的约定已经进了门禁，失败信息会说明怎么改：`scripts/check-agent-rules.sh`、`scripts/check-source-size.sh`、`scripts/check-pr-metadata.sh`、`scripts/check-public-repo-safety.sh`。iOS 入口和默认目标见 `bash ./scripts/ios-dev.sh --help`。

## 按任务读取

| 场景 | 读取 |
| --- | --- |
| 报告或处理问题、操作 Issue、分支、PR、完成交付 | [问题归档与执行](docs/operations/agent-guides/issues.md) |
| 编译、运行测试、调整构建脚本或清理开发缓存 | [开发缓存](docs/operations/agent-guides/development-cache.md) |
| 选择或执行验证、等待 CI、交付或 push | [分层验证](docs/operations/agent-guides/verification.md) |
| iOS 构建、运行、测试、UI 调试或设备管理 | [iOS 设备与构建](docs/operations/agent-guides/ios.md) |
| 消费者 OAuth、个人权益和自动化调用 | [消费者 OAuth 使用边界](docs/operations/agent-guides/consumer-oauth.md) |

## 始终适用

- GitHub Issues 唯一账本是 `gaixianggeng/mimi-remote`，不创建或同步 Linear 问题。
- 用户报告可操作问题即授权查重归档，默认不改代码；明确要求处理后持续完成范围内实现与验证。
- 仓库公开。写 Issue、PR 和评论前脱敏 Token、账号、用户数据、本机路径、真实 IP、设备和会话标识、私有链接；每次 GitHub 写入后告知用户。
- 同一 Worktree 同时只允许一个执行者写入；最多 5 张独立 Issue 为 In Progress，再多由用户决定。
- 不删除源码、未提交改动、发布归档或模拟器数据，不删除锁文件抢占缓存。
- 文件超出行数上限时按职责拆分，不靠压缩代码、删测试或扩大例外绕过。
- 只报告最新受检版本实际成功的检查。quick 不等于完整回归，等待或超时不等于通过。
