# 消息里的原生交互图

[#1604](https://github.com/gaixianggeng/mimi-remote/issues/1604) · [HTML 预览](gh-1589-html-preview.md)

用户可以直接在 Agent 的回复里操作图形。山景计时器和检查进度共用同一个绘图、读数和快捷选择实现。界面由项目文件描述，App 内没有针对计时器名称、背景图、字段名或文案选择模板的逻辑。

## 在项目里试用

在已连接的 Codex、Claude 或 agy 项目会话里写下要做什么，点「＋ → 快捷短语 → 让 Agent 生成原生交互图」。它会追加一份带 `@catalogId` 和 `@path` 绑定的完整示例。用户检查并发送后，Agent 在当前项目里写入 `.a2ui.jsonl` 文件，在回复里给出普通 Markdown 链接。对已有的 HTML 文件，继续使用会话内的隔离网页预览。

仓库自带两个可直接使用的样例（均遵循 `@path` 绑定规则）：

```text
[山间专注](./docs/design/assets/gh-1604/scene.a2ui.jsonl)
[检查进度](./docs/design/assets/gh-1604/progress.a2ui.jsonl)
```

- [山间专注](assets/gh-1604/scene.a2ui.jsonl) 初始显示 25 分钟。选方案 B，选 15 分钟，点开始。收起再展开会继续显示剩余时间。暂停后可以继续或切换时长，改变时长会重置倒计时。圆箭头重置到当前选择的时长。
- [检查进度](assets/gh-1604/progress.a2ui.jsonl) 初始值是 28/40（绑定 `@path: "/checked"`）。拖动滑块或选 20，圆环会同步显示 50%。
- 点卡片右下角的「预览并加入草稿」，核对当前选择，用文字或 JSON 追加到草稿。计时值取打开核对页的瞬间。取消不写草稿，确认也不会发送。需要截图、圈选或标注网页时，沿用 HTML 预览的引用工具。
- Debug 构建加入启动参数 `--debug-intelligent-ui-samples` 可以打开本地样例。顶部切换原生、HTML、进度和表单。

## A2UI 兼容范围（官方 Swift 0.14.0 SDK 双目录）

Mimi 基于 Google 官方 [A2UI Swift 0.14.0 SDK](https://github.com/a2ui-project/a2ui) 的严格模式 `MessageProcessor` 与 `Surface` 渲染：

- 主目录采用 `V10BasicCatalog` 的 6 个白名单基础控件：`Column`、`Row`、`Text`（仅 `body`/`caption`）、`Divider`、`ChoicePicker`、`Slider`。
- 扩展目录采用 [Mimi 本地视觉目录](assets/gh-1604/catalog.json)（`urn:mimi:visuals:1`），通过第二个官方 `Catalog` / `AnyComponentAPI` 注册。每个扩展组件必须显式携带 `"@catalogId":"urn:mimi:visuals:1"`。
- 沿用主线 P0 安全边界：仅允许 `createSurface`、`updateComponents`、`updateDataModel`；禁止 `sendDataModel: true`、函数调用 `@call`、动作与 `@checks`；所有可编辑输入（`ChoicePicker`、`Slider`、`Countdown`）均须绑定 `{"@path": "/..."}` 并指向 `dataModel`。

| 组件 | 用法和限制 |
| --- | --- |
| `Illustration` | 2 至 4 个 `#RRGGBB` 渐变色，宽高比 1 至 3。最多 32 个圆、多边形或二次曲线图层。坐标范围 0 至 1000，半径和描边按短边缩放。可引用一个 `ProgressRing` 叠加读数。 |
| `ProgressRing` | 使用 0 至 1 的 `value` 或用 `source` 指向滑块、倒计时或选择器的组件 ID。滑块按上下限归一化；单选选择器按 0 至 1 或 `0%` 至 `100%` 选项值取值；多选选择器按已勾选比例计算；倒计时显示剩余时间和比例。 |
| `Countdown` | `unit` 为 `minutes` 或 `seconds`，`value` 为绑定 `dataModel` 整数值的局部 `@path`，最长 24 小时。只允许用户手动启动。 |
| `Presets` | `target` 指向滑块或倒计时。提供 2 至 6 个互不重复的有效值，遵守目标范围、步长和单位；支持可选字符串或 `@path` 的 `label`。 |
| `Conditional` | `source` 指向单选项，匹配 `equals` 后显示 `child`，否则可显示 `otherwise`。分支只切换展示和快捷值。所有可引用输入都必须始终可见，禁止把可编辑输入放进分支内部。 |

每份文件最多 128 KiB、32 条消息，每条最多 64 KiB。一棵树最多 64 个组件、8 层、12 个输入、4 张插图、512 个绘图点、6 个圆环和 2 个倒计时。

### 进度环与选中颜色

默认省略 `tint`，跟随 Mimi 主题。用户指定配色时，在对应的 `ProgressRing` 上写 `"tint":"#23534A"`。Mimi 会按明暗外观调整对比度，并把颜色用于同一卡片中 `source` 指向的选择器、滑块或倒计时，以及以该输入为 `target` 的预设。固定数值的环只改变自身。

条件分支只取当前可见的环。多个环指向同一输入时，各环保留自己的配色，输入按显示顺序取第一个声明了 `tint` 的可见环。改色不改变输入值，核对与加入草稿仍用应用主题。

### 刷新和计时

1. 本地产生的单调时钟截止时间决定当前读数。收起、滚出屏幕和退到后台时，控件停止按秒刷新。回到前台重新计算，暂停和恢复保留不足一秒的部分。
2. 同一消息刷新时，由 `A2UIFormMergeEngine` 执行三路语义合并。倒计时的 `unit`、`path` 和 `label` 保持一致且取值未变时，保留正在运行/暂停的倒计时；切换单位时产生 `scaleOrUnitChanged` 冲突并等待用户确认。
3. 打开核对页时冻结当时的可见标签、选择和计时读数（`A2UIFrozenReviewSnapshot`）。仅自然流逝的时间不会递增 `editGeneration` 或使核对过期；启停、复位、修改时长或重载才会使过期的核对失效。
4. 计时状态只在当前会话内存缓存（`A2UICardRuntime`）中保留，不申请后台执行和本地通知权限。

## iPad mini 上的对照（历史测量记录）

2026-12-22 在旧原型阶段（iPad mini A20 Pro，iPadOS 27.4，Apple Development Debug 构建）记录的同设备对比数据如下，仅作架构迁移前的基线参考；迁移到官方 A2UI Swift 0.14.0 SDK 后需在后续真机验收轮次复测：

| 观察项 | SwiftUI 原生山景 | 既有 HTML 山景 |
| --- | ---: | ---: |
| 首次可操作 | 141 ms | 231 ms |
| 后续可操作，4 次中位数 | 142 ms | 218 ms |
| 后续可操作，再等两个显示回调 | 169 ms | 240 ms |
| 切 B、选 15 分钟并等两个显示回调 | 28 ms | 27 ms |
| 展示 2 秒后 Mimi 主进程内存中位数 | 40.46 MiB | 39.72 MiB |
| 中文样例 UTF-8 字节 | 2,503 | 4,055 |
| 中文样例估算 token 数 | 943 | 1,378 |

- 矢量路径绘制相比 `Canvas` 在 0.55 秒时少约 12 MiB、稳定后少约 2.6 MiB，因此继续采用 SwiftUI `Path` 矢量路径渲染。

## 针对性回归

```bash
bash scripts/ios-dev.sh test \
  -only-testing:MimiRemoteTests/A2UISDKSmokeTests \
  -only-testing:MimiRemoteTests/A2UIFormValidatorTests \
  -only-testing:MimiRemoteTests/A2UIFormStateAndReviewTests \
  -only-testing:MimiRemoteTests/A2UIVisualTests \
  -only-testing:MimiRemoteTests/A2UIIntegrationTests

SCHEME=MimiRemotePhysicalUITests bash scripts/ios-dev.sh test \
  -only-testing:MimiRemoteUITests/A2UIVisualUITests \
  -parallel-testing-enabled NO -testLanguage zh-Hans -testRegion CN
```
