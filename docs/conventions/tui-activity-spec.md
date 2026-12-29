# TUI Activity Display Specification (Mote & Ris)

> 面向 **Mote**（Go / Bubble Tea）与 **Ris**（Rust / Ratatui）的统一 TUI 活动呈现规范。  
> 综合对标 **Claude Code**、**OpenAI Codex CLI**、**Antigravity CLI (Agy)** 以及 Mote / Ris 现有实现，定义思考块、工具分类与合并、并行批次文案、以及 Subagents 展示的一套统一契约。

---

## 1. 设计原则

1. **过程折叠、结果前置（Outcome-first）**：默认折叠机械探索过程，保留高信息密度结果（失败、权限拒绝、Git 提交、文件编辑、子代理结论）。
2. **进行态给锚点、完成态做降噪**：运行中必须显示“正在做什么 + 活跃目标 + 长耗时心跳”，防止假死感；完成后收敛为单行摘要，去掉多余过程噪声。
3. **不丢状态、不跳动（Anti-Jitter）**：并行调用按声明顺序稳定占位；运行中计数单调不减；实时 hint 设置最小停留时间（500–700ms），避免高速调用时闪屏。
4. **失败永不隐藏**：任何 `Failed` / `Denied` 均须在折叠态直接可见（状态符号升格 + 1–2 行内联错误摘要），但**不得**粗暴撕裂同组成功项的归属关系。
5. **纯数据契约驱动 UI**：工具与内核只产出结构化元数据（类别、动作、目标、批次 ID、进度、指标），TUI 负责聚合与渲染，确保 CLI / TUI / Headless / History Replay 行为完全一致。
6. **每行单图标 + 严格 1-cell 安全符号集**：任一工具/活动行行首只放 **1 个状态图标**（禁止 `✓ ◈`、`✓ ✦` 这类双图标叠加）；所有行内对齐符号必须满足 **Unicode `EAW=N` 且非 Emoji**，彻底规避中文终端歧义宽度（`EAW=A`）与彩色 Emoji 回退导致的错位。

---

## 2. 行业对标与现状差距

| 维度 | Claude Code | Codex CLI | Agy | Mote 当前 | Ris 当前 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **思考块** | 独立折叠块，支持 `Ctrl+O` 切 transcript | 折叠思考摘要 | `Thought for Xs, <工具活动摘要>` | `✧/✦ Thought for Xs, <活动摘要> · <预览>` | `✻ Thinking · Xs · <预览>`（全局 `Ctrl+T`） |
| **工具分组** | 两层机制：`CollapsedReadSearchGroup`（跨消息）+ `GroupedToolUse`（同批次并行）；区分进行态现在分词与完成态过去式 | 强语义动词块：`Exploring`/`Explored`、`Ran`、`Edited`；支持 `collapse_turn_details` | 默认折叠工具组，`Ctrl+O` 展开 | 9 类 `ToolKind → toolCategory` 聚合（Explore / Edit / Command / Web / Git / Mcp / Agent / Standalone / SilentMeta） | 3 类合并 + `Other`（≥2 条粗暴合并成 `Ran N tools`） |
| **元工具处理** | `ToolSearch` / `Snip` 静默吸收（`isAbsorbedSilently`），不打断分组 | 计划/元工具独立投影 | 独立任务/产物视图 | `update_plan` 与成功的 `tool_search` 归入 `SilentMeta` 穿越分组 | `update_plan` / `mcp_search_tools` 会打断或进 `Other` |
| **Web / Git / MCP** | Git 提交/Push/PR 提炼至行首；MCP 按 server 名聚合（`Queried github 3 times`）；Web 独立清晰文案 | MCP/Shell 统一折叠展开 | 专用工具摘要与审批 | Web / Git / MCP 各自独立聚合桶与摘要文案 | `ToolPresentation` 有 `Fetch`/`Mcp`，但分组层未识别 |
| **并行工具** | 同批次自动聚合并显示活跃 hint；长 Bash ≥2s 显示 `(elapsed · N lines)`；单调计数防抖 | 并行读锁执行，统一归入 `Exploring` | 并发执行，状态聚合 | 按 `batchID` 追踪并行进度 `(done/total)` 与墙钟区间耗时 | 无并发批次概念；耗时为各调用累加值 |
| **Subagents** | 同批次并行子代理自动渲染为树形块（`├─`/`└─` + `⎿` 最新动作 + `N tool uses · Xk tokens`）；单子代理折叠保留最近 3 条 | 一等协作动词（`Spawned`/`Waited for`）+ 侧栏/工作区切换 + `/agents` 总览 + 来源审批跳转 | 主时间线折叠为单块 + `/agents` 面板 + `Alt+J` / `Ctrl+K` 快捷跳转审批 | 单子代理卡片与同批次树形块（`├─`/`└─` + 实时动作/工具计数）；状态栏有 `N sub` / `N agent?` 与 `/agents` | `task` 具备 `progress` 回传，但多个并行 `task` 会被 `Other` 合并成 `Ran 2 tools` 导致标题与进度丢失 |

