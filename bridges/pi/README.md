# 在 Mimi 和 Pi 之间接续会话

手机和电脑使用同一份 Pi 原生会话。终端打开时，Mimi 把消息交给正在运行的 Pi；终端退出后，Mimi 在原目录用 Pi RPC 打开同一个文件。手机新建的会话发出第一条消息后，也能在电脑上用 `pi --resume` 找到。

这是默认关闭的实验功能，需同时更新 `agentd` 和 Mimi iOS 客户端。适用于 macOS / Linux，使用 Unix socket，不支持 Windows。适配器和扩展需要单独安装。

从早期试用版升级时，先结束正在运行的回合，关闭旧终端，再一起更新适配器和扩展。Mimi 现在按工作区和 Pi 原生会话 ID 共同识别会话，不再读取旧版的跨目录索引和回执。请在原工作区用 `pi --resume` 重新打开需要接续的历史，在手机上刷新并选择重新登记的会话。请先核对旧版未确认的消息是否已执行，不要直接重发。

## 在电脑上启用

1. 用运行 `agentd` 的同一用户安装并登录 [Pi Coding Agent](https://pi.dev/)，选好默认模型。需要 Pi 1.x（至少 1.10，已验证 1.10.0）、Node.js 22.19+ 和构建用的 Bun（版本见 `.bun-version`）。确认 `agentd` 的 PATH 能找到 `node`。如果自定义了 Pi 配置或会话目录，终端和后台服务应使用相同的设置。
2. 在本目录执行以下命令。`--check` 检查程序、版本和本地连接路径。若报告 `socket_path_too_long`，请确保 Pi 与 Mimi 使用同一较短的用户主目录。不要只改一端的路径，否则可能看不到同一份记录。预检不发送模型请求，也不验证余额或登录状态。

   ```bash
   bun install --frozen-lockfile --omit optional
   bun run typecheck && bun run build && bun test
   dist/mimi-pi-adapter --pi "$(command -v pi)" --check
   mkdir -p "$HOME/.local/bin" "$HOME/.pi/agent/extensions"
   install -m 755 dist/mimi-pi-adapter "$HOME/.local/bin/mimi-pi-adapter"
   install -m 600 dist/mimi-pi.js "$HOME/.pi/agent/extensions/mimi-pi.js"
   ```

   若还安装了处理输入的扩展，请用 `pi -e "$HOME/.pi/agent/extensions/mimi-pi.js"` 优先加载 Mimi，可照常追加 `--resume`。Pi 1.10 不提供终端请求 ID；如果其他扩展先处理输入或替换了附件列表，Mimi 可能无法确认是哪一轮。此时消息仍可能已执行，请先核对历史，不要重新输入。

3. 在当前 `agentd` 的 `config.json` 加入下面的顶层字段，保留原有配对和工作区配置。如果服务的 PATH 找不到程序，把两个命令名换成各自的绝对路径。重启更新后的 `agentd`，再重新打开 Pi。当前没有桌面安装向导开关。

   ```json
   {
     "pi": {
       "enabled": true,
       "adapter_bin": "mimi-pi-adapter",
       "bin": "pi"
     }
   }
   ```

## 接续同一条会话

- 电脑先开始：在 Mimi 已授权的工作区运行 `pi`，或用 `pi --resume` 打开旧会话。在 Mimi 中打开标有 Pi 的同一条会话即可续聊。无需先关终端。
- 手机先开始：在 Mimi 工作区选择 Pi，新建会话并发送文本。等本轮结束，在相同目录运行 `pi --resume` 选中它。终端的新消息和回复会同步到已打开该会话的 Mimi。关掉终端后手机还能继续。
- 查看模型：点输入框下方的模型名称可查看提供商、完整模型 ID 和来源。新草稿显示电脑上配置的默认模型；Pi 运行时显示当前模型，退出后显示当前分支上次记录的模型。没有可靠记录时显示“模型未确认”。在电脑上用 `/model` 切换模型。
- 双端同时使用：正在回复时可追加指令或停止当前回合。不要用未加载扩展的 Pi、其他 RPC 程序或编辑器同时写这份文件。扩展只能协调加载了它的终端和本适配器。遇到占用提示，先等原回合或原终端退出，不要强删 socket。
- 手机提示未确认回复时：其他扩展可能已处理输入，Pi 也可能把输入延迟到上一轮收尾后执行。终端最多保留 15 秒的启动占用，之后可以发送新消息。超时不会取消原请求，请先核对电脑端历史；点原消息的重试会沿用原 ID，重新输入同样的内容则会发起新请求。更新时请一起替换适配器和终端扩展，再重启 Pi。

**仅对信任的项目使用 Turbo。** Pi 直接使用电脑账户的工具权限。Mimi 的项目授权限制可打开哪些会话，不能限制 Pi 工具访问的文件或网络。Mimi 不提供沙盒或逐次审批；其他权限模式可以看历史，发送前需要明确切换到 Turbo。首版仅支持文本，模型、登录、终端命令和交互式扩展对话由电脑上的 Pi 管理。无终端时用 `--offline --no-approve` 启动 RPC，跳过启动网络检查并忽略项目本地配置，仍会请求所选模型；无法显示的扩展对话会取消。

适配器不扫描所有 Pi 历史。只有扩展登记过或从 Mimi 创建、且目录通过 `agentd` 授权的会话才能在手机看到。扩展在当前用户私有的 `~/.mimi-pi` 下存放会话索引、Unix socket 和最近 128 条提交回执，原始对话仍保存在 Pi。关闭通道时将 `pi.enabled` 设为 `false` 并重启服务；不再使用扩展时将 `mimi-pi.js` 移出扩展目录，重启 Pi。
