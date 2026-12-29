# Stable embedding facade. Do not import internal agent/session/tui modules directly.

from ./goal import GoalDefaultMaxCycles
import std/[atomics, json, locks, options, os, strutils]
import ./[types, config, trust, provider, session, agent, runtime_factory,
          rewind, session_ops, browser]

type
  NiyaAgentOptions* = object
    cwd*, agentDir*: string
    projectTrusted*: bool
    model*, provider*, apiKey*: string
    thinking*: Option[ThinkingLevel]
    tools*: seq[string]
    security*: Option[SecurityMode]
    permissionPrompt*: PermissionPromptCallback
    askQuestion*: AskQuestionCallback
    sandbox*: SandboxMode
    sessionPath*: string
    resume*: bool
    persist*: bool
    maxTurns*: int
    subagents*: bool
    noMcp*: bool
    transport*: HttpStreamTransport

  NiyaEventKind* = enum
    nieTextDelta
    nieThinkingDelta
    nieToolStart
    nieToolUpdate
    nieToolEnd
    nieUsage
    nieNotice
    nieCompaction
    nieRunEnd
    nieError

  NiyaEvent* = object
    kind*: NiyaEventKind
    text*: string
    toolName*: string
    toolArgs*: JsonNode
    usage*: Usage
    isError*: bool
    stopReason*: StopReason
    turns*: int

  NiyaEventCallback* = proc(ev: NiyaEvent) {.closure.}

  OwnedLock = object
    raw: Lock
    initialized: bool

  NiyaAgent* = ref object
    stateLock: OwnedLock
    bundle: RuntimeBundle
    currentAbort: AbortFlag
    busy: bool
    closed: Atomic[bool]

proc `=destroy`(l: var OwnedLock) =
  if l.initialized:
    deinitLock(l.raw)

proc `=copy`(dest: var OwnedLock, src: OwnedLock) {.error.}

proc initOwnedLock(l: var OwnedLock) =
  initLock(l.raw)
  l.initialized = true

proc isClosed(a: NiyaAgent): bool {.inline.} =
  a.isNil or a.closed.load(moAcquire)

proc mapEvent(ev: AgentEvent): Option[NiyaEvent] =
  case ev.kind
  of aekStream:
    case ev.streamEvent.kind
    of sekTextDelta:
      some(NiyaEvent(kind: nieTextDelta, text: ev.streamEvent.textDelta))
    of sekThinkingDelta:
      some(NiyaEvent(kind: nieThinkingDelta, text: ev.streamEvent.thinkingDelta))
    of sekError:
      some(NiyaEvent(kind: nieError, text: ev.streamEvent.errorMsg, isError: true))
    else:
      none(NiyaEvent)
  of aekToolStart:
    some(NiyaEvent(kind: nieToolStart, toolName: ev.toolName, toolArgs: ev.toolArgs))
  of aekToolUpdate:
    some(NiyaEvent(kind: nieToolUpdate, toolName: ev.updateToolName, text: ev.partialOutput))
  of aekToolEnd:
    some(NiyaEvent(kind: nieToolEnd, toolName: ev.endToolName,
      text: collectText(ev.toolOutput.content), isError: ev.toolOutput.isError))
  of aekAssistantEnd:
    some(NiyaEvent(kind: nieUsage, usage: ev.assistantMessage.usage))
  of aekCompaction:
    some(NiyaEvent(kind: nieCompaction, text: ev.compactionReason,
      isError: ev.compactionError.len > 0))
  of aekNotice:
    some(NiyaEvent(kind: nieNotice, text: ev.text))
  of aekRunEnd:
    some(NiyaEvent(kind: nieRunEnd, usage: ev.finalMessage.usage,
      stopReason: ev.finalMessage.stopReason, turns: ev.totalTurns,
      isError: ev.finalMessage.stopReason == srError))
  else:
    none(NiyaEvent)

