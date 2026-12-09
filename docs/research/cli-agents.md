# CLI Agent 能力对比（2026-11-26 基线）

2026-11-26 的调研基线为 Pi 1.6.0、Codex CLI 0.172.0、Claude Code 2.1.316。本机核对了 CLI 帮助和 Pi 协议交互，其余产品行为来自当时的官方文档。OpenCode 和 Gemini CLI 用于补充实现对照。0.8.0 的缺陷复现与四款 CLI 对照见[12 月工程评估](niya-0.8-review.md)，当前实现与待办见 [main 状态与能力缺口](../../TODO.md)。

## 编程、终端与长任务

| 主题 | 竞品实现 | 对照重点 |
| --- | --- | --- |
| Git 评审和补丁 | Codex 有 `/diff`、`review` 和补丁工具。OpenCode 提供补丁、LSP 与格式化入口。 | 区分工作区 diff、只读结构化评审、跨文件补丁的预览和失败处理。 |
| 文件回退 | Claude Code 提供 `/rewind`，Gemini CLI 提供 checkpoint，Pi 有 Git checkpoint 扩展示例。 | 对照跟踪范围、对话和文件能否分别回退、用户后续编辑如何处理。 |
| 工作区与后台 Shell | Codex 和 Claude Code 支持额外目录、worktree 和后台命令。 | 区分子 Agent 的 worktree、主会话的多个授权根，以及可查看或取消的后台 Shell。 |
| 计划与任务 | Codex、Claude Code 提供计划模式。Pi 用扩展实现，Gemini CLI 提供 Todo。 | 核对计划期间的工具限制、批准后切换权限、恢复任务清单。 |
| 并行与子 Agent | Codex 和 Claude Code 提供子 Agent。Claude Code 的 Agent Teams 属实验功能。 | 比较上下文继承、写隔离、取消、结果聚合和父进程退出后的行为。 |
| 交互终端 | Pi 可配置主题与键位，Codex 有普通 scrollback 模式，Claude Code 提供展开的 transcript 和无障碍设置。 | 分开比较编辑、历史区显示、键盘取用历史和工具日志。 |

