# 桌面宿主 API v1

`niya serve` 提供本地 HTTP 控制与 SSE 通知。桌面宿主管理工作区、子进程、文件预览、Git、PTY、审计与窗口。Niya 管理会话、模型、工具、审批、提问和回滚。宿主无需解析终端输出或直接操作 JSONL。

## 启动与协商

```sh
niya serve --workspace /path/to/repo --port 0 --print-ready \
  --token-file /path/to/token --permission-timeout 600 --exit-on-stdin-close
```

监听成功后 stdout 输出一行并立即刷新，诊断走 stderr。启动失败时没有 ready 行，进程非零退出。示例中的版本、PID 和端口随运行环境变化。

```json
{"type":"ready","protocolVersion":1,"niyaVersion":"0.8.6","url":"http://127.0.0.1:54321","workspace":"/path/to/repo","pid":12345}
```

- 宿主提供 `--token-file`、`--token` 或 `NIYA_HTTP_TOKEN` 时 ready 不含密钥。自动生成时仅在 ready 中附带 `token`。请勿记录 ready 原文。
- 默认监听回环。非回环地址须同时指定 `--host` 和 `--allow-remote`，需要 TLS 反向代理。审批或提问应答只接受回环来源。保留 Host、Origin 检查。
- 可重复传 `--add-dir <dir>`，作为允许的会话 cwd 和运行时附加目录。使用 `--parent-pid <pid>` 检测宿主退出，或用 `--exit-on-stdin-close` 监测专用管道 EOF。主动停止用 `POST /v1/admin/shutdown`，POSIX 也可发送 SIGTERM。
- `GET /v1/health` 免认证，返回 status、version、protocolVersion 和 capabilities 路径。其他路由都需要 `Authorization: Bearer <token>`。JSON 请求使用 UTF-8。
- `GET /v1/capabilities` 返回 protocolVersion、niyaVersion、workspace、additionalDirs、subagentsEnabled、features、limits。按功能名启用 UI，子代理还需 `--subagents`，浏览器控制对应 `browser`。默认 8 个活跃会话，可用 `--max-sessions` 调整。请求体上限 8 MiB，每会话最多 32 个 SSE 订阅，历史窗口 512 条，单订阅队列 256 条。
- 错误体形如 `{"error":"Session is busy","code":"busy"}`。常见错误包括 400 invalid_request、401 unauthorized、403 outside_workspace / forbidden、404 not_found、405 unsupported、409 busy / not_running / session_locked、422 not_a_git_worktree、429 或 503 queue_full、500 internal。

## 增量终端客户端

`niya connect` 需要 capabilities.features 中的 `updates`。现有 SSE 客户端可保持原有实现。

1. 从 `GET /v1/sessions/{id}/snapshot` 取得 messages、draft、dialogs 和 eventId。会话描述符还包含本次打开的 instanceId。后续会话请求可用 `X-Niya-Instance` 绑定本次打开，同 ID 重新打开后旧实例请求返回 412。关闭时发送 `X-Niya-Idle-Only: 1` 可在忙碌时返回 409。
2. `GET /v1/sessions/{id}/updates?after=N` 与 SSE 共享有序事件历史。返回 events、cursor、latest、busy 和 resync。after 为非负整数，缺失或无效返回 400。每页最多 128 条，累计约 1 MiB，首条超限仍单独返回。cursor 小于 latest 时继续读取。resync 为 true 时丢弃过期游标并重新取快照。
3. POST prompt 成功后返回 turnId 和入队前的 eventId。按此游标读取可避免遗漏快速响应。快照带 turnId 和 lastRun 结束摘要，客户端应核对轮次再恢复最终结果。实例 ID 和轮次 ID 只标识生命周期，不能替代 Bearer 鉴权。
4. POST goal 接受 goal、verifierModel、verifyCommand、maxCycles 和 maxCostUsd。验证命令在服务端按 Shell 工具权限执行。轮数为 1–30 的整数，预算为非负有限数，0 关闭费用上限。

## 会话与资源

| 方法和路径 | 行为 |
| --- | --- |
| POST /v1/sessions | 创建时传 `{"cwd":"/path/to/repo","name":"修复测试"}`，两个字段均可省略。恢复时传 sessionId 和对应 cwd，或传 sessionPath。成功返回 201 和描述符。 |
| GET /v1/sessions | 活跃会话描述符列表。 |
| GET /v1/sessions/history?cwd=… | 按工作区列出历史。search 继续支持 q、all 与 limit，默认 50，最大 200。 |
| GET /v1/events | 全局 SSE。初次及活跃会话描述符变化时发送 `{"type":"sessions","sessions":[...]}`，约每 250 ms 合并变化，15 秒保活。客户端替换列表。逐条事件用会话流。 |
| GET /v1/providers | provider 的 id、name、baseUrl（仅 origin）、configured。不返回鉴权材料。模型列表沿用 /v1/models。 |
| GET /v1/browser | 浏览器配置与就绪状态：mode、headed、cdp、profileDir、defaultProfileDir、chrome、agentBrowser、loginWindowOpen、remoteDebugReady，以及就绪时的 remoteDebugPort/remoteDebugBrowser。 |
| POST /v1/browser/config | 更新用户级 `settings.json` 的 `browser` 对象。可传 mode、headed、cdp、profileDir、executablePath；相对路径基于 workspace 解析。返回更新后的状态；无效值返回 400。 |
| POST /v1/browser/connect | 对运行中的 Chrome 执行 agent-browser 授权握手（最长约 30 秒）。成功后 mode 切为 auto-connect；未开启远程调试或缺少 CLI 时返回 409 conflict。响应附带 output 与 settingsSaved。 |
| POST /v1/browser/open-login | 传可选 `{"url":"https://..."}`，以专用 profile 和远程调试端口 19222 启动 Chrome/Edge 登录窗口；非 http(s) URL 返回 409。 |
| POST /v1/browser/reset | 登录窗口未打开时关闭 agent-browser daemon 并清空专用 profile。返回更新后的状态。 |
| POST /v1/browser/debug | 将 `chrome://inspect/#remote-debugging` 写入系统剪贴板并前置 Chrome；返回 copied、clipboard、chrome、url。 |

