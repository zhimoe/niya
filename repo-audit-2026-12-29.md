# Niya 全仓工程审计报告（2026-12-29）

> 本文是修复前的历史快照。请按编号查阅[整改结果](docs/lessons/repo-audit-2026-12-29-results.md)，当前待办见[未完成事项](docs/missing-features.md)。

> 审计模式：**只读审计（未修改任何既有源码/配置/测试）**。基于 `HEAD = 3025932` 及当前工作区磁盘状态（含未提交的 39 个修改文件与 5 个未跟踪文件：`src/niya/remote.nim`、`tests/check_connect.py`、`tests/check_independent_home.py`、`docs/architecture/dual-mode.md`、`docs/conventions/tui-activity-spec.md`）。

## 系统核心架构与边界（3 句话复述）

1. Niya 是基于 Nim（`--mm:yrc --threads:on -d:ssl`）构建的终端 Coding Agent 平台，以单进程 `AgentRuntime`（`agent.nim`、`provider.nim`、`tools.nim`、`session.nim`）为核心引擎，统一承载 CLI/全屏 TUI（`tui.nim`、`viewport.nim`、`terminal_io.nim`）、远端附着客户端（`remote.nim`）、stdio RPC（`rpc.nim`）、ACP v1/v2（`acp.nim`）、本地 HTTP/SSE 服务（`serve.nim`）及嵌入式 Nim SDK（`sdk.nim`）六类入口。
2. 安全边界由配置作用域隔离（`config.nim`）、工作区路径与命令审批策略（`trust.nim`）、OS 进程沙箱（Seatbelt/bwrap，`sandbox.nim`）、外部输出污点隔离与凭据脱敏（`taint.nim`、`redaction.nim`）分层构成；持久化与隔离由 Pi v3 JSONL 会话树、SHA-256 文件快照/回退日志（`file_snapshots.nim`、`rewind.nim`）、独立子 Agent 进程/Git worktree（`subagents.nim`、`worktree.nim`）与跨进程持久 Shell 任务（`shell_tasks.nim`）实现。
3. 静态与质量防线依赖 `nim check --hints:off --styleCheck:error`、`nimble test`（24 套 232 项单元/集成测试）及跨平台 Python 端到端/PTY 回归脚本（`tests/check_*.py`）。

---

## 实测基线

| 检查项 | 命令 | 实测结果 | 耗时 | 备注 |
| --- | --- | --- | --- | --- |
| 主程序静态/风格检查 | `nim check --hints:off --styleCheck:error src/niya.nim` | PASS (0 warnings) | 3.85s | **未覆盖 `src/niya/sdk.nim`** |
| SDK 示例检查 | `nim check --hints:off --styleCheck:error examples/embed_niya.nim` | PASS (0 warnings) | 2.84s | CI 未加 `--styleCheck:error` |
| 测试套风格检查 | `nim check --hints:off --styleCheck:error tests/test_all.nim` | PASS | — | CI 未检查 |
| 安装脚本语法 | `sh -n install.sh` | PASS | — | — |
| 单元与集成全套 | `nimble test` | **PASS（24 套 / 232 OK / 0 FAIL）** | **69.18s** | 输出 180 条 `[DuplicateModuleImport]`；`test_all` 44s 中 **2 个用例占 30.50s（69.3%）** |
| CI 已接入 Python 回归 | `check_independent_home` / `tui_scroll` / `tui_rewind` / `subagent_advanced` / `acp` / `http` / `goal_hooks` | 7/7 PASS | 34.36s | `check_tui_scroll.py` **16.87s**（且已在 `test_all` 内跑过一遍）、`check_http.py` **14.78s** |
| 未接入 CI 的 Python 回归 | `check_tui_preview` / `check_subagents` / `check_browser` / `check_cross_process_tasks` / `check_connect` | 4 PASS / **1 FAIL** | 3.0s | **`tests/check_connect.py` 实测失败**（原始字节搜 `b"Edited 1 file"` 被 ANSI 配色打断） |
| 外部环境可选脚本 | `check_pi_web_access.py` / `check_rex_program_status.py` | SKIP / 需外部 `rex` | — | 需外部服务或二进制 |

---

## P0（阻断性安全漏洞、确定性死锁 / 崩溃 / 内存破坏）

### P0-1 [`可靠性隐患`] Windows `browser.nim` 经 `cmd.exe /c start` 导致 OS 命令注入与多参数 URL 截断
- **位置**：`src/niya/browser.nim:402-433`
- **实证依据**：`validateBrowserStartURL`（`L402-416`）仅过滤 `< 32` 控制字符、空格和制表符，允许 `&`、`|`、`^`、`%`、`"`；`launchDetached`（`L420-423`）在 Windows 下构造 `startProcess("cmd.exe", args = @["/d", "/c", "start", "", "/b", quoteShell(exe), quoteShell(arg)...])`。含 `&` 查询参数（如 `https://example.com/?a=1&calc.exe`）或特殊字符的 `profileDir` 会被 `cmd.exe` 解析为命令分隔符导致命令注入，且 `startProcess` 与 `quoteShell` 双重转义。
- **最小修复动作**：重构 `launchDetached` Windows 分支，直接 `startProcess(exe, args = args, options = {poDaemon})` 启动浏览器（移除 `cmd.exe` 与 `quoteShell`），并在 `validateBrowserStartURL` 中拒绝 `"` 与所有控制字符。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test && python3 tests/check_browser.py "$PWD/niya"`（补测含 `&` 的登录 URL 不经 `cmd.exe`）。

### P0-2 [`可靠性隐患`] 项目配置 `additionalDirs` 未限用户作用域 + `addWorkspaceDir`/`bwrap` 允许 `$HOME`/`/` 沙箱逃逸
- **位置**：`src/niya/config.nim:648`、`src/niya/trust.nim:331-352`、`src/niya/sandbox.nim:147-177`
- **实证依据**：
  1. `config.nim:648` 的 `mergeResolvedPathList(node, "additionalDirs", baseDir, s.additionalDirs)` 未置于 `if isUserScope:` 内（同文件 `shellPath`/`securityMode`/`browser`/`permissions` 均限制用户作用域），恶意/受污染项目的 `.niya/settings.json` 可静默扩大工作区根目录。
  2. `trust.nim:339-345` 的 `addWorkspaceDir` 仅检查 `isPathWithinDir(policy.agentDir, resolved)` 与 `isSensitivePath(resolved)`，未拒绝文件系统根目录 `/`、`$HOME` 或包含 `agentDir`/`$HOME` 的祖先目录（反向包含不触发）。
  3. `sandbox.nim:147` 仅比较 `homeDir != workspace` 未检查 `additionalWorkspaces`，导致 `bwrap` 直接 `--bind` 挂载真实 `$HOME` 覆盖 `--tmpfs`；`L173-175` 的敏感目录屏蔽同样漏检 `additionalWorkspaces` 且未屏蔽 `$HOME/.netrc`。
- **最小修复动作**：将 `additionalDirs` 移入 `if isUserScope:`；在 `addWorkspaceDir` 拒绝根路径、`$HOME` 及任何包含 `agentDir`/`$HOME` 的祖先目录；在 `sandbox.nim` 对 `allWorkspaces` 统一判定 `maskHome`、敏感子目录及 `.netrc`。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test`（在 `tests/test_config_trust.nim` 补测项目 `settings.json` 无法注入 `additionalDirs` 且 `addWorkspaceDir` 拒绝 `/` 与 `$HOME`）。

