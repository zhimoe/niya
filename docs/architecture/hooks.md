# Hooks v1

Hooks 是 Niya 在 agent 生命周期固定位置执行的本地 Shell 命令。它不引入 JavaScript VM、插件 manifest 或常驻进程，适合格式化、测试回灌、危险命令拦截和通知。

## 范围

v1 只实现 Shell hooks：

| 事件 | 时机 | 可返回 |
|---|---|---|
| `user_prompt` | 用户消息写入前 | `block` 或 `context` |
| `before_tool` | 工具参数确定后、执行前 | `deny` |
| `after_tool` | 工具执行后、结果写入前 | `append` 或 `replace` |
| `stop` | 模型准备结束、没有工具调用时 | 退出码 2 让 agent 继续 |

v1 不做：

- 工具输入改写（会破坏已写入 assistant 消息的审计一致性）。
- 新增工具、命令或 agent profile。
- 项目级 hooks 默认执行。
- hooks 之间的并行或跨进程队列。

## 配置

放在用户级 `~/.niya/agent/settings.json`：

```json
{
  "hooks": {
    "user_prompt": [
      {"command": "~/.niya/hooks/redact-prompt.sh", "timeout_ms": 10000}
    ],
    "before_tool": [
      {"matcher": "bash,powershell", "command": "~/.niya/hooks/check-command.sh"}
    ],
    "after_tool": [
      {"matcher": "write,edit", "command": "~/.niya/hooks/format.sh"}
    ],
    "stop": [
      {"command": "~/.niya/hooks/test.sh", "timeout_ms": 300000}
    ]
  }
}
```

`matcher` 是逗号分隔的工具名，支持末尾 `*`；空或 `*` 匹配全部。默认超时 60 秒，最大 600 秒。

项目级 `.niya/settings.json` 中的 hooks 只有在项目受信任且用户级设置显式开启 `hooks.allowProject` 时才加载。项目不能通过自己的配置打开这个开关。

## 调用协议

Hook 通过 stdin 收到 JSON：

```json
{
  "event": "after_tool",
  "sessionId": "...",
  "cwd": "/path/to/project",
  "toolName": "write",
  "toolCallId": "call_1",
  "toolArgs": {"path": "src/main.nim"},
  "toolOutput": "...",
  "file": "src/main.nim",
  "prompt": "",
  "lastReply": ""
}
```

同时提供环境变量：

```text
NIYA_HOOK_EVENT
NIYA_SESSION_ID
NIYA_TOOL_NAME
NIYA_TOOL_CALL_ID
NIYA_FILE
NIYA_MESSAGE
```

`NIYA_FILE`（及 stdin JSON 的 `file` 字段）来自工具参数 `path`/`file`；对于多文件 `edit({files: [...]})` 调用，按逗号拼接本次涉及的文件路径。Hook 的 stdout 用于回答，stderr 在退出码 2 时作为反馈。回传文本按 256 KiB 截断。

退出码：

- `0`：成功。stdout 可以是 JSON 对象；无法解析时按事件默认值处理。
- `2`：阻断或让 agent 继续。stderr 是给模型的反馈。
- 其他：记录诊断并忽略，不阻断主流程。

### after_tool 返回

```json
{"action": "append", "content": "\n[formatted]"}
```

或：

```json
{"action": "replace", "content": "检查后的完整结果"}
```

`append` 是默认行为。`replace` 只能替换文本内容，图片和结构化结果保持不变。

### stop 返回

退出码 2 时，stderr 作为新的用户消息回灌，agent 继续工作。每次 run 最多 8 次 `stop` 继续，超过后记录 notice 并结束。

## 执行环境

- Hook 命令由 POSIX shell 执行，Windows 上使用 Git Bash。找不到可用的 POSIX shell 时记录诊断。
- stderr 单独捕获。Windows 路径按 Git Bash 的语法引用。启用进程沙箱时，捕获文件放在沙箱可写的临时目录。
- 不继承 API key、OAuth token、MCP 凭据等敏感环境变量。只保留 `PATH`、`HOME`、`USER`、`SHELL`、`TERM`、`LANG`、`TZ`、`LC_*`、临时目录以及 Windows 所需的系统路径。Niya 显式设置上文列出的调用信息。
- 设置 `NIYA_HOOK=1`；hook 内部再次启动 Niya 时不会递归执行 hooks。
- 若当前 sandbox 不为 `off`，使用 `SecurityPolicy.wrapProcess` 把 hook 放进同一文件/网络边界。
- 进程捕获循环轮询当前 `AbortFlag` 并检查时限；输出管道提前关闭后仍继续处理超时和取消。
- Hook 输出在回灌模型前经过 `redactSecrets` 和 `untrusted-data` 包装。

## 集成点

- `user_prompt`：`runPrompt` 写入用户消息前；可阻断或加入 context。
- `before_tool`：`invokeTool` 前；只支持 `deny`。
- `after_tool`：`aekToolEnd` 和 session 写入前；结果对 UI 和模型一致。
- `stop`：模型无工具调用、准备结束 run 时；继续时追加一条 user 消息。
- 所有拒绝和继续都发 `aekNotice`，TUI/RPC/ACP/HTTP 都能看到。

## 信任与失败

- 用户级 hooks 视为用户自己的配置。
- 项目级 hooks 默认忽略；开启 `hooks.allowProject` 后才在受信任项目上执行。
- Hook 执行异常或返回 0、2 以外的退出码时记录 notice。退出码为 0 且 stdout 是普通文本时，`user_prompt` 会将其加入上下文，`after_tool` 会将其追加到工具结果。
- Hook 的拒绝优先于工具执行；`after_tool` 不能把错误结果改成成功结果。
- hook 输出不能绕过 secret redaction 和 taint。

## 测试

[实现](../../src/niya/hooks.nim) · [单元测试](../../tests/test_hooks.nim) · [端到端验证](../../tests/check_goal_hooks.py)

- `user_prompt` 阻断与 context。
- `before_tool` 拒绝危险命令，正常命令不受影响。
- `after_tool` append/replace 对模型和 transcript 一致。
- `stop` 退出码 2 继续，达到上限后停止。
- 超时、取消、空输出、无效 JSON、超大输出。
- 敏感环境变量不出现在 hook 中。
- sandbox 下 hook 的写入/网络边界。
- 项目 hooks 在未信任和未开启 `allowProject` 时不执行。
- Windows 使用 Git Bash 的路径和退出码。
