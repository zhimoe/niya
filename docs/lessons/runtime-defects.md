# 运行时与安全历史缺陷记录

本文沉淀 Niya v0.8 系列迭代与主线检视中排查修复的关键非渲染类缺陷，记录根因、必须维持的不变量与回归入口。TUI 渲染类踩坑见 [TUI 滚动与渲染踩坑记录](tui-rendering.md)，Windows 控制台问题见 [Windows 控制台兼容性](windows-console.md)。

## 1. 并发与生命周期

### `SubagentManager` 跨线程无锁访问与活跃轮次工作树修改
- **现象**：TUI 活跃轮次中允许主线程直接执行 `/agents ...`，而后台 `TurnRunner` 线程同时在 `SubagentManager` 上执行 `spawn`/`poll`/`manage`。
- **根因**：`pollLock` 仅包裹 `poll()` 内部，`m.jobs`（`OrderedTable`）插入/遍历、任务字段读写及 `rt.subagentManager` 懒初始化均未加锁；`/agents merge|discard` 还在主线程直接对父仓库执行 `git merge`。
- **不变量**：`SubagentManager` 所有状态访问统一走 `pollLock`，并严格遵守单向锁序 `pollLock -> ioLock | questionLock`（启动子进程、`wait_agent` 休眠期间不持锁）；`rt.subagentManager` 读写受 `statusLock` 保护；活跃轮次及 Plan Mode 下禁止 `/agents merge|discard`。
- **回归**：[subagents.nim](../../src/niya/subagents.nim) · [test_tui_markdown_rpc.nim](../../tests/test_tui_markdown_rpc.nim)

### Worktree `merge`/`discard` 句柄占用、切分支丢提交与清理锁死
- **现象**：已完成的子 Agent worker 会以 worktree 目录为 CWD 保活 300 s。直接删除 worktree 在 Windows 上因目录占用失败，POSIX 上后续 `followup` 在已删目录运行并覆写 `worktreeSummary`；若子 Agent 在 worktree 内切分支或 detached HEAD 提交，合并 `info.branch` 返回 `Already up to date` 后强删目录导致提交永久丢失；若 `merged == true && removed == false`，`worktreeFinalized = true` 会永久锁死清理入口。
- **不变量**：`mergeWorktree` 必须校验父仓库非 detached HEAD、worktree 当前 `HEAD == refs/heads/<info.branch>`、存在新提交且双边干净（显式传 `--untracked-files=normal`）；删除目录前必须经 `beforeRemove` 先关闭保活 worker；仅在 `removed == true` 时置 `worktreeFinalized = true`，允许 `merged && !removed` 经 `/agents discard` 或退出清理重试。
- **回归**：[worktree.nim](../../src/niya/worktree.nim) · [test_subagents.nim](../../tests/test_subagents.nim)

### 子进程回收、FD 泄漏、RPC EOF 丢帧与 SDK 并发 TOCTOU
- **根因**：
  - MCP/LSP `killProcessTree` 后缺 `waitForExit` 留下僵尸进程；`niya.nim` 仅 `defer` 关闭初始 `mcpMgr`，`/reload` 替换后的新 MCP 进程退出时不关闭。
  - HTTP 会话建连线程通过 Streamable HTTP MCP/OAuth 初始化 `asyncdispatch` 时未标记 `threadUsedAsyncDisp`，导致 `cleanupThreadAsyncDispatcher` 跳过清理并泄漏 kqueue/epoll/IOCP FD。
  - RPC 读 stdin 线程在 EOF 时使用非阻塞 `trySend(rikEof)`，64 槽位满时会丢弃 EOF 使主循环永久阻塞。
  - `NiyaAgent` 仅对 `prompt`/`interrupt`/`close` 加 `stateLock`，其余公开方法在并发 `close()` 或 `prompt()` 下存在 TOCTOU。
- **不变量**：强杀子进程后必须有界 `waitForExit`；任何工作线程调用 `newAsyncHttpClient`/`waitFor` 前必须调用 `markThreadUsedAsyncDispatcher()`；RPC EOF 必须阻塞 `send`；SDK 所有公开方法统一经 `stateLock`（变更操作使用 `acquireIdleBundle`）。
- **回归**：[mcp.nim](../../src/niya/mcp.nim) · [lsp.nim](../../src/niya/lsp.nim) · [rpc.nim](../../src/niya/rpc.nim) · [sdk.nim](../../src/niya/sdk.nim)

### Windows 分离进程与 RPC 管道