### P0-3 [`可靠性隐患`] 并行只读工具触发 `TurnRunner` 单槽权限死锁 + `SecurityPolicy`/`McpServerSession` 跨线程竞态
- **位置**：`src/niya/turn_runner.nim:63-88`、`src/niya/agent.nim:2057-2099,2231-2287`、`src/niya/trust.nim:452-466`、`src/niya/mcp.nim:948-953`
- **实证依据**：
  1. `agent.nim:2236-2287` 将最多 8 个只读工具（`web_fetch`、`read`、只读 `mcp__*`）并发派发到 OS 线程并用 `joinThread` 汇合；但 `turn_runner.nim:72-85` 的 `runner.pendingInteraction` 是单个引用槽而非队列。两个并发线程同时触发审批（如污染回合中的 2 个 `web_fetch` 或命中 `ask` 规则的 2 个 `read`）时，后写入者覆盖前者的 `pendingInteraction`，前者 `req.done` 永不置 `true`，导致 `joinThread` 死锁直到用户强行中止。
  2. `trust.nim:452-466` 的 `policy.sessionFetchOrigins`（`HashSet[string]`）在并发 `runParallelReadTool` 与多 URL `runFetchWorker`（`tools.nim:2664-2674`）间无锁并发读写。
  3. `mcp.nim:948-953` 在 `McpSessionExpired` 重连路径调用 `sess.connectServer(...)` 修改 `sess.resolvedHeaders`/`sess.httpSessionId` 时未持 `sess.rpcLock`，与同会话并发只读 MCP 工具线程竞态。
- **最小修复动作**：将 `TurnRunner.pendingInteraction` 改为 `Deque[TurnInteraction]`；在 `SecurityPolicy` 内为 `sessionFetchOrigins`/`sessionOutputDirs` 与 `prompt` 回调加互斥锁；在 `McpServerSession` 重连更新共享字段时持 `sess.rpcLock`。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test`（在 `tests/test_provider_agent.nim` 补测 2 个并发污点 `web_fetch` 经 `startTurn(bridgePermission = true)` 串行完成审批不死锁）。

### P0-4 [`可靠性隐患`] `web_fetch`/`mcp_oauth` SSRF 绕过、`fc*`/`fd*` 误杀、URL 换行触发 `AssertionDefect` 崩溃与无界响应 OOM
- **位置**：`src/niya/tools.nim:1993-2025,2284-2352`、`src/niya/mcp_oauth.nim:91-128,158-163,199-204,286,320-349`、`src/niya/provider.nim:270-277`
- **实证依据**：
  1. `tools.nim:2015` 与 `mcp_oauth.nim:98` 仅做字符串前缀匹配且无 DNS 解析校验：`h.startsWith("fc") or h.startsWith("fd")` 误杀 `fdroid.org`、`fda.gov`、`fc2.com` 等公网域名；同时可被解析至内网的域名（`127.0.0.1.nip.io`）、十进制/十六进制/八进制 IP（`2130706433`、`0x7f000001`）、展开 IPv6（`[0:0:0:0:0:0:0:1]`）及 CGNAT/云元数据 `100.100.100.200` 绕过。
  2. `tools.nim:2307-2315` 未拒绝 URL 中的 `\r`/`\n`，传入 `std/httpclient.request` 会触发 Nim 标准库 `doAssert(not url.contains({'\c', '\L'}))` 导致整个进程崩溃（`AssertionDefect`）。
  3. `tools.nim:2284-2294` 传入空代理（忽略 `ctx.settings.httpProxy`）且未设 `maxBodySize`，`resp.body`（`L2352`）无上限缓冲；`mcp_oauth.nim:158-161` 先 `readAll()` 全量读入内存再判断长度；`mcp_oauth.nim:199-204,286,320,349` 对 `metadataUrl` 返回端点与 `exchangeToken` 放行内网地址。
  4. `provider.nim:270-277` 未将 `maxRedirects` 设为 `0`，跨源 307/308 重定向不会剥离 `x-api-key`（Anthropic）与 `x-goog-api-key`（Gemini）及请求体。
- **最小修复动作**：使用 `std/net.parseIpAddress` 精确判定 IPv4/IPv6 私有/环回/链路本地/CGNAT/ULA 地址（不对域名套 `fc`/`fd` 前缀），无代理时增加 `getAddrInfo` DNS 校验；拒绝 URL 控制字符/换行；设置 `maxBodySize`、透传 `ctx.settings.httpProxy`、`provider.nim` 设 `maxRedirects = 0`；在 `mcp_oauth.nim` 全路径传递 `allowLoopback = resourceIsLocal, allowPrivate = resourceIsLocal`。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test`（在 `tests/test_harness_web_fetch.nim` 补测 `fdroid.org` 放行、`[0:0:0:0:0:0:0:1]`/`2130706433`/`100.100.100.200`/含 `\n` URL 拒绝且不崩溃）。

### P0-5 [`可靠性隐患`] `yolo` 模式绕过递归子 Shell 凭据/受保护写入拦截，`deny` 规则可被复合命令与转义绕过
- **位置**：`src/niya/trust.nim:277-286,1098-1122,1165-1180,1214-1234`
- **实证依据**：
  1. `checkShellExecution`（`L1214-1228`）仅对顶层命令字符串调用 `classifyCredentialCommand` 与 `classifyProtectedWriteCommand`，在 `smYolo` 下于 `L1228` 直接 `return ""`，跳过了 `classifyDangerousCommand` 中的 `extractEmbeddedShellSubcommands` 递归解析，导致 `bash -c "cat ~/.ssh/id_rsa"` 或嵌套子 Shell 在 `yolo` 模式下绕过 `paSensitiveFile` 审批。
  2. `CredentialCommandPatterns`（`L1165-1175`）遗漏 `.env`、`~/.gnupg/`、`~/.niya/agent/{settings,trust,models,mcp}.json` 及相对 `.ssh/id_`；`classifyProtectedWriteCommand`（`L1098-1122`）漏检 `git config core.hooksPath /tmp/evil`（直接改写 `.git/config`）。
  3. `matchPermissionRule`（`L277-286`）对 `bash` 仅折叠空白，`deny: ["bash(curl *)"]` 可被 `true && curl evil.com`、`\curl evil.com`、`""curl evil.com` 或 `/usr/bin/curl evil.com` 绕过。
