# Mimi 四个 Agent 的任务进度与子 Agent 展示计划

2026-12-12 · 实施计划 · 以 iPhone、iPad 主会话为验收入口，覆盖电脑端桥接、网关和历史恢复。实施依据见[技术方案](multi-agent-progress-technical-design.md)。方框表示待验收。

## 1. 用户打开一个正在执行的会话，能看懂什么

用户发出「查清登录失败的原因，修复并验证」后，主会话应能回答五个问题。

1. **拆了哪些任务**，哪些还没开始、在等前置任务、已完成？
2. **谁在做**，各自接到什么任务，最近在做什么，有没有继续派给下一层？
3. **哪里需要我**，谁在等审批或回答，操作会影响哪项任务？
4. **做出了什么**，谁失败或被取消，重试是否成功，主 Agent 最后采纳了哪份结果？
5. **现在的数据是否可信**，离开、断网或在电脑继续运行后，回来还能否看到正确进度？

### 一个可直接走查的例子

> **本轮进度　1/4 步完成 · 3 位成员 · 1 项待审批**
>
> - 查明原因　已完成　·　排查员发现刷新凭证的时序问题
> - 修复逻辑　待审批　·　实现员请求修改登录模块
> - 补充测试　运行中　·　测试员正在复现并发刷新
> - 回归验证　等待前置任务　·　依赖修复和测试

这是有明确分配关系时的示例。点击待审批可定位原请求。批准后只移除这项请求，修复是否完成由后续执行事件决定。测试员的一次命令失败但仍在重试时，成员行显示「运行中 · 正在重试」，失败的命令保留在过程里。回合结束后仍可从同一处查看结果。

**第一版交付标准**是无需翻工具日志或先打开检查器，就能看到本轮分工、真实进度和所有待处理项。只给步骤时仅显示步骤，只给成员时仅显示成员，两者都有但缺少关系时分区展示。只有普通对话或工具活动时沿用现有界面。

## 2. 两张 PR 的复核结论