proc newNiyaAgent*(opts: NiyaAgentOptions): NiyaAgent =
  ## Create an agent around a new, resumed, or supplied session.
  var cwd = opts.cwd.strip()
  if cwd.len == 0:
    cwd = getCurrentDir()
  var agentDir = opts.agentDir.strip()
  if agentDir.len == 0:
    agentDir = getAgentDir()
  let buildOptions = RuntimeBuildOptions(
    cwd: cwd,
    agentDir: agentDir,
    projectTrusted: opts.projectTrusted,
    overrides: RuntimeConfigOverrides(securityMode: opts.security),
    securityPrompt: opts.permissionPrompt,
    askQuestion: opts.askQuestion,
    sandboxMode: opts.sandbox,
    modelPattern: opts.model,
    providerOverride: opts.provider,
    cliApiKey: opts.apiKey,
    thinking: opts.thinking,
    toolOverrides: (if opts.tools.len > 0: @[opts.tools] else: @[]),
    noTools: false,
    noMcp: opts.noMcp,
    subagentsEnabled: opts.subagents,
    maxTurns: opts.maxTurns,
    transport: opts.transport
  )
  let cfg = prepareConfig(buildOptions)
  let sessionsRoot = resolveSessionsRoot(cfg, "")
  var session: SessionManager
  var sessionPath = opts.sessionPath.strip()
  if sessionPath.len > 0:
    sessionPath = resolvePathFrom(sessionPath, cwd)
    if not fileExists(sessionPath):
      raise newException(IOError, "Session file not found: " & sessionPath)
    session = loadSessionFile(sessionPath, persist = opts.persist)
  elif opts.resume:
    let existing = listSessions(sessionsRoot, cwd)
    if existing.len == 0:
      raise newException(IOError, "No saved sessions for this workspace.")
    session = loadSessionFile(existing[0].filePath, persist = opts.persist)
  else:
    session = newSessionManager(cwd, sessionsRoot, persist = opts.persist)
  try:
    result = NiyaAgent(bundle: buildRuntimeBundle(buildOptions, session, cfg))
    result.stateLock.initOwnedLock()
  except CatchableError:
    session.close()
    raise

proc releaseOperation(a: NiyaAgent) =
  var pending: RuntimeBundle
  withLock a.stateLock.raw:
    a.busy = false
    a.currentAbort = nil
    if a.closed.load(moAcquire):
      pending = a.bundle
      a.bundle = nil
  if not pending.isNil:
    pending.close()

proc prompt*(a: NiyaAgent, text: string, onEvent: NiyaEventCallback = nil,
             abort: AbortFlag = nil, images: seq[ContentBlock] = @[]): AgentMessage =
  ## Run one blocking turn. `onEvent` runs on the calling thread.
  if a.isClosed():
    raise newException(IOError, "NiyaAgent is closed.")
  var runBundle: RuntimeBundle
  var runAbort: AbortFlag
  acquire(a.stateLock.raw)
  if a.closed.load(moAcquire) or a.bundle.isNil:
    release(a.stateLock.raw)
    raise newException(IOError, "NiyaAgent is closed.")
  if a.busy:
    release(a.stateLock.raw)
    raise newException(IOError, "NiyaAgent already has an active turn.")
  a.busy = true
  runAbort = if abort.isNil: newAbortFlag() else: abort
  a.currentAbort = runAbort
  runBundle = a.bundle
  release(a.stateLock.raw)
  defer: releaseOperation(a)
  let mapper = proc(ev: AgentEvent) =
    if onEvent.isNil:
      return
    let mapped = mapEvent(ev)
    if mapped.isSome:
      onEvent(mapped.get)
  runBundle.rt.runPrompt(text, extraImages = images, onEvent = mapper, abort = runAbort, literalPrompt = true)

proc interrupt*(a: NiyaAgent) =
  if a.isClosed():
    return
  acquire(a.stateLock.raw)
  let ab = a.currentAbort
  release(a.stateLock.raw)
  if not ab.isNil:
    ab.aborted = true

