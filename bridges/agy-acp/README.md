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

- `src/acp/`：与具体 CLI 无关的标准 ACP v1 stdio JSON-RPC 客户端（`initialize` 固定传 `clientCapabilities: {}`，让 Agent 执行原生工具链与沙箱）。
- `src/agy/`：`agy` 专属的环境变量清洗（剥离 `ANTIGRAVITY_*` / `__CFBundleIdentifier`）、CLI 会话数据库过滤（`~/.gemini/antigravity-cli/conversations`）、Git Worktree 仓库归并、模型与思考档位映射、斜杠命令目录及历史回放投影。
- `src/runtime/` & `src/handlers/`：将会话、回合、流式输出、1M 上下文计量、模式切换（`default / accept-edits / auto / plan`）与工具审批映射为 Mimi `app-server` v2 JSON-RPC 协议。

## 本地开发与检查

```bash
bash ../../scripts/check-agy-acp-adapter.sh
```
