# Mimi iOS / agentd 版本化契约

## 目标

让 iOS 客户端与 `agentd` 的 REST / WebSocket 边界具备明确、可执行的兼容窗口。字段新增、删除、类型变化或最低版本要求改变时，Go、Swift 和 PR Gate 必须给出确定结果，不能等到用户连接后才发现单端模型已经漂移。

这套契约只覆盖 Mimi 自身的 iOS ↔ `agentd` API。Codex app-server 上游协议继续以 [Codex 协议支持边界](codex-protocol-support.md) 和现有快照为准，两者不能互相替代。

## 方案

### 权威来源

`contracts/mimi-protocol/` 是 Mimi 协议的权威目录：

- `contract.json`：当前修订、最低兼容客户端/服务端修订、握手 header 和公开 capabilities；
- `fixtures/version-current.json`：当前 `/api/version` 线协议；
- `fixtures/version-previous.json`：上一版 agentd 缺少新增字段时的兼容样例；
- `fixtures/version-incompatible.json`：服务端明确要求更高客户端修订时的失败样例；
- `fixtures/version-unknown-capability.json`：未来未知能力和状态对当前客户端无害的样例；
- `fixtures/client-matrix.json`：上一版、当前、纯加法新客户端和不兼容客户端的服务端预期。

`internal/protocolcontract/generated.go` 与
`ios/MimiRemote/Sources/Core/Models/ProtocolContract.generated.swift` 由 manifest 生成，不是人工编辑入口。生成文件同时带 manifest SHA-256；CI 会拒绝只修改 manifest、没有同步生成结果的提交。

### 修订与握手

当前协议修订为 `2`，兼容窗口至少保留 revision `1`：

- 当前 `agentd` 最低支持客户端 revision `1`；
- 当前 iOS 最低支持服务端 revision `1`；
- revision `1` 客户端没有协议 header，服务端把完整缺失视为上一版客户端；
- revision `1` 服务端没有 `protocol_revision` 和
  `minimum_client_protocol_revision`，iOS 按上一版安全默认值解码；
- 当前客户端在每个已认证 REST 请求和 WebSocket Upgrade 中发送
  `X-Mimi-Protocol-Revision` 与
  `X-Mimi-Minimum-Server-Protocol-Revision`；
- 服务端响应带当前服务端修订窗口 header，确保 WebSocket Upgrade 失败时即使拿不到 JSON body 也能诊断。

兼容判断使用双方声明的“最低要求”，不单纯比较版本大小。更高修订的客户端如果仍声明支持当前服务端，可以继续使用纯加法能力；如果依赖新语义，必须提高最低服务端修订，旧 `agentd` 会在认证后、业务处理前返回 HTTP `426` 和结构化 `protocol_incompatible`。

### 跨版本矩阵

| 客户端 | agentd | 预期 |
| --- | --- | --- |
| revision 1，无握手 header | revision 2 | 成功；新增响应字段被旧模型忽略 |
| revision 2 | revision 2 | 成功；revision、最低客户端修订和 capability 均明确 |
| revision 2 | revision 1，无新增版本字段 | 成功；按 revision 1 解码，缺失 capability 降级为空集合 |
| revision 3，最低服务端仍为 1 | revision 2 | 成功；只允许纯加法客户端演进 |
| revision 3，最低服务端为 3 | revision 2 | HTTP `426`；REST 返回结构化错误，WebSocket 保留诊断 header |
| revision 2 | revision 3，最低客户端为 3 | iOS 在进入业务链路前返回明确升级错误 |
| 任一握手 header 缺失、非正整数或窗口自相矛盾 | revision 2 | HTTP `400 protocol_metadata_invalid`，不猜测兼容性 |

capability 只决定功能是否可用，不替代协议兼容判断。旧服务端缺少 capability 时，客户端必须隐藏入口或给出明确升级提示，不能根据 marketing version 猜测。运行时声明、本地降级和状态矩阵见 [Capability 声明与本地降级](capability-rollout.md)。

## 实现

### 结果通知的可选只读首屏

`GET /api/push/actions/route` 沿用原有 v2 鉴权。仅查看完成通知的客户端显式带上
`include_result=1`，响应可附带 [result_preview](../contracts/mimi-protocol/fixtures/notification-result.json)。
只有原设备的连续订阅、当前票据、目录作用域和真实运行时线程授权均有效时才返回本轮 `turn_id`。
电脑内存命中时同时提供 `item_id` 和不超过 32 KiB 的最终文字 `text`。不接受客户端指定轮次。
这只是现有定位响应的可选字段，不改变全局版本、握手或写权限。缺少字段或版本不兼容时继续普通会话读取。
不向 Provider、APNs、通知扩展或日志发送预览，不缓存 HTTP 响应。常规通知对账不请求正文。

### 可选的 HTML 预览

`interactive_artifact_v1` 沿用 revision 2 的可选能力协商。已认证原生端为每次 Codex 网关连接
提供新的 `X-Mimi-Artifact-Binding`。网关为已授权的助手完成项和历史项附加顶层
`mimiPresentation.blocks`，每项包含 `kind`、`threadId`、`turnId`、`itemId`、`anchor`、
`blockId` 及短期 `artifactId`。只有稳定的 `blockId` 用于匹配正文占位。未声明支持的旧连接沿用原格式。