会话文件必须位于配置的 sessionsRoot 内，并归属于文件头 cwd 对应的存储目录。cwd 另行校验工作区边界。重复打开沿用 JSONL 单写锁。宿主维护归档、配置文件和凭据，可用 `--agent-dir` 隔离配置，auth.json 使用 0600 权限。

下表路径均相对于 `/v1/sessions/{id}`。

| 方法和后缀 | 行为 |
| --- | --- |
| GET（无后缀） | 返回描述符。保留字符串 model，增加 name、createdAt、updatedAt、busy、isStreaming、isCompacting、pendingMessageCount、messageCount、plan 等。 |
| POST /rename | 空闲时传 `{"name":"新名称"}`，返回更新后描述符。 |
| POST /close 或 /delete | 关闭并从活跃列表移除。仅 /delete 显式传 `{"deleteFile":true}` 时删除空闲会话 JSONL。文件快照等旁路文件保留。 |
| GET /entries?sinceEntryId=… | 省略游标取完整条目。传入游标时从下一条开始，未知 ID 返回 404。message_end 等事件有可用 ID 时附带 entryId。 |
| GET /export | 返回 `{"markdown":"..."}`，由宿主选择保存位置。 |
| GET 或 POST /resources | 空闲时获取 skills、templates、tools、mcp、activeTools、disabled。POST 例如 `{"kind":"tools","name":"read","enabled":false}`。只允许切换会话启动时可用的资源和已连接的 MCP，变更限当前会话。Plan Mode 下禁止修改。 |
| GET /agents | 获取子代理列表。POST /agents/{agentId}/steer 传 text，/cancel 取消，/merge、/discard 沿用现有 worktree 限制。 |

## 运行中控制与快照

- `POST /prompt` 传 text 和可选 images 数组，图片项含 data 与 mimeType。文本附件由宿主读取后附入 text。输入按字面量处理。忙时返回 409，`POST /cancel` 中断。
- `POST /steer` 和 `POST /followup` 使用相同输入，分别插话或排队。运行中返回 202 queued，`POST /queue/clear` 返回 202 cleared，空闲时返回 409 not_running。观察 queue_update 的 steering 与 followUp 数组。
- `GET /state` 返回模型对象、思考级别、安全模式、计划草案及 pendingApproval、队列模式与内容、上下文估算等。运行中 /messages、/stats、/tree 使用 worker 最近完成的缓存。
- `GET /snapshot` 或首次 `GET /events` 获得 snapshot，含 eventId、session、state、messages、leafId、dialogs 和 draft（text、thinking）。消息以已提交边界为准。draft 为尚未完成的助手文字，收到 message_end 时以完整消息替换。不要同时累计 message_update 与兼容的 text_delta。
- 重新连接时传 `Last-Event-ID` 重放后续事件。历史不足或订阅队列溢出时同一连接先发送 resync_required 再发送 snapshot。快照整体替换本地状态，只应用后续 id 大于 eventId 的事件。如在重同步过程中断线，去掉 Last-Event-ID 重新订阅。
- `GET /diff?scope=workspace` 使用 Git，返回 sections（title、patch），读取失败返回 422。运行中返回上次查询缓存，partial 为 true，cached 为 false 表示尚无缓存。非 Git 环境可用 `scope=session`，changes 按当前分支汇总工具消息、entryId、diff、fullOutputPath 及可用的工作区文件快照 mutations。运行中仅含已完成部分。tool_execution_end 同步携带 diff、fullOutputPath。

## 审批和结构化提问

`GET /dialogs` 返回未决表单，内容与 SSE dialog 事件一致。向 `POST /dialogs/{dialogId}` 应答。权限 decision 可用 allow、deny，只有提供 sessionPermissionLabel 时可用 allow_session。问题按 id 一次提交全部答案，单选、多选、自定义文本受题目约束。

```json
{"type":"dialog","dialogId":"dlg-4","kind":"question","questions":[{"id":"db","header":"Database","question":"选择数据库","options":[{"label":"SQLite","description":"本地测试"}],"multiSelect":false,"allowOther":true}]}
```

```json
{"answers":[{"id":"db","selected":["SQLite"],"customText":"","cancelled":false}]}
```

应答、取消和超时均发布 dialog_resolved。默认等待 600 秒，`--permission-timeout 0` 关闭超时。取消、关闭或超时使权限请求按拒绝处理，问题返回 cancelled。超时事件的 decision 和 reason 均为 timeout。

ACP v1/v2 可通过 initialize 参数 `{"_meta":{"niya":{"questions":true}}}` 启用扩展请求 `_niya/ask_question`。请求参数含 sessionId 和 questions，响应 result 使用相同的 answers 结构。未协商时隐藏提问工具。tool_call_update 的 _meta 附带 diff 和 fullOutputPath。

## 回归

[HTTP 与 SSE](../../tests/check_http.py) 和 [ACP](../../tests/check_acp.py) 复用现有 CI 平台矩阵。Windows 静态检查不能替代原生运行。

<details>
<summary>历史设计记录（0.8.6 基线，以下缺口与待办仅反映提案时点）</summary>

## 原始提案

> 当前行为以上方 v1 契约为准。
> 基线：Niya 0.8.6（提交 `2b22c96`，2026-12-13）。
> 来源：根据外部提案 `crm-bench/docs/plans/2026-12-13-niya-desktop-host-api.md` 整理，并按本仓库代码逐项核实。第 2、3 节区分“已核实现状”与“缺口”；第 4 节起为实现建议，不代表现有能力。相关文档：[架构文档](README.md)、[缺失功能](../missing-features.md)、[HTTP 回归](../../tests/check_http.py)。

## 0. 结论

Niya 的运行时能力（会话、流式输出、工具审批、结构化提问、插话、回滚、Diff、子代理、MCP）已经完整，但 `niya serve` 目前仍是一个面向自动化的 HTTP API，不是面向桌面宿主的稳定契约。GUI 接入的主要成本在 `serve.nim` 的 HTTP 暴露层，而不是新增引擎能力。

