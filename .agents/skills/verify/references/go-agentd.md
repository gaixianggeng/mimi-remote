# Go 后端与 `agentd` 运行时验证

适用于 `cmd/`、`internal/`、`contracts/` 的改动。

## 1. 构建真实二进制与隔离环境

在临时目录产出可执行文件，并同时隔离 `HOME`（macOS 下 `os.UserConfigDir()` 忽略 `XDG_CONFIG_HOME`，不覆写 `HOME` 会读写用户真实的 `~/Library/Application Support/mimi-remote/installation-id`）：

```bash
verify_dir="$(mktemp -d "${TMPDIR:-/tmp}/mimi-verify-go.XXXXXX")"
mkdir -p "$verify_dir/home/.config"
go build -o "$verify_dir/agentd" ./cmd/agentd
```

运行隔离实例时统一设置：

```bash
HOME="$verify_dir/home" \
XDG_CONFIG_HOME="$verify_dir/home/.config" \
AGENTD_CONFIG="$verify_dir/config.json" \
NO_PROXY="127.0.0.1,localhost"
```

## 2. 真实入口与禁跑红线

- **端口与服务隔离**：监听地址固定 `127.0.0.1:<随机空闲端口>`，使用临时合成 Token；绝不连接或重启用户已安装的 `agentd` 服务，绝不执行 `setup --force`。
- **禁止在隔离演练中执行破坏性本机命令**：严禁运行 `repair-codex-session --confirm-disconnected`（会真实停止并释放本机共享 Codex 服务）；仅允许在不传 `--confirm-disconnected` 时验证其拦截护栏。
- **CLI 入口**：按改动面直接调用真实子命令（如 `version`、`check-config --json`、`preflight --json`、`doctor --json`、`handoff-command`），核对退出码与输出格式（注意 `preflight` 须带 `--json`，`version` 与 `handoff-command` 不接受 `--json`）。
- **HTTP / WebSocket 入口**：启动隔离 `agentd serve` 后，直连 `127.0.0.1:<PORT>`（避开代理）调用改动路由或 WS 握手，观测真实状态码、响应体、header 与日志。
- **跨栈契约与核心链路**：
  - 涉及 `contracts/mimi-protocol/*`：`bash ./scripts/check-mimi-protocol-contract.sh`
  - 涉及 `contracts/harness-native/*` 或 `/api/harness/*`：`bash ./scripts/check-harness-native-contract.sh`
  - 涉及核心链路映射：`bash ./scripts/check-critical-regressions.sh`
  - 注意：`bash ./scripts/test-conversation-regressions.sh` 会连带执行 iOS XCTest；纯 Go 变更未改 iOS 时，优先定向跑相关 `go test` 包，避免误触发 Simulator/Xcode 排队。

## 3. 对抗性边界探测清单

按本次改动挑选最相关的边界去试错：

- **异常输入**：缺失字段、非法 JSON、超长文本/大 payload、非法方法（如 `POST`-only 接口用 `GET`）、无效路径或未知参数；
- **协议与鉴权**：无鉴权 / 错 Token / query token 拒绝；协议修订头 `X-Mimi-Protocol-Revision` 与 `X-Mimi-Minimum-Server-Protocol-Revision` 的缺头、非法值与不兼容版本（期望 `400`/`426`）；
- **中途中断**：流式输出或 WS 会话中途发非法帧 / 强断连接 / `SIGINT` 退出，确认服务不崩溃、无残留进程且健康复探正常；
- **重复与降级**：同一操作连发两次或并发请求，以及关闭可选 capability / runtime 时的降级语义。

## 4. 脱敏与收尾

- 不打印真实配置文件中的 Token、Authorization header 或私有项目路径；
- 确认临时 `agentd` 进程已终止且监听端口已释放，清理 `$verify_dir`。
