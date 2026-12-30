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

## 请求与连接限制

- `limits.maxConnections` 为 128。未读完的请求、空闲长连接与 SSE 均占用名额。达到上限后暂停接收新连接，已有连接释放后继续。
- `limits.readTimeoutMs` 为 10000。每次请求须在 10 秒内传完请求行、头部和正文。已读到请求行时超时返回 408，否则关闭连接。此期限不限制已开始的模型执行或 SSE 推送。
- `GET /v1/models` 和 `GET /v1/providers` 在工作线程读取配置和执行凭据命令。两者合计最多同时运行 4 个查询，超出时返回 503。客户端应稍后重试。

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
| GET /v1/sessions/history?cwd=… | 按工作区列出历史。`GET /v1/sessions/search` 支持 q、all 与 limit，默认 50，最大 200。 |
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
| POST /close 或 /delete | 关闭并从活跃列表移除。默认保留磁盘数据。仅向 `/delete` 显式传 `{"deleteFile":true}` 才请求删除空闲会话。工作线程退出后重新获取写锁，删除 JSONL、文件快照目录 `.files` 及 `.leaf`、`.goal`、`.plan`、`.usage`。见 [删除实现](../../src/niya/session.nim)。 |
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
