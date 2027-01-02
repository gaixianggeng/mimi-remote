# Codex app-server 协议支持边界

## 目标

`agentd` 不是 Codex app-server 的无条件透传代理。它只开放移动端当前需要、且能在项目 allowlist 内安全约束的协议能力；Codex 新增方法时默认不自动获得远程权限。

当前协议基线固定为 Codex CLI `0.162.0`：

- Client Request：170 个
- Server Request：11 个
- Server Notification：84 个

方法快照位于 `internal/httpapi/testdata/codex-protocol/`，CI 会在 Codex 版本或方法集合漂移时失败。

已验证的 Codex `0.155.1` 共享服务可通过进程信号进入优雅退出。当前 `0.162.0` 协议仍没有 JSON-RPC 交接接口；不能把旧版本的信号实测直接作为新版退出行为已验证的证据。旧版退出等待模型回合，不保证独立 `command/exec` 完成。`thread/unsubscribe` 仍只取消当前连接订阅，不能释放 Desktop 的其他连接。共享启动与修复边界见 [共享 App Server](shared-ssh-app-server.md)。

### 会话释放边界

`0.155.1` 至 `0.162.0` 没有新增单会话 `thread/unload`、`thread/release` 或 `thread/detach` 请求。以下接口的含义不能混用：

| 接口 | 可以确认的结果 | 不能据此确认 |
| --- | --- | --- |
| `thread/unsubscribe` | 当前连接的订阅状态：`notLoaded`、`notSubscribed` 或 `unsubscribed` | 所有连接均已退出、Thread 已立即卸载、其他客户端的 writer 已释放 |
| `thread/closed` | 服务端发出的关闭通知；Mimi 清除本连接的恢复绑定 | 可以主动调用的释放请求、其他服务进程的持有状态 |
| `thread/read`、分页历史 | 不订阅会话即可读取已保存内容 | 获得会话写入权 |
| `thread/archive`、`thread/delete` | 归档或删除历史 | 无数据副作用的释放操作 |
| `thread/backgroundTerminals/terminate` | 终止指定后台终端进程 | 释放 Thread 或 writer |

最后一个上游订阅退出后仍可能有空闲宽限期。启用审批 broker 时，页面收到的 `unsubscribed` 还可能只代表页面退出：agentd 会为运行、排队和待审批任务保留上游订阅，空闲后才退订。不要用退订 ACK 显示“会话已完全释放”，也不要用删除锁文件或整服重启实现自动交接。

