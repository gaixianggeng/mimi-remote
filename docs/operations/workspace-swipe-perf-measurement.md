# 工作区横向切换性能测量与基线采集说明（PR-1）

本文档说明 Mimi Remote iOS 工作区横向分页切换的观测埋点、离线测试夹具、运行入口及基线回填表。**PR-1 仅引入观测代码与离线测试，不改变任何业务交互、动画、请求时机、缓存策略、取消语义或文案。**

## 1. 两条测量路径与唯一设备口径

| 维度 | 路径一：固定模拟器离线回归（Debug） | 路径二：真机性能基线（Release / Profile） |
| --- | --- | --- |
| **目标设备** | 严格固定 **`iPad Pro 13-inch (M5)` Simulator**（设备忙时等待租约，禁止回退其他机型；显式 iPhone 布局兼容按需用 `iPhone 17 Pro`） | 可达 iOS / iPadOS 真机：**120Hz ProMotion 真机（A–C 组）为必测回填项**；**60Hz 真机（D 组 / D1）为可选补测**（无可用 60Hz 真机时在状态栏标注「未测（无 60Hz 设备）」，不阻塞门禁） |
| **构建与 Scheme** | 单测：`MimiRemote`（Debug）；UI 性能测试：`MimiRemotePhysicalUITests`（Debug） | `Release` / `Profile`（`-O`） |
| **数据夹具** | `#if DEBUG` 离线可控夹具（`--debug-seed-perf-workspace-ui`，12 个工作区；每工作区、每运行时默认 30 条根会话；子会话前缀默认关闭，需另加 `--debug-perf-child-dense` 或 `MIMI_DEBUG_PERF_CHILD_DENSE`；含可控分页响应与连续事件流，不连外网） | 可复跑受控测试主机（非生产目录，12 工作区 × 30 会话，含子会话、多运行时、1 个非 Git 目录，每轮前复位） |
| **采集职责** | 断言实际切页数、每轮复位、body 与分层网络/取消事件计数、signpost 配对、滚动帧/hitch（含 Debug `CADisplayLink` 采样）与结构回归 | 权威采集 HTR、帧耗时（Commit vs Render/GPU）、CPU、唤醒频次、Energy Impact（拔充电线）、热状态、实际 RPC 与 Offscreen Yellow |

> **收益对比口径**：所有行为优化 PR 均受 PR-1 必测基线门槛约束。**单个 PR 的收益用该 PR 的直接前后版本衡量，`PR-1` 基线用于观察累计变化。**

## 2. Signpost 清单与开关门控

实现位于 `ios/MimiRemote/Sources/Core/Diagnostics/WorkspaceSwipeSignpost.swift`（`OSSignposter`，`category: "WorkspaceSwipe"`）。所有并发重叠 interval 均通过 `signposter.makeSignpostID()` 分配独立配对 ID，并通过原子 `claimEnd()` 保证重复 `end` 为幂等 no-op。非 `DEBUG` 构建中工作区标识均以 `privacy: .private` 输出。

### 2.1 关闭时近零开销门控

- **普通 Release（未定义 `DEBUG` 与 `MIMI_PERF_SIGNPOST`）**：
  - 不编译 **Debug 计数器**的内存存储及其 `OSAllocatedUnfairLock`；`isHighFrequencyEnabled` 与 `isCountersEnabled` 为编译期 `false`。普通 Release 仍保留低频 signpost，以及拖动追踪器用于配对清理的 `OSAllocatedUnfairLock`（`cleanupState`），因此这里说的是不编译 Debug 计数器的锁，不是所有锁。
  - 高频埋点（`workspace_pager_geometry_tick`、`workspace_root_body`、`harness_poll_wakeup`）及分页几何回调中对 `dragSignpostTracker.recordGeometryChanged` 的调用全部编译剔除。
  - 低频入口仅检查 `signposter.isEnabled`；Instruments 未挂载时**不取锁、不拼接元数据字符串、不分配 token**。
- **Release + `MIMI_PERF_SIGNPOST`（真机 Profile）**：仅保留轻量高频开关，不编译 Debug 计数器存储与锁。
- **运行时开关**：
  - `--debug-perf-signpost` / `MIMI_PERF_SIGNPOST=1`（开启高频埋点）；`--debug-perf-signpost-off` / `MIMI_PERF_SIGNPOST=0`（关闭，供自身开销 A/B 对照）
  - `--debug-perf-counters` / `MIMI_PERF_COUNTERS=1`（仅 `DEBUG`，开启内存计数器快照）；`--debug-perf-counters-off` / `MIMI_PERF_COUNTERS=0`（关闭）
  - 启用 `--debug-seed-perf-workspace-ui` 时默认同时开启两者（除非显式传入 `*-off`）。

### 2.2 15 个 Signpost 名称与网络/取消事件口径

