# Shell hook lifecycle tests.

import std/[json, os, strutils, times, unittest]
import ../src/niya/[config, hooks, trust, types]

proc runScript(command: string, event = heBeforeTool, toolName = "bash",
               timeoutMs = 5000): HookResult =
  let root = getTempDir() / ("niya_hooks_" & $nowUnixMs())
  createDir(root)
  defer: removeDir(root)
  var settings = defaultSettings()
  settings.hooks.enabled = true
  let policy = newSecurityPolicy(root, root / "agent", smYolo)
  let spec = HookSpec(matcher: "*", command: command, timeoutMs: timeoutMs)
  let inv = HookInvocation(event: event, settings: settings, policy: policy,
    cwd: root, sessionId: "test-session", toolName: toolName,
    toolCallId: "call_1", toolArgs: %*{"path": "note.txt"},
    toolOutput: "tool output", prompt: "hello", lastReply: "done",
    abort: newAbortFlag())
  runHooks([spec], inv)

suite "Hooks":
  test "before_tool can deny":
    let result = runScript("""echo '{"deny":"not here"}'""")
    check result.deny == "not here"

  test "after_tool appends and replaces":
    let appended = runScript("""echo '{"action":"append","content":"hook"}'""", heAfterTool)
    check appended.append == "hook"
    let replaced = runScript("""echo '{"action":"replace","content":"clean"}'""", heAfterTool)
    check replaced.replace == "clean"

  test "stop uses stderr as continuation feedback":
    let result = runScript("echo 'tests fail' >&2; exit 2", heStop)
    check result.continueText == "tests fail"

  test "user_prompt returns context and block":
    let context = runScript("""echo '{"context":"use the fixture"}'""", heUserPrompt)
    check context.context == "use the fixture"
    let blocked = runScript("echo 'blocked by policy' >&2; exit 2", heUserPrompt)
    check blocked.deny == "blocked by policy"

  test "matcher filters tool names":
    var settings = defaultSettings()
    settings.hooks.enabled = true
    let root = getTempDir() / ("niya_hooks_match_" & $nowUnixMs())
    createDir(root)
    defer: removeDir(root)
    let policy = newSecurityPolicy(root, root / "agent", smYolo)
    let spec = HookSpec(matcher: "write,edit*", command: """echo '{"deny":"bad"}'""", timeoutMs: 5000)
    let read = HookInvocation(event: heBeforeTool, settings: settings, policy: policy,
      cwd: root, sessionId: "s", toolName: "read", toolArgs: %*{}, abort: newAbortFlag())
    check runHooks([spec], read).deny.len == 0
    let write = HookInvocation(event: heBeforeTool, settings: settings, policy: policy,
      cwd: root, sessionId: "s", toolName: "write", toolArgs: %*{}, abort: newAbortFlag())
    check runHooks([spec], write).deny == "bad"

  test "timeout and hook errors become notices":
    let result = runScript("sleep 2; echo '{\"deny\":\"late\"}'", heBeforeTool,
      timeoutMs = 100)
    check result.deny.len == 0
    check result.notices.len > 0
    check "timed out" in result.notices[0]
