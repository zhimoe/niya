# Transport-neutral session and runtime domain operations shared by TUI, RPC, HTTP, ACP, and SDK.

import std/[json, options, strutils, tables]
import ./[browser, types, config, trust, provider, session, agent, state_json, file_snapshots, rewind,
          goal, plan_state, shell_tasks, subagents, tools]

type
  SessionOpErrorKind* = enum
    soekNone
    soekInvalidArgs
    soekNotFound
    soekConflict
    soekUnavailable
    soekIoError
    soekInternal

  SessionOpResult*[T] = object
    ok*: bool
    value*: T
    errorKind*: SessionOpErrorKind
    error*: string

proc opOk*[T](val: T): SessionOpResult[T] =
  SessionOpResult[T](ok: true, value: val, errorKind: soekNone)

proc opErr*[T](kind: SessionOpErrorKind, msg: string): SessionOpResult[T] =
  SessionOpResult[T](ok: false, errorKind: kind, error: msg)

proc opListModels*(rt: AgentRuntime, includeUnconfigured = false):
    seq[tuple[model: ModelConfig, configured: bool]] =
  rt.providerRegistry.listSelectableModels(rt.cfg, rt.cliApiKey,
    includeUnconfigured = includeUnconfigured)

proc opListModelsJson*(rt: AgentRuntime): JsonNode =
  result = newJArray()
  for item in opListModels(rt):
    if item.configured:
      result.add(modelToRpcJson(item.model))

proc opSetModel*(rt: AgentRuntime, providerId, modelId: string,
                 allowPatternFallback = false): SessionOpResult[ModelConfig] =
  let prov = providerId.strip()
  let mid = modelId.strip()
  if prov.len == 0 and mid.len == 0:
    return opErr[ModelConfig](soekInvalidArgs, "model is required")
  var matched = none(ModelConfig)
  for pid, pcfg in rt.providerRegistry.providers.pairs:
    if prov.len > 0 and pid != prov:
      continue
    for candidate in pcfg.models:
      if candidate.id == mid or pid & "/" & candidate.id == mid or (mid.len == 0 and prov.len > 0):
        matched = some(candidate)
        break
    if matched.isSome:
      break
  if matched.isNone and allowPatternFallback:
    try:
      let (resolved, suffixThinking) = rt.providerRegistry.resolveModel(
        rt.cfg, (if prov.len > 0 and mid.len > 0: prov & "/" & mid elif mid.len > 0: mid else: prov),
        "", rt.cliApiKey)
      matched = some(resolved)
      if suffixThinking.isSome:
        let clamped = clampThinkingLevel(resolved, suffixThinking.get)
        rt.switchModel(resolved)
        rt.switchThinkingLevel(clamped)
        return opOk(resolved)
    except CatchableError as e:
      return opErr[ModelConfig](soekNotFound, e.msg)
  if matched.isNone:
    return opErr[ModelConfig](soekNotFound, "Unknown model " & prov & "/" & mid)
  let model = matched.get
  rt.switchModel(model)
  let level = clampThinkingLevel(model, rt.thinkingLevel)
  if level != rt.thinkingLevel:
    rt.switchThinkingLevel(level)
  opOk(model)

proc opCycleModel*(rt: AgentRuntime): SessionOpResult[Option[tuple[model: ModelConfig,
    thinkingLevel: ThinkingLevel]]] =
  let models = opListModels(rt)
  if models.len <= 1:
    return opOk(none(tuple[model: ModelConfig, thinkingLevel: ThinkingLevel]))
  var current = -1
  for index, item in models:
    if item.model.id == rt.currentModel.id and item.model.provider == rt.currentModel.provider:
      current = index
      break
  let model = models[(current + 1) mod models.len].model
  rt.switchModel(model)
  let level = clampThinkingLevel(model, rt.thinkingLevel)
  if level != rt.thinkingLevel:
    rt.switchThinkingLevel(level)
  opOk(some((model: model, thinkingLevel: level)))

proc opAvailableThinkingLevels*(rt: AgentRuntime): seq[ThinkingLevel] =
  supportedThinkingLevels(rt.currentModel)

