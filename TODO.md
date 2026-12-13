# 当前状态与能力缺口

当前工作树为 Niya 0.8.4，基于 0.8.2（`177ad3c`）之后的功能分支。`main` 仍为 0.8.2 与 compaction/fork cache；本分支另有后台 Shell、pi-web-access MCP、子 Agent 批量/steer/提问和本轮修复。使用方法见 [README](README.md)，缺陷复现和四款 CLI 的对照见[工程评估](docs/research/niya-0.8-review.md)。

## 已可用

| 领域 | 当前工作树已有能力 |
| --- | --- |
| 会话与工作区 | Pi v3 JSONL 单写者、尾行修复、分支与恢复、当前对话全文搜索、工作区 `/diff`。支持 Niya `write`/`edit` 的文件回退与 checkpoint 导入导出。 |
| 终端与模型运行 | 全屏和普通终端模式、`Ctrl+R`、实时 `!` 输出、拖选和命令复制。支持轮数上限、错误分类与重试、循环检测、空回复恢复、缓存身份、用量回执。后台 Shell 任务支持 `/tasks`、8 并发和 32 条记录。 |
| 长任务与扩展 | 持久 Goal 与零工具 verifier、Shell hooks、工具输出 taint 与已知凭据脱敏。子 Agent 支持 profiles、后台、续跑、批量启动、steer、ask_parent/answer_agent、有限嵌套、worktree 与结构化报告，并可用 `/agents merge|discard` 完成 worktree 审查闭环；压缩支持 carry-forward 与 condensed transcript，fork 复用父请求前缀。 |
| 集成 | Pi 风格 JSONL/RPC、Nim 嵌入 SDK、ACP v1/v2、带权限对话框及有界事件重放的 HTTP/SSE、MCP stdio/HTTP/OAuth；pi-web-access 可直接通过 `npx` 接入。 |
| 平台 | CI 定义 macOS ARM64、Linux x64、Windows x64 矩阵。默认打包 x64，ARM64 通过单独脚本构建。 |
| 编程与自动化 | 只读 Plan Mode、计划/评审分离、TUI 评审、单文件多块与跨文件原子修改（整组预检、失败回滚）、编辑后 LSP 诊断、工具输出折叠与图片粘贴。Headless 支持预算、时限、Schema 子集、`const`、未知/不支持关键字与格式预检，以及结果文件。 |
| 权限与诊断 | 默认 `auto`，可通过 `/mode` 切换 `yolo`。进程沙箱单独选择。`/status` 显示运行状态，`niya doctor`、Shell 补全可用。 |

## 验证范围

