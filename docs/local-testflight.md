# 本地自动发布 Mimi TestFlight

## 目标

Mimi 中转入口与购买区在所有构建中显示，订阅只在中国大陆 App Store 提供。已移除旧的发布开关；内部 TestFlight 与提交审核使用同一套界面。提交审核前仍须完成真实 Sandbox 和跨网络验收。

iOS 的日常 Nightly 由 [Mac Studio](nightly-release.md) 每天检查最新 `main`，仅当 iOS 客户端构建输入发生变化时上传 TestFlight，并在内测验证后自动提交指定外测组的 Beta 审核。手动接管前先确认 Studio 已暂停且没有待确认构建。本页的 `git testflight-push` 保留为维护者的本地、手工和恢复入口。它会先推送 `main`、核对远端 SHA，再从该 commit 创建干净 worktree，在本机完成 build number 预检、签名 Archive、上传和 `咪咪 Internal` 分发。

正式 iOS 候选仍通过 iOS CI 手工 dispatch；Mac 和 agentd 正式版本仍由维护者推送 `v*` tag。Windows 安装器由同一个正式 Release workflow 验证并上传。Nightly 不执行 App Store 审核或公开上架。公开二进制、Go/iOS CI 和协议检查继续由 GitHub workflows 负责。

## 配置

仓库内配置位于 `config/release/ios-testflight.local.env`。本机 Secrets 位于：

```text
~/.config/ios-testflight/mimi/secrets.env
```

首次配置：

```bash
mkdir -p "$HOME/.config/ios-testflight/mimi"
cp config/release/ios-testflight.secrets.example \
  "$HOME/.config/ios-testflight/mimi/secrets.env"
chmod 600 "$HOME/.config/ios-testflight/mimi/secrets.env"
./scripts/install_git_testflight_push.sh
```

MIM-78 引入 Widget Extension 后，Apple Developer 还必须先完成：

1. 注册 App Group `group.com.gaixianggeng.mimi`。
2. 注册 Widget App ID `com.gaixianggeng.mimi.carstatuswidget`，并让主 App 与 Widget App ID 都启用该 App Group。
3. 重新生成主 App 的 App Store profile，并新建 Widget App Store profile。
4. 将重新生成的主 App profile ID/name 更新到 `IOS_PROVISIONING_PROFILE_ID`、`IOS_EXPECTED_PROVISIONING_PROFILE_NAME`，并将 Widget profile 的真实 ID/name 写入已注释的 `IOS_WIDGET_PROVISIONING_PROFILE_ID`、`IOS_WIDGET_EXPECTED_PROVISIONING_PROFILE_NAME`；也可在本机 Secrets 中使用对应的 profile path 临时覆盖。

配置未完成时，`git testflight-push --check` 会明确失败；不要用主 App profile 代替 Widget profile。

#418 引入通知服务扩展后，发布前还需要：

1. App ID `com.gaixianggeng.mimi.notificationservice` 启用同一个 App Group。本机 Xcode 登录开发者账号后做一次真机构建，自动签名会注册它并生成开发 profile。
2. 为它新建 App Store profile，使用与主 App 相同的分发证书。
3. 把 profile 的 ID 或名称写入本机 `~/.config/ios-testflight/mimi/secrets.env` 的 `IOS_NOTIFICATION_PROVISIONING_PROFILE_ID` 或 `IOS_NOTIFICATION_PROVISIONING_PROFILE_NAME`；需要校验名称时再设 `IOS_NOTIFICATION_EXPECTED_PROVISIONING_PROFILE_NAME`。
4. 把 profile 的 base64 写入 GitHub repository secret `IOS_NOTIFICATION_APPSTORE_PROVISIONING_PROFILE_BASE64`；CI 与 Nightly 缺少它时会在凭据预检失败。

配置未完成时，`git testflight-push --check` 同样会明确失败；不要用主 App 或 Widget profile 代替通知服务扩展 profile。

### 签名材料清单与续期（2026-09-10 核对）

| 材料 | 名称 | 到期 | CI Secret | 本机位置 |
| --- | --- | --- | --- | --- |
| Apple Distribution 证书 | 团队 9HZ89R58PZ 的分发证书 | 2027-06-29 | `IOS_DISTRIBUTION_CERTIFICATE_BASE64`、`IOS_DISTRIBUTION_CERTIFICATE_PASSWORD` | `~/secure/` 下的分发证书目录，含 p12 与密码文件 |
| App Store Connect API Key | 发布用 Key | 不过期，可吊销 | `ASC_KEY_ID`、`ASC_ISSUER_ID`、`ASC_PRIVATE_KEY` | `~/secure/AuthKey_<Key ID>.p8` |
| 主 App App Store profile | `Mimi App Store 202608212141` | 2027-06-29 | `IOS_APPSTORE_PROVISIONING_PROFILE_BASE64` | `~/secure/mimi_ios_profiles/` |
| Widget App Store profile | `Mimi Widget App Store 202608041101` | 2027-06-29 | `IOS_WIDGET_APPSTORE_PROVISIONING_PROFILE_BASE64` | 同上 |
| 通知服务扩展 App Store profile | `Mimi Notification App Store 20260910` | 2027-06-29 | `IOS_NOTIFICATION_APPSTORE_PROVISIONING_PROFILE_BASE64` | 同上 |
| 三个 target 的开发 profile | Xcode 自动管理 | 自动续期 | 无 | Xcode 管理目录 |