建议 Niya 仓库不实现 GUI，只把 `niya serve` 以加法方式升级为版本化的 Desktop Host API v1：桌面宿主按工作区启动一个 `niya serve` 子进程，通过 HTTP 控制、SSE 收事件，再转换成原生 UI。Niya 保持单二进制、终端优先和现有接口不变。

## 1. 宿主模型与职责边界

```text
桌面 UI（聊天 / 审批卡 / Diff / 设置）
        │ 原生 UI + 事件翻译
桌面宿主（工作区 / Git / 终端 / 审计 / 通知 / 进程管理）
        │ HTTP + SSE（127.0.0.1 + Bearer token）
niya serve --workspace <dir>（每个工作区一个子进程）
        │
Niya runtime（Nim，单二进制）
```

| 归属 | 负责 |
| --- | --- |
| **Niya** | 会话生命周期、模型调用、工具执行、权限/提问、回滚、事件流、持久化 |
| **桌面宿主** | 窗口、工作区列表、文件浏览/预览、Git、PTY 终端、审计、通知、多工作区进程管理 |
| **桌面 UI** | 聊天界面、工具卡、审批卡、问题表单、Diff 面板、设置页 |

宿主不嵌入 TUI、不依赖 PTY 渲染、不链接 Nim SDK、不直接读写 Niya 的会话文件。

### 1.1 为什么选 HTTP+SSE

| 方案 | 不采用的原因 |
| --- | --- |
| TUI | VT 序列 / alt-screen / 鼠标模式；嵌入等于终端模拟器，无法原生渲染审批卡和 Diff |
| JSONL RPC | 单会话 stdio；无鉴权、无重连、无多客户端 |
| ACP | 编辑器协议，单会话 stdio；提问未桥接，Diff/usage 的 UI 面不完整 |
| Nim SDK | 仅 Nim 进程内可用，Go 等宿主不可行 |
| HTTP+SSE（`niya serve`） | **采用**。补齐第 5 节能力后是唯一合适的桌面宿主通道 |

## 2. 已核实现状（0.8.6）

以下能力已经存在，实现宿主契约时优先复用。位置以函数名为主，避免行号漂移。

| 能力 | 现状 | 位置 |
| --- | --- | --- |
| 会话创建 / prompt / cancel / close | 已有；`POST /v1/sessions` 只读取 `cwd` | `serve.nim` `handleRequest`、`buildHttpSession` |
| SSE 事件流 | 已有；每会话单调递增 `id`、`Last-Event-ID` 重放、`history_truncated` / `queue_overflow` 的 `resync_required` | `serve.nim` `publish` / `subscribe` / `handleEvents` |
| 权限审批对话框 | 已有；`GET/POST /v1/sessions/{id}/dialogs` | `serve.nim` `httpPermission` / `newDialog` / `resolveDialog` |
| 消息 / 会话树 / 统计 | 已有，但仅空闲可读（`requireIdle`） | `session_ops.nim` `opGetMessages` / `opGetTree` / `opGetSessionStats` |
| 模型 / 思考级别 / 权限模式 / Plan Mode | 已有，均仅空闲可写/读 | `serve.nim` `/model` `/thinking` `/mode` `/plan` |
| 后台 Shell 任务 | 已有；列表/日志可在运行中读取，启动/停止需空闲 | `serve.nim` `/tasks`、`session_ops.nim` |
| 子 Agent worktree | 已有 merge/discard，需空闲 | `serve.nim` `/agents/{id}/merge|discard` |
| 会话搜索（含跨工作区） | 已有；空查询即按最近修改列出 | `serve.nim` `/v1/sessions/search`、`session.nim` `searchSessions` |
| 恢复已有会话（内部） | 已有；`loadSessionFile` + `findSessionByIdOrPath`；fork 路由已使用 | `session.nim`、`serve.nim` `/fork` |
| 重命名会话（内部） | 已有；`appendSessionName` 写入 `sekSessionInfo` | `session.nim` |
| 会话写锁 | 已有；打开会话时 `lockFile(<session>.lock)`，跨进程互斥 | `session.nim` `newSessionManager` / `loadSessionFile` |
| 回滚 / 检查点 | 已有；树、回滚预览、执行、journal | `serve.nim` `/tree` `/rewind` `/rewind/plan` `/rewind/journal` |
| 运行中插话 / 排队（运行时层） | 已有；RPC 已暴露 | `agent.nim` `enqueueSteering` / `enqueueFollowUp` / `clearQueuedPrompts` / `emitQueueUpdate`；`rpc.nim` `handlePromptControl` |
| 结构化提问（运行时层） | 已有回调；RPC 已桥接为 `extension_ui_request`；HTTP/ACP 未桥接时自动隐藏工具 | `types.nim` `AskQuestionItem` / `AskQuestionAnswer`；`runtime_factory.nim` 构建时剔除 `ask_question` |
| 工具结果中的 Diff | 已有；`ToolOutput.diff` / `fullOutputPath` / `mutations`，`turn_end` 消息经 `toJson` 带出 | `types.nim`、`event_json.nim` |
| 工作区 Diff | 已有；依赖 Git，返回 section（标题 + patch），非 Git 目录报错 | `workspace_diff.nim` `readWorkspaceDiff` |
| 多根工作区（运行时层） | 已有；CLI/TUI `--add-dir` / 用户级 `additionalDirs`，`serve` 支持重复 `--add-dir` | `trust.nim` `addWorkspaceDir` |
| Pi 兼容事件编码 | 已有；事件类型含 `queue_update` | `event_json.nim` `makeJsonEventPrinter` |

当前 HTTP 限制（已核实）：SSE 历史 512 事件、每会话订阅队列 256、每会话最多 32 个订阅者、请求体上限 8 MiB、默认最多 8 个活跃会话、审批等待硬编码 60 秒。`/v1/health` 无需鉴权，其余 `/v1/*` 需要 Bearer token；默认只监听 `127.0.0.1`。

## 3. 缺口清单（已按代码核实）