2026-10-10 对 `0.162.0` 的隔离实测使用独立配置目录、Unix Socket 和本机假模型。两个连接订阅同一测试会话，首个连接退订后另一个仍能读取历史；最后连接退订后 0 至 3020 ms 的 11 次检查均为 loaded，第二个独立 App Server 恢复该会话仍返回 `-32600 active writer`。原 App Server 可再次恢复，并读回测试输入与回复。这证明退订不会立即全局释放；本次没有等待并验证 30 分钟最终卸载。测试进程已全部退出，未连接用户共享服务。2026-11-03 对 `0.166.0` 的复测见[共享 App Server 的占用标记](shared-ssh-app-server.md#占用标记)：无人订阅的空闲会话约 60 秒释放。

### 新版字段兼容

- 模型目录保留 `serviceTiers`、`defaultServiceTier` 和 `supportsPersonality`。速度选择发送目录返回的 ID；目录明确为空时不推测速度权限，旧目录缺字段时保留旧 Fast 兼容。
- `personality` 用户入口已移除。模型明确不支持时清除旧值；未知模型和旧目录保留持久数据兼容。
- `thread/resume` 与 `thread/settings/updated` 的有效 `collaborationMode` 同步到当前会话。缺失、未知模式或不匹配的工作区不覆盖已有状态；被动同步不写共享设置。
- `partial_answer` 作为普通正文展示，后续工具和正文继续处理；只有回合终态结束运行状态。
- 异步提问 `request_user_input_async` 以 `agentMessage`（`delivery: "async"`、`questions`）到达，按普通正文展示。协议没有答复 Item；Desktop 把答复包成 `<send_user_message_question_reply>` 的 `userMessage` 引导当前回合。实时事件与历史读取都只在纯文本输入、完整包装可解析且至少一项关联到异步提问时映射为答复类型，保留原 Item 身份与序号，只展示答案，跳过的问题显示为“已跳过”；残缺、混入其他正文或无法关联时仍按普通用户消息处理。
- 上游图片输入新增 `fileId`，但当前 Gateway 无法按项目路径验证其附件归属，因此明确拒绝该引用。继续使用已授权的 `image.url` 或 `localImage.path`，不无条件透传附件 ID。

本文件只描述 Codex app-server 上游协议。Mimi iOS 与 `agentd` 自身 REST /
WebSocket 的修订窗口、共享 fixtures 和更新命令见
[Mimi iOS / agentd 版本化契约](mimi-protocol-contracts.md)。

## 当前开放能力

Go Gateway 当前开放 32 个 client frame method，其中 `initialized` 是 notification，其余是 request。

| 能力 | 方法 |
| --- | --- |
| 初始化 | `initialize`、`initialized` |
| 会话列表、搜索与生命周期 | `thread/list`、`thread/search`、`thread/start`、`thread/resume`、`thread/fork`、`thread/archive`、`thread/unarchive` |
| 分页历史 | `thread/read`、`thread/turns/list`、`thread/items/list` |
| 官方队列 | `thread/queue/add`、`thread/queue/list`、`thread/queue/start`（仅限指定消息） |
| 会话管理 | `thread/name/set`、`thread/compact/start`、`thread/unsubscribe`、`thread/settings/update` |
| 目标任务 | `thread/goal/get`、`thread/goal/set`、`thread/goal/clear` |
| Review | `review/start` |
| Turn | `turn/start`、`turn/steer`、`turn/interrupt` |
| 只读发现能力 | `model/list`、`permissionProfile/list`、`skills/list`、`plugin/installed`、`account/rateLimits/read`、`account/usage/read` |

所有带 `threadId` 的管理操作都要求该 thread 已由当前 Gateway 连接通过 allowlist cwd 授权。

输入框的普通消息与官方 Desktop 一样，通过携带本轮权限的 `turn/start` 启动新回合。当前回合仍在运行时，“下一回合发送”保存在本地持久队列，等待当前回合结束；明确的当前回合引导使用 `turn/steer`，沿用当前回合权限。切换权限产生的新回合边界不能被引导绕过。独立任务工具仍可使用 `thread/queue/add`，在 App 离线后由服务端调度。队列 ACK 不确定时按同一 `clientUserMessageId` 查询 queue 与 items，不能盲目重发。

客户端初始化时必须声明 `experimentalApi: true`。需要任务管理工具的客户端还必须声明 `mimiDynamicTaskToolsV1: true`；该私有 capability 只在 Gateway 本地生效，不会转发给 Codex。新建 Thread 只接受完整的 `mimi_tasks` V1 opt-in，Gateway 会丢弃客户端描述和 schema，并重建 `create_thread`、`list_threads`、`read_thread`、`send_message_to_thread`、`wait_threads` 五个固定 typed function。`thread/resume` 不注入工具，由 Codex 从 rollout 恢复；升级前创建的旧 Thread 不补工具。

历史读取固定使用 `thread/read(includeTurns:false)`，随后分页调用 `thread/turns/list` 和 `thread/items/list`。已有会话显式选择权限时，客户端立即用 `thread/settings/update` 只提交权限；新草稿仅保存选择，创建时带入。每个会话的设置请求串行发送。输入框启动新回合前只等待设置请求 ACK，随后 `turn/start` 再次携带消息保存时的完整权限，不等待 `thread/settings/updated`；该通知用于更新服务端状态显示。完全访问固定为 `never/user`，不再为旧 agentd 静默改成 `on-request`。不支持的服务端返回错误，不能假装权限已生效。被动恢复仍省略权限字段。

独立任务工具使用的服务端队列不携带权限覆盖。它先提交模型和权限设置，再同时等待 ACK 与匹配的权限快照，之后调用 `thread/queue/add`。快照来自创建／恢复响应或 `thread/settings/updated`；相同设置不会重复通知，已有匹配快照时只需 ACK。断线后丢弃快照，失败不继续入队。旧草稿的完全访问先归一化为 `never/user`，再构造请求和确认目标。该队列不能保证其他客户端修改共享设置后仍使用原权限。

Claude 实验通道使用更小的独立 allowlist，当前要求 `alleycat-claude-bridge >= 0.2.7`。`0.2.1` 首次开放 `account/rateLimits/read`，请求参数固定改写为 `{}`；`0.2.3` 起补齐事件百分比映射。`0.2.5` 起优先复用 Claude Code 已登录凭据主动读取 OAuth usage：macOS 从登录 Keychain 的 `Claude Code-credentials` 获取短期 access token，其他平台可使用权限收紧的 `~/.claude/.credentials.json`，随后请求固定的 Anthropic OAuth usage beta endpoint，将 5h/7d 窗口映射为现有协议。`0.2.6` 起，macOS token 过期或接口返回 401 时通过系统 PTY 执行 Claude CLI `/status` 认证路径，等待 Keychain 更新后只重试一次；`0.2.7` 起支持受控的运行期 `thread/list.refreshHistory`。`0.2.9` 起 `thread/turns/list` 按 `itemsView=summary` 只回用户与助手文本，并提供 `thread/items/list` 按 turn 分页补齐工具过程；agentd 只对 `>= 0.2.9` 的 bridge 声明 `thread/items/list`，旧 bridge 仍回完整 items、由 iOS 原样展示，不抬最低版本。`0.2.10` 起 bridge 读取 `~/.claude/sessions` 登记，会话被本机终端 / Claude 桌面持有时按只读返回并附 `claudeOwner`；`0.2.11` 起提供 Claude 专用 `thread/takeover`（结束持有方进程后同 id 续聊，响应与 `thread/resume` 同形状并多一个 `takeover` 摘要），`0.2.14` 起仅允许明确 idle 的外部持有方接管，busy / shell 或未知状态返回可重试错误。agentd 只对 `>= 0.2.14` 的 bridge 声明该方法及 `capabilities.idle_takeover`，iOS 同时检查两者；旧主机保持只读。线程授权同 `turn/start` 但不套只读拒写。bridge 不直接读取、消费或覆盖 refresh token。access token 只通过子进程 stdin 传给禁用 `.curlrc` 的系统 `curl`，不进入命令参数、日志或磁盘缓存；成功快照缓存 60 秒，Keychain、scope、续期、网络、HTTP 或解析失败均不影响会话链路。

OAuth usage endpoint 不是稳定公开 API，可能被 Anthropic 调整。主动查询失败时 bridge 继续降级到官方 `rate_limit_event`：按 `rateLimitType` 合并缓存 5h/7d 窗口，把事件中的 0...1 `utilization` 映射为 `usedPercent`。未观测到 utilization 的窗口保留 `unavailableReason=usage_percentage_unavailable`，不会伪造为 `0%`；只有 `rejected` 会映射为额度耗尽，`allowed_warning` 不阻断发送。主动查询和事件缓存都不可用时返回 `rateLimits.availability=unavailable`、`unavailableReason=headless_statusline_unavailable`。

Claude 的 Mac 原会话交接（#1788）使用独立扩展。仅当健康的 SDK 适配器同时声明 `thread/handoff/prepare` 和 `thread/handoff/finish` 时，网关才公布两个方法与 `capabilities.claude_handoff_v1`。旧服务应提示升级，不能降级到普通停止或抢占。其他通道的 allowlist 和 iOS `turn/interrupt` 保持原语义。

- 同一连接先通过 `thread/list` 授权，再 `thread/read(includeTurns: false)`。列表和详情的 `claudeProvider` 仅含 `officialCandidate`、`unknown`、`customEndpoint` 或 `thirdPartyProvider`，`claudeDesktopHistoryVisible` 表示默认数据目录中能否定位原记录。两者都不能证明 Desktop 已登录。仅详情提供只读 `claudeHandoff`，含 `revision`、`interruptibleTurnId`、`reserved`、`queryState`、`pendingInput`、`continuing`、`backgroundTaskCount` 和 `writesLost`。
- `prepare` 接受 `threadId`、`revision`、`target`（`terminal` 或 `desktop`）以及仅在确认中断时传入的 `turnId`。网关复核本连接的工作区与写权限并注入授权目录。适配器核实记录和占用，为避免 SDK 中断连带停止子代理，先等已知后台任务自然结束，再只中断与确认匹配且仍活动的托管回合，等待终态、排队输入清空、迟到的后台任务自然结束、无续写、query 与输出循环关闭、自有子进程退出，再复查外部占用。最多等待 8 秒。活动变化、排队输入、后台任务超时、外部占用和登记不可读均拒绝交接。不对外部进程执行接管。
- `{released: true, handoffId, holdMs}` 仅表示写入已释放。此后为调用方保留 20 秒，阻止 Mimi 抢写。客户端重新核验后打开原会话，按原会话的 `claudeOwner` 区分已发送、已接手和未确认。原连接用 `threadId` 和 `handoffId` 调用 `finish` 释放保留，失联时自动过期。第三方提供商或自定义端点只提供终端续接。登录状态未知时由用户逐次确认，不自动创建新会话。

Claude 专用的 `slashCommand/list`（#765）只在 SDK 适配器的能力声明里出现时才进入 channel methods，旧 Rust bridge 不声明。请求的 `cwd` 必须来自 projects allowlist 或 browse_roots；`sandboxPolicy` 只用来选出该执行边界下 Claude Code 认识的命令，Gateway 只转发规范化后的 `type`（`readOnly`、`workspaceWrite`、`dangerFullAccess`）与布尔 `forceReload`，其余字段丢弃。命令本身仍作为普通文本经 `turn/start` 发送，由 Claude Code 解析。

Claude bridge 必须通过标准 `--version` 门禁才会被标记为可用；审批反向请求的响应和随后到达的 `serverRequest/resolved` notification 均透明透传。bridge 版本缺失、低于 `0.2.7` 或运行中退出时，Gateway 返回结构化错误并终止等待。正式 Mimi Remote Mac 已内置并签名兼容 bridge；Homebrew、Linux 和独立开发环境可执行 `cargo install --git https://github.com/gaixianggeng/mimi-remote.git --locked --force --bin alleycat-claude-bridge alleycat-claude-bridge` 安装外置版本。导入来源固定记录在 `bridges/claude/UPSTREAM.md`。

`thread/search` 是跨工作区全文搜索，额外执行以下边界：

- 请求只重建 Codex `0.151.0` 声明的搜索、分页、排序和来源字段，未知字段不透传；
- 响应中的每条 thread 必须携带绝对 cwd，并命中 project、`browse_roots` 或 managed Worktree；
- cwd 缺失、畸形、目录不存在或越权时，整条 thread 和 snippet 一并删除；
- 只有实际下发的 thread 才进入 Gateway 授权缓存，供后续 `thread/read` / `thread/resume` 使用；
- 搜索复用历史读取的请求频率、请求字节、响应字节和单帧大小预算。

`skills/list` 只用于只读发现：

- `cwds` 必须且只能包含一个 project、`browse_roots` 或 managed Worktree 内的授权目录；
- Gateway 只保留 `cwds` 与布尔型 `forceReload`，未知参数全部剔除；
- Skill 配置写入、启停、安装与插件管理仍不开放。

`plugin/installed` 只用于 Composer 的 `@ 插件`候选列表：

- `cwds` 必须且只能包含一个已授权工作区；
- 不允许 `installSuggestionPluginNames`，移动端不会借候选列表建议或安装插件；
- 只读取已安装插件的名称、启用状态和展示元数据，插件安装、卸载、授权与配置写入仍不开放。

`review/start` 额外收紧为：

- 只允许 `inline`，不允许创建未进入授权缓存的 detached review thread；
- 允许未提交改动、base branch、commit 三类 target；
- 不允许 custom target，避免自由提示词绕过 `turn/start` 的沙盒和审批策略改写。

### 本机 Codex 会话在手机上继续

同一会话只能有一个写入方。电脑端持有当前任务时，Mimi 可以用 `thread/queue/add` 排队。排队成功不会转移控制权。只有 Mimi 持有当前回合、本地消息仍在等待且没有跨越权限变更时，才能点「引导」调用 `turn/steer`。已入服务端队列的消息保留原回执，不能靠删除后重发来插入当前回合。

- **新开会话**。手机用 `thread/turns/list` 按时间倒序找到最近一个 `completed` 回合，把它的 ID 作为 `thread/fork.lastTurnId`。没有完整回合就保留草稿并提示等待。只对新会话调用 `thread/name/set`，默认标题为「mimi · 原标题」。原会话继续运行，队列和后续回复留在原会话。默认共用工作目录，两个任务都可能修改相同文件。用户可选独立 Git 工作树，未提交的修改不会一起带过去。
- **接回原会话**。在电脑输入区点「…」后选择「接回原会话」。预览和检查只读。远程退出默认关闭，需用户在 Mimi Remote Mac 的「设置 → 高级」允许已配对设备退出 ChatGPT。手机另行确认后，Mac 才请求正常退出。退出影响该应用的所有窗口，包括 Mimi 无权列出的任务。保存提示、拒绝、重启和超时都不会触发强制退出。旧版主机或未开启权限时可手动退出再检查，也可以留在原会话排队。
- **选择恢复范围**。手机优先核对当前会话、已知运行中的会话和最近列表，单次最多检查 64 个授权会话。无法完整核对时显示提示。退出前再次检查。只有同一工作目录、同一回合从未结束变成带结束时间的 `interrupted` 且目标状态允许继续，才默认勾选。此前已中断的当前会话须手动选中。预览中不会调用 `thread/resume`。待恢复列表保存在本次主机连接的内存中，切换主机后失效。
- **确认后执行**。手机逐项复核并恢复原 ID。普通任务发送一条核对进度后继续的指令，活跃目标由服务端恢复，不重复发指令。若选择「先处理排队消息」，要求已开放 `thread/queue/start`，恢复前后核对队首，再仅发送 `threadId` 和已确认的 `queuedSubmissionId`。不允许省略消息 ID 或附带模型、审批、沙箱覆盖。遇到队首变化、其他写入方或结果未知时，不自动重发。多个任务启动后可并行执行，共用目录时界面会提示。

接回前的预览要求 Codex 通道声明 `app_server_only_reads_v1`。手机对预览和新开会话所需的 `thread/list`、`thread/read` 标记 `mimiAppServerOnly: true`。网关仍执行身份、工作区和写入权限检查，转发前移除标记。这些读取不额外查询本机的占用信息或桌面设置，也不注册或替换原有会话监听。旧网关仍可排队，已打开且已获授权的会话可直接用 `thread/turns/list` 选择新会话边界。需要批量预览时提示更新电脑端。

远程退出走 Mimi 自有的 `POST /api/app-server/desktop-handoff`，仅在 Mac 应用托管、本地 Codex 通道声明 `desktop_handoff_v1` 时使用。请求必须携带正式 Bearer 认证，且属于已登记的可写工作区。查询参数认证、开发免认证、SSH 和自定义共享主目录均不可用。`prepare` 返回的确认凭据 90 秒内有效，一次性绑定当前安装、授权范围、会话和应用实例。`quit` 需要显式确认并重新校验。Mac 助手核实父进程、登录用户、应用位置、签名、本机开关和实例。手机不能选择进程、路径或命令。该通道不连接 ChatGPT 的内部服务。

退出回执为 `waiting`、`unknown` 或丢失时，手机携带本次 `confirmation_id` 和 `confirmed: false`，最多自动查询 3 次 `status`。网关只接受最近一次已消费且未过期的确认，核对原会话和授权范围，只查询应用状态，不再次请求退出，也不替换其他设备的确认。原实例仍在时返回 `waiting`，检测到新实例时返回 `changed` 并停止复查。确认已退出后直接检查中断会话，启动任务仍需用户确认。旧网关不支持复查或始终无法确认时保留手动检查。

2026-12-20 的隔离验证用本机模拟模型、独立测试目录和两个 App Server。桌面侧由测试宿主运行内置 CLI，Mimi 侧分别使用 0.162.0、0.171.0 和 0.179.0-alpha.5.1。新开会话后，原持有端仍报告原回合为 `inProgress`，原队列保留。接回原会话后，另一个服务读取进行中的回合可能得到 `interrupted` 且 `completedAt` 为空，不能据此判断任务已停止。测试中 Mimi 完成后退订，0.162.0 在第 50 秒仍占用，第 65 秒复查时已可接回，另外两版在首次约 0.1 秒复查时已可接回。这些观测不承诺固定释放时间，也没有验证真实 ChatGPT 窗口的显示或退出行为。

## 反向 Server Request

反向 RPC 使用显式 allowlist。当前允许移动端按标准 app-server 请求/响应流程处理：

- `applyPatchApproval`
- `execCommandApproval`
- `item/commandExecution/requestApproval`
- `item/fileChange/requestApproval`
- `item/fileRead/requestApproval`
- `item/permissions/requestApproval`
- `item/tool/call`，仅限声明 V1 capability、当前连接已授权 Thread 的 `mimi_tasks`
- `item/tool/requestUserInput`
- `mcpServer/elicitation/request`

已知请求会登记请求 ID 并下发到移动端。任一共享入口先响应后，`serverRequest/resolved` 会关闭其他入口上的同一请求卡片。

以下请求和未来新增但尚未评估的 Desktop 私有请求不会下发到移动端。Gateway 保持沉默，让其他共享入口处理，不会由 Mimi 代替用户拒绝：

- `account/chatgptAuthTokens/refresh`
- `attestation/generate`
- `currentTime/read`
- 未来新增但尚未评估的 Server Request

动态任务工具使用 `(threadId, turnId, callId)` 的 Router 级原子 claim。多个订阅连接收到同一 reverse request 时，只有第一个已声明 capability 的授权连接可以执行。claim 在响应后清除 owner 引用并保留为有界 10 分钟 tombstone，避免迟到广播重复执行 `create_thread` 或 `send_message_to_thread`。owner 断连时 claim 转为 abandoned tombstone；迟到重播只返回固定失败，不会重放副作用。结果只允许一个有界 `inputText` 和布尔 `success`；图片、额外字段和越权 Thread 均拒绝。

## 关键 Notification 投影

Gateway 保持 Notification 透明转发，移动客户端第一批明确消费：

- 计划：`item/plan/delta`、`turn/plan/updated`；
- 推理摘要：`item/reasoning/summaryPartAdded`、`item/reasoning/summaryTextDelta`；
- 用量与上下文：`thread/tokenUsage/updated`、`thread/compacted`；
- 会话元数据：`thread/name/updated`、`thread/settings/updated`；
- 官方队列：`thread/queue/changed`；
- MCP：`item/mcpToolCall/progress`、`mcpServer/startupStatus/updated`；
- 协议提醒：`deprecationNotice`。

未知 Notification 不会造成连接失败，但在移动客户端明确适配前不会被当作已支持的产品能力。

新建 Codex 会话的自动标题使用一条独立的 App Server 连接（macOS 与 Linux 为共享本机 control socket，显式远端 target 时为 SSH proxy，Windows 为本机受管 WebSocket），不扩大移动端 allowlist。`agentd` 只在同一 Gateway 连接完成 `thread/start` 后消费首个成功转发的 `turn/start` 或任务 `thread/queue/add`，用临时只读线程生成结构化标题，再通过 `thread/name/set` 写回目标线程。由于 app-server 只把该写操作的通知返回给内部连接，Gateway 会向发起会话的移动端补发同形的 `thread/name/updated`；完整边界见 [自动会话标题设计](auto-thread-titles.md)。

## 明确不开放

第一批不开放这些高风险或高维护能力：

- 任意 `command/exec`、文件写入、复制、删除和目录创建；
- Codex config 写入、MCP 配置修改、OAuth 登录；
- 账号登录、退出和 token 刷新；
- Skill 配置写入、Plugin 安装和 Marketplace；
- realtime voice、remote control；
- `thread/queue/delete`、`thread/queue/reorder`、`thread/queue/update`；
- 已从上游删除的 `thread/rollback`。

这些能力不是“漏做”，而是当前远程安全边界的一部分。需要新增时，必须同时补 Go 参数清洗、thread/cwd 授权、客户端类型化处理和协议测试。

## 升级流程

日常检查当前固定基线：

```bash
bash ./scripts/check-codex-protocol.sh
```

明确升级 Codex 时，先安装目标版本，再更新并复核快照：

```bash
npm install --global @openai/codex@x.y.z
bash ./scripts/check-codex-protocol.sh --update
bash ./scripts/check-codex-protocol.sh
go test ./...
```

更新快照前必须人工确认新增方法不会扩大远程权限；不能把“让 CI 变绿”当作协议评估。
