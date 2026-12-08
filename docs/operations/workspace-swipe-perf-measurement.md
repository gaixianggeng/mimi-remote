# 工作区横向切换性能测量与基线采集说明（PR-1）

本文档说明 Mimi Remote iOS 工作区横向分页切换的观测埋点、离线测试夹具及基线采集入口。**PR-1 仅引入观测代码与离线测试，不改变任何业务交互、动画、请求时机或缓存策略。**

## 1. 两条测量路径与唯一设备口径

| 维度 | 路径一：固定模拟器离线回归（Debug） | 路径二：真机性能基线（Release / Profile） |
| --- | --- | --- |
| **目标设备** | 严格固定 **`iPad Pro 13-inch (M5)` Simulator**（设备忙时等待租约，禁止回退其他机型；显式 iPhone 布局兼容按需用 `iPhone 17 Pro`） | 可达 iOS / iPadOS 真机：**120Hz ProMotion 真机（A–C 组）为必测回填项**；**60Hz 真机（D 组 / D1）为可选补测**（无可用 60Hz 真机时在状态栏标注「未测（无 60Hz 设备）」，不阻塞门禁） |
| **构建与 Scheme** | 单测：`MimiRemote`（Debug）；UI 性能测试：`MimiRemotePhysicalUITests`（Debug） | `Release` / `Profile`（`-O`） |
| **数据夹具** | `#if DEBUG` 离线可控夹具（`--debug-seed-perf-workspace-ui`，12 工作区 × 30 会话，含可控分页响应与连续事件流，不连外网） | 可复跑受控测试主机（非生产目录，12 工作区 × 30 会话，含子会话、多运行时、1 个非 Git 目录，每轮前复位） |
| **采集职责** | 断言实际切页数、每轮复位、body 与分层网络/取消计数、signpost 配对与结构回归 | 权威采集 HTR、帧耗时（Commit vs Render/GPU）、CPU、唤醒频次、Energy Impact（拔充电线）、热状态、实际 RPC 与 Offscreen Yellow |

> **收益对比口径**：所有行为优化 PR 均受 PR-1 必测基线门槛约束。**单个 PR 的收益用该 PR 的直接前后版本衡量，`PR-1` 基线用于观察累计变化。**

## 2. Signpost 清单与开关门控

实现位于 `ios/MimiRemote/Sources/Core/Diagnostics/WorkspaceSwipeSignpost.swift`（`OSSignposter`，`category: "WorkspaceSwipe"`）。所有并发重叠 interval 均通过 `signposter.makeSignpostID()` 分配独立配对 ID，并在 `defer` 或统一退出分支成对结束。非 `DEBUG` 构建中工作区标识均以 `privacy: .private` 输出。

### 2.1 关闭时近零开销门控

- **高频埋点**（`workspace_pager_geometry_tick`、`workspace_root_body`、`harness_poll_wakeup`）：仅在 `DEBUG` 或显式定义 `MIMI_PERF_SIGNPOST` 编译宏时编译；普通 Release 构建中编译为空操作。
- **运行时开关**：
  - `--debug-perf-signpost` / `MIMI_PERF_SIGNPOST=1`（开启高频埋点）；`--debug-perf-signpost-off` / `MIMI_PERF_SIGNPOST=0`（关闭，供自身开销 A/B 对照）
  - `--debug-perf-counters` / `MIMI_PERF_COUNTERS=1`（仅 `DEBUG`，开启内存计数器快照）；`--debug-perf-counters-off` / `MIMI_PERF_COUNTERS=0`（关闭）
  - 启用 `--debug-seed-perf-workspace-ui` 时默认同时开启两者（除非显式传入 `*-off`）。
- **低频埋点**：在 `signposter.isEnabled == false` 且计数器关闭时直接返回，不拼接元数据字符串。

### 2.2 14 个 Signpost 名称与四层网络口径

