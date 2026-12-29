# Shell hooks at fixed agent lifecycle points. No plugin VM or daemon.

import std/[json, os, strtabs, strutils, tempfiles]
import ./[config, types, tools, trust, utf8]

const
  HookMaxOutputBytes* = 256 * 1024
  HookMaxContinue* = 8

type
  HookEvent* = enum
    heUserPrompt = "user_prompt"
    heBeforeTool = "before_tool"
    heAfterTool = "after_tool"
    heStop = "stop"

  HookResult* = object
    deny*: string
    context*: string
    append*: string
    replace*: string
    continueText*: string
    notices*: seq[string]

  HookInvocation* = object
    event*: HookEvent
    settings*: NiyaSettings
    policy*: SecurityPolicy
    cwd*, sessionId*: string
    toolName*, toolCallId*, file*, prompt*, toolOutput*, lastReply*: string
    toolArgs*: JsonNode
    abort*: AbortFlag

proc matchesTool(matcher, toolName: string): bool =
  let trimmed = matcher.strip()
  if trimmed.len == 0 or trimmed == "*":
    return true
  for part in trimmed.split(','):
    let candidate = part.strip()
    if candidate.len == 0:
      continue
    if candidate == "*" or candidate == toolName:
      return true
    if candidate.endsWith("*") and toolName.startsWith(candidate[0 ..< candidate.len - 1]):
      return true
  false

proc clipHookOutput(text: string): string =
  if text.len <= HookMaxOutputBytes:
    return text
  var endAt = HookMaxOutputBytes
  while endAt > 0 and (ord(text[endAt]) and 0xC0) == 0x80:
    dec endAt
  text[0 ..< endAt] & "\n[hook output truncated]"

proc hookEnvironment(inv: HookInvocation): StringTableRef =
  when defined(windows):
    result = newStringTable(modeCaseInsensitive)
  else:
    result = newStringTable(modeCaseSensitive)
  const allowedUpper = ["PATH", "HOME", "USER", "USERPROFILE", "SHELL", "TERM", "LANG", "TZ",
    "SYSTEMROOT", "WINDIR", "COMSPEC", "PROGRAMFILES", "PROGRAMFILES(X86)",
    "LOCALAPPDATA", "APPDATA", "TMPDIR", "TMP", "TEMP"]
  for key, value in envPairs():
    let up = key.toUpperAscii()
    if up in allowedUpper or up.startsWith("LC_"):
      result[key] = value
  if not inv.policy.isNil and inv.policy.sandboxTempDir.len > 0:
    for name in ["TMPDIR", "TMP", "TEMP"]: result[name] = inv.policy.sandboxTempDir
  result["NIYA_HOOK"] = "1"
  result["NIYA_HOOK_EVENT"] = $inv.event
  result["NIYA_SESSION_ID"] = inv.sessionId
  result["NIYA_TOOL_NAME"] = inv.toolName
  result["NIYA_TOOL_CALL_ID"] = inv.toolCallId
  result["NIYA_FILE"] = inv.file
  result["NIYA_MESSAGE"] = inv.prompt

proc payloadFor(inv: HookInvocation): JsonNode =
  result = %*{
    "event": $inv.event,
    "sessionId": inv.sessionId,
    "cwd": inv.cwd,
    "toolName": inv.toolName,
    "toolCallId": inv.toolCallId,
    "toolArgs": (if inv.toolArgs.isNil: newJObject() else: inv.toolArgs),
    "toolOutput": inv.toolOutput,
    "file": inv.file,
    "prompt": inv.prompt,
    "lastReply": inv.lastReply
  }

