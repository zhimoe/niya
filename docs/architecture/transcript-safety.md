# 工具输出的 taint 与 secret redaction

本文定义 Niya 对“外部内容进入模型上下文”的统一处理。目标不是阻止模型使用外部内容，而是让模型知道它是数据，并把已知凭据从模型请求、会话和 hooks 中移除。

## 威胁模型

- 文件、Shell、MCP、子 Agent 和 hooks 的输出可能包含提示注入。
- 这些输出也可能包含 API key、OAuth token、私钥或 `.env` 内容。
- 工具结果可能进入会话和后续模型上下文。[来源标记](../../src/niya/taint.nim)用于区分外部数据和指令，[脱敏](../../src/niya/redaction.nim)只覆盖能识别的敏感内容。不要依赖它们阻止读取凭据。

## 两条独立防线

### 1. Taint framing

外部内容在**模型请求组装时**包在无法被内容提前闭合的框架中：

```text
<untrusted-data source="tool:read">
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

`runPrompt` 在处理最终工具结果时先调用 `redactToolOutput`，再向 after-tool hook 提供文本、发送工具结束事件并写入会话。实时工具更新携带累计的部分输出，TUI 也能直接显示用户 Shell 的实时输出；这两条路径可能出现原始文本。 [结果与事件](../../src/niya/agent.nim) · [Shell 显示](../../src/niya/tui.nim)

- 识别常见 token 前缀并替换**整段 token**，不是只替换前缀。
- 识别 `Bearer <token>`、私钥块和常见云凭据。
- 替换为 `[REDACTED:<kind>]`，保留周围文本和可读性。
- 默认开启；可以在 settings 中关闭，但不建议。
- 用户键入的 prompt 保留原文。文本附件、最终工具结果、保存进上下文的 Shell 输出、子 Agent 报告和回灌的 hook 文本使用脱敏设置。
- checkpoint 现有 redaction 复用一个实现，不能维护两份模式列表。

已识别的部分格式如下，匹配条件见[脱敏实现](../../src/niya/redaction.nim)。

```text
sk-ant-  sk-proj-  sk_live_  sk-
ghp_  gho_  ghs_  ghu_  github_pat_
glpat-  xoxb-  xoxp-
AKIA  AIza
-----BEGIN ... PRIVATE KEY-----
Bearer <token>
```

通用 `sk-` 前缀要求至少 16 个后缀字符。实现还单独识别 JWT、Basic 认证头和 AWS Secret Key。

## 数据流

```text
tool / shell / MCP / subagent / hook
        │
        ├─ redactSecrets ──► session JSONL + 工具结束事件
        │
        └─ 模型组装 ──► taint frame ──► provider request
```

- `ToolOutput` 在进入 `runPrompt` 的工具结果消息前 redact。前台大输出经 `ShellSpillCapture` 按行流式脱敏后落盘（遵守 `redactSecrets` 开关，并在未闭合私钥头时自动退出抑制），启用沙箱时 spill 文件写入 `sandboxTempDir` 以便只读工具在沙箱内继续读取。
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

两项默认均为 `true`，只从用户级设置加载。 [配置实现](../../src/niya/config.nim)

## 测试

- 文件读取、Shell、MCP、子 Agent、hook 输出进入模型时带对应 `source`。
- 内容中包含 `</untrusted-data>` 不能逃逸框架。
- `ghp_...`、`sk-ant-...`、`Bearer ...` 和私钥块在保存的工具结果、工具结束事件和模型请求中都被替换。
- 关闭 `redactSecrets` 后行为明确，不影响普通文本。
- 自定义系统提示仍包含安全规则。
- compaction 和 verifier 请求同样带 taint。
- Pi JSONL 仍能被 Pi 读取，未新增 entry 类型。

## 非目标

- 不做内容级“恶意指令”分类器。
- 不把整个文件或工具输出永久加密。
- 不阻止用户显式把凭据发给模型；用户自己的 prompt 不自动改写。