| Signpost 名称 | 类型 | 埋点位置（相对路径） | 说明 |
| --- | --- | --- | --- |
| `workspace_page_action` | Interval（独立 ID） | 顶层动作封装 / 离线夹具探针 | `action`, `pageState`, `bgStream`, `harness` |
| `workspace_pager_drag` | Interval（独立 ID） | `WorkspaceRootView.swift`（`onScrollPhaseChange` / `onDisappear`） | `.tracking`/`.interacting` 开始，`.idle` 或离开结束 |
| `workspace_pager_geometry_tick` | Event（高频门控） | `WorkspaceStripPresentation.swift` | 实际写入 `pagePosition` 时 |
| `workspace_selection_commit` | Event | `WorkspaceRootView.swift`（`onChange(of: selectedWorkspaceID)`） | `prevID`, `nextID`, `source=swipe\|tap\|restore`, `scrollPhase` |
| `workspace_root_body` | Interval（高频门控，独立 ID） | `WorkspaceRootView.swift`（`body`） | `projectCount`, `isAll` |
| `workspace_detail_projection` | Interval（独立 ID） | `WorkspaceRootView.swift`（单运行时）、`WorkspaceDetailView.swift`（全部模式） | `workspaceID`, `mode`, `rawCount`, `visibleCount` |
| `workspace_detail_grouping` | Interval（独立 ID） | `WorkspaceDetailView.swift` | `count`, `sections` |
| `workspace_session_refresh_logical` | Interval（独立 ID） | `WorkspaceRootView.swift`、`WorkspaceMergedSessionCoordinator.swift` | **第 1 层：逻辑刷新**（含 `reason` 与 `outcome`） |
| `workspace_session_refresh_attempt` | Interval / Event（独立 ID） | `WorkspaceMergedSessionCoordinator.swift`（`pumpPages`）、`SessionStoreWorkspaceRuntimePagination.swift`、`SessionStoreHistory.swift` | **第 2 层：请求尝试、重试上下文与复用命中**（`shared_inflight`/`larger_inflight`/`cache`/`stale_cache`），**不计入实发 RPC** |
| `workspace_session_rpc` | Interval（独立 ID） | `CodexAppServerTransport.swift`（`beginSendingRequest` → `sendEncodedRequest`）、`HarnessTransport.swift`（`session.data(for:)`）、离线夹具 `DebugWorkspacePerfAPIClient` | **第 3 层：真实发送点实发 RPC**（`method`, `pageIndex`, `attemptKind`, `outcome`） |
| `workspace_session_cancel` | Event | `WorkspaceRootView.swift`、`WorkspaceSessionPresentation.swift`、`WorkspaceMergedSessionCoordinator.swift`、`SessionStoreHistory.swift`、`CodexAppServerTransport.swift`、`HarnessTransport.swift` | **两层取消**：`layer=page_task` vs `layer=transport`，覆盖 `mode=single` 与 `mode=all` |
| `workspace_git_summary_batch` | Interval（独立 ID） | `WorkspaceGitStore.swift` | `inputCount`, `dedupedCount`, `fetchedCount`, `skippedTTLCount`, `force` |
| `session_store_index_rebuild` | Interval（独立 ID） | `SessionStoreHistory.swift`（`rebuildSessionIndexes`） | `sessionCount`, `trigger` |
| `harness_poll_wakeup` | Event（高频门控） | `HarnessSessionWebSocketClient.swift`、`HarnessHostEventObserver.swift` | `stream=follow_batch\|follow_next\|events` |

## 3. `#if DEBUG` 离线可控夹具参数

`--debug-seed-perf-workspace-ui` 挂载 `DebugWorkspacePerfFixtureView`（包裹真实 `UnifiedWorkbenchShell` 与 `WorkspaceRootView`），注入合成 12 工作区 × 30 会话（第 12 个工作区固定为非 Git 目录），通过 `DebugWorkspacePerfAPIClient` 与 `DebugWorkspacePerfEventStreamDriver` 提供**可控分页响应**与**连续事件流**（不连外部网络）：

