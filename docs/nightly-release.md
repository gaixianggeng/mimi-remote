# Nightly 与正式发布

## 目标

每天北京时间 02:30，Studio 对比官方 `main` 与上次成功发布的 iOS 客户端构建输入。只有内容发生变化才自动发布 TestFlight。内测验证后，Nightly 将同一构建提交给指定外测组，获批后由 Apple 自动通知。正式发布仍由维护者明确触发。

## Studio 定时发布

只有 Mac Studio 的用户 LaunchAgent 负责每天的定时触发。系统时区须为北京时间，用户须保持图形会话登录。休眠可能延后执行，关机或退出登录可能错过当日任务。GitHub 只保留手动接管。Studio 无需注册 GitHub Runner，也无需仓库写入凭据。

1. 只从官方公开仓库快进独立的干净 `main` 副本，拒绝其他来源、控制器漂移或并行发布。与 [PR 预验证](operations/apple-ci.md) 共用 Studio 排他锁。
2. 先核对上传回执。结果不明则停止，已上传但尚未完成分发则按原构建恢复。其余情况从主线第一父提交历史选择最近的已验证 Studio 构建、成功的 GitHub Nightly 或有上传成功记录的手动 iOS 发布。首次没有基线时走完整发布流程，有发布记录但找不到可用祖先时停止核查。
3. 比较两个版本的最终文件差异，包含删除和跨目录移动。主 App、Widget、通知扩展、iOS 资源与工程、随包说明和内嵌 Tailcat 的构建输入均计入。仅后端、CI、测试、非随包文档变化或客户端改动已全部撤销时，记录 `plan=skip`，不做签名预检、回归或归档，不更新发布基线。
4. 用本机已有的 [签名配置](local-testflight.md) 做只读预检。另起无签名环境的进程跑 Xcode 27.3 的 iOS 预检、本地化、会话回归和图片恢复 UI 回归，校验三份 xcresult。测试和签名仍使用同一 macOS 账户，因此只运行受信代码。
5. 签名前复核远端 main、手动任务和本地回执。用固定 Xcode 26.6（17F113）及 iOS SDK 26.5（23F81a）签名。仅在 Apple 返回 VALID、内测组中可回读同一构建、组内有测试员且 What to Test 一致时记录成功。
6. 在专用目录保留脱敏事件和按 SHA 保存的回执。相同 SHA 已验证则跳过。组关联返回 404 时先检查分页结果，再有限重试。成功关联过的构建只复查，不重复提交。

### TestFlight 外测

- 只处理新 Nightly。用回执中的版本、构建号和 iOS 平台定位原包，核实应用、内测状态及唯一的「咪咪 External」组。遇到组名重叠、其他外测对象、说明被人工改写等情况，停止写入并报告。不会追加测试员、创建公开链接或提交 App Store 正式审核。
- 同一构建的内外测共享 What to Test。内测回读后，保留本地原始说明，按变更主题生成简短的中文测试提示，回读说明和自动通知设置，再关联目标组。只有 Apple 明确允许送审且没有审核记录才提交 TestFlight Beta 审核。
- Studio 在 `runs/<SHA>/external` 单独记录进度。`queued` 等待分发，`pending` 已送审或等待可用，`testing` 已确认审核通过且外测可用。旧内测回执无此标记，不追溯送审。每天即使跳过新包，也会恢复未完成的外测，已送审的只查询状态。
- 遇到 `external needs attention`，在 App Store Connect 按原版本和构建号核对审核状态、分组与说明。若已拒绝，按反馈处理，不能靠重传相同构建解决。旧包外测失败会报告错误，不阻止后续新包。查验单个构建时，在已加载本机发布配置的受信主线使用 `ruby scripts/ios_testflight_external.rb --check VERSION BUILD`，只读请求不会提交审核。

### 安装和排查

从已审阅、与官方 main 同步的干净副本安装。更新控制器前先确认旧任务已结束，再卸载旧 LaunchAgent。控制器脚本本身有变化时必须复核后重新安装。

```bash
set -eu
umask 077
root="$HOME/Developer/mimi-nightly"
agent="$HOME/Library/LaunchAgents/com.mimi.internal-nightly.plist"
domain="gui/$(id -u)"
mkdir -p "$root" "$HOME/Library/LaunchAgents"
install -m 700 scripts/ios_testflight_nightly.py "$root/nightly.py"
/usr/bin/python3 -I -B "$root/nightly.py" --check
/usr/bin/python3 -I -B "$root/nightly.py" --plist > "$agent"
plutil -lint "$agent"
launchctl bootstrap "$domain" "$agent"
```

