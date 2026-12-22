# 消息里的原生交互图

[#1604](https://github.com/gaixianggeng/mimi-remote/issues/1604) · [文件读取、表单与草稿规则](gh-1598-inline-agent-controls.md)

用户可以直接在 Agent 的回复里操作图形。山景计时器和检查进度共用同一个绘图、读数和快捷选择实现。界面由项目文件描述，App 内没有针对计时器名称、背景图、字段名或文案选择模板的逻辑。

## 在项目里试用

在已连接的 Codex、Claude 或 agy 项目会话里写下要做什么，点「＋ → 快捷短语 → 让 Agent 生成原生交互图」。它会追加一份带组件声明的完整示例。用户检查并发送后，Agent 在当前项目里写入 `.a2ui.jsonl` 文件，在回复里给出普通 Markdown 链接。最新确认的消息滚到可见处时，卡片会在链接下方展开。对已有的 HTML 文件，继续使用会话内的隔离网页预览。

要试仓库自带的两个文件，在以仓库根目录为工作目录的会话中，让 Agent 原样回复下面两行。回复本身不要加代码围栏。

```text
[山间专注](./docs/design/assets/gh-1604/scene.a2ui.jsonl)
[检查进度](./docs/design/assets/gh-1604/progress.a2ui.jsonl)
```

- [山间专注](assets/gh-1604/scene.a2ui.jsonl) 初始显示 25 分钟。选方案 B，选 15 分钟，点开始。收起再展开会继续显示剩余时间。暂停后可以继续或切换时长，改变时长会重置倒计时。圆箭头重置到当前选择的时长。
- [检查进度](assets/gh-1604/progress.a2ui.jsonl) 初始值是 28/40。拖动滑块或选 20，圆环会同步显示 50%。这个例子只用滑块、图形和预设值。
- 点卡片右下角的引号，核对当前选择，用文字或 JSON 追加到草稿。计时值取打开核对页的瞬间。取消不写草稿，确认也不会发送。需要截图、圈选或标注网页时，沿用 HTML 预览的引用工具。
- Debug 构建加入启动参数 `--debug-intelligent-ui-samples` 可以打开本地样例。顶部切换原生、HTML、进度、表单和三种来源。切页会新建独立的模拟会话。这个入口用合成会话和本地文件响应，不发请求给真实 Agent。

## A2UI 兼容范围

[Google A2UI 1.0](https://developers.googleblog.com/en/a2ui-10-build-delightful-fast-reliable-agentic-experiences/) 允许应用按本机能力渲染 Agent 声明的界面。[协议规范](https://a2ui.org/specification/v1.0-a2ui/) 允许在同一界面内用 `@catalogId` 指定组件来自哪个目录。Mimi 读取此协议的文件子集，使用自己的 SwiftUI 渲染器，无需引入 Google SDK。

- 以 `createSurface` 创建一个界面。默认目录采用 A2UI Basic 1.0，支持 `Column`、`Row`、`Text`、`Divider`、`ChoicePicker`、`Slider`。选择器可用 `displayStyle: "chips"`。后续行可以使用 `updateComponents`、`updateDataModel` 和 `deleteSurface`。先依次重放完整文件，再一次性显示校验通过的结果。
- 以下五个组件使用 [Mimi 本地目录](assets/gh-1604/catalog.json)。每个扩展组件必须显式携带 `"@catalogId":"urn:mimi:visuals:1"`。目录标识只在本地匹配。其他 A2UI 客户端需要实现对应目录才能显示这五项。
- 与 [ChatGPT Intelligent UI](https://openai.com/index/how-we-built-intelligent-ui/) 共有的设计选择包括会话内操作、可组合的基础组件、客户端控制样式以及保留用户选择。Mimi 的此通道只解释声明式数据，不执行生成的 JSX、JavaScript 或任意动作，不支持按 token 增量执行、双向函数调用或把数据模型发回主机。

| 组件 | 用法和限制 |
| --- | --- |
| `Illustration` | 2 至 4 个 `#RRGGBB` 渐变色，宽高比 1 至 3。最多 32 个圆、多边形或二次曲线图层。坐标范围 0 至 1000，半径和描边按短边缩放。可引用一个 `ProgressRing` 叠加读数。 |
| `ProgressRing` | 使用 0 至 1 的 `value` 或用 `source` 指向滑块、倒计时或选择器的组件 ID。滑块按上下限归一化；单选选择器按 0 至 1 或 `0%` 至 `100%` 选项值取值；多选选择器按已勾选比例计算；倒计时显示剩余时间和比例。 |
| `Countdown` | `unit` 为 `minutes` 或 `seconds`，`value` 为正整数或局部 `@path`，最长 24 小时。只允许用户手动启动。 |
| `Presets` | `target` 指向滑块或倒计时。提供 2 至 6 个互不重复的有效值，遵守目标范围、步长和单位。 |
| `Conditional` | `source` 指向单选项，匹配 `equals` 后显示 `child`，否则可显示 `otherwise`。分支只切换展示和快捷值。所有可引用输入都必须始终可见。 |

每份文件最多 128 KiB、32 条消息，每条最多 64 KiB。一棵树最多 64 个组件、8 层、12 个输入、4 张插图、512 个绘图点、6 个圆环和 2 个倒计时。校验包括被后续消息替换的组件声明、最终树的引用和数据类型。未知属性、隐藏输入、循环、有歧义的取值或超出预算的内容都不会执行，也不会转交给 WebView。

### 刷新和计时

1. 本地产生的单调时钟截止时间决定当前读数。收起、滚出屏幕和退到后台时，控件停止按秒刷新。回到前台重新计算，暂停和恢复保留不足一秒的部分。按钮只订阅阶段变化。
2. 同一消息刷新时，组件 ID、路径、标签、单位和可选值的含义保持一致，已做的选择和计时进度就能继续。新旧默认值冲突时，用户先选择保留或采用新值。换了单位或绑定路径后需重新确认。上一版本的时间和阶段固定在刷新时。
3. 打开引用页会固定当时的可见标签、选择和计时读数。仅自然流逝的时间不使引用过期。选项、计时操作、目标会话或连接变化会让过期的核对失效。新消息中的同名文件可以对比上次的快照，不能继承其他消息的编辑。
4. 计时状态只在当前会话的内存缓存中保留。面板被淘汰、内存告警释放、切换连接或结束进程后无法保证恢复。不申请后台执行和本地通知权限。

## iPad mini 上的对照

2026-12-22，iPad mini（A20 Pro），iPadOS 27.4，Apple Development 签名的 Debug 构建。两边都用 Claude 的合成会话和同一个本地项目文件读取流程。原生版有实际倒计时。HTML 版保留旧样例的双场景、参数调节、15/25 分钟切换和画面标注能力，未实现计时运行。界面与交互范围存在差异。

| 观察项 | SwiftUI 原生山景 | 既有 HTML 山景 |
| --- | ---: | ---: |
| 首次可操作 | 141 ms | 231 ms |
| 后续可操作，4 次中位数 | 142 ms | 218 ms |
| 后续可操作，再等两个显示回调 | 169 ms | 240 ms |
| 切 B、选 15 分钟并等两个显示回调 | 28 ms | 27 ms |
| 展示 2 秒后 Mimi 主进程内存中位数 | 40.46 MiB | 39.72 MiB |
| 中文样例 UTF-8 字节 | 2,503 | 4,055 |
| 中文样例估算 token 数 | 943 | 1,378 |

- 分别取一次首次展示，然后以原生、HTML、HTML、原生的顺序重复两组。每次都重新建立模拟会话，样例间隔 2.2 秒。从最新回复可见、满足自动展开条件时开始计时，包含 120 ms 的滚动防抖。原生以根控件出现为准，网页以预览会话就绪为准。两个显示回调由 `CADisplayLink` 记录，仅用于估计，不代表逐帧测量屏幕出光。
- 对照程序向原生表单应用选择，或触发样例网页内的按钮，并检查方案 B 和 15 分钟的取值。此项不含手指触摸或真实主机往返。手势、旋转和输入框流程另用模拟器 UI 测试验收。测试探针只存在于本机临时构建副本，体验包和仓库程序都不带这些探针。
- 内存取两次显示回调后约 2.05 秒的 `phys_footprint`。不包含 WebKit 辅助进程，不据此判断哪一版总内存更省。开发期在同一进程交替绘制，每种方式取 3 次中位数，直接绘制 SwiftUI 路径比 Canvas 在 0.55 秒时少约 12 MiB，稳定后少约 2.6 MiB，故采用矢量路径。
- token 采用 `js-tiktoken` 1.0.21 和 `o200k_base` 估算。对比的是原生示例生成的完整单行 JSON 和原有计时器 HTML 原文，不含末尾换行、提示、工具调用或运行时。中文快捷短语包含完整示例时约 1,149 tokens。这组数据无法推算实际模型耗时、费用或其他 Agent 的计数。
- 中英文的基础表单、山景和进度样例经过固定版本的 A2UI [消息定义](https://github.com/a2ui-project/a2ui/blob/1ff5fdafe9b0d2d8ea310ef5e7ebc7742e12bd9d/specification/v1_0/json/agent_to_renderer.json)、[Basic 组件](https://github.com/a2ui-project/a2ui/blob/1ff5fdafe9b0d2d8ea310ef5e7ebc7742e12bd9d/catalogs/basic/v1/catalog.json) 和 Mimi 扩展组件校验。扩展目录本身通过 [catalog_definition.json](https://github.com/a2ui-project/a2ui/blob/1ff5fdafe9b0d2d8ea310ef5e7ebc7742e12bd9d/specification/v1_0/json/catalog_definition.json) 校验。组件间引用、路径和取值关系仍由本机解码器验证。

## 针对性回归

```bash
bash scripts/ios-dev.sh test \
  -only-testing:MimiRemoteTests/A2UIDocumentTests \
  -only-testing:MimiRemoteTests/A2UIVisualTests \
  -only-testing:MimiRemoteTests/A2UIIntegrationTests

SCHEME=MimiRemotePhysicalUITests bash scripts/ios-dev.sh test \
  -only-testing:MimiRemoteUITests/A2UIControlsUITests \
  -only-testing:MimiRemoteUITests/A2UIVisualUITests \
  -only-testing:MimiRemoteUITests/AgyHTMLPreviewUITests \
  -parallel-testing-enabled NO -testLanguage zh-Hans -testRegion CN
```

上述测试入口固定在 M5 模拟器上。它们覆盖三种来源的合成数据、展示和本地草稿。另用本地临时项目通过 Go 的 `/api/files/read` 处理器读取两个样例，核对原始字节，再用 Swift 的 `FileReadResponse` 和 `A2UIDocument.read` 解码并操作。真实远端主机的生成、发出消息、回执、弱网与断线恢复仍需独立验收。