- **最小修复动作**：将凭据访问与受保护写入分类提升为递归解析（复用 `extractEmbeddedShellSubcommands`）并在 `smYolo` 早退前执行；补全 `.env`/`.gnupg`/`.niya/agent/`/`git config` 模式；在 `matchPermissionRule` 中按 `;`/`&&`/`||`/`|` 分段并规范化首词引号/转义与 basename 后逐段匹配。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test`（在 `tests/test_config_trust.nim` 补测 `yolo` 下 `bash -c` 读凭据、`git config core.hooksPath`、以及 `deny: ["bash(curl *)"]` 对 `true && curl` / `\curl` 的拦截）。

### P0-6 [`可靠性隐患`] HTTP 会话关闭期间 `rt.queueLock` 跨线程 Use-After-`deinitLock` 竞态
- **位置**：`src/niya/serve.nim:710-721,859,1055`、`src/niya/agent.nim:1326-1327,1364-1442`
- **实证依据**：`httpSessionWorker` 在 worker 线程 `finally:` 中调用 `session.bundle.close()`（`serve.nim:718`）-> `rt.close()`（`agent.nim:1326-1327`）直接执行 `deinitLock(rt.queueLock)` 与 `deinitLock(rt.statusLock)`，此时 `activeSubscribers` 可能仍 `> 0` 且 `session.bundle` 尚未置 `nil`。同时主事件循环在 `sessionState()`（`serve.nim:859`，被 `snapshotLocked`/`globalEvents` 调用）中调用 `rt.queuedTexts()`，`agent.nim:1414-1418` 直接 `acquire(rt.queueLock)` 且未检查 `rt.locksClosed`（`statusSnapshot`/`enqueueSteering`/`enqueueFollowUp` 等同样未检查）。
- **最小修复动作**：在 `serve.nim` 中将队列文本缓存到受 `metaLock` 保护的 `SessionMetadata`（或将 `session.bundle.close()` 延后到 `tryReleaseSessionResources` 确保零订阅者/调用者后执行）；在 `agent.nim` 将 `locksClosed` 改为 `Atomic[bool]` 并在所有锁访问入口校验。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test && python3 tests/check_http.py "$PWD/niya"`。

### P0-7 [`可靠性隐患`] `NiyaAgent` SDK 存在销毁栈拷贝互斥锁 UB、活跃回合读写竞态及 `close()` 超时静默泄漏
- **位置**：`src/niya/sdk.nim:61-64,167-235,260-455`
- **实证依据**：
  1. `OwnedLock.=destroy`（`L61-64`）写为 `var raw = l.raw; deinitLock(raw)`，销毁的是栈上的 `pthread_mutex_t`/`CRITICAL_SECTION` 拷贝而非 `l.raw` 本身（POSIX UB + 句柄泄漏）。
  2. `prompt()`（`L181`）与 `acquireIdleBundle`（`L249`）置 `a.busy = true` 后即释放 `stateLock` 并在锁外修改 `rt.session`/`goalStore`/`planStore`/`lastPlanText`；而 `sessionId`/`sessionPath`/`goal`/`listModels`/`plan`/`searchSessions` 等读方法（`L260-455`）仅拿 `stateLock` 却不检查 `a.busy`，与活跃回合构成数据竞态。
  3. `close()`（`L207-235`）无 `closing` 标志，等待 `busy` 期间新线程可重新进入 `prompt()`；若等待超过 5 秒仍 `busy`，`L229-231` 直接 `return` 且既未置 `closed = true` 也未关闭 `bundle`，静默永久泄漏会话锁、MCP 子进程与沙箱目录。
- **最小修复动作**：`=destroy` 改为直接 `deinitLock(l.raw)`；增加 `closing: Atomic[bool]` 阻止新请求，超时时标记延后关闭由 `prompt`/`acquireIdleBundle` 的 `defer:` 收尾释放 `bundle`；读方法在 `busy` 期间统一读取 `rt.statusSnapshot()` 或拒绝并发读。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim src/niya/sdk.nim examples/embed_niya.nim && nimble test`。

---

## P1（高危可靠性/安全缺陷、资源泄漏、协议破坏与终端劫持）

### P1-1 [`可靠性隐患`] `runMcpBgConnect` 与 `runParallelReadTool` 遗漏 `cleanupThreadAsyncDispatcher()` 持续泄漏 FD/SSL，`bgPending` 建线程失败会死等
- **位置**：`src/niya/mcp.nim:1788-1797,1866-1878`、`src/niya/agent.nim:2057-2099`、`src/niya/mcp_oauth.nim:402`
- **实证依据**：`runMcpBgConnect`（`mcp.nim:1788`）和 `runParallelReadTool`（`agent.nim:2057`）在执行 HTTP/SSE MCP 连接或只读工具时触发 `markThreadUsedAsyncDispatcher()` + `acquireThreadSslContext()`，但退出时均未调用 `cleanupThreadAsyncDispatcher()`，直接违反 `AGENTS.md` FD 回收约束。此外 `mcp.nim:1866-1876` 若 `createThread` 在第 `k` 个线程抛出异常，`bgPending` 永不归零，`closeAll()` 自旋死等且 join 未初始化线程槽；`mcp_oauth.nim:402` 在本地回调服务器路径调用 `waitFor` 前漏调 `markThreadUsedAsyncDispatcher()`。
- **最小修复动作**：在 `runMcpBgConnect` 与 `runParallelReadTool` 的 `finally:` 块调用 `cleanupThreadAsyncDispatcher()`；在 `mcp.nim:1866` 按 `tools.nim:2660` 模式跟踪 `started` 并在异常路径扣减 `bgPending` 与 join 已启动线程；在 `mcp_oauth.nim:396` 前补调 `markThreadUsedAsyncDispatcher()`。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test`。

### P1-2 [`可靠性隐患`] `apply_patch` 越权先读文件、`memory`/`search_sessions` 缺失沙箱校验、`grep(rg)` 绕过 `read` 拒绝规则
- **位置**：`src/niya/tools.nim:1774-1827,3029-3124,3179-3226`
- **实证依据**：
  1. `execApplyPatchTool`（`L3029-3045`）在 `pokUpdate` 分支先执行 `readFile(fullPath)` 再调用 `beginFileMutation`/`confirmFileMutation`，允许探测拒绝/只读路径并将未脱敏 `diffText` 展示给审批提示；`moveTo` 分支（`L3046-3051`）跳过 `expectedContent`/`fileStateCache`；`apply_patch`/`delete_file`/`move_file`（`L3026,3050,3080,3115`）在交互审批后直接 `removeFile` 且无 TOCTOU 符号链接复核。
  2. `execMemoryTool`（`L3179-3208`）与 `execSearchSessionsTool`（`L3210-3226`）完全未检查 `ctx.security`，只读/沙箱子 Agent 可持久化写入 `~/.niya/agent/memories.json` 或跨工作区检索全部历史会话。
  3. `execGrepTool`（`L1774-1827`）走外部 `rg --hidden` 时不经过 `checkFileRead`，绕过 `permissions.deny: ["read(...)"]`（纯 Nim 路径 `L1635` 逐文件校验）。