---

## 3. 视觉符号与层级规范

### 3.1 统一安全 Glyph 表（全员 1-cell，无歧义宽度与 Emoji 回退）

| 语义 | 符号 | 码点 / EAW | 颜色角色 | 说明 |
| :--- | :--- | :--- | :--- | :--- |
| 思考（折叠） | `✧` | `U+2727` / `N` | `thought` / `muted` | 行首唯一图标；空心四角星，标识存在可展开的推理块 |
| 思考（展开） | `✦` | `U+2726` / `N` | `thought` / `muted` | 行首唯一图标；实心四角星，紧接下方 `│` 块 |
| 执行中（动画） | `⣾⣷⣯⣟⡿⢿⣻⣽` | 8 点盲文 / `N` | `accent` | 100ms 帧率 8 点盲文 spinner（空白点位沿外圈顺时针轮转，顺序严格固定为 `⣾ ⣷ ⣯ ⣟ ⡿ ⢿ ⣻ ⣽`；禁止用缺底行的 6 点盲文 `⠋..⠏` 以免重心偏高）；静态/非动画回退 `◌`（`U+25CC` / `N`） |
| 工具完成 | `✓` | `U+2713` / `N` | `success` | 全组或单条均成功 |
| 工具失败 | `✗` | `U+2717` / `N` | `error` | 单条失败，或组内存在失败项 |
| 工具被拒 / 跳过 | `⊘` | `U+2298` / `N` | `warning` | 权限拒绝、策略拦截、步骤跳过 |
| 警告 / 需人工介入 | `!` | `U+0021` / `N` | `warning` | 纯 ASCII，替代可能触发 Emoji 字体回退的 `⚠` |
| 取消 / 待办 | `·` 或 `-` | ASCII / `N` | `dim` / `muted` | 替代 `EAW=A` 的 `○`，保证全终端 1 列对齐 |
| 单行内联子提示 | `  ⎿  ` | `U+23BF` / `N` | `dim` | 正在执行的目标、子代理当前动作、错误首行 |
| 树形分支（并行子代理） | `  ├─ ` / `  └─ ` | Box Drawing | `dim` | 并行子代理列表项；其下动作行用 `  │  ⎿ ` / `     ⎿ ` |
| 块级展开内容 | `  │ ` | Box Drawing | `border` / `error` | 展开后的思考正文、工具输出、实时命令 tail、diff |

> **禁用清单与单图标约定**：
> - **禁止双图标叠加**：所有工具行、子代理行、技能行统一为 `  <1列状态符号> <粗体动词/名称>`，不得在 `✓` / spinner 右侧再叠第二个类别图标（例如统一写 `✓ Loaded skill · foo`、`✓ Subagent · Research auth`，不写 `✓ ✦` 或 `✓ ◈`），确保所有行左缘垂直齐平。
> - **禁止在对齐行使用歧义宽度/Emoji 符号**：避开 `◈`（`U+25C8`）、`◆`（`U+25C6`）、`●`（`U+25CF`）、`○`（`U+25CB`）、`▣`（`U+25A3`）等 `EAW=A` 字符（中文终端或开启歧义双倍宽时易绘成 2 列），以及 `⚠`（`U+26A0`）、`⚙`（`U+2699`）等可能触发 Emoji 宽体回退的字符。
> - **Ris 正文前缀冲突说明**：Ris 当前在助手正文首行使用蓝色加粗 `✦ `；思考行同步采用 `✧`/`✦` 时须保持 `MUTED` 非加粗以拉开层级，或将 Ris 正文前缀统一改为无前缀缩进（与 Mote 一致）。