- `--debug-perf-mode=single|all`：单运行时或「全部」汇总模式（默认 `single`）
- `--debug-perf-page-state=cold|warm`：冷页或热页预填充（默认 `cold`）
- `--debug-perf-page-delay-ms=<ms>`：模拟分页网络往返延迟（默认 `35`）
- `--debug-perf-page-size=<n>`：单页条数，驱动 opaque cursor 翻页（默认 `15`）
- `--debug-perf-child-dense`：首页前置子 Agent 会话，强制触发多页补齐循环
- `--debug-perf-rate-limit-once`：首个冷页 `codex` 请求注入一次瞬态 `-32080`，覆盖重试上下文
- `--debug-perf-bg-stream` / `--debug-perf-bg-stream-interval-ms=<ms>`：持续向 `SessionStore.applyRuntimeEvent` 注入 `assistantDelta` 与 `.processItemCompleted`（思考摘要）
- `--debug-perf-harness` / `--debug-perf-harness-interval-ms=<ms>`：启用 `deepseek` 可用性并模拟 `harness_poll_wakeup(stream=events)`

## 4. 运行命令（固定 `iPad Pro 13-inch (M5)`）

```bash
# 仅构建测试产物
bash ./scripts/ios-dev.sh build-for-testing
SCHEME=MimiRemotePhysicalUITests bash ./scripts/ios-dev.sh build-for-testing

# 一键运行 PR-1 单元测试 + UI 性能测试（固定 M5，遵守租约）
bash ./scripts/test-workspace-swipe-perf.sh

# 分别运行
bash ./scripts/test-workspace-swipe-perf.sh unit
bash ./scripts/test-workspace-swipe-perf.sh ui

# 运行单个 UI 性能用例（单页滑动按冷/热 × 单运行时/全部拆为 4 个独立方法，每方法仅记录一组 XCTest metrics：
# testSingleSwipeSingleRuntimeCold / testSingleSwipeSingleRuntimeWarm /
# testSingleSwipeAllModeCold / testSingleSwipeAllModeWarm）
bash ./scripts/test-workspace-swipe-perf.sh ui \
  -only-testing:MimiRemoteUITests/WorkspaceSwipePerformanceUITests/testSingleSwipeSingleRuntimeCold
```

每个 UI 测试都会将 `perf_snapshot_<场景>.json` 与 `signpost_high_frequency_overhead_summary` 写入 `.xcresult` 附件，便于直接回填 E1–E3 基线。

## 5. 真机 Release / Profile 采集要点

1. 使用受控测试主机（勿填写或提交真实 IP、token、本机路径或真实会话 ID）。
2. 构建 `Release` / `Profile` 配置（如需在真机 Trace 中观察高频事件，可在本地临时附加 `SWIFT_ACTIVE_COMPILATION_CONDITIONS="$(inherited) MIMI_PERF_SIGNPOST"` 并先做开启/关闭开销对照）。
3. 按需挂载以下 Instruments 模板：
   - **Animation Hitches**（拆解 `Commit` vs `Render Server / GPU`）+ *Color Offscreen-Rendered Yellow*
   - **SwiftUI**（*View Body* 与 *View Properties*）
   - **Time Profiler**（`1ms` 采样，勾选 *Record Waiting Threads*）
   - **Energy Log**（拔掉充电线，无线/离线 Trace，连续滑 60s + 静置 60s）
   - **Network + os_signpost**（筛选 `category == "WorkspaceSwipe"`）
4. 回填必测项 **A1–A4、B1–B2、C1–C3**（120Hz 真机）与 **E1–E3**（M5 模拟器）；若有 60Hz 真机则补测 **D1**，否则显式注明「未测（无 60Hz 设备）」。同步记录 iOS 版本、界面风格（`glass`/`classic`）、图标风格、Reduce Motion / Reduce Transparency 开关、总会话数与子会话占比。