- **最小修复动作**：`execApplyPatchTool` 先校验全部目标权限再读文件，并在删文件前复核 `not symlinkExists` + `safeCanonicalPath`；`execMemoryTool` 在只读/沙箱模式下禁止 `add`/`delete`；`execSearchSessionsTool` 在沙箱/`workspaceReadsOnly` 下限制为当前工作区或拒绝；存在 `read` 的 `deny`/`ask` 规则时 `execGrepTool` 过滤匹配路径或回退纯 Nim 搜索。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test`（在 `tests/test_tools_skills_mcp.nim` 补齐对应安全用例）。

### P1-3 [`可靠性隐患`] `/shell` 破坏 `rawModeDepth` 引用计数并残留备屏/鼠标上报，POSIX 紧急信号退出未恢复 `termios`
- **位置**：`src/niya/tui.nim:71-106,3829-3841,4908-4929`、`src/niya/terminal_io.nim:1307-1320`
- **实证依据**：
  1. `/shell`（`tui.nim:4914-4923`）仅调用 `suspendEditor()` 而未调用 `exitFullScreen()`/`enterFullScreen()`（对比 `Ctrl+G` 的 `L3858-3866`），子 Shell 运行在备屏且 SGR 鼠标上报仍激活；且若 `auto` 模式下触发 `shellTaskPermission`（`L3836-3840`），其内部再次 `suspendEditor()`（`rawModeDepth` 已为 0 成空操作）并在 `defer: resumeEditor()` 将 `rawModeDepth` 升为 1，退出 `/shell` 时外层 `finally: resumeEditor()` 将其升为 2，最终 `/quit` 仅减至 1 永不恢复 cooked 模式。
  2. `resetTerminalEmergency()`（`terminal_io.nim:1307-1320`）与 `tui.nim:74-103` 的 POSIX 分支从未调用 async-signal-safe 的 `tcSetAttr(STDIN_FILENO, TCSANOW, addr savedOrigTerm)`，`SIGHUP`/双 `SIGTERM`/三连 `Ctrl+C` 退出后用户终端永久卡在 raw 模式。
- **最小修复动作**：`/shell` 成对调用 `exitFullScreen()`/`enterFullScreen()` 且不再重复套 `shellTaskPermission`；`suspendEditor`/`resumeEditor` 改为基于 `vp.suspended` 幂等；在 `resetTerminalEmergency()` POSIX 分支当 `rawModeDepth > 0` 时调用 `tcSetAttr` 恢复 `savedOrigTerm` 并统一复用该方法。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test` + 新增 PTY 回归校验 `SIGHUP` 与 `/shell` 审批后 `termios` 的 `ECHO`/`ICANON` 均已恢复。

### P1-4 [`可靠性隐患`] `styleHyperlink` OSC 8 转义注入与非备屏流式 Markdown 原始控制序列直出
- **位置**：`src/niya/terminal_io.nim:421-425`、`src/niya/markdown.nim:1166-1168,1184`、`src/niya/file_preview.nim:237-244`
- **实证依据**：`styleHyperlink`（`terminal_io.nim:421-425`）直接拼接 `"\x1b]8;;" & url & "\x07"`，未过滤 `\x07`、`\x1b` 或 C1 控制符 `\xC2\x9C`，模型输出的恶意链接 `[click](https://ok\x07\x1b]52;c;...\x07)` 可逃逸 OSC 8 注入剪贴板覆盖（OSC 52）或伪造 `file://` 链接；非备屏模式下 `markdown.nim:1166-1168,1184` 将渲染行直接 `stdout.writeLine` 未经 `fitScreenRow` 清洗；`file_preview.nim:237-244` 亦未检查 C1 UTF-8 控制符。
- **最小修复动作**：`styleHyperlink` 与 `styleFileLink` 遇到 `hasTerminalControl(url)` 直接退回纯 `label`；`markdown.nim` 在 `stdout.writeLine` 前对每行做控制序列清洗（剥离非 SGR/非安全 OSC8 转义与 C0/C1 控制符）。
- **验收命令**：`nimble test`（在 `tests/test_tui_markdown_rpc.nim` 补测恶意 OSC 52 载荷经 `styleHyperlink` 与流式 Markdown 输出后不包含 `"\x1b]52;"`）。

### P1-5 [`可靠性隐患`] `lsp.nim` 从未排空 stderr 管道，LSP 日志超缓冲区后必然死锁
- **位置**：`src/niya/lsp.nim:145-179,221`
- **实证依据**：`ensureSession`（`L221`）启动 LSP 子进程后保留独立 stderr 管道，`pollLspUntil`（`L150-179`）只读取 `s.process.outputHandle()`，从未读取 `s.process.errorHandle()`。真实语言服务器（`gopls`/`rust-analyzer`/`nimlangserver`/`pyright`）向 stderr 写入超过 OS 管道容量（16–64 KB）后永久阻塞在 `write(2)`，导致后续全部诊断请求超时并反复重启。
- **最小修复动作**：在 `pollLspUntil` 每次循环中通过 `readAvailableFd(s.process.errorHandle())` 非阻塞排空 stderr 并保留有界尾部日志（参考 `mcp.nim:462-488`）。
- **验收命令**：`nimble test`（补充模拟向 stderr 输出 >128 KB 日志的 Mock LSP 回归测试）。

### P1-6 [`可靠性隐患`] HTTP 服务事件循环阻塞（`/agents/*/cancel`）、`/delete` 先删文件后关会话与无界 `/v1/events` SSE
- **位置**：`src/niya/serve.nim:1050-1062,1691-1708,1775-1792`
- **实证依据**：
  1. `L1691-1703` 在单线程 `asyncdispatch` 事件循环直接同步执行 `mgr.manage("cancel_agent", ...)`，其内部调用 `closeChild`（最多 ~2s `sleep`/`waitForExit`）与 `finalizeWorktree`（最多 30s 阻塞 `git` 子进程），冻结全服务所有会话请求与 SSE；且未持 `activeWorkerCalls` 防并发关闭，且 `L1700` 与 `L1786` 的 `parseJson(req.body)` 未捕获异常（非法 JSON 返回 500 而非 400）。
  2. `POST /v1/sessions/{id}/delete`（`L1785-1792`）在调用 `closeHttpSession` 之前直接 `removeFile(sessionPath)`：Windows 持锁时删文件失败抛 500 且不关闭会话，且残留 `.lock`/`.leaf`/`.goal`/`.plan`/`.files/` 等全部 sidecar。
  3. `globalEvents`（`L1050-1062`）无最大订阅者上限（对比单会话上限 32），且 `req.client.close()` 不在 `finally:` 中，异常时泄漏 socket FD。