`POST /api/artifacts/read` 必须携带认证、协议头与原连接绑定值，请求体接受 `artifactId`
和可选的 `knownContentVersion`。成功时返回最多 2 MiB 的 `application/octet-stream`、
`X-Mimi-Content-Version` 和 `Cache-Control: no-store`。已知版本一致时可返回 204。
引用不可用时返回 404，HTML 超限时返回 413 和 `X-Mimi-Artifact-Max-Bytes: 2097152`，不返回部分内容。
旧主机可能在超过 1 MiB 时返回无上限头的 413。客户端按主机限制提示，不自动重试，也不放宽本地限制。
有效引用遇到连接或全局读取并发上限时返回
429 和 `Retry-After: 1`，客户端只重试同一引用一次，不触发历史重放。能力被关闭时沿用统一的能力拒绝响应。
授权信息仅在连接内存中使用。绑定值、短期引用和页面内容不得写入日志或聊天历史。
详见 [HTML 预览与引用](design/gh-1589-html-preview.md)。

### 可选的 A2UI 产物读取

`a2ui_artifact_v1` 独立于 `interactive_artifact_v1`，覆盖本机 Codex、Claude Code 与 Antigravity
会话工作区内的 `.a2ui.jsonl` 项目产物。已认证客户端在建立 WebSocket 网关连接时同时提供
`X-Mimi-Artifact-Binding` 与 `X-Mimi-Artifact-Capabilities`（包含 `a2ui_artifact_v1`）；
未声明该能力的旧客户端保留原始正文与链接，不接收 `kind: "a2ui"` 的 `mimiPresentation.blocks`。

网关只为已授权、已完成、非失败、非中断且非 `commentary` 阶段的助手回复签发短期 `artifactId`，
排除用户消息、工具输出、围栏/缩进代码块、引用块与行内代码示例。每个 `kind: "a2ui"` 描述项包含
`blockId`、`artifactId`、`threadId`、`turnId`、`itemId`、`anchor`、`kind` 与工作区相对路径
`relativePath`，不泄露宿主机绝对路径。客户端继续调用 `POST /api/artifacts/read`（只传不透明
`artifactId` 与可选 `knownContentVersion`），服务端按连接绑定、sink 代次、runtime、会话工作区
与逐级 `O_NOFOLLOW` 文件身份复核后返回最多 128 KiB 的字节内容与 `X-Mimi-Content-Version`；
已知版本一致返回 204，超限返回 413，有效引用触发并发上限返回 429 与 `Retry-After: 1`，
有效引用对应文件缺失时返回 404 与 `X-Mimi-Artifact-Error: file_not_found`。Windows 与远端 SSH Codex
后端不开放本机文件读取授权。

### 更新流程

1. 先编辑 `contracts/mimi-protocol/contract.json` 和对应 fixtures。
2. 生成两端常量：

```bash
go run ./internal/protocolcontract/cmd/generate --write
```

3. 运行快速契约检查：

```bash
bash ./scripts/check-mimi-protocol-contract.sh
```

4. 运行统一 Gate 与两端回归：

```bash
bash ./scripts/check-pr-gate.sh
go test ./... -count=1
bash ./scripts/ios-dev.sh target
bash ./scripts/test-conversation-regressions.sh
```

`contracts/mimi-protocol/**`、生成器、契约脚本或本文档变化时，MIM-27 的路径分类会同时要求 Go 与 iOS job；最终 `PR Gate` 只有在两端和契约检查都成功时才通过。

### 字段演进规则

- 优先新增可选字段；旧客户端缺失时必须有安全默认值。
- 禁止无迁移删除字段、改变 JSON 类型或复用已有字段表达新语义。
- capability 名称一旦公开不得静默改义；废弃能力先停止声明，再经过至少一个兼容窗口后清理实现。
- 需要破坏性变化时先提高协议修订，并通过最低兼容修订明确切断旧端；同时增加可诊断失败 fixture。
- 当前 fixture 必须同时能被 Go 编解码测试和 Swift `Codable` 测试消费；不能只更新一端测试让 CI 变绿。
- 不把真实 Token、设备地址、工作目录、仓库或用户数据写入 fixtures。

## 风险与优化

- 当前采用单仓库 manifest、生成器和 golden fixtures，适合小团队且无需 Schema Registry。若 API 数量继续增长，再评估从 OpenAPI / JSON Schema 生成更多模型；当前不提前引入。
- revision 1 客户端没有 header，只能按已记录的上一版窗口识别。未来提高最低客户端修订前，必须先确认活跃旧版本已经完成迁移。
- 纯加法兼容依赖 capability 和安全默认值。新增能力时仍需补两端 fixture、服务端依赖检查、端点拒绝、当前 Host 隔离与实际功能测试；本机制继续复用 MIM-29 的用户链路回归。
- 这套检查进入快速 PR Gate，不扩展 Nightly 或 Release 编排；更重的长期组合测试留给后续真实故障数据驱动。
