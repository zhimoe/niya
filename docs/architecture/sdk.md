# Embedding Niya

[src/niya/sdk.nim](../../src/niya/sdk.nim) is the supported embedding API. It runs without a TTY, does not import the TUI, and keeps each `NiyaAgent` independent. Internal modules such as `agent.nim`, `session.nim`, and `provider.nim` are implementation details; their APIs may change.

## Example

See [examples/embed_niya.nim](../../examples/embed_niya.nim):

```nim
import std/os
import niya/sdk

proc main() =
  let agent = newNiyaAgent(NiyaAgentOptions(
    cwd: getCurrentDir(),
    noMcp: true,
    persist: false
  ))
  defer: agent.close()

  discard agent.prompt("Summarize this repository.", onEvent = proc(ev: NiyaEvent) =
    case ev.kind
    of nieTextDelta: stdout.write(ev.text)
    of nieToolStart: stderr.writeLine("[tool] " & ev.toolName)
    else: discard)

main()
```

## Options

| Field | Meaning |
| --- | --- |
| `cwd`, `agentDir` | Workspace and Niya config directory (defaults: current dir, `~/.niya/agent`). |
| `projectTrusted` | Allow trusted project `.niya` configuration. |
| `model`, `provider`, `apiKey` | Model resolution and a runtime credential override. |
| `thinking` | Reasoning effort. |
| `tools` | Tool allowlist; empty means the configured defaults. |
| `permissionPrompt`, `askQuestion` | Optional callbacks for permission and question dialogs. Without a question handler the runtime hides `ask_question`. |
| `security`, `sandbox` | Permission mode (`smAuto` or `smYolo`) and independent process sandbox (`sandboxOff`, `sandboxReadOnly`, `sandboxWorkspaceWrite`). |
| `sessionPath`, `resume` | Load a saved session or the latest session in `cwd`. |
| `persist` | Write the session JSONL. Defaults to `false`. |
| `maxTurns` | Optional turn limit per prompt. Zero leaves the run uncapped. |
| `subagents` | Enable the subagent tools. |
| `noMcp` | Skip MCP startup. |
| `transport` | Injectable HTTP stream transport, useful for tests. |

## Events

`NiyaEvent` is now a variant object. Check `ev.kind` before reading branch fields.
Only tool events expose `toolName` and `toolArgs`. Only `nieUsage` and `nieRunEnd`
expose `usage`, `stopReason` and `turns`. Reading an inactive field can raise
`FieldDefect`. All events expose `text` and `isError`.

`prompt` is blocking and runs on the calling thread. `onEvent` receives:

- `nieTextDelta`, `nieThinkingDelta`
- `nieToolStart`, `nieToolUpdate`, `nieToolEnd`
- `nieUsage`, `nieNotice`, `nieCompaction`
- `nieRunEnd` (stop reason, turns, usage from the final assistant message)
- `nieError`

Only one turn or mutating session operation may be active per `NiyaAgent`; all public getters and mutating methods synchronize through `stateLock` against concurrent `prompt` and `close` calls. During a turn, `sessionId`, `sessionPath`, `searchSessions`, shell task operations, `goal`, `plan`, `planMode`, `securityMode`, `listModels` and `browserStatusJson` raise `IOError` to avoid reading changing state. Calling `close` from a callback immediately closes admission and signals cancellation. The active operation releases the runtime when it unwinds. Call `interrupt` to stop an active turn, and `close` to release the session, MCP processes, sandbox temp directory, and subagent manager.

## Sessions, models, and rewind

```nim
agent.loadSession("/path/to/session.jsonl")
discard agent.forkSession(entryId)
agent.setModel("anthropic/claude-sonnet-5-5")
agent.setThinking(tlHigh)  # tlHigh is defined in niya/types
let models = agent.listModels()
let result = agent.rewind(entryId, files = true, force = false)
```

`rewind` uses the same file-snapshot sidecar as the CLI/TUI. `prompt` uses literal text; it does not expand `@file` references. Read or attach files explicitly. Background shell tasks started through the SDK remain in-process workers (they are stopped and their logs cleaned on `close`); persistent cross-process task supervision is used by the CLI, TUI, ACP, RPC, and HTTP runtimes that can re-execute the Niya binary.

## Session controls

Use `sessionId()` and `sessionPath()` to identify the open session. `searchSessions(query, allWorkspaces = false)` limits history searches to its workspace. `securityMode()` reads the permission mode and `setSecurityMode(mode)` changes it.

Enter read-only planning with `setPlanMode(true)`. This disables `edit` (including previews) and `tool_search`. Use `planMode()` and `plan()` to inspect the current draft. `approvePlan()` returns the approved text, version and prompt. `handoffPlan(notes)` creates a new session with a handoff prompt.

`startShellTask(command)` returns the ID accepted by `readShellTaskLog(id)` and `stopShellTask(id)`. Use `listShellTasks()` for status. Completed subagent worktrees support `mergeAgentWorktree(id)` and `discardAgentWorktree(id)`. `askSideQuestion(question)` runs a separate question against session context.

## Goals

```nim
discard agent.setGoal("make the test suite pass", verifyCommand = "nimble test",
                      maxCycles = 4, maxCostUsd = 2.0)
let state = agent.goal()          # JSON null when none is set
# After prompt(), an armed goal runs its verifier and may continue the turn.
agent.pauseGoal()
agent.resumeGoal()
agent.cancelGoal()
```

The verifier is a zero-tool model call. Goal state is stored in `<session>.jsonl.goal`; `persist = false` keeps it in memory. Tool output and verifier evidence use the same taint and redaction policy as normal prompts.

## Browser automation

Browser settings mirror the `browser` object in user-scoped `settings.json`:

```nim
let status = agent.browserStatusJson()  # mode, profileDir, chrome, agentBrowser, remoteDebugReady, ...
discard agent.setBrowserConfig(%*{"mode": "profile", "headed": true, "cdp": "9333"})
discard agent.connectBrowser()          # authorize auto-connect against running Chrome
discard agent.openBrowserLogin("https://example.com")
discard agent.resetBrowserProfile()
discard agent.openBrowserDebug()
```

`setBrowserConfig` validates the mode, resolves relative paths against the agent workspace, persists user settings, and raises `ValueError` on invalid input or `IOError` when saving or connecting fails. Mutating calls require an idle agent, like other session operations. Model `bash`/`powershell` calls automatically inherit the resulting `AGENT_BROWSER_*` environment.

## Relationship to ACP and HTTP

`niya --acp` and `niya serve` use the same runtime factory underneath. They are separate transports; the SDK is the in-process facade. Do not import adapter modules from an embedded program.

## Versioning

Additive fields and event kinds are preferred. Breaking changes to `sdk.nim` require a major version bump. Pin Niya's version in your build and compile the example in CI.
