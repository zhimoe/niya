# Goal state persisted beside the Pi JSONL session, plus a small JSON codec.

import std/[json, os, strutils]
import ./[storage_paths, types, session, utf8, config]

const
  GoalVersion* = 1
  GoalMaxChecks* = 50
  GoalDefaultMaxCycles* = 8
  GoalMaxCyclesCap* = 30
  GoalMaxMilestones* = 12
  GoalMaxDeadEnds* = 6

type
  GoalStatus* = enum
    gsArmed = "armed"
    gsSatisfied = "satisfied"
    gsCancelled = "cancelled"
    gsPaused = "paused"

  GoalCheck* = object
    checkedAt*: int64
    satisfied*: bool
    feedback*: string
    confidence*: float
    error*: string
    usage*: Usage

  GoalState* = object
    version*: int
    goal*: string
    status*: GoalStatus
    createdAt*, updatedAt*: int64
    startEntryId*: string
    verifierModel*: string
    verifyCommand*: string
    maxCycles*: int
    cyclesDone*: int
    maxCostUsd*: float
    milestones*: seq[string]
    deadEnds*: seq[string]
    checks*: seq[GoalCheck]

  GoalStore* = ref object
    path*: string
    writable*: bool
    state*: GoalState

  ParsedGoalArgs* = object
    goal*: string
    verifyCommand*: string
    maxCycles*: int
    maxCostUsd*: float
    error*: string

proc goalSidecarPath*(sm: SessionManager): string =
  if sm.filePath.len > 0:
    sm.filePath & ".goal"
  else:
    ""

proc emptyGoalState(): GoalState =
  GoalState(version: GoalVersion, status: gsArmed, maxCycles: GoalDefaultMaxCycles)

proc statusFromString(value: string): GoalStatus =
  case value
  of "satisfied": gsSatisfied
  of "cancelled": gsCancelled
  of "paused": gsPaused
  else: gsArmed

proc parseUsageNode(node: JsonNode): Usage =
  if node.isNil or node.kind != JObject:
    return
  result = parseUsage(node)
  if result.inputTokens == 0 and node.hasKey("inputTokens"):
    result.inputTokens = node{"inputTokens"}.getInt(0)
  if result.outputTokens == 0 and node.hasKey("outputTokens"):
    result.outputTokens = node{"outputTokens"}.getInt(0)
  if result.cacheReadTokens == 0 and node.hasKey("cacheReadTokens"):
    result.cacheReadTokens = node{"cacheReadTokens"}.getInt(0)
  if result.cacheWriteTokens == 0 and node.hasKey("cacheWriteTokens"):
    result.cacheWriteTokens = node{"cacheWriteTokens"}.getInt(0)
  if result.costTotal == 0.0 and node.hasKey("costTotal"):
    result.costTotal = node{"costTotal"}.getFloat(0.0)
  elif result.costTotal == 0.0 and node.hasKey("cost") and node["cost"].kind in {JFloat, JInt}:
    result.costTotal = node["cost"].getFloat(0.0)

proc stateFromJson(node: JsonNode): GoalState =
  result = emptyGoalState()
  if node.isNil or node.kind != JObject:
    return
  result.goal = node{"goal"}.getStr("")
  result.status = statusFromString(node{"status"}.getStr("armed"))
  result.createdAt = node{"createdAt"}.getBiggestInt(0)
  result.updatedAt = node{"updatedAt"}.getBiggestInt(0)
  result.startEntryId = node{"startEntryId"}.getStr("")
  result.verifierModel = node{"verifierModel"}.getStr("")
  result.verifyCommand = node{"verifyCommand"}.getStr("")
  let mc = node{"maxCycles"}.getInt(GoalDefaultMaxCycles)
  result.maxCycles = clamp(mc, 1, GoalMaxCyclesCap)
  result.cyclesDone = max(0, node{"cyclesDone"}.getInt(0))
  result.maxCostUsd = max(0.0, node{"maxCostUsd"}.getFloat(0.0))
  let ms = node{"milestones"}
  if ms != nil and ms.kind == JArray:
    for item in ms.items:
      if item.kind == JString and item.getStr().strip().len > 0:
        result.milestones.add(item.getStr().strip())
  if result.milestones.len > GoalMaxMilestones:
    result.milestones = result.milestones[result.milestones.len - GoalMaxMilestones .. ^1]
  let de = node{"deadEnds"}
  if de != nil and de.kind == JArray:
    for item in de.items:
      if item.kind == JString and item.getStr().strip().len > 0:
        result.deadEnds.add(item.getStr().strip())
  if result.deadEnds.len > GoalMaxDeadEnds:
    result.deadEnds = result.deadEnds[result.deadEnds.len - GoalMaxDeadEnds .. ^1]
  let checks = node{"checks"}
  if checks != nil and checks.kind == JArray:
    for item in checks.items:
      if item.kind != JObject:
        continue
      result.checks.add(GoalCheck(
        checkedAt: item{"at"}.getBiggestInt(item{"checkedAt"}.getBiggestInt(0)),
        satisfied: item{"satisfied"}.getBool(false),
        feedback: item{"feedback"}.getStr(""),
        confidence: item{"confidence"}.getFloat(0.0),
        error: item{"error"}.getStr(""),
        usage: parseUsageNode(item{"usage"})
      ))
  if result.checks.len > GoalMaxChecks:
    result.checks = result.checks[result.checks.len - GoalMaxChecks .. ^1]