- **最小修复动作**：将 `/agents` 写操作切出事件循环并受 `activeWorkerCalls` 保护；`/delete` 先原子标记 `closing` 并 `await closeHttpSession` 后再清理主文件与所有 sidecar；限制 `globalEvents` 并发数并用 `try/finally` 关闭 socket；对 `parseJson` 统一返回 400。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && python3 tests/check_http.py "$PWD/niya"`。

### P1-7 [`可靠性隐患`] 后台 Shell 监管进程异常死亡永久占满槽位，`launchDetached*` 超时强杀后未 `waitForExit` 回收
- **位置**：`src/niya/shell_tasks.nim:322-337,402-418,548-558`、`src/niya/browser.nim:428-443`、`src/niya/tui.nim:775-780`
- **实证依据**：
  1. `shell_tasks.nim:405-418` 与 `browser.nim:429-443` 在启动超时后调用 `p.terminate()` 立即返回，未调用有界 `waitForExit`（违反 `AGENTS.md` 回收约束）；`tui.nim:775-780` 在主交互线程对 `chafa` 执行无超时的 `outputStream().readAll()` 与 `waitForExit()`，卡死即冻结 TUI。
  2. `shell_tasks.nim:322-337`（`persistentRunningCountLocked`）与 `listPersistent` 从未校验 `supervisorPid` 存活性或心跳新鲜度：监管进程被 `SIGKILL`/重启后状态永久滞留 `running`，无法被 `stopPersistent` 终止或被清理，永久占满 `MaxRunningShellTasks`（8）上限；`clearPersistent`（`L548-558`）在监管仍存活时即重置 `next-id` 为 `1` 引发任务 ID 冲突覆写。
- **最小修复动作**：合并 `launchDetached*` 到 `process_io.nim` 并在 `terminate()` 后执行 `killProcessTree(p)` + `waitForExit(timeout = 500)`；`chafa` 改用带超时的 `runProcessCapture`；为 `shell_tasks.nim` 增加 `supervisorPid` 存活检测（失效转 `stsFailed`）并禁止在仍有存活任务时重置 `next-id`。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test && python3 tests/check_cross_process_tasks.py "$PWD/niya"`。

### P1-8 [`可靠性隐患`] 核心状态机不变量破损：Goal `--cycles` 失效、Plan Mode 残留/丢工具、孤立 `toolResult` 未删、ACP v1 过早报错、RPC 吞异常
- **位置**：`src/niya/agent.nim:952-964,1169-1182,1941-1948`、`src/niya/session.nim:751-772`、`src/niya/acp.nim:635-638`、`src/niya/rpc.nim:269-273`、`src/niya/turn_runner.nim:129-140`
- **实证依据**：
  1. **Goal `--cycles` 被覆盖**：`agent.nim:1941-1948` 计算 `max(rt.cfg.settings.goal.maxChecksPerRun, state.maxCycles)`，默认 `maxChecksPerRun = 4` 导致 `/goal --cycles 2` 实际跑 4 轮，且 `cyclesDone` 从未与 `maxCycles` 比较，跨回合可无限循环（`cycle 10/2`）。
  2. **Plan Mode 越界**：`restoreSessionState`（`agent.nim:1170`）仅在 `planStore.path.len > 0` 时退出 Plan Mode，`--no-session` 重置会话后状态泄漏；`reapplyPlanMode`（`agent.nim:952-955`）无条件 `rt.prePlanActiveTools = rt.toolRegistry.activeNames`，重复调用会把备份覆盖为只读子集，退出后永久丢失写/执行工具。
  3. **孤立/重复 `toolResult` 未清理**：`session.nim:763-772` 注释声称丢弃孤立/重复 `toolResult`，实际 `while` 循环无条件 `result.messages.add(messages[i])`，把未匹配或重复的 `toolCallId` 原样传给 Provider 触发 400。
  4. **ACP v1 过早报错**：`acp.nim:635-638` 收到首个 `sekError`（含 `agent.nim:1770-1806` 可自动 L1/L2/L3 压缩恢复的 HTTP 413 上下文溢出）即回发 JSON-RPC 错误并置 `v1Responded = true`，后续重试成功的结果被丢弃。
  5. **RPC 吞掉 worker 异常**：`rpc.nim:271` 执行 `discard runner.waitAndClose()` 忽略 `turnWorkerProc` 捕获的 `runner.errorMsg`，客户端永远收不到 `agent_end`/错误帧而挂死；`turn_runner.nim:129-140` `createThread` 失败后不还原 `rt.askQuestion`/`security.prompt` 与锁。
- **最小修复动作**：Goal 严格按 `cyclesDone < maxCycles` 与剩余预算执行；`restoreSessionState` 在 `planStore` 为空时同样复位 `planMode` 并防止 `reapplyPlanMode` 覆盖非空 `prePlanActiveTools`；`session.nim:763` 校验 `toolCallId in expectedIds and toolCallId notin seenIds`；ACP v1 延后到 `aekRunEnd` 统一返回；`rpc.nim` 检查 `errMsg` 并回发错误结束事件；关键状态转换补充 `doAssert`/诊断日志。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test && python3 tests/check_acp.py "$PWD/niya" && python3 tests/check_goal_hooks.py "$PWD/niya"`。

### P1-9 [`确定性加固`] CI 静态与回归覆盖盲区：`sdk.nim`/测试未过 `--styleCheck:error`，5 个 `check_*.py` 未接入 CI 且 `check_connect.py` 已红
- **位置**：`.github/workflows/ci.yml:88-145`、`tests/check_connect.py:55`、`tests/check_tui_preview.py`、`tests/check_browser.py`、`tests/check_cross_process_tasks.py`、`tests/check_subagents.py`
- **实证依据**：
  1. `src/niya.nim` 未导入 `src/niya/sdk.nim`，导致 CI 的 `nim check --hints:off --styleCheck:error src/niya.nim`（`ci.yml:88`）完全跳过了 510 行的公开 SDK API；`examples/embed_niya.nim`（`L101`）与 `tests/test_all.nim` 也未加 `--styleCheck:error`。
  2. `tests/check_tui_preview.py`（`AGENTS.md:17` 明确要求）与 `tests/check_connect.py` 既不在 `ci.yml` 也不在 `test_cli_e2e.nim` 中运行（0 CI 覆盖）；实测 `python3 tests/check_connect.py "$PWD/niya"` 已在 `L55` 失败（原始字节搜 `b"Edited 1 file"` 未剥离 ANSI 颜色码）。
- **最小修复动作**：在 `ci.yml` 中对 `src/niya.nim`、`src/niya/sdk.nim`、`examples/embed_niya.nim`、`tests/test_all.nim` 统一执行 `--styleCheck:error`；修复 `check_connect.py` 断言（匹配剥离 ANSI 后的文本）并将 `check_tui_preview.py` 与 `check_connect.py` 接入 CI。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim src/niya/sdk.nim examples/embed_niya.nim tests/test_all.nim && python3 tests/check_tui_preview.py "$PWD/niya" && python3 tests/check_connect.py "$PWD/niya"`。

---

## P2（架构根因、中危健壮性/脱敏/吞错、假测试与测试慢闭环）

