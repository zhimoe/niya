# Goal state persisted beside the Pi JSONL session, plus a small JSON codec.

import std/[json, os, strutils]
import ./[types, session, utf8, config]

const
  GoalVersion* = 1
  GoalMaxChecks* = 50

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
    checks*: seq[GoalCheck]

  GoalStore* = ref object
    path*: string
    writable*: bool
    state*: GoalState

proc goalSidecarPath*(sm: SessionManager): string =
  if sm.filePath.len > 0:
    sm.filePath & ".goal"
  else:
    ""

proc emptyGoalState(): GoalState =
  GoalState(version: GoalVersion, status: gsArmed)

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
  %*{
    "version": state.version,
    "goal": state.goal,
    "status": $state.status,
    "createdAt": state.createdAt,
    "updatedAt": state.updatedAt,
    "startEntryId": state.startEntryId,
    "verifierModel": state.verifierModel,
    "checks": checks
  }

proc openGoalStore*(sm: SessionManager): GoalStore =
  result = GoalStore(path: goalSidecarPath(sm), writable: sm.persist,
    state: emptyGoalState())
  if result.path.len == 0 or not fileExists(result.path):
    return
  try:
    result.state = stateFromJson(parseJson(stripUtf8Bom(readFile(result.path))))
  except CatchableError:
    result.state = emptyGoalState()

proc saveGoalStore*(store: GoalStore) =
  if store.isNil or not store.writable or store.path.len == 0 or store.state.goal.len == 0:
    return
  store.state.updatedAt = nowUnixMs()
  writeFileAtomic(store.path, encodeJsonUtf8(goalToJson(store.state)))

proc hasGoal*(store: GoalStore): bool =
  not store.isNil and store.state.goal.len > 0

proc isArmed*(store: GoalStore): bool =
  hasGoal(store) and store.state.status == gsArmed

proc setGoal*(store: GoalStore, goal: string, startEntryId: string,
              verifierModel = "") =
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
    checks: @[]
  )
  store.saveGoalStore()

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
