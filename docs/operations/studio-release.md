# 桌面端正式发布

由维护者在 Mac Studio 上显式运行，GitHub 不向 Studio 下发任务。只构建官方仓库已合入 `main` 的正式标签。发布工具取自已审阅的可信主线，安装包、归档和 Skill 取自标签提交，因此可以重试早于流程迁移的标签。禁止在 PR 工作树签名。

## 准备

- 跟 [Studio 预验证](apple-ci.md) 共用用户、排他锁、Xcode 27.3 和工具链。保持图形会话登录，先确认从构建会话能让访达读取磁盘数量。授权提示由设备管理者核对，超时或拒绝时停止。
- 需要 Go 1.25、Tailcat 模块的 Go 工具链、项目固定的 Bun、Rust 的两个 Darwin 目标和可用的 Apple 公证网络。预留 10 GiB 内存盘空间。GoReleaser 版本与下载校验值跟随本地发布脚本。
- Studio 上使用已有的 Developer ID Application 证书和匹配私钥，分别位于用户配置目录的 `mimi-remote-release/developer-id-application.pem` 和 `developer-id-private-key.pem`。公证复用[本地 TestFlight](../local-testflight.md) 的项目 API 配置。私有输入仅属当前账户且权限为 0600。证书换钥时先独立核对并评审更新验签脚本中的公钥摘要。
- 维护者工作站上的 GitHub CLI 登录官方仓库所有者。Studio 无需仓库写入凭据，禁止转发 SSH Agent。只传递两个已审阅的脚本以及下述产物目录，不复制签名材料。

## 操作顺序

1. 在干净同步的主线核实标签、完整提交和递增构建号。用已核实的 Studio 连接把 `scripts/check-release-studio-build.py` 和 `scripts/check-release-studio.py` 放入同一个新建的私有工具目录。构建前复核脚本与主线一致。在 Studio 工具目录运行以下命令，省略 `--sign` 只进行快照验证。

   ```bash
   python3 -I -B check-release-studio-build.py --tag "$tag" --sha "$sha" --build-number "$number" --sign
   ```

2. Studio 全新检出并验证来源，运行 Go 检查和包含访达布局的 DMG 快照。正式构建在内存盘内使用临时钥匙串，公证 DMG 与两个 Darwin 二进制，复验 Gatekeeper、公证票据和归档签名。中断或公证状态不明时先回查 Apple 记录，禁止直接重复提交。
3. 将 Studio 用户目录下 `Developer/mimi-desktop-release/<tag>-<sha>-<number>` 中的 `receipt.json` 和三个产物目录通过已核实的 SSH 连接取回工作站独立目录。在该目录撰写并审阅 `notes.md`。签名回执绑定仓库、标签、提交、检查项、九个文件的 SHA-256 及 Formula。不要手改回执或替换文件。
4. 从工作站的可信主线运行以下命令。先核对未公开草稿和全部附件，再发起正式发布。

   ```bash
   python3 -I -B scripts/check-release-studio.py stage --tag "$tag" --sha "$sha" --directory "$stage"
   python3 -I -B scripts/check-release-studio.py dispatch --tag "$tag" --sha "$sha" --directory "$stage"
   ```

5. GitHub 从当前主线加载 Release，检查来源、完整历史、签名回执、Tap 前置条件和 Windows 安装器。受 `production-release` 保护的 `prepare-release` 任务仅用 `contents: write` 访问未公开草稿，按固定草稿 ID 下载并验签核对所有附件，禁止在此步骤执行标签代码或写入仓库。两种原生 Linux 架构均须用同一份归档通过配对测试。公开前再次核验主线、标签、草稿和实测文件，原地发布草稿。Windows 附件与 Tap 由后续独立任务发布。核对公开附件、摘要和 Tap 版本。

上传中断时仅用相同回执和产物补齐草稿缺项。已存在的陌生文件、同名异内容、非本人草稿或已公开版本均会被拒绝。发布后仅补跑失败的下游任务，保留原归档。按照 [CI 排队处置](apple-ci.md#托管-runner-排队熔断与分流) 跟踪 GitHub 任务。
