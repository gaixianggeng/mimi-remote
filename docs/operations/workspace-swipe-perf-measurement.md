# 工作区横向切换性能测量与基线采集说明（PR-1）

本文档说明 Mimi Remote iOS 工作区横向分页切换的观测埋点、离线测试夹具、运行入口及基线回填表。**PR-1 仅引入观测代码与离线测试，不改变任何业务交互、动画、请求时机、缓存策略、取消语义或文案。**

## 1. 两条测量路径与唯一设备口径

| 维度 | 路径一：固定模拟器离线回归（Debug） | 路径二：真机性能基线（Release / Profile） |
| --- | --- | --- |
| **目标设备** | 严格固定 **`iPad Pro 13-inch (M5)` Simulator**（设备忙时等待租约，禁止回退其他机型；显式 iPhone 布局兼容按需用 `iPhone 17 Pro`） | 可达 iOS / iPadOS 真机：**120Hz ProMotion 真机（A–C 组）为必测回填项**；**60Hz 真机（D 组 / D1）为可选补测**（无可用 60Hz 真机时在状态栏标注「未测（无 60Hz 设备）」，不阻塞门禁） |
| **构建与 Scheme** | 单测：`MimiRemote`（Debug）；UI 性能测试：`MimiRemotePhysicalUITests`（Debug） | `Release` / `Profile`（`-O`） |
| **数据夹具** | `#if DEBUG` 离线可控夹具（`--debug-seed-perf-workspace-ui`，12 工作区 × 30 会话，含可控分页响应与连续事件流，不连外网） | 可复跑受控测试主机（非生产目录，12 工作区 × 30 会话，含子会话、多运行时、1 个非 Git 目录，每轮前复位） |
| **采集职责** | 断言实际切页数、每轮复位、body 与分层网络/取消计数、signpost 配对、滚动帧/hitch 与结构回归 | 权威采集 HTR、帧耗时（Commit vs Render/GPU）、CPU、唤醒频次、Energy Impact（拔充电线）、热状态、实际 RPC 与 Offscreen Yellow |

> **收益对比口径**：所有行为优化 PR 均受 PR-1 必测基线门槛约束。**单个 PR 的收益用该 PR 的直接前后版本衡量，`PR-1` 基线用于观察累计变化。**

## 2. Signpost 清单与开关门控

实现位于 `ios/MimiRemote/Sources/Core/Diagnostics/WorkspaceSwipeSignpost.swift`（`OSSignposter`，`category: "WorkspaceSwipe"`）。所有并发重叠 interval 均通过 `signposter.makeSignpostID()` 分配独立配对 ID，并通过原子 `claimEnd()` 保证重复 `end` 为幂等 no-op。非 `DEBUG` 构建中工作区标识均以 `privacy: .private` 输出。

### 2.1 关闭时近零开销门控

- **普通 Release（未定义 `DEBUG` 与 `MIMI_PERF_SIGNPOST`）**：
  - 不编译内存计数器存储与 `OSAllocatedUnfairLock`；`isHighFrequencyEnabled` 与 `isCountersEnabled` 为编译期 `false`。
  - 高频埋点（`workspace_pager_geometry_tick`、`workspace_root_body`、`harness_poll_wakeup`）及分页几何回调中对 `dragSignpostTracker.recordGeometryChanged` 的调用全部编译剔除。
  - 低频入口仅检查 `signposter.isEnabled`；Instruments 未挂载时**不取锁、不拼接元数据字符串、不分配 token**。
- **Release + `MIMI_PERF_SIGNPOST`（真机 Profile）**：仅保留轻量高频开关，不编译 Debug 计数器存储与锁。
- **运行时开关**：
  - `--debug-perf-signpost` / `MIMI_PERF_SIGNPOST=1`（开启高频埋点）；`--debug-perf-signpost-off` / `MIMI_PERF_SIGNPOST=0`（关闭，供自身开销 A/B 对照）
  - `--debug-perf-counters` / `MIMI_PERF_COUNTERS=1`（仅 `DEBUG`，开启内存计数器快照）；`--debug-perf-counters-off` / `MIMI_PERF_COUNTERS=0`（关闭）
  - 启用 `--debug-seed-perf-workspace-ui` 时默认同时开启两者（除非显式传入 `*-off`）。

### 2.2 14 个 Signpost 名称与网络/取消口径

