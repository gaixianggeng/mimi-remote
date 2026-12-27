# Mimi Remote 隐私政策 / Privacy Policy

生效日期 / Effective date：2026-12-13

## 中文

### 目标

本政策说明 Mimi Remote iPhone、iPad 与 Mac Catalyst 客户端如何处理数据。Mimi Remote 是连接用户自有或获授权电脑（macOS、Windows 或 Linux）开发环境的独立第三方开发者工具，不提供 AI 模型、AI 订阅、云端代码执行、VPN 或开发者运营的项目托管服务。

### 方案

Mimi Remote 不需要 Mimi 账号，不收集邮箱、密码或手机号。App 与电脑端免费开源；局域网、Tailscale 和自建 Tailcat 连接继续免费。可选付费的「Mimi 中转」和消息通知服务由开发者运营，仅处理提供相应功能所需的数据。App 不包含广告或第三方分析 SDK，不出售数据，不将数据用于跨 App 或网站追踪。

App 仅在完成用户明确请求时处理以下数据：

- 连接资料：用户配置的 `agentd` 地址、连接名称与访问 Token。Token 保存在系统 Keychain 中。使用 Tailcat 连接时，本机 Tailcat 客户端密钥与连接地址也保存在 Keychain 中。
- 本地状态：语言、外观、权限偏好、最近工作区、会话索引、恢复路由、待发送草稿及诊断历史。
- 开发内容：提示词、会话、代码、Diff、图片、日志和工具结果仅供设备与用户配置的电脑处理。托管中继可能转发其端到端加密数据包，开发者无法读取内容。
- 本地通知：仅保存打开指定连接、项目和会话所需的路由标识，不包含 Token、消息正文或工作目录。

### 实现

#### 用户配置的电脑与外部工具

Mimi Remote 直接连接用户手动输入或扫码导入的 `agentd`。`agentd` 在用户控制的计算机上调用用户自行安装、配置并登录的兼容开发运行时。相关工具可能按照用户与其提供方之间的条款处理提示词、代码和输出。Mimi Remote 开发者不接收这些内容，也不托管第三方账号凭据。

连接可使用局域网、Tailscale 等私有网络、自建 Tailcat、Mimi 中转或用户配置的 HTTPS 地址。Mimi Remote 运营的托管中继仅转发端到端加密的数据包，不解密、查看或保存工作内容。其他网络基础设施提供方可能按照其自身政策处理加密连接所必需的网络元数据。

#### 自建 Tailcat 连接（可选，默认关闭）

App 内置 Tailcat 客户端。Tailcat 是 Tailscale 发布的开源点对点连接库。只有用户在电脑端的 Mimi Remote 中开启 Tailcat 并扫码配对后，App 才会使用这条连接。

- 连接经 WireGuard 端到端加密。每次连接都会先通过 DERP 中继服务器发现对端并完成初始握手，随后在网络允许时将加密流量切换为设备与电脑的点对点直连；无法直连时继续经中继转发。
- 默认中继是 Tailcat 上游提供、由 Tailscale 运营的公共中继；用户也可以在电脑端改为自己配置的中继。Mimi Remote 开发者不运营默认中继，也不接收经中继转发的内容。
- 中继服务器无法读取连接内容，但会处理建立连接及转发所需的网络元数据，例如双方 IP 地址、连接公钥、连接时间和流量大小，并按其运营方的政策处理。即使流量随后转为直连，初始连接阶段也会联系中继并产生这些网络元数据。

#### Mimi 中转（可选订阅）

Mimi 中转（Mimi Relay）让不在同一 Wi-Fi 的设备连接自己的电脑，无需安装其他联网工具。它包含开发者运营的控制面（核验订阅和管理设备授权的服务）与 DERP 中继。

