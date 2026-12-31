# 项目协作约定

可机检的约定已经进了门禁，失败信息会说明怎么改：`scripts/check-agent-rules.sh`、`scripts/check-source-size.sh`、`scripts/check-pr-metadata.sh`、`scripts/check-public-repo-safety.sh`。iOS 入口和默认目标见 `bash ./scripts/ios-dev.sh --help`。

## 按任务读取

| 场景 | 读取 |
| --- | --- |
| 报告或处理问题、操作 Issue、分支、PR、完成交付 | [问题归档与执行](docs/operations/agent-guides/issues.md) |
| 选择或执行验证、交付或 push 前 | [本地验证](CONTRIBUTING.md#本地验证)，先用 `bash ./scripts/verify-change.sh --plan` 查看计划，再按同一模式执行 quick 或 full |
| 改动运行时行为、UI、CLI 或协议后的端到端自验 | [运行时自验技能](.agents/skills/verify/SKILL.md)（`/verify`），按受影响栈真实构建运行并做边界探测 |
| 开发或修复 UI、功能时 | 自动执行[独立产品验收](.agents/skills/product-review/SKILL.md)，按需查阅[产品体验记录](docs/design/product-quality.md) |
| 开 PR 或更新已有 PR 前 | [Mac Studio 预验证](docs/operations/apple-ci.md)，有适用的 Apple 或根模块 Go 任务时默认先在 Studio 跑 |
| iOS 构建、运行、测试、UI 调试或设备管理 | [iOS 设备与构建](docs/operations/agent-guides/ios.md) |
| 消费者 OAuth、个人权益和自动化调用 | [消费者 OAuth 使用边界](docs/operations/agent-guides/consumer-oauth.md) |

## 独立产品验收

- 凡改动 UI 或产品功能（含无界面的 CLI、服务和跨端行为），主 Agent 在自验后、提交 PR 或交付前主动运行 `product-review`，无需用户提醒。纯文档、测试、工程维护等未改变产品体验或行为的改动跳过。
- 启动不继承开发上下文的验收 Agent（`fork_turns="none"`），只交代用户目标、受检版本、环境和授权边界。验收者从真实入口自行探索，UI 要看实际渲染和交互过程，只按真实运行结果判 `FAIL`，不派发二次验收。
- 仅主路径失效、崩溃、丢数据、门禁失败或明显界面错位阻断当前 PR；静态审代码推测出的低频竞态与非阻断边缘问题只记 PR 说明或后续 Issue，不往当前 PR 追加补丁。
- 同一 PR 的独立验收最多 2 轮（首验 + 1 轮针对修复点的定向复验，不再扩散挖新边界）。仅同步 `origin/main` 且无实质行为变化时直接复用已有验收结论，不重跑独立验收。交付时列明独立发现、修复与复验结果、待定取舍和未验范围；无法独立执行或缺少必要运行条件时标明阻塞，不得以自验代签。

## iPhone 和 iPad 真机验收

- 用户要求真机验收时，核对并锁定用户指定的 iPhone 或 iPad，默认复用日常 Mimi App、现有配对和真实会话。需要更新时，用 `IOS_TARGET_MODE=device IOS_DEVICE_ID="$device_id" bash ./scripts/ios-dev.sh run` 原位覆盖同一 Bundle ID 的开发包，无需逐次确认。默认不另建验收包或测试会话，不为同一 PR 反复改写启动入口连编自定义演示包，不卸载、不清数据、不重置配对。
- 用户协调同一时间只让一个会话操作设备。执行前核对目标、签名和租约，发现占用先等待，不抢锁。完成后释放本次租约。
- 联动验收对照同一条会话在真实桌面端和手机上的可见状态，核对运行、结束、电脑占用和双向已读未读，记录延迟与差异。优先用当前任务，避免改变无关会话。证据脱敏，明确区分真机实测、示例和未验证项。

## Apple 和 Go CI 默认先跑 Mac Studio

1. 仓库所有者从同仓库 `codex/` 分支向 `main` 提 PR 时，Mac 任务必须有可信 Studio 证明。完成本地验证、提交并审阅后，用 `bash scripts/ci-pr-scope.sh --base origin/main --head HEAD` 确认范围。`go=true` 或 `tailcat=true` 也要先跑 Studio。无 Apple 和 Go 任务时走常规 PR。外部代码不在 Studio 上执行。
2. 用可信主线的 `python3 -I -B scripts/ci-apple-submit.py` 提交，可用 `--dry-run` 预览。需要 Studio 时，先同步主线，用独立的临时分支预验证，证明齐全后再推正式主题分支。新开 PR 前再用 `--check-ready` 只读复核。主线或主题提交变化时重新验证，不靠关闭和重开 PR 刷新。
3. 在干净且与远端同步的可信 `main` 工作树，按[操作说明](docs/operations/apple-ci.md)运行 `python3 -I -B scripts/ci-apple-controller.py`。用 `git config --local --get mimi.studioHost` 读取本机已核实的 SSH 别名，传入刚推送的分支和完整 SHA，先 `--plan`，再 `--publish`。别名不写入仓库文件。
4. 确认适用的 `Studio Apple / <任务>` 和 `Studio Go / linux` 成功状态已发布。`ios_full=true` 时同时核对 `ios_ui` 和 `full`。Studio 离线、验证失败、证据不匹配或受保护的 CI 变更使 Mac 任务无法验证时，停止并排查。不要回退到托管 Mac、跳过必需检查或手填成功状态。
5. 核对 GitHub 分流结果和最新 `PR Gate`。必需检查通过且获授权后用普通双亲合并，核对 `Main CI` 摘要中的复用项、补跑项和独立的完整历史安全检查。

## 托管 Runner 排队熔断与分流

- 等待 GitHub CI 或发布时，在可信主线用 `python3 -I -B scripts/ci-queue.py "$RUN_ID" --head "$HEAD_SHA"` 只读跟踪。未分配机器满 5 分钟先报告并评估分流，保留在途任务。恢复等待和退出码见[排队处置](docs/operations/apple-ci.md#托管-runner-排队熔断与分流)。
- **首次确认托管 Runner 分配超时就停止原样重跑**，不用等其他任务结束。主动告知用户运行链接、受影响任务、实际等待时长、测试是否启动及下一步。优先评估拆分独立改动或先在 Studio 验证。必须托管时说明原因，保留已通过的结果。普通取消、测试失败和监听中断单独排查，不能绕过必需检查。
- [定时 Nightly](docs/nightly-release.md) 有成功发布基线时，仅 iOS 客户端构建输入的最终内容变化才发 TestFlight 新包。纯后端、CI 或非随包文档改动跳过。待分发的旧包按原回执恢复，上传结果不明先核实。

## 多会话并行与收尾合入

- 多任务并行时开发与合入解耦：并行开发会话各自绑定独立 Issue 与独立 Worktree，完成实现、定向自验和不超过 2 轮的独立验收后即冻结分支收工；不跨会话互相协调，不跑跨分支大组合回归，也不在未指定收尾职责时抢占 Mac Studio、实体真机或主线合入。
- 批量收尾采用单通道串行合入：同时有多个待合分支时，统一由 1 个收尾会话串行推进，一次只处理 1 个 PR（同步 `main` → 必要验证与 Studio → `PR Gate` 通过后立即双亲合并），其余分支冻结不碰；单任务会话获授权时直接按常规流程交付。
- 止损优先交付：PR 必需检查已通过且可合并时，不再为非阻断边缘优化追加提交推翻已有 Studio 或 `PR Gate` 结果；边缘修复留作后续独立 PR 或 Issue。

## 始终适用

- GitHub Issues 唯一账本是 `gaixianggeng/mimi-remote`，不创建或同步 Linear 问题。
- 用户报告可操作问题即授权查重归档，默认不改代码；明确要求处理后持续完成范围内实现与验证。
- 仓库公开。写 Issue、PR 和评论前脱敏 Token、账号、用户数据、本机路径、真实 IP、设备和会话标识、私有链接；每次 GitHub 写入后告知用户。
- 同一 Worktree 同时只允许一个执行者写入。
- 不删除源码、未提交改动、发布归档或模拟器数据，不删除锁文件抢占缓存。清理磁盘前确认没有相关构建进程或设备租约，只删 Git 忽略且可再生成的目录；共享缓存异常时只清理对应组件目录，不另建一份缓存绕过。
- 文件超出行数上限时按职责拆分，不靠压缩代码、合并无关语句、删必要测试或扩大例外绕过。
- 只报告最新受检版本实际成功的检查。quick 不等于完整回归，等待或超时不等于通过。
