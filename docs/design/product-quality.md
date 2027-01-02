# 产品体验记录

开发前按模块查阅。独立验收者先从用户入口自行操作，记录第一印象后再用下表补查。只在适用范围内使用，当前明确需求和更新的已确认设计优先。

## 已有设计约定

| 场景 | 怎样尝试 | 用户应看到的结果 | 依据 |
| --- | --- | --- | --- |
| iOS 会话列表的信息层级 | 调大字号，浏览含长标题、运行中和选中项的列表 | 标题可换行，行高随内容增长，次要信息让位。选中有独立标记，运行状态色不占满整行 | [会话视觉规范](mim-34-conversation-visual-spec.md) |
| iPad 阅读和输入 | 停在历史消息中段，保留草稿和附件，连续改变分屏宽度再恢复 | 仍读到同一段内容，草稿、附件和模型保留。待发送操作在宽窄交界处不闪跳 | [跨布局验收](mim-34-conversation-visual-spec.md#33-运行态人工验收) |
| iOS 交互反馈 | 开启减弱动态效果，按下按钮，打开并关闭面板 | 按下立即有透明度反馈，无缩放。面板淡入淡出，无大幅位移。观察整个过程 | [交互反馈](mim-69-interaction-feedback.md) |
| 设备页查看与切换 | 查看另一台电脑的详情，再在受控环境尝试一次失败的切换 | 查看不改变实际连接。切换时有反馈，失败后仍连接原设备，能看到原因并重试 | [设备页设计](mim-59-device-tab.md) |
| Windows 会话库刷新 | 刷新时切换项目，再在同一项目模拟单渠道失败 | 迟到的旧响应不会覆盖新项目。同一项目中已有记录保留，并提示可能过期 | [会话库生命周期](gh-1021-windows-session-library.md#分页与生命周期) |
| Codex 跨端已读 | 电脑端已完成但仍开着会话，手机选中后正文尚未加载 | 电脑占用与任务运行分开显示。仅选中不能清除未读，旧版本的阅读回执不能清掉新回复 | [会话状态与回执](gh-365-1652-codex-session-state.md) |

## 已确认偏好

| 场景 | 怎样尝试 | 用户应看到的结果 | 依据 |
| --- | --- | --- | --- |
| iOS 会话成员进度卡 | 展开两位运行中成员，再查看不同状态或含后台标记的成员 | 全部仅运行时，人数和状态合并在标题行。成员沿用会话列表的蓝色几何图形，收起再展开仍能识别。混合状态或额外标记保留逐行文字 | [#1772](https://github.com/gaixianggeng/mimi-remote/issues/1772) |
| iPhone 会话输入框 | 收起键盘，再点入输入框，试拼音输入、连续打字、发送和按住滑出 | 两端等大、留白对称。玻璃风格保留三段布局，模型和权限放在输入框内的选项菜单。支持液态玻璃且允许动效时，首段拼音和发送有粘连回弹，选字和续输不重复。滑出保留草稿，发送后保留原有焦点，避免打断连续输入。经典风格展开后仍保留原工具栏 | [#1753](https://github.com/gaixianggeng/mimi-remote/issues/1753) · [#1769](https://github.com/gaixianggeng/mimi-remote/issues/1769) |
| iPhone 会话「+」面板 | 在窄屏、常规宽度下分别收起和展开输入框，点「+」并关闭重开 | 箭尖与「+」竖直对齐，中间留空，左下圆角平滑。常规字号下六个入口排成两行三列，每格图标在上、名称在下，大小和间距一致。插件和 Skill 的数量放在各自选择页。辅助功能大字号保留带文字的滚动列表 | [#1771](https://github.com/gaixianggeng/mimi-remote/issues/1771) · [弹窗回归](../../ios/MimiRemote/Tests/MimiRemoteTests/SkillModelPickerSnapshotTests.swift) |

## 历史回归

| 场景 | 容易漏掉的操作 | 复验判据 | 依据 |
| --- | --- | --- | --- |
| iPhone 长会话顶部虚化 | 首次打开自动贴底，在底部短划并松手，再滚到开头、回到底部，退出后重进 | 同一位置的正文坐标与顶部虚化保持一致，状态栏不突然透字。贴顶时首条消息清晰，手动滚过开头才能恢复虚化也算回归 | [#1779](https://github.com/gaixianggeng/mimi-remote/issues/1779) · [时间线回归](../../ios/MimiRemote/Tests/MimiRemoteTests/ConversationTimelineRuntimeRegressionTests.swift) |
| iOS Antigravity 会话切换模型 | 让同一型号在账号目录只提供 Low 和 High，在当前会话另提供 Max。选 Max 后发送，再打开另一个会话 | 模型面板与实际发送的档位一致。新会话仍使用自己的默认值，迟到的旧回执不能覆盖用户为下一轮选择的档位 | [会话与发送参数回归](../../ios/MimiRemote/Tests/MimiRemoteTests/AgyReplayReadConnectionTests.swift) |
| iPhone HTML 预览 | 将同一长页放在末条回复的两段文字之间，聊天贴底时放大、收起工具栏、操作网页再返回 | 比较可见正文时同时核对页首和聊天输入区，避免增加卡片高度却把页首推到屏幕外。关闭和恢复按钮在网页触摸区域之外，返回保留选择 | [#1757](https://github.com/gaixianggeng/mimi-remote/issues/1757) · [预览回归](../../ios/MimiRemote/Tests/MimiRemoteUITests/AgyHTMLPreviewUITests.swift) |
| iOS MCP 扩展授权 | 在「更多授权选项」分别快速双击「本会话允许」和「始终允许此工具」的中心与下沿，再取消并改选另一范围 | 每次连点都停在确认页，能看清服务、工具和有效范围。确认键避开原选项热区。取消保留原卡片，只有另点确认键才提交 | [#1773](https://github.com/gaixianggeng/mimi-remote/issues/1773) · [审批交互回归](../../ios/MimiRemote/Tests/MimiRemoteUITests/MimiRemotePhysicalSmokeUITests.swift) |
| iOS 失败消息重试 | 在首次重试尚未返回时再次点按，等新回复回显 | 同一条消息只重新提交一次，原气泡更新为已确认，列表不重复插入。再次失败后仍能重试 | [重试回归用例](../../ios/MimiRemote/Tests/MimiRemoteTests/ConversationSendNavigationTests.swift) |
| iPad 编辑长草稿时开关侧栏 | 在末尾和中间编辑，跨过 860 点宽度来回缩放，收放输入卡，再试选择和拼音组词。分别在键盘展开和收起时回看长稿中段，开关侧栏、在 875 和 935 点间反复缩放，再缩到 472 点后恢复全屏 | 原本可见的插入点重排后仍可见，无需再输入。快速续写不漏字且落在原位置，待选拼音仍可选词，主动回看时同一段文字仍在视野内，收起的键盘不会弹回 | [复现与验收](https://github.com/gaixianggeng/mimi-remote/issues/1733) · [编辑器回归](../../ios/MimiRemote/Tests/MimiRemoteTests/MessageTextSelectionTests.swift) · [布局切换](../../ios/MimiRemote/Tests/MimiRemoteTests/WorkbenchLayoutModeCommitTests.swift) |
| iOS「我的」页剩余额度 | 最大辅助字号下展开和收起 iPad 侧栏，换用长电脑名，观察刷新前后 | 标题和电脑名可换行，文字与刷新热区分开，刷新中仍有读屏名称。普通字号空间充足时保持同一行 | [#1734](https://github.com/gaixianggeng/mimi-remote/issues/1734) · [额度布局回归](../../ios/MimiRemote/Tests/MimiRemoteTests/TokenUsageCardSnapshotTests.swift) |
| iOS 紧凑「我的」浮层 | 在窄窗口和手机上切换中英文、常规与最大辅助字号，查看单个和多个额度并刷新 | 标题、比例、重置时间和空状态跟随系统字号，长文能换行。刷新按钮保留至少 44 pt 的热区，刷新时位置稳定。普通字号半高浮层仍能展示会话偏好 | [#1738](https://github.com/gaixianggeng/mimi-remote/issues/1738) · [紧凑额度回归](../../ios/MimiRemote/Tests/MimiRemoteTests/TokenUsageCardSnapshotTests.swift) |
| iPad 横竖屏轮换 | 在长会话编辑短稿和长稿，保持键盘展开或先收起，在跟随末尾和回看旧消息时分别往返旋转。iPad mini 再选一条旧回复，转屏后点回到底部。大屏 iPad 还要在短对话中保留长草稿和键盘，停在第二条消息，转到能显示全文的竖屏再转回，连续两轮。再分别在拼音选词中、键盘打开后进入详情浮层时转屏，转横后关闭详情 | 输入栏与回底按钮紧邻键盘或底部安全区，回看时原文仍可见，即使竖屏能显示全文，转回后也保留原阅读位置。点击回底后末条消息完整显示在输入栏上方。旋转保留草稿，无需打字即可按新宽度调整高度。双栏下不中断组词，打开的详情面板可继续查看和关闭 | [#1424](https://github.com/gaixianggeng/mimi-remote/issues/1424) · [布局回归](../../ios/MimiRemote/Tests/MimiRemoteTests/WorkbenchLayoutModeCommitTests.swift) · [时间线底距](../../ios/MimiRemote/Tests/MimiRemoteTests/ConversationTimelineCollectionLayoutTests.swift) · [阅读位置](../../ios/MimiRemote/Tests/MimiRemoteTests/ConversationTimelineHistoryScrollTests.swift) |
| iOS 工作区助手筛选 | 让「全部助手」先加载至末页，在单助手中出现较早开始的运行会话，切回并左右滑动工作区，再展开列表 | 运行中的会话在两个筛选中都能从「进行中」找到。混排超过首批条数时仍可见，展开不重复，结束后按时间归位，已删除会话不因旧缓存回来 | [#1602](https://github.com/gaixianggeng/mimi-remote/issues/1602) · [筛选与横滑回归](../../ios/MimiRemote/Tests/MimiRemoteUITests/WorkspaceSwipePerformanceUITests.swift) |

## 如何更新

- 由主 Agent 将有复用价值的反馈写成「适用场景、触发操作、可观察判据、依据」。合并同类记录。规则变化时修订旧条目，写清范围和新的依据。
- 设计约定链接到当前规格。历史回归附复现依据、测试或已核实的 Issue。用户明确认可或否定的设计另记为「已确认偏好」，保留适用平台和理由，不把一次性的取舍或验收者个人看法推广到全局。
- 有可公开的脱敏对照图时可链接并说明差异。没有公开材料时用可复现的观察描述，不写入原始对话、真实用户数据、设备信息或本地路径。任务状态和待办仍由 GitHub Issues 管理。
