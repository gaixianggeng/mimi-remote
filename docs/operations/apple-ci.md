# 在专用 Mac 上预先执行 Apple 测试

仓库所有者在可信的开发机上主动发起一次验证。适用范围是已审阅的同仓库
`codex/` 分支，目标为 `main`。外部贡献、未知来源或改动 CI 验证流程的 PR 走 GitHub 托管。
不在个人电脑上注册可被公开 PR 触发的 runner。

## 机器准备

- 控制端使用干净、与远端一致的 `main`，安装 Git、Python 3.9+、GitHub CLI、
  Tailscale 和 OpenSSH。使用已登录的仓库所有者身份，提前核实 SSH 主机密钥。
- 执行端须属于同一 Tailscale 用户，使用已登录图形桌面的 macOS 构建账号。
  准备独立空白工作目录，使用公开地址克隆本仓库到相对主目录的
  `Developer/mimi-ci/src/benchmark`。只在此副本切换待测合并提交。
  工作目录、锁、缓存、测试结果均由该账号独占。保留足够的可用空间。
- 在同一根目录下的 `tools/Xcode-27.3.app` 安装正式版 Xcode 27.3
  (27C47，模拟器 SDK 24C60)，完成首次启动组件安装。保留系统默认开发者目录。
  仅使用一台可用的 iPad Pro 13-inch (M5) 模拟器，系统为 iOS 26.2。
  Go 版本分别以根目录和 Tailcat 的 go.mod 为准，另需 Bun、Rust、Ruby 和 Python。
- 测试会执行所选提交里的构建脚本。独立目录和去掉 SSH 转发不能隔离同账号的文件。
  使用没有个人数据、生产权限和发布凭据的专用账号或虚拟机。逐次审阅代码与依赖，
  不接收外部提交自动触发，也不给测试进程传 GitHub 写入身份。

## 开 PR 前

先完成日常分层验证，审阅差异，推送主题分支。控制端在可信主线目录运行下列命令。
`BUILD_MAC` 是本地 SSH 别名，`TOPIC` 是已推送的分支，`REVIEWED_HEAD` 是已核实的完整提交 SHA。
本地要有该对象，必要时先 fetch。不要在待测分支上运行发布程序。

```bash
python3 -I -B scripts/ci-apple-controller.py --host "$BUILD_MAC" --branch "$TOPIC" --head "$REVIEWED_HEAD" --plan
python3 -I -B scripts/ci-apple-controller.py --host "$BUILD_MAC" --branch "$TOPIC" --head "$REVIEWED_HEAD" --publish
```

第一条只在专用副本准备合并并核对范围。第二条实际运行并在全部通过后逐项发布
`Studio Apple / <任务>` 提交状态。省略两个可选开关时只测试，不写 GitHub。
执行端只通过匿名 HTTPS 拉取固定仓库，核对两端计算的合并树，串行复用缓存和模拟器。
控制端只接受当前 SSH 调用的结果，复核阶段、测试计数、工具链、提交、两条远端分支和仓库所有者。
失败时检查专用副本旁 `results` 下的私有汇总与测试结果包，不上传原始日志。
若写入中断，先核对目标提交已有状态。已有匹配的有效成功记录时会拒绝重新发布，
避免复测中断后沿用旧结果。纯计时试跑不会更新或撤销已发状态。

确认状态已发布再开 PR。GitHub 在每个 Apple 任务启动前读取一次记录。
已打开的 PR 推送新提交会立即触发 GitHub，迟到的记录不会取消在途任务。
更新已有 PR 时，先在独立的同仓库 `codex/` 分支验证，确认状态后再将原分支快进到同一提交。
若更新事件中的临时合并提交与实际检出值冲突，校验器仅向本仓库读取一次该 PR。
当前 PR 必须仍然打开，且作者、仓库、目标分支、双亲与合并提交全部吻合，才能继续核验证据。
如有回退，可查看 `apple-route / verify` 步骤日志中的 `Apple CI` 原因码。
`pr-refresh-mismatch` 表示实时复核不符，`status-query-error` 表示无法读取提交状态，
`no-matching-status` 表示没有可复用的成功记录。日志不包含事件正文或接口返回值。

普通双亲合并到 main 后，只有实际合并内容和原 PR 对得上才复用。主线前移、
squash、rebase、证据超过七天、后续失败、验证脚本或工作流变化都会回到托管测试。
记录绑定的 Xcode 和模拟器策略更新时须同步升级版本摘要并重新验证。

## 合并与回退

`PR Gate` 仍是必需检查。iOS 核心与图片 UI 必须一起成功，Mac App、Darwin Go 和
按路径触发的完整 XCTest 各自核验。Linux Tailcat、Windows、仓库安全和其他适用检查照常运行。
[Internal TestFlight Nightly](../nightly-release.md) 由 Studio 独立定时执行。手动触发的 GitHub 验证和正式发布仍走原有 GitHub 环境。不可用其他 Xcode 的试验数据替代正式记录。
Studio 对已有快照只读比对，不重录。改动快照基线、完整测试入口或测试清点脚本时，
完整 XCTest 保留在托管 macOS 26 上运行并归档，其余符合条件的任务仍可复用。
Studio 发现差异时不发布成功证据。需要重录时使用托管完整 XCTest 生成的失败快照。

停用预验证只需停止使用 `--publish`。对尚未开 PR 的同一提交，需重验时先在相同上下文撤销
成功状态或提交新版本。已启动的 workflow 不会自动撤销，等待最新检查实际通过再合并。
若需移除整套分流，通过普通 PR 回滚相关 workflow 和脚本，保留主分支保护。