`--check` 只同步来源并检查计划，需发包时再预检本机配置。获授权的单次发布用 `launchctl kickstart "$domain/com.mimi.internal-nightly"`，不要强制中断在途任务。检查 `events.log`、`runs/<SHA>/summary.json` 和回执。保留整个状态目录。

- `attempt` 表示上传结果不明，自动任务会停止。按其中版本和构建号核实 Apple 状态，已收到时将该文件重命名为 `accepted`。确认未收到时，先归档该文件再安排重试。
- `accepted` 且没有 `verified` 时，同一 SHA 再执行仅恢复分发。主线已更新时先按原构建号和原测试说明手工恢复并核验，禁止再传包。
- GitHub 手动接管前，确认没有运行中任务，用 `launchctl bootout "$domain" "$agent"` 暂停 Studio，核实本地回执与 Apple 记录后选择 `studio_paused`。GitHub 不读取本地回执。手动任务结束并确认分发状态后再 bootstrap。恢复时 Studio 会复核 GitHub 运行记录。

## GitHub 手动入口与正式发布

- Nightly workflow 先在无签名凭证的步骤中确认官方仓库、`refs/heads/main`、事件 SHA、checkout 的 `HEAD` 与最新 `origin/main` 完全一致。
- 同一 SHA 已有成功 Nightly 时，手动入口默认跳过。只有明确需要重发时才选择 `force_publish`。
- 确定需要发布后，先在轻量 Ubuntu job 中只检查 ASC、主 App / Widget / 通知服务扩展 profile、分发证书与临时 Keychain Secrets 是否齐全；缺失配置会在启动 macOS Simulator 回归前失败。profile 内容、App Group、Team、Bundle ID、证书和签名身份仍由后续发布 job 完整校验。
- 手动接管的 Nightly 保留原工作流名称以识别历史上传记录。只有官方主线的 Nightly 手动任务在内测成功后按同一版本和构建号提交外测。若外测失败，任务告警并在摘要中提示恢复，仍保存 `nightly-testflight-<SHA>` 上传证据 30 天。此时工作流成功只证明内部上传，请核对摘要与原构建，使用原 `TESTFLIGHT_WHATS_NEW` 及受信配置执行 `ruby scripts/ios_testflight_external.rb --submit VERSION BUILD` 恢复。不要强制重发。普通手动 iOS 发布和本地内测不自动外发。
- 正式 iOS 候选通过 iOS CI 的 `workflow_dispatch` 和 `publish_app_store` 手工触发。正式 Mac、Windows 与 agentd 由维护者从已经进入 `main` 的 commit 创建并推送 `vX.Y.Z` tag，再发送 `repository_dispatch:release` 并传入该 tag；tag push 本身不读取发布 Secret。GitHub 固定从默认分支加载 Release workflow，workflow 再在不读取 Secret 的轻量 job 中核对官方仓库、受信 main SHA、目标 tag 与 `origin/main` 可达性，最后才允许签名和发布 job 进入 `production-release` Environment。

## 实现

Nightly 的内测原始说明根据上一成功 Nightly 与当前 source SHA 之间的可达变更范围生成：包含北京时间日期、短 SHA 范围和去重后的非 merge commit 标题，只保留真正进入 iOS App 或 Widget 产物的更新，并过滤 Mac/agentd、Web、纯 CI、文档、测试与发布控制噪音。首次 Nightly、找不到祖先基线或没有 TestFlight 产物变更时会给出明确的完整验证/无新增功能兜底，内容最多 4000 个 Unicode 字符。App 的 marketing version 与 host 的 `v*` 版本线独立；build number 继续由 App Store Connect 预检分配。Windows 签名和真实 Runtime 不属于 Nightly 的阻塞链路。

## 风险与优化

- GitHub 手动任务由固定 concurrency 串行化。已有成功 Nightly run 时默认跳过。如果上传完成后 caller 的最终汇总因基础设施故障失败，也只接受同时绑定原 Nightly workflow run、head SHA 和 evidence JSON 的 artifact，不能仅凭同名 artifact 跳过。发布 Secret 缺失时只会输出缺失的变量名，不输出内容，也不会启动昂贵 iOS 回归；Apple 处理、profile 内容或签名凭证校验失败时，先核实 Apple 是否已收到构建。
- Nightly 不会替代本地恢复入口；需要指定 commit 或离线排查时，继续使用 [`git testflight-push`](local-testflight.md)。
- 当前不包含 App Store 审核、公开上架或 rollback attestation；真实需求出现后再单独评估。
