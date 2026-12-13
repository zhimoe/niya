# Plan draft & approval state persisted beside the Pi JSONL session.

import std/[json, os, strutils]
import ./[types, session, storage_paths, utf8, config]

const
  PlanSidecarVersion* = 1

type
  PlanStatus* = enum
    psIdle = "idle"
    psDrafting = "drafting"
    psApproved = "approved"

  PlanState* = object
    version*: int
    active*: bool
    status*: PlanStatus
    draftVersion*: int
    draftText*: string
    approvedVersion*: int
    approvedText*: string
    updatedAt*: int64

  PlanStore* = ref object
    path*: string
    writable*: bool
    state*: PlanState

proc planSidecarPath*(sm: SessionManager): string =
  if not sm.isNil and sm.filePath.len > 0:
    sm.filePath & ".plan"
  else:
    ""

proc emptyPlanState*(): PlanState =
  PlanState(version: PlanSidecarVersion, status: psIdle)

proc planStatusFromString(value: string): PlanStatus =
  case value
  of "drafting": psDrafting
  of "approved": psApproved
  else: psIdle

proc planStateFromJson(node: JsonNode): PlanState =
  result = emptyPlanState()
  if node.isNil or node.kind != JObject:
    return
  result.active = node{"active"}.getBool(false)
  result.status = planStatusFromString(node{"status"}.getStr("idle"))
  result.draftVersion = max(0, node{"draftVersion"}.getInt(0))
  result.draftText = node{"draftText"}.getStr("")
  result.approvedVersion = max(0, node{"approvedVersion"}.getInt(0))
  result.approvedText = node{"approvedText"}.getStr("")
  result.updatedAt = node{"updatedAt"}.getBiggestInt(0)

proc planToJson*(state: PlanState): JsonNode =
  %*{
    "version": state.version,
    "active": state.active,
    "status": $state.status,
    "draftVersion": state.draftVersion,
    "draftText": state.draftText,
    "approvedVersion": state.approvedVersion,
    "approvedText": state.approvedText,
    "updatedAt": state.updatedAt
  }

proc openPlanStore*(sm: SessionManager): PlanStore =
  result = PlanStore(path: planSidecarPath(sm), writable: not sm.isNil and sm.persist,
    state: emptyPlanState())
  if result.path.len == 0:
    return
  let nativePath = storagePath(result.path)
  if not fileExists(nativePath):
    return
  try:
    result.state = planStateFromJson(parseJson(stripUtf8Bom(readFile(nativePath))))
  except CatchableError:
    result.state = emptyPlanState()

proc savePlanStore*(store: PlanStore) =
  if store.isNil or not store.writable or store.path.len == 0:
    return
  let hasContent = store.state.active or store.state.draftText.len > 0 or
    store.state.approvedText.len > 0
  let nativePath = storagePath(store.path)
  if not hasContent and not fileExists(nativePath):
    return
  store.state.updatedAt = nowUnixMs()
  writeFileAtomic(nativePath, encodeJsonUtf8(planToJson(store.state)))

proc setPlanActive*(store: PlanStore, active: bool) =
  if store.isNil: return
  store.state.active = active
  if active and store.state.status == psIdle:
    store.state.status = psDrafting
  elif not active and store.state.status == psDrafting:
    store.state.status = if store.state.approvedText.len > 0: psApproved else: psIdle
  store.savePlanStore()

proc recordPlanDraft*(store: PlanStore, text: string, version: int) =
  if store.isNil: return
  store.state.active = true
  store.state.status = psDrafting
  store.state.draftText = text
  store.state.draftVersion = version
  store.savePlanStore()

proc clearPlanDraft*(store: PlanStore) =
  if store.isNil: return
  store.state.draftText = ""
  store.state.draftVersion = 0
  if not store.state.active and store.state.status == psDrafting:
    store.state.status = if store.state.approvedText.len > 0: psApproved else: psIdle
  store.savePlanStore()

proc recordPlanApproved*(store: PlanStore, text: string, version: int) =
  if store.isNil: return
  store.state.active = false
  store.state.status = psApproved
  store.state.approvedText = text
  store.state.approvedVersion = max(1, version)
  store.state.draftText = ""
  store.state.draftVersion = 0
  store.savePlanStore()

proc currentPlanText*(store: PlanStore): string =
  if store.isNil: return ""
  if store.state.draftText.strip().len > 0:
    return store.state.draftText.strip()
  store.state.approvedText.strip()