proc close*(a: NiyaAgent) =
  if a.isClosed():
    return
  # A callback can close its own agent. Never wait for the calling operation.
  var pending: RuntimeBundle
  withLock a.stateLock.raw:
    if a.closed.exchange(true, moAcquireRelease): return
    if a.busy:
      if not a.currentAbort.isNil: a.currentAbort.aborted = true
    else:
      pending = a.bundle
      a.bundle = nil
  if not pending.isNil: pending.close()

template acquireIdleBundle(a: NiyaAgent, runBundle: untyped, body: untyped) =
  if a.isClosed():
    raise newException(IOError, "NiyaAgent is closed.")
  var runBundle: RuntimeBundle = nil
  acquire(a.stateLock.raw)
  if a.closed.load(moAcquire) or a.bundle.isNil:
    release(a.stateLock.raw)
    raise newException(IOError, "NiyaAgent is closed.")
  if a.busy:
    release(a.stateLock.raw)
    raise newException(IOError, "NiyaAgent already has an active turn.")
  a.busy = true
  runBundle = a.bundle
  release(a.stateLock.raw)
  defer: releaseOperation(a)
  body

proc sessionId*(a: NiyaAgent): string =
  if a.isNil:
    return ""
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  if a.closed.load(moAcquire) or a.bundle.isNil: "" else: a.bundle.rt.session.id

proc sessionPath*(a: NiyaAgent): string =
  if a.isNil:
    return ""
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  if a.closed.load(moAcquire) or a.bundle.isNil: "" else: a.bundle.rt.session.filePath

proc loadSession*(a: NiyaAgent, path: string) =
  ## Switch to a persisted session; the previous session is closed.
  acquireIdleBundle(a, b):
    let resolved = resolvePathFrom(path, b.cfg.cwd)
    let session = loadSessionFile(resolved, persist = b.rt.session.persist)
    b.rt.switchSession(session)

proc forkSession*(a: NiyaAgent, entryId: string): string =
  acquireIdleBundle(a, b):
    let res = opForkSession(b.rt, entryId)
    if not res.ok:
      raise newException(IOError, res.error)
    return res.value.sessionId

proc setModel*(a: NiyaAgent, providerModel: string) =
  acquireIdleBundle(a, b):
    let res = opSetModel(b.rt, "", providerModel, allowPatternFallback = true)
    if not res.ok:
      raise newException(ValueError, res.error)

proc setThinking*(a: NiyaAgent, level: ThinkingLevel) =
  acquireIdleBundle(a, b):
    b.rt.switchThinkingLevel(clampThinkingLevel(b.rt.currentModel, level))

proc setGoal*(a: NiyaAgent, text: string, verifierModel = "", verifyCommand = "",
              maxCycles = GoalDefaultMaxCycles, maxCostUsd = 0.0): bool =
  ## Arm a verified goal; the next prompt and later turns run the verifier.
  acquireIdleBundle(a, b):
    return opSetGoal(b.rt, text, verifierModel, verifyCommand, maxCycles, maxCostUsd).ok

proc goal*(a: NiyaAgent): JsonNode =
  ## Return the current goal state, or JSON null when none is set.
  if a.isNil:
    return newJNull()
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.closed.load(moAcquire) or a.bundle.isNil:
    return newJNull()
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  opGetGoal(a.bundle.rt)

proc cancelGoal*(a: NiyaAgent) =
  if a.isNil or a.isClosed():
    return
  acquireIdleBundle(a, b):
    discard opUpdateGoal(b.rt, "cancel")

proc pauseGoal*(a: NiyaAgent) =
  if a.isNil or a.isClosed():
    return
  acquireIdleBundle(a, b):
    discard opUpdateGoal(b.rt, "pause")

proc resumeGoal*(a: NiyaAgent) =
  if a.isNil or a.isClosed():
    return
  acquireIdleBundle(a, b):
    discard opUpdateGoal(b.rt, "resume")

proc listModels*(a: NiyaAgent): JsonNode =
  ## Return configured models in the same shape as the RPC model list.
  if a.isNil:
    return newJArray()
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.closed.load(moAcquire) or a.bundle.isNil:
    return newJArray()
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  opListModelsJson(a.bundle.rt)