| 环境 | 对应版本与证据 |
| --- | --- |
| 本机 macOS ARM64 | 当前工作树（`c594ff1` 之后）、Nim 2.4.2，`nimble test` 159 项通过。`check_subagents`、`check_subagent_advanced`、ACP、HTTP、Goal/hooks、TUI 滚动与 rewind 均通过。 [工程评估](docs/research/niya-0.8-review.md) |
| GitHub Actions | 0.8.2（`177ad3c`）与 `b5b1fa9` 的 CI 成功：[run 48495341989](https://github.com/zhimoe/niya/actions/runs/48495341989) · [run 48672471729](https://github.com/zhimoe/niya/actions/runs/48672471729)。0.8.4 功能分支尚未运行同一矩阵；合并或推送 `main` 前重跑。 |
| 历史包与编辑器 | 0.6.0 构建、校验值、Wine 和 Linux 容器验证见[构建记录](docs/lessons/package-validation.md)。Zed 1.30.2 的对话、流式和审批实测对应 `e8e7f83`。当前发行包的原生 Windows IME、剪贴板以及真实编辑器的取消、恢复仍需复测。 [ACP 验收](docs/lessons/acp-acceptance.md) |

## 发布与正确性

- 0.8.2 的 CI 已恢复绿色；发布 0.8.4 前重跑 `nimble test` 和 `tests/check_subagent_advanced.py`，再记录 ACP、HTTP、PTY 和 Windows 控制台步骤。 [发布验收](docs/lessons/release-checks.md)
- 分别覆盖模型工具、用户 `!`、RPC、附件、MCP、hooks 的权限和取消路径。补充损坏父链与外部 Pi 条目的跨协议对照，以及只读卷、权限错误下 rewind journal 的中断恢复。
- 在原生 Windows、Zed 和 Neovim 用待发布版本验证终端恢复、关闭、权限响应与会话续接。 [Windows](docs/lessons/windows-console.md) · [编辑器](docs/lessons/acp-acceptance.md)

## 已修复（2026-12-13）

- `/plan approve` 只批准带版本号的计划草案；`/review` 不再覆盖草案，批准时显式发送 `<approved-plan>` 内容。
- JSON Schema 支持 `const`；`--output-schema` 在调用模型前拒绝无法执行的校验关键字及位置。未知关键字、格式错误的约束（如非数组 `required`）和 draft-07 的 `dependencies`/`additionalItems` 也不再被静默忽略。
- Shell 在管道 EOF 后继续处理超时与取消；前台模型 Shell 输出改为流式写入私有临时文件，并保留有界头尾预览。
- `edit` 新增 `files` 整组模式和 `preview` 干跑：所有文件先完成匹配预检和权限确认，再逐个原子写入；任一写入失败时回滚本次已写文件，并拒绝同一文件重复出现。`preview=true` 只返回整组 diff，不写文件，在只读 Plan Mode 下也可用。
- `/agents merge <id>` 和 `/agents discard <id>` 为 worktree 子 Agent 补上审查后的合并/丢弃闭环；合并要求父仓库和 worktree 都已提交，冲突时中止合并。
- `tests/check_subagent_advanced.py` 适配 fork prompt cache 的 `<subagent_task>` 包装。

## 编程与自动化待办

1. 提供可在 CI 选择基线或 commit 的结构化评审（路径、行号、严重度、机器可读输出）。
2. 按真实任务评估多目录工作区、可锁版本的团队资源包。计划草案的持久化、批准版本与阶段交接仍待实现。
3. 固定 Pi 版本测试 RPC 内容块、取消后的队列、压缩与扩展事件；补充预算、截断、取消和失败输出文件的组合测试。
4. 按需求推进 MCP 延迟连接、动态工具列表、资源模板与结构化结果；评估 Windows 进程沙箱、模型目录刷新与原生登录、跨工作区会话搜索与归档、交互式 Shell PTY、键盘选区复制、格式化，以及浏览器 Skill/MCP。其他候选项包括独立侧问、跨进程后台任务、逐请求用量归因、配置来源展示和通用键位定制。 [集成调研](docs/research/agent-integrations.md)

## v0.7.0 开发记录（历史）

- 内存模型迁移至 Nim 2.4+ `--mm:yrc`，消除全部应用层 `CycleCreated` 警告，并释放工作线程级 OpenSSL `SSL_CTX` 与 `asyncdispatch` 选择器；修复 Windows `sdk.nim` 重复 `close()` 导致的 `CRITICAL_SECTION` 崩溃。
- 收紧 OS 沙箱与安全边界：macOS Seatbelt 与 Linux `bwrap`（严格 `--unshare-user`）默认遮罩 `$HOME` 并按白名单挂载工具链目录；`smStrict` 下补齐敏感文件读拦截；危险命令检测做引号/空白/拆参归一化；子 Agent worktree 迁出 `agentDir` 解决与 `--sandbox` 互斥；`auth.json`/`trust.json` 改为先 `0600` 临时文件再原子替换；新增 JWT、`Basic` 认证头与 AWS Secret Key 脱敏。
- 新增只读 Plan Mode（`/plan [task|approve|off]`）与结构化代码评审（`/review [base-ref]`）；新增用户级细粒度 `allow`/`ask`/`deny` 权限规则；新增 `niya doctor [--json] [--check-mcp]` 环境自检与 `niya completions <bash|zsh|fish>` Shell 补全；新增 Headless `--max-cost`（退出码 4）、`--timeout`（退出码 5）、`--output-schema`（退出码 6）与 `--output-file`。
- 新增 TUI 长工具输出折叠/展开（`Ctrl+O` / `/expand`）、跨平台剪贴板 PNG 图片粘贴（`Ctrl+V` / `/paste`）、按需启用的零依赖 stdio JSON-RPC 2.0 LSP 编辑后诊断（`src/niya/lsp.nim`），以及统一字素簇宽度（ZWJ/肤色/`FE0F`）和全屏流式超长非代码块完整保留。
- 补齐 Provider 多行 `data:` SSE 与非 SSE 纯 JSON 降级、`samplingParams` 全适配器支持、工具结果图片保留、Gemini 连续轮次合并、大小写代理与 `NO_PROXY`、`flock` 跨进程 OAuth 刷新锁；新增子 Agent 空闲进程回收上限/TTL 与 compaction/Goal/子 Agent 用量持久化。
- HTTP Server 改为异步工作线程建连（含 MCP 初始化），新增单会话 SSE 订阅数上限、写超时与慢客户端确定性资源回收，以及远程明文 HTTP 启动警告。
- 新增挂起 rewind journal 的一键恢复与回滚闭环（`niya rewind recover [status|resume|rollback|clear]`、TUI `/rewind`、RPC `recover_rewind_journal` 与 HTTP `POST /rewind/journal`）。
- `serve.nim` 会话关闭改为非阻塞异步等待 worker 及活跃 SSE/RPC 调用退出后再释放 `commands` 通道与锁，避免阻塞事件循环或泄漏 OS 句柄。
- 新增不完整工具事务自动恢复（重载时自动补齐缺失的 `toolResult` 并报诊断，下一轮提交前自动落盘修复）；新增 `turn_runner.nim` 将 TUI/RPC/ACP 执行循环与阻塞 I/O 解耦并移除 `ProviderRegistry.onIdleTick`；同轮连续内置只读工具（`read`/`ls`/`find`/`grep`）支持并发执行并按原顺序提交。
- 抽取跨前端共享的 `session_ops.nim` 操作层并接入 TUI、RPC、HTTP、ACP 与 SDK；`AbortFlag` 原子化，`serve.nim` 所有会话读写均串行路由到单写者工作线程，修复 `/v1/models` 多会话重复返回，并在 SSE 队列溢出或旧游标超出历史窗口时推送 `resync_required`。
- 回退遇到单文件恢复/删除失败（含目标变为目录）时不再移动会话游标，按逐文件结果写入 `partial_failure` journal，并通过 CLI/TUI/RPC/HTTP 提供 journal 查询与清理；TUI 双击 Ctrl+C 与子 Agent worker 遇父进程 EOF 改为优雅退出以执行 `defer` 清理。
- 全屏 `Transcript` 增加 20,000 行有界裁剪，`SessionManager.buildActiveContext` 按 revision 缓存，`summarizeSessionFile` 改为逐行流式扫描与 `(mtime, size)` 缓存。
- Pi 会话恢复与分叉保留未知条目的父链和原始内容。回归用 `branch_summary` 测试前后消息可继续恢复。
- CLI、ACP 与 HTTP 共用安全模式和沙箱参数校验。`serve` 拒绝无效端口、并发限制、缺值和未知选项。ACP 的诊断仍写 stderr。
- 进阶子 Agent 回归改为按 JSON 事件类型读取。Linux 沙箱回归分别验证工作区内的 Shell 退出码与宿主文件在越界写入后保持原样。CI 显式安装 bubblewrap。
- Windows 包说明已从旧文档路径解耦。macOS 包静态链接 OpenSSL 3，Linux 包将 glibc 2.28 作为构建目标。

当时的本地 macOS ARM64 记录为 111 项 Nim 用例及七组独立回归通过，另有两种 macOS 包的启动、ACP 和 HTTP/SSE 验证（x64 使用 Rosetta）。