proc goalCheckToJson(check: GoalCheck): JsonNode =
  %*{
    "at": check.checkedAt,
    "satisfied": check.satisfied,
    "feedback": check.feedback,
    "confidence": check.confidence,
    "error": check.error,
    "usage": toJson(check.usage)
  }

proc goalToJson*(state: GoalState): JsonNode =
  var checks = newJArray()
  for check in state.checks:
    checks.add(goalCheckToJson(check))
  var milestones = newJArray()
  for m in state.milestones:
    milestones.add(%m)
  var deadEnds = newJArray()
  for d in state.deadEnds:
    deadEnds.add(%d)
  %*{
    "version": state.version,
    "goal": state.goal,
    "status": $state.status,
    "createdAt": state.createdAt,
    "updatedAt": state.updatedAt,
    "startEntryId": state.startEntryId,
    "verifierModel": state.verifierModel,
    "verifyCommand": state.verifyCommand,
    "maxCycles": (if state.maxCycles > 0: state.maxCycles else: GoalDefaultMaxCycles),
    "cyclesDone": state.cyclesDone,
    "maxCostUsd": state.maxCostUsd,
    "milestones": milestones,
    "deadEnds": deadEnds,
    "checks": checks
  }

proc openGoalStore*(sm: SessionManager): GoalStore =
  result = GoalStore(path: goalSidecarPath(sm), writable: sm.persist,
    state: emptyGoalState())
  if result.path.len == 0 or not fileExists(storagePath(result.path)):
    return
  try:
    result.state = stateFromJson(parseJson(stripUtf8Bom(readFile(storagePath(result.path)))))
  except CatchableError:
    result.state = emptyGoalState()

proc saveGoalStore*(store: GoalStore) =
  if store.isNil or not store.writable or store.path.len == 0 or store.state.goal.len == 0:
    return
  store.state.updatedAt = nowUnixMs()
  writeFileAtomic(storagePath(store.path), encodeJsonUtf8(goalToJson(store.state)))

proc hasGoal*(store: GoalStore): bool =
  not store.isNil and store.state.goal.len > 0

proc isArmed*(store: GoalStore): bool =
  hasGoal(store) and store.state.status == gsArmed

proc setGoal*(store: GoalStore, goal: string, startEntryId: string,
              verifierModel = "", verifyCommand = "",
              maxCycles = GoalDefaultMaxCycles, maxCostUsd = 0.0) =
  if store.isNil:
    return
  store.state = GoalState(
    version: GoalVersion,
    goal: goal.strip(),
    status: gsArmed,
    createdAt: nowUnixMs(),
    updatedAt: nowUnixMs(),
    startEntryId: startEntryId,
    verifierModel: verifierModel,
    verifyCommand: verifyCommand.strip(),
    maxCycles: clamp(if maxCycles > 0: maxCycles else: GoalDefaultMaxCycles, 1, GoalMaxCyclesCap),
    cyclesDone: 0,
    maxCostUsd: max(0.0, maxCostUsd),
    milestones: @[],
    deadEnds: @[],
    checks: @[]
  )
  store.saveGoalStore()

proc addMilestone*(store: GoalStore, text: string) =
  if not hasGoal(store): return
  let cleaned = text.strip()
  if cleaned.len == 0 or cleaned in store.state.milestones: return
  store.state.milestones.add(cleaned)
  if store.state.milestones.len > GoalMaxMilestones:
    store.state.milestones.delete(0)
  store.saveGoalStore()

proc addDeadEnd*(store: GoalStore, text: string) =
  if not hasGoal(store): return
  let cleaned = text.strip()
  if cleaned.len == 0 or cleaned in store.state.deadEnds: return
  store.state.deadEnds.add(cleaned)
  if store.state.deadEnds.len > GoalMaxDeadEnds:
    store.state.deadEnds.delete(0)
  store.saveGoalStore()

proc recordGoalCycle*(store: GoalStore) =
  if not hasGoal(store): return
  inc store.state.cyclesDone
  store.saveGoalStore()