### 3.2 空白行与视觉节奏

- 用户消息、最终助手回复之间保留 1 行空行；
- 思考块、工具活动组、过渡性中间说明之间保持紧凑（无多余空行），形成一条清晰的“执行过程块”；
- 每个可展开行右侧统一附加 `(Ctrl+O to expand)` / `(Ctrl+O to collapse)`（终端宽度不足时自动省略，不折行）。

---

## 4. 统一工具分类体系（Taxonomy）

将工具划分为 **9 个语义类别**，覆盖 Mote 与 Ris 的全部内置及扩展工具，按渲染行为分为 3 层：

- **可连续合并层（6 类）**：`Explore`、`Edit`、`Command`、`Web`、`Git`、`Mcp`
- **专属独立层（2 类）**：`Agent`、`Standalone`
- **静默吸收层（1 类）**：`SilentMeta`

### 4.0 两层抽象架构：`ToolKind`（协议层）→ `ToolCat`（TUI 聚合层）

借鉴 Ris 的设计，将**协议层展示类别（`ToolKind`）**与**TUI 聚合分组（`ToolCat`）**解耦：

- **协议层 `ToolKind`（10 种，稳定、可扩展、纯数据）**：`Read`、`Edit`、`Exec`、`Search`、`Fetch`、`Task`、`Skill`、`Plan`、`Mcp`、`Other`（Mote 在 `internal/protocol` 定义 `ClassifyToolKind` 统一映射）。
- **TUI 聚合层 `ToolCat`（9 种语义桶）**：消费 `ToolKind`（辅以少量精确工具名消歧，如 `web_search` 与 `mcp_search_tools`），决定折叠合并策略、文案与渲染形态。

> **Ris 现有 10 种 `ToolKind` → 9 种 `ToolCat` 精确映射与现存缺口修复**：
> - `Read` (`read`, `ls`) + `Search` (`grep`, `glob`) → **`Explore`**
> - `Edit` (`write`, `edit`) → **`Edit`**
> - `Exec` (`shell`, `shell_output`, `shell_kill`) → **`Command`**（修复当前 `shell_output`/`shell_kill` 掉入 `Other` 的问题）
> - `Fetch` (`web_fetch`) + `Search` 中的 `web_search` → **`Web`**（注意 `ris` 中 `web_search` 当前复用 `ToolKind::Search`，映射 `ToolCat` 时需显式归入 `Web`，或将 `ToolKind::Fetch` 演进为 `Web`）
> - `Task` (`task`) → **`Agent`**（修复并行多 `task` 掉入 `Other` 变成 `Ran N tools` 的问题）
> - `Mcp` (`mcp_list_resources`, `mcp_read_resource`, `mcp__<server>__<tool>`) → **`Mcp`**；其中 `mcp_search_tools` 为懒加载元工具 → **`SilentMeta`**
> - `Plan` (`update_plan`) → **`SilentMeta`**
> - `Skill` (`use_skill`) + `Other` (`ask_user` 等) → **`Standalone`**（单行保留原语义，不合并为笼统的 `Ran N tools`）

### 4.1 分类映射与文案规范