| Signpost 名称 | 类型 | 埋点位置（相对路径） | 说明 |
| --- | --- | --- | --- |
| `workspace_page_action` | Interval（独立 ID） | `WorkspaceSwipeSignpost.beginPageAction` / `endPageAction` / `withPageAction` 与 `DebugWorkspacePerfFixture` 分动作探针 | `action=first_enter\|single_swipe\|continuous_swipe\|idle_hold`, `pageState`, `bgStream`, `harness`。**注：该 API 尚未接入生产业务路径，当前仅 `#if DEBUG` 夹具与测试调用；真机路径的自动动作标注需后续 PR 按需接入。** |
| `workspace_pager_drag` | Interval（独立 ID） | `WorkspaceRootView.swift`（`onScrollPhaseChange` / `onDisappear`）+ `WorkspacePagerDragSignpostTracker` | `.tracking`/`.interacting` 开始，`.idle` 或离开结束；松手减速缺 `.idle` `600ms` 收口，手指静止看门狗为 `8s` 极端兜底（详见 §2.3） |
| `workspace_pager_geometry_tick` | Event（高频门控） | `WorkspaceStripPresentation.swift` | 实际写入 `pagePosition` 时 |
| `workspace_selection_commit` | Event | `WorkspaceRootView.swift`（`onChange(of: selectedWorkspaceID)`） | `prevID`, `nextID`, `source=swipe\|tap\|restore`, `scrollPhase` |
| `workspace_root_body` | Interval（高频门控，独立 ID） | `WorkspaceRootView.swift`（`body`） | `projectCount`, `isAll` |
| `workspace_detail_projection` | Interval（独立 ID） | `WorkspaceRootView.swift`（单运行时）、`WorkspaceDetailView.swift`（全部模式） | `workspaceID`, `mode`, `rawCount`, `visibleCount` |
| `workspace_detail_grouping` | Interval（独立 ID） | `WorkspaceDetailView.swift` | `count`, `sections` |
| `workspace_session_refresh_logical` | Interval（独立 ID） | `WorkspaceRootView.swift`、`WorkspaceMergedSessionCoordinator.swift` | **第 1 层：逻辑刷新**；`outcome=ok\|partial\|failed\|cancelled\|skipped\|superseded`（「全部」模式按波次真实成败与取消/换代原因区分） |
| `workspace_session_refresh_attempt` | Interval / Event（独立 ID） | `WorkspaceMergedSessionCoordinator.swift`（`pumpPages`）、`SessionStoreWorkspaceRuntimePagination.swift`、`SessionStoreHistory.swift` | **第 2 层：请求尝试、重试上下文与复用命中**（`shared_inflight` / `larger_inflight` 在**加入共享请求 `await` 之前**即记录；`cache` / `stale_cache`），**不计入实发 RPC** |
| `workspace_session_rpc` | Interval（独立 ID） | `CodexAppServerTransport.swift`（`encoder.encode` 成功之后、`transport.send` 调用点）、`HarnessTransport.swift`（`session.data(for:)`）、离线夹具 `DebugWorkspacePerfAPIClient` | **第 3 层：真实发送点实发 RPC**（编码失败不计入；后台全局/重授权/搜索均带真实 `runtime` 与跨批次 `pageIndex`；单运行时「显示更多」与「全部」模式续页均在**同页重试时不递增页索引**；`outcome=ok\|local_wait_cancelled\|transport_cancelled\|rate_limited\|err`） |
| `workspace_session_cancel` | Event | `WorkspaceRootView.swift`、`WorkspaceSessionPresentation.swift`、`WorkspaceMergedSessionCoordinator.swift`、`SessionStoreHistory.swift`、`CodexAppServerTransport.swift`、`HarnessTransport.swift` | **三类取消事件数（非去重任务数）**：`layer=page_task`（owner/协调器取消及下游发送前/响应后取消检查 `cancelled_before_send`/`cancelled_after_response`）、`layer=local_wait`（Codex `cancelPendingRequest` 仅移除本地 pending 并恢复等待者，未中止底层发送）、`layer=transport`（真正中止底层传输） |
| `workspace_session_rpc_final` | Event（复用原 RPC 区间的 signpost ID） | `CodexAppServerTransport.swift`、`WorkspaceSwipeSignpost.swift` | Codex 连接先收口且断连错误非取消时，`workspace_session_rpc` 区间会立即以 `outcome=pending_send_result` 结束；待 `transport.send` 返回或抛错后，用本事件补记最终结果（`outcome=err` / `transport_cancelled`），可在 Instruments 中按 signpost ID 与原 RPC 区间及随后的 `workspace_session_cancel` 关联 |
| `workspace_git_summary_batch` | Interval（独立 ID） | `WorkspaceGitStore.swift` | `inputCount`, `dedupedCount`, `fetchedCount`, `skippedTTLCount`, `force` |
| `session_store_index_rebuild` | Interval（独立 ID） | `SessionStoreHistory.swift`（`rebuildSessionIndexes`） | `sessionCount`, `trigger` |
| `harness_poll_wakeup` | Event（高频门控） | `HarnessSessionWebSocketClient.swift`、`HarnessHostEventObserver.swift` | `stream=follow_batch\|follow_next\|events` |

### 2.3 观测口径与已知限制