| # | 缺口 | 核实结果 | GUI 影响 | 优先级 |
| --- | --- | --- | --- | --- |
| G1 | 结构化提问未桥接 HTTP | 属实。`buildHttpSession` 的 `RuntimeBuildOptions` 未传 `askQuestion`，工具会被 `runtime_factory.nim` 剔除 | 模型无法向 GUI 提问；需要澄清时只能猜 | P0 |
| G2 | 审批 60 秒硬超时 | 属实。`httpPermission` 中 `deadline = epochTime() + 60`，超时按拒绝；解析时不发布任何事件 | 用户离开超过 1 分钟即被自动拒绝；多客户端状态不一致 | P0 |
| G3 | 运行中不能插话/排队 | 属实。`/prompt` 在 busy 时返回 409；HTTP 无 `steer` / `followup` / `queue/clear`，RPC 已有 | 用户无法在任务执行中补充方向，只能中断重来 | P0 |
| G4 | 没有变更/Diff API | 属实。HTTP 无 `/diff`；`tool_execution_end` 只带 `result.content`，丢弃了 `ToolOutput.diff` / `fullOutputPath`；这些字段要等 `turn_end` 的消息才有 | GUI 只能等回合结束或自己跑 Git | P0 |
| G5 | 运行中无法取快照 | 属实。`/messages`、`/tree`、`/stats` 均 `requireIdle`；无 `Last-Event-ID` 的新订阅者不会收到历史回放；溢出只发 `resync_required` | 运行中断线重连后无法重建对话，直到回合结束 | P0 |
| G6 | 不能恢复历史会话 | 属实。`POST /v1/sessions` 只接受 `cwd`；`buildHttpSession` 已支持 `existingSessionPath` 但仅 fork 路由使用 | 用户无法打开旧会话继续 | P0 |
| G7 | 没有就绪握手 | 属实。端口和 token 信息只写到 stderr；自动生成 token 时才打印 token。`--port 0` 本身可用，实际端口从日志文本解析 | 宿主启动脆弱，端口 0 / 自定义 token 场景易出错 | P0 |
| G8 | 没有 capability / 版本协商 | 属实。`/v1/health` 只返回 `status` + `version` | 宿主无法按功能降级 UI | P0 |
| G9 | 会话状态元数据不足 | 属实。描述符缺 `name`、`createdAt`、`updatedAt`、`isStreaming`、`isCompacting`、`pendingMessageCount`；无重命名路由。搜索命中已含 `timestamp` / `messageCount` | 列表排序、运行态、排队展示不完整 | P0/P1 |
| G10 | serve 不支持多根工作区 | 属实。顶层 CLI/TUI 支持 `--add-dir`，`serve` 的 workspace 边界只认单一 `--workspace` | 一个 serve 只能服务一棵目录树；可用“每工作区一个进程”绕过 | P1 |
| G11 | 设置资源没有 API | 属实。provider/auth、MCP、skills、tools 只能通过 CLI/TUI 或配置文件 | 设置页需嵌入终端或由宿主写 Pi 配置 | P1 |
| G12 | Windows HTTP/SSE 测试覆盖 | **外部提案此条已过时**。CI 已在 Windows 上运行 `tests/check_http.py`；真实缺口是**新增宿主契约端点**没有 Windows 冒烟 | 新契约缺一侧平台验证 | P0（验收） |
| G13 | ACP 的提问未桥接 | 属实。ACP 的 `RuntimeBuildOptions` 未传 `askQuestion`，工具自动隐藏 | 不影响桌面宿主；未来编辑器接入需要 | P2 |

### 3.1 对外部提案的修正与补充

- **“缺少 6 项 GUI 必需能力”与第 3 节的 13 条不一致**：按上表，P0 级为 G1–G9 加 G12 的验收项，共约 10 项。本文以缺口表为准。
- **路径边界校验已存在**：`buildHttpSession` 已调用 `isPathWithinDir(workspace, cwd)`，越界会被拒绝（当前返回 400 与文本错误）。缺口是稳定状态码/错误码（建议 403 `outside_workspace`），不是没有校验。
- **`readWorkspaceDiff` 不能直接产出结构化 `files` 数组**：它返回 `seq[WorkspaceDiffSection]`（标题 + patch 文本）。若要按文件返回 `status` / `additions` / `deletions` / `patch`，需新增解析或先用 `git status --porcelain` + 逐文件 diff；MVP 可直接返回 `sections`。
- **会话写锁已存在**：打开同一会话文件会因 `<session>.lock` 失败。恢复路由只需把该失败映射为 `409 session_locked`，不需要新锁机制。
- **`/v1/admin/shutdown` 已存在**：进程生命周期部分只需补 ready 握手、日志分离与父进程监控。
- **运行中缓存读已有先例**：`GET /goal` 在 busy 时返回缓存的 `goalJson`，可作为 `/state`、快照实现方式的参考。

## 4. 建议契约总则（Desktop Host API v1）

以下为实现建议；除标注“已有”外均未实现。

1. **传输**：HTTP/1.1，默认仅 `127.0.0.1`；JSON；SSE；Bearer token。继续使用 Nim 标准库，不新增依赖。
2. **版本**：沿用 `/v1` 前缀，只做加法（新增端点、事件类型和字段，不改变已有字段语义）；破坏性变更升 `/v2`。
3. **能力协商**：`GET /v1/capabilities` 返回协议版本、Niya 版本、功能列表、限制和工作区；宿主按 `features` 降级 UI。
4. **并发模型**：每个会话一个 worker 线程独占 `AgentRuntime`，同一时刻最多一个活跃回合（已有）。
   - 回合运行时：`prompt` 返回 409；控制类操作（cancel / steer / followup / queue / dialogs / state / snapshot / close）必须可用。
   - 读类操作（messages / tree / stats / diff）应尽量可用，至少提供缓存快照（见 5.7）。
