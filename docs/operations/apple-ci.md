# 在专用 Mac 上预先执行 Apple 和 Go 测试

仓库所有者从同仓库 `codex/*` 向 `main` 提 PR 时，在可信开发机上主动验证已审阅的代码。
所有 Mac 任务都需要有效的 Studio 结果。缺少证明时，Ubuntu 上的分流检查直接失败，
PR Gate 保持失败，不申请托管 Mac。Linux Go、外部贡献、主线推送和发布流程沿用各自的策略。
不在个人电脑上注册可被公开 PR 触发的 runner，也不在 Studio 上执行外部代码。

启动脚本、`apple-route.yml`、共享 Action 或未知 `.github/` 路径变更可能使 Studio 无法承接任务。
已知工作流仅在 Studio 实际替代的任务定义与基线一致时可复用证明。受影响的 Mac 任务会阻止提交。
先审阅具体差异，可独立交付的编排改动应单独验证。不能通过隐藏变更或跳过测试获得通过。

## 机器准备

- 控制端使用干净、与远端一致的 `main`，安装 Git、Python 3.9+、GitHub CLI、
  Tailscale 和 OpenSSH。使用已登录的仓库所有者身份，提前核实 SSH 主机密钥。
- 执行端须属于同一 Tailscale 用户，使用已登录图形桌面的 macOS 构建账号。
  准备独立空白工作目录，使用公开地址克隆本仓库到相对主目录的
  `Developer/mimi-ci/src/benchmark`。只在此副本切换待测合并提交。
  工作目录、锁、缓存、测试结果均由该账号独占。保留足够的可用空间。
- 在同一根目录下的 `tools/Xcode-27.3.app` 安装正式版 Xcode 27.3
  (27C47，模拟器 SDK 24C60)，完成首次启动组件安装。保留系统默认开发者目录。
  iOS 26.2 上必须恰好有一台可用的 `iPad Pro 13-inch (M5)`。普通 PR 还可复用全量测试的
  `Mimi Full Shard 2`。两台都须为同型号的 13 英寸 M5（12 GB），不要把分片机改成主机同名。
  Go 版本分别以根目录和 Tailcat 的 go.mod 为准，另需 Bun、Rust、Ruby 和 Python。
- 测试会执行所选提交里的构建脚本。独立目录和去掉 SSH 转发不能隔离同账号的文件。
  使用没有个人数据、生产权限和发布凭据的专用账号或虚拟机。逐次审阅代码与依赖，
  不接收外部提交自动触发，也不给测试进程传 GitHub 写入身份。

## 根模块 Go

`go=true` 时复用下面的同一控制器。Studio 把合并树的 Git 对象传到独立的 Ubuntu 24.04 arm64 虚拟机，核对树哈希后运行格式、模块、协议、vet 和 `go test ./... -count=1`。只缓存依赖与编译产物。Linux 任务可与原有 macOS 任务并行，宿主的源码与签名目录不挂进虚拟机。测试代码仍须先审阅。

用 Homebrew 安装 Lima 后，在执行端创建一次专用实例。已有实例不要重复创建。

```bash
limactl start --name=mimi-go --tty=false --vm-type=vz --cpus=6 --memory=8 --disk=24 \
  --mount-none --containerd=none \
  --set '.ssh.loadDotSSHPubKeys = false | .ssh.forwardAgent = false | .propagateProxyEnv = false | .portForwards = [{"guestPortRange":[1,65535],"ignore":true}]' \
  template:ubuntu-24.04
limactl shell --workdir=/tmp mimi-go
```

