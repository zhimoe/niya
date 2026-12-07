# Repeated tool-call detection: warn once, then stop a run stuck on an identical call.

import std/[algorithm, hashes, json, strutils, tables]
import ./types

type
  LoopVerdict* = enum
    lvContinue
    lvWarn
    lvAbort

  LoopObservation* = object
    verdict*: LoopVerdict
    repeats*: int

  LoopGuardConfig* = object
    enabled*: bool
    warnAfter*: int
    abortAfter*: int

  CallState = object
    resultSig: Hash
    repeats: int
    warned: bool

  LoopGuard* = ref object
    config: LoopGuardConfig
    calls: Table[string, CallState]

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

proc newLoopGuard*(config: LoopGuardConfig): LoopGuard =
  LoopGuard(config: config, calls: initTable[string, CallState]())

proc reset*(guard: LoopGuard) =
  ## A new user steer gives the model a fresh chance; forget old strikes.
  if not guard.isNil:
    guard.calls.clear()

proc observe*(guard: LoopGuard, toolName: string, args: JsonNode,
              output: ToolOutput): LoopObservation =
  ## Record one completed tool call and report whether the run is looping.
  ## Only exact repeats (same tool, same canonical args, same result) count,
  ## which keeps ordinary re-reads and polling calls from tripping the guard.
  if guard.isNil or not guard.config.enabled or toolName.len == 0:
    return LoopObservation(verdict: lvContinue, repeats: 0)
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
  LoopObservation(verdict: lvContinue, repeats: state.repeats)

proc loopNoticeText*(toolName: string, repeats: int, aborting: bool): string =
  ## One-line harness note shown in the transcript when the guard fires.
  let action = if aborting: "stopping this run" else: "the model should try a different approach"
  "Loop detected: " & toolName & " returned the same result " & $repeats &
    " times; " & action & "."