- **取消计数为「取消事件数」（非去重任务数）**：快照中的 `cancelPageTaskCount`（别名 `cancelPageTaskEventCount`）、`cancelLocalWaitCount`（别名 `cancelLocalWaitEventCount`）与 `cancelTransportCount`（别名 `cancelTransportEventCount`）统计的是 `workspace_session_cancel` **事件发生次数**。同一被取消任务在 owner 取消时记 1 次，下游分页循环在发送前或收到响应后观察到 `Task.isCancelled` 时可能再记 1 次（无跨层任务 ID 去重），因此 `page_task` 事件数可能大于被取消的任务个数；做前后版本对比时须按同口径比较事件数。
- **传输取消（`layer=transport`）口径：按 RPC 区间的首次终态归因计数（口径 A，所有者决定）**：`cancelTransportCount` 统计的是「该 RPC 区间以传输取消作为首次终态」的次数。若 Codex `cancelPendingRequest` 已先按 `local_wait` 收口并结束该 RPC 区间，之后底层 `transport.send` 再抛出明确取消（如 `URLError(.cancelled)`），不再补记 `transport` 取消事件，`cancelTransportCount` 保持不变（既有单测断言 `cancelTransportCount == 0`）。此时该次底层传输中止不会出现在 `transport` 计数中，比较切页时的传输中止次数时需注意。
- **拖动看门狗 `8s` 拆分说明**：`WorkspacePagerDragSignpostTracker` 在 `.tracking` / `.interacting` 相位保留 `8s` 静止兜底看门狗（松手 `.decelerating` / `.animating` 为 `600ms`）。若用户手指按住静止超过 `8s` 后再继续拖动，首段 `workspace_pager_drag` interval 会在第 `8s` 被兜底结束，在 Debug 或启用 `MIMI_PERF_SIGNPOST` 的构建中，恢复移动时会由几何回调补开一个新的独立 `workspace_pager_drag` interval（两段均严格成对结束）；几何回调本身在所有构建中都会执行并更新分页位置，只是其中对 `dragSignpostTracker.recordGeometryChanged` 的调用在普通 Release 被编译剔除，同一相位内恢复移动时不会立即补开，要等下一次滚动相位变化才可能开始新段。超长停顿手势可能被拆成两段，基线对比时需注意。
- **分页页索引口径**：
  - 单运行时「显示更多」通过 `WorkspaceRuntimeSessionPageState.observedNextPageIndex`（仅观测字段，不参与业务判等）传递起始页索引，接续 `SessionsPage.observedAdvancedPageCount` 带回的**实际推进远端页数**（同批补多页时连续递增；先推进再遇 `.samePageRetry` 时保留已推进页数、重试页不递增；原始单页响应为 `nil` 时回退按 `listMeta` 推导）。
  - 「全部」模式通过 `WorkspaceMergedSessionEngine.StreamState.observedPageIndex`（仅观测字段，保留业务 `rpcCount` 原语义）传递页索引，`.advance`（及推进游标的 `.unverifiedGlobalDisposition`）递增，`.samePageRetry` 不递增。
- **`workspace_page_action` 覆盖范围**：`withPageAction` / `beginPageAction` / `endPageAction` 当前尚未接入生产路径，仅由 `#if DEBUG` 离线夹具与测试使用；真机采集需后续 PR 接入或直接在 Instruments 中以 `workspace_pager_drag`、`workspace_selection_commit`、`workspace_session_refresh_logical` 划分窗口。

## 3. `#if DEBUG` 离线可控夹具参数

`--debug-seed-perf-workspace-ui` 挂载 `DebugWorkspacePerfFixtureView`（通过 `VStack(spacing: 0)` 包裹真实 `UnifiedWorkbenchShell` 与独立居中底栏探针条，不与侧栏交互式玻璃胶囊或 `+` 按钮重叠），注入合成的 12 个工作区；每工作区、每运行时默认 30 条根会话（默认热页初始预填 12 × 2 × 30 + 1 = 721 条，冷页初始只有后台流式夹具会话、随后按需加载；热页预填始终关闭子会话前缀；第 12 个工作区固定为非 Git 目录），通过 `DebugWorkspacePerfAPIClient` 与 `DebugWorkspacePerfEventStreamDriver` 提供**可控分页响应**与**连续事件流**（不连外部网络）：

- `-workspace.defaultShowAllRuntimes 1|0`：控制界面单运行时 / 「全部」浏览模式（`UserDefaults` volatile `NSArgumentDomain`，不污染持久偏好）
- `-workspace.enabledRuntimes codex,claude,deepseek` / `-workspace.preferredRuntime codex`：指定启用与首选运行时
- `--debug-perf-page-state=cold|warm`：冷页或热页预填充（默认 `cold`）
- `--debug-perf-page-delay-ms=<ms>`：模拟分页网络往返延迟（默认 `35`）
- `--debug-perf-page-size=<n>`：单页条数，驱动 opaque cursor 翻页（默认 `15`）
- `--debug-perf-child-dense`：首页前置子 Agent 会话，强制触发多页补齐循环
- `--debug-perf-rate-limit-once`：首个冷页 `codex` 请求注入一次瞬态 `-32080`，覆盖重试上下文
- `--debug-perf-bg-stream` / `--debug-perf-bg-stream-interval-ms=<ms>`：持续向 `SessionStore.applyRuntimeEvent` 注入 `assistantDelta` 与 `.processItemCompleted`（思考摘要）
- `--debug-perf-harness` / `--debug-perf-harness-interval-ms=<ms>`：启用 `deepseek` 可用性并模拟 `harness_poll_wakeup(stream=events)`
- `--debug-perf-auto-first-enter-action`：在夹具初始化时自动开启 `workspace_page_action(action=first_enter)`，用于完整覆盖冷启动首次进入

探针条提供 4 个分动作开启按钮（`perf.fixture.actionBegin.firstEnter`、`singleSwipe`、`continuousSwipe`、`idleHold`）、统一结束按钮（`perf.fixture.actionEnd`），以及仅用于高频对照窗口的 `CADisplayLink` 帧间隔采样启停按钮（`perf.fixture.frameSampleStart` / `frameSampleStop`，输出至独立无障碍节点 `perf.fixture.frameMetrics`，不受 `--debug-perf-counters-off` 影响）。

## 4. 运行命令与用例清单（固定 `iPad Pro 13-inch (M5)`）

诊断单元测试位于两个整类：`MimiRemoteTests/WorkspaceSwipePerfDiagnosticsTests` 与归因用例类 `MimiRemoteTests/WorkspaceSwipePerfAttributionTests`（均已登记在 `scripts/test-workspace-swipe-perf.sh` 与 `scripts/test-conversation-regressions.sh`；直接依赖 `#if DEBUG` 夹具与内存计数器的用例受 `#if DEBUG` 保护，Release 编译测试 target 不缺类型）。

