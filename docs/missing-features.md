# 关键缺失功能与能力缺口

本文集中记录 Niya 当前尚未实现的关键能力、跨前端一致性缺口、遗留边界项与 P2 架构债务。已实现模块见 [架构文档](architecture/README.md)，已修复的关键缺陷见 [运行时与安全历史缺陷](lessons/runtime-defects.md)。

---

## 一、多前端能力状态（TUI / RPC / ACP / HTTP / SDK）

| 能力 | TUI | RPC | ACP | HTTP (`serve`) | Nim SDK |
| --- | --- | --- | --- | --- | --- |
| 运行时 `auto`/`yolo` 权限切换（`/mode`） | 已有 | 已有（`set_security_mode`/`cycle_security_mode`） | 已有（`--yolo`、`set_config_option`、`_niya/mode`） | 已有（`--yolo`、`POST /mode`） | 已有（`setSecurityMode`） |
| Plan Mode、持久化与 Handoff | 已有 | 已有（`get_plan`/`set_plan_mode`/`approve_plan`/`handoff_plan`） | 已有（`set_config_option`、`_niya/plan`） | 已有（`GET/POST /plan`） | 已有（`setPlanMode`/`approvePlan`/`handoffPlan`） |
| 后台 Shell 任务（`background: true` / `/tasks`） | 已有（跨会话/跨进程持久化接管、滚动、脱敏与磁盘上限） | 已有（`list_tasks`/`run_task`/`task_log`/`stop_task`，`taskId` 或旧版 `id`） | 已有（`_niya/tasks`） | 已有（`GET/POST /tasks`） | 已有（嵌入式保持进程内执行：`startShellTask`/`listShellTasks`/`readShellTaskLog`/`stopShellTask`） |
| Worktree `merge` / `discard` | 已有（`/agents`） | 已有（`merge_agent_worktree`/`discard_agent_worktree`） | 已有（`_niya/agents`） | 已有（`POST /agents/{id}/merge\|discard`） | 已有（`mergeAgentWorktree`/`discardAgentWorktree`） |
| `ask_question` 交互桥接 | 已有 | 已有（完整 `multiSelect`/`description`/`allowOther`） | 未桥接时自动对模型隐藏工具 | 未桥接时自动对模型隐藏工具 | 可选 `askQuestion` 回调（未提供时自动隐藏） |
| 权限审批桥接（`security.prompt`） | 已有 | 已有（`confirm_permission` 对话框） | 已有 | 已有 | 已有（`permissionPrompt` 选项） |
| 图片提示输入 | 已有 | 已有 | 已有 | 已有（支持纯图无文本提示） | 已有（`prompt(..., images = ...)`） |
| 独立侧问 `/btw` 与跨工作区搜索 | 已有（`/btw`、`/resume --all`、`/search --all`） | 已有（`btw`、`search_sessions`） | 已有（`_niya/btw`、`_niya/search_sessions`） | 已有（`POST /btw`、`GET /v1/sessions/search`） | 已有（`askSideQuestion`、`searchSessions`） |
| `--output-schema` / `--output-file` | 仅 `-p` / `--mode json` | 静默忽略 | N/A | N/A | N/A |
| 浏览器控制（`agent-browser` 环境、登录配置与连接） | 仅保留内部环境注入（无 `/browser` 命令） | 已有（`get_browser_status`/`set_browser_config`/`connect_browser`/`open_browser_login`/`reset_browser_profile`/`open_browser_debug`） | 未暴露（ACP 下 Shell 子进程仍继承浏览器环境） | 已有（`GET /v1/browser`、`POST /v1/browser/{config,connect,open-login,reset,debug}`） | 已有（`browserStatusJson`/`setBrowserConfig`/`connectBrowser`/`openBrowserLogin`/`resetBrowserProfile`/`openBrowserDebug`） |

---

## 二、尚未开发的关键功能

