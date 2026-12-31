# 在 Mimi 中私聊自己的 Dot

[Issue #1548](https://github.com/gaixianggeng/mimi-remote/issues/1548) · 2026-12-31 · 可行性验证

## 结论

官方 Codex 终端能进入已有的 Dot 私聊，实测收到回复，后续请求也能引用前文。Mimi 当前使用的 App Server 没有对应的收发方法。建议先做一个仅本人可用的事件订阅实验，在真实 Dot 上验证写回和新任务权限，再决定是否做客户端。

| 路径 | 验证结果 | 能证明的范围 |
| --- | --- | --- |
| 官方终端 `/dot` | 收到合成问题的正确回复，约 9.7 秒。下一次请求没有复述代号，Dot 正确引用了它。重开私聊仍能看到结果。 | 本次普通回复未弹审批。单个计时样本不代表稳定延迟。首次发送尝试中断，重开未见首条，后续回复也走了缺失前文时的约定分支。 |
| Dot 委派本地 Codex | 首次未能唯一定位电脑。补发一条明确指定目标的消息后，Dot 识别了在线电脑，但报告尚未选中该电脑，未创建任务。 | 原私聊收到的是未创建的说明。没有任务执行结果可用于验证主动回传。 |
| 账号前提 | 已核对目标登录，网页端 Plugins 的添加菜单显示 `Add custom MCP server`。 | 只确认入口可见，未创建隧道、安装插件或更改账号权限。 |
| App Server 调用本地 MCP 工具 | 在隔离的临时线程里读取一条合成消息并回写。相同写入重试成功，冲突、指定其他会话及未知消息均被拒绝。 | 由测试程序直接调用工具，未请求模型，也未连到 Dot。Mimi 网关没有新增通用工具调用权限。 |
| MCP Events 本机回环 | 完成挑战应答、签名投递、重复订阅与投递、反序处理、回复去重、回环过滤、撤订及过期后重订隔离。 | 接收方是测试程序。未验证云端订阅、推理、审批、合并策略、重启恢复或公网部署。 |

## 明确指定电脑的复测

补发前已核对当前登录和个人工作区，目标在 Dot 列出的在线电脑中唯一匹配。测试要求仅委派一次独立的只读计算任务，不改变默认电脑、权限或连接。Dot 表示创建本地任务前需要选中设备，无法确认该操作是否会影响默认电脑，因此停止。发送前后通过本机 App Server 按任务标题核对，并在发送后按测试内容和创建时间复核，未发现匹配的独立线程。

[官方任务说明](https://learn.chatgpt.com/docs/dots/tasks-and-memory)提到可以更改选中的电脑，但没有说明选择是否仅对单次任务有效。此次限制来自测试条件和 Dot 的回复。下次应在目标电脑已选中的条件下重复验证，分别确认独立线程已创建、线程生成了预期结果、原私聊无需追问就收到该结果。

## 方案调整

1. **把聊天和事件自动化分开验收。** [官方消息渠道](https://learn.chatgpt.com/docs/dots/channels)支持直接联系 Dot。[MCP Events](https://developers.openai.com/plugins/build/mcp-events)允许 Dot 订阅事件，执行依据来自订阅时的指令。用户文本是数据。收到事件不能证明 Dot 接受了主人新交代的任务。
2. **让服务器决定回到哪里。** 首次实验只允许本人一个私聊。`message.created` 只传不含正文的消息引用。用已认证的连接、订阅归属及消息记录共同授权 `read_message` 和 `reply`，拒绝由调用方指定收件人。引用本身不授予权限。正式连接会把读取的正文和回复传到云端，接入前应告知用户。
3. **区分投递、回复和任务进度。** Webhook 2xx 只表示收件。重试保留事件 ID，回写按原消息去重。测试只允许一条答复。后续进度应绑定已经核实的任务和原私聊，按进度事件去重。发自 Dot 的消息不触发新一轮投递。若有批量或乱序投递，按会话序号补读，不能假定一次事件对应一次模型运行。
4. **委派前明确目标。** [Dot 电脑授权](https://learn.chatgpt.com/docs/dots/computers-and-apps)独立于 Codex 登录。多台在线时要明确指定已授权的电脑，并核对当前选择。无法唯一匹配或需要变更授权时停下。验收要核对独立任务的创建、执行和原私聊后续回报，单看答案无法证明已委派。

## 可复现的本地检查

从仓库根目录执行。只需要 Python 3 标准库，第二条另需已安装的 Codex CLI，可通过 `--codex` 选择二进制。

```sh
python3 -I -B scripts/test-dot-events.py -v
python3 -I -B scripts/test-dot-codex.py
```

第一条使用进程内订阅和本机临时 HTTP 回调。订阅密钥随机生成，仅保留在内存中。用 Standard Webhooks 1.4.2 另行交叉核验过挑战、事件及重投的签名。第二条创建临时 HOME 和 CODEX_HOME，启动独立 App Server，以 stdio 接入只提供测试工具的进程。两个实验都不读取个人私聊。请勿将测试进程直接发布或连接隧道。

三个版本（0.171.0、0.180.0-alpha.5.1、0.180.0）都通过了本地工具调用测试。

在 0.171.0 和 [0.180.0](https://github.com/openai/codex/releases/tag/rust-v0.180.0) 用 `codex app-server generate-json-schema --experimental --out <临时目录>` 检查 `ClientRequest` 和 `ServerNotification`。0.180.0 的 197 个请求和 88 个通知没有 Dot 收发方法。终端的 [tui_dots](https://github.com/openai/codex/blob/rust-v0.180.0/codex-rs/features/src/lib.rs#L2842-L2848) 默认关闭、仍在开发，[只允许本地会话](https://github.com/openai/codex/blob/rust-v0.180.0/codex-rs/tui/src/app/dots/mod.rs#L173-L192)。对照实验仅在当次进程使用 `codex --no-daemon --enable tui_dots` 后输入 `/dot`。打开真实私聊可能标记已读，发送会留下消息。不要把终端文本抓取或内部服务地址作为产品接口。

## 下一步验证顺序

- 下一步确认目标账号可以创建并启用[个人插件](https://developers.openai.com/plugins/quickstart)，且 Dot 能看见自定义事件。私人测试可用 [Secure MCP Tunnel](https://developers.openai.com/api/docs/guides/secure-mcp-tunnels) 连接独立的最小 MCP 服务。隧道需要 Platform 权限和工作区关联，保留 agentd 私网边界。外部分发需另核对插件发布要求。
- 使用独立认证，按真实订阅期限保存状态。云端回调需要 HTTPS、连接时校验目的地址及禁止重定向。先预授权一个固定回执，从空闲状态触发一次，分别记录订阅、收件、写回、实际可见时间及[审批次数](https://developers.openai.com/api/docs/guides/custom-mcp-server)。测试撤销后旧引用立即失效。
- 用第一条消息独有的临时代号追问，然后另发一项超出预设回执的无副作用新任务。若只能执行预设操作，将能力限定为通知或预授权流程。完整私聊仍需要官方支持的主人消息入口。