| Signpost 名称 | 类型 | 埋点位置（相对路径） | 说明 |
| --- | --- | --- | --- |
| `workspace_page_action` | Interval（独立 ID） | `WorkspaceSwipeSignpost.beginPageAction` / `endPageAction` / `withPageAction`（Release 真机与 Debug 夹具共用）及 `DebugWorkspacePerfFixture` 分动作探针 | `action=first_enter\|single_swipe\|continuous_swipe\|idle_hold`, `pageState`, `bgStream`, `harness` |
| `workspace_pager_drag` | Interval（独立 ID） | `WorkspaceRootView.swift`（`onScrollPhaseChange` / `onDisappear`）+ `WorkspacePagerDragSignpostTracker` | `.tracking`/`.interacting` 开始，`.idle` 或离开结束；松手减速缺 `.idle` `600ms` 收口，手指静止看门狗为 `8s` 极端兜底且恢复移动时自动补开新配对 interval |
| `workspace_pager_geometry_tick` | Event（高频门控） | `WorkspaceStripPresentation.swift` | 实际写入 `pagePosition` 时 |
| `workspace_selection_commit` | Event | `WorkspaceRootView.swift`（`onChange(of: selectedWorkspaceID)`） | `prevID`, `nextID`, `source=swipe\|tap\|restore`, `scrollPhase` |
| `workspace_root_body` | Interval（高频门控，独立 ID） | `WorkspaceRootView.swift`（`body`） | `projectCount`, `isAll` |
| `workspace_detail_projection` | Interval（独立 ID） | `WorkspaceRootView.swift`（单运行时）、`WorkspaceDetailView.swift`（全部模式） | `workspaceID`, `mode`, `rawCount`, `visibleCount` |
| `workspace_detail_grouping` | Interval（独立 ID） | `WorkspaceDetailView.swift` | `count`, `sections` |
| `workspace_session_refresh_logical` | Interval（独立 ID） | `WorkspaceRootView.swift`、`WorkspaceMergedSessionCoordinator.swift` | **第 1 层：逻辑刷新**；`outcome=ok\|partial\|failed\|cancelled\|skipped\|superseded`（「全部」模式按波次真实成败与取消/换代原因区分） |
| `workspace_session_refresh_attempt` | Interval / Event（独立 ID） | `WorkspaceMergedSessionCoordinator.swift`（`pumpPages`）、`SessionStoreWorkspaceRuntimePagination.swift`、`SessionStoreHistory.swift` | **第 2 层：请求尝试、重试上下文与复用命中**（`shared_inflight` / `larger_inflight` 在**加入共享请求 `await` 之前**即记录；`cache` / `stale_cache`），**不计入实发 RPC** |
| `workspace_session_rpc` | Interval（独立 ID） | `CodexAppServerTransport.swift`（`encoder.encode` 成功之后、`transport.send` 调用点）、`HarnessTransport.swift`（`session.data(for:)`）、离线夹具 `DebugWorkspacePerfAPIClient` | **第 3 层：真实发送点实发 RPC**（编码失败不计入；后台全局/重授权/搜索均带真实 `runtime` 与跨批次延续的 `pageIndex`；`outcome=ok\|local_wait_cancelled\|transport_cancelled\|rate_limited\|err`） |
| `workspace_session_cancel` | Event | `WorkspaceRootView.swift`、`WorkspaceSessionPresentation.swift`、`WorkspaceMergedSessionCoordinator.swift`、`SessionStoreHistory.swift`、`CodexAppServerTransport.swift`、`HarnessTransport.swift` | **三类取消口径**：`layer=page_task`（任务取消及发送前/响应后取消检查 `cancelled_before_send`/`cancelled_after_response`）、`layer=local_wait`（Codex `cancelPendingRequest` 仅移除本地 pending 并恢复等待者，未中止底层发送）、`layer=transport`（真正中止底层传输） |
| `workspace_git_summary_batch` | Interval（独立 ID） | `WorkspaceGitStore.swift` | `inputCount`, `dedupedCount`, `fetchedCount`, `skippedTTLCount`, `force` |
| `session_store_index_rebuild` | Interval（独立 ID） | `SessionStoreHistory.swift`（`rebuildSessionIndexes`） | `sessionCount`, `trigger` |
| `harness_poll_wakeup` | Event（高频门控） | `HarnessSessionWebSocketClient.swift`、`HarnessHostEventObserver.swift` | `stream=follow_batch\|follow_next\|events` |

## 3. `#if DEBUG` 离线可控夹具参数

`--debug-seed-perf-workspace-ui` 挂载 `DebugWorkspacePerfFixtureView`（通过 `VStack(spacing: 0)` 包裹真实 `UnifiedWorkbenchShell` 与独立居中底栏探针条，不与侧栏交互式玻璃胶囊或 `+` 按钮重叠），注入合成 12 工作区 × 30 会话（第 12 个工作区固定为非 Git 目录），通过 `DebugWorkspacePerfAPIClient` 与 `DebugWorkspacePerfEventStreamDriver` 提供**可控分页响应**与**连续事件流**（不连外部网络）：

