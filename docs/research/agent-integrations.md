# 浏览器、桌面与子 Agent 调研

## Ego Browser

在 macOS 的 Ego Browser CLI v2.2.1 上曾用 `ego-browser nodejs` 创建独立 TaskSpace，打开测试页，通过快照的元素引用点击，再回读页面状态并关闭 TaskSpace。多个 Node.js 进程可复用同一任务空间和标签。实测范围是独立 CLI。

Niya 已具备 Skills 和 stdio MCP 入口。可先用 Skill 调用本机安装的浏览器，再评估 MCP 结构化工具。验收应覆盖同一会话复用任务空间、用户接管后停止输入、截图与实际操作目标一致，以及结束时只关闭本次任务创建的页面。 [Niya Skills](../../src/niya/skills.nim) · [Niya MCP](../../src/niya/mcp.nim)

## 子 Agent、worktree 与回退

Codex CLI 的参考点是独立线程、并发上限和状态管理。子 Agent 继承父任务的沙箱与审批设置，启动、发送任务、等待和中断各有入口，启动时可选择继承的上下文。 [Codex 子 Agent 文档](https://learn.chatgpt.com/docs/agent-configuration/subagents?surface=cli) · [Codex 启动处理器](https://github.com/openai/codex/blob/main/codex-rs/core/src/tools/handlers/multi_agents_v2/spawn.rs)

oi 的事件树、文件快照、checkpoint 与子 Agent 相互关联。Niya 的设计取舍是把文件快照留在 Pi JSONL 外的 sidecar，使用独立子进程执行子任务，并将改变过的 worktree 留作审查。父会话的回退和跨 worktree 的结果整合是各自的状态问题。 [oi 设计](https://github.com/egoist/oi/blob/main/DESIGN.md) · [oi 架构](https://github.com/egoist/oi/blob/main/docs/architecture.md) · [oi Rewind](https://github.com/egoist/oi/blob/main/docs/rewind.md) · [oi Sub-agents](https://github.com/egoist/oi/blob/main/docs/subagents.md) · [Niya 架构](../architecture/README.md#child-processes)

## Computer Use

既有调研对照了 Codex/Work 的应用级访问控制与 OpenAI API 的截图回传。macOS 桌面操作涉及系统录屏和辅助功能授权，Windows 还要处理可见桌面、前台焦点与显示缩放。在 API 路径中，调用方执行动作并按 `call_id` 回传观察结果。 [桌面 Computer Use](https://learn.chatgpt.com/docs/computer-use) · [Codex 应用访问配置](https://github.com/openai/codex/blob/main/codex-rs/config/src/computer_use.rs) · [OpenAI API 动作与截图协议](https://developers.openai.com/api/docs/guides/tools-computer-use)

Niya 可以用本地辅助进程或 MCP 接入指定窗口的截图和动作，把授权、取消和会话状态交给主运行时。Responses 适配器已有图片输入。若接入原生 Computer Use，仍需实现动作事件解析与截图回传。验收覆盖拒绝授权、窗口切换、高 DPI 坐标、截图与点击对应、取消后停止操作。 [Niya Provider 适配器](../../src/niya/provider.nim)