[Pi 扩展示例](https://github.com/earendil-works/pi/tree/v1.6.0/packages/coding-agent/examples/extensions) · [Codex CLI](https://learn.chatgpt.com/docs/developer-commands?surface=cli) · [Claude Code 交互](https://code.claude.com/docs/en/interactive-mode) · [Claude Code 检查点](https://code.claude.com/docs/en/checkpointing) · [Claude Agent Teams](https://code.claude.com/docs/en/agent-teams) · [OpenCode 格式化](https://opencode.ai/docs/formatters/) · [Gemini CLI 检查点](https://geminicli.com/docs/cli/checkpointing/)

## 配置、权限与扩展

| 主题 | 竞品实现 | 对照重点 |
| --- | --- | --- |
| 规则与配置溯源 | Codex 用分目录的 `AGENTS.md` 和 profile，Claude Code 支持按路径规则、导入和不同设置作用域。 | 诊断时同时显示生效值及来源，目录切换后按实际作用域重算。 |
| Skills 和包 | Pi 支持本地、Git 和 npm 包，以及 TypeScript 扩展、命令、主题和资源筛选。Codex 和 Claude Code 使用 Skills 与插件。 | 把可安装资源、版本锁定与动态运行时分开评估。 |
| Hooks | Pi 通过扩展订阅生命周期。Codex 和 Claude Code 提供配置式 hooks。 | 比较支持的事件、命令超时与取消、退出结果和审批路径。 |
| 沙箱与审批 | Codex 和 Claude Code 区分平台隔离与审批规则。Codex 有 Windows 后端，Claude Code 有工具和路径规则。 | 验收文件边界、Shell、网络和环境变量，记录授权作用域与失败原因。 |
| MCP 与 CodeMode | Codex 和 Claude Code 支持 stdio、HTTP 和 OAuth，Claude Code 还提供 MCP 服务入口。Pi 可用 CodeMode 编组工具。 | 用 MCP 规范比较动态工具、资源模板、结构化返回和能力协商。脚本编组单独评估运行时和配额。 |

[Pi 设置](https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/settings.md) · [Pi 扩展](https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/extensions.md) · [Pi CodeMode](https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/codemode.md) · [Codex 配置](https://learn.chatgpt.com/docs/config-file/config-reference) · [Codex Hooks](https://learn.chatgpt.com/docs/hooks) · [Codex Windows 沙箱](https://learn.chatgpt.com/docs/windows/windows-sandbox) · [Claude Code 记忆与指令](https://code.claude.com/docs/en/memory) · [Claude Code 权限](https://code.claude.com/docs/en/permissions) · [Claude Code Hooks](https://code.claude.com/docs/en/hooks-guide) · [Claude Code MCP](https://code.claude.com/docs/en/mcp) · [MCP 规范](https://modelcontextprotocol.io/specification/2025-11-25)

## 模型、会话与上下文

| 主题 | 竞品实现 | 对照重点 |
| --- | --- | --- |
| 供应商与模型 | Pi 有多供应商、原生认证和 scoped models。Codex 提供 ChatGPT 登录和本地模型入口，Claude CLI 提供 fallback。 | 分别比较模型目录、认证、端点能力和失败后的路由，避免把登录与模型可用性混为一项。 |
| 会话格式 | Pi 的追加 JSONL 记录分支摘要、标签和扩展条目。Codex、Claude Code 提供会话恢复与分叉。 | 检查未知条目是否保住父链，恢复时工具调用与结果是否成组，导入导出是否保真。 |
| 压缩与用量 | Pi 支持分支摘要和自定义压缩。Claude Code 有压缩指令、上下文视图和预算参数。 | 对比摘要落盘、压缩取消、缓存命中和分阶段用量归因。 |
| 会话管理 | Codex 有会话列表与归档，Claude Code 支持跨会话管理和从 PR 继续。 | 区分当前会话全文搜索、跨项目索引、归档和共享。 |
| 多模态 | Pi 支持终端图片，Codex 可通过 `--image` 附图，Claude Code 有图片交互。 | 分开测试附件读取、剪贴板输入、终端预览和供应商传输。 |

[Pi 供应商](https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/providers.md) · [Pi 会话格式](https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/session-format.md) · [Pi 压缩](https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/compaction.md) · [Codex CLI](https://learn.chatgpt.com/docs/codex/cli) · [Claude Code CLI](https://code.claude.com/docs/en/cli-reference)

## 自动化、IDE 与发布

| 主题 | 竞品实现 | 对照重点 |
| --- | --- | --- |
| CLI 自动化 | Codex `exec` 提供 JSONL、最终输出文件和 Schema。Claude Code 有 JSON、stream JSON 和预算参数。 | 断言单次结果、流式协议、退出码、超时和取消各自的契约。 |
| 协议与 SDK | Pi 有 TypeScript SDK 和 stdio RPC。Codex 有 SDK 与 App Server，Claude Code 有 Agent SDK，OpenCode 有 HTTP API 和 serve/attach。 | 比较进程所有权、并发会话、权限对话框、事件恢复和客户端稳定性。 |
| IDE | OpenCode 和 Gemini CLI 支持 ACP。Codex 和 Claude Code 提供 IDE 集成。 | 用实际编辑器测试初始化、流式更新、取消、恢复和权限行为。 |
| 安装和诊断 | Pi 有安装脚本，Codex 提供更新和补全，Claude Code 有安装与更新渠道。 | 安装、更新、配置来源、平台诊断和原生包验证分别核对。 |

[Pi JSON 事件](https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/json.md) · [Pi RPC 命令](https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/rpc-commands.md) · [Pi SDK](https://github.com/earendil-works/pi/blob/v1.6.0/packages/coding-agent/docs/sdk.md) · [Codex App Server](https://learn.chatgpt.com/docs/app-server) · [Codex 非交互模式](https://learn.chatgpt.com/docs/non-interactive-mode) · [Claude Code 非交互模式](https://code.claude.com/docs/en/headless) · [OpenCode CLI](https://opencode.ai/docs/cli/commands/) · [OpenCode ACP](https://opencode.ai/docs/cli/acp/) · [Gemini CLI IDE](https://geminicli.com/docs/ide-integration/)

托管能力按产品表面单独比较，包括云执行、移动接力、远程控制与 PR 回传。这些路径受账号、平台或功能开关影响。 [Claude Code Remote Control](https://code.claude.com/docs/en/remote-control) · [Claude Code 云端](https://code.claude.com/docs/en/claude-code-on-the-web)