5. **事件语义**：每会话单调递增 SSE `id`，无空洞，支持 `Last-Event-ID` 重放（已有）；历史不足或队列溢出时必须给出可恢复路径（snapshot，见 5.7）。
6. **错误格式**：保持 `{"error":"message"}`，增加稳定的 `code` 字段。
7. **路径安全**：所有 `cwd`、恢复的会话路径和 diff 路径都做规范化与根目录校验（校验已有，需补稳定错误码）。
8. **进程生命周期**：stdout 只用于就绪握手；日志和诊断走 stderr；收到 `SIGTERM` 或 `POST /v1/admin/shutdown` 时优雅退出。

### 4.1 稳定错误码

```json
{"error": "Session is busy", "code": "busy"}
```

建议的 `code`：`unauthorized`、`not_found`、`busy`、`not_running`、`session_locked`、`outside_workspace`、`queue_full`、`unsupported`、`invalid_request`、`internal`。

### 4.2 安全边界

1. **仅回环**：默认监听 `127.0.0.1`；非回环必须显式 `--allow-remote`，并文档要求 TLS 反向代理（已有）。
2. **Bearer token**：除 `/v1/health` 外所有 `/v1/*` 校验；token 不写日志、不进 stdout（宿主持有时）（已有）。
3. **Host / Origin 校验**：保留现有 `hostAllowed` / `originAllowed`；桌面宿主从本机调用，不依赖 CORS（已有）。
4. **路径边界**：`cwd`、恢复的 `sessionPath`、diff 路径都做规范化与根目录校验；符号链接按 `isPathWithinDir` 的现有实现处理（校验已有，补稳定错误码）。
5. **对话框**：只允许本机已认证客户端应答；会话关闭、取消或超时必须解除等待，问题按 `cancelled: true` 返回。
6. **敏感信息**：`auth.json` 保持 0600；HTTP API 不回显密钥；错误信息不包含 prompt 内容或凭据。
7. **孤儿进程**：宿主崩溃时 serve 不应长期残留；P1 的父进程监控或宿主显式 kill 二选一，并在文档写明。

## 5. P0 接口提案（MVP）

### 5.1 就绪握手：`--print-ready`

```sh
niya serve --port 0 --print-ready --token-file /path/token --workspace /path/repo
```

监听成功后向 **stdout** 输出一行 JSON 并 flush：

```json
{
  "type": "ready",
  "protocolVersion": 1,
  "niyaVersion": "0.8.6",
  "url": "http://127.0.0.1:54321",
  "workspace": "/path/repo",
  "pid": 12345
}
```

要求：

- `--port 0` 必须报告实际端口（当前 `getPort()` 已能取到，只是写到了 stderr）。
- 宿主通过 `--token-file` / `NIYA_HTTP_TOKEN` 提供 token 时不回显；仅自动生成时输出 `"token"` 字段。
- ready 行之后 stdout 不得再输出内容。
- 启动失败时退出码非 0，错误写 stderr。
- P1：`--parent-pid <pid>` / `--exit-on-stdin-close`，避免宿主崩溃后残留孤儿进程。

### 5.2 能力与健康

`GET /v1/capabilities`（要求 Bearer token；`/v1/health` 保持无需鉴权）：

```json
{
  "protocolVersion": 1,
  "niyaVersion": "0.8.6",
  "workspace": "/path/repo",
  "features": [
    "sessions.resume", "sessions.rename", "sessions.search",
    "state", "steer", "followup", "queue",
    "dialogs.permissions", "dialogs.questions",
    "changes.workspace", "changes.session",
    "rewind", "usage", "images", "plan", "tasks", "subagents.partial"
  ],
  "limits": {
    "maxSessions": 8,
    "sseHistory": 512,
    "sseQueue": 256,
    "maxBodyBytes": 8388608,
    "permissionTimeoutMs": 600000
  }
}
```

`GET /v1/health` 保留现有字段，增加 `protocolVersion` 与 `features`（或指向 capabilities）。

### 5.3 会话生命周期

`POST /v1/sessions`：

```json
{
  "cwd": "/path/repo",
  "name": "可选标题",
  "sessionPath": "/path/to/session.jsonl"
}
```

也可接受 `"sessionId": "<id>"`（配合 `cwd` 查找）。行为：

- 新建：`newSessionManager(cwd, sessionsRoot, persist = true, sessionName = name)`。
- 恢复：`findSessionByIdOrPath(sessionsRoot, cwd, sessionId/sessionPath)` + `loadSessionFile(..., persist = true)`；`buildHttpSession` 已支持 `existingSessionPath`。
- 会话已被其他进程占用时返回 `409`，`code: "session_locked"`（现有 `.lock` 机制）。
- 路径必须在允许的 workspace 根目录内（见 5.10）。
- 返回 `201` 描述符。

描述符建议扩展为：

```json
{
  "sessionId": "sess-...",
  "cwd": "/path/repo",
  "sessionPath": "/path/to/session.jsonl",
  "name": "Fix the failing test",
  "createdAt": "2026-12-13T10:00:00Z",
  "updatedAt": "2026-12-13T10:05:00Z",
  "model": "deepseek-chat",
  "modelProvider": "deepseek",
  "thinkingLevel": "high",
  "securityMode": "auto",
  "planMode": false,
  "busy": false,
  "isStreaming": false,
  "isCompacting": false,
  "pendingMessageCount": 0,
  "messageCount": 12
}
```

`pendingMessageCount` 与现有 `buildRpcStateJson` 的字段同名，避免 `/state` 与描述符各用一套命名。

`GET /v1/sessions` 返回本进程活跃会话；历史会话列表复用 `GET /v1/sessions/search?q=&all=false&limit=200`（当前默认 limit 50，最大 200）。

`POST /v1/sessions/{id}/rename`：

```json
{"name": "New title"}
```

- 仅空闲会话可用（运行中返回 `409`，`code: "busy"`）。
- 复用 `appendSessionName` 与现有持久化逻辑。
- 返回更新后的描述符。

P1：`POST /v1/sessions/{id}/delete`。建议只关闭并从宿主列表移除；是否删除 JSONL 由显式参数（`"deleteFile": true`）控制。

### 5.4 运行状态

`GET /v1/sessions/{id}/state` **必须可在运行中调用**：