- 三份 App Store profile 绑定同一张分发证书，会随证书一起到期。`~/secure/mimi_ios_profiles/` 里的副本只用于核对与应急；发布脚本每次仍用 API Key 按 secrets.env 中的 ID 或名称重新下载。
- 本机发布以 secrets.env 中的 profile ID 与名称为准，它会覆盖仓库配置中的同名变量。
- App ID 的能力发生变化后，例如启用 App Group 或推送，已有 profile 会变成 INVALID，必须重新生成。2026-06 生成的旧主 App profile 就是这样失效的。
- 开发 profile 由 Xcode 自动管理，前提是本机 Xcode 已登录开发者账号。

证书到期前一个月内续期：

1. 在 Apple Developer 新建 Apple Distribution 证书，导出 p12 与密码，放进 `~/secure/` 下新的证书目录，并更新 secrets.env 中的 `IOS_DISTRIBUTION_CERTIFICATE_PATH`、`IOS_DISTRIBUTION_CERTIFICATE_PASSWORD_FILE`。
2. 更新 GitHub secret `IOS_DISTRIBUTION_CERTIFICATE_BASE64`、`IOS_DISTRIBUTION_CERTIFICATE_PASSWORD`。
3. 用新证书为主 App、Widget、通知服务扩展各重新生成 App Store profile，更新 secrets.env 中对应的 profile ID 或名称，以及三个 `*_APPSTORE_PROVISIONING_PROFILE_BASE64` secret。
4. 把新 profile 副本放进 `~/secure/mimi_ios_profiles/`，运行 `git testflight-push --check` 确认本机配置。

### 固定版本 asc（MIM-92 第一阶段）

仓库把 `asc` 固定为 `3.4.1`，版本、macOS arm64/amd64 SHA-256 与 Developer ID Team 都记录在 `config/release/ios-asc-cli.env`。不使用 `latest`，也不把二进制或凭据提交到仓库。

本机安装和离线校验：

```bash
bash ./scripts/ios_asc_cli.sh install \
  --destination "$HOME/.local/bin/asc"

bash ./scripts/ios_asc_cli.sh check \
  --binary "$HOME/.local/bin/asc"
```

安装命令从固定的 GitHub Release URL 下载，校验 SHA-256、`codesign --verify --strict`、Developer ID Team 和 `asc version` 后才写入目标路径；目标已存在但不匹配时会直接失败，不会静默覆盖。上游 3.4.1 的 Developer ID 签名有效，但未 notarize，因此这里不把会拒绝该产物的 `spctl` 作为通过条件。

第一阶段提供三种构建号模式：

- `off`：默认本地行为，不调用 asc。
- `shadow`：查询 `asc builds next-build-number` 并记录与 Ruby 预检的差异；查询失败或不一致只告警，Ruby 结果仍唯一决定 Archive 和上传使用的 build number。
- `enforce`：与 shadow 相同，但工具校验、查询或构建号不一致会阻止发布；完成真实影子验证前不启用。

本地启用 shadow 时，只在仓库外的 `~/.config/ios-testflight/mimi/secrets.env` 增加：

```bash
IOS_ASC_BUILD_NUMBER_MODE=shadow
ASC_CLI_BIN="$HOME/.local/bin/asc"
```

调用 asc 时脚本会把现有 `APP_STORE_CONNECT_API_KEY_*` 映射为 asc 的环境变量，并在单次进程内强制设置：

```bash
ASC_TELEMETRY_DISABLED=1
ASC_BYPASS_KEYCHAIN=1
ASC_STRICT_AUTH=1
```

不要执行 `asc install-skills`，也不要创建仓库内 `.asc/config.json`。GitHub TestFlight job 会把固定二进制安装到 `RUNNER_TEMP` 并启用 `shadow`；现阶段不会用 asc 上传、分发、提交审核或替代 `altool --validate-app`。

## 使用

先做无副作用预检：

```bash
git testflight-push --check
```

预检会验证当前分支、已提交的项目配置、发布入口、本机 Secrets、证书/ASC Key 文件、Keychain 密码条目和 Xcode 等命令依赖；不会 push、Archive 或上传。Mimi 客户端的 TestFlight 按钮以该检查结果为准，未通过时只展示失败原因，不允许发布。

签名、Archive 和 Apple 服务端验证，但不上传：

```bash
./scripts/ios_testflight_local.sh \
  --dry-run \
  --ref HEAD \
  --what-to-test '本地验证，不上传。'
```

推送成功后自动发布：

```bash
git testflight-push \
  --what-to-test '验证 iPad 连接、项目、会话、日志和审批链路。'
```

普通 `git push` 只推送，不发布。标准 Git 没有客户端 `post-push` hook，因此使用显式包装命令保证“远端成功后才上传”。

客户端快捷发布的执行顺序是：用户确认 → 暂存当前授权工作区 → commit → 普通 push。TestFlight 是第二个独立确认动作，启动后由主机后台任务执行；关闭客户端页面不会中断发布，重新进入“变更”页会继续读取任务状态。

## 风险与恢复

- push 失败不会上传；Apple 阶段失败后可对同一 commit 重新执行。
- 同一 commit 成功状态保存在 `~/Library/Application Support/ios-testflight-local/mimi/`，默认防止重复上传。
- 主工作区的未提交内容不会进入构建；发布来源始终是明确 commit。
- 本机必须在线、解锁，并安装配置指定的 Xcode 与有效签名材料。
- asc shadow 的 `error` 或 `mismatch` 不是验证通过；先从发布日志中的 `ASC_CLI_SHADOW_STATUS` 核对差异，再决定是否升级为 `enforce`。
- `agentd` 重启会丢失内存中的任务展示状态；发布是否已经结束应从 `~/Library/Logs/ios-testflight-local/<project-id>/` 和 last-run 状态文件恢复核对，确认后再决定是否重试。
