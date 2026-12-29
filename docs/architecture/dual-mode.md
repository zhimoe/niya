# Niya 双模运行与迁移

同一个可执行文件提供交互和无界面两种运行方式。直接启动的 TUI 在本地执行工具。HTTP 服务由宿主独立启动和管理。`niya connect` 只负责终端交互，工具和模型均由服务端运行。两者可使用同一配置目录和会话库，同一会话只能由一个写入者持有。切换前关闭原会话。

## 从旧版迁移

1. 用户目录按 `--agent-dir`、`NIYA_AGENT_DIR`、`~/.niya/agent` 的顺序选取。Windows 默认使用 `%USERPROFILE%\.niya\agent`。不再读取 `PI_CODING_AGENT_DIR` 或 `PI_CODING_AGENT_SESSION_DIR`。子进程上下文使用 `NIYA_CWD`、`NIYA_MODEL`、`NIYA_SESSION_ID`。
2. 旧目录保持原样。重新登录，检查并按需迁移用户级 `settings.json`、`models.json`、`mcp.json`、`skills/`、`prompts/`、`agents/` 和浏览器程序。检查其中的命令、绝对路径和环境变量引用。不要批量继承旧的项目授权。
3. 项目配置从 `.pi/` 迁至 `.niya/`。重新确认信任后才会加载项目设置，包括 `sessionDir`。共享的 `.agents/skills` 仍遵循信任检查。保护旧凭据路径的规则继续生效。
4. 会话目录依次使用 `--session-dir`（支持该参数的入口）、`NIYA_SESSION_DIR`、有效设置中的 `sessionDir`、用户目录下的 `sessions/`。在所有写入者退出后，按工作区复制所需会话桶，保留 JSONL 及其同名侧车目录和文件。用 `niya -c` 验证历史，执行回退前检查快照。原有 v3 树格式保留，会话分支、文件快照和目标状态无需转换。

## 登录与诊断

```sh
niya login
niya auth login deepseek --model deepseek-chat --thinking high
niya auth status deepseek --json
niya doctor --json
```

交互式登录可按序号或 ID 选择提供商。只提供密钥时保留原默认模型。指定 `--model` 同时保存提供商和默认模型。`status` 与 `check` 检查本地凭据能否解析，不向厂商验证额度或有效期。TUI 中使用 `/login`、`/model`、`/logout`。注销只移除本地存储，环境变量或模型配置仍可能提供密钥。

自动化可用 `niya auth login example --api-key-stdin < /secure/key`。只读一行，按字面处理 `!` 和 `$`。交互录入和显式 `--api-key` 保留配置表达式语义。避免把真实密钥写入命令历史。遇到损坏的 auth.json 先备份修复，登录和注销均拒绝覆盖。

新建兼容 OpenAI Chat Completions 的端点可用 `niya login local --base-url http://127.0.0.1:8080/v1 --model coder`。只接受新提供商 ID，非回环地址要求 HTTPS。修改已有端点请检查用户级 models.json。端点、凭据、模型默认值分别原子写入，跨文件没有事务，失败时先检查已保存的文件。

## 无界面运行

| 客户端 | 启动方式 | 生命周期 |
| --- | --- | --- |
| 一次性脚本 | `niya -p "检查当前改动"` 或 `niya --mode json "检查当前改动"` | 消费退出码及最终事件 |
| 本地宿主 | `niya rpc`，兼容 `niya --mode rpc` | stdin/stdout 按行传 JSON |
| 编辑器 | `niya acp`，兼容 `niya --acp` | 协商 v1/v2，恢复使用完整 sessionId 和匹配 cwd |
| 服务宿主 | `niya serve --workspace "$PWD" --port 0 --print-ready` | 读取启动行，维护独立会话和 SSE 连接 |

默认监听回环。宿主应私密保存启动行中的随机令牌，或显式提供 `--token-file`。服务启动前消费环境变量 `NIYA_HTTP_TOKEN`，避免工具继承。健康检查 `GET /v1/health` 可匿名访问。其他请求使用 Bearer 鉴权，按 [宿主 API](desktop-host-api.md) 获取能力、创建会话、订阅事件和响应审批。SSE 断线后传 Last-Event-ID，重连时同步待处理对话框。搜索即使指定 all=true 也只返回 workspace 和显式 --add-dir 范围内的记录。服务使用明文 HTTP，远程访问需要可信网络和 TLS 终止。

