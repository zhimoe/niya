# Niya architecture

See [dual-mode operation and migration](dual-mode.md) and the [activity display reference](../conventions/tui-activity-spec.md).

## Runtime

The CLI loads user settings, resolves project trust, and loads the permitted workspace configuration. It opens a session and selects the TUI, print mode, JSONL stream, or stdio RPC. The CLI, ACP, HTTP and SDK construct the runtime through `runtime_factory.nim`. Only terminal clients need the dock renderer.

The agent expands file references, skills, and prompt templates (while `literalPrompt = true` skips expansion and still preserves attached `extraImages` across ACP, HTTP, and queued prompts). It combines the active session branch with instructions and tool schemas, repairing any incomplete tool transactions left by a prior crash, then sends the request to the selected provider. Provider adapters translate requests and responses into shared message and stream event types, subtracting `cached_tokens` from `inputTokens` across OpenAI, DeepSeek, and Gemini so cost and context accounting do not double-count cached prefixes. Consecutive built-in read-only tool calls (`read`, `ls`, `find`, `grep`) execute concurrently in bounded worker threads and commit their results in deterministic call order; mutating and interactive tools run sequentially. The fullscreen TUI, RPC and ACP frontends run each turn on a background `turn_runner.nim` thread so UI input, scrolling, cancellation, and modal dialogs stay decoupled from blocking provider and tool I/O without monkey-patching provider idle callbacks.

Auto-compaction triggers on provider-reported token usage (falling back to character heuristics after a compaction boundary), budgets carried verbatim user messages against the active context window to prevent re-compaction loops, scales the retained split budget when reported tokens exceed character estimates, and tracks touched files from `read`, `write`, and single- or multi-file `edit` calls (ignoring failed calls and `preview: true` dry runs). Read-only Plan Mode restricts active tools to `PlanReadOnlyTools` (excluding both `edit` and `tool_search` so external mutating MCP tools cannot be activated), captures plan drafts only on clean `srStop` replies with no tool calls, restores the active draft from the selected session’s `.plan` sidecar and clears it when leaving Plan Mode, and re-applies restrictions across `/reload`.

The terminal interface renders stream events above the editor. Fullscreen mode keeps a bounded transcript (`DefaultMaxTranscriptLines = 20_000`) above a fixed input dock, pruning oldest rows while keeping segment indices and sticky headers consistent. Resuming a session or selecting a branch rebuilds the transcript from the active entries. Niya records the branch cursor beside the Pi-compatible JSONL and ignores it once that log changes. Active-branch context reconstruction is cached by session revision, and session listing streams JSONL headers/metadata with an `(mtime, size)` cache.

RPC reads stdin on a dedicated thread using a blocking EOF sentinel on channel close so rapid shutdown cannot drop EOF. The agent thread processes prompt controls while waiting for provider data or a dialog response. Commands that change the session run after the active prompt settles.

## Configuration and ownership

The CLI owns argument validation for the terminal, RPC, ACP and HTTP entry points. Configuration resolves from the user agent directory and trusted project files, with explicit process options layered on top. Provider selection and tool discovery consume the effective configuration. Execution checks the enabled tool list and the current security policy at the tool boundary, including for deferred tools.

Each runtime owns its active session, provider registry, tools, MCP connections and sandbox resources. `runtime_factory.nim` builds a bundle for ACP, HTTP and the SDK; `src/niya.nim` closes both the initial and any `/reload`-replaced `mcpManager` on exit. Closing a bundle releases the session writer lock, MCP/LSP child processes (reaped with `waitForExit`), sandbox scratch and subagent workers. HTTP worker threads mark `asyncdispatch` usage across both provider streaming and Streamable HTTP MCP/OAuth clients so selector/IOCP handles are cleaned up on thread exit. The HTTP adapter gives each session its own worker thread and bounds concurrent sessions and event history.

