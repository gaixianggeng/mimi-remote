# 在会话里选方案、调参数和对比版本

[#1598](https://github.com/gaixianggeng/mimi-remote/issues/1598) · iPhone、iPad 和 Mac Catalyst

## 正文就是操作区

[OpenAI 的 Intelligent UI 示例](https://openai.com/index/how-we-built-intelligent-ui/)把曝光滑块、文稿差异切换和说明放在同一条回答里。Mimi 也把高频操作放回原消息，让用户看着上下文改选项。两种内容共用一个展示原则。

- 能用系统控件表达的布局、选项和数值，用 SwiftUI 直接显示。Agent 修改说明后，用户选择仍由本地状态保留。
- 需要网页脚本的原型，沿用已有的隔离 HTML 预览。用户可以在正文操作网页、切场景、调参数和引用当前画面。放大与返回共用同一个网页实例。对照和标注只用截图。
- 这一版等待助手消息确认、文件完整可读再渲染。ChatGPT 提到的流式编译和执行未接入。Mimi 不要求三种 Agent 更换通信协议。

## 怎么试

要把表单和图形连起来，见[消息里的原生交互图](gh-1604-native-interactive-scenes.md)。它在同一套文件格式上增加了绘图、进度、倒计时、快捷值和条件显示。下面的基础表单可以独立使用。

1. 在 Codex、Claude 或 agy 的项目会话里写下需求，例如「做两版专注计时器，可以选布局和时长」。点「＋ → 快捷短语 → 让 Agent 提供交互方案」。输入框会追加生成要求和一份完整的 JSON 示例。检查后自行发送。
2. Agent 把方案写到项目里的 `.a2ui.jsonl` 文件，在回复里放一个 Markdown 链接。最新完成的回复进入可视区后，链接所在段落或列表下方默认展开「交互方案」。旧消息或手动收起的面板可以点开，就在原位操作。没有文件权限时，可以让 Agent 改用正文列出选项。
3. 试选 B，把滑块拖到 15 分钟。收起再展开可以继续调。点「核对选择」，切换「文字」或 JSON，按需写说明。点「引用到输入框」追加到当前草稿，原有文字和附件保留。可以取消或继续编辑。发送、批准和切换控制权都需要各自的操作。
4. 让 Agent 修改同一文件，保留组件 ID。回到原方案点刷新，查看哪些内容变了。已经改过的值不会被无关变化覆盖。若同一个默认值也被修改，要明确选「保留我的」或使用新值。换绑字段、重命名选项或改变范围使旧选择失效时，需要重新确认。
5. 两个版本都打开过，就能点「对比」看上次和当前的文字与取值。不同回复中的同名方案有各自的编辑记录。重新打开历史会话时读取的是项目文件的当前内容。

### 不依赖模型生成的验收样例

在本仓库根目录的会话中，可以请 Agent 原样回复下面一行。链接必须是回复中的普通 Markdown，不能包在代码块里。

```text
[试选计时器方案](./docs/design/assets/gh-1598/focus.a2ui.jsonl)
```

[样例文件](assets/gh-1598/focus.a2ui.jsonl)第一行创建面板，第二行只更新提示。复制到可编辑的演示项目后先保留第一行，打开并选 B、15 分钟。补上第二行再刷新，提示变化，选择保留。再追加下面这条消息并刷新，检查冲突提示。

```json
{"version":"1.0","updateDataModel":{"surfaceId":"focus","path":"/edit/minutes","value":30}}
```

保留自己的选择并引用为 JSON，输入框会得到如下内容。选项使用可见的标签，数值的单位写在字段名里。补充说明单独跟在下一行。

```json
[{"label":"计时器布局","value":["B · 快捷选时"]},{"label":"专注时长（分钟）","value":15}]
```

## 生成与读取约定

- 支持工作目录为 POSIX 绝对路径的项目。建议使用相对链接，例如 `[查看方案](./options.a2ui.jsonl)`。不解析用户消息、引用段落、行内代码、围栏示例、图片、裸路径和网页链接。没有入口时可让 Agent 补发链接。已有会话和已确认的历史消息使用同一个入口。
- 最新一条已确认回复最多自动打开两个可见的原生方案。只在前台会话的实际可见区域触发，历史消息和其他方案按需点开。读取沿用现有项目文件接口。要求链接位于当前工作目录内，且网关返回的解析后路径与请求一致。父路径、跨项目路径、文件别名、依赖远程目录的组件和附带动作的内容不予展示。Windows 盘符、DeepSeek 和实时流式组件不在这一版的支持范围内。
- 兼容 [A2UI 1.0](https://a2ui.org/specification/v1.0-a2ui/) 的受限文件格式。固定参考 [消息定义](https://github.com/a2ui-project/a2ui/blob/1ff5fdafe9b0d2d8ea310ef5e7ebc7742e12bd9d/specification/v1_0/json/agent_to_renderer.json)、[公共类型](https://github.com/a2ui-project/a2ui/blob/1ff5fdafe9b0d2d8ea310ef5e7ebc7742e12bd9d/specification/v1_0/json/common_types.json) 和 [Basic Catalog](https://github.com/a2ui-project/a2ui/blob/1ff5fdafe9b0d2d8ea310ef5e7ebc7742e12bd9d/catalogs/basic/v1/catalog.json)。目录地址只作为标识符，不发起联网请求。客户端使用内置 SwiftUI 控件，构建不依赖额外的 Swift 包或 JavaScript 运行时。
- 单文件 UTF-8 JSONL，最多 128 KiB、32 条消息，每条不超过 64 KiB。一次只支持一个活动面板，文件必须从 `createSurface` 开始，可按行追加 `updateComponents`、`updateDataModel` 和 `deleteSurface`。每次打开或刷新从头重放，校验成功后一次展示最终结果。删除释放状态，即使同一文件内重新创建同名面板也不复用旧选择。
- `root` 是唯一根节点。组件 ID 用英文字母或下划线开头，可带数字和连字符。最多 64 个组件、8 层、12 个输入字段。节点不能循环、重复引用或悬空。绑定支持字面值与局部对象的绝对 `@path`，不支持函数、脚本、任意动作和整份数据模型回传。引用只包含当前显示的控件标签和选择结果，不带内部值、路径、文件内容或额外数据。
- 只读会话可以试选。不能写入草稿时不提供确认按钮。连接变化、授权失效、草稿过大或核对内容已改变时拒绝写入。

| 组件 | 支持的内容 |
| --- | --- |
| `Column`、`Row` | 以 `children` 引用固定子组件。等宽行可用于方案对照，空间不足时按原顺序纵排 |
| `Text`、`Divider` | 正文或 `caption` 纯文本，水平分隔线 |
| `ChoicePicker` | 单选或 `multipleSelection` 多选。2 至 12 个选项，值为字符串数组，每个选项有唯一可见标签和唯一内部值 |
| `Slider` | 有标签的连续或分段数值。`min` 默认为 0，必须提供 `max` 和 `value`。`steps` 为 1 至 1000 的分段数，5 到 60 分为 11 段时每格为 5 |

## 版本和回退

- 原生面板按会话、消息与文件隔离。内存中最多保留 8 个已打开的面板，每个面板至多保留一份前版用于只读对照。同时最多读取两个面板。文件相同、面板身份相同的新回复可以对照上一份已看过的结果，不继承另一条消息的编辑。
- [HTML 预览](gh-1589-html-preview.md)保留同一来源最近两版切换、刷新或关闭放大页时成功截取的视口缩略图。点「更多 → 刷新」读取改写后的文件。文件内容发生变化后，点「更多 → 版本对比」或放大页顶部的对比按钮即可并排查看。点任一张可以放大，再用顶部分段控件切换上次和当前画面。旧画面不能重新运行。项目 HTML 按文件和嵌入方式匹配，Codex 专用可视化只匹配同一个完成项和区块。不同区块之间不推断版本关系。共用原有的 12 条、8 MiB 上限。
- 切换会话、主机、连接、凭据，或收到内存警告时释放以上缓存。退出应用或缓存淘汰后不保留历史版本，已确认的草稿走原有存储流程。读取失败或超限时显示原因并允许重试。普通文件保留系统预览。

## 本地验证

```sh
bash ./scripts/ios-dev.sh test \
  -only-testing:MimiRemoteTests/A2UIDocumentTests \
  -only-testing:MimiRemoteTests/A2UIIntegrationTests \
  -only-testing:MimiRemoteTests/HTMLArtifactTests
SCHEME=MimiRemotePhysicalUITests bash ./scripts/ios-dev.sh test \
  -parallel-testing-enabled NO \
  -only-testing:MimiRemoteUITests/A2UIControlsUITests \
  -only-testing:MimiRemoteUITests/AgyHTMLPreviewUITests
```

界面测试使用本地合成会话和文件响应。正式发布前还需在远端项目中分别核对三个 Agent 生成的文件、会话恢复、真机发送与回执。
