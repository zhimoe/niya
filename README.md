# Niya

<p align="center">
  <img src="brand/web/logo-transparent-512.png" alt="Niya fox logo" width="112" height="112" />
</p>

**Niya is a terminal coding agent written in Nim. Run it interactively, automate a task, or embed the runtime in your application.**

[Quick start](#quick-start) · [Interface comparison](docs/architecture/interfaces.md) · [Documentation](docs/README.md) · [Development](AGENTS.md)

[![Nim](https://img.shields.io/badge/Nim-2.4%2B%20(--mm%3Ayrc)-FFE953?logo=nim&logoColor=111)](https://nim-lang.org/)
[![Dependencies](https://img.shields.io/badge/Nimble%20deps-zero-2ea44f)](#build-from-source)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20Linux%20%7C%20Windows-blue)](#binary-packages)
[![License: MIT](https://img.shields.io/badge/License-MIT-lightgrey.svg)](LICENSE)

---

## Overview

Niya is a multi-interface coding agent runtime built for terminal workflows, editor integrations, headless automation, and embedded Nim applications. It compiles to a single native executable using only the Nim standard library and system OpenSSL, stores settings, credentials, models, skills and sessions under `~/.niya/agent`, and enforces strict security boundaries around tools, subprocesses, and untrusted tool output.

### Runtime Interfaces

| Mode | Invocation | Use Case |
| --- | --- | --- |
| **Interactive TUI** | `niya` / `niya --no-alt-screen` | Fullscreen by default, inline with `--no-alt-screen` |
| **Headless CLI** | `niya -p "..."` / `niya --mode json` | One-shot scripting and structured JSONL event streams with deterministic exit codes |
| **JSONL RPC** | `niya rpc` | Bidirectional stdin/stdout control protocol with live steering, follow-ups, tree inspection, and rewind |
| **Editor ACP** | `niya acp` | Native Agent Client Protocol v1/v2 server over stdio |
| **HTTP + SSE API** | `niya serve --port 4096` | Authenticated local HTTP API with per-session worker threads, SSE replay (`Last-Event-ID`), and interactive approval dialogs |
| **Remote terminal** | `niya connect http://127.0.0.1:4096` | Attach to the server in a fullscreen TUI or use `-p` / `--json` in scripts |
| **Nim SDK** | `import niya/sdk` | In-process [embedding API](docs/architecture/sdk.md) driving the full runtime without a TTY |

---

## Quick Start

### Install a Prebuilt Release

For macOS 11+ (Intel, or Apple Silicon with Rosetta 2) and Linux x64, run the installer below. On Windows, download the [x64 executable](https://github.com/zhimoe/niya/releases) and run `niya-windows-x64.exe`.

```sh
curl -fsSL https://raw.githubusercontent.com/zhimoe/niya/main/install.sh | sh
```

The installer downloads the latest GitHub release, verifies it against the published `SHA256SUMS`, and installs `niya` to `~/.local/bin`. Set `NIYA_INSTALL_DIR` to choose another directory, or pin a version with `NIYA_VERSION=1.0.4`. Add the install directory to `PATH`.

### Build from Source

Requires **Nim 2.4.0+** (tested on **Nim 2.4.2**, using `--mm:yrc` for thread-safe cycle collection) and OpenSSL 3.

```sh
nim c -d:release -o:niya src/niya.nim
niya --version
```

### Configure Credentials & Run

Niya reads configuration from `~/.niya/agent` by default (`%USERPROFILE%\.niya\agent` on Windows). Use `NIYA_AGENT_DIR` or `--agent-dir <path>` to change it. Existing installations should review the [migration guide and server boundaries](docs/architecture/dual-mode.md) before upgrading. Project configuration lives in `.niya/`. The examples use `niya` on `PATH`. For a local build, use `./niya` or `.\niya.exe`.

```sh
# Sign in, inspect available models, then start a session
niya auth login anthropic
niya --list-models
niya

# One-shot prompt referencing a workspace file
niya -p "Summarize @src/niya/agent.nim"
```

For a custom OpenAI-compatible endpoint, run `niya login local --base-url http://127.0.0.1:8080/v1 --model coder` with your endpoint and model ID. To validate a response against an existing schema, run `niya -p "Return repo stats" --output-schema schema.json --output-file out.json --max-cost 0.50 --timeout 120`.

```sh
# Environment diagnostics & shell autocompletion
niya doctor
mkdir -p ~/.zsh/completions
niya completions zsh > ~/.zsh/completions/_niya

# Structured JSONL stream or bidirectional RPC
niya --mode json "List files in src/"
niya --mode rpc

# Set an optional cap on agent turns per run
niya --max-turns 24 -p "Fix failing unit tests"
```

### Binary Packages

Packaging writes release artifacts to `dist/<platform>/`: macOS and Windows output single executables, while Linux outputs a `tar.gz` archive.

| Platform | Artifact | Runtime Requirements |
| --- | --- | --- |
| **macOS** | `niya-macos-<arch>` | Single executable for macOS 11+. OpenSSL 3 is linked in; uses built-in Seatbelt (`sandbox-exec`) for sandboxing. |
| **Linux** | `niya-linux-<arch>.tar.gz` | glibc 2.28+, OpenSSL 3, system CA certificates. Install `bubblewrap` (`bwrap`) for OS sandboxing. |
| **Windows** | `niya-windows-<arch>.exe` | Single `niya.exe` with OpenSSL 3 and CA certificates built in. Git for Windows provides Bash for shell tools. |

Default packaging builds x64 only. Build ARM64 artifacts with `scripts/package_arm64.py` when verifying in a UTM VM.

Pushing a `v*` tag runs the [release workflow](.github/workflows/release.yml), which checks that `src/niya/release_info.nim` matches the tag, runs the unit and integration suite, builds the macOS, Linux, and Windows x64 artifacts, smoke-tests them, and publishes them with `SHA256SUMS`. The `install.sh` script consumes those assets. See the [release checklist](docs/lessons/release-checks.md) for the manual verification steps that remain.

Verify a packaged binary with `./niya-macos-x64 --version` or `.\niya-windows-x64.exe --version` in PowerShell. See the [packaging checklist](docs/lessons/release-checks.md#打包) and [Windows console notes](docs/lessons/windows-console.md).

---

## Core Capabilities

### 1. Multi-Provider Streaming & Protocol Compatibility

- **Native Adapters:** OpenAI Chat Completions (`/v1/chat/completions`), OpenAI Responses (`/v1/responses`), Anthropic Messages (`/v1/messages`), Google Gemini (`:streamGenerateContent?alt=sse`), plus OpenAI-compatible endpoints (DeepSeek, Kimi, OpenRouter, Ollama, vLLM).
- **Resilient Wire Handling:** Multi-line `data:` SSE event assembly, automatic non-SSE plain JSON fallback across all adapters, `samplingParams` propagation, consecutive-turn merging for Gemini, and tool-result image preservation across OpenAI/Anthropic/Gemini.
- **Reasoning & Caching:** Preserves provider thinking/thought signatures across multi-turn tool calls, tracks prompt cache read/write tokens, and detects system-prompt prefix drift.
- **Enterprise Networking & Auth:** Supports `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` (case-insensitive) with `NO_PROXY` rules, bounded retries on transient errors, and `flock`-serialized OAuth token refresh.

### 2. Terminal Interface & Input Editor

- **Flicker-Free Rendering:** Full-frame diff compositor (`composeScreen` + `paintDiff`) wrapped in synchronized output (`CSI ? 2026 h/l`) with scroll-region reuse (`DECSTBM`) and `SIGTERM`/`SIGHUP` terminal state recovery. See [TUI rendering notes](docs/lessons/tui-rendering.md).
- **Unicode-Accurate Layout:** Unified grapheme-cluster display width across `visibleWidth`, `truncateVisible`, `wrapAnsiText`, and mouse cell selection (CJK, combining marks, ZWJ sequences, skin-tone modifiers, `FE0F`, and flags).
- **Streaming Markdown & Diffs:** Incremental Markdown, syntax-highlighted code blocks, GFM tables, and unified diffs without dropping mid-stream content in fullscreen mode.
- **Rich Multiline Editor:** History search (`Ctrl+R`), slash-command & symlink-safe `@file` completion, `$VISUAL`/`$EDITOR` editing (`Ctrl+G`) via `0600` temporary files, bracketed paste collapsing, live steering (`Enter`), follow-up queueing (`Alt+Enter` / `Ctrl+Q` on Windows, configurable via `app.message.followUp` in `~/.niya/agent/keybindings.json`), and interrupt-without-losing-draft (`Esc`).
- **Plan Mode, Review & Collapsible Logs:** Use `/plan [task|approve|off]` to draft and approve a plan with read-only tools (`edit` and `tool_search` are disabled, including edit previews). Drafts capture only clean final replies (`srStop` with no tool calls) and belong to the active session, so a later `/review [base-ref]` or aborted turn cannot overwrite them. Use `/expand` to toggle truncated tool output.
- **Image Attachments:** Drag PNG, JPEG, GIF or WebP files into the fullscreen prompt from a terminal that inserts the dropped paths as text. Use `Ctrl+V` or `/paste` to attach a clipboard PNG. Press `Ctrl+O` to expand the draft image list, move with the arrow keys, and remove the selected image with Delete or Backspace. Install `chafa` for thumbnails in color terminals. Without draft images, `Ctrl+O` toggles transcript details.
- **Optional Post-Edit LSP Diagnostics:** Enable `"lsp": {"enabled": true}` in `~/.niya/agent/settings.json` to lazily start configured/detected stdio language servers (`nimlangserver`, `typescript-language-server`, `pyright-langserver`, `gopls`, `rust-analyzer`) and feed post-edit compiler/type diagnostics back to the model.
- **Runtime status.** `/status` shows the session directory, context usage, token counts and process memory.
- **Local Commands & Copy:** `!cmd` runs a shell command and attaches its output to context; `!!cmd` runs locally only. Use `/diff`, `/search [query]`, `/copy`, or fullscreen mouse drag-to-copy.
- **Background shell tasks.** Enter `/tasks run <command>` to start a command and keep chatting. Use `/tasks` to browse jobs. Press Enter for live output and the exit status, X to stop a task, and P in the log view to copy the full log path. The inline interface supports `/tasks list`, `/tasks log <id>`, and `/tasks stop <id>`. In interactive sessions, models can start jobs with `background: true` on `bash` or `powershell`, then use `action: "list"`, `"log"`, or `"stop"` on the same tool. Log and stop take the returned `id`. Niya allows up to eight concurrent jobs and retains up to 32 task records per workspace. Tasks are supervised by a detached helper process and persisted under `~/.niya/agent/shell-tasks/<workspace-hash>/` (metadata plus redacted, size-capped logs), so they survive session switches and process exit and can be listed, tailed, or stopped from another Niya session/process for the same workspace. In RPC, `task_log` and `stop_task` accept a `taskId` field (falling back to `id` for older clients). Embedded SDK runtimes keep in-process task workers rather than re-executing the host binary.
- **Program Status Protocol (OSC 7501):** Niya reports work, approvals, questions, and results via OSC 7501 so compatible terminals can surface pane status. Auto-enabled in direct Rex panes; set `NIYA_PROGRAM_STATUS=1` to enable in other compatible terminals or `NIYA_PROGRAM_STATUS=0` to disable it. [Protocol notes and integration test](docs/research/program-status.md)
- **Herdr Integration:** Automatically registers live agent status (idle, working, waiting for decision) in [Herdr](https://herdr.dev/tui/docs/configuration/#custom-command-keybindings). Optional launch keybinding in `~/.config/herdr/config.toml`:

```toml
[[keys.command]]
key = "prefix+i"
type = "pane"
description = "Open Niya"
command = "niya"
```

### 3. Security Boundaries, OS Sandboxing & Transcript Safety

- **Permission mode.** `--security auto` is the default. Ordinary workspace edits can proceed even on uncommitted or non-Git files. New files in system temp directories are also allowed. Outside-workspace writes generally require approval. Protected credential, Git and agent metadata writes require a separate decision. Without an approval channel a required approval blocks the operation. HTTP, ACP and RPC hosts can answer approval requests.
- **Web research.** Auto mode can open exact HTTPS search results in the same turn without an extra prompt. Links with queries, fragments, credentials or explicit ports still follow normal checks. Explicit rules and redirect checks remain active.
- **Model shell.** In auto mode, ordinary commands run directly. Commands classified as dangerous or matching an ask rule require approval. Large foreground output is streamed to a private temporary file with a bounded head+tail preview. Select `--sandbox read-only` or `--sandbox workspace-write` for OS process isolation. The default is `off`. Restricted subprocess execution is implemented on macOS and Linux.
- **Changing permissions.** Use `/mode status`, `/mode auto`, `/mode yolo`, or Shift+Tab in the interactive editor. `--yolo` selects `--security yolo` at startup. YOLO skips ordinary file and Shell approval prompts. Explicit ask and deny rules, protected file writes, credential-access Shell commands (`auth.json`, SSH keys, `.aws/credentials`, etc.), and an explicitly enabled sandbox still apply. Limit available tools with `--tools read,grep,find,ls` or `--no-tools`. User-scoped `permissions.allow`, `ask` and `deny` lists match tool/target patterns such as `write(docs/**)` and `mcp(mcp__github__*)`. MCP rules apply at invocation, including after deferred discovery. [Permission implementation](src/niya/trust.nim)
- **OS Process Sandbox (`--sandbox read-only` | `--sandbox workspace-write`):**
  - **macOS (Seatbelt):** Denies `$HOME` reads broadly and denies all network access; selectively permits the workspace, private scratch directory, and read-only toolchain paths while explicitly blocking `agentDir`, `.ssh`, `.aws`, `.kube`, `.gnupg`, `.netrc`, and `.git/hooks`/`config` writes.
  - **Linux (`bubblewrap`):** Fails closed with strict `--unshare-user --unshare-ipc --unshare-pid --unshare-net`, masks `$HOME` behind a read-only tmpfs, and selectively binds only the workspace, scratch, and toolchain directories.
- **Atomic Credential Storage:** `auth.json` is written to a `0600` temporary file before writing secret bytes and atomically moved into place.
- **Transcript safety.** By default Niya redacts recognized credential patterns from final tool-result text and diffs before recording the result. It frames external tool-result text when building model requests. Live Shell output and incremental tool events can contain original text. The user-level `safety` settings control redaction and framing. [Transcript safety](docs/architecture/transcript-safety.md)

```json
{
  "safety": {
    "taintData": true,
    "redactSecrets": true
  }
}
```

### 4. Session Trees, Crash-Safe Rewind & Checkpoints

- **Pi v3 JSONL + Single-Writer Lock:** Resumes, branches, compacts, and exports (HTML/Markdown/JSONL) Pi v3 sessions. OS-backed file locks guarantee one writer per session and release cleanly on exit or crash; malformed lines are reported and preserved without corrupting subsequent writes.
- **Long runs:** The primary agent continues through tool calls and automatically compacts old context near the model's token threshold. Set `--max-turns`, `--max-cost`, or `--timeout` to cap a run. Repeated tool-call detection is enabled by default.
- **Persistent Usage Accounting:** Tracks and restores token/cost usage across assistant turns, context compaction, Goal verifier checks, and subagents across session reloads.
- **Rewind & Recovery:** Eligible `write`/`edit` mutations record before/after snapshots beside a persisted session (`<session>.jsonl.files/`). The per-file snapshot limit is 8 MiB for each version. Interrupted multi-file rewinds preserve a recovery journal instead of half-moving the conversation branch.

Use `niya log` to find an entry ID. Preview the rewind with `--dry-run` before restoring files. The following lines show command syntax.

```text
niya log                                  # inspect the session tree
niya rewind <entry-id>                    # restore branch + tracked files
niya rewind <entry-id> --dry-run          # preview restored/deleted files
niya rewind <entry-id> --no-files         # move conversation branch only
niya rewind <entry-id> --force            # overwrite user-modified files too
niya rewind recover status                # inspect a pending recovery journal
niya checkpoint export <session> <dir>    # export session and eligible snapshots
niya checkpoint import <dir>              # resume in another workspace/machine
```

Checkpoint export redacts known secrets in session text and skips matching snapshot blobs. Other blobs retain their original bytes. Review the bundle before sharing it.

Inside the TUI, `/tree`, `/rewind`, `/fork`, `/resume`, and `/compact` expose the same branch engine.

### 5. Subagents, Goal Mode, Hooks & MCP

- **Subagents (`--subagents`):** Run parallel or nested workers (up to depth 2, four at once) via `spawn_agent` (single `task` or a batch `tasks` array), `send_agent` (`mode: followup|steer`), `list_agents`, `wait_agent`, `answer_agent`, `cancel_agent`, and `/agents` (`send|steer|answer|stop|merge|discard|report`). Built-in profiles `scout`, `reviewer`, and `worker` complement `general`/`explore`; custom Markdown profiles live in `~/.niya/agent/agents/*.md` (and trusted `.niya/agents/*.md`). Supports `context: fork`, `output_schema` JSON Schema validation, and `isolation: worktree` (stored outside `agentDir` so worktree subagents compose cleanly with `--sandbox`). After review, `/agents merge <id>` closes the idle worker, verifies both trees are clean and on expected branches (refusing detached HEADs, active turns, and Plan Mode), and merges with `--no-ff`; `/agents discard <id>` closes the idle worker and removes the worktree and branch. A child can block on `ask_parent`; the parent answers with `answer_agent`, and `wait_agent` returns early when a question is pending (pausing the 120s run timer while waiting for an answer). Permissions strictly narrow (including propagating read-only restrictions to nested spawns), and idle completed workers are reclaimed by pool cap and TTL. When using an explicit `--tools` allowlist, include `wait_agent` and `answer_agent` so the parent can discover and answer questions.

```markdown
---
description: Reviews a diff for correctness bugs
tools: [read, grep, bash]
mode: read-only
model: deepseek/deepseek-reasoner
thinking: low
max_turns: 30
isolation: worktree
output_schema: ./schemas/review.json
---
You review; you never edit. Quote the lines you rely on.
```

- **Goal Mode (`--goal "<condition>"` / `/goal`):** Runs a zero-tool verifier with recent tool/file evidence and workspace diffs before completing a run; failed checks feed structured feedback back into the loop until satisfied or a configured limit is reached. Available in TUI, CLI, RPC, HTTP, ACP, and SDK. See [Goal mode](docs/architecture/goal-mode.md).
- **Lifecycle Hooks:** Shell commands at `user_prompt`, `before_tool`, `after_tool`, and `stop` that receive JSON on stdin and `NIYA_HOOK_*` variables, execute under the active sandbox without inheriting API keys, and obey redaction/taint rules. Project hooks require user opt-in (`hooks.allowProject`). See [Hooks](docs/architecture/hooks.md).
- **MCP (stdio & Streamable HTTP + OAuth):** Manage servers with `niya mcp list|add|remove|login|logout|reconnect|enable|disable` (and `/mcp` in the TUI). Supports OAuth discovery, dynamic client registration, per-tool enable/disable, deferred tool discovery (`tool_search`), resource reads and resource templates (`list_mcp_resources`, `list_mcp_resource_templates`, `read_mcp_resource`), and lazy startup (`"lazy": true` in `mcp.json` or `niya mcp add --lazy`; connects on the first `tool_search` or resource request). Server `notifications/tools/list_changed` notifications refresh `tools/list` and update the tool registry for the next model turn, and MCP `structuredContent` results are preserved as JSON alongside text content. For example, `pi-web-access` (Node ≥ 22.19) exposes web search and page fetch through `npx -y pi-web-access` with `exposure: "direct"`; see the [integration note](docs/research/agent-integrations.md#pi-web-access-mcp网页检索与抓取). Stdio MCP servers inherit the active sandbox, so network-dependent servers need an unsandboxed run or an HTTP MCP endpoint.
- **Browser automation (`agent-browser`):** Niya injects the `AGENT_BROWSER_*` environment, `AGENT_BROWSER_SKILLS_DIR` (when present), and `<agent-dir>/bin` on `PATH` into model `bash`/`powershell` calls, background shell tasks, and `!` shell commands so the shared `agent-browser` CLI and skill work without manual setup. Configure user-scoped `browser` in `~/.niya/agent/settings.json` (`mode`: `auto-connect` default, `profile`, `cdp`, or `isolated`; `headed`, `cdp`, `profileDir`, `executablePath`). `auto-connect` reuses the running Chrome/Edge login through remote debugging with strict tab pinning; `profile` uses `~/.niya/agent/browser-profile`, switching to CDP port `19222` while a dedicated login window is open; `isolated` runs an ephemeral browser. `niya doctor` reports browser readiness, and RPC/HTTP/SDK expose status, config, login, connect, reset, and debug controls. Browser automation requires an unsandboxed run (`--sandbox off`, the default) because OS sandboxes deny network access and mask `$HOME`. See [browser integration notes](docs/research/agent-integrations.md#浏览器控制与-agent-browser-访问).

### 6. Local HTTP + SSE Server & Editor ACP

See [Desktop Host API v1](docs/architecture/desktop-host-api.md) for `--print-ready`, capabilities, session recovery, questions, steering and diffs.

```sh
# Start local API server (binds 127.0.0.1 by default, prints random Bearer token)
niya serve --port 4096
```

In another terminal, set `NIYA_HTTP_TOKEN` to the server token. Use the remote client or the HTTP API below. The HTTP example uses Python 3 to extract the session ID.

```sh
niya connect http://127.0.0.1:4096 --list
niya connect http://127.0.0.1:4096
```

```sh
api=http://127.0.0.1:4096/v1
auth="Authorization: Bearer ${NIYA_HTTP_TOKEN:?Set the server token first}"
id=$(curl -fsS -H "$auth" -H 'Content-Type: application/json' -d '{}' "$api/sessions" |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["sessionId"])')
session="$api/sessions/${id:?Session creation failed}"
curl -fsS -H "$auth" -H 'Content-Type: application/json' \
  -d '{"text":"Summarize the project"}' "$session/prompt"
curl -fsSN -H "$auth" "$session/events"
```

The event stream stays open. Stop curl with Ctrl+C. To release an idle session, run `curl -fsS -H "$auth" -X POST "$session/close"`.

In the remote TUI, use `/detach` to leave a turn running and `/close` to release an idle session. Press Esc to cancel. Sending text while busy steers the turn. Use `/followup` to queue work. The server owns tool execution, the model, MCP connections and workspace. See the [remote guide](docs/architecture/dual-mode.md) for session ownership, images, approvals and recovery.

- **Concurrency & Backpressure:** Session initialization (including MCP connections) runs off the HTTP event loop; each session serializes turns and mutations on its own worker thread (`409` while busy, `POST /cancel` to interrupt). SSE streams support `Last-Event-ID` replay (512-event window), bounded per-session subscriber caps, per-write timeouts, and `resync_required` signals.
- **Endpoints:** `/v1/health`, `/v1/models`, `/v1/admin/shutdown`, and per-session `/prompt`, `/cancel`, `/events`, `/dialogs`, `/messages`, `/tree`, `/stats`, `/model`, `/thinking`, `/compact`, `/fork`, `/close`, `/rewind`, `/rewind/plan`, `/rewind/journal`, and `/goal`.
- **Network Note:** `niya serve` serves plaintext HTTP; place it behind a TLS reverse proxy if binding remotely with `--host` and `--allow-remote`.
- **ACP:** `niya --acp` negotiates ACP v1 or v2 over stdio on a shared session/permission/tool engine.

### 7. Headless Exit Codes

Print (`-p`) and JSONL (`--mode json`) runs use the process exit codes below. In JSONL mode, final output validation happens after `agent_end`. A validation failure adds a `schema_error` event and sets exit code 6. The validator implements a Schema subset; `const` is enforced, and unsupported validation keywords are rejected before the model runs. [Validator](src/niya/jsonschema.nim)

| Code | Meaning |
| --- | --- |
| `0` | Completed normally |
| `1` | Error |
| `2` | Model output truncated (`length`) |
| `3` | Reached `--max-turns` limit |
| `4` | Reached `--max-cost` USD budget limit |
| `5` | Reached `--timeout` wall-clock limit |
| `6` | Final output failed `--output-schema` validation |
| `130` | Aborted / cancelled |

---

## Testing & Verification

```sh
nim check --hints:off --styleCheck:error src/niya.nim
python3 scripts/check_repo_hygiene.py
nimble unit   # Fast checks without rebuilding the CLI
nimble test   # Release build, unit tests and integration tests
```

See [AGENTS.md](AGENTS.md) for SDK checks, platform-specific tests and optional integrations. The [CI workflow](.github/workflows/ci.yml) defines the automated matrix.

## Documentation

- [Website source](website/) — static home and documentation pages. Preview from the repository root with `python3 -m http.server 8765 --bind 127.0.0.1 --directory website`, or serve `website/` as the document root for `niya.zhi.moe`. Directory indexes serve `/doc/` from `doc/index.html`.
- [Documentation index](docs/README.md) — architecture, lessons learned, and research
- [Architecture overview](docs/architecture/README.md) — module boundaries and runtime lifecycle
- [Embedding SDK](docs/architecture/sdk.md) — driving Niya from Nim code
- [Transcript safety](docs/architecture/transcript-safety.md) · [Hooks](docs/architecture/hooks.md) · [Goal mode](docs/architecture/goal-mode.md)
- [TUI rendering conventions](docs/conventions/tui-rendering.md) · [TUI troubleshooting](docs/lessons/tui-rendering.md) · [Runtime defect lessons](docs/lessons/runtime-defects.md) · [Release checks](docs/lessons/release-checks.md)
- [Open issues and validation gaps](docs/missing-features.md)

## License

Niya is distributed under the [MIT License](LICENSE).