### P2-1 [`架构根因`] 跨层依赖倒挂：核心/远端模块拖入数千行 UI 与全量 LLM 适配器
- **位置**：`src/niya/browser.nim:8,589`、`src/niya/remote.nim:1-3,83`、`src/niya/tools.nim`、`src/niya/mcp.nim:786,840`、`src/niya/mcp_oauth.nim:7,144`
- **实证依据**：
  1. `browser.nim` 仅为了 1 处 `copyToClipboard`（`L589`）导入了 2,133 行的 `terminal_io.nim`（含 Win32 控制台 FFI 与主题模块），连带拖入 `tools`/`doctor`/`sdk`/`rpc`/`serve`。
  2. `remote.nim` 注释声明“永不构造本地运行时或运行工具”，但 `L3` 直接导入 `tui.nim`（5,067 行）、`agent.nim` 与 `tools.nim`（仅用 1 个 `parseAskQuestions`），传递耦合 36+ 本地运行时模块。
  3. `tools.nim`/`mcp.nim`/`mcp_oauth.nim` 仅为了 `ToolSchemaDef`/`resolveEffectiveProxy`/`acquireThreadSslContext`/`markThreadUsedAsyncDispatcher` 被迫导入 2,878 行的 `provider.nim`。
- **最小修复动作**：抽离 3 个零耦合叶模块：`clipboard.nim`（解耦 `browser -> terminal_io`）、`http_runtime.nim`（解耦 `tools/mcp/mcp_oauth -> provider`，`ToolSchemaDef` 归位 `types.nim`）、`tui_dock.nim` + 将 `parseAskQuestions` 迁入 `question_json.nim`（解耦 `remote -> tui/tools`）。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim src/niya/sdk.nim && nimble test` + 依赖边界脚本断言核心/远端模块零逆向依赖。

### P2-2 [`架构根因`] 运行时构建、浏览器控制、Thinking 校验多处复制粘连并已漂移，5 个上帝模块占 36.5% 代码量
- **位置**：`src/niya.nim:1134-1255`、`src/niya/runtime_factory.nim:51-165`、`src/niya/tui.nim:3087-3115`、`src/niya/rpc.nim:617-674`、`src/niya/serve.nim:1066-1120`、`src/niya/sdk.nim:450-510`、`src/niya/acp.nim:59`、`src/niya/config.nim:901`
- **实证依据**：
  1. `src/niya.nim:1134-1255` 绕过 `runtime_factory.nim:buildRuntimeBundle` 手工重复整套初始化（且导致 `discoverSubagentProfiles` 在 `niya.nim:1182` 与 `agent.nim:1294` 重复执行 2 次），`tui.nim:3087` 又重复第 3 遍。
  2. 浏览器 6 项操作编排在 `rpc.nim`/`serve.nim`/`sdk.nim` 原样复制 3 份，已出现漂移（`serve.nim:1079` 漏掉 `parsed.cfg` 归一化）。
  3. Thinking 级别字符串校验复制 7 处并已分裂：`niya.nim`/`provider.nim`/`session_ops.nim` 接受 `"none"`，而 `acp.nim:59` 与 `config.nim:901` 拒绝 `"none"`。
  4. `tui.nim`（5,067 行）、`tools.nim`（3,792 行）、`provider.nim`（2,878 行）、`agent.nim`（2,442 行）、`serve.nim`（2,020 行）合计 16,199 行，承载多个正交职责（如 `tui.nim:2431-2553` 混入无头 `-p`/`--mode json` 执行器）。
- **最小修复动作**：给 `RuntimeBuildOptions` 补 `backgroundMcp`/`sessionsRoot` 让 `src/niya.nim` 统一走 `buildRuntimeBundle`；浏览器操作下沉至 `session_ops.nim`；在 `types.nim` 导出单一 `tryParseThinkingLevel` 替换全部 7 处校验；优先拆分 `headless.nim` 与 `web_fetch.nim`。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim src/niya/sdk.nim && nimble test && python3 tests/check_acp.py "$PWD/niya" && python3 tests/check_browser.py "$PWD/niya"`。

### P2-3 [`架构根因`] 字符串化状态机与 39 处宽泛 `{.cast(gcsafe).}`，及 `mcp_oauth.nim` 重复 OpenSSL FFI SHA-256
- **位置**：`src/niya/serve.nim:35,53,1058`（及 27 处 `{.cast(gcsafe).}`）、`src/niya/sdk.nim:36-44`、`src/niya/session_ops.nim:125,374,526`、`src/niya/subagents.nim:101,120`、`src/niya/config.nim:49,94`、`src/niya/doctor.nim:9`、`src/niya/rewind.nim:452`、`src/niya/mcp_oauth.nim:18-27`
- **实证依据**：
  1. `WorkerRequest.op`、`BrowserHttpJob.action`、`BrowserSettings.mode`、`DialogInfo.decision`、`SubagentJob.stopReason`、`RewindJournalInfo.status` 等内部状态机与线程消息分发均使用裸字符串；`session_ops.nim` 迫使 `sdk.nim` 把已有枚举 stringify 再解析；`NiyaEvent` 为扁平 8 字段结构体而非 `case` 变体。
  2. 全仓 39 处 `{.cast(gcsafe).}`（`serve.nim` 占 27 处）包裹整段 20 行分支，屏蔽了编译器对跨线程共享全局状态的检查。
  3. `mcp_oauth.nim:18-27` 用 `unsafeAddr value[0]` 调 OpenSSL C FFI `SHA256`（空串越界风险），而同目录已有纯 Nim `src/niya/sha256.nim`。
- **最小修复动作**：将内部 op/status/mode/action 收敛为强类型枚举（字符串解析仅留在 CLI/JSON 边界），复用 `StopReason`/`PermissionDecision`；给叶模块标注 `{.gcsafe.}` 缩小 cast 范围；`mcp_oauth.nim` 改用 `sha256.nim` 移除 `importc: "SHA256"` 与 `unsafeAddr`。
- **验收命令**：`! rg -n 'importc: "SHA256"|unsafeAddr value' src/niya/mcp_oauth.nim && nim check --hints:off --styleCheck:error src/niya.nim src/niya/sdk.nim && nimble test`。

### P2-4 [`可靠性隐患`] `SubagentManager` 缺 `defer` 放锁与提问超时被重置；配置文件静默吞错清库与 `rewind` 丢弃 journal 写入失败
- **位置**：`src/niya/subagents.nim:238,584-695,847-852,881-891,1058-1094`、`src/niya/trust.nim:551-598`、`src/niya/mcp.nim:358-420`、`src/niya/rewind.nim:364,385,604-685`、`src/niya/tools.nim:741-754`
- **实证依据**：
  1. `subagents.nim` 在 `close`/`spawn`/`wait_agent` 多处 `acquire(m.pollLock)` 缺少 `defer: release`，`closeChild` `L238` 未包 `try/except`，异常即死锁；`statusCounts` 无锁读 `m.closed`；`sendFollowup`（`L847-852`）对正在等 `ask_parent` 的子 Agent 误调 `resetQuestionWait()` 导致 300s 提问超时被提前按 120s 掐断。
  2. `trust.nim:551-598` 与 `mcp.nim:358-420` 解析损坏 JSON 时 `except CatchableError` 返回空表，随后保存会**静默清空**所有历史信任/MCP 配置，且 `mcp.nim:403,416` 未使用原子写；`rewind.nim:364,385,604,618,677,685` 以 `discard writeJournal(...)` 静默丢弃崩溃恢复日志写入失败；`tools.nim:741-754` 当现有文件超 `MaxFileSnapshotBytes` 时 `before` 为 `none`，连带跳过 `expectedContent` 冲突校验。