基线为 [main e4e6452d](https://github.com/gaixianggeng/mimi-remote/commit/e4e6452d77a015027c3dff9fab60395c41ac5f0a)。下面的判断来自两个分支的实际差异、仓库协议、测试选择清单和 GitHub 检查记录。缺陷是静态审查发现的风险，尚未以真实运行复现。

| 待合入分支 | 当前做到的部分 | 合入前必须补的证据 |
| --- | --- | --- |
| [#1422](https://github.com/gaixianggeng/mimi-remote/pull/1422) · [#1419](https://github.com/gaixianggeng/mimi-remote/issues/1419) · `9487987f` | Codex 新增 `subAgentActivity` 识别、父目录审批副本、主会话和子页审批卡、五态及三人起折叠 | [Gate](https://github.com/gaixianggeng/mimi-remote/actions/runs/48835090498) 和 [iOS 会话回归](https://github.com/gaixianggeng/mimi-remote/actions/runs/48835090498/job/150159792125) 成功。还需复核 3 条未解决讨论，补连续审批、分页恢复、父页独立订阅和真机检查。 |
| [#1421](https://github.com/gaixianggeng/mimi-remote/pull/1421) · [#1420](https://github.com/gaixianggeng/mimi-remote/issues/1420) · `e610870a` | agy 识别 swarm、分流成员工具、读名单恢复、后台保活、成员审批标记、折叠和五态 | [Gate](https://github.com/gaixianggeng/mimi-remote/actions/runs/48846713919) 和 [iOS 会话回归](https://github.com/gaixianggeng/mimi-remote/actions/runs/48846713919/job/150201196456) 成功。还需复核 4 条未解决讨论，补真实成员生命周期、长跑、结果归属和真机检查。 |

两张都是打开的正式 PR，GitHub 均显示 `BLOCKED`。仓库要求解决评审讨论。部分评论指向旧代码且已有修复回复，应以最新代码与用例逐条复核。单独与上述 main 预合并均无文本冲突。两张互合时，`project.pbxproj`、`AgentEvent.swift`、`ComposerRequestCards.swift` 和 `SessionContextSidebarView.swift` 直接冲突。`CodexAppServerEventProjection.swift` 虽可自动合并，仍需复核两套投影是否互相覆盖。

**建议先收口 #1422，再把 #1421 接到同一套 iOS 展示和审批入口。** #1422 已涉及父子关系、审批回传、状态存储等共用路径。由一人维护共享文件，agy 的适配器可并行修正。第二张保留 agy 的真实成员识别、临时 ID 过滤和后台行为。两张各自更新到最终基线后重新跑检查，第二张还要回放两类事件。先修现有承诺，主会话进度等新增体验单独交付，避免把原 PR 变成四个渠道的大改。

### 合入前的阻断项

| 范围 | 具体风险与定位（各自 PR 版本） | 必须能证明的行为 |
| --- | --- | --- |
| #1422 连续审批 | [SessionContextStore.swift L319–337](https://github.com/gaixianggeng/mimi-remote/blob/9487987f6a0a57d23aaa0131aea99ee5f83980e3/ios/MimiRemote/Sources/State/SessionContextStore.swift#L319-L337) 会把旧的清除标记合入新记录 | 同一子 Agent 的 A 已处理，随后 B 到达。旧 A 的清除、重复回执或重连不能清掉 B。父页单独打开也能处理。 |
| #1422 审批对象 | [SessionStoreSubagentApprovals.swift](https://github.com/gaixianggeng/mimi-remote/blob/9487987f6a0a57d23aaa0131aea99ee5f83980e3/ios/MimiRemote/Sources/State/SessionStoreSubagentApprovals.swift#L24-L42) 可借父连接发送，后续[请求查找](https://github.com/gaixianggeng/mimi-remote/blob/9487987f6a0a57d23aaa0131aea99ee5f83980e3/ios/MimiRemote/Sources/Core/API/CodexAppServerApprovalProjection.swift#L348-L360)有裸 ID 回退 | 明确区分请求所属会话、展示所在父页和传输连接。父与两个子同号、切换主机、异步失败时，只能影响原请求。无相符授权则禁用操作。 |
| #1422 发现与执行 | [网关分页路径](https://github.com/gaixianggeng/mimi-remote/blob/9487987f6a0a57d23aaa0131aea99ee5f83980e3/internal/httpapi/appserver_gateway_threads.go#L1649-L1666) 仍只读 collab，动态路径已读 activity。[客户端投影](https://github.com/gaixianggeng/mimi-remote/blob/9487987f6a0a57d23aaa0131aea99ee5f83980e3/ios/MimiRemote/Sources/Core/Models/CodexSubagentItemProjection.swift#L16-L66) 会用工具名、路径或调用状态兜底 | 仅有 activity 的历史页与实时流得到同一只读关系。多接收者分别更新。派发成功、目标不可达、关闭线程均不推断工作成功。昵称与任务说明在稀疏更新后保留。 |
| #1421 成员生命周期 | [swarm.ts L292–345](https://github.com/gaixianggeng/mimi-remote/blob/e610870a8f608f511ebca78a6f583e5361a36021/bridges/agy-acp/src/agy/swarm.ts#L292-L345) 把工具结束、停驻或信息不足映射成成员完成 | 派发结束后成员继续执行两条命令，首条结束不提前完成。区分等待、停止、失败和成功。主 Agent 已回复时保留真实的后台工作提示。超时或名单缺失显示待同步。 |
| #1421 审批与回放 | [liveTurn.ts L90–112](https://github.com/gaixianggeng/mimi-remote/blob/e610870a8f608f511ebca78a6f583e5361a36021/bridges/agy-acp/src/runtime/liveTurn.ts#L90-L112) 按成员记待批且刷新名单会写回活动。[审批适配](https://github.com/gaixianggeng/mimi-remote/blob/e610870a8f608f511ebca78a6f583e5361a36021/bridges/agy-acp/src/runtime/approvals.ts#L164-L180) 和卡片仍依赖文字标记 | 一个成员两项审批，名单刷新后仍有两项，解决其一仍有另一项。传递结构化成员标识并保留原命令。实时、活跃快照、冷读历史都把成员工具归回原成员。 |
| #1421 成员产出 | 当前名单主要给出状态与消息。任务说明、成员结果、主 Agent 采纳的结果缺少可靠关联 | 能定位谁交了什么，有采纳证据才标「已采纳」。上游缺证据时保留原消息入口，在 #1420 明示未覆盖项。 |

## 3. 四个渠道各自补到哪里

| 渠道 | 实际已有依据 | 首批补全 | 证据不足时的界面 |
| --- | --- | --- | --- |
| Codex | [协议中的派发与活动](../../bridges/appserver-kit/src/protocol/codex/v2/ThreadItem.ts#L88-L133) 有发送方、接收方、可选 prompt、成员状态及活动。[`turn/plan/updated`](../../ios/MimiRemote/Sources/Core/Models/AgentEvent.swift#L1083-L1106) 已转成文字，默认收进[查看过程](../../ios/MimiRemote/Sources/Features/Conversation/Timeline/ConversationTimelineItemBuilder.swift#L89-L100) | 保留计划的结构与每轮版本，按真实子线程合并派发、交互、状态及产出。支持一个派发多个接收者、复用成员、再次执行和嵌套。恢复后仍可定位只读详情 | 无执行人关联的步骤独立展示。只有路径时用稳定的「成员 1」等占位，路径放详情。普通 fork 不计作子 Agent |
| Antigravity / agy | #1421 主要覆盖 `/swarm`。ACP 的 `plan.entries` 经适配器转成 Markdown，已有普通工具和历史路径 | 同时覆盖从手机发起、跟随已有 swarm、普通会话 `start_subagent` / `invoke_subagent` 和只有 plan 的场景。逐人展示角色、任务、最新动作、待批、提交及明确选中结果。非 swarm 与计划复用 [#1045](https://github.com/gaixianggeng/mimi-remote/issues/1045) 的相关范围 | 只有派发回执时显示「正在派发」。未取得真实成员 ID 不创建可跳转行。看板消息无明确收件人或采纳证据时保留原文入口 |
| Claude Code | [SDK 适配器](../../bridges/claude-sdk/src/claude/tools.ts#L232-L246) 已把 Agent / Task 变成合成成员，工具返回便写终态。[运行时](../../bridges/claude-sdk/src/runtime/threadRuntime.ts#L626-L631) 跳过子工具事件。[历史任务](../../ios/MimiRemote/Sources/Core/Models/ClaudeTaskHistoryProjection.swift#L10-L54) 已重建部分 TaskCreate / TaskUpdate | 区分同步返回与后台启动。用当前锁定 SDK 0.3.296 的 `task_started / task_progress / task_updated / task_notification` 验证真实样本，关联任务、执行批次和子工具。实时处理清单的新增、改名、依赖、完成、删除，验证 TaskList、TodoWrite 与旧记录 | 合成 ID 只做本地摘要。后台命令不计成员。受限模式拒绝启动要显示未启动原因，保留[现有策略](../../bridges/claude-sdk/src/runtime/sandboxPolicy.ts#L124-L131)。SDK 可选字段以实测为准 |
| DeepSeek | [Harness 会话目录](../../ios/MimiRemote/Sources/Core/API/Harness/HarnessSessionDirectory.swift#L211-L264) 有父会话与来源，状态主要为运行或历史。[工具投影](../../ios/MimiRemote/Sources/Core/API/Harness/HarnessPresentationProjector.swift#L76-L115) 已归并调用与结果。[网关](../../internal/httpapi/harness_native_policy.go#L264-L270) 限制子地址 | 从已授权且有明确父关系的列表提取成员摘要。先录制有效的任务清单、子事件、停止和错误样本，再接入可证明的状态。详情与订阅需独立核实协议、授权、撤权及版本兼容 | history 只表示历史。仅有来源而无父关系时不挂靠。空 todos、原始 step 边界、工具次数不生成计划。无授权时不展示子内容或提供跳转，保留允许的父页信息 |

四个渠道用同一套阅读方式，能力按实际返回决定。重点采集每个渠道的**纯计划、真实并行、异常/取消、审批或提问、关闭后恢复**五类脱敏记录。记录版本、启动入口、可见字段、是否可回放。确实不支持的组合记录限制与降级画面，模拟数据与真实记录分开标记。

## 4. 展示和交互

| 入口 | 建议行为 | 验收重点 |
| --- | --- | --- |
| 主会话时间线 | 每轮最多一张可展开的「本轮进度」，位于用户消息之后、最终答复之前。第一次有可信任务或成员后出现，原位更新。一般工具仍留在「查看过程」 | 不重复播报派发、工具和计划。切换会话、插入旧历史或刷新时保留展开状态、阅读位置和草稿 |
| 收起态 | 优先显示待审批、待回答、失败，再显示在跑人数和已完成步数。三位及以上默认收起。没有完整分母时只报已知数量 | 第四位成员待批也能从收起态直达。大字号允许换行，绝不靠颜色区分 |
| 展开态 | 分为「任务步骤」和「成员」。步骤保留原顺序、依赖和负责人。成员行给出名称、职责、任务摘要、当前动作、状态和最近更新时间。仅有一类就只显示一类 | 有明确一对一关系时合并重复说明。无明确关联不按位置、时间或相似文案配对。同名成员可辨。新增事件不导致整列反复跳动 |
| 成员详情 | iPhone 沿用相关会话导航，iPad 沿用检查器。展示原始委派摘要、最近动作、可见工具结果、文件改动、错误与来源。允许查看原会话时提供只读入口 | 可见摘要、可读详情、可处理交互、可主动控制分别判断。无真实会话时在本地展开摘要。嵌套按父关系逐层展开，有返回路径 |
| 审批与提问 | 输入框上方沿用现有交互卡，标明主会话或成员和对应任务。本轮进度与详情都能定位同一个请求。多个请求可逐个处理 | 只有一份待处理状态。发送中防重复，明确失败可重试，结果未确认时等待核实。电脑已处理的请求从所有入口消失 |
| 退出与返回 | 父会话列表复用[会话活动模型](../session-status-model.md)，有可靠子请求时提示「待你处理」。主回复已结束而仍有后台成员时单独显示活跃人数 | 不把子会话铺成顶层会话，不把父回复伪造为仍在生成。跨轮仍在执行的工作标明来源轮次，不计入新一轮完成率 |
| 执行结束 | 收为「完成 3/4 步 · 1 项失败」等真实结果，失败、取消各自保留。点开看产出、失败原因或重试经过 | 主回复成功不掩盖成员失败。无产出时不生成结论。原会话已有的文件变化、工具输出和最终答复仍可定位 |

### 状态和计数的约定

- **成员**回答谁在做。基础状态含准备中、运行中、等待、已完成、失败、已取消、结果未知。待审批与待回答来自仍有效的请求，可与其他并行工作同时存在。暂停、失联、未获准启动分别说明原因。
- **任务**回答做什么。保留未开始、进行中、被阻塞、已完成、失败、已取消。只有已知完整的计划才能计算「已完成步骤 / 当前步骤总数」。成员人数、工具次数、审批数和任务数分别计算。新计划替换旧步骤，删除项不计入分母，失败和取消不算完成。
- **工具活动**回答最近做了什么。保存本次调用状态与结果，可更新最近动作。派发成功、一次命令失败、父回合结束、名单消失、连接超时均不足以单独决定成员终态。
- **信息新鲜度**独立显示。断线保留最后已知进度，标明「待同步」和时间，冻结未确认的决策。重连后核对仍在运行的成员、待处理请求和终态。没有终态证据就显示「结果未知」。
- **结果**保留原生来源。仅展示可见的任务说明、操作摘要与输出，默认折叠长文本。避免带出内部指令、私有推理、凭据或越权的子会话内容。只有明确证据支持时才关联文件、统计耗时或标记结果被采用。

## 5. 可分派的工作清单

[总追踪 #1463](https://github.com/gaixianggeng/mimi-remote/issues/1463) 记录九项任务。每行代表一个可独立验收的用户结果，相关的采样、协议调整、实现、测试和截图随对应任务交付。

| 批次与任务 | 负责人范围与产物 | 依赖 | 完成判据 |
| --- | --- | --- | --- |
| P0 · A　[修正 Codex 成员和审批](https://github.com/gaixianggeng/mimi-remote/pull/1422) | #1419 原分支，网关 + iOS。修第 2 节前三项，统一成员行、状态、审批来源和父子目录 | 先取真实派发、仅 activity、连续审批样本 | 只开父页能可靠观察两位子成员，连续审批不丢、不串，冷启动能恢复 |
| P0 · B　[修正 agy swarm 生命周期](https://github.com/gaixianggeng/mimi-remote/pull/1421) | #1420 原分支，agy 适配器 + 共享 iOS 集成人。修第 2 节后三项 | 适配器可与 A 并行，iOS 在 A 后集成 | 主回复先返回，成员继续执行、待批、停止或提交结果，重连前后与来源一致 |
| P1 · [C #1464](https://github.com/gaixianggeng/mimi-remote/issues/1464)　主会话直接看本轮分工 | iOS 共享展示与状态，先接 Codex 计划与 A/B 的成员。步骤、成员、最近动作、待处理定位、结果入口、无数据降级 | A 确定共享结构，B 合入后复验 | 纯计划、纯成员、混合无关联、混合有明确关联、普通对话五种画面都正确。只看主会话就能找到被阻塞项 |
| P1 · [D #1465](https://github.com/gaixianggeng/mimi-remote/issues/1465)　Claude Code 实时成员和任务清单 | SDK 适配器与 iOS。区分后台和同步，子工具归属、任务增删、审批来源、历史恢复。兼容旧桥接数据 | 样本可提前准备，接入 C | 后台启动后仍显示运行，两个子任务分别结束。TaskUpdate 立即刷新且重开一致，普通 Bash 不占成员数 |
| P1 · [E #1045](https://github.com/gaixianggeng/mimi-remote/issues/1045)　agy 普通子代理和计划 | 复用 #1045 对应范围，保留 ACP 原始计划步骤，普通子代理、swarm 多人分派与关联结果复用相同界面 | B、C | 未用 /swarm 也能看计划与可识别的委派，纯计划不生成成员，真实成员无重复 |
| P1 · [F #1466](https://github.com/gaixianggeng/mimi-remote/issues/1466)　DeepSeek 父页安全摘要 | Harness 目录、授权过滤与 iOS。录制有效父子和任务样本，显示有依据的成员、活动和计划 | 可先查协议，接入 C | 已授权且明确归属的运行成员可见。无父关系、未授权、历史状态、未知步骤均按第 3 节降级 |
| P2 · [G #1467](https://github.com/gaixianggeng/mimi-remote/issues/1467)　跨轮和多层委派可追溯 | 共享历史与导航。支持同一成员二次派发、孙级、跨页、失败重试、后台跨轮、部分缓存及按需加载 | C 及各渠道可用事件 | 旧运行的迟到结果不影响新运行。当前与历史轮次分开，超过 8 步或 32 人可继续查看，无法取全时明确提示 |
| P2 · [H #1468](https://github.com/gaixianggeng/mimi-remote/issues/1468)　从会话列表找回待处理工作 | 共享会话列表与工作区。聚合已授权的成员等待、失败和后台活动，点击回到原请求 | C、各渠道请求归属可用 | 离开详情页后，有可靠更新的渠道可发现待办。返回不丢草稿。无订阅能力时明确刷新时点 |
| P2 · [I #1469](https://github.com/gaixianggeng/mimi-remote/issues/1469)　DeepSeek 授权子详情 | Harness 原生地址、权限、读取和订阅专项。先验证运行时支持与真实授权方式 | F，独立权限评审 | 允许、拒绝、撤权、重连四条链路均有证据才开放。条件不具备则保持摘要，明确记录详情未交付 |

**建议沿用原分工。** 协调人负责共享接口和分支顺序，云端开发者各守一个 Worktree，负责人复审、合入和真机走查，设计负责人验收视觉。先完成 A、B，C 打通一条从派发到结果的完整流程。D、E、F 可分别推进适配器，涉及共享 Swift 文件的变更由同一人串行整合。G、H、I 按证据和风险排期。启动前按项目规则重查独立在制任务数。

**沿用原 Issue。** #1419、#1420 分别是现有 PR 的引用目标。另有同名的 [#1417](https://github.com/gaixianggeng/mimi-remote/issues/1417) 与 [#1418](https://github.com/gaixianggeng/mimi-remote/issues/1418)，本计划沿用已关联 PR 的两张 Issue。E 复用 #1045 已覆盖的工作。推送与灵动岛、任意给子会话发消息、单独强停或重跑、桌面端新面板和安装打包均另行评估，不作为进度展示的前置条件。

## 6. 落地时必须守住的约束

1. **分清身份与运行批次**。以主机配置、运行时、父会话为边界，分别维护稳定的成员 ID、任务 ID 和本次执行 ID。明确父子边与委派关系，禁止用显示名、工具名、数组下标认人。计划只有整份快照时按轮次和版本替换，不强行匹配改名或重排的步骤。跨轮持续清单保留原有归属。
2. **实时与历史复用同一套规则**。在现有事件和快照解析层提取事实，统一合并后供时间线、检查器、详情和审批卡读取。相同事件重复投递只计一次。根据来源序号、修订和执行批次判断新旧，旧快照只补缺失信息。新运行需有明确证据才能重新进入运行态。乱序时允许后补身份，不覆盖更新的终态。
3. **让旧版本继续可用**。优先消费已有字段，新增字段可选，旧端继续显示普通工具或文本计划。Codex 协议生成文件保持原样。Claude 的工具调用 ID 可关联执行记录，不能直接用来打开会话。agy 的昵称前缀仅用于兼容展示。Harness 使用原生事件及其授权语义。
4. **处理请求时保留真实对象**。主机、运行时、来源会话和请求 ID 一起核对，重连再校验当前连接与仍挂起的请求。父页借连接不能改变决策对象。Harness 按 [原生交互约定](../architecture/harness-native-client.md#L249-L266) 校验 agentId 和 eventId，回复保持原有 clientId、eventId、outcome。授权缺失时不给可执行入口。撤权后清除受限信息。
5. **避免长任务拖慢主会话**。现有 [SessionContextStore](../../ios/MimiRemote/Sources/State/SessionContextStore.swift#L5-L9) 只保留最近 8 项任务，[历史投影](../../ios/MimiRemote/Sources/Core/API/CodexAppServerEventProjection.swift#L1459-L1481) 在 32 名成员截断。完整清单独立于最近活动，保留活跃项和待处理项。终态历史分页或按需加载，摘要页缺工具时再补必要详情。遵守 [#923](https://github.com/gaixianggeng/mimi-remote/issues/923) 的缓存边界，不为每人常驻连接，不把轮询快照逐条追加进时间线。

## 7. 验收脚本与交付证据

### 四个渠道共用的起点

在脱敏的示例工程中准备一个可复现的登录测试失败。以下指令用于得到可对照的执行记录。每次都以原生客户端实际发生的委派和返回字段为准，不把指令写出的预期当作事件。

> 请先列出排查、修复、补测试和回归四步。若支持并行委派，请让两位成员分别只读排查登录模块和现有测试，分别给出结论。等两人结束后再汇总，向我确认是否继续修改。

先在同一会话对照原生端与 Mimi，再做一轮明确要求单人执行的对照。agy 分别检查原生 swarm 和普通委派，Claude 分别检查前台与后台，Codex 补仅活动事件历史，DeepSeek 记录能否拿到授权子目录。文字询问只能验证内容展示，原生审批与结构化提问另用实际触发的事件验收。无法稳定触发的失败与竞态用脱敏回放覆盖并标记来源。

### 功能走查

- [ ] **纯计划**。主 Agent 拆 4 步，完成 1 步后改写为 5 步并重排。只保留最新清单，已删除项不计数，无虚构成员。单独一篇计划文档仍可正常阅读。
- [ ] **多人并行**。两人同名，第三人继续派任务，一人同时负责两步。人数、步骤、当前动作和来源均可分辨。只有成员没有计划时不出现百分比。
- [ ] **需要处理**。主会话与两个子成员同时请求审批，另有一项提问。只开父页，折叠后依然能定位全部请求。先收到审批后补父子关系时，授权核实后只出现一张卡。观察模式可看不可点。分别批准、拒绝、失败后重试、在电脑处理，无重复提交或误清除。
- [ ] **异步与重试**。主 Agent 回答后后台成员继续工作。单工具失败后重试成功，另一个成员失败或被取消。上一轮迟到的完成事件不覆盖下一轮。每次失败的原因仍可查。
- [ ] **重连**。依次模拟断网、回前台、杀 App 重开、从电脑接续、冷读历史及倒序分页。对照已授权来源逐项比对成员、步骤、结果和待处理数。缺证据时展示待同步或未知，恢复后不重复。
- [ ] **旧版历史**。Codex 的[旧版 thread/read 样本](../../ios/MimiRemote/Tests/MimiRemoteTests/ConversationTimelineReducerTests.swift#L678-L705) 缺少实时计划更新。保留同一轮可信快照并标注上次同步时间。冷开时若完全缺少结构化记录，不从 Markdown 猜步骤或补成全部完成。
- [ ] **边界**。未授权子页、只读模式、启动受限、异主机同 ID、普通 fork、无成员的工具任务及旧版本消息。均不出现错误跳转、错误操作或跨会话泄漏。
- [ ] **规模**。至少 9 步、33 位成员，末位待批，重复回放同一批事件。可看到未加载提示或完整清单，待批不藏在分页外。对比更新前后行数、快照大小、滚动及内存变化。

### 开发验证与设计验收

- **已有 PR 先补定向测试**。#1422 的 `SubagentSessionTests.swift` 扩展了其他测试类。原始分支的 Gate 脚本选择了 `CodexAppServerProtocolTests`，还需确保下方两项 `ConversationDataFlowTests` 父目录测试在每版都跑到。#1421 的 `SwarmMemberPresentationTests` 已纳入分支回归清单，仍需补成员运行和审批的行为测试。

  ```bash
  # 在含 #1422 的工作树内
  bash ./scripts/ios-dev.sh test \
    -only-testing:MimiRemoteTests/ConversationDataFlowTests/testContextStoreKeepsSubagentApprovalCopyOnParentCatalog \
    -only-testing:MimiRemoteTests/ConversationDataFlowTests/testContextStorePrefersIncomingSubagentApprovalOverCachedCopy
  ```

- **逐层验证**。Codex 从 `appserver_subagent_discovery_test.go` 和 `appserver_gateway_inbound_policy_test.go` 补分页、作用域与重连。agy 从 `swarm.test.ts` 补活动、名单和回放。Claude 从 `backgroundTasks.test.ts`、历史和沙箱用例补前后台与受限行为。DeepSeek 从 `harness_native_rpc_test.go`、`harness_native_stream_test.go` 及 iOS 的 `HarnessSessionDirectoryTests`、`HarnessInteractionStoreTests` 补可见性和重投。每个渠道至少有一条真实脱敏事件从桥接走到界面，并与历史重放结果比对。
- **界面**。定向 XCTest 与快照统一走 `bash ./scripts/ios-dev.sh`，固定 iPad Pro 13-inch (M5)。按两张 PR 原清单分别拍真机浅色和深色。共同五态为运行、待审批、完成、失败、取消，另拍三人及以上的收起和展开、父子审批对照、子页审批、重连、agy 后台保活。新增主会话画面补纯计划、混合任务、待输入、断线、结果未知和无可读详情。检查 iPhone 紧凑布局、iPad 检查器、横竖切换、长名称、大字号、VoiceOver 与中英文。
- **提交前**。在最终改动后按[分层验证](../operations/agent-guides/verification.md)选择同模式的计划和执行。仅展示变化通常 quick，改变权限、重连或并发语义的分支按 full 规则核对覆盖。失败只重跑受影响项。修改后重新确认当前提交的 PR Gate 与评审讨论。
- **交付记录**。每个渠道记录受检提交、运行时版本、入口、复现序列、实际结果、CI 链接、真机截图、未覆盖项和设计结论。截图及原始样本先留本机，公开内容脱敏。分开记录「自动化通过」「真实运行验证」「设计验收」。能力未证实的项目保留未完成标记。