订阅销售范围仅为中国大陆 App Store（含通过 Apple 官方优惠码兑换获得的订阅）。在正式提交 App Store 审核前夕及正式上架后，新增开通与新设备接入一律以有效订阅为准；早期 TestFlight 内测阶段曾向内测用户发放少量自定义内测兑换码（这不代表在其他店面销售订阅），其首次开通将随之停止。首次开通关闭后，在有限过渡期内，已绑定设备的旧内测凭据仅用于既有设备的权益续签以及查看或移除已绑定设备，不用于新设备开通或新增电脑配对；过渡期结束后停止使用。使用或续签旧内测兑换码时，App 会将其保存在设备 Keychain 中，并在验证或管理已绑定设备时发送给控制面；控制面只保存兑换码的 SHA-256 散列、备注批次、到期、撤销和首次使用时间，不记录使用者身份。控制面与中继部署在中国大陆的云服务器上。

购买、恢复购买和刷新权益时，App 向控制面发送 Apple 签名的 App 交易与订阅交易数据。控制面验证签名后保存 App 交易标识的 SHA-256 散列、订阅商品与交易标识、购买环境、权益状态、到期与撤销时间，以及状态更新和签名时间。Apple 订阅通知还会留下通知标识、类型、子类型、签名时间与处理结果，用于更新权益和防止重复处理。购买与扣款由 Apple 处理；开发者不接收支付卡资料或 Apple ID 登录凭据。

同一 Apple ID 可以恢复订阅权益。恢复购买不恢复或同步电脑连接地址、Tailcat 私钥或 `agentd` Token；新手机或平板需要对每台电脑重新接入。

登记、配对和管理设备时，控制面处理随机安装编号、设备类型、设备与主机编号、双方连接公钥（包括临时配对节点公钥）、配对请求与会话编号，以及专用于托管连接的授权凭据。保存的安装编号与授权凭据为 SHA-256 散列；控制面还保存登记、配对、授权关系、策略版本和相关创建、到期、完成或撤销时间。这些记录可关联同一订阅及其设备，不等于无法关联个人的数据。控制面不接收 Tailcat 私钥、完整连接地址、`agentd` Token、提示词、代码、对话或文件内容。

为诊断连接可用性，App 发送随机事件编号、连接路径、成功或失败、耗时区间、粗粒度错误分类、适用时的中继区域代码和 App 版本。控制面记录接收时间；事件记录不保存订阅编号、设备编号或 IP 地址。中继区域代码表示中继位置，不是设备定位。事件按 30 天保留窗口每日清理，超过窗口的记录在下一次清理时删除。

数据连接使用 Tailcat，通过 WireGuard 端到端加密。能直连时点对点传输，否则由 Mimi 运营的 DERP 中继转发。中继无法读取内容，但会处理双方 IP 地址、连接公钥、连接时间和流量大小。官方中继只接受有效订阅（含通过 Apple 官方优惠码兑换的订阅）下已登记并获授权的设备节点（包括有效配对期间的临时节点）；在有限过渡期内，也接受首次开通关闭前已绑定且仍有效的旧内测凭据名下既有授权节点。

控制面应用关闭常规请求日志，但会记录服务错误用于排障。设备、主机、配对、白名单和授权凭据散列在权益到期后保留 90 天；权益被退款或撤销时，从撤销生效时间计算。超出窗口的记录在下一次每日清理时删除。Apple 通知去重记录从接收起保留 90 天。超过保留期后再次开通，需要重新登记并启用中转；这不会删除电脑或手机上保存的免费连接。

匿名权益状态、交易核验字段及节点归属保留最小核验记录，用于恢复购买、防止旧退款交易重放和防止他人冒用已登记的节点。这些最小记录没有固定的自动删除期限。你可以通过本政策末尾的邮箱申请查阅、更正或删除；开发者验证权益或节点控制权后处理申请，不要求提交连接私钥或电脑访问 Token。目前没有一键删除全部服务记录的功能。运维备份仅用于恢复，受访问限制；从备份恢复服务后会再次执行到期清理。

在 App 的「Mimi 中转」设备列表中移除设备，会撤销其托管授权并释放名额，相关电脑授权在策略更新或现有策略失效后停止生效。移除不会抹除控制面的登记和配对历史，也不会删除电脑上的项目或会话。建议在订阅有效期内移除不再使用的设备；权益到期或撤销后，当前设备管理功能也不可用。