一个实例应服务一个信任域。工作区筛选限制会话发现，文件工具审批与进程隔离另外配置。默认权限 auto、进程沙箱 off。需要隔离时显式指定 `--sandbox read-only` 或 `--sandbox workspace-write` 并验证系统支持。stdio MCP、Hooks 与 Shell 受进程沙箱约束。HTTP MCP 使用宿主网络。用 `niya mcp list --json` 检查服务，OAuth 使用 `niya mcp login <name>`。重复分页游标终止发现，避免同页重复返回。

## 连接远端工作区

```sh
# 在服务器上启动。令牌文件由用户准备，建议仅所有者可读。
niya serve --workspace "$PWD" --token-file "$HOME/.niya/server-token" --port 4096

# 在客户端连接本机服务或 SSH 端口转发。密钥也可通过 NIYA_HTTP_TOKEN 提供。
niya connect http://127.0.0.1:4096 --token-file "$HOME/.niya/server-token"
niya connect http://127.0.0.1:4096 --list
niya connect http://127.0.0.1:4096 --session SESSION_ID
niya connect http://127.0.0.1:4096 -p "总结当前变更" --json
niya connect http://127.0.0.1:4096 -p "分析截图" --image ./screen.png
```

以上未写 --token-file 的示例使用 NIYA_HTTP_TOKEN。客户端只向显式指定的服务地址发送令牌，禁止跳转。回环外必须使用 HTTPS。服务端的审批应答只接受回环来源，跨机器操作建议使用 SSH 端口转发。只连接可信服务，远端返回的模型内容、工具输出和路径都来自该服务。

- 不指定 ID 时创建会话。指定 ID 时优先附着到打开的会话，否则按工作区重新打开。用 --cwd 指定服务端目录。--list 查询当前工作区历史。打印模式会尝试关闭自己打开且已空闲的会话，附着到已有会话则保留。TUI 退出或 /detach 后服务继续运行并占用会话槽；用 /close 关闭空闲会话。
- 远端输入不会执行客户端 Shell 或展开本地 @file。--image 明确选择要发送的本地图片，可重复指定，包含 Base64 的整个请求限 8 MiB。通过管道输入时读取提示文本。-p 默认只打印最终回答，--json 输出事件。无人值守时拒绝权限请求、取消问题，避免自动授权。
- 在全屏界面按 Esc 中断，输入新提示可插话，/followup 排队。/status、/stats、/goal、/plan、/btw、/diff、/tree、/search、/model、/thinking、/mode、/agents、/tasks 和 /resources 提供对应操作。/tasks 和 /agents 目前只显示列表。行内降级模式在生成期间通过 Ctrl+C 中断。
- /goal --cycles 3 --budget 1 --verify "nimble test" 修复失败测试 会在服务端设置目标并启动第一轮。/plan <任务> 开启只读规划，/plan show 检查草稿，/plan approve 提交已批准计划。直接调用 HTTP 设置目标或批准计划时，宿主负责提交第一条提示。
- 客户端从快照开始，按游标拉取增量。读请求遇到网络错误最多重试两次，写操作不会盲重放。历史截断时重新同步。断开后保留会话 ID，用 --session 恢复。若提交时连接丢失，先检查历史再决定是否重发。

## 权限规则

用户级 settings.json 示例：

```json
{
  "permissions": {
    "ask": ["bash(git push*)", "mcp(mcp__github__*)"],
    "deny": ["mcp__github__delete_repository", "mcp(read_mcp_resource)"]
  }
}
```

MCP 按注册后的工具名匹配。精确名称和 mcp(...) 通配规则共同参与判定，deny 优先于 ask，ask 优先于 allow。资源读取和列举的别名使用相同限制。审批仅针对本次调用，延迟加载后同样检查。规则约束工具调用，不能阻止已配置的 stdio 服务启动。需要禁用时使用 `--no-mcp` 或禁用对应服务。