- `-workspace.defaultShowAllRuntimes 1|0`：**实际控制界面单运行时 / 「全部」浏览模式的启动参数**（`UserDefaults` volatile `NSArgumentDomain`，不污染持久偏好）；`--debug-perf-mode=single|all` 仅作夹具元数据标签（未显式传入时回退读取前者）
- `-workspace.enabledRuntimes codex,claude,deepseek` / `-workspace.preferredRuntime codex`：指定启用与首选运行时
- `--debug-perf-page-state=cold|warm`：冷页或热页预填充（默认 `cold`）
- `--debug-perf-page-delay-ms=<ms>`：模拟分页网络往返延迟（默认 `35`）
- `--debug-perf-page-size=<n>`：单页条数，驱动 opaque cursor 翻页（默认 `15`）
- `--debug-perf-child-dense`：首页前置子 Agent 会话，强制触发多页补齐循环
- `--debug-perf-rate-limit-once`：首个冷页 `codex` 请求注入一次瞬态 `-32080`，覆盖重试上下文
- `--debug-perf-bg-stream` / `--debug-perf-bg-stream-interval-ms=<ms>`：持续向 `SessionStore.applyRuntimeEvent` 注入 `assistantDelta` 与 `.processItemCompleted`（思考摘要）
- `--debug-perf-harness` / `--debug-perf-harness-interval-ms=<ms>`：启用 `deepseek` 可用性并模拟 `harness_poll_wakeup(stream=events)`
- `--debug-perf-auto-first-enter-action`：在夹具初始化时自动开启 `workspace_page_action(action=first_enter)`，用于完整覆盖冷启动首次进入

探针条提供 4 个分动作开启按钮（`perf.fixture.actionBegin.firstEnter`、`singleSwipe`、`continuousSwipe`、`idleHold`）与统一结束按钮（`perf.fixture.actionEnd`）。

## 4. 运行命令与用例清单（固定 `iPad Pro 13-inch (M5)`）

诊断单元测试位于整类 `MimiRemoteTests/WorkspaceSwipePerfDiagnosticsTests`（已登记在 `scripts/test-conversation-regressions.sh`；直接依赖 `#if DEBUG` 夹具与内存计数器的用例受 `#if DEBUG` 保护，Release 编译测试 target 不缺类型）。

UI 性能测试位于 `MimiRemoteUITests/WorkspaceSwipePerformanceUITests`（每个测试方法最多记录 1 组 XCTest metrics；单滑、连滑与高频开销对照均使用 `invocationOptions = [.manuallyStart, .manuallyStop]` 将复位、探针与静置等待移出计时窗口）：

- `testFirstEnterWorkspacesCold`（首次进入 · 冷页，`action=first_enter`）
- `testSingleSwipeSingleRuntimeCold` / `testSingleSwipeSingleRuntimeWarm`（单运行时单滑 · 冷/热，`action=single_swipe`）
- `testSingleSwipeAllModeCold` / `testSingleSwipeAllModeWarm`（「全部」模式单滑 · 冷/热，`action=single_swipe`）
- `testContinuousSwipeSingleRuntimeQuiet`（E1：单运行时连滑 · 静息，`action=continuous_swipe`）
- `testContinuousSwipeSingleRuntimeBackgroundStreaming`（E3：单运行时连滑 · 后台连续事件流，同口径 XCTest 计时，`action=continuous_swipe`）
- `testContinuousSwipeAllModeQuiet`（E2：「全部」模式连滑 · 静息，`action=continuous_swipe`）
- `testIdleHoldWithHarnessToggle`（E1/E3：静置窗口 · Harness 关 vs 开，`action=idle_hold`）
- `testChipTapImmediateSelection`（点击胶囊立即切换回归守门）
- `testSignpostHighFrequencyOverheadOff` / `testSignpostHighFrequencyOverheadOn`（高频埋点 A/B 对照：两边均传 `--debug-perf-counters-off` 关闭 Debug 计数器，采集 `XCTClockMetric`、`XCTOSSignpostMetric.scrollingAndDecelerationMetric` 与 iOS 26+ `XCTHitchMetric`）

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

每个 UI 测试都会将 `perf_snapshot_<场景>.json`（或高频对照 `*_summary`）与 XCTest metrics 写入 `.xcresult` 附件，便于直接回填下方基线表。

## 5. 真机 Release / Profile 采集要点