The runtime defaults to `auto` permissions and an `off` process sandbox. The TUI can switch the active permission mode between `auto` and `yolo`. File tools apply path checks, `expectedContent` conflict guards, and atomic new-file creation (`createHardlink` / `MoveFileW`) directly. In `yolo` mode, explicit `deny` rules still block execution and `ask` rules still require approval. Protected metadata writes and Shell commands accessing credential stores require `paSensitiveFile` approval. Shell commands, stdio MCP and hooks use the process sandbox when enabled; spilled foreground shell logs are written inside `sandboxTempDir` when sandboxed so `read`/`grep` can inspect them within the sandbox boundary. With a non-off sandbox, stdio MCP servers inherit network denial and a masked home directory, so a network-dependent server such as `pi-web-access` requires the default unsandboxed run or an HTTP MCP endpoint. Model requests and configured HTTP MCP use Niya's HTTP client. User-scoped `browser` settings (`settings.json`) select `auto-connect`, `profile`, `cdp`, or `isolated` agent-browser access; project settings cannot override executable paths or profiles, and `browser.nim` injects the resulting `AGENT_BROWSER_*` environment plus `<agent-dir>/bin` into tool and user shell processes. Browser access needs the default unsandboxed run because the sandbox denies network access and masks the profile home. Keep approval, OS process isolation, transport authorization and transcript redaction distinct when reviewing a new entry point.

## Sessions and file rewind

The session is an append-only Pi v3 JSONL tree. Each saved session has one writer. Pi-compatible messages and parent links stay in JSONL. Niya keeps the branch cursor, file snapshots, goals and prompt identity in sidecars.
An unknown Pi entry with an ID and type stays in the tree and in forks with its original payload. The model context uses supported message and compaction records.

`write` and `edit` produce before/after mutations. The runtime stores file bytes by SHA-256 in `<session>.jsonl.files/blobs/` and associates them with the tool-result entry in `index.jsonl`. Rewind finds the common ancestor of the source and target. It undoes tracked changes along the source path, reapplies changes along the target path and then moves the session cursor. A content check before each file operation protects subsequent user edits by default. The rewind journal records the intended file operations; if any file restore or deletion fails, Niya leaves the session branch cursor unchanged, records per-file outcomes (`partial_failure`) in the journal, and exposes one-click journal resume, rollback, inspection, and clearing through `session_ops.nim` across CLI (`niya rewind recover`), TUI (`/rewind resume|rollback|clear`), RPC (`recover_rewind_journal`), and HTTP (`POST /rewind/journal`).