proc rewind*(a: NiyaAgent, entryId: string, files = true, force = false): RewindResult =
  ## Move the conversation branch and tracked files in this agent's session.
  acquireIdleBundle(a, b):
    let res = opRewindSession(b.rt, entryId, moveFiles = files, force = force)
    if not res.ok:
      return RewindResult(targetEntryId: entryId, errorMessage: res.error)
    return res.value

proc securityMode*(a: NiyaAgent): SecurityMode =
  if a.isNil: return smAuto
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  if a.closed.load(moAcquire) or a.bundle.isNil or a.bundle.rt.security.isNil: smAuto
  else: a.bundle.rt.security.mode

proc setSecurityMode*(a: NiyaAgent, mode: SecurityMode) =
  acquireIdleBundle(a, b):
    let res = opSetSecurityMode(b.rt, $mode)
    if not res.ok:
      raise newException(ValueError, res.error)

proc planMode*(a: NiyaAgent): bool =
  if a.isNil: return false
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  if a.closed.load(moAcquire) or a.bundle.isNil: false
  else: a.bundle.rt.planMode

proc setPlanMode*(a: NiyaAgent, enabled: bool): JsonNode =
  acquireIdleBundle(a, b):
    return opSetPlanMode(b.rt, enabled).value

proc plan*(a: NiyaAgent): JsonNode =
  if a.isNil: return newJNull()
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.closed.load(moAcquire) or a.bundle.isNil: return newJNull()
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  opGetPlan(a.bundle.rt)

proc approvePlan*(a: NiyaAgent): tuple[planText: string, version: int, prompt: string] =
  acquireIdleBundle(a, b):
    let res = opApprovePlan(b.rt)
    if not res.ok:
      raise newException(IOError, res.error)
    return res.value

proc handoffPlan*(a: NiyaAgent, notes = ""): tuple[sessionId, planText, prompt: string] =
  acquireIdleBundle(a, b):
    let res = opHandoffPlan(b.rt, notes)
    if not res.ok:
      raise newException(IOError, res.error)
    return (sessionId: res.value.sessionId, planText: res.value.planText, prompt: res.value.handoffPrompt)

proc listShellTasks*(a: NiyaAgent): JsonNode =
  if a.isNil: return newJArray()
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  if a.closed.load(moAcquire) or a.bundle.isNil: return newJArray()
  opListShellTasks(a.bundle.rt)

proc startShellTask*(a: NiyaAgent, command: string): int =
  acquireIdleBundle(a, b):
    let res = opStartShellTask(b.rt, command)
    if not res.ok:
      raise newException(IOError, res.error)
    return res.value{"id"}.getInt(0)

proc readShellTaskLog*(a: NiyaAgent, id: int): JsonNode =
  if a.isNil: raise newException(IOError, "NiyaAgent is closed.")
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  if a.closed.load(moAcquire) or a.bundle.isNil:
    raise newException(IOError, "NiyaAgent is closed.")
  let res = opReadShellTaskLog(a.bundle.rt, id)
  if not res.ok:
    raise newException(IOError, res.error)
  res.value

proc stopShellTask*(a: NiyaAgent, id: int) =
  if a.isNil: return
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  if a.closed.load(moAcquire) or a.bundle.isNil: return
  let res = opStopShellTask(a.bundle.rt, id)
  if not res.ok:
    raise newException(IOError, res.error)

proc mergeAgentWorktree*(a: NiyaAgent, id: string): JsonNode =
  acquireIdleBundle(a, b):
    let res = opManageAgentWorktree(b.rt, id, "merge")
    if not res.ok:
      raise newException(IOError, res.error)
    return res.value

proc discardAgentWorktree*(a: NiyaAgent, id: string): JsonNode =
  acquireIdleBundle(a, b):
    let res = opManageAgentWorktree(b.rt, id, "discard")
    if not res.ok:
      raise newException(IOError, res.error)
    return res.value

proc askSideQuestion*(a: NiyaAgent, question: string, abort: AbortFlag = nil): AgentMessage =
  acquireIdleBundle(a, b):
    return b.rt.askSideQuestion(question, abort = abort)