proc opSetThinkingLevel*(rt: AgentRuntime, rawLevel: string, strict = false):
    SessionOpResult[ThinkingLevel] =
  let trimmed = rawLevel.strip().toLowerAscii()
  if strict and tryParseThinkingLevel(trimmed).isNone:
    return opErr[ThinkingLevel](soekInvalidArgs,
      "Invalid thinking level: " & rawLevel & " (expected off, minimal, low, medium, high, xhigh, max)")
  let parsed = parseThinkingLevel(trimmed, rt.thinkingLevel)
  let clamped = clampThinkingLevel(rt.currentModel, parsed)
  rt.switchThinkingLevel(clamped)
  opOk(clamped)

proc opCycleThinkingLevel*(rt: AgentRuntime): SessionOpResult[Option[ThinkingLevel]] =
  let levels = supportedThinkingLevels(rt.currentModel)
  if levels.len <= 1:
    return opOk(none(ThinkingLevel))
  let curIdx = levels.find(rt.thinkingLevel)
  let nextLv = levels[(max(0, curIdx) + 1) mod levels.len]
  rt.switchThinkingLevel(nextLv)
  opOk(some(nextLv))

const SecurityModeOrder* = [smAuto, smYolo]

proc securityModeDescription*(mode: SecurityMode): string =
  case mode
  of smAuto: "Auto workspace: allows workspace edits & non-destructive shell; asks on outside/sensitive paths & dangerous commands"
  of smYolo: "YOLO: auto-allows file and shell operations; still guards sensitive credentials & deny rules"

proc opSetSecurityMode*(rt: AgentRuntime, mode: SecurityMode): SessionOpResult[SecurityMode] =
  rt.setSecurityMode(mode)
  opOk(mode)

proc opSetSecurityMode*(rt: AgentRuntime, rawMode: string): SessionOpResult[SecurityMode] =
  let mode = case rawMode.strip().toLowerAscii()
    of "auto": smAuto
    of "yolo": smYolo
    else:
      return opErr[SecurityMode](soekInvalidArgs,
        "Invalid mode: " & rawMode & " (expected auto or yolo)")
  opSetSecurityMode(rt, mode)

proc opCycleSecurityMode*(rt: AgentRuntime): SessionOpResult[SecurityMode] =
  let cur = if not rt.security.isNil: rt.security.mode else: smAuto
  let idx = SecurityModeOrder.find(cur)
  let nextMode = SecurityModeOrder[(max(0, idx) + 1) mod SecurityModeOrder.len]
  opSetSecurityMode(rt, nextMode)

proc opNewSession*(rt: AgentRuntime, parentSessionPath = ""): SessionOpResult[string] =
  try:
    rt.switchSession(newSessionManager(rt.cfg.cwd, rt.sessionsRoot,
      persist = rt.session.persist, parentSessionPath = parentSessionPath))
    opOk(rt.session.id)
  except CatchableError as e:
    opErr[string](soekIoError, e.msg)

proc opSwitchSession*(rt: AgentRuntime, sessionSpec: string): SessionOpResult[seq[string]] =
  let found = findSessionByIdOrPath(rt.sessionsRoot, rt.cfg.cwd, sessionSpec)
  if found.isNone:
    return opErr[seq[string]](soekNotFound, "Session not found: " & sessionSpec)
  try:
    rt.switchSession(rt.session.reopenSession(found.get))
    opOk(rt.session.diagnostics)
  except IOError, OSError:
    opErr[seq[string]](soekIoError, getCurrentExceptionMsg())
  except CatchableError as e:
    opErr[seq[string]](soekInternal, e.msg)

proc opForkSession*(rt: AgentRuntime, entryId = "", before = false,
                    requireUserMessage = false):
    SessionOpResult[tuple[sessionId, text: string]] =
  var text = ""
  if requireUserMessage:
    var selected = none(SessionEntry)
    for entry in rt.session.activeBranchEntries():
      if entry.id == entryId and entry.kind == sekMessage and entry.message.role == mrUser:
        selected = some(entry)
        break
    if selected.isNone:
      return opErr[tuple[sessionId, text: string]](soekInvalidArgs,
        "Select a user message on the active branch to fork")
    text = collectText(selected.get.message.userBlocks)
  elif entryId.len > 0 and not rt.session.indexById.hasKey(entryId):
    return opErr[tuple[sessionId, text: string]](soekNotFound,
      "Unknown session entry: " & entryId)
  try:
    rt.switchSession(rt.session.forkSessionAtEntry(entryId, rt.sessionsRoot, before = before))
    opOk((sessionId: rt.session.id, text: text))
  except IOError, OSError:
    opErr[tuple[sessionId, text: string]](soekIoError, getCurrentExceptionMsg())
  except CatchableError as e:
    opErr[tuple[sessionId, text: string]](soekInternal, e.msg)