取消自动续费不会立即删除记录或立即终止已付费期间的权益。权益到期且无有效宽限期，或权益被撤销后，控制面停止提供托管授权；历史记录仍按上述方式保留。卸载 App、忘记本地电脑连接或取消订阅均不等于删除控制面记录。需要就这些记录提出隐私或删除请求时，请通过本政策末尾的邮箱联系开发者；目前没有一键删除全部控制面历史的功能。

#### 消息通知

消息通知偏好默认开启。首次查看运行中的会话时，如尚未授权，App 会显示一次可关闭的提示。点按开启或主动设置定时提醒时，App 才会请求系统权限。已授权后，App 会在每台支持多电脑通知的已配对电脑上分别登记会话结束通知。切换电脑不影响其他来源。各来源凭据分别保存在本机钥匙串中。忘记电脑时仅撤销该来源的通知凭据。新版仅在本轮完成、失败或中断时提醒。审批、提问和等待状态留在会话内。旧版设备仍可能接收下文列出的审批和等待通知。用户可以在 App 设置关闭消息通知，也可以在系统设置管理通知权限。旧版明确关闭的选择会保留。

为让你点开完成通知时先读到回复，你的电脑可在内存中暂存 Codex 或 Claude 的回复快照，最多 32 条，每条不超过 32 KiB，最长 1 小时，服务重启后清空。App 还可在受系统文件保护、不参与备份的私有缓存中保存最多 32 条已完成的回复。App 只使用写入未满 24 小时的缓存，下次启动或写入时清理过期文件。关闭消息通知会清理 App 的回复缓存，忘记电脑会清理该电脑的缓存。

每次点开通知，App 都要先通过私有连接向来源电脑重新确认会话访问权限，才能显示回复预览，包括本机已有的缓存。回复正文不会放入推送，也不会发给通知服务、Apple 或通知扩展。

官方通知服务不需要额外授权弹窗。自定义服务需要确认具体服务地址，地址变化后重新确认。开启后，实时发送给该服务的字段仅限：

- 签发推送凭据时：协议版本（`version`）、APNs 环境（`environment`：`production` 或 `sandbox`）、凭据类型（`kind`）、本次安装的 APNs 设备 Token（`device_token`），以及随机安装标识（`installation`）。服务将设备 Token、安装标识的加盐 SHA-256 摘要、Topic、环境与到期时间封装为加密的不透明推送凭据（`ticket`）返回，由你的电脑保存。撤销凭据时仅发送协议版本与该加密凭据。
- 投递通知时：协议版本（`version`）、加密推送凭据（`ticket`，仅供服务实时解密出 APNs Token 与环境，不写入转发给 Apple 的通知负载）、随机安装/设备标识（`device_id`）、一次性通知/动作编号（`action_id`，另取其加盐 SHA-256 摘要作为 APNs 折叠标识）、连接档案标识（`profile_id`，由电脑端 `agentd` 安装标识经加盐 SHA-256 取前 16 位十六进制生成，用于在 App 内路由到对应连接档案）、电脑与会话的匿名短标签（`host_tag`、`session_tag`，加盐 SHA-256 大写十六进制摘要）、运行时类型枚举（`runtime`：`codex`、`claude` 或 `deepseek`；其中 `deepseek` 仅在经 Mimi 提交的回合结束时发送完成、失败或中断提醒）、事件类型枚举（`event`：待审批、审批已处理、回合完成、回合失败、回合中断，以及仅限 `claude` 的等待提醒）、审批类型枚举（`approval_kind`，仅审批事件携带：命令、补丁、权限、用户输入或信息征询；消息提醒为空），以及请求过期时间（`expires_at`）。
- 不会离开用户设备的包括：提示词、回复、模型输出、完整命令、文件路径、diff、源码、文件内容、会话历史、主机名、项目名、会话标题，以及 `agentd` 访问 Token。
- 用户的「允许」与「拒绝」不经过该服务，仍由设备通过私有网络直接提交给自己的 `agentd`。

该提醒服务由 Mimi Remote 开发者运营，实时处理与服务端持久保存严格区分：