- 子进程继承 RPC 的标准流句柄时，即使 RPC 已退出，调用者也可能一直等不到 EOF。启动后台监管进程和浏览器时直接调用 `CreateProcessW`，禁用句柄继承，按 Windows 参数规则逐项引用。
- Git Bash 会前置 MSYS 工具目录，并重写盘符。[环境单测](../../tests/test_browser.nim)检查原生 PATH 顺序，[浏览器端到端回归](../../tests/check_browser.py)检查 Bash 实际解析到的文件。[跨进程回归](../../tests/check_cross_process_tasks.py)覆盖父进程退出、接管和停止。

## 2. 安全边界与文件写入

### 安全模式简化引发的提权与 YOLO 绕过
- **根因**：`v0.8.2` 简化安全模式为 `auto`/`yolo` 后，旧 profile 的 `mode: strict` / `mode: ask` 不再被识别而静默回退到 `pmInherit`；`effectiveReadOnly` 不再继承父级 `workspaceReadsOnly`，导致只读子 Agent 嵌套派生子任务时获得写权限；YOLO 下读取凭据（`auth.json`、`id_rsa`、`.aws/credentials` 等）的 Shell 命令走 `paShellCommand` 而被 `smYolo` 放行。
- **不变量**：`strict`/`ask` 始终映射到 `pmReadOnly`；嵌套派生必须继承父级 `workspaceReadsOnly`/`sandboxReadOnly` 且从 `effectiveTools` 剥离 `write`/`edit`；访问凭据文件的 Shell 命令走 `paSensitiveFile`，在 YOLO 模式下仍须审批。
- **回归**：[subagent_profiles.nim](../../src/niya/subagent_profiles.nim) · [trust.nim](../../src/niya/trust.nim) · [test_subagents.nim](../../tests/test_subagents.nim) · [test_config_trust.nim](../../tests/test_config_trust.nim)

### `commitFileMutation` 并发新建覆盖与 `edit` 边界缺陷
- **根因**：`commitFileMutation` 误用 `if permit.existed or fileExists(path): moveFile(...)`，使并发新建的文件被静默覆盖而非 `EEXIST`；`execWriteTool` 未传 `expectedContent`；`edit` 模糊删除（`newText = ""`）因保留尾换行多插 `"\n"`；非布尔 `"preview": "true"` 被 `getBool(false)` 静默落盘；部分回滚失败时计数错误且丢弃脏文件 `FileMutation`。
- **不变量**：`not permit.existed` 路径严禁降级 `moveFile`，必须原子新建并在已存在时失败；`write` 与 `edit` 均校验 `expectedContent`；`preview` 必须严格校验为 `JBool`；模糊替换在 `replacement.len == 0` 时不补 `"\n"`；回滚失败的文件必须返回 `FileMutation` 以便快照和 `/rewind` 追踪。
- **回归**：[trust.nim](../../src/niya/trust.nim) · [tools.nim](../../src/niya/tools.nim) · [test_config_trust.nim](../../tests/test_config_trust.nim) · [test_tools_skills_mcp.nim](../../tests/test_tools_skills_mcp.nim)

### Plan Mode 草案误捕获、跨会话残留与只读绕过
- **根因**：Plan Mode 每轮只要有非空文本（含调工具前旁白、中断/报错半截文本）就覆盖 `lastPlanText` 并自增版本；切会话或退出 Plan Mode 从未清理旧草案；`PlanReadOnlyTools` 曾允许借 `tool_search` 激活写类 MCP；`/reload` 替换 `toolRegistry` 后破坏只读限制。
- **不变量**：仅在 `srStop` 且无工具调用时捕获计划草案；退出规划时清空草案，切换会话时仅恢复目标会话自己的活动草案；`PlanReadOnlyTools` 排除 `edit`（包括预览）和 `tool_search`；`tool_search` 在只读模式下拒绝激活外部工具；`/reload` 后调用 `reapplyPlanMode()`。
- **回归**：[agent.nim](../../src/niya/agent.nim) · [tools.nim](../../src/niya/tools.nim) · [test_provider_agent.nim](../../tests/test_provider_agent.nim)

## 3. 上下文、子 Agent 协议、工具输出与计费

### `literalPrompt = true` 静默丢弃 `extraImages`
- **根因**：`agent.nim` 对 `literalPrompt` 直接构造 `newUserMessage(promptText)` 忽略 `extraImages`（队列消息同理），导致 ACP 和 HTTP 传入的图片全部丢失。
- **不变量**：`literalPrompt` 仅跳过 `@file`/skill/模板展开，始终通过 `buildLiteralUserMessage` 保留 `extraImages`。
- **回归**：[agent.nim](../../src/niya/agent.nim) · [test_provider_agent.nim](../../tests/test_provider_agent.nim)