proc opCloneSession*(rt: AgentRuntime): SessionOpResult[string] =
  let forked = opForkSession(rt, entryId = "", before = false, requireUserMessage = false)
  if not forked.ok:
    return opErr[string](forked.errorKind, forked.error)
  opOk(forked.value.sessionId)

proc opBranchTo*(rt: AgentRuntime, entryId: string): SessionOpResult[bool] =
  if entryId.len > 0 and not rt.session.indexById.hasKey(entryId):
    return opErr[bool](soekNotFound, "Unknown session entry: " & entryId)
  try:
    let moved = rt.session.branchTo(entryId)
    if moved:
      rt.restoreSessionState()
    opOk(moved)
  except CatchableError as e:
    opErr[bool](soekIoError, e.msg)

proc opSetSessionName*(rt: AgentRuntime, name: string): SessionOpResult[string] =
  let cleaned = name.strip()
  if cleaned.len > 0:
    try:
      rt.session.appendSessionName(cleaned)
      rt.refreshStatusSnapshot()
    except CatchableError as e:
      return opErr[string](soekIoError, e.msg)
  opOk(cleaned)

proc opGetMessages*(rt: AgentRuntime, includeSystem = false): JsonNode =
  let (msgs, _, _) = rt.session.buildActiveContext()
  result = newJArray()
  if includeSystem:
    result.add(AgentMessage(role: mrSystem, systemContent: rt.runtimeSystemPrompt()).toJson())
  for m in msgs:
    result.add(m.toJson())

proc opGetTree*(rt: AgentRuntime): JsonNode =
  let leafId = if rt.session.leafId.len > 0: %rt.session.leafId else: newJNull()
  %*{"tree": rt.session.sessionTreeToJson(), "leafId": leafId}

proc opGetEntries*(rt: AgentRuntime, sinceEntryId = none(string)): SessionOpResult[JsonNode] =
  let session = rt.session
  let leafId = if session.leafId.len > 0: %session.leafId else: newJNull()
  var first = 0
  if sinceEntryId.isSome:
    let entryId = sinceEntryId.get
    let index = session.indexById.getOrDefault(entryId, -1)
    if index < 0:
      return opErr[JsonNode](soekNotFound, "Entry not found: " & entryId)
    first = index + 1
  let entries = newJArray()
  for i in first ..< session.entries.len:
    entries.add(entryToJson(session.entries[i]))
  opOk(%*{"entries": entries, "leafId": leafId})

proc opGetForkMessages*(rt: AgentRuntime): JsonNode =
  let messages = newJArray()
  for entry in rt.session.entries:
    if entry.kind == sekMessage and entry.message.role == mrUser:
      var text = ""
      for blockItem in entry.message.userBlocks:
        if blockItem.kind == ckText:
          text.add(blockItem.text)
      if text.len > 0:
        messages.add(%*{"entryId": entry.id, "text": text})
  %*{"messages": messages}

proc opGetSessionStats*(rt: AgentRuntime): JsonNode =
  let (msgs, _, _) = rt.session.buildActiveContext()
  let u = rt.session.totalUsage
  var userMessages, assistantMessages, toolCalls, toolResults, totalMessages: int
  for entry in rt.session.entries:
    if entry.kind != sekMessage:
      continue
    inc totalMessages
    case entry.message.role
    of mrUser: inc userMessages
    of mrAssistant:
      inc assistantMessages
      toolCalls += collectToolCalls(entry.message.assistantBlocks).len
    of mrToolResult: inc toolResults
    of mrSystem: discard
  result = %*{
    "sessionId": rt.session.id,
    "sessionFile": rt.session.filePath,
    "entryCount": rt.session.entries.len,
    "messageCount": msgs.len,
    "userMessages": userMessages,
    "assistantMessages": assistantMessages,
    "toolCalls": toolCalls,
    "toolResults": toolResults,
    "totalMessages": totalMessages,
    "tokens": {
      "input": u.inputTokens,
      "output": u.outputTokens,
      "cacheRead": u.cacheReadTokens,
      "cacheWrite": u.cacheWriteTokens,
      "total": u.totalTokens
    },
    "cost": u.costTotal
  }
  let contextUsage = rt.buildContextUsageJson(msgs)
  if not contextUsage.isNil:
    result["contextUsage"] = contextUsage

