# 维护 Mimi Remote 官网

静态站的根目录是 `web/`。首页介绍接续任务、助手差异、连接费用和双端安装。`/start/` 说明如何首次配对，`/updates/` 摘录已公开的正式版变更。三页共享 `appearance.js`、`site.js` 和 `workbench.css`。`styles.css` 还用于隐私和条款页。部署时排除站点目录中的 shell 脚本。

## 更新内容

- 在文本叶节点保留英文原文，中文放在 `data-zh`。图片与控件同步填写 `data-alt-zh`、`data-label-zh`。跨页链接加 `data-preserve-lang`，验证 `?lang=zh`、`?lang=en` 与页内锚点可以合用。关闭脚本后仍可读英文、查看安装包和访问文档。
- 核对 [App Store](https://apps.apple.com/app/id6778076511) 和 [电脑端正式发布记录](https://github.com/gaixianggeng/mimi-remote/releases/latest)。按实际发布时间分别写入更新日志。开发版截图保留预览说明，不把测试版能力写成全部平台可用。权限、助手、共享会话与连接要求可对照 [快速入门](../quickstart.md)。订阅价格和试用资格以 Apple 的地区上架信息为准。
- 下载区引用固定版本资源。用下列命令核对公开资产 URL，一起更新三个 `data-package` 区块、指南、版本与签名提示。Mac DMG 和 Windows EXE 各需同名 `.sha256` 文件。Windows 还提供 `.metadata.json`。检查 `checksums.txt` 覆盖两个 Linux 压缩包。保留最新正式版入口。

```bash
gh release view --repo gaixianggeng/mimi-remote --json tagName,assets --jq '.tagName, .assets[].url'
```

## 更新素材

`web/assets/demo/{场景}-{zh|en}-{light|dark}.webp` 共 28 张。手机和 iPad 预览用原生 SwiftUI 组件与虚构的 Notes 项目数据渲染。真实录屏、通知示意和预览界面分别标注。旧脚本 `web/capture-screenshots.sh` 用于保留的 `assets/shots/`，不会更新这组预览。

| 场景 | 内容 | 导出像素 |
| --- | --- | --- |
| chat、changes | ConversationView 与悬浮标题栏，普通对话和详细记录 | 780 × 1688 |
| progress、review | ConversationTimelineView 读取文件、修改文件与运行测试 | 780 × 860 |
| ask、approve | PendingUserInputActionCard、PendingApprovalActionCard | 780 × 860 |
| ipad | 侧栏项目行和与之对应的同一会话 | 2316 × 1512 |

1. 按 [iOS 约定](agent-guides/ios.md) 使用固定 M5 模拟器与 `ios-dev.sh`。如需重拍，在本地测试夹具中参照 `ConversationTimelineProviderPresentationSnapshotTests` 的内存会话和主题设置。以表中像素的一半作为点尺寸，2 倍输出。手机先给顶部预留 49 点。当前故事是退出编辑器丢失草稿、选择停笔一秒后保存、批准测试、核对保存逻辑。检查中英文换行和键盘、标题遮挡。
2. 只使用演示数据。移除路径、标识符和元数据，核对图片、封面、视频转场与最后一帧。新图按 WebP 质量 89 左右导出。同名替换图片时同步提升 `web/site.js` 与 `web/appearance.js` 的资源版本，并更新 `web/check-site.sh` 和页面引用的对应缓存参数。玻璃风格短片用 H.264、yuv420p、无音频，保留静态封面、原生播放控制与说明，禁止自动播放。变更比例时同步修改 HTML 尺寸和设备框。
3. 更新 `assets/og.png` 时用浅色首页、图标、真实预览和简短标题，导出 1200 × 630。同步三页分享标签、缓存版本、双语描述和首页结构化数据。新增页面要检查 canonical、hreflang 与 `sitemap.xml`。

## 预览和检查

从仓库根目录启动本地静态站，示例端口可替换。

```bash
python3 -m http.server 8000 --bind 127.0.0.1 --directory web
```

另开终端运行浏览器检查。测试工具安装在共享开发缓存中。Chrome 使用本机安装，WebKit 使用 Playwright 提供的浏览器。线上站点没有运行时依赖。

```bash
cache="$(bash ./scripts/development-cache-path.sh website-tools)"
npm install --prefix "$cache" --no-save playwright@1.62.1
PLAYWRIGHT_BROWSERS_PATH="$cache/browsers" "$cache/node_modules/.bin/playwright" install webkit
bash ./web/check-site.sh 8000 chrome
bash ./web/check-site.sh 8000 webkit
```

检查覆盖 320、390、768、1440 宽度，语言、主题、减少动态、演示、键盘、放大、播放、安装包与跨页导航。另目视检查中英文首屏断行、操作特写、分享图和小屏触控。正式发布前复核下载链接与校验值。上线后再检查实际域名、缓存、视频播放与外部平台抓取情况。
