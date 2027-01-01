# mimi-agy-adapter

Mimi Remote 的 Antigravity CLI (`agy`) 通道适配器，基于标准 Agent Client Protocol (`agy acp`) v1 与 `@mimi/appserver-kit` 构建。

## Linux

Linux 发布包不包含可选的 `mimi-agy-adapter`。以安装 Mimi Remote 的普通用户安装并登录 Antigravity CLI（`agy`，当前至少 1.5.0）：在终端运行 `agy` 并按提示完成登录。安装适配器时，使用与 `agentd version` 对应的完整源码和本目录 `.bun-version` 指定的 Bun。在包含此安装命令的版本中，从仓库根目录执行下列步骤。

The Linux release needs a separate adapter for Antigravity. Install and sign in to `agy` (currently 1.5.0 or later) as the same user who runs Mimi: run `agy` in a terminal and follow its sign-in prompt. Use a full source checkout matching `agentd version` that includes the installer, with the Bun version pinned in `bridges/agy-acp/.bun-version`. From the repository root, run

```bash
cd bridges/agy-acp
bun run install:linux
"$HOME/.local/bin/mimi-agy-adapter" --version
"$HOME/.local/bin/agentd" runtime --agy=enabled --json
```

安装命令不需要 `sudo`/root，只写入当前用户的 `~/.local/bin` 和临时目录。它使用固定 Bun 版本及冻结锁文件构建，并在发布前检查适配器的 `--version` 与 `--capabilities`（含 `agy` 最低版本、会话权限保留和所需方法）；检查失败不会写入目标文件。安装命令不读取登录凭据、不修改主机配置或服务；最后一条命令才单独启用通道。确认返回的 `available`、`logged_in`、`agy_enabled` 均为 `true`。如果未就绪，按 `reason` 和 `message` 提示检查 `agy` 的版本和登录状态。就绪后重启服务，已有连接会短暂断开。

The installer needs no `sudo` or root and writes only under the current user's `~/.local/bin` and a temporary directory. It builds with the pinned Bun version and frozen lockfile, then checks the adapter's `--version` and `--capabilities` (minimum `agy` version, preserved thread permissions, and required methods) before publishing; a failed check writes no target file. It does not read sign-in credentials or modify host settings or services; only the last command enables the channel. Look for `available`, `logged_in` and `agy_enabled` all set to `true`. Otherwise check `reason` and `message`, then retry after checking the CLI version and sign-in. Once ready, restart the service. This briefly disconnects active clients.

```bash
"$HOME/.local/bin/agentd" restart --no-pair
"$HOME/.local/bin/agentd" status --runtime --runtime-refresh --json
```

在手机上重新连接主机，在「设置 → 默认模型」启用 Antigravity，再从新建会话中选择。仅供账号持有人本人交互使用。停用时执行以下命令。

Reconnect on your phone. In **Settings → Default model**, enable **Antigravity**, then select it under **New Session → Runtime**. Use your own account for interactive sessions. To disable the channel, run

```bash
"$HOME/.local/bin/agentd" runtime --agy=disabled
"$HOME/.local/bin/agentd" restart --no-pair
```

安装程序不会覆盖现有文件或符号链接，即使目标在构建期间出现也会保留原文件。升级前先停用通道，把旧适配器移到备份位置（例如 `~/.local/bin/mimi-agy-adapter.backup`），再运行安装命令。回滚时先停用通道并重启，将新适配器移开、恢复备份后按需重新启用。

The installer refuses to overwrite an existing file or symlink, including one created while the build runs. Before upgrading, disable the channel, move the old adapter to a backup location (for example `~/.local/bin/mimi-agy-adapter.backup`), then run the installer. To roll back, disable the channel and restart, move the new adapter aside, restore the backup, and enable the channel again if needed.

## 分层设计

- `src/acp/` 实现 ACP v1 stdio JSON-RPC。握手只声明 `elicitation.form`。文件系统和终端继续由 agy 管理，不声明 URL 交互。
- `src/agy/`：`agy` 专属的环境变量清洗（剥离 `ANTIGRAVITY_*` / `__CFBundleIdentifier`）、CLI 会话数据库过滤（`~/.gemini/antigravity-cli/conversations`）、Git Worktree 仓库归并、模型与思考档位映射、斜杠命令目录及历史回放投影。
- `src/runtime/` & `src/handlers/`：将会话、回合、流式输出、1M 上下文计量、模式切换（`default / accept-edits / auto / plan`）与工具审批映射为 Mimi `app-server` v2 JSON-RPC 协议。

## 接入边界

- 沿用 [Google Antigravity ACP](https://antigravity.google/docs/ide/extensions/acp/) 的 `agy acp --stdio`。CLI 和桌面来源按数据目录使用各自的常驻进程。暂未默认启用 `--process-per-session`，启用前需要验证子进程归属、文件占用判断、并发开销及退出回收。
- 自动审批只选一次性允许或拒绝。需要持久授权时交还用户决策，表单也不会因完全访问而自动提交。命令通知按 ACP 会话 ID 匹配，避免并发发现命令时混用工作区。
- [结构化提问](https://agentclientprotocol.com/protocol/v1/elicitation) 仅处理当前活动回合中的会话级普通表单，支持文本、数字、布尔和枚举单选或多选。缺少会话归属、URL、敏感或无法表达的结构均返回取消。移动端按字段类型提交，适配器再次校验键、必填项、类型、选项和范围。
- 复制要求适配器声明 `thread/fork`、宿主检测到 agy 1.6.7 或更新版本、运行中的 ACP 进程声明 `sessionCapabilities.fork`。仅支持同一工作区空闲、可写的 CLI 整会话。副本重新询问权限，不把 Mimi 的回合 ID 当作上游分叉点。结果不明时不自动重发。
- 模型和档位按会话的选项、设置回执及配置更新同步。界面用 `xhigh` 表达 Extra，发给 agy 时保留原值。`none` 和 `max` 独立处理。当前会话不能改写其他会话的默认模型。
- 已确认来源的 CLI 详情和历史不等桌面列表。短时复用同一来源的成功结果，并发发现合并请求。超时或降级的合并列表不能作为完整快照。历史摘要只有在已完成、内容完整且没有删减时标为 `full`。图片仅在所在页返回时读取，首次读取长会话仍解析文本及事件顺序。
- 回合内普通轮询可复用未变化的记录。审批与占用冲突判断保留独立强校验。连续短回合共用额度刷新并保留末次刷新，模型目录失败时短暂退避。默认目录在 agy 1.6.7 起使用 `agy usage --json`，旧版及自定义目录保留支持原目录参数的路径。登录探测仍保留服务停用状态判断。

## 本地开发与检查

```bash
bash ../../scripts/check-agy-acp-adapter.sh
```