proc opExportSession*(rt: AgentRuntime, outPath = ""): SessionOpResult[string] =
  try:
    opOk(rt.session.exportSessionToFile(outPath))
  except CatchableError as e:
    opErr[string](soekIoError, e.msg)

proc opListSessions*(rt: AgentRuntime, allWorkspaces = false): seq[SessionSummaryInfo] =
  listSessions(rt.sessionsRoot, if allWorkspaces: "" else: rt.cfg.cwd)

proc opSearchSessions*(rt: AgentRuntime, query: string, allWorkspaces = true,
                       limit = 50): seq[SessionSearchHit] =
  searchSessions(rt.sessionsRoot, query,
    cwdFilter = (if allWorkspaces: "" else: rt.cfg.cwd), limit = limit)

proc opGetRewindPlan*(rt: AgentRuntime, entryId: string): SessionOpResult[RewindPlan] =
  if entryId.len == 0:
    return opErr[RewindPlan](soekInvalidArgs, "entryId is required")
  if not rt.session.indexById.hasKey(entryId):
    return opErr[RewindPlan](soekNotFound, "Unknown session entry: " & entryId)
  let storeOpt = openFileSnapshotStore(rt.session)
  if storeOpt.isNone:
    return opOk(RewindPlan(targetEntryId: entryId))
  try:
    opOk(planRewind(rt.session, storeOpt.get, entryId))
  except CatchableError as e:
    opErr[RewindPlan](soekInternal, e.msg)

proc opPreviewRewind*(rt: AgentRuntime, entryId: string): SessionOpResult[RewindPreview] =
  if entryId.len == 0:
    return opErr[RewindPreview](soekInvalidArgs, "entryId is required")
  if not rt.session.indexById.hasKey(entryId):
    return opErr[RewindPreview](soekNotFound, "Unknown session entry: " & entryId)
  let storeOpt = openFileSnapshotStore(rt.session)
  if storeOpt.isNone:
    return opOk(RewindPreview(targetEntryId: entryId, canRewind: true))
  try:
    opOk(previewRewind(rt.session, storeOpt.get, entryId))
  except CatchableError as e:
    opErr[RewindPreview](soekInternal, e.msg)

proc opRewindSession*(rt: AgentRuntime, entryId: string,
                      moveFiles = true, force = false, dryRun = false,
                      moveBranch = true):
    SessionOpResult[RewindResult] =
  if entryId.len == 0:
    return opErr[RewindResult](soekInvalidArgs, "entryId is required")
  if not rt.session.indexById.hasKey(entryId):
    return opErr[RewindResult](soekNotFound, "Unknown session entry: " & entryId)
  if moveFiles and not dryRun and not rt.security.isNil and rt.security.sandboxMode == sandboxReadOnly:
    return opErr[RewindResult](soekUnavailable, "Cannot rewind workspace files in read-only sandbox mode")
  try:
    let outcome = executeRewind(rt.session, entryId,
      moveFiles = moveFiles, force = force, dryRun = dryRun, moveBranch = moveBranch)
    if outcome.result.branchMoved:
      rt.restoreSessionState()
    opOk(outcome.result)
  except CatchableError as e:
    opErr[RewindResult](soekInternal, e.msg)

proc opGetRewindJournal*(rt: AgentRuntime): RewindJournalInfo =
  inspectRewindJournal(rt.session)

proc opClearRewindJournal*(rt: AgentRuntime): bool =
  clearPendingRewindJournal(rt.session)

