# 前端能力对照

按调用入口查找同一操作。HTTP 会话路径相对于 `/v1/sessions/{id}`，全局路径带 `/v1` 前缀。另见[宿主 API](desktop-host-api.md)、[远端终端](dual-mode.md)、[SDK](sdk.md) 和[未完成事项](../missing-features.md)。

| 能力 | 本地 CLI / TUI | RPC | ACP | HTTP (`serve`) | Nim SDK |
| --- | --- | --- | --- | --- | --- |
| 运行时 `auto`/`yolo` 权限切换（`/mode`） | 已有 | 已有（`set_security_mode`/`cycle_security_mode`） | 已有（`--yolo`、`set_config_option`、`_niya/mode`） | 已有（`--yolo`、`POST /mode`） | 已有（`setSecurityMode`） |
| Plan Mode、持久化与 Handoff | 已有 | 已有（`get_plan`/`set_plan_mode`/`approve_plan`/`handoff_plan`） | 已有（`set_config_option`、`_niya/plan`） | 已有（`GET/POST /plan`） | 已有（`setPlanMode`/`approvePlan`/`handoffPlan`） |
| 后台 Shell 任务（`background: true` / `/tasks`） | 已有（跨会话/跨进程持久化接管、滚动、脱敏与磁盘上限） | 已有（`list_tasks`/`run_task`/`task_log`/`stop_task`，`taskId` 或旧版 `id`） | 已有（`_niya/tasks`） | 已有（`GET/POST /tasks`） | 已有（嵌入式保持进程内执行：`startShellTask`/`listShellTasks`/`readShellTaskLog`/`stopShellTask`） |
| Worktree `merge` / `discard` | 已有（`/agents`） | 已有（`merge_agent_worktree`/`discard_agent_worktree`） | 已有（`_niya/agents`） | 已有（`POST /agents/{id}/merge\|discard`） | 已有（`mergeAgentWorktree`/`discardAgentWorktree`） |
| `ask_question` 交互桥接 | 已有 | 已有（完整 `multiSelect`/`description`/`allowOther`） | 按客户端能力启用问答桥接 | 通过会话对话框提交答案 | 可选 `askQuestion` 回调（未提供时自动隐藏） |
| 权限审批桥接（`security.prompt`） | 已有 | 已有（`confirm_permission` 对话框） | 已有 | 已有 | 已有（`permissionPrompt` 选项） |
| 图片提示输入 | 已有 | 已有 | 已有 | 已有（支持纯图无文本提示） | 已有（`prompt(..., images = ...)`） |
| 独立侧问 `/btw` 与跨工作区搜索 | 已有（`/btw`、`/resume --all`、`/search --all`） | 已有（`btw`、`search_sessions`） | 已有（`_niya/btw`、`_niya/search_sessions`） | 已有（`POST /btw`、`GET /v1/sessions/search`） | 已有（`askSideQuestion`、`searchSessions`） |
| `--output-schema` / `--output-file` | 仅 `-p` / `--mode json` | 静默忽略 | N/A | N/A | N/A |
| 浏览器控制（`agent-browser` 环境、登录配置与连接） | 配置文件、doctor 与环境注入（无 `/browser` 命令） | 已有（`get_browser_status`/`set_browser_config`/`connect_browser`/`open_browser_login`/`reset_browser_profile`/`open_browser_debug`） | 未暴露（ACP 下 Shell 子进程仍继承浏览器环境） | 已有（`GET /v1/browser`、`POST /v1/browser/{config,connect,open-login,reset,debug}`） | 已有（`browserStatusJson`/`setBrowserConfig`/`connectBrowser`/`openBrowserLogin`/`resetBrowserProfile`/`openBrowserDebug`） |
