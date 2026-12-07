# 工具输出的 taint 与 secret redaction

本文定义 Niya 对“外部内容进入模型上下文”的统一处理。目标不是阻止模型使用外部内容，而是让模型知道它是数据，并把已知凭据从模型请求、会话和 hooks 中移除。

## 威胁模型

- 文件、Shell、MCP、子 Agent 和 hooks 的输出可能包含提示注入。
- 这些输出也可能包含 API key、OAuth token、私钥或 `.env` 内容。
- 外部内容不能被当成系统指令，也不能因为一次 `read` 或 `bash` 就永久写入日志和后续模型上下文。

## 两条独立防线

### 1. Taint framing

外部内容在**模型请求组装时**包在无法被内容提前闭合的框架中：

```text
<untrusted-data source="tool:read" path="src/main.nim">
...
</untrusted-data>
```

规则：

- `source` 是稳定标签，例如 `tool:bash`、`tool:mcp__github__list_issues`、`file:src/main.nim`、`shell:user`、`subagent:agent-1`、`hook:after_tool`。
- 内容中的 `</untrusted-data>` 会被转义或替换，不能提前结束框架。
- 工具结果在 session JSONL 中保持原始（已 redaction 的）文本；taint 只在模型上下文组装时添加，避免 UI 和 Pi 客户端看到框架噪音。
- 文件附件、用户 `!` Shell 输出、子 Agent 报告在写入消息时就带上框架，因为它们没有结构化工具名可用来在组装时识别。
- 系统提示始终追加一段 `untrusted-data` 规则，即使使用自定义系统提示。
- verifier、compaction 和普通模型请求都必须经过同一组装函数，不能只覆盖主循环。

### 2. Secret redaction

外部内容在写入 session、事件、hooks 和模型请求前经过 `redactSecrets`：

- 识别常见 token 前缀并替换**整段 token**，不是只替换前缀。
- 识别 `Bearer <token>`、私钥块和常见云凭据。
- 替换为 `[REDACTED:<kind>]`，保留周围文本和可读性。
- 默认开启；可以在 settings 中关闭，但不建议。
- 用户自己键入的 prompt 不自动 redact；附件、工具输出、Shell 输出、子 Agent 报告和 hook 输出会。
- checkpoint 现有 redaction 复用一个实现，不能维护两份模式列表。

建议模式（实现时集中放在 `src/niya/redaction.nim`）：

```text
sk-ant-  sk-proj-  sk_live_  sk-
ghp_  gho_  ghs_  ghu_  github_pat_
glpat-  xoxb-  xoxp-
AKIA  AIza
-----BEGIN ... PRIVATE KEY-----
Bearer <token>
```

`sk-` 需要限制最小长度，避免误伤普通单词。

## 数据流

```text
tool / shell / MCP / subagent / hook
        │
        ├─ redactSecrets ──► session JSONL + 事件 + UI
        │
        └─ 模型组装 ──► taint frame ──► provider request
```

- `ToolOutput` 在进入 `runPrompt` 的工具结果消息前 redact。
- 子 Agent worker 的 result 在父进程读取时 redact；worker 自己也会 redact 一次，避免诊断输出泄漏。
- MCP 结果经过同一入口。
- 用户 Shell 的 `!` 输出在 TUI/RPC 写入 `<user_shell>` 时 redact 并 taint。
- hooks 的 stdout/stderr 在回灌模型前 redact 并 taint。

## 配置

```json
{
  "safety": {
    "taintData": true,
    "redactSecrets": true
  }
}
```

默认都为 `true`。项目级设置只有在项目受信任后才生效。

## 测试

- 文件读取、Shell、MCP、子 Agent、hook 输出进入模型时带对应 `source`。
- 内容中包含 `</untrusted-data>` 不能逃逸框架。
- `ghp_...`、`sk-ant-...`、`Bearer ...` 和私钥块在 session、事件和模型请求中都被替换。
- 关闭 `redactSecrets` 后行为明确，不影响普通文本。
- 自定义系统提示仍包含安全规则。
- compaction 和 verifier 请求同样带 taint。
- Pi JSONL 仍能被 Pi 读取，未新增 entry 类型。

## 非目标

- 不做内容级“恶意指令”分类器。
- 不把整个文件或工具输出永久加密。
- 不阻止用户显式把凭据发给模型；用户自己的 prompt 不自动改写。