```json
{
  "sessionId": "sess-...",
  "busy": true,
  "isStreaming": true,
  "isCompacting": false,
  "pendingMessageCount": 2,
  "steeringMode": "one-at-a-time",
  "followUpMode": "all",
  "steering": ["补充一点：先跑测试"],
  "followUp": ["完成后更新 CHANGELOG"],
  "model": {"id": "deepseek-chat", "provider": "deepseek"},
  "thinkingLevel": "high",
  "securityMode": "auto",
  "planMode": false,
  "messageCount": 12,
  "contextUsage": {"tokens": 12345, "contextWindow": 128000, "percent": 9.6}
}
```

实现建议：复用 `state_json.nim` 的 `buildRpcStateJson`，它已经通过 `statusSnapshot()`、`getQueueModes()`、`pendingQueueCount()` 的锁读取提供大部分字段；再补 `busy`、队列正文和 `contextUsage`。`contextUsage` 的计算会触达会话内容，应来自 worker 线程周期发布的缓存，**不要在异步循环里直接读 `AgentRuntime` 的会话字段**。`GET /goal` 已有的 busy 缓存回退可作参考。

### 5.5 运行中插话与排队

```http
POST /v1/sessions/{id}/steer      {"text": "先别改 UI，先修测试", "images": []}
POST /v1/sessions/{id}/followup   {"text": "完成后跑一遍 go test", "images": []}
POST /v1/sessions/{id}/queue/clear
```

- 语义与 RPC 的 `steer` / `follow_up` / `clear_queue` 完全一致。
- 允许在 busy 时调用，返回 `202 {"disposition":"queued"}`。
- 空闲时返回 `409`，`code:"not_running"`（不要静默当作 prompt）。
- 入队/出队/消费时发布 `queue_update` 事件；`makeJsonEventPrinter` 已编码 `aekQueueUpdate`：

```json
{"type":"queue_update","steering":["..."],"followUp":["..."]}
```

- 队列由 `queueLock` 保护；HTTP 异步循环可直接调用 `enqueueSteering` / `enqueueFollowUp`，但事件回调必须走线程安全的 `publish`。参考 `rpc.nim` 的 `handlePromptControl`。

### 5.6 审批与结构化提问

把现有 `DialogInfo` 从“仅权限”扩展为统一对话框：

```nim
DialogInfo = ref object
  kind: string          # "permission" | "question"
  resolved: Atomic[bool]
  decision: string      # permission 用
  answerJson: string    # question 用（序列化的 answers）
  payloadJson: string   # 事件里回放的完整负载
```

对话框事件：

```json
{"type":"dialog","dialogId":"dlg-3","kind":"permission","action":"outside_workspace",
 "target":"/path/file","reason":"Write outside the workspace","sessionPermissionLabel":"..."}
```

```json
{"type":"dialog","dialogId":"dlg-4","kind":"question",
 "questions":[{"id":"db","header":"Database","question":"Which database should the migration target?",
   "options":[{"label":"PostgreSQL","description":"Default for production"},
              {"label":"SQLite","description":"Local tests only"}],
   "multiSelect":false,"allowOther":true}]}
```

桥接 `ask_question`：

- 在 `buildHttpSession` 的 `RuntimeBuildOptions` 中传入 `askQuestion`；`runtime_factory.nim` 现有逻辑会在回调存在时保留工具，无需改构建逻辑。
- 回调创建 `kind:"question"` 对话框，发布 `dialog` 事件，然后按与 `httpPermission` 相同的轮询/条件变量模式等待应答，并响应 `abort` / `close` / 超时。
- 一次调用包含多个问题时，用一个对话框承载全部问题，答案按 id 返回。
- 用户取消、会话中断或关闭时，worker 必须收到 `cancelled: true` 的答案，不能永久阻塞。

应答端点扩展现有 `POST /v1/sessions/{id}/dialogs/{dialogId}`。权限：`{"decision":"allow"}`，允许 `allow` / `allow_session` / `deny`；`allow_session` 仅在 `sessionPermissionLabel` 非空时可用（现有语义）。提问：

```json
{"answers":[{"id":"db","selected":["PostgreSQL"],"customText":"","cancelled":false}]}
```

- 缺失的 question id 建议严格校验并返回 400。
- `GET /v1/sessions/{id}/dialogs` 返回未决权限和问题（含完整问题负载），保证重连后可以恢复表单。

超时与解析通知：

- 移除硬编码 60 秒；通过 `--permission-timeout <seconds>` 配置，默认建议 600 秒；`0` 表示不超时。
- 超时行为：权限按 `deny`，问题按 `cancelled: true`，并发布：

```json
{"type":"dialog_resolved","dialogId":"dlg-3","decision":"timeout","reason":"timeout"}
```

- 任何来源的解析（allow/deny/answer/cancel/timeout）都发布 `dialog_resolved`，让多客户端同步。

### 5.7 断线重连与运行中快照

1. 新订阅（无 `Last-Event-ID`）或历史缺口时，SSE 流先发一个 `snapshot` 事件，再进入实时流：

```json
{"type":"snapshot","eventId":123,
 "session":{"...descriptor..."},
 "state":{"...5.4 的 state..."},
 "messages":["...Pi 消息数组..."],
 "leafId":"entry-...",
 "dialogs":["...未决对话框..."]}
```

2. `snapshot.eventId` 表示快照覆盖到的事件序号；客户端只应用 `id > snapshot.eventId` 的后续事件。若无法保证原子性，必须明确快照与事件的合并规则（例如快照只含 `message_end` 边界，之后的 delta 从事件流补齐）。
3. **运行中也能取快照**。实现方式二选一：
   - worker 在 `aekMessage` / `tool_execution_end` / `turn_end` 时更新带 `eventSeq` 的缓存快照，订阅时在锁内读取；
   - 或提供 `GET /v1/sessions/{id}/messages?whileBusy=1`，返回同样的缓存快照。
4. `resync_required` 之后必须能恢复：要么在同一 SSE 流补发 `snapshot`，要么明确要求客户端重新订阅并携带 gap 标记。
5. `snapshot` 与 `dialog` / `dialog_resolved` 的顺序必须一致，避免 UI 出现“快照里没有、事件里已过期”的表单。