- 实时处理与短暂内存状态（不持久落盘）：服务仅在签发、投递与进程内限速期间短暂处理请求来源 IP、从 `ticket` 解密出的 APNs 设备 Token，以及上述通知路由与枚举字段（含 `profile_id`、`device_id`、`action_id`、`host_tag`、`session_tag`）；进程内另统计不含 Token、凭据、`action_id` 或请求体的聚合计数、APNs 状态码与平均延迟。
- 服务端持久保存的数据：服务数据库不保存 APNs 设备 Token、原始安装标识、通知负载、`profile_id`、`device_id` 或 `action_id`；仅持久保存已撤销（或经 APNs 回报已失效）推送凭据的随机标识（`ticket_id`）及其原到期时间（通知与实时活动启动凭据最长 30 天，实时活动更新凭据最长 24 小时），到期后由周期清理任务删除。此外，运维侧保留不含请求体的结构化错误日志（7 天）与聚合成功率、延迟指标（30 天）。

关闭开关后，App 立即停止本地自动任务通知，并注销远程通知。远程注销失败时保留必要凭据以便重试，设置页显示“远程通知关闭未完成”。关闭不会影响会话内审批，也不会取消用户主动设置的定时会话提醒。

#### 锁屏与灵动岛实时活动

新版不再启动锁屏或灵动岛实时活动。升级后 App 会结束旧活动并撤销相关凭据。以下内容仅适用于仍开启实时活动的旧版设备。

- 实时发送给通知服务的字段仅限：系统为实时活动分配的启动或更新推送 Token（签发流程同上，换取加密推送凭据 `ticket` 后由电脑保存）、协议版本（`version`）、活动事件枚举（`event`：启动、更新或结束）、状态枚举（`status`：运行中、待你处理、已完成或失败）、运行中与待你处理的会话数（`running_count`、`needs_you_count`）、本轮开始时间（`started_at`）、匿名焦点会话短标签（`focus_session_tag`），启动时的属性类型（`attributes_type`）与匿名电脑短标签（`attributes.host_tag`），以及过期时间（`expires_at`）和适用时的失效/移除时间（`stale_date`、`dismissal_date`）。连续的更新或结束请求会在通知服务内存的 5 秒合并窗口内短暂暂存，以便仅发出最新状态。
- 会话标题、项目名和电脑名从设备上的本机缓存读取，只在本机显示，不发送给通知服务或 Apple。
- 关闭开关、关闭消息通知或删除对应的电脑时，App 会结束锁屏上的实时活动，并撤销相关推送凭据。

通知服务实时处理与持久保存这些请求的方式与消息通知相同。

#### 系统权限

- 相机：仅在用户打开配对扫码页，或在消息输入框中明确选择“相机”时使用。拍摄的照片会先在设备上重新编码并作为消息附件处理，不会自动保存到系统照片图库，也不会在后台使用相机。
- 麦克风与语音识别：仅在用户主动录入语音时使用。用户可以选择设备端或 Codex 转写。设备端模式使用系统 SpeechAnalyzer 实时处理；系统可能下载并维护语言模型，但录音不会发送到模型提供方。Codex 模式会把录音发送到用户配置的主机，再由 `agentd` 使用用户自己的 Codex 登录态请求转写；相关处理受用户与服务提供方之间的条款约束。Mimi Remote 开发者不接收这些录音。
- 照片与文件：仅处理用户通过系统选择器明确选择的内容；内容随后按用户指令发送到其电脑上的运行时。
- 添加到照片图库：仅在用户于「加入用户群」页点击保存时，把开发者微信二维码写入照片图库。App 只申请添加权限，不读取图库内容。

拒绝上述权限不会阻止用户通过手动输入、键盘输入或其他不需要该权限的方式使用对应核心功能。

#### 保留、删除与撤回权限

- 在 App 的「设备」页（或设置中的「电脑连接」）选择「忘记这台电脑」或删除连接档案，会删除对应本地配置和 Keychain Token。
- 用户可以在系统设置中随时撤回相机、麦克风、语音识别、照片和本地网络权限。
- 删除 App 会删除其沙盒中的配置和缓存。为确保连接凭据被明确删除，建议先在 App 内忘记所有连接；Keychain 项在卸载后的保留行为由 Apple 操作系统决定。
- Mimi Remote 不托管工作内容。托管连接的服务记录与移除设备的处理见上文；本地删除不会自动删除这些服务记录。