| 类别（`ToolCat`） | Mote 工具名 | Ris 工具名（18 内置 + MCP）与 `ToolKind` | 进行态文案（Active） | 完成态文案（Settled） | 预览提取规则（最多 2 项，超量加 `+N`） |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`Explore`** | `read_file`, `read`, `read_image`, `grep`, `glob`, `find`, `list_dir`, `list_directory` | `read`, `ls` (`Read`)；`grep`, `glob` (`Search`) | 单项：`Reading a.go…` / `Searching "foo"…`<br>多项：`Exploring…` 或 `Reading 2 files, searching 1 pattern…` | `Explored <N file(s)>, <N search(es)>, <N listing(s)> (<previews>) · <dur>` | 文件取 `basename` 并去重；`grep` 取 `"pattern"`；`glob`/`ls` 取模式或路径 |
| **`Edit`** | `write_file`, `write`, `edit_file`, `edit`, `apply_patch`, `delete_file`, `move_file` | `write`, `edit` (`Edit`) | 单项：`Editing render.go…`<br>多项：`Editing 3 files…` | `Edited <N file(s)> (<previews>) · <dur>`<br>（可选追加 `+18 -6`） | 去重文件名 `basename`；`apply_patch` 解析所有目标文件数而非把 `"3 files"` 当单文件 |
| **`Command`** | `run_command`, `bash`, `write_stdin`, `bash_output`, `kill_shell`, `shell` | `shell`, `shell_output`, `shell_kill` (`Exec`) | 单项：`Running command… (<cmd>)`<br>多项：`Running 3 commands…`（≥2s 追加 `· 4s · 32 lines` + 最多 4 行 `│` tail） | `Ran <N command(s)> (<previews>) · <dur>` | 命令首行截断至 44 列；后台任务显示 `job_id` |
| **`Web`** | `web_fetch`, `web_search`, `browser` | `web_fetch` (`Fetch`)；`web_search` (`Search`) | Fetch：`Fetching <host>…` / `Fetching 3 pages…`<br>Search：`Searching web… ("<query>")`<br>Browser：`Browsing web… (<action>)` | 仅 Fetch：`Fetched <N page(s)> (<hosts>) · <dur>`<br>仅 Search：`Searched web <N time(s)> ("<q>") · <dur>`<br>仅 Browser：`Browsed <N action(s)> (<targets>) · <dur>`<br>混合：`Browsed web · 1 search, 2 pages (<previews>) · <dur>` | `web_fetch` 提取 `host` + 末段短路径（如 `go.dev/doc`）；`web_search` 提取 `"query"`；`browser` 提取 `<action> <host/target>` |
| **`Git`** | `git_status`, `git_diff`, `git_log`, `git_commit` | （Ris 无内置 git 工具，走 `shell`；未来可扩展） | 只读：`Checking git…`<br>变更：`Committing changes…` | 只读：`Checked git (status, diff) · <dur>`<br>提交：`Committed <sha/msg> · <dur>`（**不与只读合并**，结果独立前置） | 只读列子命令名；提交展示短 SHA 或 commit 首行 |
| **`Mcp`** | MCP 工具（`mcp__*` / 插件标识）、`mcp_*` | `mcp_list_resources`, `mcp_read_resource`, `mcp__<server>__<tool>` (`Mcp`) | `Querying <server>… (<tool>)` | 同 server：`Queried <server> <N time(s)> (<tools>) · <dur>`<br>多 server：`Queried <s1>, <s2> (<N calls>) · <dur>` | 按 MCP server 名分组，预览显示去掉前缀后的短工具名 |
| **`Agent`** | `spawn_agent`, `wait_agent`, `send_agent`, `cancel_agent`, `list_agents`, `agent_changes`, `merge_agent`, `ask_parent`, `answer_agent` | `task` (`Task`) | 见第 6 节 Subagents 专属规范 | 见第 6 节 Subagents 专属规范 | **禁止掉入 `Other`** |
| **`Standalone`** | `load_skill`, `read_skill_resource`, `memory`, `ask_question`, `search_sessions`, `publish_artifact`, `codemode` | `use_skill` (`Skill`)；`ask_user` (`Other`) | 单行展示：`◌ <Verb/Name> · <detail>` | `load_skill`/`use_skill`：`✓ Loaded skill · <name>`<br>`memory`：`✓ Recalled/Saved/Deleted memory · <text>`<br>其余单条：`✓ <title> · <detail> · <dur>`；同工具连续 ≥2 条可折叠为 `✓ <Title> (<N calls>)` | 保留具体动词与对象，避免笼统的 `Ran N tools` |
| **`SilentMeta`** | `update_plan`, `update_steps`, `update_focus`, `tool_search` | `update_plan` (`Plan`)；`mcp_search_tools` (`Mcp`) | 不渲染独立行（`update_plan` 投影到固定步骤清单） | 折叠态隐藏，**不打断相邻工具分组**；仅在 `Ctrl+O` 展开/verbose 模式中显示 | 消除 `read → tool_search → read` 被切碎的问题 |

### 4.2 分组边界规则（Grouping Rules）