UI 性能测试位于 `MimiRemoteUITests/WorkspaceSwipePerformanceUITests`（每个测试方法最多记录 1 组 XCTest metrics；计时用例均使用 `invocationOptions = [.manuallyStart, .manuallyStop]`）：

- `testFirstEnterWorkspacesCold`（首次进入 · 冷页，`action=first_enter`，在 `stopMeasuring()` 之前完成 `actionEnd` 以保证完整配对落入 `XCTOSSignpostMetric` 采样窗口）
- `testSingleSwipeSingleRuntimeCold` / `testSingleSwipeSingleRuntimeWarm`（单运行时单滑 · 冷/热，`action=single_swipe`；仅手势在计时窗口内）
- `testSingleSwipeAllModeCold` / `testSingleSwipeAllModeWarm`（「全部」模式单滑 · 冷/热，`action=single_swipe`；仅手势在计时窗口内）
- `testContinuousSwipeSingleRuntimeQuiet`（E1：单运行时连滑 · 静息，`action=continuous_swipe`）
- `testContinuousSwipeSingleRuntimeBackgroundStreaming`（E3：单运行时连滑 · 后台连续事件流，同口径 XCTest 计时，`action=continuous_swipe`）
- `testContinuousSwipeAllModeQuiet`（E2：「全部」模式连滑 · 静息，`action=continuous_swipe`）
- `testIdleHoldWithHarnessToggle`（E1/E3：静置窗口 · Harness 关 vs 开，`action=idle_hold`）
- `testChipTapImmediateSelection`（点击胶囊立即切换回归守门）
- `testSignpostHighFrequencyOverheadOff` / `testSignpostHighFrequencyOverheadOn`（高频埋点 A/B 对照：两边均传 `--debug-perf-counters-off` 关闭 Debug 计数器，采集 `XCTClockMetric`、`XCTOSSignpostMetric.scrollingAndDecelerationMetric`、iOS 26+ `XCTHitchMetric` 与 `#if DEBUG` `CADisplayLink` 数值型帧间隔 / hitch 统计）

```bash
# 仅构建测试产物
bash ./scripts/ios-dev.sh build-for-testing
SCHEME=MimiRemotePhysicalUITests bash ./scripts/ios-dev.sh build-for-testing

# 一键运行 PR-1 单元测试 + 全部 UI 性能测试（固定 M5，遵守租约）
bash ./scripts/test-workspace-swipe-perf.sh

# 分别运行
bash ./scripts/test-workspace-swipe-perf.sh unit
bash ./scripts/test-workspace-swipe-perf.sh ui

# 运行单个 UI 性能用例示例
bash ./scripts/test-workspace-swipe-perf.sh ui \
  -only-testing:MimiRemoteUITests/WorkspaceSwipePerformanceUITests/testSingleSwipeSingleRuntimeCold
```

滑动与首次进入类 UI 用例会将 `perf_snapshot_<场景>_exec<N>.json`、排除首轮热身后的正式采样汇总 `perf_signpost_summary_<场景>_formal.json`（高频对照为 `perf_frame_sample_*.json`、`perf_frame_metrics_*_formal.json` 与 `*_summary`）与 XCTest metrics 写入 `.xcresult` 附件，便于回填下方基线表。静置对照（`testIdleHoldWithHarnessToggle`，附件为 `perf_snapshot_idle_hold_*.json`）与点胶囊（`testChipTapImmediateSelection`，附件为 `perf_snapshot_chip_tap_immediate.json`）**只写 snapshot 附件**，不产出正式汇总（`*_formal.json`）与 XCTest metrics。

## 5. 真机 Release / Profile 采集要点

1. 使用受控测试主机（勿填写或提交真实 IP、token、本机路径或真实会话 ID）。
2. 构建 `Release` / `Profile` 配置（如需在真机 Trace 中观察高频事件，可在本地临时附加 `SWIFT_ACTIVE_COMPILATION_CONDITIONS="$(inherited) MIMI_PERF_SIGNPOST"` 并先做开启/关闭开销对照）。
3. `WorkspaceSwipeSignpost.withPageAction` / `beginPageAction` / `endPageAction` **尚未接入生产路径，当前仅 `#if DEBUG` 夹具/测试可用；真机采集的自动动作标注需后续 PR 接入**。当前真机手动采集请在 Instruments 中使用 `workspace_pager_drag`、`workspace_selection_commit` 与 `workspace_session_refresh_logical` 定位动作窗口。
4. 按需挂载以下 Instruments 模板：
   - **Animation Hitches**（拆解 `Commit` vs `Render Server / GPU`）+ *Color Offscreen-Rendered Yellow*
   - **SwiftUI**（*View Body* 与 *View Properties*）
   - **Time Profiler**（`1ms` 采样，勾选 *Record Waiting Threads*）
   - **Energy Log**（拔充电线，无线/离线 Trace，连续滑 60s + 静置 60s）
   - **Network + os_signpost**（筛选 `category == "WorkspaceSwipe"`）
5. 回填第 6 节基线表时，同步记录 iOS 版本、界面风格（`glass`/`classic`）、图标风格、Reduce Motion / Reduce Transparency 开关、总会话数 `M` 与子会话占比。

## 6. PR-1 基线回填表（对齐 PERF-PLAN-v3 §3.6）

