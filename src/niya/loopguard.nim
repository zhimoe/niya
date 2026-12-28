# Repeated tool-call and semantic loop detection:
# 1. Exact repeat guard (same tool, args, result)
# 2. Semantic error fingerprint guard (nudge at 3, abort at 5; cleared on passing call)
# 3. Hot-file edit oscillation guard (nudge at 5 edits without a passing shell verification)

import std/[algorithm, hashes, json, strutils, tables]
import ./types

const
  SemanticErrorWarnAfter* = 3
  SemanticErrorAbortAfter* = 5
  HotFileEditWarnAfter* = 5

type
  LoopVerdict* = enum
    lvContinue
    lvWarn
    lvAbort

  LoopObservation* = object
    verdict*: LoopVerdict
    repeats*: int
    reason*: string

  LoopGuardConfig* = object
    enabled*: bool
    warnAfter*: int
    abortAfter*: int

  CallState = object
    resultSig: Hash
    repeats: int
    warned: bool

  SemanticErrorState = object
    repeats: int
    warned: bool

  LoopGuard* = ref object
    config: LoopGuardConfig
    calls: Table[string, CallState]
    errorFingerprints: Table[string, SemanticErrorState]
    hotFileEdits: Table[string, int]
    hotFileWarned: Table[string, bool]

proc canonicalJson(node: JsonNode): string =
  ## Stable argument rendering so the same call always fingerprints the same.
  if node.isNil:
    return "null"
  case node.kind
  of JObject:
    var keys: seq[string]
    for key in node.keys:
      keys.add(key)
    keys.sort()
    var parts: seq[string]
    for key in keys:
      parts.add(escapeJson(key) & ":" & canonicalJson(node[key]))
    "{" & parts.join(",") & "}"
  of JArray:
    var parts: seq[string]
    for item in node.items:
      parts.add(canonicalJson(item))
    "[" & parts.join(",") & "]"
  else:
    $node

proc resultSignature(output: ToolOutput): Hash =
  ## Hash the observable result so a different answer is treated as progress.
  var h = hash(output.isError)
  for item in output.content:
    h = h !& hash(ord(item.kind))
    case item.kind
    of ckText: h = h !& hash(item.text)
    of ckThinking: h = h !& hash(item.thinking)
    of ckToolCall: h = h !& hash(item.name) !& hash(canonicalJson(item.arguments))
    of ckImage: h = h !& hash(item.mimeType) !& hash(item.data)
  h = h !& hash(output.diff)
  h

proc normalizedErrorFingerprint(toolName: string, output: ToolOutput): string =
  let txt = collectText(output.content)
  var firstLine = ""
  for line in txt.splitLines():
    let trimmed = line.strip()
    if trimmed.len > 0:
      firstLine = trimmed
      break
  if firstLine.len > 120:
    firstLine = firstLine[0 ..< 120]
  let norm = firstLine.toLowerAscii().splitWhitespace().join(" ")
  toolName & ":" & norm

proc extractEditedFilePaths(toolName: string, args: JsonNode): seq[string] =
  if toolName notin ["edit", "write", "apply_patch"] or args.isNil or args.kind != JObject:
    return @[]
  let p = args{"path"}.getStr("").strip()
  if p.len > 0:
    result.add(p.replace('\\', '/'))
  if toolName == "edit" and args.hasKey("files") and args["files"].kind == JArray:
    for item in args["files"].items:
      if item.kind == JObject:
        let fp = item{"path"}.getStr("").strip()
        if fp.len > 0:
          result.add(fp.replace('\\', '/'))
  if toolName == "apply_patch":
    let patchText = args{"patch"}.getStr(args{"input"}.getStr(""))
    for line in patchText.splitLines():
      for prefix in ["*** Update File: ", "*** Add File: ", "*** Delete File: "]:
        if line.startsWith(prefix):
          let fp = line[prefix.len .. ^1].strip()
          if fp.len > 0:
            result.add(fp.replace('\\', '/'))