proc opRecoverRewindJournal*(rt: AgentRuntime, mode: RewindRecoveryMode,
                             force = false): SessionOpResult[RewindResult] =
  let info = inspectRewindJournal(rt.session)
  if not info.pending:
    return opErr[RewindResult](soekNotFound, "No pending rewind journal found.")
  if not rt.security.isNil and rt.security.sandboxMode == sandboxReadOnly:
    return opErr[RewindResult](soekUnavailable, "Cannot recover rewind workspace files in read-only sandbox mode")
  try:
    let res = recoverRewindJournal(rt.session, mode, force = force)
    if res.branchMoved:
      rt.restoreSessionState()
    opOk(res)
  except CatchableError as e:
    opErr[RewindResult](soekInternal, e.msg)

proc opCompactSession*(rt: AgentRuntime, customInstructions = "",
                       onEvent: AgentEventCallback = nil,
                       abort: AbortFlag = nil): SessionOpResult[JsonNode] =
  let beforeMsgs = rt.session.activeBranchEntries().len
  var compactionResult = newJNull()
  try:
    let summaryOpt = rt.compactSession(force = true, onEvent = proc(ev: AgentEvent) =
      if ev.kind == aekCompaction and ev.summaryText.len > 0:
        compactionResult = %*{
          "summary": ev.summaryText,
          "firstKeptEntryId": ev.firstKeptId,
          "tokensBefore": ev.tokensBefore,
          "estimatedTokensAfter": ev.estimatedTokensAfter,
          "usage": ev.compactionUsage.toJson(),
          "entriesBefore": beforeMsgs
        }
      if not onEvent.isNil:
        onEvent(ev),
      abort = abort, customInstructions = customInstructions)
    if summaryOpt.isSome:
      opOk(compactionResult)
    else:
      opErr[JsonNode](soekUnavailable, "Conversation is too short or compaction failed")
  except CatchableError as e:
    opErr[JsonNode](soekInternal, e.msg)

proc opGetGoal*(rt: AgentRuntime): JsonNode =
  if rt.goalStore.isNil or not rt.goalStore.hasGoal():
    return newJNull()
  rt.goalStore.state.goalToJson()

proc opSetGoal*(rt: AgentRuntime, text: string, verifierModel = "", verifyCommand = "",
                maxCycles = GoalDefaultMaxCycles, maxCostUsd = 0.0): SessionOpResult[JsonNode] =
  let cleaned = text.strip()
  if cleaned.len == 0:
    return opErr[JsonNode](soekInvalidArgs, "goal is required")
  if maxCycles notin 1..GoalMaxCyclesCap:
    return opErr[JsonNode](soekInvalidArgs, "maxCycles must be between 1 and " & $GoalMaxCyclesCap)
  if not (maxCostUsd >= 0 and maxCostUsd < Inf):
    return opErr[JsonNode](soekInvalidArgs, "maxCostUsd must be finite and nonnegative")
  if '\0' in verifyCommand:
    return opErr[JsonNode](soekInvalidArgs, "Invalid verification command")
  if not rt.setGoal(cleaned, verifierModel, verifyCommand, maxCycles, maxCostUsd):
    return opErr[JsonNode](soekUnavailable, "Goal mode is disabled in settings.")
  opOk(rt.goalStore.state.goalToJson())

proc opSetGoalJson*(rt: AgentRuntime, payload: JsonNode): SessionOpResult[JsonNode] =
  if payload.isNil or payload.kind != JObject:
    return opErr[JsonNode](soekInvalidArgs, "Expected goal parameters")
  for key in ["goal", "text", "verifierModel", "verifyCommand"]:
    if payload.hasKey(key) and payload[key].kind != JString:
      return opErr[JsonNode](soekInvalidArgs, key & " must be a string")
  if payload.hasKey("maxCycles") and payload["maxCycles"].kind != JInt:
    return opErr[JsonNode](soekInvalidArgs, "maxCycles must be an integer")
  if payload.hasKey("maxCostUsd") and payload["maxCostUsd"].kind notin {JInt, JFloat}:
    return opErr[JsonNode](soekInvalidArgs, "maxCostUsd must be a number")
  opSetGoal(rt, payload{"goal"}.getStr(payload{"text"}.getStr), payload{"verifierModel"}.getStr,
    payload{"verifyCommand"}.getStr, payload{"maxCycles"}.getInt(GoalDefaultMaxCycles),
    payload{"maxCostUsd"}.getFloat)

