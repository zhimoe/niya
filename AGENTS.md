# Niya 开发指南

Niya 是基于 Nim（`>= 2.4.0`，`--mm:yrc`、`--threads:on`、`-d:ssl`）开发的终端 Agent CLI，提供全屏与行内 TUI、远端客户端 `connect`、stdio RPC、ACP、本地 HTTP/SSE 服务与 Nim SDK，需同时兼容 macOS、Linux 与 Windows 原生控制台。

## 常用命令

在仓库根目录执行。自动运行范围见 [CI 配置](.github/workflows/ci.yml)。快速单测、浏览器和跨进程任务脚本可在本地单独运行。

- 静态与命名风格检查（CI 必检）：`nim check --hints:off --styleCheck:error src/niya.nim`
- SDK 与测试入口（CI 必检）：`nim check --hints:off --styleCheck:error src/niya/sdk.nim`、`nim check --hints:off --styleCheck:error tests/test_all.nim`。非 Windows 另跑 `sh -n install.sh`。
- 嵌入 SDK 示例检查：`nim check --hints:off --styleCheck:error examples/embed_niya.nim`
- 快速单测：`nimble unit`。模块依赖、测试注册与资源回收检查：`python3 scripts/check_repo_hygiene.py`。
- 构建发布二进制：`nim c -d:release -o:niya src/niya.nim`（或 `nimble build`）
- 完整构建并运行单元测试与集成测试：`nimble test`
- 发布版本：先同步 `src/niya/release_info.nim`，再推送 `vX.Y.Z` 标签。标签会触发 [Release 工作流](.github/workflows/release.yml)，自动构建 macOS / Linux / Windows x64 包、生成 `SHA256SUMS` 并发布 GitHub Release。已有标签可在 Actions 中手动输入标签补发。安装脚本为 [install.sh](install.sh)。
- 按改动面运行 Python 端到端 / PTY 回归（需先构建可执行文件）：
  - 配置目录隔离与远端连接（全平台）：`python3 tests/check_independent_home.py "$PWD/niya"`、`python3 tests/check_connect.py "$PWD/niya"`。
  - TUI 滚动、鼠标与拖选（macOS/Linux）：`python3 tests/check_tui_scroll.py "$PWD/niya"`
  - TUI 文件回退（macOS/Linux）：`python3 tests/check_tui_rewind.py "$PWD/niya"`
  - TUI 文件链接与预览面板（macOS/Linux）：`python3 tests/check_tui_preview.py "$PWD/niya"`
  - 子 Agent 批量 / steer / 提问（macOS/Linux）：`python3 tests/check_subagent_advanced.py "$PWD/niya"`
  - Goal Mode 与 Hooks（macOS/Linux）：`python3 tests/check_goal_hooks.py "$PWD/niya"`
  - ACP / HTTP 适配器（全平台）：`python3 tests/check_acp.py "$PWD/niya"`、`python3 tests/check_http.py "$PWD/niya"`
  - 浏览器环境与 RPC 控制（全平台）：`python3 tests/check_browser.py "$PWD/niya"`
  - 跨进程后台 Shell 任务（全平台）：`python3 tests/check_cross_process_tasks.py "$PWD/niya"`
  - Windows 原生控制台：`python tests/check_windows_console.py .\niya.exe`

## 文档与按需阅读规则

修改对应模块前，先阅读相关文档，避免重复踩坑或破坏既有不变量：

- [文档索引](docs/README.md)汇总现行约定和历史记录。新增未完成事项合并到[统一清单](docs/missing-features.md)，完成后移除对应条目。
- 修改配置迁移、远端连接或 HTTP/SSE 前，查阅[双模运行与迁移](docs/architecture/dual-mode.md)、[宿主 API](docs/architecture/desktop-host-api.md)和[前端能力对照](docs/architecture/interfaces.md)。
- 整体架构、入口与模块职责：[架构文档](docs/architecture/README.md)
- **修改 TUI 渲染、视口滚动、鼠标/键盘输入、宽字符或 ANSI 处理**（`tui.nim`、`tui_dock.nim`、`viewport.nim`、`terminal_io.nim`、`editor.nim`、`markdown.nim`）：必读 [TUI 渲染约定](docs/conventions/tui-rendering.md)，并参考 [TUI 渲染踩坑记录](docs/lessons/tui-rendering.md)
- **修改并发、子 Agent、worktree、权限/沙箱、文件写入、上下文压缩、Plan Mode 或 Provider**：必读 [运行时与安全历史缺陷](docs/lessons/runtime-defects.md)
- **修改 Windows 控制台、IME 或输入降级**：必读 [Windows 控制台兼容性](docs/lessons/windows-console.md)
- **修改工具脱敏、Hooks、Goal Mode 或 SDK**：查阅 [工具输出与脱敏](docs/architecture/transcript-safety.md)、[Hooks](docs/architecture/hooks.md)、[Goal Mode](docs/architecture/goal-mode.md)、[SDK](docs/architecture/sdk.md)
- **打包或发布前验收**：按 [发布验收清单](docs/lessons/release-checks.md#发布验收) 核对

## 全局约定

- **编译与风格门禁**：改动提交前确保 `nim check --hints:off --styleCheck:error src/niya.nim` 与 `nimble test` 通过；涉及 SDK 或运行时公共接口时同步检查 `examples/embed_niya.nim`。
- **并发与资源回收**：保持单向锁序（如 `SubagentManager` 的 `pollLock -> ioLock | questionLock`，SDK 公开入口统一经 `stateLock`）。异步线程须在使用分派器前标记，并在所有退出路径回收资源。
- **权限、沙箱与文件写入安全**：保持审批策略、OS 进程沙箱、传输鉴权和输出脱敏职责分离。`yolo` 模式下显式 `deny` 规则、受保护路径和访问凭据文件的 Shell 命令（`paSensitiveFile`）仍须拦截；新建文件不得降级为普通覆盖移动，写入与编辑必须尊重 `expectedContent` 冲突校验。
- **终端模式与 Windows 兼容**：终端模式变更（全屏、鼠标上报、隐藏回显、Windows 代码页/输出模式）必须成对实现进入与清理，覆盖正常退出、中断与可捕获错误。Windows 下不得假设 `TERM` 已设置，全屏不可用时必须可降级到行内编辑器或原生行提示。
- **针对性回归验证**：改哪个入口就补跑对应的 Python 端到端脚本；涉及 TUI 视口、输入批处理或帧提交的改动，必须同步验证单元测试（[test_tui_markdown_rpc.nim](tests/test_tui_markdown_rpc.nim)）与 PTY 回归（[check_tui_scroll.py](tests/check_tui_scroll.py)），不能只比对最终一帧。