> **XCTest 迭代与采样口径说明**：XCTest `measure(metrics:options:)` 的 `iterationCount` **不包含首轮热身迭代**，因此测试块实际执行次数与探针附件次数通常为 `iterationCount + 1`（例如 `iterationCount = 3` 实际执行 `4` 次、`iterationCount = 2` 实际执行 `3` 次），首轮热身（`exec0`）不进入 XCTest 指标。**探针附件次数 ≠ XCTest 正式采样数**；下表中的 Clock、Signpost 与帧间隔统计**只取排除首轮热身后的正式采样**。取消列统一统计**取消事件数**（非去重任务数）。
>
> **E1–E3 Signpost 耗时 P50/P95 来源与字段口径**：
> - 所有 E1–E3 用例在每轮开始均冷启动或调用 `resetCounters()` 清零（快照带递增字段 `resetSequence`），并在 `#if DEBUG` 计数器中基于同一 `begin`/`end` 配对的 `DispatchTime` 单调时钟差值记录每个已结束 interval 的毫秒耗时（**普通 Release 不编译该存储且零时钟开销**）。
> - 单轮快照附件 `perf_snapshot_<场景>_exec<N>.json`（静置单次用例为 `perf_snapshot_idle_hold_*.json`）包含 `intervalDurationsByKind.<signpost名>.{count, p50Ms, p95Ms, maxMs}`（nearest-rank 百分位，单位 `ms`）。
> - 多次迭代的 `measure` 用例另输出 `perf_signpost_summary_<场景>_formal.json`（含 `totalExecutions`、`warmupExecutionsDropped`、`formalIterationCount`、`formalExecIndices`、`perExecutionDurations` 与正式采样轮中位数 `medianIntervalDurationsByKind`），可直接排除 `exec0` 热身轮回填下表。
> - 首次进入、单滑与连滑（单运行时静息 / 后台流式 / 「全部」模式）同时注册了 `XCTOSSignpostMetric`（`workspace_pager_drag`、`workspace_detail_projection`、`workspace_session_refresh_logical`；首次进入含 `workspace_page_action` 与 `workspace_session_refresh_logical`），每个测试方法仍仅记录 1 组 metrics。
> - `workspace_selection_commit` 为瞬时 Event（无 interval 时长），选择提交关联的渲染与刷新耗时分别体现在 `workspace_root_body`、`workspace_detail_projection`、`workspace_session_refresh_logical` 与 `workspace_page_action`。

### 6.1 采集环境元数据

| 路径 | 提交 SHA | 设备 / 系统版本 | 界面风格 / 图标风格 | Reduce Motion / Transparency | 总 `sessions` 数 `M` / child 占比 |
| --- | --- | --- | --- | --- | --- |
| 模拟器 Debug（E1–E3） | `e237dc4c`（数据采集提交；其后到当前 head 只改了观测页索引、RPC 观测模式归类（后台目录索引归 `background`）、Debug 性能夹具启动判断（去掉环境变量入口）、Codex 底层传输取消与连接中止收口的观测归因、「全部」模式取消归因（`page_task` 判定与成功加单路取消记 `partial`）、单运行时刷新结果标签（校验通过后才记 `ok`）、Harness 实发计数与取消归因改按 `URLSession.data(for:)` 调用边界、Codex 连接先收口后延迟结果的 signpost 关联事件（`workspace_session_rpc_final`）、「重新加载」按钮的观测原因 `manual`（`WorkspaceRootView` / `WorkspaceDetailView` 仅改了该观测参数）、索引重建触发来源标签、普通传输取消跨计数重置的孤立计数修正、选择来源标签与高频埋点的 Debug 限定、测试与文档说明，UI 性能测试代码未变） | `iPad Pro 13-inch (M5)` Simulator / iOS 27.2 (24B5084k) | 模拟器默认设置（未调整） | 默认（未开启） | 12 个工作区；每工作区、每运行时默认 30 条根会话（离线合成夹具；热页会预填多个运行时的会话；子会话前缀默认关闭，需另加 `--debug-perf-child-dense` 才混入） |
| 真机 120Hz Release（A–B 已测；C 待补测） | `17031357`（PR #1274，已合并至 `9a032d9c`；`Release` 构建，不含 `MIMI_PERF_SIGNPOST` 高频埋点） | `iPhone 17 Pro` (120Hz ProMotion) / iOS 27.3 (24C5049d)，USB 有线 | Dark Mode + Liquid Glass / 角色 PNG 图标 | Reduce Motion 关 / Reduce Transparency 关 / 低电量模式关 | 手机端 5 个工作区（宿主机共 48 项目，启用 `codex` + `agy` 两个运行时；`claude` 与 `deepseek` Harness 关闭）；采集驱动为独立进程 XCUITest 手势驱动（录制期关闭截图稳定检测，实测驱动自身 CPU `0.08%–1.39%`） |

### 6.2 模拟器 Debug 离线回归基线（M5，E1–E3 必测回填，非真机 GPU/发热口径）

