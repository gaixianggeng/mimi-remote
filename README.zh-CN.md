<p align="center"><a href="artifacts/designs/mi-loop/README.md"><img src="ios/MimiRemote/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-ios-marketing-1024x1024@1x.png" alt="Mimi Remote 的 mi 回环字标与设计母版" width="112" /></a></p>

<h1 align="center">Mimi Remote</h1>

<p align="center"><strong>电脑继续跑，手机接着聊。</strong></p>

<p align="center">在 iPhone 和 iPad 上遥控电脑里的 <strong>Codex</strong>、<strong>Claude Code</strong>、<strong>Antigravity</strong> 与 <strong>DeepSeek Harness</strong>。<br/>Agent 继续留在你的 Mac、Windows 或 Linux 电脑上干活，你在手机上看进度、回消息、批权限、审改动。<br/>双端免费开源 · 可选 Mimi 中转 · 无需 Mimi 账号。</p>

<p align="center"><a href="README.md">English</a> · <a href="https://remote.code89757.com/?lang=zh">官网</a> · <a href="https://remote.code89757.com/start/?lang=zh">安装指南</a> · <a href="https://remote.code89757.com/updates/?lang=zh">更新日志</a> · <a href="https://apps.apple.com/us/app/mimi-remote/id6778076511">App Store</a> · <a href="https://testflight.apple.com/join/jhGPbSk6">TestFlight</a> · <a href="https://github.com/gaixianggeng/mimi-remote/releases/latest">电脑端安装包</a></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/progress-zh-dark.webp" />
    <img src="web/assets/demo/progress-zh-light.webp" alt="iPhone 上的实时进度视图，展示当前步骤与工具输出" width="30%" />
  </picture>
  &nbsp;&nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/ipad-zh-dark.webp" />
    <img src="web/assets/demo/ipad-zh-light.webp" alt="iPad 多栏工作台：项目、进行中会话与实时对话同屏展示" width="64%" />
  </picture>
</p>

Agent、项目文件和会话记录全部留在你自己的电脑上。Mimi Remote 通过可信局域网、Tailscale、自建 Tailcat 或可选的 Mimi 中转连到电脑，把对话、工具步骤、子 Agent 进度、审批和代码改动做成适合手机和 iPad 的原生界面。这是独立第三方项目，与 OpenAI、Anthropic、Google、DeepSeek 和 Tailscale 没有隶属或背书关系。

## 能做什么

