# Niya 文档

## 架构

- [Amber 终端配色](architecture/amber-theme.md)列出深浅两套主题的色值、界面用途和切换方式。
- [运行时与模块](architecture/README.md)记录入口、会话、文件回退、子 Agent 和客户端。
- [嵌入 SDK](architecture/sdk.md)、[Shell hooks](architecture/hooks.md)、[Goal Mode](architecture/goal-mode.md)和[工具输出与脱敏](architecture/transcript-safety.md)记录接口与边界。

## 踩坑与验收

- [TUI 滚动和渲染](lessons/tui-rendering.md)记录清屏重放、帧调度和触控板触底跳动的复现及回归数据。
- [ACP 编辑器验收](lessons/acp-acceptance.md)记录 Zed 的配置、实测结果和后续场景。
- [Windows 控制台](lessons/windows-console.md)和[发布验收](lessons/release-checks.md)记录原生终端、Shell、剪贴板和协议复测。
- [三平台构建验收](lessons/package-validation.md)记录 0.6.0 六个归档的源码、运行验证和 SHA-256 校验值。

## 竞品与技术调研

- [Niya 0.8.0 工程评估](research/niya-0.8-review.md)记录缺陷复现，以及 Claude Code、Codex CLI、Antigravity CLI 和 Pi 可借鉴的工作流。
- [2026-11-26 CLI Agent 对比](research/cli-agents.md)保留 Pi、Codex CLI、Claude Code、OpenCode 和 Gemini CLI 的早期对照。
- [3code](research/3code.md)记录模型请求恢复、长任务与沙箱的实现思路。
- [浏览器、桌面与子 Agent](research/agent-integrations.md)覆盖 Ego Browser、Codex、oi、Computer Use、pi-web-access MCP，以及子 Agent 批量、steer 和提问。
- [TUI 渲染实现](research/tui-rendering.md)对比 Ratatui、Bubble Tea、tcell、Pi 和 Ink。
- [Program Status Protocol（OSC 7501）](research/program-status.md)记录启用方式、状态映射和端到端验收方法。

[项目 README](../README.md)提供运行和使用说明。[当前状态与能力缺口](../TODO.md)集中记录当前验收范围和待办。