### 风险与优化

用户应只连接自己拥有或获授权访问的电脑，并保护连接 Token、审核凭据、项目内容和日志。不要把 Token、真实 Tailnet 地址或私有代码提交到公开 Issue。

如果未来加入账号、云同步、其他遥测、崩溃上报或远程推送正文，本政策和 App Store 隐私披露会在功能上线前同步更新。

运营者为苏州盖庚科技有限公司（Suzhou Gaigeng Technology Co., Ltd）。隐私问题和数据请求请联系：`gaixg94@gmail.com`

## English

### Purpose

This policy explains how the Mimi Remote client for iPhone, iPad, and Mac Catalyst handles data. Mimi Remote is an independent third-party developer tool that connects to a computer (macOS, Windows, or Linux) you own or are authorized to use. It does not provide AI models, AI subscriptions, cloud code execution, a VPN, or developer-operated project hosting.

### Approach

Mimi Remote requires no Mimi account and does not collect email addresses, passwords, or phone numbers. The app and computer software are free and open source; local-network, Tailscale, and self-hosted Tailcat connections remain free. The optional paid Mimi Relay and message notification service are operated by the developer and process data needed for those features. The app contains no advertising or third-party analytics SDK, does not sell data, and does not use data for tracking across apps or websites.

The app processes the following data only to perform actions you request:

- Connection data: the `agentd` address, connection name, and access token you configure. Tokens are stored in the system Keychain. When you use the Tailcat connection, the app's Tailcat client key and connection address are also stored in the Keychain.
- Local state: language, appearance and permission preferences, recent workspaces, session indexes, restoration routes, queued drafts, and diagnostic history.
- Development content: prompts, conversations, code, diffs, images, logs, and tool results are processed only by your device and the computer you configure. The managed relay may forward their end-to-end encrypted packets; the developer cannot read the content.
- Local notifications: only routing identifiers needed to open a connection, project, and session are stored. Tokens, message bodies, and working-directory paths are excluded.

### Implementation

#### Your computer and external tools

Mimi Remote connects directly to an `agentd` endpoint that you enter or import by QR code. On your computer, `agentd` invokes compatible developer runtimes that you install, configure, and authenticate. Those tools may process prompts, code, and output under the terms between you and their providers. The developer of Mimi Remote does not receive this content or host third-party account credentials.

Connections may use a local network, a private network such as Tailscale, self-hosted Tailcat, Mimi Relay, or an HTTPS endpoint you configure. Mimi Remote's managed relay only forwards end-to-end encrypted packets; it does not decrypt, view, or store your work content. Other network infrastructure providers may process metadata needed for encrypted connections under their own policies.

#### Self-hosted Tailcat connection (optional, off by default)

The app includes a Tailcat client. Tailcat is an open-source peer-to-peer connection library published by Tailscale. The app uses this connection only after you turn on Tailcat in Mimi Remote on your computer and pair by scanning its QR code.

- The connection is end-to-end encrypted with WireGuard. Every connection first uses a DERP relay server for peer discovery and the initial handshake, then switches encrypted traffic to a direct peer-to-peer path when available. Otherwise, the relay continues forwarding that traffic.
- By default, the relay is the public relay provided by the Tailcat project and operated by Tailscale. You can switch to a relay you configure on your computer. The developer of Mimi Remote does not operate the default relay and does not receive content forwarded through it.
- Relay servers cannot read the connection content, but they process network metadata needed to establish and relay the connection, such as both peers' IP addresses, connection public keys, connection times, and traffic volume, under their operator's policies. The initial connection phase contacts the relay and produces this metadata even when traffic later moves to a direct path.

#### Mimi Relay (optional subscription)

Mimi Relay lets your devices connect to your own computer when they are on different Wi-Fi networks, without installing another networking tool. It includes a developer-operated control service for subscription verification and device authorization, and a DERP relay.