proc opUpdateGoal*(rt: AgentRuntime, action: string): SessionOpResult[JsonNode] =
  if rt.goalStore.isNil or not rt.goalStore.hasGoal():
    return opErr[JsonNode](soekNotFound, "No goal is set.")
  case action.toLowerAscii()
  of "cancel": rt.goalStore.cancelGoal()
  of "pause": rt.goalStore.pauseGoal()
  of "resume": rt.goalStore.resumeGoal()
  else:
    return opErr[JsonNode](soekInvalidArgs, "Unknown goal action: " & action)
  opOk(rt.goalStore.state.goalToJson())

proc opGetPlan*(rt: AgentRuntime): JsonNode =
  if rt.planStore.isNil:
    return %*{"active": rt.planMode, "status": (if rt.planMode: "drafting" else: "idle"),
      "draftVersion": rt.planDraftVersion, "draftText": rt.lastPlanText,
      "approvedVersion": 0, "approvedText": ""}
  var state = rt.planStore.state
  state.active = rt.planMode
  if rt.lastPlanText.len > 0:
    state.draftText = rt.lastPlanText
    state.draftVersion = rt.planDraftVersion
  planToJson(state)

proc buildPlanHandoffPrompt*(planText: string, parentSessionId: string,
                             readFiles, modifiedFiles: seq[string],
                             extraNotes = ""): string =
  result = "Implement the approved plan below in this fresh session (write tools are enabled).\n" &
    "Work through the steps directly, verify your changes, and report the outcome.\n"
  if parentSessionId.len > 0:
    result.add("\nSource planning session: `" & parentSessionId & "`\n")
  if modifiedFiles.len > 0:
    result.add("\nFiles previously modified:\n")
    for p in modifiedFiles:
      result.add("- `" & p & "`\n")
  if readFiles.len > 0:
    result.add("\nKey files already explored:\n")
    for p in readFiles:
      result.add("- `" & p & "`\n")
  if extraNotes.strip().len > 0:
    result.add("\nAdditional handoff notes:\n" & extraNotes.strip() & "\n")
  result.add("\n--- Approved Plan ---\n" & planText.strip())

proc opHandoffPlan*(rt: AgentRuntime, extraNotes = ""):
    SessionOpResult[tuple[sessionId, planText, handoffPrompt: string]] =
  ## Approve the active (or previously approved) plan and hand off execution into
  ## a fresh child session with clean context.
  let sourcePlan = if rt.lastPlanText.strip().len > 0: rt.lastPlanText.strip()
    elif not rt.planStore.isNil: rt.planStore.currentPlanText()
    else: ""
  if sourcePlan.len == 0:
    return opErr[tuple[sessionId, planText, handoffPrompt: string]](
      soekNotFound, "No drafted or approved plan found to hand off.")
  let sourceVersion = if rt.planDraftVersion > 0: rt.planDraftVersion
    elif not rt.planStore.isNil and rt.planStore.state.approvedVersion > 0: rt.planStore.state.approvedVersion
    else: 1
  let parentId = rt.session.id
  let parentPath = rt.session.filePath
  let (readFiles, modifiedFiles) = rt.collectSessionTouchedFiles()
  if rt.planMode:
    discard rt.approvePlanDraft()
  elif not rt.planStore.isNil:
    rt.planStore.recordPlanApproved(sourcePlan, sourceVersion)
  try:
    let nextSess = newSessionManager(rt.cfg.cwd, rt.sessionsRoot,
      persist = rt.session.persist, parentSessionPath = parentPath)
    rt.switchSession(nextSess)
    if not rt.planStore.isNil:
      rt.planStore.recordPlanApproved(sourcePlan, sourceVersion)
    let prompt = buildPlanHandoffPrompt(sourcePlan, parentId, readFiles, modifiedFiles, extraNotes)
    opOk((sessionId: rt.session.id, planText: sourcePlan, handoffPrompt: prompt))
  except CatchableError as e:
    opErr[tuple[sessionId, planText, handoffPrompt: string]](soekIoError, e.msg)