### 1. 编程工作流与自动化
- **CI 结构化代码评审**：支持选择基线或 commit，输出包含文件路径、行号、严重度与修复建议的机器可读 JSON 评审结果。
- **可锁版本团队资源包**：目前支持 `--add-dir` / `additionalDirs` / `/add-dir` 多根工作区与跨工作区会话搜索，尚未实现锁定版本的团队 Skills / Profiles / MCP 资源包与归档管理。
- **TUI 交互补全**：键盘选区复制、通用键位定制、逐请求用量归因、模型目录在线刷新。
- **JS/TS 进程内扩展运行时**：计划后续通过 NimoJS（QuickJS-NG 静态嵌入）补齐 Pi 风格的 JS/TS 插件生态与 CodeMode 沙箱编排。

### 2. 扩展协议与生态集成
- **浏览器与桌面操作**：`agent-browser` 的环境注入、Chrome/Edge 发现、登录 profile 与 CDP 连接管理已实现（见[浏览器控制与 agent-browser 访问](research/agent-integrations.md#浏览器控制与-agent-browser-访问)）；尚待接入 Ego Browser TaskSpace 等自带运行时的浏览器，以及 Responses 原生 Computer Use 动作事件与截图回传协议。 [调研笔记](research/agent-integrations.md)

桌面宿主 HTTP/SSE 接入已移至[桌面宿主 API v1](architecture/desktop-host-api.md)。

---

## 三、待补齐的中低危边界项与平台验收

### 1. 已知中低危边界项
- **Windows 多行粘贴健壮性**：`terminal_io.nim` 的 `takeConsolePaste` 要求剪贴板文本在单次 `PeekConsoleInputW` 完整就绪，且未处理 `wRepeatCount > 1` 或穿插鼠标/焦点事件，大段分包粘贴可能退化为逐行回车提交。
- **多文件 `edit` 审批体验**：对 `.env`/`.git` 与 `ask` 规则的审批发生在 `beginFileMutation` 阶段（早于 `oldText` 匹配预检且无 diff 预览）。
- **活跃轮次 `Shift+Tab` 与状态可见性**：活跃轮次中 `Shift+Tab` 无锁改写 `rt.security.mode`，且窄终端下 `[YOLO]` 标识会被截断。
- **HTTP 异步循环与连接加固**：`serve.nim` 的 `GET /v1/models` 在异步循环内执行同步配置与 `!command` 调用，且 `asynchttpserver` 缺少连接数上限与读超时（Slowloris）保护。
- **Profile `output_schema` 预检失败放行**：`subagent_profiles.nim` 对非法或含不支持关键字的 profile `output_schema` 仅记启动诊断并清空 schema，运行期无校验。

### 2. 平台与客户端验收缺口
- **远端 CI 矩阵**：`0.8.4` 及后续主线修复尚未在 GitHub Actions 完整重跑 macOS / Linux / Windows 矩阵。
- **原生 Windows 手动复测**：待发布运行包在传统 CMD 与 Windows Terminal 下的中文 IME 候选窗口、系统剪贴板与退出恢复仍需实机复测。 [Windows 控制台说明](lessons/windows-console.md)
- **真实编辑器 ACP 联调**：Zed / Neovim 下的取消恢复、权限对话框与会话续接需用待发布包实测。 [发布验收清单](lessons/release-checks.md)

---

## 四、架构重构待办（P2）

1. **统一运行时装配**：让 `src/niya.nim` 复用 `src/niya/runtime_factory.nim`，消除双轨初始化（同步解决 CLI/TUI/RPC 启动时 MCP 早于 `secPolicy.rules` 加载、以及 `discoverSubagentProfiles` 重复扫描问题），并将无头模式（`runPrintMode` / `runJsonMode`）从 `tui.nim` 拆出。
2. **共享操作层下沉**：将 `/mode`、Plan 状态机、Worktree `merge`/`discard` 下沉至 `src/niya/session_ops.nim`，让 TUI / RPC / ACP / HTTP / SDK 共享同一套契约；在未提供 `askQuestion` 桥接的前端中自动隐藏 `ask_question` 工具。
3. **拆分超大模块与收敛并发边界**：按职责拆分 `tui.nim`（3,775 行）、`provider.nim`（2,940 行，按协议适配器拆分）与 `terminal_io.nim`（2,105 行）；逐步消除 22 处 `{.cast(gcsafe).}:` 并在 HTTP/RPC/TUI 边界明确单写者所有权。