### 5.8 变更与 Diff

实时工具 Diff：在 `event_json.nim` 的 `tool_execution_end` 中补充 `ToolOutput` 已有但被丢弃的字段：

```json
{"type":"tool_execution_end","toolCallId":"call_1","toolName":"edit","isError":false,
 "output":"...","durationMs":12,"diff":"--- a/file\n+++ b/file\n...",
 "fullOutputPath":"/tmp/niya/...","result":{"content":[...]}}
```

变更端点：

`GET /v1/sessions/{id}/diff?scope=workspace|session`

- `scope=workspace`：复用 `readWorkspaceDiff`。它依赖 Git；非 Git 目录当前报 `IOError`，建议映射为 `422`、`code:"not_a_git_worktree"`，由宿主降级。`readWorkspaceDiff` 返回 `sections`（标题 + patch）；若响应要包含按文件的 `files` 数组，需要新增解析或逐文件采集，MVP 可先只返回 `sections`。
- `scope=session`：从本会话工具结果的 `diff` / `fullOutputPath` / `mutations` 汇总，**不依赖 Git**，用于非 Git 工作区的兜底。
- 运行中调用时允许只返回已完成部分，并标记 `"partial": true`。
- 文件状态：`modified` / `added` / `deleted` / `untracked` / `binary`。

### 5.9 消息与条目 ID

GUI 需要把聊天记录和会话树/回滚点对应起来：

- `message_start` / `message_end` / `turn_end` / `agent_end` 中的消息尽可能带 `entryId`；至少新增 `GET /v1/sessions/{id}/entries?sinceEntryId=...`，直接暴露现有 `opGetEntries`。
- `/tree` 已返回完整条目（`sessionTreeToJson`），可继续用于回滚/分支 UI。
- 消息正文沿用 Pi v3 `AgentMessage.toJson`；工具结果已包含 `diff` / `fullOutputPath`。

### 5.10 工作区边界

MVP 保持“一个 serve 进程一个 `--workspace` 根目录”。

- `POST /v1/sessions` 的 `cwd` 必须通过 `isPathWithinDir(workspace, cwd)` 校验（已有）；越界建议返回 `403`，`code:"outside_workspace"`。
- 现有 `--workspace` 默认当前目录；宿主会为每个工作区启动独立进程，因此 G10 不阻塞 MVP。
- 已实现：`serve` 支持重复 `--add-dir`（复用 `RuntimeBuildOptions.additionalDirs` / `addWorkspaceDir`），允许多根会话共享一个进程。

### 5.11 限制与背压

在 capabilities 中公开，并在实现中保持：

| 项 | 现值/建议 |
| --- | --- |
| SSE 历史窗口 | 512 事件（现有 `SseHistoryLimit`） |
| 每会话 SSE 队列 | 256（现有 `SseSubscriberQueueSize`） |
| 每会话订阅者 | 32（现有 `MaxSseSubscribersPerSession`） |
| 最大 HTTP body | 8 MiB（现有 `newAsyncHttpServer(maxBody = 8 MiB)`） |
| 最大活跃会话 | 默认 8，`--max-sessions` 可调 |
| 审批/提问超时 | 默认 600 秒，可配置 |
| 事件重放 | 超出窗口必须 `resync_required` + snapshot |

## 6. P1/P2 与非目标

### 6.1 P1

- `GET /v1/sessions/history?cwd=...`：显式历史列表（MVP 用 search 空查询替代）。
- `POST /v1/sessions/{id}/delete`：关闭并可选删除会话文件。
- 归档由宿主维护（如 `archive.json`），Niya 不改 Pi 会话格式。
- provider/auth：至少提供 `GET /v1/providers`（脱敏：id/name/baseUrl/是否配置密钥），或明确文档化“宿主写 `models.json` / `auth.json`（0600）并传 `--agent-dir`”。
- skills / prompt templates / tools / MCP 列表与开关：只读列表优先。
- 子代理：`GET /v1/sessions/{id}/agents`、`steer` / `cancel`（现有 HTTP 只有 worktree merge/discard）。
- Plan 状态：在 state/descriptor 中返回 plan 摘要与待审批状态。
- 文件附件：`POST /prompt` 支持 `files: [{path, ...}]`，或文档化宿主读取文本后并入 prompt。
- 多根工作区 `--add-dir`。
- 全局事件流 `/v1/events`（会话创建/关闭/状态变化），减少宿主轮询。
- `--parent-pid` / `--exit-on-stdin-close` 防孤儿进程。

### 6.2 P2

- ACP 的 `ask_question` 桥接与 Diff 更新（未来编辑器需要时）。
- 会话导出 API（复用 `checkpoint export` / `exportSessionToFile`）。
- 结构化审计事件由宿主自行记录；Niya 不新增 append-only 审计。
- 远端 TLS / 多用户明确不在本项目范围。

### 6.3 非目标

- 不在 Niya 内实现 GUI、HTML 页面、Electron/WebView 宿主。
- 不改变 TUI 的交互和渲染。
- 不把 JSONL RPC / ACP 合并进 HTTP；不同传输各自保留。
- 不改变 Pi v3 会话格式（重命名复用现有 session info 条目）。
- 不实现远端多用户、公网 TLS、计费、插件市场。
- 不让 Niya 管理宿主侧的审计、终端、文件预览。

## 7. 待定问题

1. **提问事件格式**：采用本文的 `dialog` / `questions` / `answers`，还是直接复用 RPC 的 `extension_ui_request` 命名？前者更贴近 GUI 语义。
2. **审批超时默认值**：600 秒是否合适，还是 `0`（不超时，依赖会话关闭/取消）？
3. **Diff 语义**：`scope=workspace` 用 Git；`scope=session` 是否接受基于 `ToolOutput.mutations` 的会话级汇总？非 Git 工作区是否必须支持？
4. **会话恢复的锁语义**：同一会话被另一进程持有时，`409 session_locked` 是否足够？是否需要只读打开？
5. **多根工作区**：`serve` 是否跟进 `--add-dir`，还是长期保持“一进程一工作区”？
6. **provider/auth**：由宿主写 Pi 配置并传 `--agent-dir`，还是新增脱敏的 provider API？
7. **API 稳定性**：是否正式把 `niya serve` 从“自动化 API”升级为受版本约束的 Desktop Host API？

