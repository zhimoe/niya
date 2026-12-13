# 浏览器、桌面与子 Agent 调研

## Ego Browser

在 macOS 的 Ego Browser CLI v2.2.1 上曾用 `ego-browser nodejs` 创建独立 TaskSpace，打开测试页，通过快照的元素引用点击，再回读页面状态并关闭 TaskSpace。多个 Node.js 进程可复用同一任务空间和标签。实测范围是独立 CLI。

Niya 已具备 Skills 和 stdio MCP 入口。可先用 Skill 调用本机安装的浏览器，再评估 MCP 结构化工具。验收应覆盖同一会话复用任务空间、用户接管后停止输入、截图与实际操作目标一致，以及结束时只关闭本次任务创建的页面。 [Niya Skills](../../src/niya/skills.nim) · [Niya MCP](../../src/niya/mcp.nim)

## 子 Agent、worktree 与回退

Codex CLI 的参考点是独立线程、并发上限和状态管理。子 Agent 继承父任务的沙箱与审批设置，启动、发送任务、等待和中断各有入口，启动时可选择继承的上下文。 [Codex 子 Agent 文档](https://learn.chatgpt.com/docs/agent-configuration/subagents?surface=cli) · [Codex 启动处理器](https://github.com/openai/codex/blob/main/codex-rs/core/src/tools/handlers/multi_agents_v2/spawn.rs)

oi 的事件树、文件快照、checkpoint 与子 Agent 相互关联。Niya 的设计取舍是把文件快照留在 Pi JSONL 外的 sidecar，使用独立子进程执行子任务，并将改变过的 worktree 留作审查。父会话可用 `/agents merge <id>` 把已提交的 worktree 变更以 `--no-ff` 合并回父仓库，或用 `/agents discard <id>` 丢弃；两者均先关闭保活 worker 并拒绝运行中任务、活跃轮次及 Plan Mode，合并还要求父仓库非 detached HEAD、worktree `HEAD` 仍指向该任务分支且双方没有未提交改动。父会话的回退和跨 worktree 的结果整合是各自的状态问题。 [oi 设计](https://github.com/egoist/oi/blob/main/DESIGN.md) · [oi 架构](https://github.com/egoist/oi/blob/main/docs/architecture.md) · [oi Rewind](https://github.com/egoist/oi/blob/main/docs/rewind.md) · [oi Sub-agents](https://github.com/egoist/oi/blob/main/docs/subagents.md) · [Niya 架构](../architecture/README.md#child-processes)

## Computer Use

既有调研对照了 Codex/Work 的应用级访问控制与 OpenAI API 的截图回传。macOS 桌面操作涉及系统录屏和辅助功能授权，Windows 还要处理可见桌面、前台焦点与显示缩放。在 API 路径中，调用方执行动作并按 `call_id` 回传观察结果。 [桌面 Computer Use](https://learn.chatgpt.com/docs/computer-use) · [Codex 应用访问配置](https://github.com/openai/codex/blob/main/codex-rs/config/src/computer_use.rs) · [OpenAI API 动作与截图协议](https://developers.openai.com/api/docs/guides/tools-computer-use)

Niya 可以用本地辅助进程或 MCP 接入指定窗口的截图和动作，把授权、取消和会话状态交给主运行时。Responses 适配器已有图片输入。若接入原生 Computer Use，仍需实现动作事件解析与截图回传。验收覆盖拒绝授权、窗口切换、高 DPI 坐标、截图与点击对应、取消后停止操作。 [Niya Provider 适配器](../../src/niya/provider.nim)

## pi-web-access MCP（网页检索与抓取）

pi-web-access 以 stdio MCP server 形式提供 `web_search`、`fetch_content`、`get_search_content` 和 `source_check`，Niya 无需改代码即可接入。用户级配置写入 `~/.pi/agent/mcp.json`（受信任项目的 `.pi/mcp.json` 使用同一结构）：

```json
{
  "mcpServers": {
    "pi-web-access": {
      "command": "npx",
      "args": ["-y", "pi-web-access"],
      "exposure": "direct",
      "timeout": 120
    }
  }
}
```

- 需要 Node.js ≥ 22.19。首次 `npx -y` 会下载包，`timeout` 是单次 JSON-RPC 请求的秒数，建议覆盖首次启动。
- Niya 会把工具名规范为 `mcp__pi_web_access__web_search` 等。真实 server 可能额外暴露 `web_enable`，验收按四个核心工具的超集判断。
- `exposure: "direct"` 让 schema 每轮直接声明；`deferred`/`codemode` 需要先通过 `tool_search` 激活。
- 启用 `--sandbox` 时，stdio MCP server 由 Seatbelt/bwrap 包装，网络被拒绝且 `$HOME` 被遮罩，`npx` 无法下载或运行。请使用默认的无沙箱运行，或改用 HTTP MCP endpoint。
- MCP 模式不包含 Pi 扩展的 curator、摘要和视频提示等能力。provider key 可放在 `~/.pi/agent/web-search.json`，也可通过 server 的 `env` 传入。
- 子 Agent 目前只继承内置工具（`effectiveTools` 会过滤 MCP），因此 web 工具仅在父会话可用。MCP 结果按 `tool:mcp__...` 的 untrusted 包装进入模型上下文。
- 验证：`./niya mcp list --json` 应显示 connected 和四个 direct 工具；`NIYA_LIVE_PI_WEB_ACCESS=1 python3 tests/check_pi_web_access.py "$PWD/niya"` 会真实拉起 npx 并抓取 `https://example.com`。

## 子 Agent 批量、steer 与提问

Niya 的 supervisor 补齐了 pi-subagents 的三种常用工作流：

- 批量启动：`spawn_agent` 的 `tasks` 数组一次启动多个 worker。任一任务非法、profile 不存在或并发槽位不足时整批不启动，并按 index 返回错误。
- 中途 steer：`send_agent` 的 `mode: "steer"` 向运行中的 worker 注入字面文本（不展开 `@file`/`/skill:`），只在工具轮次边界生效，不新增一次运行。`steersApplied` 和 `steer_ack` 用于确认投递；旧 run 代次的 steer 会被丢弃。
- 子→父提问：worker 的 `ask_parent` 发送 `question` 帧并阻塞；父模型通过 `wait_agent` 提前拿到问题，再用 `answer_agent` 回答。等待回答期间暂停 120 s 运行计时并按 `SubagentQuestionTimeoutSeconds`（默认 300 s）控制超时，超时或取消时发送 `question_closed` 通知父进程清理 `pendingQuestions`。

线协议和锁边界见[架构文档](../architecture/README.md#child-processes)。