1. **连续同类合并**：同一 assistant turn 内或相邻工具段中，属于同一可合并类别（`Explore` / `Edit` / `Command` / `Web` / `Git-read` / `Mcp`）的调用合并为 1 行。
2. **静默穿越**：`SilentMeta` 工具位于两个同类别工具之间时，被静默吸收，**不切分分组**。
3. **跨助手文本切分**：若模型在两组工具之间输出了可见文本（非空 `AssistantMessage`），强制切分分组以保留时间线因果关系。
4. **失败不撕裂分组**：组内存在 `Failed` / `Denied` 项时，保持分组完整，将组头状态图标升格（存在 `Failed` 用 `✗`，仅 `Denied` 用 `⊘`），追加 `· N failed` / `· N denied`，并在组行下方直接渲染失败项的错误摘要行：
   ```text
     ✗ Fetched 3 pages (go.dev, pkg.go.dev +1) · 1 failed · 640ms  (Ctrl+O to expand)
       ⎿ ✗ web_fetch (private.local): blocked by egress policy
   ```

---

## 5. 并行工具（Parallel Batch）文案与交互规范

当模型在单次回复中同时发出多个可并行工具调用（`batch_id` 相同且数量 ≥ 2）时，遵循以下规则：

### 5.1 协议 / 数据前提

每个工具项（`entry` / `Item`）增加轻量字段（均向后兼容）：
- `batch_id`: 同一条 `AssistantMessage` 的 ID（或批次序号），用于识别同批次并行调用；
- `started_at_ms` / `finished_at_ms`: 用于计算并行组的真实**墙钟耗时（wall-clock duration）**，避免累加耗时误导用户。

### 5.2 运行中文案规则

| 场景 | 展示格式 | 示例 |
| :--- | :--- | :--- |
| **同类别并行（全部运行中）** | `<spin> <Verb> <Total> <noun>… (<p1>, <p2> +<rest>)` | `⣾ Fetching 4 pages… (go.dev, github.com +2)` |
| **同类别并行（部分完成）** | `<spin> <Verb> <Total> <noun> (<Done>/<Total> done) · <active_preview>` | `⣾ Exploring 5 files (2/5 done) · render.go, tui.go` |
| **并行长命令（任意运行 ≥ 2s）** | 行尾追加最慢命令的心跳，下方显示最新活跃命令 tail（≤ 4 行） | `⣾ Running 2 commands (0/2 done) · go test ./... (6s · 41 lines)`<br>`  │ ok  github.com/zhimoe/mote/internal/tools 1.2s` |
| **跨类别并行（同一 batch 含多类）** | 按类别各自成行，**保持该类别首次出现时的原始顺序**，不随谁先完成而上下跳动 | 行 1：`⣾ Reading 2 files… (tui.go, render.go)`<br>行 2：`⣾ Fetching 2 pages… (docs.rs, go.dev)` |

### 5.3 完成态与耗时计算

- **去噪**：全部完成后恢复标准完成态文案（如 `✓ Fetched 4 pages (go.dev, github.com +2) · 820ms`），不再保留 `(4/4 done)` 或 `in parallel`。
- **真实墙钟耗时**：
  - 若组内所有项均有 `started_at_ms` 和 `finished_at_ms`，组耗时 = `max(finished_at_ms) - min(started_at_ms)`；
  - 历史回放仅存单条 `duration_ms` 时，回退为：串行取 `sum(duration_ms)`，同 `batch_id` 并行取 `max(duration_ms)`。
- **反抖动（Anti-Jitter）**：
  - 运行中各桶计数保持单调递增（防止流式事件切换瞬间计数回退）；
  - 实时 `⎿` hint 变更实施 500–700ms 最小驻留窗口（最终完成时立即刷新，不延迟）。

---

## 6. Subagents（子代理）显示规范

采用 **Transcript 内联（树形/卡片） + 底部状态栏胶囊 + `/agents` 管理面板** 三层协同架构。

### 6.1 单个子代理（同步阻塞式 / 单个 `task`）

- **运行中**（主行显示角色、任务描述、实时遥测；第二行 `⎿` 显示子代理内部最近一条折叠动作）：
  ```text
    ⣾ Subagent · Research auth flow · 4 tools · 12.4k tok · 8s
      ⎿ Searching for 2 patterns, reading 3 files…
  ```
- **完成态**（默认折叠为 1 行，保留统计；`Ctrl+O` 展开 Prompt、子代理压缩轨迹与最终 Report）：
  ```text
    ✓ Subagent · Research auth flow · 6 tools · 18.2k tok · 14s  (Ctrl+O to expand)
  ```