在虚拟机内安装 `build-essential`、Git、Ruby、Python 3 和 Go。将 [Go 官方下载](https://go.dev/dl/)的 `go1.25.0.linux-arm64.tar.gz` 校验 SHA-256 后解包至 `/opt/mimi-go`，确认 `/opt/mimi-go/bin/go version` 与根模块一致。升级时同步核对执行脚本和校验摘要。控制器会启动已停止的同名实例。没有可用实例或版本不匹配时走托管验证。

- 有效的 `Studio Go / linux` 记录覆盖 Linux arm64 测试、Linux amd64 服务端与托盘、Linux arm64 托盘和 Windows amd64 两个二进制的交叉编译。托管回退在 Ubuntu x64 运行。交叉编译不执行目标二进制。
- PR Gate 在 GitHub 上运行 Windows 目标依赖图选包后的原生 vet、测试与始终执行的安装策略检查，以及打包、原生协议和 GoReleaser 配置检查。`go.mod`/`go.sum`、相关工作流或影响不明路径保留 Windows 全量测试；纯 iOS、非 Windows 平台 Go 文件和纯图标/资源改动跳过 `go test`，但打包策略检查不能跳过。Tailcat 的完整模块集成测试由 `tailcat_integration` 范围控制仍在 Linux 运行，纯 iOS 改动跳过。
- `tailcat=true` 时，Studio 在 macOS 验证原生文件权限并构建桌面程序，发布 `Studio Apple / tailcat`。GitHub 继续验证 Linux 和 Windows 的原生权限、构建及 Linux 本地配对。上述所有者 PR 缺少证明时，分流失败，矩阵不会启动。
- 文件行数由所有 PR 和主线推送必经的公开仓库检查覆盖。仅修改行数规则不会启动 Go 和 iOS 全套构建。

## 一次安装，覆盖同一克隆的新旧工作树

在已同步且干净的可信 `main` 运行 `python3 -I -B scripts/ci-apple-hook.py --install`。
仓库公共 `pre-push` 先把原始参数和输入交给原 hook，再检查 `origin` 上每个 `codex/*` 分支更新。
缺少适用证明时拒绝推送，按提示从主题工作树调用主线版提交器。它不会自动执行未经审阅的候选代码。
不需要 Studio 的变更、删除分支和推送标签不受此检查限制。移动主线目录后重新安装。
`--uninstall` 恢复原 hook。自定义 `core.hooksPath` 或符号链接需要单独核实，安装器不会覆盖。

这是本地防误操作措施。另一份克隆需另装。网页操作不经过本机，GitHub 仍会独立核对 Mac 证明。
本地 hook 的例外不能改变 GitHub 对所有者 PR 的分流规则。

## 开 PR 前

先完成日常分层验证，提交并审阅改动。在同一仓库中保留独立、干净的 `main` 工作树，
在待提交的 `codex/` 工作树调用可信主线中的提交器。以下 `MAIN_DIR` 指向该主线工作树。

```bash
python3 -I -B "$MAIN_DIR/scripts/ci-apple-submit.py" --dry-run
python3 -I -B "$MAIN_DIR/scripts/ci-apple-submit.py"
python3 -I -B "$MAIN_DIR/scripts/ci-apple-submit.py" --check-ready
```

1. 脚本拉取 `origin/main`，与 GitHub 仓库的主线提交核对，只快进本地 `main`。本地主线领先或分叉时停止。
2. 脚本先预合并并判断验证范围。需要 Studio 且主题分支尚未包含最新主线时，自动生成普通双亲合并提交，保留已有提交历史。工作树有未提交改动或预合并冲突时停止，先手动处理、复核改动再运行。仅需托管的分支不会因此多出合并提交。
3. 核对合并双亲与文件树后，以新 SHA 重新计算范围并检查已有证明。需要补证时先在已审阅的主题工作树检查源码行数，涉及 iOS 时同时检查本地化。失败就停止，不推送、不占 Studio。
4. 新 PR 和已有 PR 需要补证时，都先推带随机后缀的临时 `codex/studio-pre-*` 分支。出证后仅清理本地有归属记录、尖端仍为预期 SHA 的临时分支，再推送正式主题分支。
5. 如果验证期间远端主线或本地主题提交变化，脚本会在更新原 PR 前停止。重新核对后再次提交，不能将旧证明用于新基线。

`--dry-run` 不更新本地或远端分支。遇到需要同步的分支时，预览只报告下一步，不预测新提交的证明。
从其他工作树调用时用 `--branch` 指定主题分支，自动合并需要该分支已检出。`--head` 可锁定同步前已审阅的分支尖端。
如指定 `--main-dir`，请使用同一仓库的主线工作树根目录，确保控制器能读取尚未推送的新合并提交。
新开 PR 前用 `--check-ready` 复核远端分支、合并树及证明。它不推送、不发布状态、不启动 Studio。
旧版工作流已抢跑时仍可执行救援，`--no-rescue` 可关闭该行为。
`--fallback-hosted` 仅在无需 Mac 且确认 Studio 离线时允许 Linux Go 改用托管。
这种情况下，开 PR 前用 `--check-ready --fallback-hosted` 核对远端分支，Linux Go 交给 GitHub 执行。
SSH 失败、忙碌、任务结果未知、工具链不匹配或测试失败都不能据此自动回退。

如需手动分步执行，先将最新主线同步到主题分支并审阅结果，按上面的新旧 PR 规则推送待验证分支，再在可信主线目录运行下列命令。
`BUILD_MAC` 是本地 SSH 别名，`TOPIC` 是已推送的分支，`REVIEWED_HEAD` 是已核实的完整提交 SHA。
本地要有该对象，必要时先 fetch。不要在待测分支上运行发布程序。

```bash
python3 -I -B scripts/ci-apple-controller.py --host "$BUILD_MAC" --branch "$TOPIC" --head "$REVIEWED_HEAD" --plan
python3 -I -B scripts/ci-apple-controller.py --host "$BUILD_MAC" --branch "$TOPIC" --head "$REVIEWED_HEAD" --publish
```

第一条在可信主线计算范围并核对远端引用，不占 Studio 的锁。一键提交器直接执行第二条，全部通过后逐项发布
`Studio Apple / <任务>` 或 `Studio Go / linux` 提交状态。省略两个可选开关时只测试，不写 GitHub。
执行端只通过匿名 HTTPS 拉取固定仓库，核对两端计算的合并树。PR 先检查本地化，随后预检和两路 Go 可以并行。
普通 iOS PR 在预检成功后进入 `ios_build`，依次构建两个 scheme。每次先移出该 scheme 的旧 `.xctestrun`，
确认本轮生成了唯一的新配方，再分别克隆构建产物到独立的 DerivedData。
`core` 在固定 M5 上跑核心，`image` 在分片机上同时跑两组 UI。各自持有设备租约，分别核对结果包中的设备和用例。
两路都通过后才继续后续 Mac 任务。报告按计划顺序列出阶段，重叠的耗时不能相加。

分片机缺失、重名、型号不符或开跑前已忙时，普通 PR 仍在固定 M5 上串行执行，不新建设备。
若候选合并树修改了 `scripts/ios-dev.sh` 或 `scripts/test-conversation-regressions.sh`，也走原串行路径，直接验证改动后的测试入口。
选择双机后若发生租约竞争，沿用等待预算。构建、测试或核验失败时取消同轮其他任务并等待退出，不切回串行重试。
全量、Nightly 和兼容性试验不使用这条并行路径。不同 PR 仍然互斥。
控制端显示阶段、错误类型和退出码；详细结果留在执行端 `results`，不传原始日志。

## 断线后接管原任务

短 SSH 只负责提交、查状态、取结果和请求取消。Studio 独立进程在 `checkout.lock` 前按 PR 入队时间等候，
持锁后才切换副本，再等 `trial.lock`。显示的名次只统计 PR；定时任务仍按原有共享锁互斥，不占 PR 序号。
以下命令在可信主线运行。主线已推进时，查询和取消可追加 `--base` 指定原基线的完整 SHA。

```bash
BUILD_MAC="$(git config --local --get mimi.studioHost)"
python3 -I -B scripts/ci-apple-controller.py --host "$BUILD_MAC" --health
python3 -I -B scripts/ci-apple-controller.py --host "$BUILD_MAC" --head "$REVIEWED_HEAD" --status
python3 -I -B scripts/ci-apple-controller.py --host "$BUILD_MAC" --head "$REVIEWED_HEAD" --cancel
```

`--health` 显示持锁方、Xcode、SDK、模拟器和虚拟机检查结果。`--cancel` 仅在确需停止时运行，
请求发出不代表锁已释放。中断本地等待不会取消远端任务。恢复连接后，在同一克隆的主题工作树重新运行提交器。
公共 Git 目录的 `mimi-studio` 和 Studio 私有 `jobs` 目录按完整基线、主题提交、合并树及随机值关联同一轮验证。
七天内可继续等待或认领结果。不要复制私有记录、手删锁或按名称批量删除临时分支。结果未知时保留临时分支供远端拉取。

控制器复核全部适用阶段、测试计数、工具链、提交、远端引用及所有者。发布中断后，仅凭同一份完整报告补发缺失项。
若报告已变化、证据被撤销或没有对应本地记录，请复核状态并提交新版本。任一阶段失败都不能单独发布其他阶段。

`--rescue-only` 不同步分支。救援先核对本次 PR、基线、提交、完整证明及可替代的托管任务。
只有同一轮尝试达到 `completed` 且结论为 `cancelled`，才复核后重跑。等满 120 秒仍未结束时保留本地记录，
核实 GitHub 状态后重新运行 `python3 -I -B scripts/ci-apple-submit.py --rescue-only`。不会仅因 Windows、Linux 集成或 Go 打包仍在运行就取消整轮。

确认状态已发布再开 PR。GitHub 在每个 Apple 任务启动前读取一次记录。
已打开的 PR 推送新提交会立即触发 GitHub，迟到的记录不会取消在途任务。
更新已有 PR 时，先在独立的同仓库 `codex/` 分支验证，确认状态后再将原分支快进到同一提交。
若更新事件中的临时合并提交与实际检出值冲突，校验器仅向本仓库读取一次该 PR。
当前 PR 必须仍然打开，且作者、仓库、目标分支、双亲与合并提交全部吻合，才能继续核验证据。
分流失败时，查看 `apple-route / verify` 步骤日志中的 `Apple CI` 原因码。
`pr-refresh-mismatch` 表示实时复核不符，`status-query-error` 表示无法读取提交状态，
`no-matching-status` 表示没有可复用的成功记录。日志不包含事件正文或接口返回值。

### 基线变化后恢复

核对本轮 PR Gate 的 `referenced_workflows[].sha` 所指合并提交的双亲和文件树。
仅当它们仍与 Studio 结果相符时，补齐证明后重跑分流检查。旧运行沿用原提交，
重开 PR 时也可能暂时引用上一份合并树。主线已前进时重新执行提交器，按新基线验证后
快进主题分支，让新的 PR 事件触发检查。不要循环重开 PR 或重试旧基线。

## 托管 Runner 排队熔断与分流

等待 PR、主线或发布检查时，在可信主线用宿主阻塞等待下面的只读命令。`RUN_ID` 取自目标 Actions 运行，`HEAD_SHA` 用已核实的 PR 最新提交或主线发布提交的完整 SHA。接手时先查原运行和尝试编号，避免重复触发。

```bash
python3 -I -B scripts/ci-queue.py "$RUN_ID" --head "$HEAD_SHA"
```

脚本每 30 秒读取本仓库的运行和当前尝试的任务。只结束本地等待，不取消任务、不重跑、不发布检查状态。收到预警或超时立即向用户报告，无需等整轮结束。

| 退出码 | 当前情况 | 接下来做什么 |
| --- | --- | --- |
| `4` | 任务排队满 5 分钟，仍未分配机器 | 报告耗时，提前检查分流。保留在途任务，继续等待同一轮时在原命令追加输出中的 `--after-warning N`。 |
| `3` | 首次确认托管 Runner 分配超时 | 停止原样重跑，列出受阻任务和等待时长，立即按下方顺序评估替代路径。 |
| `2` | 查询失败、数据不完整或提交、尝试编号不符 | 重新核对远端最新提交和原运行，仅恢复查询，不据此触发 CI。 |
| `1` | 运行未通过，未确认分配超时 | 核对实际失败步骤、并发替换或取消原因。已启动后的测试超时按测试问题排查。 |
| `0` | 该次运行成功 | 仍需确认最新提交的全部必需检查。 |

只有任务未分配 Runner、未执行步骤且失败注解明确说明托管机器分配失败，才判为排队超时。单独的容量提示或 `cancelled` 不足以定性。未启动任务的 `started_at` 也可能有值，等待按任务创建至结束或当前时间计算。并行区间不相加。

1. 先查实际改动范围和分流原因。可信且适用的任务按上文在 Studio 预验证，更新已有 PR 时先用独立分支。若改动相互独立，可拆分验证流程变更与产品改动。不得为复用结果隐藏影响校验的变更。
2. 外部贡献和仅托管环境具备的非 Mac 检查仍走托管。所有者的 `codex/*` PR 缺少有效 Mac 证明时，按上文恢复，不回退到托管 Mac。说明具体限制和可并行完成的工作。只有容量恢复、阻塞原因已解决或用户明确要求重试时，才在授权范围内重试受影响任务及必要依赖。保留已通过结果，不循环重跑整轮。
3. 发布任务先核实上传回执和 Apple 状态，按 [Nightly 恢复步骤](../nightly-release.md#安装和排查)处理。不能因 CI 超时重复上传，也不能让 Studio 与手动接管并行发布。

例如，[一次 PR 检查](https://github.com/gaixianggeng/mimi-remote/actions/runs/50113499406)的两项 iOS 回归同时等了 15 分 02 秒，均未启动。报告时附上运行链接，说明会先核对能否拆分改动并在 Studio 验证，保留托管必需检查。

## 合入 main 后的核验

普通双亲合并后，`Main CI` 先按主线实际差异计算范围，再通过 GitHub 公开只读接口核对同仓库所有者的 `codex/` PR。仅使用最新且七天内成功的 `PR Gate`，读取可复用工作流实际使用的临时合并提交，核对原 PR 编号、两个父提交和完整文件树。不会仅凭 PR 标题、分支名或汇总绿灯跳过测试。

- 分别检查 Go（含 Windows 原生测试）、iOS（含 Linux Tailcat）、Mac App、Rust、Windows App、文档和 Codex 协议的任务。Studio 承接的测试还要核对当前成功状态、时间和工具链摘要。Darwin Go、桌面 Tailcat 和条件全量只在 PR Gate 内按需运行。主线复用通过全量覆盖的核心时，必须同时核对全量工作流、UI、预检及其分流凭证。
- 范围和证据必须匹配：`tailcat_integration=false` 时 `Tailcat integration (Linux)` 按范围跳过可复用，范围为 true 时跳过按漏跑重跑。Studio 证明只覆盖其 Apple/Go Linux 任务，不替代 Linux Tailcat 集成。
- 查看 `Verify merged PR checks` 日志或摘要。`reused` 表示命中原 PR 的通过记录，`run` 表示需要执行，`out of scope` 表示本次没有相关改动。
- 基线、文件树或任务不符，证据失效，接口超时或限流时，按实际影响补跑。squash、rebase 或直接推送也不复用 PR 结果。主线完整历史安全扫描始终保留。
- PR 修改 CI 校验逻辑时，GitHub 仅加载主线校验脚本。候选改动了启动脚本 `scripts/ci-apple-trial.py`、`scripts/ci-apple-go.sh` 或 `scripts/ios-device-gui-handoff-macos.sh` 时，Studio worker 拒绝执行。已知工作流按 Studio 替代任务的步骤、环境、默认配置、矩阵与路由定义核对。仅更改其他任务时可以复用已有证明。涉及受保护任务、`apple-route.yml`、共享 Action 或未知 `.github/` 路径时，所有者的 `codex/*` PR 会阻断无法验证的 Mac 任务。其他来源沿用托管策略。更新 Xcode、模拟器或 Go 策略时同步升级摘要并重新验证。

## 合并与回退

`PR Gate` 仍是必需检查。所有命中任务都要成功。范围标记缺失、测试失败、取消或无凭证跳过会阻止合并。

- 普通 iOS 改动使用 `Studio Apple / ios`，覆盖预检、核心和两组 UI。UI 一次启动，按方法核验图片恢复 5 项和桌面队列 6 项。
- `ios_full=true` 时，PR Gate 调用 `iOS Full Tests`。Studio 用 `ios_ui` 单独证明预检和 UI，核心由同一份全量结果核对。只有 `full` 的有效凭证或托管全量通过后，才能合并。两种 iOS 凭证不可互换。
- 托管回退共用 M5 模拟器准备步骤，按 Git 模块树、构建脚本、依赖锁和工具链取缓存。只有 main 推送的核心回归通过后才保存模拟器缓存。

[Internal TestFlight Nightly](../nightly-release.md) 由 Studio 独立定时执行。手动触发的 iOS 验证和正式发布仍走原有 GitHub 环境。[桌面端发布](studio-release.md)由 Studio 独立完成 Mac 构建、签名与公证。不可用其他 Xcode 的试验数据替代正式记录。
Studio 对已有快照只读比对，不重录。改动快照基线、完整测试入口或测试清点脚本时，
Studio 仍用固定的 Xcode 27.3 和 iOS 26.2 跑完整 XCTest，通过后发布 `Studio Apple / full`。
Studio 发现差异时不发布成功证据，也不在 Studio 上重录。
需要重录时，仍用托管完整 XCTest 的 `--record-failed-snapshots` 生成失败快照。

## Studio 每日全量测试

**升级时要同步两个定时脚本。** 每日全量与 [Nightly](../nightly-release.md#安装和排查) 在取得共享锁后写入持锁类型和开始时间。
两者都会逐字节核对安装副本与主线。合并后需在下一次调度前，从已审阅的新主线分别更新两个已安装的脚本并运行 `--check`，
否则旧副本会拒绝执行。已加载的 LaunchAgent 不重复 bootstrap，不用 `--run` 验证安装，也不触发上传。

每日全量 XCTest 也可在 Studio 上用与 Nightly 相同的 LaunchAgent 模式于北京时间 03:40 运行（复用 `Developer/mimi-ci/checkout.lock` 与 `trial.lock`，不注册 GitHub Runner、无写入凭据）。相同 SHA 或自上次通过以来未命中 `ios` / `ios_full` 范围时自动跳过，结果保存在 `~/Developer/mimi-daily-full/runs/<SHA>/`。

```bash
set -eu
umask 077
root="$HOME/Developer/mimi-daily-full"
agent="$HOME/Library/LaunchAgents/com.mimi.daily-full.plist"
domain="gui/$(id -u)"
mkdir -p "$root" "$HOME/Library/LaunchAgents"
install -m 700 scripts/ci-apple-daily-full.py "$root/daily-full.py"
/usr/bin/python3 -I -B "$root/daily-full.py" --check
/usr/bin/python3 -I -B "$root/daily-full.py" --plist > "$agent"
plutil -lint "$agent"
launchctl bootstrap "$domain" "$agent"
```

在 Studio 确认该定时任务正常执行后，即可移除 `.github/workflows/ios-full-tests.yml` 的 `schedule` 触发，仅保留 `workflow_call` 与 `workflow_dispatch` 供 PR 和快照重录使用。

停用预验证只需停止使用 `--publish`。对尚未开 PR 的同一提交，需重验时先在相同上下文撤销
成功状态或提交新版本。已启动的 workflow 不会自动撤销，等待最新检查实际通过再合并。
若需移除整套分流，通过普通 PR 回滚相关 workflow 和脚本，保留主分支保护。