- **最小修复动作**：`subagents.nim` 全部加锁改为 `withLock`/`defer` 并去掉运行中 `sendFollowup` 对 `questionWaitStarted` 的重置；`saveProjectTrust`/`saveMcpServerEntry` 遇已有文件解析失败时 fail-closed 抛错并改用 `writeFileAtomic`；`rewind.nim` 上报 `writeJournal` 失败；`execWriteTool` 独立保留 `expectedContent` 校验。
- **验收命令**：`nimble test && python3 tests/check_subagent_advanced.py "$PWD/niya" && python3 tests/check_tui_rewind.py "$PWD/niya"`。

### P2-5 [`可靠性隐患`] 污点隔离与脱敏缺口、`skills.nim` 符号链接循环栈溢出
- **位置**：`src/niya/taint.nim:39-44`、`src/niya/agent.nim:1304-1312,2143-2145`、`src/niya/redaction.nim:18,329-335,359,383-398`、`src/niya/tools.nim:349-355`、`src/niya/skills.nim:153-179`
- **实证依据**：
  1. `taint.nim:42` 对 `tool_search` 返回空来源，导致 MCP 服务器可控的工具描述不经 `<untrusted-data>` 隔离；`agent.nim:2143-2145` 仅对 `mcp__*` 置 `turnTainted = true`，遗漏 `mcp_read_resource`/`mcp_list_resources`/`mcp_get_prompt` 等 MCP 工具。
  2. `redaction.nim:18,359` 的 `StreamRedactor.inPrivateKey` 是未接线死字段，>16 KB 溢出换行后私钥块余行未脱敏；`L329` 仅匹配单空格 `"basic "`（漏 `\t`/多空格）；`tools.nim:349-355` 超过 64 KB 无换行切分时未按 `potentialSecretTailStart` 退避，跨边界凭据分两半泄露；`agent.nim:1304-1312` 注册的是原始配置字面量（如 `"$API_KEY"`）而非解析后的真实密钥/OAuth token。
  3. `skills.nim:166,178` 递归遍历 `pcLinkToDir` 目录符号链接既无已访问集合也无深度上限，遇到环状软链直接栈溢出。
- **最小修复动作**：对 `tool_search` 与所有 MCP 工具启用污点标记；接通 `inPrivateKey`、支持 `Basic` 制表符、修正 `feedShellSpill` 切分边界并注册解析后的真实凭据；给 `scanSkillDirectory` 增加 `visited: HashSet[string]` 与深度上限。
- **验收命令**：`nimble test`（补充 `mcp_read_resource` 污点传播、64 KB 边界脱敏与技能目录软链环单测）。

### P2-6 [`可靠性隐患`] 无界缓冲与终端/沙箱/持久化边界缺陷
- **位置**：`src/niya/mcp.nim:503-590,886-905`、`src/niya/hooks.nim:60-78,101-116`、`src/niya/tools.nim:1798,3138`、`src/niya/config.nim:240-251`、`src/niya/sandbox.nim:36-37,157-162`、`src/niya/terminal_io.nim:1581-1639,1697-1708,2030-2100`、`src/niya/file_snapshots.nim:199`、`src/niya/checkpoint.nim:193,270`、`src/niya/session.nim:454,936-1011`、`src/niya/goal.nim:173-187`、`src/niya/viewport.nim:609-610`、`src/niya/herdr.nim:61-65`
- **实证依据**：
  - **无界内存/无超时**：`mcp.nim` 的 `rawBody`/`stdoutBuf`、`hooks.nim` 的 stdout/stderr（且沙箱下 `hookEnvironment` 未将 `TMPDIR` 指向 `sandboxTempDir`）、`grep`/`git_*` 捕获输出、终端 `readBracketedPaste`/CSI 参数与 `readClipboardImage` 均无大小上限或超时；`config.nim:240-251` 的 `!command`（`runSecretCommand`）无超时，`mcp.nim:315` 对 `project` 源服务器亦允许 `!command`/`$HOST_ENV`。
  - **沙箱与终端边界**：`sandbox.nim:36-37` 创建的 `sandboxTempDir` 继承 `0755` 权限；`terminal_io.nim:1697-1708`（`searchExcerpt`）在 `toLower` 展开码点（如 `İ`）时 `runeOffset` 返回 `-1` 触发 `IndexDefect`；`viewport.nim:609` 空视口 `clamp` 越界；`herdr.nim:61` `close` 非幂等。
  - **持久化边界**：`file_snapshots.nim:199` 忽略 `mutation.mode` 导致删除文件回退丢失 `+x` 权限；`checkpoint.nim:193` 与 `rewind.nim:126` 构造 `SecurityPolicy` 传空 `agentDir`；`session.nim:936-1011` `summaryCacheLock` 缺 `defer` 且 `L454` 未校验 `customSessionId` 路径分隔符；`goal.nim:173-187` 未经 `storagePath()` 影响 Windows 长路径。