Subscriptions are sold only in the mainland China App Store (including subscriptions redeemed through Apple Offer Codes). Ahead of App Store submission for paid subscriptions and after launch, new activations and new device bindings require a valid subscription; first-time activation of custom legacy beta redemption codes issued to early TestFlight testers (which do not make subscriptions available for sale in other storefronts) will close. Once new activations close, during a limited transition period, legacy beta credentials on already-bound devices remain usable only for renewing existing entitlements and viewing or removing bound devices—not for activating new devices or pairing new computers—and will stop working when the transition period ends. When a legacy redemption code is used or renewed, the app keeps it in the device Keychain and sends it to the control plane during entitlement checks or management of bound devices. The control plane stores only its SHA-256 hash, a batch label, and its expiry, revocation, and first-use times, and does not record who used it. The control plane and relay run on cloud servers in mainland China.

When purchasing, restoring purchases, or refreshing entitlements, the app sends Apple-signed app and subscription transaction data to the control service. After verifying the signatures, the service stores a SHA-256 hash of the app transaction identifier, subscription product and transaction identifiers, purchase environment, entitlement status, expiry and revocation times, and state update and signature times. Apple subscription notifications also produce records of notification identifiers, types, subtypes, signature times, and processing outcomes to update entitlements and prevent duplicate processing. Apple handles purchases and billing; the developer does not receive payment card details or Apple ID sign-in credentials.

You can restore subscription entitlements with the same Apple ID. Restoring purchases does not restore or sync computer connection addresses, Tailcat private keys, or `agentd` tokens. A new phone or tablet must connect to each computer again.

During device registration, pairing, and management, the control service processes random installation identifiers, device types, device and host identifiers, both peers' connection public keys (including temporary pairing node public keys), pairing request and session identifiers, and credentials dedicated to managed connection authorization. Stored installation identifiers and authorization credentials are SHA-256 hashes. The service also stores registration, pairing and authorization relationships, policy versions, and related creation, expiry, completion, or revocation times. These records can link the same subscription and its devices; they are not unlinked personal data. The control service does not receive Tailcat private keys, complete connection addresses, `agentd` tokens, prompts, code, conversations, or file contents.

To diagnose connection availability, the app sends a random event identifier, connection path, success or failure, duration range, coarse error category, relay region code when applicable, and app version. The control service records receipt times; event records do not store subscription identifiers, device identifiers, or IP addresses. The relay region code describes the relay's location, not the device's location. Events use a 30-day retention window with daily cleanup; records outside that window are deleted on the next cleanup run.

Data connections use Tailcat with WireGuard end-to-end encryption. Traffic travels directly between peers when possible; otherwise, a DERP relay operated by Mimi forwards it. The relay cannot read content but processes both peers' IP addresses, connection public keys, connection times, and traffic volume. Official relays accept only registered and authorized device nodes under a valid subscription (including subscriptions redeemed via Apple Offer Codes), including temporary nodes during valid pairing sessions; during the limited transition period, existing authorized nodes already bound under a valid legacy beta credential before new activations closed also remain accepted.

The control service disables routine request logging but records service errors for troubleshooting. Device, host, pairing, allowlist, and authorization-credential hash records are kept for 90 days after entitlement expiry, or after revocation takes effect for a refund or revocation. Records outside that window are deleted at the next daily cleanup. Apple notification deduplication records are kept for 90 days after receipt. Activating again after this period requires registering devices and enabling the relay again; saved free connections on your devices are not deleted.

Minimum anonymous entitlement state, transaction-verification fields, and node ownership records remain to restore purchases, reject replayed refunded transactions, and prevent others from claiming registered nodes. These minimum records have no fixed automatic deletion deadline. Contact the email below to request access, correction, or deletion. The developer verifies control of the entitlement or node without requesting a connection private key or computer access token. There is currently no one-step deletion of all service history. Restricted operational backups are used only for recovery; expiry cleanup runs again after a restore.

Removing a device from the Mimi Relay device list in the app revokes its managed authorization and releases its slot. Related computer authorization stops taking effect after a policy update or expiry of the existing policy. Removal does not erase control-service registration or pairing history, or delete projects or sessions on the computer. Remove unused devices while your subscription is valid; current device management is also unavailable after entitlements expire or are revoked.