proc runOne(spec: HookSpec, inv: HookInvocation): tuple[code: int, stdout, stderr: string] =
  let (exe, baseArgs) = resolveBashShell(inv.settings.shellPath)
  if exe.len == 0:
    return (1, "", "hook shell is unavailable")
  when defined(windows):
    if splitFile(exe).name.cmpIgnoreCase("cmd") == 0:
      return (1, "", "hooks require a POSIX shell such as Git Bash")
  let tempDir = if not inv.policy.isNil and inv.policy.sandboxTempDir.len > 0:
    inv.policy.sandboxTempDir
  else:
    getTempDir()
  let (stderrFile, stderrPath) = createTempFile("niya-hook-", ".err", tempDir)
  stderrFile.close()
  defer:
    if fileExists(stderrPath):
      removeFile(stderrPath)
  let shellPath = when defined(windows): stderrPath.replace('\\', '/') else: stderrPath
  let command = "(" & spec.command & ") 2>" & quoteShellPosix(shellPath)
  let (wrappedExe, wrappedArgs) = inv.policy.wrapProcess(exe, baseArgs, inv.cwd)
  let reply = runProcessCapture(wrappedExe, wrappedArgs & @[command], inv.cwd,
    hookEnvironment(inv), spec.timeoutMs.float / 1000.0, inv.abort,
    stdinPayload = encodeJsonUtf8(payloadFor(inv)), captureLimit = 65536)
  if reply.timedOut: return (-1, "", "Hook timed out after " & $spec.timeoutMs & " ms")
  var stderr = ""
  try:
    let f = open(stderrPath)
    defer: f.close()
    stderr = newString(65536)
    stderr.setLen(f.readBuffer(addr stderr[0], stderr.len))
  except CatchableError:
    discard
  (reply.exitCode, clipHookOutput(reply.output), clipHookOutput(stderr))

proc parseHookObject(text: string): JsonNode =
  let trimmed = text.strip()
  if trimmed.len == 0 or trimmed[0] != '{':
    return nil
  try:
    let node = parseJson(trimmed)
    if node.kind == JObject: node else: nil
  except CatchableError:
    nil

proc eventResult(event: HookEvent, spec: HookSpec, code: int,
                 stdout, stderr: string, result: var HookResult) =
  if code < 0 or (code != 0 and code != 2):
    result.notices.add("Hook exited with code " & $code & (if stderr.len > 0: ": " & stderr.strip() else: ""))
    return
  let node = parseHookObject(stdout)
  let message = if stderr.strip().len > 0: stderr.strip() else: stdout.strip()
  case event
  of heBeforeTool:
    if code == 2:
      result.deny = message
    elif node != nil:
      result.deny = node{"deny"}.getStr(node{"reason"}.getStr(""))
  of heAfterTool:
    if code == 2:
      result.append.add("\n" & message)
    elif node != nil:
      let action = node{"action"}.getStr("append").toLowerAscii()
      let content = node{"content"}.getStr(node{"append"}.getStr(""))
      if action == "replace":
        result.replace = content
      else:
        result.append.add(content)
    elif stdout.strip().len > 0:
      result.append.add("\n" & stdout.strip())
  of heUserPrompt:
    if code == 2:
      result.deny = message
    elif node != nil:
      result.deny = node{"block"}.getStr(node{"deny"}.getStr(""))
      let context = node{"context"}.getStr("")
      if context.len > 0:
        if result.context.len > 0: result.context.add("\n\n")
        result.context.add(context)
    elif stdout.strip().len > 0:
      if result.context.len > 0: result.context.add("\n\n")
      result.context.add(stdout.strip())
  of heStop:
    if code == 2 and message.len > 0:
      if result.continueText.len > 0: result.continueText.add("\n\n")
      result.continueText.add(message)

proc runHooks*(specs: openArray[HookSpec], inv: HookInvocation): HookResult =
  ## Run matching hooks in order. A deny/block short-circuits.
  if not inv.settings.hooks.enabled or getEnv("NIYA_HOOK").len > 0:
    return
  for spec in specs:
    if inv.abort != nil and inv.abort.pollAbort():
      result.notices.add("Hook cancelled")
      break
    if inv.event in {heBeforeTool, heAfterTool} and
        not matchesTool(spec.matcher, inv.toolName):
      continue
    let reply = try:
      runOne(spec, inv)
    except CatchableError as e:
      result.notices.add("Hook failed: " & e.msg)
      continue
    eventResult(inv.event, spec, reply.code, reply.stdout, reply.stderr, result)
    if inv.event in {heBeforeTool, heUserPrompt} and result.deny.len > 0:
      break