| 组别 | 负载维度 | 对应 UI 测试方法 | 正式采样 / 实际执行 | 实际切页校验 | Body 求值计数 | Clock / 帧 & Hitch 指标 | Signpost 耗时 P50/P95 | 逻辑刷新 / 复用 / 实发 RPC / **取消事件数**（`page_task`·`local_wait`·`transport`） | 内存增量 (`MB`) | 状态 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **E1** | 单运行时 · 冷 · 静息 · 首次进入 | `testFirstEnterWorkspacesCold` | `3 / 4` | 1 | 20 | Clock 11.98s；Hitch 见 6.3 | refresh 0.1/376.0；action 8714.8/8714.8 ms (P50/P95) | 3 / 0 / 2 / 2·0·0 | 75.3 | 已回填（M5 模拟器 Debug） |
| **E1** | 单运行时 · 冷 · 静息 · 单滑 | `testSingleSwipeSingleRuntimeCold` | `3 / 4` | 3 | 14 | Clock 1.84s；Scroll 1.42s；Hitch 见 6.3 | drag 1417.0/1417.0；refresh 110.1/118.5；action 6883.2/6883.2 ms (P50/P95) | 2 / 0 / 4 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E1** | 单运行时 · 热 · 静息 · 单滑 | `testSingleSwipeSingleRuntimeWarm` | `3 / 4` | 1 | 8 | Clock 1.91s；Scroll 1.42s；Hitch 见 6.3 | drag 1416.9/1416.9；action 6916.3/6916.3 ms (P50/P95) | 0 / 0 / 0 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E1** | 单运行时 · 冷 · 静息 · 连滑 5 页 | `testContinuousSwipeSingleRuntimeQuiet` | `2 / 3` | 7 | 38 | Clock 11.84s；Scroll 1.40s；Hitch 见 6.3 | drag 1433.4/1450.2；refresh 309.5/336.8；action 19449.8/19449.8 ms (P50/P95) | 6 / 0 / 12 / 0·0·0 | 13.0 | 已回填（M5 模拟器 Debug） |
| **E1** | 单运行时 · 热 · 静息 · Harness 关 | `testIdleHoldWithHarnessToggle` (`off`) | `1 / 1` | N/A | 3 | N/A（静置窗口）；Hitch 见 6.3 | action 2366.4/2366.4 ms (P50/P95) | 0 / 0 / 0 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E2** | 「全部」模式 · 冷 · 静息 · 单滑 | `testSingleSwipeAllModeCold` | `3 / 4` | 3 | 12 | Clock 1.85s；Scroll 1.42s；Hitch 见 6.3 | drag 1416.8/1416.8；refresh 211.8/211.8；action 6816.4/6816.4 ms (P50/P95) | 1 / 0 / 2 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E2** | 「全部」模式 · 热 · 静息 · 单滑 | `testSingleSwipeAllModeWarm` | `3 / 4` | 1 | 8 | Clock 1.94s；Hitch 见 6.3 | drag 1417.1/1417.1；action 6933.2/6933.2 ms (P50/P95) | 0 / 0 / 0 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E2** | 「全部」模式 · 冷 · 静息 · 连滑 5 页 | `testContinuousSwipeAllModeQuiet` | `2 / 3` | 7 | 36 | Clock 11.82s；Scroll 1.45s；Hitch 见 6.3 | drag 1433.9/1474.8；refresh 351.9/380.8；action 21124.8/21124.8 ms (P50/P95) | 5 / 0 / 10 / 0·0·0 | 27.3 | 已回填（M5 模拟器 Debug） |
| **E3** | 单运行时 · 冷 · 后台流式 · 连滑 5 页 | `testContinuousSwipeSingleRuntimeBackgroundStreaming` | `2 / 3` | 7 | 65.5 | Clock 12.10s；Scroll 1.42s；Hitch 见 6.3 | drag 1434.1/1486.0；refresh 311.4/383.3；action 22074.7/22074.7 ms (P50/P95) | 6 / 0 / 12 / 0·0·0 | 13.2 | 已回填（M5 模拟器 Debug） |
| **E3** | 单运行时 · 热 · 静息 · Harness 开 | `testIdleHoldWithHarnessToggle` (`on`) | `1 / 1` | N/A | 3 | N/A（静置窗口）；Hitch 见 6.3 | action 2366.5/2366.5 ms (P50/P95) | 0 / 0 / 0 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E4**（可选） | `iPhone 17 Pro` 紧凑 `TabView` 布局 | 点胶囊 / 横滑视觉快照 | 按需 | 按需 | 仅辅助 | 仅辅助 | 仅辅助 | 仅辅助 | N/A | 按需 |

> 回填说明：上表来自 `e237dc4c` 上一次完整 M5 模拟器 UI 运行（全部用例通过）的 `.xcresult`：只取排除首轮热身后的正式采样轮，多轮取中位数；Signpost P50/P95 取自探针快照中的 interval 耗时统计（每轮 nearest-rank，再对正式轮取中位数），其中 `action` 为整段动作窗口（含复位与等待），不代表单次切页耗时；“实际切页校验”为探针记录的选页提交次数；模拟器不产出 `XCTHitchMetric` 数值，帧 / hitch 数值见 6.3 的 `CADisplayLink` 采样。这些数字是回归基线，不代表真机 GPU / 发热结论。

### 6.3 高频埋点自身开销 A/B 对照（M5，双方均关闭 Debug 计数器 `--debug-perf-counters-off`，仅取排除首轮后的正式采样）

| 对照项 | 测试方法 | 正式样本数（XCTest / 帧） / 实际执行 | 实际切页数 | `XCTClockMetric` | `scrollingAndDecelerationMetric` | `CADisplayLink` `frameCount` | 帧间隔 P50 / P95 / Max (`ms`) | `hitchCount` (`>1.5x`) / HTR (`ms/s`) | `XCTHitchMetric`（iOS 26+） | 状态 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 高频埋点关 (`--debug-perf-signpost-off`) | `testSignpostHighFrequencyOverheadOff` | `XCTest n=2 / 帧 n=2（总执行 3）` | 4 | 9.65s（中位数，n=2） | 1.40s（中位数，n=2） | 506 | 16.7 / 60.6 / 338.4 | 69 / 327.5 | xcresult 无数值（模拟器） | 已回填（M5 模拟器 Debug） |
| 高频埋点开 (`--debug-perf-signpost`) | `testSignpostHighFrequencyOverheadOn` | `XCTest n=2 / 帧 n=2（总执行 3）` | 4 | 9.67s（中位数，n=2） | 1.40s（中位数，n=2） | 509.5 | 16.7 / 60.9 / 321.7 | 68.5 / 332.3 | xcresult 无数值（模拟器） | 已回填（M5 模拟器 Debug） |

