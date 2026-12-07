# main 状态与能力缺口

2026-12-04（`v0.7.0` 发布准备）。覆盖 macOS、Linux、Windows 三平台源码 CI 矩阵及发行包构建。 [发布验收](docs/lessons/release-checks.md) · [构建与校验记录](docs/lessons/package-validation.md)

## 已可用

| 领域 | main 已有能力 |
| --- | --- |
| 会话与工作区 | Pi v3 JSONL 单写者、尾行修复、分支与恢复、当前对话全文搜索、工作区 `/diff`。支持 Niya `write`/`edit` 的文件回退与 checkpoint 导入导出。 |
| 终端与模型运行 | 全屏和普通终端模式、`Ctrl+R`、实时 `!` 输出、拖选和命令复制。支持轮数上限、错误分类与重试、循环检测、空回复恢复、缓存身份、用量回执。 |
| 长任务与扩展 | 持久 Goal 与零工具 verifier、Shell hooks、工具输出 taint 与已知凭据脱敏。子 Agent 支持 profiles、后台、续跑、有限嵌套、worktree 与结构化报告。 |
| 集成 | Pi 风格 JSONL/RPC、Nim 嵌入 SDK、ACP v1/v2、带权限对话框及有界事件重放的 HTTP/SSE、MCP stdio/HTTP/OAuth。 |
| 平台 | CI 定义 macOS ARM64、Linux x64、Windows x64 矩阵。打包脚本生成三种平台的 x64 和 ARM64 发行包。 |

## 本次修复（v0.7.0）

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

## 验证范围

| 环境 | 结果 |
| --- | --- |
| macOS ARM64 · Nim 2.4.2 | `nimble test` 通过 111 个用例，七组独立回归（HTTP/SSE、PTY 滚动、PTY 回退、ACP、子 Agent、进阶子 Agent、Goal/hooks）通过。ARM64 与 x64 发行版启动、ACP 与 HTTP/SSE 通过，x64 通过 Rosetta 运行。 |
| Ubuntu 24.04 ARM64 容器 · Nim 2.4.2 | 使用真实 bubblewrap 的 `nimble test` 通过 98 个用例，SDK 示例通过。Linux ARM64 和 x64 发行二进制均通过 PTY、rewind、进阶子 Agent、ACP、HTTP/SSE、Goal/hooks 回归。 |
| Windows x64 / ARM64 | 两包的 PE 位宽、机器类型、OpenSSL DLL 与证书包已检查。x64 在 Wine 11.0 下通过启动、帮助、无效沙箱参数拒绝及本地模拟模型往返。Windows ARM64 运行和两种架构的原生控制台仍待复测。 |
| GitHub Actions · `f0ea2c2` | Linux x64 与 Windows x64 的 Nim 套件失败。 [失败详情](docs/lessons/package-validation.md#推送后的源码-ci) · [CI 记录](https://github.com/zhimoe/ni-agent/actions/runs/46821380413) |
| 真实编辑器 · `e8e7f83` | 已有 Zed 1.30.2 对话、流式更新、权限批准实测。Neovim 与真实编辑器中的取消、恢复需要补测。 [ACP 验收](docs/lessons/acp-acceptance.md) |

## P0 · 正确性与发布门槛

| 待补 | 证据与验收 |
| --- | --- |
| 会话异常恢复 | 不完整工具事务已自动补齐并可在下一轮落盘修复；继续补充损坏父链与扩展条目跨协议对照用例。 [会话存储](src/niya/session.nim) |
| 回退中断与部分失败恢复 | 单文件失败已阻止游标撕裂、记录 `partial_failure` journal，并已补齐 CLI/TUI/RPC/HTTP 一键 `resume`/`rollback`/`clear` 恢复闭环；仍待在跨平台文件权限/只读卷场景补充崩溃注入验收。 [回退执行](src/niya/rewind.nim) |
| 权限边界覆盖 | 进一步覆盖网络、凭据及模型工具、TUI `!`、RPC Bash、附件、配置命令、MCP 和 hooks 的权限路径。验证强制停止子 Agent 时沙箱临时目录的回收。 [沙箱](src/niya/sandbox.nim) |
| 远端 CI 回归 | 补采 Linux x64 上 bubblewrap 的 stderr，确认工作区可写测试失败原因。复核 Windows x64 的长路径快照、子 Agent 输出与 hook stderr，随后跑完整源码矩阵。 [失败详情](docs/lessons/package-validation.md#推送后的源码-ci) |
| Windows 原生验收 | 用待发布包核对受限模式的错误、ACP 管道、HTTP 端口发现、SSE 和权限卡，并记录原生 CMD/Windows Terminal 的 IME、剪贴板与退出恢复。 [发布验收](docs/lessons/release-checks.md) |

## P1 · 编程与自动化

| 待补 | 验收重点 |
| --- | --- |
| Pi 协议精确对照 | 固定 Pi 版本和客户端验证内容块边界、abort 后的队列、重试、压缩和扩展事件。保留已公开字段。 |
| Headless 结果与预算 | 提供最终 JSON、Schema、输出文件、总时限及用量预算。验证普通回复、截断、取消和超过预算的退出与输出。 |
| Git 评审和跨文件修改 | 增加只读 review、基线选择与带文件行号的结构化 findings。补多文件补丁预览及部分失败处理。 |
| 计划与阶段交接 | 只读 Plan Mode 通过工具策略约束。计划和清单可恢复，批准后再切换到执行。评估附带未完成项的模型主动 handoff。 |
| HTTP 与编辑器生命周期 | HTTP 会话操作已串行化，SSE 队列溢出与旧游标截断已显式推送 `resync_required`；仍待在真实编辑器（Neovim 与 Zed）中复测取消、恢复、关闭及权限响应。 [SSE 实现](src/niya/serve.nim) · [ACP 验收](docs/lessons/acp-acceptance.md) |
| 诊断与发布 | 加入 `doctor`、配置来源、Shell 补全，验证可复用的打包与安装路径。统一披露 Linux 沙箱依赖和 Windows 平台能力。 |

## P2 · 按使用需求推进

- **权限、模型与扩展**。细粒度 allow/ask/deny 规则、Windows 进程沙箱、模型目录刷新与原生登录、跨请求用量归因、可复用命令及资源包锁定。
- **MCP**。延迟连接、动态工具列表、资源模板、结构化结果保真和能力协商。保留已有 OAuth 和 deferred 工具覆盖。
- **会话与并行**。跨工作区搜索、归档、独立侧问、主会话多根目录、跨进程后台任务、交互式 Shell PTY、子 Agent worktree 结果整合。
- **交互与语义工具**。键盘选区复制、工具日志折叠、主题与通用快捷键、剪贴板图片、LSP 与格式化。
- **浏览器与桌面**。先实测 Niya 的可选 Skill/MCP 接入，再评估结构化浏览器和桌面操作。 [集成调研](docs/research/agent-integrations.md)
