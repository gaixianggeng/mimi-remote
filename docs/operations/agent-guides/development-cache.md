# Worktree 与开发缓存

- Worktree 只隔离源码、未提交改动和必须与分支绑定的状态。DerivedData、Rust `target`、Go 工具下载等 GB 级可再生缓存放在仓库外，用 `bash ./scripts/development-cache-path.sh <组件>` 取路径；Go 复用自身的全局 build/module cache。`scripts/check-agent-rules.sh` 会拦截没有走共享缓存的 `-derivedDataPath`。
- 新脚本只有在产物确实依赖分支路径、且工具无法可靠检测输入变化时，才把缓存放进 Worktree，并在脚本里写“development-cache 例外：<原因>”。
- 清理磁盘前先确认没有相关构建进程或设备租约。只删 Git 忽略且可再生成的目录，例如旧的 `.build`、`target` 和 `ios/MimiRemote/build`。
- 共享缓存异常时只清理对应组件目录并重新构建，不为同一设备、配置或 Issue 另建一份缓存绕过。
