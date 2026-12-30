# 未完成事项

已支持的操作见[前端能力对照](architecture/interfaces.md)。这里区分已知问题、待验证场景和候选功能。候选项没有承诺发布版本。

## 已知问题

- **Windows 多行粘贴健壮性**：`terminal_io.nim` 的 `takeConsolePaste` 要求剪贴板文本在单次 `PeekConsoleInputW` 完整就绪，且未处理 `wRepeatCount > 1` 或穿插鼠标/焦点事件，大段分包粘贴可能退化为逐行回车提交。
- **多文件 `edit` 审批体验**：对 `.env`/`.git` 与 `ask` 规则的审批发生在 `beginFileMutation` 阶段（早于 `oldText` 匹配预检且无 diff 预览）。
- **HTTP 异步循环与连接加固**：`serve.nim` 的 `GET /v1/models` 与 `GET /v1/providers` 在异步循环内执行同步配置与 `!command` 调用，且 `asynchttpserver` 缺少连接数上限与读超时（Slowloris）保护。
- **Profile `output_schema` 预检失败放行**：`subagent_profiles.nim` 对非法或含不支持关键字的 profile `output_schema` 仅记启动诊断并清空 schema，运行期无校验。

## 验证缺口

- 按[发布清单](lessons/release-checks.md)记录候选提交的三平台 CI、Linux 原生 bwrap、Windows CMD 与 Windows Terminal 的 IME、剪贴板和退出恢复，以及 Zed / Neovim 的 ACP 交互结果。
- 覆盖跨端长会话恢复、端点断流、活动折叠与回放。分别测试主动拒绝与中断审批，恢复后不应把中断记为持久拒绝。
- [审计整改记录](lessons/repo-audit-2026-12-29-results.md)中仍需专项验证的场景包括线程创建失败、长期文件描述符占用、LSP 日志洪峰和极限内存压力。

## 候选功能

- **CI 结构化代码评审**：支持选择基线或 commit，输出包含文件路径、行号、严重度与修复建议的机器可读 JSON 评审结果。
- **可锁版本团队资源包**：目前支持 `--add-dir` / `additionalDirs` / `/add-dir` 多根工作区与跨工作区会话搜索，尚未实现锁定版本的团队 Skills / Profiles / MCP 资源包与归档管理。
- **TUI 交互补全**：键盘选区复制、通用键位定制、逐请求用量归因、模型目录在线刷新。
- **JS/TS 进程内扩展运行时**：可评估通过 NimoJS（QuickJS-NG 静态嵌入）补齐 Pi 风格的 JS/TS 插件生态与 CodeMode 沙箱编排。
- **浏览器与桌面操作**：`agent-browser` 的环境注入、Chrome/Edge 发现、登录 profile 与 CDP 连接管理已实现（见[浏览器控制与 agent-browser 访问](research/agent-integrations.md#浏览器控制与-agent-browser-访问)）；尚待接入 Ego Browser TaskSpace 等自带运行时的浏览器，以及 Responses 原生 Computer Use 动作事件与截图回传协议。
- **终端状态**：评估多路复用器透传、MCP OAuth 等待状态和后台子 Agent 子记录。见 [OSC 7501](research/program-status.md)。
- **Homebrew**：如启用 tap，需要建立 formula、校验发布资产摘要并接入版本更新。在此之前使用[现有安装方式](../README.md#install-a-prebuilt-release)。

## 架构维护

继续按协议拆分 Provider 适配器，缩小跨线程回调的 `cast(gcsafe)` 范围，并验证 HTTP、RPC 和 TUI 的状态所有权。跟踪终端面板对运行时的间接依赖。