proc searchSessions*(a: NiyaAgent, query: string, allWorkspaces = true,
                     limit = 50): seq[SessionSearchHit] =
  if a.isNil: return @[]
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  if a.closed.load(moAcquire) or a.bundle.isNil: return @[]
  opSearchSessions(a.bundle.rt, query, allWorkspaces = allWorkspaces, limit = limit)

proc browserStatusJson*(a: NiyaAgent): JsonNode =
  ## Return the same browser status shape as RPC and HTTP.
  if a.isNil:
    return newJNull()
  acquire(a.stateLock.raw)
  defer: release(a.stateLock.raw)
  if a.closed.load(moAcquire) or a.bundle.isNil:
    return newJNull()
  if a.busy: raise newException(IOError, "NiyaAgent already has an active turn.")
  let cfg = a.bundle.rt.cfg
  browserStatusToJson(browserStatus(cfg.agentDir, cfg.settings.browser))

proc setBrowserConfig*(a: NiyaAgent, config: JsonNode): JsonNode =
  ## Update user-scoped browser settings; raises ValueError on invalid input or IOError on save failure.
  acquireIdleBundle(a, b):
    let parsed = applyBrowserConfigJson(b.rt.cfg.settings.browser, config, b.rt.cfg.cwd)
    if not parsed.ok:
      raise newException(ValueError, parsed.error)
    if not saveBrowserSettings(b.rt.cfg.agentDir, parsed.cfg):
      raise newException(IOError, "Failed to save browser settings.")
    b.rt.cfg.settings.browser = normalizeBrowserSettings(parsed.cfg)
    return browserStatusToJson(browserStatus(b.rt.cfg.agentDir, b.rt.cfg.settings.browser))

proc connectBrowser*(a: NiyaAgent): JsonNode =
  ## Authorize auto-connect against the running Chrome instance; returns status plus output.
  acquireIdleBundle(a, b):
    let res = connectChrome(b.rt.cfg.agentDir, b.rt.cfg.settings.browser)
    if not res.ok:
      raise newException(IOError, res.error)
    var next = b.rt.cfg.settings.browser
    next.mode = "auto-connect"
    let saved = saveBrowserSettings(b.rt.cfg.agentDir, next)
    b.rt.cfg.settings.browser = normalizeBrowserSettings(next)
    var data = browserStatusToJson(browserStatus(b.rt.cfg.agentDir, b.rt.cfg.settings.browser))
    data["output"] = %res.output
    data["settingsSaved"] = %saved
    return data

proc openBrowserLogin*(a: NiyaAgent, url = ""): JsonNode =
  ## Open the dedicated persistent profile Chrome login window.
  acquireIdleBundle(a, b):
    let res = openBrowserForLogin(b.rt.cfg.agentDir, b.rt.cfg.settings.browser, url)
    if not res.ok:
      raise newException(IOError, res.error)
    return browserStatusToJson(browserStatus(b.rt.cfg.agentDir, b.rt.cfg.settings.browser))

proc resetBrowserProfile*(a: NiyaAgent): JsonNode =
  ## Clear the dedicated persistent browser profile directory.
  acquireIdleBundle(a, b):
    let res = resetBrowserProfile(b.rt.cfg.agentDir, b.rt.cfg.settings.browser)
    if not res.ok:
      raise newException(IOError, res.error)
    return browserStatusToJson(browserStatus(b.rt.cfg.agentDir, b.rt.cfg.settings.browser))

proc openBrowserDebug*(a: NiyaAgent): JsonNode =
  ## Copy chrome://inspect/#remote-debugging to the clipboard and foreground Chrome.
  acquireIdleBundle(a, b):
    let res = openChromeDebugPage(b.rt.cfg.settings.browser, allowOsc52 = false)
    if not res.ok:
      raise newException(IOError, res.error)
    return %*{
      "copied": res.copied,
      "clipboard": res.clipboard,
      "chrome": res.chrome,
      "url": ChromeDebugURL
    }