> 6.3 说明：样本数已按 XCTest 指标与 `CADisplayLink` 帧附件分开标注（「总执行 3」含首轮热身）。本表来自 `e237dc4c` 上的一次完整运行，开 / 关两侧 XCTest 与帧附件均为 2 个正式样本（取中位数）；此前一次运行中开启侧只产出 1 个 XCTest Clock / 滚动时长样本（11.8077s / 1.3997s），说明模拟器上 XCTest 样本数可能波动。模拟器上 Clock 与 hitch 的轮间波动很大，这组数字只证明对照流程可产出数值型帧指标，**不能据此判断高频埋点的开销大小**；开销结论需真机多轮采集。

### 6.4 真机 Release / Profile 基线（A–C 组 120Hz 必测，当前状态：A–B 组已回填，C 组待配置 Harness 后补测）

| 组别与设备 | 模式 / 负载维度（冷热 · 流式 · Harness） | 动作类型 | HTR (`ms/s`) | 帧耗时 P50/P95/Max (`ms`) | Commit / GPU 归因 | Main / Proc CPU % | Energy / 热态 | 逻辑刷新 / 复用 / 实发 RPC / **取消事件数**（`page_task`·`local_wait`·`transport`） | 内存增量 (`MB`) | 状态 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **A1-all** 真机 120Hz | 「全部」模式（默认） · 冷页 · 静息 · Harness 关 | 首次进入（`restore=1`） | 78.93（全程） | 16.63 / 116.69 / 400.06 | Commit **67.8%**（P95 361.8ms）/ Render 23.1% / GPU 9.1%（offscreen `143/143` 帧，avg 27.2，**max 73**） | 22.5% / 24.5% | Nominal（USB 供电，未测拔线 Energy） | 1 / 0 / 9 / 0·0·0（含 Git batch 880.8ms, fetched=5） | N/A（未挂 Allocations） | 已回填（120Hz Release） |
| **A2** 真机 120Hz | 单运行时（Codex） · 冷页 · 静息 · Harness 关 | 单页滑 1 次 + 连滑 10 页（实切 **13** 页） | **963.16**（拖动）/ 243.77（全程） | 25.01 / 50.02 / 225.04（100% >8.33ms） | Commit **57.7%**（P95 82.8ms）/ Render 23.5% / GPU 18.8%（offscreen `432/432` 帧，avg 39.6，**max 57**） | 13.6% / 14.5%（拖动 **44.1% / 45.4%**） | Nominal（USB） | 3 / 0 / 7 / 0·0·0 | N/A | 已回填（120Hz Release） |
| **A3** 真机 120Hz | 单运行时（Codex） · 热页 · 静息 · Harness 关 | 单页滑 1 次 + 连滑 10 页（实切 **11** 页） | **338.52**（拖动）/ 95.13（全程） | 25.01 / 41.67 / 150.03（100% >8.33ms） | Commit **49.5%**（P95 22.4ms）/ **Render 29.4%（P95 9.42ms）** / GPU 21.1%（offscreen `598/598` 帧，avg 36.2，**max 58**） | 16.7% / 17.2%（拖动 **60.3% / 61.7%**） | Nominal（USB） | 0 / 0 / 1 / 0·0·0 | N/A | 已回填（120Hz Release） |
| **A4** 真机 120Hz | 单运行时（Codex） · 静息 · Harness 关 | 静置 60s（零操作，驱动 CPU 0.08%） | 0.00（全程） | 16.63 / 33.34 / 75.08 | Render 88.6% / GPU 11.4%（offscreen avg 8.4） | **3.91% / 5.00%** | Nominal（USB） | 0 / 0 / 1 / 0·0·0（入站 162.7 KB） | N/A | 已回填（120Hz Release） |
| **B1** 真机 120Hz | 「全部」模式（Codex+Agy） · 冷页 · 静息 · Harness 关 | 单页滑 1 次 + 连滑 10 页（实切 **13** 页） | **948.04**（拖动）/ 263.92（全程） | 25.01 / 79.18 / 250.05（94.7% >16.67ms） | Commit **66.5%**（P95 103.1ms）/ Render 17.9% / GPU 15.6%（offscreen `377/377` 帧，avg 42.2，**max 52**） | 25.2% / 26.7%（拖动 **69.4% / 71.5%**） | Nominal（USB） | 4 / 0 / 13 / 0·0·0 | N/A | 已回填（120Hz Release） |
| **B2** 真机 120Hz | 「全部」模式（Codex+Agy） · 热页 · 静息 · Harness 关 | 单页滑 1 次 + 连滑 10 页（实切 **11** 页） | **404.60**（拖动）/ 107.13（全程） | 25.01 / 50.02 / 141.69（94.7% >16.67ms） | Commit **59.7%**（P95 97.3ms）/ Render 21.8%（P95 9.44ms）/ GPU 18.4%（offscreen `432/432` 帧，avg 41.6，**max 52**） | 20.0% / 21.4%（拖动 **63.1% / 64.7%**） | Nominal（USB） | 0 / 0 / 5 / 0·0·0 | N/A | 已回填（120Hz Release） |
| **C1** 真机 120Hz | 单运行时 · 热页 · 静息 · **Harness 开** | 静置 60s / 连滑 10 页 | 待补测 | 待补测 | 待补测 | 待补测 | 待补测 | 待补测 | 待补测 | 待配置 DeepSeek Harness 后补测 |
| **C2** 真机 120Hz | 单运行时 · 热页 · **后台流式** · Harness 开 | 连滑 10 页 | 待补测 | 待补测 | 待补测 | 待补测 | 待补测 | 待补测 | 待补测 | 待配置 DeepSeek Harness 后补测 |
| **C3** 真机 120Hz | 「全部」模式 · 冷页 · **后台流式** · Harness 开 | 连滑 10 页 | 待补测 | 待补测 | 待补测 | 待补测 | 待补测 | 待补测 | 待补测 | 待配置 DeepSeek Harness 后补测 |
| **D1（可选）** 真机 60Hz | 单运行时 · 冷/热页 · 静息 · Harness 关 | 首次进入 / 连滑 10 页 | N/A | N/A | N/A | N/A | N/A | N/A | N/A | 未测（无 60Hz 设备） |