Canceling auto-renewal does not immediately delete records or end access for a paid period. Once entitlements expire without a valid grace period, or are revoked, the control service stops granting managed authorization; historical records remain as described above. Uninstalling the app, forgetting a local computer connection, or canceling the subscription does not delete control-service records. Contact the developer at the email address below for privacy or deletion requests about these records. There is currently no one-step feature to delete all control-service history.

#### Message notifications

The notification preference defaults to on. If permission is undecided, a dismissible suggestion appears once in a running session. The app requests permission when you choose to enable notifications or schedule a reminder. Once you grant permission, the app registers each paired computer that supports multi-computer notifications. Switching computers keeps other registrations active. Credentials are stored separately in the device’s Keychain. Forgetting a computer revokes its notification credentials only. The current app only notifies you when a turn completes, fails, or stops. Questions and approvals stay in the session. Earlier versions can still receive approval and waiting notifications as described below. You can turn message notifications off in the app or manage permission in system settings. Explicit off settings from earlier versions are preserved.

To let you read a reply while the session loads, your computer may keep up to 32 Codex or Claude reply previews in memory for up to one hour, each limited to 32 KiB. Restarting the service clears these previews. The app may also cache up to 32 completed replies in private, file-protected storage excluded from backups. It only uses entries less than 24 hours old and removes expired files at the next launch or cache write. Turning off message notifications clears the app’s reply cache. Forgetting a computer clears its entries.

Each time you open a notification, the app must confirm session access with the originating computer over your private connection before displaying a preview, even if the reply is already cached. The reply text stays out of the push payload and is not sent to the notification service, Apple, or the notification extension.

The official notification service does not require an additional agreement dialog. Custom service addresses require confirmation, including when the address changes. When enabled, the fields sent to the service in real time are limited to:

- When issuing push credentials: protocol version (`version`), APNs environment (`environment`: `production` or `sandbox`), credential kind (`kind`), the APNs device token for this install (`device_token`), and a random installation identifier (`installation`). The service seals the device token, a salted SHA-256 digest of the installation identifier, topic, environment, and expiry into an encrypted opaque push credential (`ticket`) stored on your computer. Revoking a credential sends only the protocol version and that encrypted credential.
- When delivering a notification: protocol version (`version`), the encrypted push credential (`ticket`, decrypted only in memory to obtain the APNs token and environment and never included in the payload forwarded to Apple), random installation/device identifier (`device_id`), one-time notification/action identifier (`action_id`, whose salted SHA-256 digest is also used as the APNs collapse identifier), connection profile identifier (`profile_id`, the first 16 lowercase hex characters of the salted SHA-256 digest of the computer `agentd` installation identifier, used to route the notification to the matching saved connection profile in the app), anonymous short tags for the computer and session (`host_tag` and `session_tag`, uppercase hex salted SHA-256 digests), runtime enum (`runtime`: `codex`, `claude`, or `deepseek`; `deepseek` sends only turn-end alerts—completed, failed, or interrupted—for turns submitted from Mimi), event enum (`event`: approval pending, approval resolved, turn completed, turn failed, turn interrupted, and waiting alert for `claude` only), approval kind enum (`approval_kind`, included only for approval events: command, patch, permission, user input, or elicitation; empty for message alerts), and request expiry (`expires_at`).
- What never leaves your devices: prompts, replies, model output, full commands, file paths, diffs, source code, file contents, session history, hostnames, project names, session titles, and your `agentd` access token.
- Your allow and deny actions do not pass through the service. They go straight from your device to your own `agentd` over your private network.

The reminder service is operated by the developer of Mimi Remote and separates real-time processing from persisted storage:

