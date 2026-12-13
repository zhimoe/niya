# Niya 0.8.0 缺陷与竞品对照

2026-12-09 检查提交 `8a43fce`。macOS ARM64、Nim 2.4.2 上的 `nimble test` 有 137 项通过。另用临时 Git 仓库、本地模拟模型、PTY 和子进程探针验证了下面三种异常。竞品对照采用本机 CLI 版本、帮助和官方资料，比较范围为工程工作流。远端同一提交的三平台 CI 结果见[验收范围](../../TODO.md#验证范围)。

## 缺陷与验收

| 优先级 | 操作与结果 | 修改位置与验收 |
| --- | --- | --- |
| P1 计划批准 | 新会话只做 `/review`，随后输入 `/plan approve`。模拟模型先收到带 5 个工具的评审请求，再收到带 8 个工具的执行请求；本次无文件改动。评审借用 Plan Mode，其中每次带文本的模型回复都会写入 `lastPlanText`。批准只检查文本非空，发给模型的是通用执行指令。 | 分开保存计划草案与评审结果，批准时绑定具体计划版本。仅做过评审时应无法批准；有草案时，插入评审后仍可批准原草案。 [评审与批准](../../src/niya/tui.nim) · [计划状态](../../src/niya/agent.nim) |
| P1 Shell 超时 | 给 `runProcessCapture` 设置 150 ms 超时。子进程关闭输出管道后继续运行 1 秒，约 1.05 秒后返回，`timedOut=false`。读取循环收到 EOF 后转入无期限的 `waitForExit()`。 | 将管道 EOF 和进程退出分别跟踪。进程仍活着时，继续处理超时和取消，分别验证超时标志、取消标志和子进程退出。 [进程捕获](../../src/niya/tools.nim) |
| P1 输出校验 | 让模拟模型返回 JSON 字符串 `"wrong"`。`-p --output-schema '{"type":"string","const":"ok"}'` 退出 0；将 `const` 改为 `"enum":["ok"]` 后退出 6。两种约束意图相同，CI 却得到相反的结果。 | 支持 `const`，并在调用模型前报告无法执行的校验关键字及位置。对照合法、非法输入，检查退出码、stdout 和结果文件。 [校验器](../../src/niya/jsonschema.nim) · [Headless 输出](../../src/niya/tui.nim) |
| P2 长日志内存 | 源码可见每个输出块都会追加到 `output`，Shell 在进程返回后才截断和保存完整日志。UI 折叠只改变展示。本次未测峰值 RSS。 | 运行中保留有界预览，超出后流式写文件。用持续增长的日志测峰值 RSS，核对完整日志、退出码和取消后的尾部输出。 [捕获与截断](../../src/niya/tools.nim) |

> **2026-12-13 修复记录（当前分支）**：计划草案现在单独带版本号记录，`/review` 期间不会覆盖草案，`/plan approve` 显式执行 `<approved-plan>` 中的内容。Shell 读取循环在管道 EOF 后继续检查超时和取消；`const` 已支持，无法执行的校验关键字会在调用模型前报错。模型前台 Shell 输出改为流式写入私有临时文件，并保留有界头尾预览。回归覆盖在 `tests/test_provider_agent.nim`、`tests/test_subagents.nim` 和 `tests/test_tools_skills_mcp.nim`。

## 四款 CLI 值得借鉴什么

| 本机版本 | 可参考的行为 | Niya 的起点与验收场景 |
| --- | --- | --- |
| Codex CLI 0.174.0 | 补丁工具可以描述多个文件的变更，独立的 `codex review` 可选未提交改动、基线分支或指定 commit。 [补丁实现](https://github.com/openai/codex/tree/main/codex-rs/apply-patch) · [命令文档](https://learn.chatgpt.com/docs/developer-commands?surface=cli) | `edit` 现在同时支持单文件多块和 `files` 跨文件整组修改：先对全部文件做匹配预检和权限确认，再逐个原子写入；任一写入失败会回滚本次已写文件。`preview=true` 可在不写文件的情况下返回整组 diff。`/review [base-ref]` 仍根据 diff 生成文本评审；下一步是把只读评审开放给 CI，输出路径、行号和严重度。 [编辑工具](../../src/niya/tools.nim) · [评审 diff](../../src/niya/workspace_diff.nim) |
| Claude Code 2.1.337 | 长命令可转后台，用户继续对话并稍后查看结果。 [交互文档](https://code.claude.com/docs/en/interactive-mode) | Niya 有后台子 Agent，模型的普通 Shell 调用会等待命令返回。先做会话内的任务列表、日志尾部、取消与退出码。验收时在后台跑测试，同时询问一个文件，随后取回失败用例。 [Shell](../../src/niya/tools.nim) · [子 Agent](../../src/niya/subagents.nim) |
| Google Antigravity CLI（agy）1.5.26 | 本机 `agy --help` 列出可重复的 `--add-dir` 和选择项目的 `--project`。 [产品文档](https://antigravity.google/docs/overview/) | 主会话以单个 cwd 为工作区，子 Agent 可从已提交的 HEAD 建 worktree。多目录的第一步是显式加入只读依赖仓库。验收时从前端仓读取兄弟仓的 API 定义，只改前端；核对文件工具、Shell 与审批显示的目录。 [路径策略](../../src/niya/trust.nim) · [worktree](../../src/niya/worktree.nim) |
| Pi 1.8.0 | `pi install/list/config/remove` 管理扩展资源和生效范围。 [包机制](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/packages.md) | Niya 能发现 skill、提示模板和子 Agent profile。可先支持声明式资源包，让团队在指定项目安装一套评审资源，查看来源与版本，再停用并验证其他项目仍照常运行。 [资源发现](../../src/niya/skills.nim) · [profiles](../../src/niya/subagent_profiles.nim) |

## 开发顺序

三项已有复现的 P1 已在当前分支修复；跨文件原子补丁和 worktree 审查后的合并/丢弃闭环也已交付。下一步是结构化评审的机器可读输出。多目录和团队资源包的先后可用固定的真实仓库任务决定，记录任务完成率、人工介入、意外改动与恢复结果。发布验证和其他待办见[路线图](../../TODO.md)。