1. 使用受控测试主机（勿填写或提交真实 IP、token、本机路径或真实会话 ID）。
2. 构建 `Release` / `Profile` 配置（如需在真机 Trace 中观察高频事件，可在本地临时附加 `SWIFT_ACTIVE_COMPILATION_CONDITIONS="$(inherited) MIMI_PERF_SIGNPOST"` 并先做开启/关闭开销对照）；真机动作区间可通过 `WorkspaceSwipeSignpost.withPageAction(_:pageState:backgroundStreaming:harnessEnabled:body:)` 或 `beginPageAction` / `endPageAction` 标注。
3. 按需挂载以下 Instruments 模板：
   - **Animation Hitches**（拆解 `Commit` vs `Render Server / GPU`）+ *Color Offscreen-Rendered Yellow*
   - **SwiftUI**（*View Body* 与 *View Properties*）
   - **Time Profiler**（`1ms` 采样，勾选 *Record Waiting Threads*）
   - **Energy Log**（拔充电线，无线/离线 Trace，连续滑 60s + 静置 60s）
   - **Network + os_signpost**（筛选 `category == "WorkspaceSwipe"`）
4. 回填第 6 节基线表时，同步记录 iOS 版本、界面风格（`glass`/`classic`）、图标风格、Reduce Motion / Reduce Transparency 开关、总会话数 `M` 与子会话占比。

## 6. PR-1 基线回填表（对齐 PERF-PLAN-v3 §3.6）

### 6.1 采集环境元数据

| 路径 | 提交 SHA | 设备 / 系统版本 | 界面风格 / 图标风格 | Reduce Motion / Transparency | 总 `sessions` 数 `M` / child 占比 |
| --- | --- | --- | --- | --- | --- |
| 模拟器 Debug（E1–E3） | 本 PR 提交（见 PR 页面 head） | `iPad Pro 13-inch (M5)` Simulator / iOS 26.2 | 模拟器默认设置（未调整） | 默认（未开启） | 12 工作区 × 30 会话（离线合成夹具，含子会话） |
| 真机 120Hz Release（A–C） | `待真机` | `待真机` | `待真机` | `待真机` | `待真机` |

### 6.2 模拟器 Debug 离线回归基线（M5，E1–E3 必测回填，非真机 GPU/发热口径）

| 组别 | 负载维度 | 对应 UI 测试方法 | 实际切页校验 | Body 求值计数 | Clock / 帧 & Hitch 指标 | Signpost 耗时 P50/P95 | 逻辑刷新 / 复用 / 实发 RPC / 取消（`page_task`·`local_wait`·`transport`） | 内存增量 (`MB`) | 状态 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **E1** | 单运行时 · 冷 · 静息 · 首次进入 | `testFirstEnterWorkspacesCold` | 1（中位数，4 次） | 20 | Clock 8.49s；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 3 / 0 / 2 / 2·0·0 | 75.4 | 已回填（M5 模拟器 Debug） |
| **E1** | 单运行时 · 冷 · 静息 · 单滑 | `testSingleSwipeSingleRuntimeCold` | 3（中位数，4 次） | 14 | Clock 1.84s；Scroll 1.42s；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 2 / 0 / 4 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E1** | 单运行时 · 热 · 静息 · 单滑 | `testSingleSwipeSingleRuntimeWarm` | 1（中位数，4 次） | 8 | Clock 1.90s；Scroll 1.42s；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 0 / 0 / 0 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E1** | 单运行时 · 冷 · 静息 · 连滑 5 页 | `testContinuousSwipeSingleRuntimeQuiet` | 7（中位数，3 次） | 38 | Clock 11.82s；Scroll 1.43s；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 6 / 0 / 12 / 0·0·0 | 12.6 | 已回填（M5 模拟器 Debug） |
| **E1** | 单运行时 · 热 · 静息 · Harness 关 | `testIdleHoldWithHarnessToggle` (`off`) | N/A | 3 | N/A（静置窗口）；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 0 / 0 / 0 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E2** | 「全部」模式 · 冷 · 静息 · 单滑 | `testSingleSwipeAllModeCold` | 3（中位数，4 次） | 12.5 | Clock 1.83s；Scroll 1.42s；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 1 / 0 / 2 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E2** | 「全部」模式 · 热 · 静息 · 单滑 | `testSingleSwipeAllModeWarm` | 1（中位数，4 次） | 8 | Clock 1.92s；Scroll 1.42s；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 0 / 0 / 0 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E2** | 「全部」模式 · 冷 · 静息 · 连滑 5 页 | `testContinuousSwipeAllModeQuiet` | 7（中位数，3 次） | 36 | Clock 11.64s；Scroll 1.46s；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 5 / 0 / 10 / 0·0·0 | 9.3 | 已回填（M5 模拟器 Debug） |
| **E3** | 单运行时 · 冷 · 后台流式 · 连滑 5 页 | `testContinuousSwipeSingleRuntimeBackgroundStreaming` | 7（中位数，3 次） | 61 | Clock 12.25s；Scroll 1.55s；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 6 / 0 / 12 / 0·0·0 | 14.5 | 已回填（M5 模拟器 Debug） |
| **E3** | 单运行时 · 热 · 静息 · Harness 开 | `testIdleHoldWithHarnessToggle` (`on`) | N/A | 3 | N/A（静置窗口）；Hitch 未产出 | N/A（仅计数；P50/P95 待 Instruments） | 0 / 0 / 0 / 0·0·0 | N/A | 已回填（M5 模拟器 Debug） |
| **E4**（可选） | `iPhone 17 Pro` 紧凑 `TabView` 布局 | 点胶囊 / 横滑视觉快照 | 按需 | 仅辅助 | 仅辅助 | 仅辅助 | 仅辅助 | N/A | 按需 |

