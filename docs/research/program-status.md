# Niya 的 Program Status Protocol（OSC 7501）

Niya 支持开放终端协议 Program Status Protocol（OSC 7501，由 Rex 提出），全屏与 `--no-alt-screen` 均可用。在已探测的直连终端窗格（当前通过 `REX_BLOCK` 自动识别 Rex）中默认开启；其他兼容终端用 `NIYA_PROGRAM_STATUS=1 niya` 开启，需要关闭时用 `NIYA_PROGRAM_STATUS=0 niya`。兼容终端自行决定如何在标签页和会话选择器上显示状态，审批、回答和输入凭据继续在 Niya 内完成。[Program Status 协议规范（Rex 0.4）](https://www.superlogical.com/rex/docs/build/program-status)

## 状态映射

| Niya 生命周期 | OSC 7501 |
| --- | --- |
| 交互会话就绪，或用户取消任务 | `idle` |
| 开始 agent 轮次，执行 `!` 或 `!!`，或解决交互等待后继续 | `working` |
| 等待工具审批 | `blocked`，`kind=permission` |
| 等待 `ask_question` 回答 | `blocked`，`kind=question` |
| `/login` 等待输入凭据 | `blocked`，`kind=auth` |
| 轮次、shell 命令或凭据保存成功 | `done` |
| 工作最终失败或达到用量、输出、时间等限制 | `error` |

整个 run 可能包含多个模型回合和工具调用。`done` 和 `error` 由最终结果决定，用户开始新任务时才用下一条状态替换。普通 `/quit` 保留最后的终态，终端按自己的规则消除提示。根记录始终携带 `app=niya`，相同状态去重。上报只携带 Niya 内置的状态文案，审批细节、命令、路径、模型输出和凭据留在原有交互界面。[协议状态和记录寿命](https://www.superlogical.com/rex/docs/build/program-status#states)

## 实现与兼容性

[`program_status.nim`](../../src/niya/program_status.nim) 在 stdin 和 stdout 都是交互式 TTY 且 stdout 支持 ANSI 时启用。Rex 自动启用依赖它注入的 `REX_BLOCK`，并检查是否在 tmux 或 screen 内部。Niya 直接发送基本状态，省略可选能力查询。输出沿主线程独立写入并立即刷新，状态更新位于同步绘制帧之外。`-p`、JSON、RPC、ACP、HTTP 和 SDK 保持原有输出契约。[Rex CLI 环境](https://www.superlogical.com/rex/docs/automate/cli) · [能力查询](https://www.superlogical.com/rex/docs/build/program-status#feature-detection)

[`tui.nim`](../../src/niya/tui.nim) 中，全屏从 `TurnRunner` 获取最终回复，行内从 `runPrompt` 获取最终回复。两条路径共用审批和提问回调中的等待上报。Herdr 继续走独立状态出口。[后台轮次结果](../../src/niya/turn_runner.nim)

tmux 3.8 的本地传输探针中，外层 PTY 只有在启用 `allow-passthrough` 且使用 tmux DCS 封装时收到 OSC。当前优先支持终端直连。后续可以在独立改动中实现多路复用器透传、MCP OAuth 等待和后台子 Agent 记录。[tmux 透传说明](https://man.openbsd.org/tmux#allow-passthrough) · [协议的子记录](https://www.superlogical.com/rex/docs/build/program-status#records-and-ids)

## Rex 验收

[验收脚本](../../tests/check_rex_program_status.py)启动一台独立的本地 Rex 服务和一个模拟模型，把实际 Niya 二进制运行在 Rex 的终端窗格里。脚本核对 `program_status_changed` 的事件顺序和退出后保留的记录，覆盖两种界面以及关闭上报和 JSON 输出的场景。

```sh
nim c -d:release -o:niya src/niya.nim
python3 tests/check_rex_program_status.py "$PWD/niya" \
  "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
```
