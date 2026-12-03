# Mimi Remote 的 TLA+ 状态验证

TLA+ 规格描述初始状态、可执行动作和系统应保持的性质。TLC 枚举每份配置可到达的状态。模型中的代次、回调、任务和时钟均为有界抽象。实现对应关系依靠源码审查和回归用例，尚未建立源码到模型的自动精化证明。[TLA+ 与 TLC](https://lamport.org/tla/tla.html)

[源码状态转换索引](inventory.md)列出主机命令、iOS、macOS、Windows、运行时桥接、推送、安装和网页的 68 组业务生命周期。

## 运行

使用 Java 11 或以上和 [TLA+ Tools v1.7.4](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4)。从仓库根目录运行。

```bash
bash docs/quality/formal/check.sh /path/to/tla2tools.jar
TLC_SHOW_COUNTEREXAMPLES=1 bash docs/quality/formal/check.sh /path/to/tla2tools.jar
```

如需指定 Java 可执行文件，设置 `TLC_JAVA`。运行器将状态文件写到临时目录。正常配置须成功完成，历史与变异配置须在指定不变量上给出反例。预期反例用于检验性质能发现已知错误。

## 已检查的模型

| 模型 | 动作与实现对应 | 条件和性质 | 不同状态 |
| --- | --- | --- | ---: |
| [BrokerRetirement](BrokerRetirement.tla) | Codex broker 的 `attach`、`detach` 和 `sweep`。观察接管与退休的锁内边界。 | 三个连接代次，活跃工作简化为布尔值，TTL 简化为到期事件。过时回收决策不能关闭已接管的连接。 | 41 |
| [BrokerQueueReservation](BrokerQueueReservation.tla) | `trackQueuedTurn/observeQueuedResponse/observeQueuedTurn` 分别跟踪逻辑消息与 RPC 尝试。 | 一个会话、两个逻辑消息标识、两个 RPC ID、三个尝试、容量为二。验证失败和回滚的归属、RPC ID 复用、已接受任务的订阅保留和有界性。 | 43,058 |
| [ThreadGoalHost](ThreadGoalHost.tla) | iOS 的 `refreshSelectedThreadGoal`、`clearSelectedThreadGoal`、`setThreadGoal` 及主机设置提交。 | 两个主机、两个会话、两个并行请求槽、两次代次变更及一次同代重置。验证结果与错误来源、注册表、忙碌状态及公平调度下的请求结束。 | 105,408 |
| [ActivityDelivery](ActivityDelivery.tla) | `LiveActivityEngine.emitLocked/complete/RemoveDevice`，一份设备身份上的不同登记对象。 | 一个设备、三个登记代次、每代最多两个在途 Provider 调用。验证注册归属、投递串行和失败退避的归属。 | 36 |
| [ActivityTurnIdentity](ActivityTurnIdentity.tla) | `observeLiveActivityNotification` 将回合标识传给 `activityTracker.TurnStarted/TurnEnded`。 | 一个运行时、一个会话、三个可识别回合。已退役回合不会因迟到的启动事件重新活跃，旧终态不终止当前回合。 | 37 |
| [ActivityTicketRotation](ActivityTicketRotation.tla) | 同一设备更新票据更换后，`complete` 对照当前票据并重新协调。 | 两个更新票据，一个在途投递。替换后的票据有自己的退避状态。 | 16 |
| [PushDrain](PushDrain.tla) | `Manager.Decide/Dispatch/Close` 的完成通知、接纳与排空。 | 两项投递。关闭结束时没有未完成的通知。 | 22 |
| [TailcatForwarder](TailcatForwarder.tla) | `proxy/recoverClient/rebuildClient/Close` 的旧引擎退役、新引擎发布、连接转发和停机。 | 两个 TCP 连接，三个引擎代次。已开始的流不会重新发送，迟到拨号不能发布，按关闭回调最终返回的假设验证停机。 | 455 |
| [SetupPublication](SetupPublication.tla) | `proposal.commit` 和 `inspectPublication` 的日志、伴随文件、配置提交与恢复。 | 分别检查首次安装和已有配置，各只有一个协作写入者，崩溃点位于阶段边界。已提交配置须有相应的伴随文件，重试须保留原提案身份。 | 23 / 18 |

这些配置合计检查 149,114 个不同状态，各自的待探索队列归零。共检查十个通过配置和十一个预期失败配置。TLC 使用同一版本和输入可复现状态数。不同模型之间的状态数可以相加作为本轮检查量，各模型的边界不能互换。

## 反例与实现回归

| 反例 | 代码对应与回归 |
| --- | --- |
| 连接离开后作出回收决定，替代连接先完成接管，然后被此前的决定关闭。 | 在同一把锁内判断并标记 broker 关闭，在锁外清理资源。回收跳过正在接管的连接。Go `TestCodexGatewayBrokerSweepPreservesPendingTakeover`。 |
| 同一会话的后一次入队失败清除了前一次已接受的保活记录。 | 按逻辑消息保留订阅，按 RPC 尝试结算回执与回滚，回合开始时转交订阅。Go `TestBrokerLaterQueueRejectionKeepsEarlierAcceptedMessage` 和 `TestBrokerQueueOverflowReleasesUnforwardedRPCID`。 |
| 主机切换、同代重置、相同设置重提交之后旧目标请求仍可回写或影响加载指示。并行请求之一完成也可能提前清掉加载指示。 | 请求 UUID 与 HostScope 共同确认完成归属，重置退役所有旧请求。iOS `ThreadGoalCapabilityTests` 覆盖旧成功、旧失败、切回旧主机、同代重置、重复提交及并行等待。 |
| 一个设备重新登记，原投递的回执改动了新登记的在途状态。旧更新票据失败还会让其替代票据退避。 | 回执先检查登记对象，更新和结束投递还检查票据归属。Go `TestLiveActivityOldDeliveryDoesNotReleaseNewRegistration`、`TestLiveActivityOldTicketFailureDoesNotBackoffReplacement`。 |
| 上一轮迟到的回合事件使已完成的轮次重新活跃，或提前结束当前轮次。 | 同一运行时与会话保留最近 16 个退役回合标识。明确携带回合标识的事件需要匹配当前回合或满足新回合规则。Go `TestLiveActivityKeepsTurnIdentityAcrossConnections`。 |
| 锁屏审批完成通知绕过排空，关闭后仍可收尾。 | 所有审批完成广播进入统一投递队列并由关闭等待。Go `TestManagerCloseDrainsResolvedApprovalDelivery`。 |

Tailcat 活性检查假设底层关闭完成回调最终返回。目标请求活性检查采用弱公平性，假设一直可完成的请求最终返回。TLC 在其余模型中检查安全性。业务层的重试时钟、文件系统语义、APNs 实际交付、第三方 Runtime 以及不同模型间的交错仍需独立验证。

生产网关沿用每个 broker 256 的预算，分别约束等待开始的逻辑消息和等待回复的 RPC 尝试。达到上限时，新提交在写入上游前收到普通 JSON-RPC 错误。已开始后再次使用同一消息 ID 时，上游决定去重，broker 保守保留新登记。网络写入失败仍需要客户端查询队列与历史以确认结果。队列模型中的回收只表示空闲回收，另外存在 TTL 和容量驱逐策略。

锁屏回合模型只比较可识别的回合标识。没有标识的线程状态和审批通知仍使用原逻辑。首次观测到的回合没有可供比较的顺序，缓存回收与进程重启也会结束本地去重范围。