Checkpoint export bundles the session and its snapshots, redacts known credential patterns in session text, and omits snapshot blobs that match those patterns. Shell commands, MCP tools and editors have their own write paths outside the file snapshot mechanism. See the [rewind commands](../../README.md#4-session-trees-crash-safe-rewind--checkpoints).

## Child processes

The interactive runtime owns a shell task manager. CLI/ACP/HTTP/RPC runtimes use a workspace-keyed store under `<agentDir>/shell-tasks/<workspace-hash>/` and launch each task through a detached `niya --internal-shell-task-supervisor <spec>` helper that owns the child process, streams redacted and size-capped logs, records exit/timeout/cancelled state via atomic metadata updates, and polls a stop marker for cross-process cancellation. A store file lock allocates monotonic IDs, enforces the eight-running/32-record limits, and prunes the oldest finished records. Switching sessions or exiting does not stop persistent tasks; another Niya process for the same workspace can list, tail, or stop them. The embedded SDK constructs an in-memory manager whose worker threads stop and clean logs on close. Model and user shell calls use the existing permission and sandbox checks, and log previews returned to the model pass through the ordinary tool-output redaction and framing.

The subagent manager launches a worker through a private JSONL pipe and serializes all job-table and state access under `pollLock` (strict lock hierarchy `pollLock -> ioLock | questionLock`; lazy manager creation is synchronized by `AgentRuntime.statusLock`). Profiles narrow the inherited tool list and permissions; legacy `mode: strict|ask` profiles map to `read-only`, and read-only parent contexts (`workspaceReadsOnly` / `sandboxReadOnly`) propagate to nested spawns while stripping `write`/`edit`. A worker starts from a task or a forked context (trimming any trailing in-flight `spawn_agent` recovery stub so the child does not inherit a fake interrupted-tool error), can persist a linked session, and can accept follow-ups on the same workspace. `spawn_agent` also accepts a batch `tasks` array, validated as a unit against the four-running/12-per-run limits. `send_agent(mode: "steer")` writes a `{"type":"steer","run":N}` frame; the worker drains matching generations at turn boundaries, preserves frames queued for future generations, enqueues them as literal steering prompts, and acknowledges with `steer_ack`. Every worker also gets `ask_parent`: it sends a `question` frame and blocks until the parent writes a matching `answer`; while waiting, the 120 s run timeout pauses in favor of the question timeout (`SubagentQuestionTimeoutSeconds`), and timeout or cancellation emits `question_closed` so the parent clears `pendingQuestions`. `wait_agent` returns early while a question is pending, and `answer_agent` answers it. The child-only `ask_parent` tool is injected regardless of the profile tool list. Nested spawning is opt-in per profile and depth is capped. Background jobs report to the owning runtime, which closes its worker processes on shutdown.

Git worktree isolation starts from the parent's committed `HEAD`. Niya removes unchanged worktrees and reports changed ones with their branch and diff summary for review (using `git status --porcelain --untracked-files=normal`). After review, `/agents merge <id>` closes the idle worker before removal, verifies that the parent is on a branch (not detached `HEAD`), the worktree `HEAD` still points to the job branch, and both trees are clean, then merges with `--no-ff` and removes the worktree/branch. `/agents discard <id>` closes the idle worker and removes the worktree/branch (and can also retry cleanup if a prior merge succeeded but removal failed); both commands are refused for running jobs, during active turns, and in read-only Plan Mode. Structured reports are validated against the profile's JSON Schema subset (including `const`, boolean `items`, and preflight rejection of unknown, unsupported, or empty constraints). See the [subagent commands and profiles](../../README.md#5-subagents-goal-mode-hooks--mcp).

## Clients and extension points

- The [Nim SDK](sdk.md) exposes `NiyaAgent`, options, events and turn controls, serializing all public access under `stateLock`.
- ACP negotiates v1 or v2 on stdio, deduplicates the active session in `session/list`, and routes client permission requests through the runtime.
- The loopback HTTP server gives each session a worker thread that exclusively owns `AgentRuntime` access; the worker serializes runtime access. Operations that require an idle session return `409` while busy. Selected reads, including goal status, can use cached metadata. Closing a session awaits worker exit and active SSE/RPC callers asynchronously without blocking the event loop, then explicitly destroys the session's channel and locks. Permission dialogs and agent events flow over SSE; reconnect uses `Last-Event-ID` over a bounded 512-event history, and either a stale cursor (`history_truncated`) or a slow-client queue overflow (`queue_overflow`) emits an explicit `resync_required` event. See the [HTTP entry points](../../README.md#6-local-http--sse-server--editor-acp).
- The [Desktop Host API v1](desktop-host-api.md) documents readiness, session controls, dialogs, diffs and SSE recovery for desktop hosts.
- [Transcript safety](transcript-safety.md) documents tool-result framing and credential redaction. [Hooks](hooks.md) and [Goal mode](goal-mode.md) document the lifecycle events, verifier and configuration contracts. See the [interface matrix](interfaces.md) and [open issues](../missing-features.md).

## Modules

| File | Responsibility |
| --- | --- |
| `src/niya.nim` | Parse CLI arguments, initialize the runtime, and select the output mode. |
| `src/niya/agent_events.nim` | Shared event types, image format detection and goal prompts. |
| `src/niya/clipboard.nim` | Native clipboard writers and OSC 52 encoding. |
| `src/niya/headless.nim` | Print and JSONL runners, output schema checks and output files. |
| `src/niya/http_runtime.nim` | Proxy resolution and per-thread TLS and dispatcher ownership. |
| `src/niya/ssl_trust.nim` | Build TLS contexts; embed the CA bundle and materialize it on Windows. |
| `src/niya/memory.nim` | User memory storage and retrieval. |
| `src/niya/network_policy.nim` | Validate public HTTP destinations and DNS results. |
| `src/niya/question_json.nim` | Decode question options and validate dialog answers. |
| `src/niya/remote.nim` | Attach a terminal or print client to an HTTP session. |
| `src/niya/shared_mutex.nim` | Release synchronization primitives with their final owner. |
| `src/niya/tool_output.nim` | Construct tool success and error messages. |
| `src/niya/tui_dock.nim` | Shared terminal input, transcript, status and activity rendering. |
| `src/niya/web_fetch.nim` | Bounded HTTP requests, redirect checks, JSON selectors and web search. |
| `src/niya/cli_options.nim` | Validate shared CLI, ACP and HTTP option values. |
| `src/niya/config.nim` | Load settings, models, credentials, and project instructions. Resolve `$ENV` and `!command` config values. |
| `src/niya/catalog.nim` | Embed the offline curated model catalog (OpenAI, Claude, DeepSeek, Qwen, Gemini), sync `models.dev` into `models-store.json`, and validate custom provider parameters. |
| `src/niya/trust.nim` | Resolve project trust and enforce workspace and command permissions. |
| `src/niya/types.nim` | Define messages, content blocks, stream events, and Pi v3 JSON codecs. |
| `src/niya/provider.nim` | Register provider adapters, stream SSE responses, resolve credentials, and retry eligible requests. |
| `src/niya/auth_wizard.nim` | Shared interactive login and custom provider setup wizard (4 primary providers + Other, `$EDITOR` validation/rollback) for CLI and TUI. |
| `src/niya/tools.nim` | Register workspace tools and handle file edits, shell execution, search, and deferred tool discovery. `write`/`edit` return raw before/after mutations for snapshots; `edit` accepts `files` for atomic multi-file precheck and rollback; foreground shell output spills to a private file with a bounded preview. Shell and user shell environments add `AGENT_BROWSER_*` variables and `<agent-dir>/bin` on `PATH` through `browser.nim`. |
| `src/niya/browser.nim` | Discover Chrome/Chromium/Edge and the `agent-browser` CLI, detect remote debugging ports, build persistent-profile/CDP/auto-connect/isolated environment, authorize connections, manage the dedicated login window and profile reset, and serialize status/config for doctor, RPC, HTTP, and SDK. |
| `src/niya/process_io.nim` | Spawn subprocesses, drain their pipes, apply cancellation and timeouts, and support streamed capture without retaining the full output. |
| `src/niya/shell_tasks.nim` | Own background Shell jobs (in-process legacy/SDK mode and persistent detached-supervisor store), stream redacted logs to disk, and expose live tails, status, and cross-process stop. |
| `src/niya/file_snapshots.nim` | Store content-addressed before/after file snapshots beside a session JSONL; maintain the change index and rewind journal. |
| `src/niya/rewind.nim` | Compute LCA undo/redo plans and restore/delete tracked files before moving the session branch. |
| `src/niya/checkpoint.nim` | Export and import session + snapshot bundles, redacting known secret patterns. |
| `src/niya/sha256.nim` | Pure Nim SHA-256 for content addressing. |
| `src/niya/event_json.nim` | Pi-compatible JSON event encoder with an injectable sink. |
| `src/niya/state_json.nim` | Transport-neutral model, state, context-usage, and prompt JSON. |
| `src/niya/session_ops.nim` | Shared transport-neutral session, model, thinking, compaction, goal, and rewind operations used by TUI, RPC, HTTP, ACP, and SDK. |
| `src/niya/turn_runner.nim` | Background turn worker that streams `AgentEvent`s and bridges interactive ask/permission dialogs to TUI, RPC, and ACP event loops. |
| `src/niya/runtime_factory.nim` | Build a runtime without the TUI for the SDK, ACP, and HTTP. |
| `src/niya/sdk.nim` | Public embedding API (`NiyaAgent`, options, events). |
| `src/niya/acp.nim` | ACP v1/v2 stdio adapter with per-connection version negotiation. |
| `src/niya/serve.nim` | Loopback HTTP API, SSE fan-out, and per-session worker threads. |
| `src/niya/subagent_profiles.nim` | Discover Markdown agent profiles and narrow parent permissions. A declared `output_schema` must resolve to a supported JSON object. An invalid profile blocks the entire spawn batch before any worker starts. |
| `src/niya/subagents.nim` | Supervisor for foreground/background workers, batch spawn, follow-up and steer frames, child questions, nested workers, worktrees, reports, worktree merge/discard, and the spawn/send/list/wait/answer/cancel tools. |
| `src/niya/subagent_worker.nim` | Private child entry point: profile tools, `ask_parent`, optional persisted session, sandbox, context fork, structured report validation, follow-up/steer/answer routing, and run-generation tracking. |
| `src/niya/jsonschema.nim` | Validate headless output and structured sub-agent reports against a JSON Schema subset, enforce `const`, and report unsupported validation keywords. |
| `src/niya/worktree.nim` | Create, summarize, keep, merge, and remove isolated Git worktrees. |
| `src/niya/redaction.nim` | Detect known token formats and redact complete credentials from external text and structured reports. |
| `src/niya/taint.nim` | Frame external tool output for provider requests without changing stored session text. |
| `src/niya/hooks.nim` | Run user-scoped shell hooks for prompts, tool calls, and run-stop decisions. |
| `src/niya/goal.nim` | Persist goal state beside the Pi JSONL file and expose the goal JSON codec. |
| `src/niya/plan_state.nim` | Persist Plan Mode draft and approval state beside the Pi JSONL file (`.plan` sidecar). |
| `src/niya/mcp.nim` | Connect to stdio and Streamable HTTP MCP servers, lazy-connect on demand, refresh tools after `list_changed` notifications, preserve structured results, and expose tools, resources, and resource templates. |
| `src/niya/skills.nim` | Discover skills and prompt templates and expand their arguments. |
| `src/niya/prompt.nim` | Assemble tools, instructions, project context, skills, and MCP metadata into the system prompt. |
| `src/niya/session.nim` | Read and write Pi v3 JSONL sessions, manage branches, and export transcripts. |
| `src/niya/storage_paths.nim` | Use extended Windows paths for session, snapshot and checkpoint I/O while keeping paths in stored data and CLI output portable. |
| `src/niya/agent.nim` | Run model and tool turns, manage queued messages, and compact history. |
| `src/niya/loopguard.nim` | Detect repeated identical tool calls and emit warnings or stop runaway loops. |
| `src/niya/workspace_diff.nim` | Capture staged, unstaged, and untracked Git workspace changes for `/diff`, `/review` and goal verification, including base-ref comparison for review. |
| `src/niya/amber_theme.nim` | Amber dark and light 256-color / truecolor terminal palettes and theme selection. |
| `src/niya/brand.nim` | Brand mark, spinner frames, and wordmark constants. |
| `src/niya/herdr.nim` | Report interactive agent state (idle, working, blocked) to Herdr panes. |
| `src/niya/utf8.nim` | UTF-8 validation, safe truncation boundaries, and JSON UTF-8 encoding. |
| `src/niya/program_status.nim` | Publish OSC 7501 state updates for compatible interactive terminals. |
| `src/niya/doctor.nim` | Check local runtime prerequisites and generate shell completions. |
| `src/niya/lsp.nim` | Obtain post-edit diagnostics from configured or detected language servers. |
| `src/niya/release_info.nim` | Build version metadata constant (`NiyaVersion`). |
| `src/niya/terminal_io.nim` | Decode POSIX and Windows console input, measure terminal width, and handle clipboard output. |
| `src/niya/keybindings.nim` | Load the follow-up shortcut from Niya’s keybinding configuration. |
| `src/niya/editor.nim` | Edit multiline input and manage history, paste markers, and autocomplete. |
| `src/niya/markdown.nim` | Render Markdown, tables, syntax-highlighted code, and streamed response blocks. |
| `src/niya/file_preview.nim` | Parse clickable file references and `path:line` suffixes, encode/parse `file://` links, load sanitized read-only preview content, and render the in-TUI preview pane. |
| `src/niya/tui.nim` | Render the transcript and editor, dispatch slash commands, and handle interactive input during replies. |
| `src/niya/viewport.nim` | Compose fullscreen frames, manage the scroll position, and compute terminal row differences. |
| `src/niya/rpc.nim` | Receive JSONL commands and send responses, agent events, and dialog requests. |
| `src/niya/sandbox.nim` | Configure Seatbelt or bubblewrap and clean up private scratch directories. |
| `src/niya/mcp_oauth.nim` | Discover HTTP authorization servers, run PKCE login, and manage OAuth credentials. |

## Integration points

The provider registry accepts `ApiAdapterProc` adapters and an injectable `HttpStreamTransport`. Tests can supply a transport that emits mock SSE events. The security policy accepts a `CommandSandboxProc` to wrap executable and argument lists before launch.

MCP tools with `deferred` or `codemode` exposure are available through `tool_search`. This keeps their schemas out of the initial prompt until the agent activates them. Servers marked `"lazy": true` defer transport startup until the first `tool_search` or resource request; dynamic tool-list notifications (`notifications/tools/list_changed`) are polled/handled between calls and refresh the registry before the next model turn. Resource templates come from `resources/templates/list`, and MCP `structuredContent` is appended as JSON text when it is not already duplicated by the text content.

## Where behavior is verified

| Surface | Regression coverage |
| --- | --- |
| Runtime, provider streaming, persistence, SDK | The [Nim suite](../../tests/test_all.nim) exercises these modules and starts the compiled CLI for end-to-end cases. Mock providers exercise message replay, compaction, retries and stop reasons. |
| Configuration and remote sessions | [Directory isolation](../../tests/check_independent_home.py) and [remote client](../../tests/check_connect.py) cover migration boundaries and server attachment. |
| Terminal and file rewind | [PTY scrolling and input](../../tests/check_tui_scroll.py) and [PTY rewind](../../tests/check_tui_rewind.py) exercise submitted frames, keyboard and mouse input, and rewind confirmation. [Windows console](../../tests/check_windows_console.py) covers the native console path. |
| File links and preview | [TUI unit tests](../../tests/test_tui_markdown_rpc.nim) cover path parsing, OSC 8 hit-testing, sanitized loading, and split/overlay composition; [PTY preview](../../tests/check_tui_preview.py) covers clicking links, scrolling, closing, and narrow-terminal fallback. |
| Client adapters and background tasks | [ACP](../../tests/check_acp.py), [HTTP/SSE](../../tests/check_http.py), [subagents](../../tests/check_subagent_advanced.py) and [Goal/hooks](../../tests/check_goal_hooks.py) drive the built executable with local fixtures. |
| Browser automation | [Browser unit tests](../../tests/test_browser.nim) and [RPC/doctor checks](../../tests/check_browser.py) cover config scope, environment modes, discovery, reset safety, and status; [HTTP checks](../../tests/check_http.py) cover `/v1/browser` routes. |
| Binary distribution | The [release checklist](../lessons/release-checks.md#打包) covers build targets, archive contents and smoke tests of the packaged executables. |