- Real-time processing and transient in-memory state (not persisted): the service handles the request source IP (for in-process rate limiting), the APNs device token decrypted from `ticket`, and the routing and enum fields listed above (including `profile_id`, `device_id`, `action_id`, `host_tag`, and `session_tag`) only transiently in memory while issuing, rate-limiting, or delivering requests. It also keeps in-memory aggregate counters, APNs status codes, and average latency without tokens, credentials, `action_id`, or request bodies.
- Persisted server storage: the service database does not store APNs device tokens, raw installation identifiers, notification payloads, `profile_id`, `device_id`, or `action_id`. It persists only the random identifier (`ticket_id`) and original expiry of revoked credentials (or credentials reported as unregistered by APNs)—for at most 30 days for notification and Live Activity start credentials, and at most 24 hours for Live Activity update credentials—and purges expired rows periodically. Separately, operational telemetry retains structured error logs without request bodies (7 days) and aggregate delivery and latency metrics (30 days).

Turning the switch off immediately stops automatic local task notifications and revokes remote registration. If revocation fails, the app retains the credentials needed to retry and reports that remote notifications have not been fully turned off. In-app approvals and manually scheduled session reminders remain available.

#### Lock Screen and Dynamic Island Live Activities

This version no longer starts Live Activities on the Lock Screen or Dynamic Island. After upgrading, the app ends existing activities and revokes the related credentials. The following information applies to earlier versions with Live Activities enabled.

- Fields sent to the notification service in real time are limited to: the start or update push tokens assigned by the system for Live Activities (exchanged via the same flow for an encrypted push credential `ticket` stored on your computer), protocol version (`version`), activity event enum (`event`: start, update, or end), status enum (`status`: running, needs you, completed, or failed), counts of running sessions and sessions waiting for you (`running_count` and `needs_you_count`), start time of the current round (`started_at`), anonymous focus session short tag (`focus_session_tag`), `attributes_type` and anonymous computer short tag (`attributes.host_tag`) when starting, expiry (`expires_at`), and optional `stale_date` or `dismissal_date` when applicable. Back-to-back update or end requests are briefly held in an in-memory 5-second coalescing window so only the latest state is dispatched.
- Session titles, project names, and computer names are read from a cache on your device and shown only there. They are not sent to the notification service or to Apple.
- Turning the switch off, turning message notifications off, or removing the computer ends the Live Activity on your Lock Screen and revokes the related push credentials.

The notification service processes and persists these requests in the same way as message notifications.

#### System permissions

- Camera: used only while you open the QR pairing scanner or explicitly choose Camera in the message composer. Captured photos are re-encoded on device and handled as message attachments. They are not automatically saved to your photo library, and the camera is not used in the background.
- Microphone and speech recognition: used only when you actively dictate text. You can choose on-device or Codex transcription. On-device mode uses the system SpeechAnalyzer framework in real time; the system may download and maintain language models, but recordings are not sent to a model provider. Codex mode sends the recording to the host you configured, where `agentd` uses your own Codex session to request transcription under the terms between you and the service provider. The developer of Mimi Remote does not receive these recordings.
- Photos and files: only items you explicitly choose through system pickers are processed, then sent to the runtime on your computer as you direct.
- Adding to the photo library: only when you tap Save on the Join the User Group screen, the developer's WeChat QR code is written to your photo library. The app requests add-only access and does not read your library.

Declining a permission does not prevent use of alternatives such as manual pairing or keyboard input.

#### Retention, deletion, and permission withdrawal

- Choosing Forget this computer from the Devices tab (or Computer connection in Settings), or deleting a connection profile, removes its local configuration and Keychain token.
- You can revoke camera, microphone, speech-recognition, photos, and local-network access in system settings at any time.
- Deleting the app removes configuration and caches in its sandbox. To explicitly remove connection credentials, forget all connections before uninstalling; post-uninstall Keychain behavior is controlled by the Apple operating system.
- Mimi Remote does not host your work content. Service records and device removal for managed connections are described above; deleting local data does not automatically delete those service records.

### Risks and future changes

Connect only to computers you own or are authorized to use. Protect connection tokens, review credentials, project content, and logs. Never post tokens, real Tailnet addresses, or private code in public issues.

If accounts, cloud sync, other telemetry, crash reporting, or remote notification content are introduced, this policy and the App Store privacy disclosure will be updated before those features are released.

Operator: Suzhou Gaigeng Technology Co., Ltd (苏州盖庚科技有限公司). Privacy and data requests: `gaixg94@gmail.com`
