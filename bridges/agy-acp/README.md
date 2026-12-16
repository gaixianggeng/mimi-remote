# mimi-agy-adapter

Mimi Remote 的 Antigravity CLI (`agy`) 通道适配器，基于标准 Agent Client Protocol (`agy acp`) v1 与 `@mimi/appserver-kit` 构建。

## Linux

Linux 发布包不包含可选的 `mimi-agy-adapter`。以安装 Mimi Remote 的普通用户登录 `agy`（当前至少 1.5.0），使用与 `agentd version` 对应的完整源码和本目录 `.bun-version` 指定的 Bun。在包含此安装命令的版本中，从仓库根目录执行下列步骤。

The Linux release needs a separate adapter for Antigravity. Sign in to `agy` (currently 1.5.0 or later) as the same user who runs Mimi. Use a full source checkout matching `agentd version` that includes the installer, with the Bun version pinned in `bridges/agy-acp/.bun-version`. From the repository root, run

```bash
cd bridges/agy-acp
bun run install:linux
"$HOME/.local/bin/mimi-agy-adapter" --version
"$HOME/.local/bin/agentd" runtime --agy=enabled --json
```

安装命令仅构建、检查并安装适配器，不改动主机配置。最后一条命令单独启用通道。确认返回的 `available`、`logged_in`、`agy_enabled` 均为 `true`。如果未就绪，按 `reason` 和 `message` 提示检查 `agy` 的版本和登录状态。就绪后重启服务，已有连接会短暂断开。

The installer checks the binary before placing it next to `agentd` in `~/.local/bin`. Only the last command enables the channel. Look for `available`, `logged_in` and `agy_enabled` all set to `true`. Otherwise check `reason` and `message`, then retry after checking the CLI version and sign-in. Once ready, restart the service. This briefly disconnects active clients.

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

安装程序不会覆盖现有文件。升级前先停用通道并将旧适配器移到备份位置。回滚时停用通道，移走新文件，将原文件放回后按需重新启用。

The installer refuses to overwrite an existing file or symlink. Before upgrading, disable the channel and move the old adapter to a backup location. To roll back, disable the channel, move the new adapter aside and restore the backup before enabling it again.

## 分层设计

- `src/acp/`：与具体 CLI 无关的标准 ACP v1 stdio JSON-RPC 客户端（`initialize` 固定传 `clientCapabilities: {}`，让 Agent 执行原生工具链与沙箱）。
- `src/agy/`：`agy` 专属的环境变量清洗（剥离 `ANTIGRAVITY_*` / `__CFBundleIdentifier`）、CLI 会话数据库过滤（`~/.gemini/antigravity-cli/conversations`）、Git Worktree 仓库归并、模型与思考档位映射、斜杠命令目录及历史回放投影。
- `src/runtime/` & `src/handlers/`：将会话、回合、流式输出、1M 上下文计量、模式切换（`default / accept-edits / auto / plan`）与工具审批映射为 Mimi `app-server` v2 JSON-RPC 协议。

## 本地开发与检查

```bash
bash ../../scripts/check-agy-acp-adapter.sh
```