> 回填说明：数据取自同一提交上一次完整 M5 模拟器 UI 运行（12 项 UI 测试全部通过）的 `.xcresult` 附件与 metrics，多次迭代取中位数；模拟器未产出帧 / Hitch 数值，Signpost 耗时 P50/P95 需用 Instruments 采集，故这两列只作标注；“实际切页校验”为探针记录的选页提交次数，仅用于校验动作确实发生。这些数字是回归基线，不代表真机 GPU / 发热结论。

### 6.3 高频埋点自身开销 A/B 对照（M5，双方均关闭 Debug 计数器 `--debug-perf-counters-off`）

| 对照项 | 测试方法 | 实际切页数 | `XCTClockMetric` | `scrollingAndDecelerationMetric` | `XCTHitchMetric`（iOS 26+） | 状态 |
| --- | --- | --- | --- | --- | --- | --- |
| 高频埋点关 (`--debug-perf-signpost-off`) | `testSignpostHighFrequencyOverheadOff` | 4 | 9.57s（2 次） | 1.40s | xcresult 未产出数值 | 已回填（M5 模拟器 Debug） |
| 高频埋点开 (`--debug-perf-signpost`) | `testSignpostHighFrequencyOverheadOn` | 4 | 9.48s（2 次） | 1.41s | xcresult 未产出数值 | 已回填（M5 模拟器 Debug） |

### 6.4 真机 Release / Profile 基线（A–C 组 120Hz 必测，当前状态：待真机）

| 组别与设备 | 模式 / 负载维度（冷热 · 流式 · Harness） | 动作类型 | HTR (`ms/s`) | 帧耗时 P50/P95/Max (`ms`) | Commit / GPU 归因 | Main / Proc CPU % | Energy / 热态 | 逻辑刷新 / 复用 / 实发 RPC / 取消（`page_task`·`local_wait`·`transport`） | 内存增量 (`MB`) | 状态 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **A1** 真机 120Hz | 单运行时 · 冷页 · 静息 · Harness 关 | 首次进入 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 |
| **A2** 真机 120Hz | 单运行时 · 冷页 · 静息 · Harness 关 | 单页滑 / 连滑 10 页 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 |
| **A3** 真机 120Hz | 单运行时 · 热页 · 静息 · Harness 关 | 单页滑 / 连滑 10 页 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 |
| **A4** 真机 120Hz | 单运行时 · 静息 · Harness 关 | 静置 60s | N/A | N/A | N/A | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 |
| **B1** 真机 120Hz | 「全部」模式 · 冷页 · 静息 · Harness 关 | 单页滑 / 连滑 10 页 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 |
| **B2** 真机 120Hz | 「全部」模式 · 热页 · 静息 · Harness 关 | 单页滑 / 连滑 10 页 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 |
| **C1** 真机 120Hz | 单运行时 · 热页 · 静息 · **Harness 开** | 静置 60s / 连滑 10 页 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 |
| **C2** 真机 120Hz | 单运行时 · 热页 · **后台流式** · Harness 开 | 连滑 10 页 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 |
| **C3** 真机 120Hz | 「全部」模式 · 冷页 · **后台流式** · Harness 开 | 连滑 10 页 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 |
| **D1（可选）** 真机 60Hz | 单运行时 · 冷/热页 · 静息 · Harness 关 | 首次进入 / 连滑 10 页 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 待真机 | 可选 / 待真机 |