proc formatGoalLedger*(store: GoalStore): string =
  ## Format compaction-proof Active Goal Ledger injected into prompt & compaction summaries.
  if not isArmed(store):
    return ""
  let s = store.state
  let maxC = if s.maxCycles > 0: s.maxCycles else: GoalDefaultMaxCycles
  var lines: seq[string] = @[
    "[Active Goal Ledger]",
    "Goal: " & s.goal,
    "Progress: cycle " & $s.cyclesDone & "/" & $maxC
  ]
  if s.verifyCommand.len > 0:
    lines.add("Verify command: " & s.verifyCommand)
  if s.maxCostUsd > 0.0:
    lines.add("Cost budget: $" & formatFloat(s.maxCostUsd, ffDecimal, 2))
  if s.milestones.len > 0:
    lines.add("Milestones:")
    for m in s.milestones:
      lines.add("- " & m)
  if s.deadEnds.len > 0:
    lines.add("Dead ends to avoid:")
    for d in s.deadEnds:
      lines.add("- " & d)
  if s.checks.len > 0:
    let last = s.checks[^1]
    if last.feedback.len > 0:
      lines.add("Latest verification feedback: " & last.feedback)
  lines.join("\n")

proc tokenizeQuotedGoalArgs(raw: string): seq[string] =
  var i = 0
  while i < raw.len:
    while i < raw.len and raw[i] in {' ', '\t', '\r', '\n'}:
      inc i
    if i >= raw.len: break
    var tok = ""
    if raw[i] in {'"', '\''}:
      let q = raw[i]
      inc i
      while i < raw.len and raw[i] != q:
        if raw[i] == '\\' and i + 1 < raw.len and q == '"':
          inc i
        tok.add(raw[i])
        inc i
      if i < raw.len and raw[i] == q:
        inc i
    else:
      while i < raw.len and raw[i] notin {' ', '\t', '\r', '\n'}:
        tok.add(raw[i])
        inc i
    result.add(tok)

proc parseGoalArgs*(raw: string): ParsedGoalArgs =
  ## Parse `/goal [--verify "<cmd>"] [--cycles N] [--budget X] <goal>`.
  result.maxCycles = GoalDefaultMaxCycles
  let toks = tokenizeQuotedGoalArgs(raw.strip())
  var goalParts: seq[string] = @[]
  var i = 0
  while i < toks.len:
    let t = toks[i]
    if t == "--verify" and i + 1 < toks.len:
      result.verifyCommand = toks[i + 1]
      i += 2
    elif t.startsWith("--verify="):
      result.verifyCommand = t["--verify=".len .. ^1]
      inc i
    elif t == "--cycles" and i + 1 < toks.len:
      try:
        result.maxCycles = clamp(parseInt(toks[i + 1]), 1, GoalMaxCyclesCap)
      except ValueError:
        result.error = "Invalid --cycles value: " & toks[i + 1]
        return
      i += 2
    elif t.startsWith("--cycles="):
      let val = t["--cycles=".len .. ^1]
      try:
        result.maxCycles = clamp(parseInt(val), 1, GoalMaxCyclesCap)
      except ValueError:
        result.error = "Invalid --cycles value: " & val
        return
      inc i
    elif t == "--budget" and i + 1 < toks.len:
      let val = toks[i + 1].strip(chars = {'$'})
      try:
        result.maxCostUsd = max(0.0, parseFloat(val))
      except ValueError:
        result.error = "Invalid --budget value: " & toks[i + 1]
        return
      i += 2
    elif t.startsWith("--budget="):
      let val = t["--budget=".len .. ^1].strip(chars = {'$'})
      try:
        result.maxCostUsd = max(0.0, parseFloat(val))
      except ValueError:
        result.error = "Invalid --budget value: " & val
        return
      inc i
    else:
      goalParts.add(t)
      inc i
  result.goal = goalParts.join(" ").strip()

proc cancelGoal*(store: GoalStore) =
  if not hasGoal(store):
    return
  store.state.status = gsCancelled
  store.saveGoalStore()

proc pauseGoal*(store: GoalStore) =
  if not hasGoal(store):
    return
  store.state.status = gsPaused
  store.saveGoalStore()

proc resumeGoal*(store: GoalStore) =
  if not hasGoal(store):
    return
  store.state.status = gsArmed
  store.saveGoalStore()

proc markGoalSatisfied*(store: GoalStore) =
  if not hasGoal(store):
    return
  store.state.status = gsSatisfied
  store.saveGoalStore()

proc recordGoalCheck*(store: GoalStore, check: GoalCheck) =
  if store.isNil:
    return
  store.state.checks.add(check)
  if store.state.checks.len > GoalMaxChecks:
    store.state.checks.delete(0)
  store.saveGoalStore()