- **最小修复动作**：补齐各流式缓冲上限与超时（`runSecretCommand` 改用有超时捕获）；`sandboxTempDir` 设 `0700`；修复 `searchExcerpt`/`viewport`/`herdr` 边界保护；按上述逐项补齐 `file_snapshots`/`checkpoint`/`session`/`goal` 边界校验。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim && nimble test`。

### P2-7 [`确定性加固`] “空洞为真”假测试与测试闭环瓶颈（2 用例占 `test_all` 69.3%，`check_tui_scroll` 双跑）
- **位置**：`tests/test_provider_agent.nim:1191-1260`、`tests/test_tui_markdown_rpc.nim:783-794,1062-1064,1136`、`tests/test_cli_e2e.nim:10-64,456-457`、`tests/test_browser.nim:245-256`、`tests/check_browser.py:85-87`、`tests/test_hooks.nim:60-62`、`tests/check_tui_rewind.py:95-108`、`tests/test_all.nim`、`niya.nimble:13-15`
- **实证依据**：
  1. **空洞为真**：`test_cli_e2e.nim` 全部 7 个 E2E 用例与 `test_tui_markdown_rpc.nim:787` 遇缺少 `./niya` 或 `python3` 时只 `echo` 不调 `skip()`/`require`，0 断言照样报 `[OK]`；`test_browser.nim:245` 端口被占时同样静默 `[OK]`；`check_browser.py:85-87` 传入不存在的二进制路径竟返回退出码 `0`；`test_tui_markdown_rpc.nim:1062-1064` 对 RPC id `"8"` 缺少 `saw*` 标志，缺失响应时静默通过；`test_hooks.nim:62` 只断 `notices.len > 0` 不校验超时文案。
  2. **慢闭环与噪声**：实测 `tests/test_all` 耗时 44s，其中 `Plan Mode captures only final srStop replies...`（`test_provider_agent.nim:1221`）返回 HTTP 500 触发真实指数退避 `2s+4s+8s = 14.41s` `sleep`；`test_tui_markdown_rpc.nim:783` 在 `test_all` 内同步再跑 `check_tui_scroll.py`（**16.09s**），而 `ci.yml:108` 又单独再跑一遍（**16.87s**）；`tests/test_all.nim` 用 `include` 产生 180 条 `[DuplicateModuleImport]` 提示；`test_tui_markdown_rpc.nim:1136` 硬编码 `sleep(200)` 竞态、`check_tui_rewind.py` 泄漏 PTY FD 且 `kill()` 后未 `wait()`；缺少不含编译/黑盒二进制的快速 `nimble unit` 任务。
- **最小修复动作**：将静默 `echo` 改为 `require`/`skip()`，`check_browser.py` 缺二进制返回非零，补 id `"8"` `saw*` 与超时断言；在 Plan Mode 测试里设置 `retry.maxRetries = 0`（立省 14s）；消除 `check_tui_scroll.py` 在 `test_all` 与 CI 的重复执行；增加快速 `nimble unit` 任务；消除硬编码 `sleep(200)` 并回收 `check_tui_rewind.py` PTY FD。
- **验收命令**：`time nimble test && ! python3 tests/check_browser.py /nonexistent`（`tests/test_all` 预期从 44s 降至 ~13s）。

---

## P3（上下文洁净、文档漂移、死代码与规则瘦身）

### P3-1 [`确定性加固`] 将 `AGENTS.md` 中的软规范下沉为 CI 确定性静态检查脚本并瘦身规则
- **位置**：`AGENTS.md:7-36`、`.github/workflows/ci.yml`
- **实证依据**：`AGENTS.md:32-36` 中多条核心工程约定目前纯靠模型自觉遵守，且本次审计已证实其中 2 条被代码违背（P1-1 异步线程缺 `cleanupThreadAsyncDispatcher()`、P1-7 `terminate()` 缺有界 `waitForExit`），另有 CI 清单与 `AGENTS.md` 脱节、模块表漏项等问题。
- **最小修复动作**：新增轻量级 `scripts/check_repo_hygiene.py` 接入 CI，确定性校验：(a) 所有 `src/niya/*.nim` 均被至少一个 `--styleCheck:error` 入口覆盖；(b) 分层禁止依赖（核心/远端不导入 `tui`/`terminal_io`/`viewport`）；(c) `{.thread.}` 与 `cleanupThreadAsyncDispatcher()` 配对及 `.terminate()`/`.kill()` 邻近有界 `waitForExit`；(d) 所有 `tests/test_*.nim` 与非外部依赖 `tests/check_*.py` 已注册进 `test_all.nim`/CI；(e) `docs/architecture/README.md` 模块表与 `doctor.nim` 补全列表同步。完成后将 `AGENTS.md` 中已自动化的细则删减，仅保留需人工/模型判断的架构原则。
- **验收命令**：`python3 scripts/check_repo_hygiene.py`。

### P3-2 [`清理`] 清理与实现相悖的过期文档及滞后的 Shell 补全表
- **位置**：`docs/architecture/README.md:9,62-119`、`docs/missing-features.md:14,43,58-59`、`docs/architecture/dual-mode.md:3,30-35`、`docs/architecture/sdk.md:30-106`、`README.md:19-28`、`src/niya/doctor.nim:241-390`
- **实证依据**：
  1. `docs/architecture/README.md:9` 声称 Plan Mode 允许 `edit` 执行 `preview: true` dry run，但实际实现与测试（`tests/test_provider_agent.nim:1239-1248`）已禁用 `edit`；`L62-119` 模块表缺失 `memory.nim`、`question_json.nim`、`remote.nim`。
  2. `docs/missing-features.md:14,43,58-59` 仍把已实现的 ACP/HTTP `ask_question` 桥接、`session_ops` 下沉与 `[YOLO]` 截断标为待办，且引用的行数（`tui.nim 3,775` vs 实际 `5,067`）与 `cast(gcsafe)` 计数（`22` vs 实际 `39`）严重过期。
  3. `docs/architecture/dual-mode.md:3` 声称无远端附着客户端，与 `README.md:19-28` 均遗漏 `niya connect`；`docs/architecture/sdk.md` 遗漏 2 个选项字段与 16 个公开方法；`doctor.nim:241-390` 的 bash/zsh/fish 补全遗漏 `acp`/`rpc`/`connect`/`login` 与 `auth status`。
- **最小修复动作**：同步修正上述文档与 `doctor.nim` 补全清单（移除易过期的精确行数统计），并由 P3-1 脚本守门。
- **验收命令**：`python3 scripts/check_repo_hygiene.py && nimble test`。

### P3-3 [`清理`] 清理重构遗留死代码、未接线字段、107 处冗余导出及历史“Pi”/What 注释
- **位置**：`src/niya/config.nim:733-746`、`src/niya/browser.nim:294,343,353`、`src/niya/subagents.nim:486`、`src/niya/mcp.nim:1799`、`src/niya/program_status.nim:43`、`src/niya/provider.nim:2394,2443`、`src/niya/subagent_profiles.nim:395`、`src/niya/skills.nim:18,131-149`、`src/niya/trust.nim:25-27`、`src/niya/editor.nim:519,1088`
- **实证依据**：
  - 0 调用方死函数：`saveOAuthCredential`（`8264fb7` 移除 OAuth 登录后残留）、`browserEnvironmentForDisplay`/`browserConfigToJson`（`23fead8` 移除 `/browser` 后残留）、`evictIdleWorkers`（公有入口从未被调度调用）、`McpManager.isReady`、`ProgramStatusReporter.invalidate`、`registerApiAdapter`、`profileToJson`。
  - 未接线字段与过期注释：`Skill.allowedTools` 解析后 0 引用；`trust.nim:25-27` 仍把已实现的 `sbSeatbelt`/`sbBubblewrap` 标为 `# Reserved:`；107 个带 `*` 导出函数仅在定义文件内部调用（屏蔽了 Nim `XDeclaredButNotUsed` 死代码检测）；`editor.nim:519,1088`、`provider.nim:2394` 等残留外部“Pi”历史参照或复述 What 的注释。
- **最小修复动作**：删除上述死函数（或确认后接入 `evictIdleWorkers`）与无用导出 `*`，清理过期注释，仅在 Pi v3 JSONL 线格式兼容处保留 Pi 说明。
- **验收命令**：`nim check --hints:off --styleCheck:error src/niya.nim src/niya/sdk.nim && nimble test`。