proc opSetPlanMode*(rt: AgentRuntime, enabled: bool): SessionOpResult[JsonNode] =
  if enabled:
    rt.enterPlanMode()
  else:
    rt.exitPlanMode()
  opOk(opGetPlan(rt))

proc opApprovePlan*(rt: AgentRuntime):
    SessionOpResult[tuple[planText: string, version: int, prompt: string]] =
  let wasPlanMode = rt.planMode
  let (planText, planVersion) = rt.approvePlanDraft()
  if not wasPlanMode or planText.len == 0 or planVersion == 0:
    return opErr[tuple[planText: string, version: int, prompt: string]](
      soekNotFound, "No drafted plan found to approve.")
  let prompt = "The implementation plan below has been approved. Exit planning and execute it now.\n" &
    "Write tools are enabled. Implement all planned changes directly, verify them, and report the outcome.\n\n" &
    "--- Approved Plan ---\n" & planText
  opOk((planText: planText, version: planVersion, prompt: prompt))

proc shellTaskInfoToJson*(task: ShellTaskInfo): JsonNode =
  result = %*{
    "id": task.id,
    "command": task.command,
    "logPath": task.logPath,
    "state": $task.state,
    "exitCode": task.exitCode,
    "error": task.error
  }
  if task.cwd.len > 0:
    result["cwd"] = %task.cwd
  if task.createdAt.len > 0:
    result["createdAt"] = %task.createdAt

proc opListShellTasks*(rt: AgentRuntime): JsonNode =
  result = newJArray()
  if rt.shellTasks.isNil:
    return
  for task in rt.shellTasks.list():
    result.add(shellTaskInfoToJson(task))

proc opStartShellTask*(rt: AgentRuntime, command: string,
                       prompt: PermissionPromptCallback = nil): SessionOpResult[JsonNode] =
  let cleaned = command.strip()
  if cleaned.len == 0:
    return opErr[JsonNode](soekInvalidArgs, "command is required")
  if rt.planMode:
    return opErr[JsonNode](soekConflict, "Background shell commands are disabled in read-only Plan Mode.")
  if rt.shellTasks.isNil:
    rt.shellTasks = newShellTaskManager()
  try:
    let effectivePrompt = if not prompt.isNil: prompt
      elif not rt.security.isNil: rt.security.prompt
      else: nil
    let id = rt.shellTasks.startUserShellTask(cleaned, rt.cfg.cwd, rt.cfg.settings,
      rt.security, effectivePrompt)
    opOk(%*{"id": id, "status": "running"})
  except CatchableError as e:
    opErr[JsonNode](soekIoError, e.msg)

proc opReadShellTaskLog*(rt: AgentRuntime, id: int): SessionOpResult[JsonNode] =
  if id <= 0:
    return opErr[JsonNode](soekInvalidArgs, "task id must be a positive integer")
  if rt.shellTasks.isNil:
    return opErr[JsonNode](soekNotFound, "Unknown shell task #" & $id)
  let tail = rt.shellTasks.readTail(id)
  if tail.error.len > 0:
    return opErr[JsonNode](soekNotFound, tail.error)
  opOk(%*{
    "task": shellTaskInfoToJson(tail.task),
    "text": tail.text,
    "truncated": tail.truncated,
    "diskCapped": tail.diskCapped
  })

proc opStopShellTask*(rt: AgentRuntime, id: int): SessionOpResult[JsonNode] =
  if id <= 0:
    return opErr[JsonNode](soekInvalidArgs, "task id must be a positive integer")
  if rt.shellTasks.isNil:
    return opErr[JsonNode](soekNotFound, "Unknown shell task #" & $id)
  let err = rt.shellTasks.stop(id)
  if err.len > 0:
    let kind = if err.startsWith("Unknown"): soekNotFound else: soekConflict
    return opErr[JsonNode](kind, err)
  opOk(%*{"id": id, "stopping": true})

