# Niya 文档

[安装与首次运行](../README.md#quick-start) · [开发与测试](../AGENTS.md) · [未完成事项](missing-features.md)

## 架构与开发约定

- [双模运行与迁移](architecture/dual-mode.md)说明配置目录、服务端所有权和远端连接。[前端能力对照](architecture/interfaces.md)按操作列出各入口。
- [运行时与模块](architecture/README.md)记录入口、会话、文件回退、子 Agent、权限边界和客户端。
- [TUI 渲染约定](conventions/tui-rendering.md)记录全屏帧差量、视口滚动、SGR 鼠标输入、宽字符/ANSI 处理与闪烁回归验收。
- [活动呈现参考](conventions/tui-activity-spec.md)保留 Mote / Ris 设计对照，Niya 的行为以渲染约定与测试为准。
- [Amber 终端配色](architecture/amber-theme.md)列出深浅两套主题的色值、界面用途和切换方式。
- [嵌入 SDK](architecture/sdk.md)、[Shell hooks](architecture/hooks.md)、[Goal Mode](architecture/goal-mode.md)、[工具输出与脱敏](architecture/transcript-safety.md)和[桌面宿主 API v1](architecture/desktop-host-api.md)记录接口与安全边界。

## 踩坑与验收

- [运行时与安全历史缺陷](lessons/runtime-defects.md)沉淀 v0.8 系列并发、安全、工作树、压缩、流式溢出与协议类缺陷的根因及不变量。
- [TUI 滚动和渲染](lessons/tui-rendering.md)记录清屏重放、帧调度、真彩色 SGR 误判和触控板触底跳动的复现及回归数据。
- [Windows 控制台](lessons/windows-console.md)和[发布验收](lessons/release-checks.md)记录原生终端、隐藏输入、Shell、剪贴板和协议复测。
- [2026-12-29 审计整改](lessons/repo-audit-2026-12-29-results.md)记录修复依据、回归范围和验证限制。

## 技术调研与集成

- [浏览器、桌面与子 Agent](research/agent-integrations.md)覆盖 Ego Browser、Codex、oi、Computer Use、pi-web-access MCP，以及子 Agent 批量、steer 和提问。
- [TUI 渲染实现](research/tui-rendering.md)对比 Ratatui、Bubble Tea、tcell、Pi 和 Ink。
- [Program Status Protocol（OSC 7501）](research/program-status.md)记录启用方式、状态映射和端到端验收方法。