proc newLoopGuard*(config: LoopGuardConfig): LoopGuard =
  LoopGuard(
    config: config,
    calls: initTable[string, CallState](),
    errorFingerprints: initTable[string, SemanticErrorState](),
    hotFileEdits: initTable[string, int](),
    hotFileWarned: initTable[string, bool]()
  )

proc reset*(guard: LoopGuard) =
  ## A new user steer gives the model a fresh chance; forget old strikes.
  if not guard.isNil:
    guard.calls.clear()
    guard.errorFingerprints.clear()
    guard.hotFileEdits.clear()
    guard.hotFileWarned.clear()

proc observe*(guard: LoopGuard, toolName: string, args: JsonNode,
              output: ToolOutput): LoopObservation =
  ## Record one completed tool call and report whether the run is looping.
  if guard.isNil or not guard.config.enabled or toolName.len == 0:
    return LoopObservation(verdict: lvContinue, repeats: 0)

  # 1. Exact duplicate call+result guard.
  let key = toolName & "\x1f" & canonicalJson(args)
  let sig = resultSignature(output)
  var state = guard.calls.getOrDefault(key)
  if state.repeats > 0 and state.resultSig == sig:
    inc state.repeats
  else:
    state.repeats = 1
    state.warned = false
  state.resultSig = sig
  guard.calls[key] = state

  if guard.config.abortAfter > 0 and state.repeats >= max(2, guard.config.abortAfter):
    return LoopObservation(verdict: lvAbort, repeats: state.repeats)
  if state.repeats >= max(2, guard.config.warnAfter) and not state.warned:
    state.warned = true
    guard.calls[key] = state
    return LoopObservation(verdict: lvWarn, repeats: state.repeats)

  # 2. Semantic error fingerprint guard.
  if output.isError:
    let fp = normalizedErrorFingerprint(toolName, output)
    var errState = guard.errorFingerprints.getOrDefault(fp)
    inc errState.repeats
    let abortLim = max(SemanticErrorAbortAfter, guard.config.abortAfter)
    if guard.config.abortAfter > 0 and errState.repeats >= abortLim:
      guard.errorFingerprints[fp] = errState
      return LoopObservation(
        verdict: lvAbort,
        repeats: errState.repeats,
        reason: "Semantic loop detected: " & toolName & " hit the same error " & $errState.repeats & " times; stopping this run."
      )
    if errState.repeats >= SemanticErrorWarnAfter and not errState.warned:
      errState.warned = true
      guard.errorFingerprints[fp] = errState
      return LoopObservation(
        verdict: lvWarn,
        repeats: errState.repeats,
        reason: "Semantic loop warning: " & toolName & " failed with the same error " & $errState.repeats & " times; diagnose the root cause and try a different approach."
      )
    guard.errorFingerprints[fp] = errState
  else:
    guard.errorFingerprints.clear()
    if toolName in ["bash", "powershell"]:
      guard.hotFileEdits.clear()
      guard.hotFileWarned.clear()

  # 3. Hot-file edit oscillation guard.
  if not output.isError and toolName in ["edit", "write", "apply_patch"]:
    for path in extractEditedFilePaths(toolName, args):
      let count = guard.hotFileEdits.getOrDefault(path, 0) + 1
      guard.hotFileEdits[path] = count
      if count >= HotFileEditWarnAfter and not guard.hotFileWarned.getOrDefault(path, false):
        guard.hotFileWarned[path] = true
        return LoopObservation(
          verdict: lvWarn,
          repeats: count,
          reason: "Edit oscillation warning: '" & path & "' was modified " & $count &
            " times without a passing verification command; step back, inspect the full file, or run tests."
        )

  LoopObservation(verdict: lvContinue, repeats: 0)

proc loopNoticeText*(toolName: string, repeats: int, aborting: bool, reason = ""): string =
  ## One-line harness note shown in the transcript when the guard fires.
  if reason.len > 0:
    return reason
  let action = if aborting: "stopping this run" else: "the model should try a different approach"
  "Loop detected: " & toolName & " returned the same result " & $repeats &
    " times; " & action & "."