- **失败 / 取消**：
  ```text
    ✗ Subagent · Research auth flow · failed after 5s  (Ctrl+O to expand)
      ⎿ context deadline exceeded
  ```

### 6.2 并行多个子代理（同 `batch_id` ≥ 2 个 `task` / `spawn_agent`）

借鉴 Claude Code `renderGroupedAgentToolUse` + `AgentProgressLine`，渲染为**统一树形面板**：

- **运行中**：
  ```text
    ⣾ Running 3 subagents (1/3 done) · 12s
      ├─ ✓ Explorer (Inspect router) · 5 tools · 8.1k tok
      │  ⎿ Done
      ├─ ⣾ Explorer (Inspect auth) · 3 tools · 6.4k tok
      │  ⎿ grep "RefreshToken" in internal/auth
      └─ ⣾ Reviewer (Audit egress policy) · 2 tools · 4.2k tok
         ⎿ Reading 2 files…
  ```
- **全部完成**：
  ```text
    ✓ 3 subagents finished · 14 tools · 24.5k tok · 18s  (Ctrl+O to expand)
      ├─ ✓ Explorer (Inspect router) · 5 tools · 8.1k tok · Done
      ├─ ✓ Explorer (Inspect auth) · 6 tools · 10.2k tok · Done
      └─ ✓ Reviewer (Audit egress policy) · 3 tools · 6.2k tok · Done
  ```
- **窄终端 / 超多子代理降级**（终端高度不足或子代理数 > 6）：
  - 运行中只展开正在执行或等待输入的子代理，已完成条目折叠为 `└─ +4 completed subagents (Ctrl+O to expand)`。
- **进度降噪规则**：子代理上报给父级的 `progress` 应当是**结构化快照**（`tool_count`、`tokens`、`current_action`），并在子代理内部连续读/搜时也做压缩（如 `Reading 3 files…`），避免单行高频跳字。

### 6.3 异步后台子代理（Mote 协作原语）

Mote 支持非阻塞 `spawn_agent` + `wait_agent` + `send_agent` + `merge_agent` 工作流，为各原语提供清晰动词（对标 Codex `collab`）：

| 原语 | 折叠态文案 |
| :--- | :--- |
| `spawn_agent`（后台单条） | `✓ Spawned <profile> #<short_id> · <title> (background · /agents)` |
| `spawn_agent`（同批多条后台） | `✓ Launched <N> background agents (/agents to manage)` + 树形列表（每行显示 `├─ <profile> #<id> · <title>`） |
| `wait_agent`（等待中） | `⣾ Waiting for <N> agent(s) (#a1b2, #c3d4) · 6s` |
| `wait_agent`（完成/超时） | `✓ Waited for <N> agent(s) · 2 completed` 或 `⊘ Wait timed out · #a1b2 still running` |
| `send_agent` / `cancel_agent` | `✓ Sent follow-up to #<id>` / `⊘ Cancelled agent #<id>` |
| `agent_changes` / `merge_agent` | `✓ Inspected changes from #<id>` / `✓ Merged changes from #<id> (<N> files)` |
| **子代理请求审批 / 提问** | 必须冒泡到主 TUI：`! Agent #<id> needs input · "<question>"`（状态栏同步标黄 `1 agent?`） |

### 6.4 状态栏与 `/agents` 总览

- **底部状态栏胶囊（StatusLine Badges）**：
  - 正常后台运行：`2 sub`（`info` 色）
  - 存在待回答问题或待审批：`1 agent?`（`warning` 色，优先显示）
- **`/agents` 面板**：统一列布局 `ID · Role · Status · Tools/Tokens · Elapsed · Title`，支持查看报告、追踪轨迹、回答提问、停止以及（Mote 独占）diff / merge / discard。

---

## 7. Thought 思考行活动汇总联动

思考行（`✧`/`✦ Thought for Xs, <activity_summary>`）的计数桶与第 4 节工具分类保持 **1:1 对齐**，避免 `web_fetch` / `mcp` / `subagent` 全部沦为模糊的 `ran N other tools`：

