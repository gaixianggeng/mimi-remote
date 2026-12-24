# 项目协作约定

可机检的约定已经进了门禁，失败信息会说明怎么改：`scripts/check-agent-rules.sh`、`scripts/check-source-size.sh`、`scripts/check-pr-metadata.sh`、`scripts/check-public-repo-safety.sh`。iOS 入口和默认目标见 `bash ./scripts/ios-dev.sh --help`。

## 按任务读取

| 场景 | 读取 |
| --- | --- |
| 报告或处理问题、操作 Issue、分支、PR、完成交付 | [问题归档与执行](docs/operations/agent-guides/issues.md) |
| 选择或执行验证、交付或 push 前 | [本地验证](CONTRIBUTING.md#本地验证)，先用 `bash ./scripts/verify-change.sh --plan` 查看计划，再按同一模式执行 quick 或 full |
| 开 PR 或更新已有 PR 前 | [Mac Studio 预验证](docs/operations/apple-ci.md)，有适用的 Apple 或根模块 Go 任务时默认先在 Studio 跑 |
| iOS 构建、运行、测试、UI 调试或设备管理 | [iOS 设备与构建](docs/operations/agent-guides/ios.md) |
| 消费者 OAuth、个人权益和自动化调用 | [消费者 OAuth 使用边界](docs/operations/agent-guides/consumer-oauth.md) |

## iPhone 和 iPad 真机验收

- 用户要求真机验收时，核对并锁定用户指定的 iPhone 或 iPad，默认复用日常 Mimi App、现有配对和真实会话。需要更新时，用 `IOS_TARGET_MODE=device IOS_DEVICE_ID="$device_id" bash ./scripts/ios-dev.sh run` 原位覆盖同一 Bundle ID 的开发包，无需逐次确认。默认不另建验收包或测试会话，不卸载、不清数据、不重置配对。
- 用户协调同一时间只让一个会话操作设备。执行前核对目标、签名和租约，发现占用先等待，不抢锁。完成后释放本次租约。
- 联动验收对照同一条会话在真实桌面端和手机上的可见状态，核对运行、结束、电脑占用和双向已读未读，记录延迟与差异。优先用当前任务，避免改变无关会话。证据脱敏，明确区分真机实测、示例和未验证项。

## Apple 和 Go CI 默认先跑 Mac Studio

1. 仅当 PR 由仓库所有者创建、改动已经审阅、来源为同仓库 `codex/` 分支且目标为 `main` 时，默认先跑 Studio。完成本地验证并提交后，用 `bash scripts/ci-pr-scope.sh --base origin/main --head HEAD` 确认范围。`go=true` 或 `tailcat=true` 也要先跑 Studio。无 Apple 和 Go 任务时走常规 PR。外部代码、启动脚本变更、`apple-route.yml` 信任入口、共享 Action、未知 `.github/` 路径以及不适用的任务走 GitHub 托管；已知 workflow 仅在 Studio 实际替代的 job 定义未变化时可复用 Studio 证明，改动这些 job 的步骤、环境或矩阵时对应 lane 仍走托管。
2. 推荐用 `python3 -I -B scripts/ci-apple-submit.py` 自动快进干净的本地 `main`，需要 Studio 时先将缺少的主线提交合入主题分支，再按新 SHA 预验证并推送。可用 `--dry-run` 预览。手动执行时先同步主线，新 PR 先推主题分支暂不开 PR，更新已有 PR 先推到独立的 `codex/` 预验证分支，避免提前触发原 PR 的托管任务。
3. 在干净且与远端同步的可信 `main` 工作树，按[操作说明](docs/operations/apple-ci.md)运行 `python3 -I -B scripts/ci-apple-controller.py`。用 `git config --local --get mimi.studioHost` 读取本机已核实的 SSH 别名，传入刚推送的分支和完整 SHA，先 `--plan`，再 `--publish`。别名不写入仓库文件。
4. 确认适用的 `Studio Apple / <任务>` 和 `Studio Go / linux` 成功状态已发布，再开 PR 或把原 PR 分支快进到同一提交。`ios_full=true` 时 `ios_ui` 只覆盖预检和 UI，必须同时核对 `PR Gate` 中的全量结果。基线或提交变化须重新核验。Studio 不可用或证据不匹配时回退托管，测试失败先排查，不能手填成功状态。
5. 核对 GitHub 分流结果和最新 `PR Gate`。必需检查通过且获授权后用普通双亲合并，核对 `Main CI` 摘要中的复用项、补跑项和独立的完整历史安全检查。

## 托管 Runner 排队熔断与分流

- 等待 GitHub CI 或发布时，在可信主线用 `python3 -I -B scripts/ci-queue.py "$RUN_ID" --head "$HEAD_SHA"` 只读跟踪。未分配机器满 5 分钟先报告并评估分流，保留在途任务。恢复等待和退出码见[排队处置](docs/operations/apple-ci.md#托管-runner-排队熔断与分流)。
- **首次确认托管 Runner 分配超时就停止原样重跑**，不用等其他任务结束。主动告知用户运行链接、受影响任务、实际等待时长、测试是否启动及下一步。优先评估拆分独立改动或先在 Studio 验证。必须托管时说明原因，保留已通过的结果。普通取消、测试失败和监听中断单独排查，不能绕过必需检查。
- [定时 Nightly](docs/nightly-release.md) 有成功发布基线时，仅 iOS 客户端构建输入的最终内容变化才发 TestFlight 新包。纯后端、CI 或非随包文档改动跳过。待分发的旧包按原回执恢复，上传结果不明先核实。

## 始终适用

- GitHub Issues 唯一账本是 `gaixianggeng/mimi-remote`，不创建或同步 Linear 问题。
- 用户报告可操作问题即授权查重归档，默认不改代码；明确要求处理后持续完成范围内实现与验证。
- 仓库公开。写 Issue、PR 和评论前脱敏 Token、账号、用户数据、本机路径、真实 IP、设备和会话标识、私有链接；每次 GitHub 写入后告知用户。
- 同一 Worktree 同时只允许一个执行者写入。
- 不删除源码、未提交改动、发布归档或模拟器数据，不删除锁文件抢占缓存。清理磁盘前确认没有相关构建进程或设备租约，只删 Git 忽略且可再生成的目录；共享缓存异常时只清理对应组件目录，不另建一份缓存绕过。
- 文件超出行数上限时按职责拆分，不靠压缩代码、合并无关语句、删必要测试或扩大例外绕过。
- 只报告最新受检版本实际成功的检查。quick 不等于完整回归，等待或超时不等于通过。