proc opManageAgentWorktree*(rt: AgentRuntime, id, action: string): SessionOpResult[JsonNode] =
  let cleanedId = id.strip()
  if cleanedId.len == 0:
    return opErr[JsonNode](soekInvalidArgs, "agent id is required")
  if rt.planMode:
    return opErr[JsonNode](soekConflict,
      "worktree " & action & " is unavailable in read-only Plan Mode.")
  let mgr = rt.getSubagentManager()
  if mgr.isNil:
    return opErr[JsonNode](soekNotFound, "No subagents have been started in this session.")
  let reply = case action.toLowerAscii()
    of "merge": mgr.mergeAgentWorktree(cleanedId)
    of "discard": mgr.discardAgentWorktree(cleanedId)
    else:
      return opErr[JsonNode](soekInvalidArgs, "Unknown worktree action: " & action)
  let text = collectText(reply.content)
  if reply.isError:
    let kind = if "Unknown" in text or "not found" in text.toLowerAscii(): soekNotFound else: soekConflict
    return opErr[JsonNode](kind, text)
  let parsed = try: parseJson(text) except CatchableError: %*{"message": text}
  opOk(parsed)

proc opSideQuestion*(rt: AgentRuntime, question: string,
                     abort: AbortFlag = nil): SessionOpResult[JsonNode] =
  let cleaned = question.strip()
  if cleaned.len == 0:
    return opErr[JsonNode](soekInvalidArgs, "question is required")
  let reply = rt.askSideQuestion(cleaned, abort = abort)
  if reply.stopReason == srAborted:
    return opErr[JsonNode](soekConflict, "Side question aborted")
  if reply.stopReason == srError:
    return opErr[JsonNode](soekInternal, reply.errorMessage)
  opOk(%*{
    "text": collectText(reply.assistantBlocks),
    "usage": reply.usage.toJson()
  })

proc searchHitToJson*(hit: SessionSearchHit): JsonNode =
  %*{
    "sessionId": hit.summary.id,
    "filePath": hit.summary.filePath,
    "cwd": hit.summary.cwd,
    "displayName": hit.summary.displayName,
    "timestamp": hit.summary.timestamp,
    "messageCount": hit.summary.messageCount,
    "snippet": hit.snippet,
    "matchedInBody": hit.matchedInBody
  }

type BrowserAction* = enum
  baStatus = "status"
  baConfig = "config"
  baConnect = "connect"
  baOpenLogin = "open-login"
  baReset = "reset"
  baDebug = "debug"

proc opBrowser*(cfg: ConfigBundle, action: BrowserAction, payload: JsonNode = nil): SessionOpResult[JsonNode] =
  template status(): JsonNode =
    browserStatusToJson(browserStatus(cfg.agentDir, cfg.settings.browser))
  case action
  of baStatus: discard
  of baConfig:
    let parsed = applyBrowserConfigJson(cfg.settings.browser, payload, cfg.cwd)
    if not parsed.ok: return opErr[JsonNode](soekInvalidArgs, parsed.error)
    let normalized = normalizeBrowserSettings(parsed.cfg)
    if not saveBrowserSettings(cfg.agentDir, normalized):
      return opErr[JsonNode](soekIoError, "Failed to save browser settings")
    cfg.settings.browser = normalized
  of baConnect:
    let res = connectChrome(cfg.agentDir, cfg.settings.browser)
    if not res.ok: return opErr[JsonNode](soekConflict, res.error)
    var next = cfg.settings.browser
    next.mode = "auto-connect"
    cfg.settings.browser = normalizeBrowserSettings(next)
    let saved = saveBrowserSettings(cfg.agentDir, cfg.settings.browser)
    let data = status()
    data["output"] = %res.output
    data["settingsSaved"] = %saved
    return opOk(data)
  of baOpenLogin:
    let url = payload{"url"}.getStr(payload{"startUrl"}.getStr(""))
    let res = openBrowserForLogin(cfg.agentDir, cfg.settings.browser, url)
    if not res.ok: return opErr[JsonNode](soekConflict, res.error)
  of baReset:
    let res = resetBrowserProfile(cfg.agentDir, cfg.settings.browser)
    if not res.ok: return opErr[JsonNode](soekConflict, res.error)
  of baDebug:
    let res = openChromeDebugPage(cfg.settings.browser, allowOsc52 = false)
    if not res.ok: return opErr[JsonNode](soekConflict, res.error)
    return opOk(%*{"copied": res.copied, "clipboard": res.clipboard, "chrome": res.chrome, "url": ChromeDebugURL})
  opOk(status())