## 8. 实施顺序与验收

### 8.1 建议改动面

| 文件 | 改动 |
| --- | --- |
| `src/niya/serve.nim` | 新增路由、ready 输出、capabilities、state、steer/followup/queue、questions、diff、snapshot；扩展 descriptor；移除 60 秒超时 |
| `src/niya/runtime_factory.nim` | 无需改构建逻辑；在 serve 调用处传入 `askQuestion` 回调 |
| `src/niya/event_json.nim` | `tool_execution_end` 增加 `diff` / `fullOutputPath`；必要时增加 `entryId` |
| `src/niya/agent.nim` | 复用现有队列/提问回调；如需要，新增只读快照访问器 |
| `src/niya/session_ops.nim` | 复用现有 `opGetMessages` / `opGetEntries` / `opGetSessionStats` / `opSearchSessions`；可新增 diff 汇总辅助 |
| `src/niya/session.nim` | 复用 `loadSessionFile` / `findSessionByIdOrPath` / `appendSessionName` / `searchSessions` |
| `src/niya/trust.nim` | 复用 `isPathWithinDir` / `addWorkspaceDir`；serve 多根支持在 P1 |
| `src/niya/workspace_diff.nim` | 复用 `readWorkspaceDiff`；非 Git 时给出稳定错误 |
| `tests/check_http.py` 或新增 `tests/check_http_host.py` | P0 验收测试 |
| `docs/architecture/desktop-host-api.md` | 本文；实现后同步为与代码一致的正式契约 |

### 8.2 实现原则

- **不要复制第二套事件编码器**：继续用 `makeJsonEventPrinter`，只做加法。
- **不要在 async 循环里碰 `AgentRuntime`**：所有 runtime 访问留在 worker 线程；对话框用锁/原子 + 轮询（参考 `httpPermission`），快照用缓存。
- **不要新增 Nimble 依赖**：HTTP/SSE/JSON 都用现有标准库。
- **不要改 Pi v3 会话格式**：重命名走现有 `appendSessionName`。
- **保持现有客户端兼容**：现有 `tests/check_http.py` 必须全绿；新增字段不能破坏旧解析。
- **每个新端点都进 capabilities**：宿主按 features 降级。

### 8.3 建议执行顺序

1. `--print-ready` + `/v1/capabilities` + `/state` + descriptor 扩展（无行为风险，先打通宿主启动）。
2. `POST /sessions` 恢复 + `/rename`。
3. `ask_question` 桥接 + 对话框统一 + 超时/`dialog_resolved`。
4. `steer` / `followup` / `queue/clear` + `queue_update`。
5. `tool_execution_end.diff` + `/diff` 端点 + `/entries`。
6. 运行中 snapshot + 重连恢复。
7. 测试、文档、Windows 冒烟。

### 8.4 验收用例

在 `tests/check_http.py` 基础上新增 `tests/check_http_host.py`（沿用现有 mock provider 与 SSE 读取工具）：

1. **ready 握手**：`--port 0 --print-ready`，从 stdout 解析 JSON 得到 url/version；`--token-file` 场景 token 不出现在 stdout；错误参数时无 ready 行。
2. **capabilities**：返回 `protocolVersion`、全部 P0 features、正确 limits；`/health` 兼容。
3. **会话恢复**：创建 → prompt → close → `POST /sessions {sessionPath}` 重新打开，`/messages` 内容一致；重复打开返回 `409 session_locked`。
4. **重命名**：`POST /rename` 后 `/search` 返回新名称；运行中返回 409。
5. **结构化提问**：mock 模型发起 `ask_question`（单选/多选/自定义文本）→ SSE 收到 `kind:"question"` → `POST /dialogs/{id}` 返回答案 → 模型继续；重连后 `GET /dialogs` 仍能取到未决问题；取消/中断路径返回 `cancelled:true`。
6. **审批超时**：`--permission-timeout 1` 下超时后收到 `dialog_resolved`（decision=timeout），请求被拒绝；`--permission-timeout 0` 不超时（测试用取消收尾）。
7. **运行中插话**：slow prompt 期间 `POST /steer` / `/followup` 返回 202，SSE 收到 `queue_update`，回合内消费；`/queue/clear` 生效；空闲时返回 409 `not_running`。
8. **Diff**：mock 模型调用 `edit` → SSE `tool_execution_end` 含 `diff`；`/diff?scope=workspace` 返回 Git 变更；`/diff?scope=session` 在非 Git 临时目录也能返回该编辑的 Diff。
9. **运行中快照**：slow prompt 期间新开 SSE（无 Last-Event-ID）收到 `snapshot`，包含当前消息与 state；用 `Last-Event-ID` 重放与快照合并后无重复/缺失。
10. **溢出恢复**：制造 >512 事件 → 收到 `resync_required` → 能通过 snapshot 恢复。
11. **状态**：运行中 `/state` 返回 `isStreaming=true`、队列计数、model/thinking/security/plan；回合结束后 `busy=false`。
12. **边界**：`cwd` 在 workspace 外 → 403 `outside_workspace`；会话路径越界 → 403；非法 JSON → 400。
13. **Windows 冒烟**：至少覆盖 ready 握手、create/prompt/SSE/agent_end、权限批准。现有 CI 的 Windows HTTP job 已运行 `tests/check_http.py`，新契约测试应加入同一 job。

### 8.5 完成定义（DoD）

- [ ] 第 5 节所有 P0 端点实现并有测试
- [ ] 本文与实现一致，含示例
- [ ] 现有测试全绿；无新增运行时依赖
- [ ] capabilities 与实际功能一致
- [ ] Windows 至少完成一次真实冒烟
- [ ] 所有新增字段/事件为加法，旧客户端不受影响

</details>