| 计数桶 | 对应工具类别 | 单数 / 复数文案 |
| :--- | :--- | :--- |
| `searches` | `Explore` 中的 `grep` | `searched for 1 pattern` / `searched for N patterns` |
| `reads` | `Explore` 中的 `read_file`/`read`/`read_image` | `read 1 file` / `read N files` |
| `listings` | `Explore` 中的 `glob`/`list_dir`/`ls`/`find` | `listed 1 directory` / `listed N directories` |
| `edits` | `Edit` | `edited 1 file` / `edited N files` |
| `shell` | `Command` | `ran 1 command` / `ran N commands` |
| `web` | `Web`（`web_fetch`/`web_search`/`browser`） | `checked 1 web source` / `checked N web sources`（或细分 `fetched N pages` / `searched web`） |
| `git` | `Git` | `checked git` / `committed changes` |
| `mcp` | `Mcp` | `queried 1 MCP tool` / `queried N MCP tools` |
| `agents` | `Agent`（`spawn_agent`/`task`） | `ran 1 subagent` / `ran N subagents` |
| `other` | `Standalone` 中未细分项 | `ran 1 other tool` / `ran N other tools` |
| *(忽略)* | `SilentMeta`（`update_plan`/`tool_search`） | 不计数 |
| `failed` | 任意失败项 | 末尾追加 ` · N failed` |

完整示例：
```text
  ✧ Thought for 4s, searched for 2 patterns, read 3 files, fetched 2 pages · Let me compare…  (Ctrl+O to expand)
```

---

## 8. 整轮卷叠（Turn Roll-up）与鼠标单击展开规范

为平衡长任务的信噪比（Codex 优势）与短/中任务的可审计性（Claude / Agy 优势），采用 **两级折叠 + 单击变蓝高亮展开**：

### 8.1 Turn 自动卷叠条件

当一个已完成 Turn 同时满足以下条件时，中间过程区（从该轮首条思考/工具到最终助手回复之前的所有思考、工具组、过渡性中间说明）自动卷叠为 **1 行 Turn 汇总**：

1. **已结束**：该 Turn 当前不在运行中，且已产出最终助手回复；
2. **非报错收尾**：该 Turn 不是以未恢复的错误条目结束；
3. **达到复杂度阈值**：过程区在组级折叠后的总渲染行数 **≥ 8 行**（`TURN_COLLAPSE_MIN_LINES = 8`）；
4. **未被用户手动展开**。

低于 8 行的常规轮次保持现有的组级摘要，不做额外嵌套。

### 8.2 Turn 汇总行格式与两级下钻

- **收起态（1 行，带结果摘要，不做纯耗时盲盒）**：
  ```text
    ✧ Worked for 1m 24s · searched for 2 patterns, read 6 files, edited 2 files, ran 3 commands   (click / Ctrl+O)
  ```
  - 若本轮过程存在失败项，末尾追加红色 `· N failed`；
  - 若无可用耗时（如历史回放），省略 `for ...`，显示 `✧ Worked · ...`。
- **第 1 次单击（展开为组级摘要层，标题行切为实心 `✦` + 蓝色 `accent` 高亮）**：
  ```text
    ✦ Worked for 1m 24s · searched for 2 patterns, read 6 files, edited 2 files, ran 3 commands   (click to collapse)
    │ ✧ Thought for 3s · Let me check refresh…
    │ ✓ Explored 4 files, 2 searches (auth.go, token.go +4) · 45ms
    │ ✓ Edited 2 files (auth.go, auth_test.go) · 18ms
    │ ...
  ```
- **第 2 次单击内部任意折叠行（思考行、工具组、子代理块）**：展开/收起该单组详情，展开态标题行同样高亮为蓝色 `accent`。

### 8.3 鼠标单击与划选复制不冲突规则

- **纯单击**（`MouseDown` 与 `MouseUp` 坐标一致、无拖拽）落在可折叠行上 → 切换对应 Turn / 思考行 / 工具组的展开态；
- **拖拽**（`anchor != head`）→ 维持原有文本划选与剪贴板复制行为，绝不误触折叠；
- **命中表与渲染同源**：每次渲染 `renderEntries` / `flat_transcript` 在产出每一行文本的同时写入对应行的 `ClickTarget`（使用稳定 ID 而非行号做展开状态 key），避免错位与漂移。
- **键盘联动**：`Ctrl+O` 优先切换最近一个可折叠 Turn 或工具/思考组；`/expand all` 两层全开，`/expand collapse` 两层全收。