- **看它干活：**实时查看回复、工具步骤、本轮任务清单与子 Agent 执行进度；电脑上开始的会话在手机上直接接着聊，不用重新交代项目背景。
- **随时插手：**直接回答 Agent 的提问，批准或拒绝命令，排好下一条指令，或随时中断正在运行的回合。审批与提问留在会话内，开启通知后只在本轮结束时提醒一次。
- **审阅并收尾：**使用 Codex 时可以直接查看代码 diff，并在 App 里完成 Worktree 与 Git 操作。
- **一个 App 管四个助手：**统一遥控 **Codex**、**Claude Code**、**Antigravity（`agy`）** 与 **DeepSeek Harness**，各自能力见[运行时](#运行时)。
- **一部手机管多台电脑：**为多台 Mac、Windows 或 Linux 电脑配对独立凭据，在「设备」页随时切换；会话仍归属各自的电脑。
- **两种屏幕都顺手：**iPhone 是紧凑会话界面，iPad 是多栏工作台。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/ask-zh-dark.webp" />
    <img src="web/assets/demo/ask-zh-light.webp" alt="在 iPhone 会话内直接选择方案回答 Agent 提问" width="31%" />
  </picture>
  &nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/approve-zh-dark.webp" />
    <img src="web/assets/demo/approve-zh-light.webp" alt="在请求审批模式下查看命令并决定批准或拒绝" width="31%" />
  </picture>
  &nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="web/assets/demo/review-zh-dark.webp" />
    <img src="web/assets/demo/review-zh-light.webp" alt="在 iPhone 上查看代码改动与测试结果" width="31%" />
  </picture>
</p>

<p align="center"><sub>截图使用示例数据，不含真实工作区或凭据，并随 GitHub 深/浅色主题自动切换。App 支持简体中文和英文。</sub></p>

## 运行时

| 运行时 | 移动端能力 | 配置 |
| --- | --- | --- |
| **Codex** | 主运行时：会话、实时进度、子 Agent、审批、任务控制、改动审阅与 Worktree/Git 工具。 | 安装并登录 [Codex CLI](https://learn.chatgpt.com/docs/codex/cli)（Mac 上也可用 ChatGPT 桌面版）。 |
| **Claude Code**（实验） | 会话、本轮任务清单、前后台子 Agent 与审批；不支持目标、归档和 fork。 | 安装并登录 [Claude Code](https://code.claude.com/docs/en/quickstart)。Mimi Remote Mac 与 Windows 安装包已内置 Claude 适配器（Mac 检测到已登录后自动开启，其他宿主手动开启）；Linux 和 Homebrew 宿主需单独安装旧 bridge（[Skill 步骤](packaging/skill/install-mimi-remote/SKILL.md)）。 |
| **Antigravity**（实验） | 新建会话、实时计划、子 Agent / swarm 进度与审批。 | 登录 Antigravity CLI（`agy`）。Linux 用户需[安装可选适配器并启用通道](bridges/agy-acp/README.md#linux)。 |
| **Pi Coding Agent**（实验） | 手机与电脑终端双向续聊、实时回复和中断。仅文本，发送需 Turbo。 | macOS / Linux 用户需[单独安装适配器与 Pi 扩展](bridges/pi/README.md)，默认关闭。 |
| **DeepSeek Harness** | 文本会话、本轮清单、团队任务与按授权只读查看成员活动；不支持附件、Skills、目标和归档。 | 在宿主上运行 Harness，再从 Mimi Remote Mac 连接；执行权限由 Harness 自己管理。 |

在支持附件的对话里，可通过「文件」添加 UTF-8 文本（包括无扩展名文件）、PDF、DOCX、XLSX、PPTX、ODT、ODS、ODP、ZIP 和常见图片。单个文件上限为 20 MiB。原件缓存在配对的电脑上，助手收到最多 128 KiB 的文字预览或缩略图。PDF 最多附 4 张页面图，动图只取首帧，ZIP 只提供文件名和大小。新格式需要同时更新移动端和电脑端。

技术细节：[Claude 适配器](bridges/claude-sdk/README.md) · [旧 Claude bridge](docs/claude-bridge-architecture.md) · [Antigravity 适配器](bridges/agy-acp/README.md) · [DeepSeek Harness 接入协议](docs/deepseek-harness-protocol.md)。

## 快速开始

环境要求：**iOS / iPadOS 18+** 的 iPhone 或 iPad，以及连接期间保持唤醒的电脑：**macOS 15+**、**Windows 10/11 x64**，或 **Linux**（x86_64 / ARM64，需 systemd 用户会话）。可直接查看网页版[安装指南](https://remote.code89757.com/start/?lang=zh)，或按以下步骤配置：

1. **在电脑上登录助手**：例如 [Codex CLI](https://learn.chatgpt.com/docs/codex/cli)（Mac 上也可用 ChatGPT 桌面版）、Claude Code 或 Antigravity CLI（`agy`）。
2. **安装电脑端宿主**（前往 [Releases](https://github.com/gaixianggeng/mimi-remote/releases/latest)）：
   - **Mac**：打开 `Mimi-Remote-Mac.dmg`，将 **Mimi Remote Mac** 拖入「应用程序」并启动；统一主窗口会引导选择代码目录、检查助手状态并展示配对二维码。
   - **Windows**：运行 `Mimi-Remote-Setup` 安装程序，随后在任务栏右下角托盘中管理连接与配对。
   - **Linux**：解压 `linux` 归档并按安装脚本部署（Linux 托盘与管理终端已支持中英文自动切换）。
   校验、升级与回滚详见[安装文档](docs/install-upgrade-rollback.md)。
3. **安装移动端 App**：在 [App Store](https://apps.apple.com/us/app/mimi-remote/id6778076511) 下载、加入 [TestFlight](https://testflight.apple.com/join/jhGPbSk6)，或[从源码构建](ios/MimiRemote/README.md)。主屏图标名称为 **mimi**。
4. **扫码配对**：用 App 扫描电脑端窗口（或菜单栏 / 托盘配对入口）的二维码。无法扫码时可复制配对链接到 App 粘贴，或在终端运行 `agentd pair --qr-only` 仅显示二维码而不打印长期访问码。
5. **进入工作区**：连上电脑后，点击代码目录中的任意项目即可接续已有会话或发起新会话。

添加其他电脑重复以上步骤即可。想让 Codex 自动完成安装、升级或排障，可使用 [install-mimi-remote Skill](packaging/skill/install-mimi-remote)。

## 和远程桌面、SSH 终端有什么不同

| | 远程桌面 | SSH + tmux | Mimi Remote |
| --- | --- | --- | --- |
| 手机上看到什么 | 整个电脑屏幕，要放大才看得清 | 终端里的字符 | 为手机排版的对话、工具步骤、审批和代码改动 |
| 怎么回复和审批 | 在小屏幕上点鼠标、打字 | 在终端里打字、按键 | 原生输入框和按钮 |
| 会话本轮结束时 | 没有提醒 | 要另外配置 | 一条锁屏推送提醒 |
| 第一次怎么连 | 装远程控制软件并登录 | 开 SSH、配密钥、装 tmux | 电脑上装 Mimi Remote，手机扫码 |

Mimi Remote 只遥控 Agent 会话。要在手机上操作整台电脑或任意命令行，远程桌面和 SSH 终端更合适。

## 工作原理

```mermaid
flowchart LR
    Mobile["Mimi Remote<br/>iPhone / iPad"] <-->|"局域网 / Tailscale / Tailcat<br/>或 Mimi 中转"| Host["你的电脑<br/>agentd 网关"]
    Host <--> Codex["Codex App Server"]
    Host <--> Claude["Claude Code 适配器<br/>可选"]
    Host <--> Agy["Antigravity 适配器<br/>可选"]
    Host <--> DeepSeek["DeepSeek Harness<br/>可选"]
```

电脑上的 `agentd` 负责验证 App 连接并路由到所选运行时；无需 Mimi 账号，也不在云端托管会话。`agentd` 只应在私有网络中访问，不要把它的明文 HTTP 端口暴露到公网。

新会话默认使用**「完全文件访问」**权限档位，Agent 执行命令和修改文件时不会逐条询问；需要逐条确认时，可在 App 设置的「默认权限」中改为**「请求审批」**。风险说明见 [SECURITY.md](SECURITY.md)。

Mimi Remote 是会话客户端，不是远程 Shell，也不在 iOS 上运行 Agent。Codex Desktop 普通「This Mac」模式里的会话不会共享；要在移动端接着用，请按[共享 App Server](docs/shared-ssh-app-server.md) 接入 Desktop。

<details>
<summary><strong>展开查看：Windows 代理、自建 Tailcat / Mimi 中转与推送通知细节</strong></summary>

- **Windows 本机 loopback 与系统代理：**Windows 上的 Codex App Server 只监听本机 loopback WebSocket（`127.0.0.1`），不向局域网直接开放。电脑通过不需要认证的 Windows 系统代理（如本机代理软件）上网时，Mimi Remote 启动的 Codex 与 Claude 会自动使用它，代理开关后也随之生效；不支持需要 407 认证挑战的上游代理（含 NTLM / Negotiate），此类环境请在 `codex.env` 或 `claude.env` 中配置可直接使用的代理。
- **自建 Tailcat 与可选 Mimi 中转：**Mac、Windows 与 Linux 宿主均提供可选的自建 Tailcat 连接（默认关闭），无需手机安装 Tailscale 即可直连宿主；Windows 上也无需开启局域网或新增防火墙规则（在托盘控制面板开启 Tailcat 并在配对时选择 Tailcat 即可）。连接先经 DERP 中继完成发现与初始握手，网络允许时将端到端加密流量切换为直连，无法直连时继续经中继转发；即使转为直连，中继仍会处理建连所需的网络元数据。自建 Tailcat 默认使用 Tailscale 运营的中继（也可改为自建中继）；可选的 Mimi 中转使用开发者运营的订阅与中继服务，仅转发端到端加密数据包，无法读取工作内容。
- **本轮结束通知：**首次查看运行中会话时可按需开启通知。推送服务仅接收 APNs 设备 Token、电脑与会话的随机编号和匿名短标签、运行时与事件类型（完成、失败或中断）及过期时间，不接收提示词、代码或会话内容，详见[隐私政策](docs/privacy-policy.md)。

</details>

## 常见问题

**手机要登录 OpenAI、Anthropic 或 Google 账号吗？**\
不用。App 只连接你配对的电脑，Agent 直接使用电脑上已登录的 CLI 凭据，Mimi Remote 不接触这些账号信息。

**电脑要一直开着吗？**\
要。Agent 在你的电脑本地运行，连接期间电脑需要保持唤醒与联网。

**会话保存在哪里？**\
留在你的电脑上，由 Codex、Claude Code、Antigravity 或 DeepSeek Harness 各自保存。Mimi Remote 没有云账号，也不托管会话。

**不在同一个 Wi-Fi 时怎么连？**\
可通过 Tailscale、自建 Tailcat 或可选的 Mimi 中转连接，详见[工作原理](#工作原理)。

**收费吗？**\
App 与电脑端免费开源，局域网、Tailscale 和自建 Tailcat 连接永久免费。可选付费的 **Mimi 中转** 让你跨网络也能连上自己的电脑，无需安装额外联网工具：**月付 ¥18、年付 ¥128，仅在中国大陆 App Store 提供**（两档方案均含 7 天免费试用，每个 Apple ID 在订阅组内仅一次，实际扣款以 Apple 购买确认页为准）。每个订阅最多支持 3 台电脑、5 台手机或平板；同一 Apple ID 可恢复权益，但新手机或平板需重新配对各台电脑，地址和凭据不会同步。其他店面仍可使用免费连接。详见[订阅条款](docs/terms-of-use.md)。模型用量算在你电脑上各助手的账号内。

**和官方的手机远程功能有什么不同？**\
官方功能各自服务自家 Agent。Mimi Remote 在一个原生 App 里同时接入 Codex、Claude Code、Antigravity 与 DeepSeek Harness，兼容 Mac、Windows 和 Linux 多机切换，提供 iPad 多栏工作台，并且代码全部开源。

## 参与开发

仓库包含 SwiftUI iPhone / iPad App、Go `agentd` 宿主、Mac 原生应用（主窗口与菜单栏）、Windows 原生应用与托盘、Linux 托盘（中英文），以及 Claude SDK、旧 Claude bridge 与 Antigravity ACP 适配器。检查与约定见 [CONTRIBUTING.md](CONTRIBUTING.md)，移动端构建见 [iOS 构建说明](ios/MimiRemote/README.md)。维护者在正式发布前运行 `bash ./scripts/verify-release.sh`。

Bug 和建议请提交 [GitHub Issue](https://github.com/gaixianggeng/mimi-remote/issues/new)，安全问题按 [SECURITY.md](SECURITY.md) 私下报告，使用帮助见[支持说明](docs/support.md)。

## 许可

Mimi Remote 自有代码与文档采用 [GPLv3，并附商店分发额外许可](LICENSE)。[Claude bridge](bridges/claude/LICENSE) 为 GPLv3-only。第三方许可见 [NOTICE.md](NOTICE.md) 和 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。代码许可不包括 Mimi Remote 名称和图标的使用权，详见[商标政策](TRADEMARKS.md)和[使用条款](docs/terms-of-use.md)。