> **6.4 真机采集口径与热点归因摘要（`Animation Hitches` + `Time Profiler 1ms` + `os_signpost` + `Network` + `Thermal State` 及 `A3-swiftui` 专项）**：
> - **A1-all 说明**：被测设备默认开启 `workspace.defaultShowAllRuntimes`，冷启首次进入工作区 Tab 处于「全部」模式（`A1-all`）；期间产生 `27` 次 `>33ms` 潜在挂起（max `509.75ms`，总计 `3,193ms`）、`1` 次 `workspace_git_summary_batch`（`880.77ms`, `fetched=5`）与 `8` 次 `session_store_index_rebuild`。
> - **双主因卡顿（Commit 失效风暴 + 离屏渲染爆表）**：
>   - **主线程 Commit / AttributeGraph**：在 `A2`/`A3`/`B1`/`B2` 中 Commit 占帧管线 `49.5%–66.5%`；23s 滑动期间 `AG::Graph::UpdateStack::update` + `propagate_dirty` + `Subgraph::update` 独占 `461–1,048ms`；伴随 `12–40` 次 `>33ms` 潜在挂起（`B1` 峰值 `217.1ms`）。
>   - **Render Server / GPU 离屏**：所有滑动帧 `100%` 存在离屏 pass（均值 `36.2–42.2`、峰值 `52–58`，`A1-all` 峰值 `73`）；在零逻辑刷新的纯热页 `A3` 中，Render Server + GPU 合计占 `50.5%`（Render Server 单独 P95 `9.42ms` 已超过 120Hz `8.33ms` 帧预算），Instruments 直接报告 `Potentially expensive render, 39 offscreen passes`。
> - **后台「会话」Tab 连带重绘与 `SwiftUI` View Body（`A3-swiftui` 20s 专项）**：
>   - `A3-swiftui` 20s 内累计产生 `32,343` 次 SwiftUI 视图更新（`24,487` 次 Update + `3,868` 次 Creation + `3,988` 次 Skipped），`root-causes` 因果链指向 `UnifiedWorkbenchShell` → `AnyViewChild<WorkspaceWorkbenchRootView>` → `WorkspaceRootView` → `ScrollTransitionModifier` / `GeometryReader`。
>   - 业务侧高频更新包括 `SessionHierarchyForEach`（277 Update / 7 Creation）、`WorkspaceRuntimePopoverPicker`（257 Update / 6 Creation）、`WorkspaceDetailView`（187 Update）、`SessionActionsContextMenuModifier`（97 Update / 52 Creation）、`SessionActionSheetsModifier`（69 Creation）、`SessionIndexRow`（69 Creation）。
>   - Time Profiler 主线程 Top App 符号在全部场景稳定集中在：`SessionHierarchyForEach.body`（`123–434ms`）、`SessionListView.sessionRows`（`95–348ms`）、`L10n.text(_:)`（`152–300ms`）、`WorkspaceProjectChip.body`（`109–202ms`）、`WorkspaceMergedDetailPageView.body` / `WorkspaceMergedSessionCoordinator.projection`（`121–186ms`）、`AgentSession.__derived_struct_equals`（`71–239ms`）；单次 23s 滑动内 `workspace_detail_projection` 触发 `313–623` 次、`workspace_detail_grouping` 触发 `252–464` 次。
> - **拖动中切页回写与冷热差**：`A2`/`A3`/`B1`/`B2` 共 `48` 次 `workspace_selection_commit` 全部发生在 `scrollPhase=interacting`；冷页拖动 HTR（`948–963 ms/s`）为热页（`338–405 ms/s`）的 `2.4–2.8×`。
> - **静置底噪（`A4` 60s）**：无操作且关闭 Harness 时整进程 CPU `5.00%`（主线程 `3.91%`），仍出现 `24` 次 `>33ms` 潜在挂起（max `123.76ms`，总计 `2,152ms`），主线程主要消耗在 `SessionStore.performSessionLibraryIndexRefresh`（`166ms`）引发的 `SessionHierarchyForEach` / `SessionListView`（`285ms`）与 `L10n.text(_:)`（`164ms`）重算。
> - **待补测项**：`C1–C3` 需配置测试主机的 DeepSeek Harness（`base_url` 与 `token_file`）后补录；拔充电线无线 `Energy Log` 与 `Allocations` 内存增量按需专项补采。