---

## 9. 落地对照表（Mote & Ris）

### 8.1 Mote（Go）改造清单

| 模块 | 文件 | 落地状态与要点 |
| :--- | :--- | :--- |
| 思考图标与宽度守卫 | `internal/transport/tui/render.go`<br>`internal/transport/tui/glyph_guard_test.go` | **已落地**：`✧`/`✦` 思考图标、顺时针 8 点盲文 spinner，以及扫描全包字符串字面量的 `TestGlyphWidthInvariants` 单列宽度守卫 |
| 工具分类与分组 | `internal/protocol/tool_kind.go`<br>`internal/transport/tui/render.go` | **已落地**：`ToolKind` → 9 类 `toolCategory`（含 `Web`/`Git`/`Mcp`/`Agent`/`Standalone`/`SilentMeta`）、`SilentMeta` 穿越分组、组内失败升格与内联错误行、`apply_patch` 多文件路径解析 |
| 并行批次与墙钟耗时 | `internal/transport/tui/render.go`<br>`internal/transport/tui/tui.go`<br>`internal/transport/tui/session_view.go` | **已落地**：`batchID`、`startedAt`/`finishedAt` 区间并集墙钟耗时与并行 `(done/total)` 进度 |
| 思考活动计数与两级展开 | `internal/transport/tui/activity.go`<br>`internal/transport/tui/mouse.go` | **已落地**：`activityCounts` 全类别统计、Turn 级折叠摘要行与鼠标单击/拖拽分离命中表 |
| Subagent 树形与遥测 | `internal/transport/tui/render.go`<br>`internal/transport/tui/tui.go` | **已落地**：单子代理卡片、同批次树形块（`├─`/`└─`）、按 `subagent_id` 隔离的实时进度与 TTL 缓存状态栏徽标 |

### 8.2 Ris（Rust）改造清单

| 模块 | 文件 | 改动要点 |
| :--- | :--- | :--- |
| 思考图标与展开态 | `crates/ris-tui/src/render.rs` | `render_reasoning` 静态图标从 `✻` 对齐为 `✧`（折叠）/ `✦`（展开，muted）；补齐思考行关联活动摘要（可选） |
| 工具分类与分组 | `crates/ris-tui/src/render.rs` | 扩展 `ToolCat` 为 `Explore`/`Edit`/`Command`/`Web`/`Git`/`Mcp`/`Agent`/`Standalone`/`SilentMeta`（优先读 `ToolPresentation.kind` 而非硬编码工具名）；**修复 `ToolKind::Task` 落入 `Other` 被吞掉成 `Ran 2 tools` 的问题**；去掉行内双图标叠加（单行仅保留行首状态符号） |
| 并行批次与墙钟耗时 | `crates/ris-wire/src/item.rs`<br>`crates/ris-core/src/turn.rs`<br>`crates/ris-tui/src/render.rs` | `ItemKind::ToolCall` 可选携带 `batch_id` 与 `started_at_ms`；`render_tool_group` 展示并行进度与墙钟耗时 |
| Subagent 树形与遥测 | `crates/ris-core/src/turn.rs`<br>`crates/ris-core/src/tools/misc.rs`<br>`crates/ris-tui/src/render.rs` | `run_subagent` 的 `progress` 升级为结构化遥测（或约定格式：`tool_count` / `tokens` / `last_action`）；同批次 ≥2 个 `ToolKind::Task` 渲染为 `├─`/`└─` + `⎿` 树形块；底部状态栏补充活跃子代理 badge |

### 8.3 推荐实施节奏

- **Phase 1（低风险、立即可见收益）**：扩展 `Web` / `Git` / `Mcp` / `SilentMeta` 分类、修复 `ris` 中并行 `Task` 被吞的问题、同步升级 `activityCounts` 与思考图标。
- **Phase 2（并行体验升级）**：引入 `batch_id` 与墙钟耗时计算、运行中 `(done/total)` 进度文案、失败项组内联显示、500–700ms 实时 hint 防抖。
- **Phase 3（Subagent 一等公民视图）**：透出子代理 `tool_count` / `tokens` / `last_action` 实时进度，落地单子代理卡片与并行子代理树形块。