文件工具修改 .niya 元数据需要独立审批。macOS workspace-write 在工作区授权后禁止写入根目录下的 .niya。Linux 对已存在的非符号链接配置目录追加只读挂载。目录尚不存在时，Linux 的挂载规则无法预先覆盖该路径。Shell 命令分类只用于判断是否请求审批，不能替代系统隔离。

## 与 Mote 的能力对照

对照基线为 Mote `e9702c1`。表中“覆盖”表示有对应的使用流程和回归入口，未做相同模型、任务集和预算下的成功率比较。

| 工作流程 | Niya 覆盖与差异 | 验证入口 |
| --- | --- | --- |
| 本地和远程终端 | 本地直接运行或连接 HTTP 服务，支持恢复、插话、审批和取消。远端使用游标读取，外部宿主也可用 SSE。没有 WebSocket 与 Web Terminal | check_connect.py、check_http.py |
| 登录与 MCP | 提供商 API Key 录入、模型选择、MCP OAuth、分页与动态工具刷新。提供商登录与 MCP OAuth 分开验收，不能用本地凭据解析推断在线登录成功 | check_independent_home.py、test_cli_e2e.nim、test_tools_skills_mcp.nim |
| 长任务 | Goal、预算、验证命令、计划审批、工具循环检测、上下文恢复和文件回退。断流时避免重放已开始输出的回合 | check_goal_hooks.py、test_provider_agent.nim、check_tui_rewind.py |
| 编辑器与宿主 | ACP v1/v2、RPC、HTTP、Nim SDK。未提供 Mote 同类 Go、Python 和 TypeScript SDK | check_acp.py、check_http.py、test_sdk.nim |
| 运行环境 | 浏览器环境、持久后台任务、隔离 worktree。未提供 Mote 托管文档环境、MoeJS 或 codemode | check_browser.py、check_cross_process_tasks.py、check_subagent_advanced.py |
| 安全与终端 | macOS Seatbelt、Linux bwrap、显式 deny、工作区检查。Windows 控制台适配与 OS 沙箱是独立能力。TUI 活动规范从 Mote 原文复制 | test_config_trust.nim、check_tui_scroll.py、check_windows_console.py |

扩展工作区只能由用户配置 `additionalDirs`、启动参数 `--add-dir` 或本地交互命令 `/add-dir` 授权。项目设置不能扩大边界。文件系统根、用户主目录及其上级、包含 Agent 配置的目录均不能作为额外工作区。需要同时打开多个项目时逐一添加项目目录。

## Mote 历史与验收依据

| Mote 提交 | 对 Niya 的约束 | 验证入口 |
| --- | --- | --- |
| e9702c1 | OpenAI Completions 和 Anthropic SSE 必须收到结束标志或停止原因。无输出断流且允许重试时最多重试一次，已有可见增量或工具调用时直接报错 | test_provider_agent.nim |
| 527743e、bf7aeba | 沙箱可写临时目录和工具链缓存需实测。保留敏感路径检查，诊断输出不显示代理 URL 或豁免列表 | test_config_trust.nim、doctor |
| 6ed0c8e | 审批项先登记后推送，防止即时回答丢失。Niya 的 waitDialog 在同一锁内完成两步 | check_http.py |
| 2b0caff | MCP 发现处理翻页、动态列表更新和 OAuth，不让循环游标消耗全部请求预算 | test_tools_skills_mcp.nim、test_cli_e2e.nim |
| f94a74f、62aed3d | 两级折叠保留子项状态，按声明顺序展示并发进度，同组失败不被后续成功覆盖 | test_mote_ris_alignment.nim、test_tui_markdown_rpc.nim |
| 3b6ee98、ae1ee40 | 活动符号、排队提示、历史多行与输入区稳定性分别验收 | [活动规范](../conventions/tui-activity-spec.md)、check_tui_scroll.py |
| 39664e0 | 区分用户拒绝与被中断的审批，跨端恢复时不得重放为持久拒绝 | 发布前补齐各协议中断场景 |

发布 1.0 前还需核验 Linux 原生沙箱、Windows 原生控制台、跨端长会话恢复、端点故障注入、活动折叠与回放，并按[发布清单](../lessons/release-checks.md)验收。Mote 的 WebSocket、Web Terminal、网关及多语言 SDK 不属于当前 HTTP/SSE 接口承诺。