### Compaction 无限重压缩、切分点静默失效与 `fork` 伪造错误
- **根因**：carry-forward 无上限追加最多 32 KB 原文用户消息，在 8k–16k 小窗口模型上压缩后仍超阈值引发死循环；触发阈值改用实报 token 但切分点仍用字符估算与 `keepBudget` 比较，实报高而估算低时 `splitIdx == 0` 静默放弃压缩；多文件 `edit({files})` 未被 carry/hooks 提取而 `preview=true` 和失败写入被误记；`context: fork` 调用 `buildActiveContext()` 时父 `spawn_agent` 尚无结果，被注入 `"[recovered] Tool call was interrupted"` 假错误。
- **不变量**：carry 用户消息必须按 `threshold - sys - summary - kept` 折半设预算；实报超阈值时缩放 `keepBudget` 且至少压缩最老分组；`collectCompactionCarry` 忽略失败工具调用与 `preview=true` 并展开多文件 `edit`；`fork` 裁剪尾部在途 `spawn_agent` 恢复占位。
- **回归**：[agent.nim](../../src/niya/agent.nim) · [test_provider_agent.nim](../../tests/test_provider_agent.nim)

### `ShellSpillCapture` UTF-8 拼接错乱、私钥吞输出与沙箱不可读
- **根因**：`head` 剩余 1–2 字节遇 3 字节中文时 `utf8BoundaryBefore` 返回 `0`，后续中文行被跳过并把后面的 ASCII 行拼接到 `head`；私钥块检测早于 `redactSecrets` 开关，且未闭合 `-----BEGIN ... PRIVATE KEY-----` 永不复位吞掉剩余全部输出；`pending` 逐行切片造成 $O(N^2)$ 拷贝；超过 2000 行的短行输出因 `< 16 KB` 绕过 `DefaultMaxLines`；spill 文件落在宿主临时目录，沙箱下 `read`/`grep` 无法读取。
- **不变量**：`head` 填满或遇边界截断后置 `headFull = true` 停止追加；私钥抑制遵守 `redactSecrets`、保留同行前后文并在非 PEM 行或超上限时自动恢复；`feedShellSpill` 线性扫行并强制截断非法二进制流；超过 `DefaultMaxLines` 时按行裁剪 head+tail；沙箱模式下 spill 落入 `sandboxTempDir` 并在 `checkFileRead` 放行。
- **回归**：[tools.nim](../../src/niya/tools.nim) · [test_tools_skills_mcp.nim](../../tests/test_tools_skills_mcp.nim)

### `ask_parent` 超时冲突与 `steer` 代次误删
- **根因**：`ask_parent` 超时后未通知父进程清除 `pendingQuestions`，导致 `wait_agent` 持续提前返回；默认 300 s 提问超时大于 120 s 运行上限永远不可达；轮次结束清空 `steerInbox` 未校验 `runGeneration`，会误删紧随 `followup` 到来的下一轮 `steer`。
- **不变量**：`ask_parent` 超时/取消发送 `question_closed` 帧，worker 异常退出亦清理 `pendingQuestions`；等待提问期间暂停 120 s 运行计时（受 `SubagentQuestionTimeoutSeconds` 约束）；轮次结束仅丢弃 `run <= finishedRun` 的旧 `steer`。
- **回归**：[subagent_worker.nim](../../src/niya/subagent_worker.nim) · [subagents.nim](../../src/niya/subagents.nim) · [check_subagent_advanced.py](../../tests/check_subagent_advanced.py)

### OpenAI/DeepSeek 缓存双重计费与杂项协议修复
- **OpenAI / DeepSeek `cached_tokens`**：`prompt_tokens`/`input_tokens` 已包含缓存命中部分，适配器必须扣除 `cacheReadTokens` 再赋值 `usage.inputTokens`（与 Gemini/Anthropic 对齐），避免费用和上下文 token 双重计数。 [provider.nim](../../src/niya/provider.nim) · [test_provider_agent.nim](../../tests/test_provider_agent.nim)
- **TUI 草稿图泄漏**：切换/重置会话（`restoreTranscript`）必须清空 `vp.draftImages`，`/plan`、`/review`、`/goal` 不消费草稿图；`/login` 须在 `resumeEditor()` 前上报最终 OSC 7501 状态，避免重发 `blocked/auth`。 [tui.nim](../../src/niya/tui.nim)
- **配置与协议边界**：`settings.json` 重试延迟支持标准键 `"maxDelayMs"`（兼容 `"maxAgentDelayMs"`）；ACP `session/list` 按 `sessionId` 去重；`process_io` 处理 POSIX `EINTR`+`POLLHUP` 并在超时后排空缓冲；JSON Schema 拒绝空 `type`/`enum`/`items` 并支持布尔型 `items`；Bash 补全函数统一为 `_niya_completions`。
