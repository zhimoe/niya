# Local HTTP API + SSE. One worker thread per session; the async loop only routes.

import std/[asynchttpserver, asyncdispatch, asyncnet, atomics, deques, httpcore, json, locks,
            net, options, os, sets, sequtils, strutils, sysrand, tables, times, uri]
when defined(windows):
  from std/winlean import openProcess, closeHandle, waitForSingleObject, getStdHandle, STD_INPUT_HANDLE
else:
  from std/posix import kill, Pid, SIGTERM, signal, ESRCH
import ./[question_json, file_snapshots, skills, process_io, types, config, trust, provider, session, agent, runtime_factory, event_json,
          state_json, release_info, rewind, utf8, cli_options, session_ops, workspace_diff, subagents, mcp, shell_tasks]

const
  MaxCatalogJobs = 4
  MaxHttpConnections = 128
  HttpReadTimeoutMs = 10_000
  SseHistoryLimit* = 512
  SseSubscriberQueueSize* = 256
  MaxSseSubscribersPerSession* = 32
  SseWriteTimeoutMs* = 5000

type
  ServeOptions = object
    host: string
    port: int
    token: string
    workspace: string
    agentDir: string
    modelPattern, providerOverride, cliApiKey: string
    security: Option[SecurityMode]
    sandboxMode: SandboxMode
    noMcp, subagentsEnabled, allowRemote, tokenGenerated: bool
    maxSessions, timeout, parentPid: int
    printReady, stdinClose: bool
    roots: seq[string]

  DialogInfo = ref object
    resolved: Atomic[bool]
    decision: PermissionDecision
    payload, answers: string

  SseSubscriber = object
    channel: Channel[string]
    overflowed: Atomic[bool]
    droppedCount: Atomic[int]
    lastDroppedId: Atomic[int]

  WorkerReply = object
    status: int
    body: string

  WorkerReplyBox = ref object
    ready: Atomic[bool]
    reply: WorkerReply

  WorkerOp = enum
    woClose = "close"
    woPrompt = "prompt"
    woCompact = "compact"
    woRename = "rename"
    woEntries = "entries"
    woExport = "export"
    woDiff = "diff"
    woResources = "resources"
    woMessages = "messages"
    woTree = "tree"
    woStats = "stats"
    woSetModel = "set_model"
    woSetThinking = "set_thinking"
    woSetMode = "set_mode"
    woPlanGet = "plan_get"
    woPlanAction = "plan_action"
    woTasksList = "tasks_list"
    woTasksRun = "tasks_run"
    woTasksLog = "tasks_log"
    woTasksStop = "tasks_stop"
    woAgentsWorktree = "agents_worktree"
    woBtw = "btw"
    woGoalGet = "goal_get"
    woGoalSet = "goal_set"
    woGoalAction = "goal_action"
    woRewind = "rewind"
    woRewindPlan = "rewind_plan"
    woRewindJournalGet = "rewind_journal_get"
    woRewindJournalClear = "rewind_journal_clear"
    woRewindJournalRecover = "rewind_journal_recover"
    woForkFile = "fork_file"

  WorkerRequest = object
    op: WorkerOp
    payload: string
    replyBox: WorkerReplyBox

  SessionMetadata = object
    modelId: string
    modelProvider: string
    tree, stats: string
    messageCount: int
    sessionPath: string
    goalJson, stateJson, messages, leaf, name, created, updated, changes: string

  HttpSession = ref object
    id: string
    cwd: string
    bundle: RuntimeBundle
    commands: Channel[WorkerRequest]
    abort: AbortFlag
    busy: Atomic[bool]
    closing: Atomic[bool]
    closed: Atomic[bool]
    workerDone: Atomic[bool]
    threadJoined: Atomic[bool]
    resourcesReleased: Atomic[bool]
    activeSubscribers: Atomic[int]
    activeWorkerCalls, activeAgentCalls: Atomic[int]
    metaLock: Lock
    meta: SessionMetadata
    subscribers: seq[ptr SseSubscriber]
    subscribersLock: Lock
    eventSeq: int
    instanceId, activeTurnId, lastRun: string
    eventHistory: Deque[tuple[id: int, payload: string]]
    dialogs: Table[string, DialogInfo]
    timeout: int
    streaming, compacting: Atomic[bool]
    draft, thinking, workspaceDiff: string
    nextDialogId: int
    thread: Thread[HttpSession]

  ServeState = ref object
    globalSubscribers, catalogJobs: int
    opts: ServeOptions
    sessions: Table[string, HttpSession]
    stop: Atomic[bool]
    server: AsyncHttpServer

proc randomToken(): string =
  let bytes = urandom(32)
  for b in bytes:
    result.add(toHex(int(b), 2).toLowerAscii())

proc header(req: Request, name: string): string =
  try:
    result = string(req.headers[name])
  except CatchableError:
    result = ""

proc respondJson(req: Request, code: HttpCode, node: JsonNode) {.async.} =
  await req.respond(code, encodeJsonUtf8(node),
    newHttpHeaders({"Content-Type": "application/json"}))

proc respondRawJson(req: Request, code: HttpCode, body: string) {.async.} =
  await req.respond(code, body,
    newHttpHeaders({"Content-Type": "application/json"}))

proc errorCode(status: int): string =
  case status
  of 401: "unauthorized"
  of 403: "forbidden"
  of 404, 410: "not_found"
  of 405: "unsupported"
  of 409: "busy"
  of 422: "not_a_git_worktree"
  of 429, 503: "queue_full"
  of 500: "internal"
  else: "invalid_request"

proc respondError(req: Request, code: HttpCode, message: string, reason = "") {.async.} =
  await respondJson(req, code, %*{"error": message, "code": (if reason.len > 0: reason else: errorCode(int(code)))})

proc statusForOpError(kind: SessionOpErrorKind): int =
  case kind
  of soekNone: 200
  of soekInvalidArgs, soekUnavailable: 400
  of soekNotFound: 404
  of soekConflict: 409
  of soekIoError, soekInternal: 500

proc replyOk(node: JsonNode, status = 200): WorkerReply =
  WorkerReply(status: status, body: encodeJsonUtf8(node))

proc replyErr(status: int, message: string): WorkerReply =
  WorkerReply(status: status, body: encodeJsonUtf8(%*{"error": message, "code": errorCode(status)}))

proc safeTokenEquals(a, b: string): bool =
  if a.len != b.len:
    return false
  var diff = 0
  for i in 0 ..< a.len:
    diff = diff or (ord(a[i]) xor ord(b[i]))
  diff == 0

proc authorized(state: ServeState, req: Request): bool =
  if req.url.path == "/v1/health":
    return true
  let auth = header(req, "authorization")
  if not auth.startsWith("Bearer "):
    return false
  safeTokenEquals(auth[7 .. ^1], state.opts.token)

proc hostAllowed(state: ServeState, host: string): bool =
  let trimmed = host.strip().toLowerAscii()
  if trimmed.len == 0:
    return false
  let name =
    if trimmed.startsWith("["):
      let closeIdx = trimmed.find(']')
      if closeIdx <= 1: return false
      trimmed[1 ..< closeIdx]
    elif trimmed.count(':') == 1:
      trimmed.split(':')[0]
    else:
      trimmed
  if name.len == 0:
    return false
  if name in ["127.0.0.1", "localhost", "::1"]:
    return true
  if state.opts.allowRemote:
    return name == state.opts.host.toLowerAscii().strip(chars = {'[', ']'}) or
      name.allCharsInSet({'0'..'9', '.', ':'})
  false

proc originAllowed(req: Request): bool =
  let origin = header(req, "origin")
  if origin.len == 0:
    return true
  let host = header(req, "host")
  origin in ["http://" & host, "https://" & host]

proc providerOrigin(raw: string): string =
  let url = parseUri(raw)
  if url.hostname.len > 0:
    result = url.scheme & "://" & url.hostname
    if url.port.len > 0: result.add(":" & url.port)

proc refreshSessionMeta(session: HttpSession) =
  ## Must be called only before worker start or from the owning worker thread.
  let rt = session.bundle.rt
  let modelId = rt.currentModel.id
  let modelProvider = rt.currentModel.provider
  let context = rt.session.buildActiveContext().messages
  let msgCount = context.len
  let state = buildRpcStateJson(rt)
  state["contextUsage"] = buildContextUsageJson(rt, context)
  state["model"]["baseUrl"] = %providerOrigin(rt.currentModel.baseUrl)
  state["plan"] = opGetPlan(rt)
  state["plan"]["pendingApproval"] = %(rt.planMode and rt.lastPlanText.len > 0 and
    rt.planDraftVersion > state["plan"]{"approvedVersion"}.getInt)
  let messages = newJArray()
  for msg in context: messages.add(msg.toJson())
  let changes = newJArray()
  var mutations = initTable[string, JsonNode]()
  let store = openFileSnapshotStore(rt.session)
  if store.isSome:
    for change in store.get.loadIndex():
      if change.outside: continue
      let status = if not change.existedBefore: "added" elif not change.existedAfter: "deleted" else: "modified"
      mutations.mgetOrPut(change.entryId, newJArray()).add(%*{"path":change.rel,"status":status})

  for entry in rt.session.activeBranchEntries():
    if entry.kind == sekMessage and entry.message.role == mrToolResult:
      let msg = entry.message.toJson()
      if entry.id in mutations: msg["mutations"] = mutations[entry.id]
      if entry.id in mutations or msg{"diff"}.getStr.len > 0 or msg{"fullOutputPath"}.getStr.len > 0:
        msg["entryId"] = %entry.id
        changes.add(msg)
  let sessionPath = rt.session.filePath
  let goalJson = encodeJsonUtf8(%*{"goal": opGetGoal(rt)})
  let meta = SessionMetadata(
    tree: encodeJsonUtf8(opGetTree(rt)), stats: encodeJsonUtf8(opGetSessionStats(rt)),
    name: rt.session.displayName, created: rt.session.createdAtIso,
    updated: (if rt.session.entries.len > 0: rt.session.entries[^1].timestamp else: rt.session.createdAtIso),
    stateJson: encodeJsonUtf8(state), messages: encodeJsonUtf8(messages),
    leaf: rt.session.leafId, changes: encodeJsonUtf8(changes),
    modelId: modelId,
    modelProvider: modelProvider,
    messageCount: msgCount,
    sessionPath: sessionPath,
    goalJson: goalJson
  )
  withLock session.metaLock:
    session.meta = meta

proc publishLocked(session: HttpSession, payload: string) =
  inc session.eventSeq
  let eventId = session.eventSeq
  let framed = $eventId & "\t" & payload
  session.eventHistory.addLast((eventId, payload))
  if session.eventHistory.len > SseHistoryLimit:
    discard session.eventHistory.popFirst()
  for sub in session.subscribers:
    if not sub.channel.trySend(framed):
      sub.overflowed.store(true, moRelease)
      discard sub.droppedCount.fetchAdd(1, moRelaxed)
      sub.lastDroppedId.store(eventId, moRelease)

proc publish(session: HttpSession, payload: string) =
  withLock session.subscribersLock:
    session.publishLocked(payload)

proc snapshotLocked(session: HttpSession): string

proc subscribe(session: HttpSession, lastEventId: Option[int]): tuple[
    subscriber: ptr SseSubscriber,
    replay: seq[string],
    historyGap: bool,
    oldestAvailableId: int,
    latestEventId: int] =
  let sub = cast[ptr SseSubscriber](allocShared0(sizeof(SseSubscriber)))
  sub.channel.open(SseSubscriberQueueSize)
  sub.overflowed.store(false, moRelaxed)
  sub.droppedCount.store(0, moRelaxed)
  sub.lastDroppedId.store(0, moRelaxed)
  acquire(session.subscribersLock)
  session.subscribers.add(sub)
  result.latestEventId = session.eventSeq
  if session.eventHistory.len > 0:
    result.oldestAvailableId = session.eventHistory[0].id
  if lastEventId.isSome:
    let requested = lastEventId.get
    if session.eventHistory.len > 0 and requested < session.eventHistory[0].id - 1:
      result.historyGap = true
    elif session.eventHistory.len == 0 and requested < session.eventSeq:
      result.historyGap = true
    if requested > session.eventSeq: result.historyGap = true
    for item in session.eventHistory:
      if item.id > requested:
        result.replay.add($item.id & "\t" & item.payload)
  if lastEventId.isNone or result.historyGap:
    result.replay = @[$session.eventSeq & "\t" & session.snapshotLocked()]
  release(session.subscribersLock)
  result.subscriber = sub

proc unsubscribe(session: HttpSession, sub: ptr SseSubscriber) =
  acquire(session.subscribersLock)
  for i, item in session.subscribers:
    if item == sub:
      session.subscribers.delete(i)
      break
  release(session.subscribersLock)
  while true:
    let (ok, _) = sub.channel.tryRecv()
    if not ok:
      break
  sub.channel.close()
  deallocShared(sub)

proc resolveDialog(session: HttpSession, id, decision: string, answers: JsonNode = nil): bool =
  withLock session.subscribersLock:
    if not session.dialogs.hasKey(id): return false
    let dialog = session.dialogs[id]
    let payload = parseJson(dialog.payload)
    if decision notin ["timeout", "cancel"]:
      if payload["kind"].getStr == "question":
        discard validateAnswers(payload["questions"], answers)
        dialog.answers = encodeJsonUtf8(answers)
      elif decision notin ["allow", "allow_session", "deny"] or
          (decision == "allow_session" and payload["sessionPermissionLabel"].getStr.len == 0):
        raise newException(ValueError, "Invalid permission decision")
    dialog.decision = case decision
      of "allow": pdAllow
      of "allow_session": pdAllowSession
      else: pdDeny
    session.dialogs.del(id)
    session.publishLocked(encodeJsonUtf8(%*{"type":"dialog_resolved", "dialogId":id,
      "decision":decision, "reason":decision}))
    dialog.resolved.store(true, moRelease)
    return true

proc dialogsLocked(session: HttpSession): JsonNode =
  result = newJArray()
  for dialog in session.dialogs.values: result.add(parseJson(dialog.payload))

proc listDialogs(session: HttpSession): JsonNode =
  withLock session.subscribersLock: result = session.dialogsLocked()

proc waitDialog(session: HttpSession, payload: JsonNode): DialogInfo =
  result = DialogInfo(decision: pdDeny)
  var id: string
  withLock session.subscribersLock:
    inc session.nextDialogId
    id = "dlg-" & $session.nextDialogId
    payload["type"] = %"dialog"
    payload["dialogId"] = %id
    result.payload = encodeJsonUtf8(payload)
    session.dialogs[id] = result
    session.publishLocked(result.payload)
  let deadline = epochTime() + session.timeout.float
  while not result.resolved.load(moAcquire):
    if session.closing.load(moAcquire) or session.abort.aborted:
      discard session.resolveDialog(id, "cancel")
    elif session.timeout > 0 and epochTime() >= deadline:
      discard session.resolveDialog(id, "timeout")
    else: sleep(20)

proc httpPermission(session: HttpSession, action: PermissionAction,
                    target, reason: string): PermissionDecision =
  let dialog = session.waitDialog(%*{"kind":"permission", "action": $action,
    "target":target, "reason":reason, "sessionPermissionLabel":action.sessionPermissionLabel()})
  dialog.decision

proc httpQuestions(session: HttpSession, questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
  let payload = %*{"kind":"question", "questions":questions}
  let dialog = session.waitDialog(payload)
  if dialog.answers.len > 0: return validateAnswers(payload["questions"], parseJson(dialog.answers))
  for q in questions:
    result.add(AskQuestionAnswer(id: q.id, question: q.question, cancelled: true))

proc publishRecord(session: HttpSession, record: JsonNode) =
  withLock session.subscribersLock:
    case record["type"].getStr
    of "text_delta": session.draft.add(record["delta"].getStr)
    of "thinking_delta": session.thinking.add(record["delta"].getStr)
    of "compaction_start": session.compacting.store(true)
    of "compaction_end":
      session.compacting.store(false)
      refreshSessionMeta(session)
    of "message_end", "turn_end", "agent_end":
      session.draft = ""
      session.thinking = ""
      refreshSessionMeta(session)
    else: discard
    if record["type"].getStr == "agent_end":
      session.lastRun = encodeJsonUtf8(%*{"type":"agent_end", "turnId":session.activeTurnId,
        "exitCode":record{"exitCode"}.getInt(1), "stopReason":record{"stopReason"}.getStr,
        "errorMessage":record{"errorMessage"}.getStr, "turns":record{"turns"}.getInt})
    session.publishLocked(encodeJsonUtf8(record))

proc sendWorkerReply(req: WorkerRequest, reply: WorkerReply) =
  if not req.replyBox.isNil:
    req.replyBox.reply = reply
    req.replyBox.ready.store(true, moRelease)

type ResourceSettings = object
  skills: seq[Skill]
  templates: seq[PromptTemplate]
  tools, discoverable, servers, disabled: HashSet[string]

proc resources(rt: AgentRuntime, settings: var ResourceSettings, args: JsonNode): WorkerReply =
  # Overrides can only narrow the loadout selected by configuration and trust.
  let catalog = %*{"skills":settings.skills.mapIt(it.name), "templates":settings.templates.mapIt(it.name),
    "tools":toSeq(settings.tools + settings.discoverable), "mcp":toSeq(settings.servers)}
  if args.len > 0:
    if rt.planMode: return replyErr(409, "Exit Plan Mode before changing resources")
    let kind = args{"kind"}.getStr
    let name = args{"name"}.getStr
    if not catalog.hasKey(kind) or %name notin catalog[kind] or
        args{"enabled"}.isNil or args["enabled"].kind != JBool:
      return replyErr(400, "Invalid resource")
    let key = kind & "/" & name
    if args["enabled"].getBool: settings.disabled.excl(key)
    else: settings.disabled.incl(key)
    let disabled = settings.disabled
    rt.skills = settings.skills.filterIt("skills/" & it.name notin disabled)
    rt.promptTemplates = settings.templates.filterIt("templates/" & it.name notin disabled)
    var excluded: HashSet[string]
    for tool in settings.tools + settings.discoverable:
      if "tools/" & tool in disabled: excluded.incl(tool)
    for server in settings.servers:
      let connection = rt.mcpManager.servers[server]
      if "mcp/" & server in disabled:
        connection.state = mcsDisabled
        for tool in connection.remoteTools: excluded.incl(tool.qualifiedName)
      elif connection.state == mcsDisabled:
        connection.state = mcsConnected
    rt.toolRegistry.activeNames = settings.tools - excluded
    rt.toolRegistry.discoverableNames = settings.discoverable - excluded
  catalog["disabled"] = %toSeq(settings.disabled)
  catalog["activeTools"] = %toSeq(rt.toolRegistry.activeNames)
  replyOk(catalog)

proc httpSessionWorker(session: HttpSession) {.thread, gcsafe.} =
  let runtime = session.bundle.rt
  var settings = ResourceSettings(skills:runtime.skills, templates:runtime.promptTemplates,
    tools:runtime.toolRegistry.activeNames, discoverable:runtime.toolRegistry.discoverableNames)
  if not runtime.mcpManager.isNil:
    for name, server in runtime.mcpManager.servers:
      if server.state == mcsConnected: settings.servers.incl(name)
  try:
    while not session.closing.load(moAcquire):
      let req = session.commands.recv()
      if req.op == woClose:
        sendWorkerReply(req, replyOk(%*{"closed": true}, 202))
        break
      if session.closing.load(moAcquire):
        sendWorkerReply(req, replyErr(410, "Session is closing"))
        break
      let payload =
        if req.payload.len > 0:
          try: parseJson(req.payload)
          except CatchableError: newJObject()
        else:
          newJObject()

      case req.op
      of woPrompt:
        session.busy.store(true, moRelease)
        let emit = proc(record: JsonNode) =
          session.publishRecord(record)
        let onEvent = makeJsonEventPrinter(emit)
        var images: seq[ContentBlock] = @[]
        let imageNodes = payload{"images"}
        if not imageNodes.isNil and imageNodes.kind == JArray:
          for item in imageNodes.items:
            let data = item{"data"}.getStr()
            if data.len > 0:
              images.add(imageBlock(data, item{"mimeType"}.getStr("image/png")))
        try:
          {.cast(gcsafe).}:
            discard session.bundle.rt.runPrompt(payload{"text"}.getStr(),
              extraImages = images, onEvent = onEvent,
              abort = session.abort, literalPrompt = true)
            refreshSessionMeta(session)
        except CatchableError as e:
          publish(session, encodeJsonUtf8(%*{"type": "error", "message": e.msg}))
        finally:
          session.streaming.store(false)
          session.compacting.store(false)
          session.busy.store(false, moRelease)

      of woCompact:
        session.abort.aborted = false
        let emit = proc(record: JsonNode) =
          session.publishRecord(record)
        let onEvent = makeJsonEventPrinter(emit)
        try:
          {.cast(gcsafe).}:
            let res = opCompactSession(session.bundle.rt,
              customInstructions = payload{"customInstructions"}.getStr(""),
              onEvent = onEvent, abort = session.abort)
            refreshSessionMeta(session)
            if res.ok:
              sendWorkerReply(req, replyOk(res.value))
            else:
              sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))
        except CatchableError as e:
          publish(session, encodeJsonUtf8(%*{"type": "error", "message": e.msg}))
          sendWorkerReply(req, replyErr(500, e.msg))

      of woRename, woEntries, woExport, woDiff, woResources:
        {.cast(gcsafe).}:
          let rt = session.bundle.rt
          try:
            case req.op
            of woRename:
              let res = opSetSessionName(rt, payload["name"].getStr)
              if res.ok:
                refreshSessionMeta(session)
                sendWorkerReply(req, replyOk(newJObject()))
              else: sendWorkerReply(req, replyErr(500, "Rename failed"))
            of woEntries:
              let since = payload{"sinceEntryId"}.getStr
              let res = opGetEntries(rt, if since.len > 0: some(since) else: none(string))
              sendWorkerReply(req, if res.ok: replyOk(res.value) else: replyErr(404, "Unknown entry"))
            of woExport:
              sendWorkerReply(req, replyOk(%*{"markdown":rt.session.exportSessionMarkdown()}))
            of woDiff:
              let sections = readWorkspaceDiff(session.cwd, rt.security)
              let reply = replyOk(%*{"scope":"workspace","sections":sections,"partial":false})
              withLock session.metaLock: session.workspaceDiff = reply.body
              sendWorkerReply(req, reply)
            else:
              sendWorkerReply(req, resources(rt, settings, payload))
          except CatchableError:
            sendWorkerReply(req, if req.op == woDiff: replyErr(422, "Cannot read Git worktree")
              else: replyErr(500, "Session operation failed"))

      of woMessages:
        {.cast(gcsafe).}:
          let arr = opGetMessages(session.bundle.rt, includeSystem = false)
          sendWorkerReply(req, replyOk(%*{"messages": arr}))

      of woTree:
        sendWorkerReply(req, replyOk(opGetTree(session.bundle.rt)))

      of woStats:
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(opGetSessionStats(session.bundle.rt)))

      of woSetModel:
        {.cast(gcsafe).}:
          let res = opSetModel(session.bundle.rt, payload{"provider"}.getStr(""),
            payload{"modelId"}.getStr(payload{"model"}.getStr("")), allowPatternFallback = true)
          if res.ok:
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{"model": modelToRpcJson(res.value), "thinkingLevel": $session.bundle.rt.thinkingLevel}))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of woSetThinking:
        {.cast(gcsafe).}:
          let res = opSetThinkingLevel(session.bundle.rt, payload{"level"}.getStr(""), strict = true)
          if res.ok:
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{"level": $res.value}))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of woSetMode:
        {.cast(gcsafe).}:
          let res = opSetSecurityMode(session.bundle.rt, payload{"mode"}.getStr(""))
          if res.ok:
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{"mode": $res.value}))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of woPlanGet:
        sendWorkerReply(req, replyOk(%*{"plan": opGetPlan(session.bundle.rt)}))

      of woPlanAction:
        {.cast(gcsafe).}:
          let action = payload{"action"}.getStr("").toLowerAscii()
          case action
          of "enter", "on":
            let res = opSetPlanMode(session.bundle.rt, true)
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{"plan": res.value}))
          of "exit", "off":
            let res = opSetPlanMode(session.bundle.rt, false)
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{"plan": res.value}))
          of "approve":
            let res = opApprovePlan(session.bundle.rt)
            refreshSessionMeta(session)
            if res.ok:
              sendWorkerReply(req, replyOk(%*{"planText": res.value.planText,
                "version": res.value.version, "prompt": res.value.prompt}))
            else:
              sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))
          of "handoff":
            let res = opHandoffPlan(session.bundle.rt, payload{"notes"}.getStr(""))
            refreshSessionMeta(session)
            if res.ok:
              sendWorkerReply(req, replyOk(%*{"sessionId": res.value.sessionId,
                "planText": res.value.planText, "prompt": res.value.handoffPrompt}))
            else:
              sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))
          else:
            sendWorkerReply(req, replyErr(400, "Unknown plan action: " & action))

      of woTasksList:
        sendWorkerReply(req, replyOk(%*{"tasks": opListShellTasks(session.bundle.rt)}))

      of woTasksRun:
        {.cast(gcsafe).}:
          let res = opStartShellTask(session.bundle.rt, payload{"command"}.getStr(""))
          sendWorkerReply(req, if res.ok: replyOk(res.value, status = 201)
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of woTasksLog:
        {.cast(gcsafe).}:
          let res = opReadShellTaskLog(session.bundle.rt, payload{"id"}.getInt(0))
          sendWorkerReply(req, if res.ok: replyOk(res.value)
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of woTasksStop:
        let res = opStopShellTask(session.bundle.rt, payload{"id"}.getInt(0))
        sendWorkerReply(req, if res.ok: replyOk(res.value)
                             else: replyErr(statusForOpError(res.errorKind), res.error))

      of woAgentsWorktree:
        {.cast(gcsafe).}:
          let res = opManageAgentWorktree(session.bundle.rt, payload{"id"}.getStr(""),
            payload{"action"}.getStr(""))
          sendWorkerReply(req, if res.ok: replyOk(res.value)
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of woBtw:
        {.cast(gcsafe).}:
          let res = opSideQuestion(session.bundle.rt,
            payload{"question"}.getStr(payload{"text"}.getStr("")), abort = session.abort)
          sendWorkerReply(req, if res.ok: replyOk(res.value)
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of woGoalGet:
        sendWorkerReply(req, replyOk(%*{"goal": opGetGoal(session.bundle.rt)}))

      of woGoalSet, woGoalAction:
        {.cast(gcsafe).}:
          let res = if req.op == woGoalSet:
            opSetGoalJson(session.bundle.rt, payload)
          else:
            opUpdateGoal(session.bundle.rt, payload{"action"}.getStr(""))
          refreshSessionMeta(session)
          sendWorkerReply(req, if res.ok: replyOk(%*{"goal": res.value})
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of woRewind:
        {.cast(gcsafe).}:
          let res = opRewindSession(session.bundle.rt, payload{"entryId"}.getStr(""),
            moveFiles = payload{"files"}.getBool(true), force = payload{"force"}.getBool(false),
            dryRun = payload{"dryRun"}.getBool(false))
          refreshSessionMeta(session)
          sendWorkerReply(req, if res.ok: replyOk(resultToJson(res.value))
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of woRewindPlan:
        let res = opGetRewindPlan(session.bundle.rt, payload{"entryId"}.getStr(""))
        sendWorkerReply(req, if res.ok: replyOk(planToJson(res.value))
                             else: replyErr(statusForOpError(res.errorKind), res.error))

      of woRewindJournalGet:
        sendWorkerReply(req, replyOk(journalInfoToJson(opGetRewindJournal(session.bundle.rt))))

      of woRewindJournalClear:
        sendWorkerReply(req, replyOk(%*{"cleared": opClearRewindJournal(session.bundle.rt)}))

      of woRewindJournalRecover:
        {.cast(gcsafe).}:
          let rawMode = payload{"mode"}.getStr("resume").toLowerAscii()
          if rawMode notin ["resume", "retry", "rollback", "abort"]:
            sendWorkerReply(req, replyErr(400, "mode must be resume or rollback"))
          else:
            let mode = if rawMode in ["resume", "retry"]: rrmResume else: rrmRollback
            let res = opRecoverRewindJournal(session.bundle.rt, mode, force = payload{"force"}.getBool(false))
            refreshSessionMeta(session)
            sendWorkerReply(req, if res.ok: replyOk(resultToJson(res.value))
                                 else: replyErr(statusForOpError(res.errorKind), res.error))

      of woForkFile:
        let entryId = payload{"entryId"}.getStr("")
        let before = payload{"before"}.getBool(false)
        if entryId.len > 0 and not session.bundle.rt.session.indexById.hasKey(entryId):
          sendWorkerReply(req, replyErr(404, "Unknown session entry: " & entryId))
        else:
          try:
            var forked: SessionManager
            {.cast(gcsafe).}:
              forked = session.bundle.rt.session.forkSessionAtEntry(
                entryId, session.bundle.rt.sessionsRoot, before = before)
            let forkedPath = forked.filePath
            let forkedId = forked.id
            forked.close()
            sendWorkerReply(req, replyOk(%*{"sessionId": forkedId, "sessionPath": forkedPath}))
          except CatchableError as e:
            sendWorkerReply(req, replyErr(500, e.msg))

      else:
        sendWorkerReply(req, replyErr(400, "Unknown worker operation: " & $req.op))
  finally:
    # Drain any queued requests that were still waiting on replies before marking closed.
    while true:
      let (available, pending) = session.commands.tryRecv()
      if not available:
        break
      sendWorkerReply(pending, replyErr(410, "Session is closing"))
    {.cast(gcsafe).}:
      session.bundle.close()
      cleanupThreadAsyncDispatcher()
    session.closed.store(true, moRelease)
    session.workerDone.store(true, moRelease)

proc tryReleaseSessionResources(session: HttpSession) =
  ## Release channel and locks once worker has joined and all SSE/RPC callers have exited.
  if session.isNil:
    return
  if not session.threadJoined.load(moAcquire):
    return
  if session.activeSubscribers.load(moAcquire) > 0 or
      session.activeWorkerCalls.load(moAcquire) > 0:
    return
  if not session.resourcesReleased.exchange(true, moAcquireRelease):
    while true:
      let (ok, _) = session.commands.tryRecv()
      if not ok:
        break
    session.commands.close()
    deinitLock(session.metaLock)
    deinitLock(session.subscribersLock)
    session.bundle = nil

proc callWorker(session: HttpSession, op: WorkerOp, payload: JsonNode = newJObject(),
                requireIdle = false): Future[WorkerReply] {.async.} =
  if session.closing.load(moAcquire) or session.closed.load(moAcquire):
    return replyErr(410, "Session is closed")
  discard session.activeWorkerCalls.fetchAdd(1, moAcquireRelease)
  var acquiredBusy = false
  let replyBox = WorkerReplyBox()
  replyBox.ready.store(false, moRelaxed)
  try:
    if session.closing.load(moAcquire) or session.closed.load(moAcquire):
      return replyErr(410, "Session is closed")
    if requireIdle:
      if session.busy.exchange(true, moAcquireRelease):
        return replyErr(409, "Session is busy")
      acquiredBusy = true
      if op == woCompact: session.compacting.store(true)
    let req = WorkerRequest(op: op, payload: encodeJsonUtf8(payload), replyBox: replyBox)
    if not session.commands.trySend(req):
      return replyErr(503, "Session queue is full")
    while true:
      if replyBox.ready.load(moAcquire):
        return replyBox.reply
      if session.closed.load(moAcquire):
        if replyBox.ready.load(moAcquire):
          return replyBox.reply
        return replyErr(410, "Session is closed")
      await sleepAsync(5)
  finally:
    if acquiredBusy:
      if op == woCompact: session.compacting.store(false)
      session.busy.store(false, moRelease)
    discard session.activeWorkerCalls.fetchSub(1, moRelease)
    tryReleaseSessionResources(session)

proc allowed(opts: ServeOptions, path: string): bool =
  if isPathWithinDir(opts.workspace, path): return true
  for root in opts.roots:
    if isPathWithinDir(root, path): return true

proc buildHttpSession(state: ServeState, cwd: string, existingSessionPath = "", name = ""): HttpSession =
  if not dirExists(cwd):
    raise newException(IOError, "Working directory does not exist: " & cwd)
  if not state.opts.allowed(cwd):
    raise newException(IOError, "cwd is outside the allowed workspace")
  let preCfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = false, loadContext = false)
  let trusted = resolveProjectTrust(cwd, state.opts.agentDir, preCfg.settings.defaultProjectTrust)
  let cfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = trusted, loadContext = true)
  let session =
    if existingSessionPath.len > 0:
      let opened = loadSessionFile(existingSessionPath, persist = true)
      if not pathsEqualPlatform(safeCanonicalPath(opened.cwd), safeCanonicalPath(cwd)):
        opened.close()
        raise newException(IOError, "Session workspace mismatch")
      opened
    else:
      newSessionManager(cwd, resolveSessionsRoot(cfg, ""), persist = true, customSessionId = genSessionUuid(), sessionName = name)
  let httpSession = HttpSession(cwd: cwd, instanceId: genSessionUuid(), timeout: state.opts.timeout, abort: newAbortFlag())
  httpSession.commands.open(32)
  initLock(httpSession.metaLock)
  initLock(httpSession.subscribersLock)
  httpSession.dialogs = initTable[string, DialogInfo]()
  let buildOptions = RuntimeBuildOptions(
    cwd: cwd,
    agentDir: state.opts.agentDir,
    projectTrusted: trusted,
    overrides: RuntimeConfigOverrides(securityMode: state.opts.security),
    additionalDirs: state.opts.roots,
    askQuestion: proc(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
      httpQuestions(httpSession, questions),
    securityPrompt: proc(action: PermissionAction, target, reason: string): PermissionDecision =
      httpPermission(httpSession, action, target, reason),
    sandboxMode: state.opts.sandboxMode,
    modelPattern: state.opts.modelPattern,
    providerOverride: state.opts.providerOverride,
    cliApiKey: state.opts.cliApiKey,
    toolOverrides: @[],
    noMcp: state.opts.noMcp,
    subagentsEnabled: state.opts.subagentsEnabled,
    maxTurns: 0,
    shellTaskStoreDir: shellTaskStoreDir(cfg.agentDir, cwd)
  )
  var bundle: RuntimeBundle = nil
  try:
    bundle = buildRuntimeBundle(buildOptions, session, cfg)
    httpSession.bundle = bundle
    httpSession.id = bundle.rt.session.id
    refreshSessionMeta(httpSession)
    createThread(httpSession.thread, httpSessionWorker, httpSession)
  except CatchableError:
    if not bundle.isNil:
      bundle.close()
    else:
      session.close()
    httpSession.commands.close()
    deinitLock(httpSession.metaLock)
    deinitLock(httpSession.subscribersLock)
    raise
  result = httpSession

proc metadata(session: HttpSession): SessionMetadata =
  withLock session.metaLock: result = session.meta

proc sessionState(session: HttpSession, descriptor = false): JsonNode =
  let m = session.metadata()
  result = parseJson(m.stateJson)
  if descriptor:
    result["model"] = %m.modelId
    result["modelProvider"] = %m.modelProvider
  result["instanceId"] = %session.instanceId
  result["cwd"] = %session.cwd
  result["name"] = %m.name
  result["createdAt"] = %m.created
  result["updatedAt"] = %m.updated
  result["sessionPath"] = %m.sessionPath
  result["messageCount"] = %m.messageCount
  result["busy"] = %session.busy.load()
  result["isStreaming"] = %session.streaming.load()
  result["isCompacting"] = %session.compacting.load()
  let queue = session.bundle.rt.queuedTexts()
  result["pendingMessageCount"] = %(queue.steering.len + queue.followUp.len)
  if not descriptor:
    result["steering"] = %queue.steering
    result["followUp"] = %queue.followUp

proc sessionDescriptor(session: HttpSession): JsonNode = session.sessionState(true)

proc snapshotLocked(session: HttpSession): string =
  let m = session.metadata()
  encodeJsonUtf8(%*{"type":"snapshot","eventId":session.eventSeq,
    "session":session.sessionDescriptor(), "state":session.sessionState(),
    "turnId":session.activeTurnId,
    "lastRun":(if session.lastRun.len > 0: parseJson(session.lastRun) else: newJNull()),
    "messages":parseJson(m.messages), "leafId":m.leaf, "dialogs":session.dialogsLocked(),
    "draft": {"text":session.draft, "thinking":session.thinking}})

proc findSession(state: ServeState, id: string): HttpSession =
  state.sessions.getOrDefault(id)

type
  SessionBuildJob = ref object
    state: ServeState
    cwd: string
    existingSessionPath, name: string
    done: Atomic[bool]
    session: HttpSession
    errorMsg: string

proc buildSessionWorker(job: SessionBuildJob) {.thread, gcsafe.} =
  try:
    {.cast(gcsafe).}:
      job.session = buildHttpSession(job.state, job.cwd, job.existingSessionPath, job.name)
  except CatchableError as e:
    job.errorMsg = e.msg
  finally:
    cleanupThreadAsyncDispatcher()
    job.done.store(true, moRelease)

proc buildHttpSessionAsync(state: ServeState, cwd: string, existingSessionPath = "", name = ""): Future[HttpSession] {.async.} =
  ## Run blocking config/MCP initialization off the async HTTP event loop.
  let job = SessionBuildJob(state: state, cwd: cwd, existingSessionPath: existingSessionPath, name: name)
  job.done.store(false, moRelaxed)
  var thr: Thread[SessionBuildJob]
  createThread(thr, buildSessionWorker, job)
  while not job.done.load(moAcquire):
    await sleepAsync(10)
  joinThread(thr)
  reset(thr)
  if job.errorMsg.len > 0:
    raise newException(IOError, job.errorMsg)
  job.session

proc closeHttpSession(state: ServeState, session: HttpSession) {.async.} =
  if session.isNil:
    return
  if session.closing.exchange(true, moAcquireRelease):
    var waitClosed = 0
    while not session.threadJoined.load(moAcquire) and waitClosed < 500:
      await sleepAsync(10)
      inc waitClosed
    return
  if state.sessions.getOrDefault(session.id) == session:
    state.sessions.del(session.id)
  if not session.workerDone.load(moAcquire):
    session.abort.aborted = true
    while session.activeAgentCalls.load(moAcquire) > 0: await sleepAsync(10)
    var closeSent = session.commands.trySend(WorkerRequest(op: woClose))
    while not session.workerDone.load(moAcquire):
      if not closeSent:
        closeSent = session.commands.trySend(WorkerRequest(op: woClose))
      await sleepAsync(10)
  joinThread(session.thread)
  reset(session.thread)
  session.threadJoined.store(true, moRelease)
  # Wait briefly for active SSE/RPC callers; if any remain slow, the last one to leave releases resources.
  var waitTicks = 0
  while (session.activeSubscribers.load(moAcquire) > 0 or
         session.activeWorkerCalls.load(moAcquire) > 0) and waitTicks < 200:
    await sleepAsync(10)
    inc waitTicks
  tryReleaseSessionResources(session)

proc sendSseChunk(client: AsyncSocket, data: string): Future[bool] {.async.} =
  try:
    let fut = client.send(data)
    let ok = await withTimeout(fut, SseWriteTimeoutMs)
    if not ok:
      try: client.close()
      except CatchableError: discard
      return false
    await fut
    return true
  except CatchableError:
    return false

proc handleEvents(state: ServeState, req: Request, session: HttpSession) {.async.} =
  if session.closing.load(moAcquire) or session.closed.load(moAcquire):
    await respondError(req, Http410, "Session is closed")
    return
  let prevSubs = session.activeSubscribers.fetchAdd(1, moAcquireRelease)
  if prevSubs >= MaxSseSubscribersPerSession:
    discard session.activeSubscribers.fetchSub(1, moRelease)
    tryReleaseSessionResources(session)
    await respondError(req, Http429, "Too many concurrent SSE subscribers for this session")
    return
  if session.closing.load(moAcquire) or session.closed.load(moAcquire):
    discard session.activeSubscribers.fetchSub(1, moRelease)
    tryReleaseSessionResources(session)
    await respondError(req, Http410, "Session is closed")
    return
  var lastEventId = none(int)
  let rawLast = header(req, "last-event-id").strip()
  if rawLast.len > 0:
    let parsed = try: parseInt(rawLast) except ValueError: -1
    if parsed >= 0:
      lastEventId = some(parsed)
  let subscription = subscribe(session, lastEventId)
  try:
    if not await sendSseChunk(req.client, "HTTP/1.1 200 OK\r\n" &
        "Content-Type: text/event-stream\r\n" &
        "Cache-Control: no-cache\r\n" &
        "Connection: keep-alive\r\n" &
        "X-Accel-Buffering: no\r\n\r\n"):
      return
    var lastPing = epochTime()
    if subscription.historyGap:
      let resync = encodeJsonUtf8(%*{
        "type": "resync_required",
        "reason": "history_truncated",
        "requestedLastEventId": lastEventId.get,
        "oldestAvailableId": subscription.oldestAvailableId,
        "latestEventId": subscription.latestEventId
      })
      if not await sendSseChunk(req.client, "data: " & resync & "\n\n"):
        return
    for framed in subscription.replay:
      let tab = framed.find('\t')
      if tab < 0:
        continue
      if not await sendSseChunk(req.client, "id: " & framed[0 ..< tab] & "\ndata: " &
          framed[tab + 1 .. ^1] & "\n\n"):
        return
    while not state.stop.load(moAcquire) and not session.closed.load(moAcquire):
      if subscription.subscriber.overflowed.exchange(false, moAcquireRelease):
        let dropped = subscription.subscriber.droppedCount.exchange(0, moRelaxed)
        let latest = subscription.subscriber.lastDroppedId.load(moAcquire)
        let resync = encodeJsonUtf8(%*{
          "type": "resync_required",
          "reason": "queue_overflow",
          "droppedCount": dropped,
          "latestEventId": latest
        })
        var replacement: string
        withLock session.subscribersLock:
          while subscription.subscriber.channel.tryRecv().dataAvailable: discard
          subscription.subscriber.overflowed.store(false)
          replacement = "id: " & $session.eventSeq & "\ndata: " & session.snapshotLocked()
        if not await sendSseChunk(req.client, "data: " & resync & "\n\n" & replacement & "\n\n"):
          break
      let (available, framed) = subscription.subscriber.channel.tryRecv()
      if available:
        let tab = framed.find('\t')
        if tab >= 0:
          if not await sendSseChunk(req.client, "id: " & framed[0 ..< tab] & "\ndata: " &
              framed[tab + 1 .. ^1] & "\n\n"):
            break
      else:
        await sleepAsync(30)
      if epochTime() - lastPing > 15:
        if not await sendSseChunk(req.client, ": ping\n\n"):
          break
        lastPing = epochTime()
  finally:
    unsubscribe(session, subscription.subscriber)
    discard session.activeSubscribers.fetchSub(1, moRelease)
    tryReleaseSessionResources(session)

proc capabilities(opts: ServeOptions): JsonNode =
  %*{"protocolVersion":1,"niyaVersion":NiyaVersion,"workspace":opts.workspace,
    "additionalDirs":opts.roots,"subagentsEnabled":opts.subagentsEnabled,
    "features":["sessions.resume","sessions.rename","sessions.search","sessions.history",
      "sessions.delete","sessions.export","entries","state","snapshot","steer","followup","queue",
      "dialogs.permissions","dialogs.questions","updates","changes.workspace","changes.session",
      "rewind","usage","images","plan","tasks","subagents.partial","providers","resources","resources.toggle","events","browser"],
    "limits":{"maxSessions":opts.maxSessions,"sseHistory":SseHistoryLimit,
      "sseQueue":SseSubscriberQueueSize,"maxSubscribers":MaxSseSubscribersPerSession,
      "maxConnections":MaxHttpConnections,"readTimeoutMs":HttpReadTimeoutMs,
      "maxBodyBytes":8388608,"permissionTimeoutMs":opts.timeout * 1000}}

proc globalEvents(state: ServeState, req: Request) {.async.} =
  if state.globalSubscribers >= MaxSseSubscribersPerSession:
    await respondError(req, Http429, "Too many global subscribers")
    return
  inc state.globalSubscribers
  defer:
    dec state.globalSubscribers
    req.client.close()
  if not await sendSseChunk(req.client, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\r\n"): return
  var previous = ""
  var ping = epochTime()
  while not state.stop.load():
    let items = newJArray()
    for sess in state.sessions.values:
      items.add(sess.sessionDescriptor())
    let data = encodeJsonUtf8(%*{"type":"sessions","sessions":items})
    if data != previous or epochTime() - ping > 15:
      if not await sendSseChunk(req.client, "data: " & data & "\n\n"): break
      previous = data
      ping = epochTime()
    await sleepAsync(250)

type AgentHttpJob = ref object
  manager: SubagentManager
  op, id, task: string
  done: Atomic[bool]
  failed: bool
  body: string

proc manageAgent(job: AgentHttpJob) {.thread.} =
  try:
    {.cast(gcsafe).}:
      let output = job.manager.manage(job.op, %*{"id": job.id, "to": job.id,
        "mode": "steer", "task": job.task}, newAbortFlag())
      job.failed = output.isError
      job.body = collectText(output.content)
  except CatchableError:
    job.failed = true
  finally:
    job.done.store(true, moRelease)

proc runAgentJob(session: HttpSession, job: AgentHttpJob) {.async.} =
  if session.closing.load() or session.activeAgentCalls.load() >= 8:
    job.failed = true
    return
  discard session.activeAgentCalls.fetchAdd(1)
  defer: discard session.activeAgentCalls.fetchSub(1)
  var worker: Thread[AgentHttpJob]
  createThread(worker, manageAgent, job)
  while not job.done.load(moAcquire): await sleepAsync(10)
  joinThread(worker)

type
  BrowserHttpJob = ref object
    agentDir, workspace: string
    action: BrowserAction
    payload: JsonNode
    done: Atomic[bool]
    status: int
    body: string
    errorMsg: string

proc runBrowserHttpAction(agentDir, workspace: string, action: BrowserAction, payload: JsonNode):
    tuple[status: int, body: string] =
  let cfg = loadConfigBundle(workspace, agentDir, projectTrusted = false, loadContext = false)
  let reply = opBrowser(cfg, action, payload)
  if reply.ok: return (200, encodeJsonUtf8(reply.value))
  let code = case reply.errorKind
    of soekInvalidArgs: "invalid_request"
    of soekConflict: "conflict"
    else: "internal"
  (statusForOpError(reply.errorKind), encodeJsonUtf8(%*{"error": reply.error, "code": code}))

proc browserHttpWorker(job: BrowserHttpJob) {.thread, gcsafe.} =
  try:
    {.cast(gcsafe).}:
      let res = runBrowserHttpAction(job.agentDir, job.workspace, job.action, job.payload)
      job.status = res.status
      job.body = res.body
  except CatchableError as e:
    job.errorMsg = e.msg
  finally:
    job.done.store(true, moRelease)

proc runBrowserJob(state: ServeState, action: BrowserAction, payload: JsonNode):
    Future[tuple[status: int, body: string]] {.async.} =
  ## Run potentially blocking browser discovery/launch work off the HTTP event loop.
  let job = BrowserHttpJob(agentDir: state.opts.agentDir, workspace: state.opts.workspace,
    action: action, payload: payload)
  job.done.store(false, moRelaxed)
  var thr: Thread[BrowserHttpJob]
  createThread(thr, browserHttpWorker, job)
  while not job.done.load(moAcquire):
    await sleepAsync(10)
  joinThread(thr)
  reset(thr)
  if job.errorMsg.len > 0:
    return (500, encodeJsonUtf8(%*{"error": job.errorMsg, "code": "internal"}))
  (job.status, job.body)

proc handleBrowserRequest(state: ServeState, req: Request, path: string) {.async.} =
  const prefix = "/v1/browser/"
  let action = if path.startsWith(prefix): path[prefix.len .. ^1] else: ""
  if action.len == 0:
    if req.reqMethod != HttpGet:
      await respondError(req, Http405, "Method not allowed")
      return
    let res = await runBrowserJob(state, baStatus, newJObject())
    await respondRawJson(req, HttpCode(res.status), res.body)
    return
  if action notin ["config", "connect", "open-login", "reset", "debug"]:
    await respondError(req, Http404, "Not found")
    return
  if req.reqMethod != HttpPost:
    await respondError(req, Http405, "Method not allowed")
    return
  var payload = newJObject()
  if req.body.strip().len > 0:
    try:
      payload = parseJson(req.body)
    except CatchableError:
      await respondError(req, Http400, "Invalid JSON body")
      return
    if payload.kind != JObject:
      await respondError(req, Http400, "Expected an object")
      return
  let res = await runBrowserJob(state, parseEnum[BrowserAction](action), payload)
  await respondRawJson(req, HttpCode(res.status), res.body)

type CatalogJob = ref object
  workspace, agentDir, cliApiKey: string
  providersOnly: bool
  done: Atomic[bool]
  body: string

proc loadCatalog(job: CatalogJob): string =
  var models = newJArray()
  let preCfg = loadConfigBundle(job.workspace, job.agentDir,
    projectTrusted = false, loadContext = false)
  let trusted = resolveProjectTrust(job.workspace, job.agentDir,
    preCfg.settings.defaultProjectTrust)
  let cfg = loadConfigBundle(job.workspace, job.agentDir,
    projectTrusted = trusted, loadContext = false)
  let registry = newProviderRegistry(cfg)
  let providers = newJObject()
  for item in registry.listSelectableModels(cfg, job.cliApiKey):
    let id = item.model.provider
    let origin = providerOrigin(item.model.baseUrl)
    if not providers.hasKey(id) or item.configured:
      providers[id] = %*{"id":id,"name":id,"baseUrl":origin,"configured":item.configured}
    if item.configured:
      models.add(modelToRpcJson(item.model))
  if job.providersOnly:
    let arr = newJArray()
    for _, provider in providers: arr.add(provider)
    return encodeJsonUtf8(%*{"providers":arr})
  encodeJsonUtf8(%*{"models":models})

proc catalogWorker(job: CatalogJob) {.thread, gcsafe.} =
  try:
    {.cast(gcsafe).}:
      job.body = loadCatalog(job)
  except CatchableError:
    discard # Report a generic error without exposing config or credential details.
  finally:
    cleanupThreadAsyncDispatcher()
    job.done.store(true, moRelease)

proc catalogResponse(state: ServeState, providersOnly: bool): Future[string] {.async.} =
  # Config resolution can run user-defined credential commands.
  inc state.catalogJobs
  defer: dec state.catalogJobs
  let job = CatalogJob(workspace: state.opts.workspace, agentDir: state.opts.agentDir,
    cliApiKey: state.opts.cliApiKey, providersOnly: providersOnly)
  var worker: Thread[CatalogJob]
  createThread(worker, catalogWorker, job)
  try:
    while not job.done.load(moAcquire): await sleepAsync(10)
  finally:
    joinThread(worker)
    reset(worker)
  if job.body.len == 0: raise newException(IOError, "Model discovery failed")
  return job.body

proc handleRequest(state: ServeState, req: Request) {.async.} =
  try:
    if not hostAllowed(state, header(req, "host")):
      await respondError(req, Http403, "Host is not allowed")
      return
    if not originAllowed(req):
      await respondError(req, Http403, "Origin is not allowed")
      return
    if not authorized(state, req):
      await respondError(req, Http401, "Unauthorized")
      return

    let path = req.url.path
    if path == "/v1/health":
      await respondJson(req, Http200, %*{"status": "ok", "version": NiyaVersion, "protocolVersion":1, "capabilities":"/v1/capabilities"})
      return
    if not path.startsWith("/v1/"):
      await respondError(req, Http404, "Not found")
      return

    if path == "/v1/capabilities" and req.reqMethod == HttpGet:
      await respondJson(req, Http200, capabilities(state.opts))
      return
    if path == "/v1/browser" or path.startsWith("/v1/browser/"):
      await handleBrowserRequest(state, req, path)
      return
    if path == "/v1/events" and req.reqMethod == HttpGet:
      await globalEvents(state, req)
      return
    if path in ["/v1/models", "/v1/providers"] and req.reqMethod == HttpGet:
      if state.catalogJobs >= MaxCatalogJobs:
        await respondError(req, Http503, "Model discovery busy")
        return
      let body = await catalogResponse(state, path == "/v1/providers")
      await respondRawJson(req, Http200, body)
      return

    if path in ["/v1/sessions/search","/v1/sessions/history"] and req.reqMethod == HttpGet:
      var q = ""
      var allWs = path.endsWith("/search")
      var workspace = safeCanonicalPath(state.opts.workspace)
      var limit = 50
      for key, val in decodeQuery(req.url.query):
        case key
        of "cwd": workspace = safeCanonicalPath(val)
        of "q", "query": q = val
        of "all", "allWorkspaces": allWs = val.toLowerAscii() notin ["0", "false", "no"]
        of "limit":
          try: limit = max(1, min(200, parseInt(val)))
          except ValueError: discard
        else: discard
      if not state.opts.allowed(workspace):
        await respondError(req, Http403, "Outside workspace", "outside_workspace")
        return
      let sessionsRoot = resolveSessionsRoot(sessionLookupConfig(workspace, state.opts.agentDir), "")
      let acrossRoots = allWs and path.endsWith("/search")
      let hits = searchSessions(sessionsRoot, q,
        cwdFilter = (if acrossRoots: "" else: workspace), limit = limit,
        includeSession = proc(info: SessionSummaryInfo): bool =
          info.cwd.isAbsolute and state.opts.allowed(info.cwd) and
            (acrossRoots or pathsEqualPlatform(workspace, safeCanonicalPath(info.cwd))) and
            isPathWithinDir(sessionsRoot, info.filePath) and
            isPathWithinDir(sessionsRoot / sanitizeCwdBucket(info.cwd), info.filePath))
      var arr = newJArray()
      for hit in hits:
        arr.add(searchHitToJson(hit))
      await respondJson(req, Http200, %*{"sessions": arr})
      return

    if path == "/v1/sessions" and req.reqMethod == HttpGet:
      var sessions = newJArray()
      for session in state.sessions.values:
        sessions.add(sessionDescriptor(session))
      await respondJson(req, Http200, %*{"sessions": sessions})
      return

    if path == "/v1/sessions" and req.reqMethod == HttpPost:
      if state.stop.load(moAcquire):
        await respondError(req, Http503, "Server is shutting down")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      if body.kind != JObject or (body.hasKey("sessionPath") and body.hasKey("sessionId")):
        await respondError(req, Http400, "Invalid session parameters")
        return
      for key in ["cwd","sessionId","sessionPath","name"]:
        if body.hasKey(key) and (body[key].kind != JString or '\0' in body[key].getStr):
          await respondError(req, Http400, "Invalid session parameter")
          return
      var cwd = safeCanonicalPath(body{"cwd"}.getStr(state.opts.workspace))
      if not state.opts.allowed(cwd):
        await respondError(req, Http403, "Outside workspace", "outside_workspace")
        return
      let root = resolveSessionsRoot(sessionLookupConfig(cwd, state.opts.agentDir), "")
      var existing = body{"sessionPath"}.getStr
      if body.hasKey("sessionId"):
        existing = findSessionByExactId(root, cwd, body{"sessionId"}.getStr).get("")
      if body.hasKey("sessionId") or body.hasKey("sessionPath"):
        if existing.len == 0:
          await respondError(req, Http404, "Session not found")
          return
        existing = safeCanonicalPath(existing)
        if not existing.endsWith(".jsonl") or not isPathWithinDir(root, existing):
          await respondError(req, Http403, "Outside session storage", "outside_workspace")
          return
        let info = summarizeSessionFile(existing)
        if info.isNone:
          await respondError(req, Http404, "Session not found")
          return
        if not body.hasKey("cwd"): cwd = safeCanonicalPath(info.get.cwd)
        if not state.opts.allowed(cwd) or not pathsEqualPlatform(cwd, safeCanonicalPath(info.get.cwd)) or
            not isPathWithinDir(root / sanitizeCwdBucket(info.get.cwd), existing):
          await respondError(req, Http403, "Session workspace mismatch", "outside_workspace")
          return
        if state.sessions.hasKey(info.get.id):
          await respondError(req, Http409, "Session already open", "session_locked")
          return
      if state.sessions.len >= state.opts.maxSessions:
        await respondError(req, Http429, "Too many sessions")
        return
      try:
        let session = await buildHttpSessionAsync(state, cwd, existing, body{"name"}.getStr.strip)
        if state.stop.load(moAcquire):
          await closeHttpSession(state, session)
          await respondError(req, Http503, "Server is shutting down")
          return
        if state.sessions.len >= state.opts.maxSessions:
          await closeHttpSession(state, session)
          await respondError(req, Http429, "Too many sessions")
          return
        if state.sessions.hasKey(session.id):
          await closeHttpSession(state, session)
          await respondError(req, Http409, "Session already open", "session_locked")
          return
        state.sessions[session.id] = session
        await respondJson(req, Http201, sessionDescriptor(session))
      except CatchableError as e:
        if "already open for writing" in e.msg:
          await respondError(req, Http409, "Session already open", "session_locked")
        else: await respondError(req, Http400, "Cannot open session")
      return

    if path == "/v1/admin/shutdown" and req.reqMethod == HttpPost:
      state.stop.store(true, moRelease)
      await req.respond(Http202, encodeJsonUtf8(%*{"stopping": true}),
        newHttpHeaders({"Content-Type": "application/json"}))
      try:
        state.server.close()
      except CatchableError:
        discard
      return

    let parts = path.split('/')
    # /v1/sessions/{id}[/action[/sub]]
    if parts.len < 4 or parts[1] != "v1" or parts[2] != "sessions":
      await respondError(req, Http404, "Not found")
      return
    let id = parts[3]
    let session = findSession(state, id)
    if session.isNil:
      await respondError(req, Http404, "Unknown session")
      return
    let expectedInstance = header(req, "x-niya-instance")
    if expectedInstance.len > 0 and expectedInstance != session.instanceId:
      await respondError(req, Http412, "Session has been reopened", "stale_session")
      return
    let action = if parts.len >= 5: parts[4] else: ""

    case action
    of "":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
      else:
        await respondJson(req, Http200, sessionDescriptor(session))
    of "state", "snapshot":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
      elif action == "state": await respondJson(req, Http200, session.sessionState())
      else:
        for key, value in decodeQuery(req.url.query):
          if key == "cwd" and not pathsEqualPlatform(safeCanonicalPath(value), session.cwd):
            await respondError(req, Http403, "Session workspace mismatch", "outside_workspace")
            return
        var data: string
        withLock session.subscribersLock: data = session.snapshotLocked()
        await respondRawJson(req, Http200, data)
    of "entries", "export", "diff", "resources", "rename":
      let writing = action == "rename" or (action == "resources" and req.reqMethod == HttpPost)
      if req.reqMethod != (if writing: HttpPost else: HttpGet):
        await respondError(req, Http405, "Method not allowed")
        return
      let args = if writing: parseJson(req.body) else: newJObject()
      if args.kind != JObject:
        await respondError(req, Http400, "Expected an object")
        return
      if action == "rename" and args{"name"}.getStr.strip.len == 0:
        await respondError(req, Http400, "Name required")
        return
      if action in ["entries","diff"]:
        for key, val in decodeQuery(req.url.query): args[key] = %val
      if action == "diff":
        case args{"scope"}.getStr("workspace")
        of "session":
          await respondJson(req, Http200, %*{"scope":"session","partial":session.busy.load(),
            "changes":parseJson(session.metadata().changes)})
          return
        of "workspace":
          if session.busy.load():
            var cached: string
            withLock session.metaLock: cached = session.workspaceDiff
            let data = if cached.len > 0: parseJson(cached) else: %*{"scope":"workspace","sections":[]}
            data["partial"] = %true
            data["cached"] = %(cached.len > 0)
            await respondJson(req, Http200, data)
            return
        else:
          await respondError(req, Http400, "Invalid scope")
          return
      let reply = await callWorker(session, parseEnum[WorkerOp](action), args, requireIdle = true)
      if action == "rename" and reply.status == 200:
        # The worker can have exited while this coroutine awaited its reply.
        if session.closing.load(moAcquire) or session.closed.load(moAcquire):
          await respondError(req, Http410, "Session is closing")
          return
        await respondJson(req, Http200, session.sessionDescriptor())
      else: await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "steer", "followup", "queue":
      if req.reqMethod != HttpPost or (action == "queue" and (parts.len != 6 or parts[5] != "clear")):
        await respondError(req, Http405, "Method not allowed")
        return
      if not session.streaming.load():
        await respondError(req, Http409, "No running prompt", "not_running")
        return
      let rt = session.bundle.rt
      if action == "queue":
        discard rt.clearQueuedPrompts()
      else:
        let body = parseJson(req.body)
        var prompt = readPrompt(body)
        prompt.text = body{"text"}.getStr
        prompt.literal = true
        if prompt.text.strip.len == 0 and prompt.images.len == 0:
          await respondError(req, Http400, "Text or images required")
          return
        if action == "steer": rt.enqueueSteering(prompt)
        else: rt.enqueueFollowUp(prompt)
      rt.emitQueueUpdate(makeJsonEventPrinter(proc(record: JsonNode) =
        session.publish(encodeJsonUtf8(record))))
      await respondJson(req, Http202, %*{"disposition":(if action == "queue": "cleared" else: "queued")})
    of "prompt":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      if session.busy.load(moAcquire):
        await respondError(req, Http409, "Session is busy")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      var text = body{"text"}.getStr()
      var images = newJArray()
      let imageNodes = body{"images"}
      if not imageNodes.isNil and imageNodes.kind == JArray:
        for item in imageNodes.items:
          if item{"data"}.getStr().len > 0:
            images.add(%*{"data": item{"data"}.getStr(),
              "mimeType": item{"mimeType"}.getStr("image/png")})
      if text.strip().len == 0 and images.len == 0:
        await respondError(req, Http400, "text or images is required")
        return
      let turnId = genSessionUuid()
      if session.busy.exchange(true, moAcquireRelease):
        await respondError(req, Http409, "Session is busy")
        return
      session.abort.aborted = false
      session.streaming.store(true)
      var beforePrompt: int
      withLock session.subscribersLock:
        beforePrompt = session.eventSeq
        session.activeTurnId = turnId
        session.lastRun = ""
      let command = %*{"text": text, "images": images}
      if not session.commands.trySend(WorkerRequest(op: woPrompt, payload: encodeJsonUtf8(command))):
        session.streaming.store(false)
        session.busy.store(false, moRelease)
        await respondError(req, Http503, "Session queue is full")
        return
      await respondJson(req, Http202, %*{"turnId": turnId, "eventId": beforePrompt})
    of "cancel":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      session.abort.aborted = true
      await respondJson(req, Http202, %*{"cancelled": true})
    of "updates":
      # Bounded cursor reads share the SSE history. Never hold a lock across await.
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
        return
      var after = -1
      for key, value in decodeQuery(req.url.query):
        if key == "after":
          after = try: parseInt(value) except ValueError: -1
      if after < 0:
        await respondError(req, Http400, "Expected nonnegative after cursor")
        return
      var cursor = after
      var records: seq[string]
      var latest, size = 0
      var gap, busy: bool
      withLock session.subscribersLock:
        latest = session.eventSeq
        busy = session.busy.load(moAcquire)
        gap = after > latest or (after < latest and (session.eventHistory.len == 0 or
          after < session.eventHistory[0].id - 1))
        if not gap:
          for item in session.eventHistory:
            if item.id <= after: continue
            if records.len >= 128 or (size > 0 and size + item.payload.len > 1024 * 1024): break
            records.add(item.payload)
            size += item.payload.len
            cursor = item.id
      var page = %*{"cursor":cursor, "latest":latest, "busy":busy, "resync":gap}
      page["events"] = newJArray()
      for record in records: page["events"].add(parseJson(record))
      await respondJson(req, Http200, page)
    of "events":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
        return
      await handleEvents(state, req, session)
    of "dialogs":
      if req.reqMethod == HttpPost and req.hostname notin ["127.0.0.1","::1","::ffff:127.0.0.1"]:
        await respondError(req, Http403, "Local dialog responses only")
        return
      if parts.len == 5:
        if req.reqMethod != HttpGet:
          await respondError(req, Http405, "Method not allowed")
          return
        await respondJson(req, Http200, %*{"dialogs": listDialogs(session)})
      elif parts.len == 6:
        if req.reqMethod != HttpPost:
          await respondError(req, Http405, "Method not allowed")
          return
        let body = try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
        var decision = body{"decision"}.getStr("").toLowerAscii()
        if decision.len == 0:
          decision = body{"optionId"}.getStr("").toLowerAscii()
        if body.kind != JObject:
          await respondError(req, Http400, "Expected an object")
          return
        if body.hasKey("answers"): decision = "answer"
        if decision notin ["allow", "allow_session", "deny", "answer"]:
          await respondError(req, Http400, "decision must be allow, allow_session, or deny")
          return
        let resolved = try: resolveDialog(session, parts[5], decision, body{"answers"})
          except ValueError as e:
            await respondError(req, Http400, e.msg)
            return
        if resolved:
          await respondJson(req, Http202, %*{"resolved": true})
        else:
          await respondError(req, Http404, "Unknown dialog")
      else:
        await respondError(req, Http404, "Not found")
    of "goal":
      if parts.len == 5:
        if req.reqMethod == HttpGet:
          if session.busy.load(moAcquire):
            acquire(session.metaLock)
            let goalBody = session.meta.goalJson
            release(session.metaLock)
            await respondRawJson(req, Http200, goalBody)
          else:
            let reply = await callWorker(session, woGoalGet)
            await respondRawJson(req, HttpCode(reply.status), reply.body)
        elif req.reqMethod == HttpPost:
          let body = try: parseJson(req.body)
            except CatchableError:
              await respondError(req, Http400, "Invalid JSON body")
              return
          let reply = await callWorker(session, woGoalSet, body, requireIdle = true)
          await respondRawJson(req, HttpCode(reply.status), reply.body)
        else:
          await respondError(req, Http405, "Method not allowed")
      elif parts.len == 6 and req.reqMethod == HttpPost:
        let reply = await callWorker(session, woGoalAction, %*{"action": parts[5]}, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      else:
        await respondError(req, (if parts.len == 6: Http405 else: Http404), "Not found")
    of "messages":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
        return
      if session.busy.load():
        await respondJson(req, Http200, %*{"messages":parseJson(session.metadata().messages),"partial":true})
        return
      let reply = await callWorker(session, woMessages, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "tree":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
        return
      if session.busy.load():
        await respondRawJson(req, Http200, session.metadata().tree)
        return
      let reply = await callWorker(session, woTree, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "stats":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
        return
      if session.busy.load():
        await respondRawJson(req, Http200, session.metadata().stats)
        return
      let reply = await callWorker(session, woStats, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "model":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      let reply = await callWorker(session, woSetModel, body, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "thinking":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      let reply = await callWorker(session, woSetThinking, body, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "mode":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      let reply = await callWorker(session, woSetMode, body, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "plan":
      if parts.len == 5 and req.reqMethod == HttpGet:
        let reply = await callWorker(session, woPlanGet, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 5 and req.reqMethod == HttpPost:
        let body = try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
        let reply = await callWorker(session, woPlanAction, body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and req.reqMethod == HttpPost:
        var body = if req.body.strip().len == 0: newJObject()
          else:
            try: parseJson(req.body)
            except CatchableError:
              await respondError(req, Http400, "Invalid JSON body")
              return
        body["action"] = %parts[5]
        let reply = await callWorker(session, woPlanAction, body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      else:
        await respondError(req, Http405, "Method not allowed")
    of "tasks":
      if parts.len == 5 and req.reqMethod == HttpGet:
        let reply = await callWorker(session, woTasksList)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 5 and req.reqMethod == HttpPost:
        let body = try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
        let reply = await callWorker(session, woTasksRun, body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and req.reqMethod == HttpGet:
        let taskId = try: parseInt(parts[5]) except ValueError: 0
        let reply = await callWorker(session, woTasksLog, %*{"id": taskId})
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 7 and parts[6] == "stop" and req.reqMethod == HttpPost:
        let taskId = try: parseInt(parts[5]) except ValueError: 0
        let reply = await callWorker(session, woTasksStop, %*{"id": taskId})
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      else:
        await respondError(req, Http404, "Not found")
    of "agents":
      if (parts.len == 5 and req.reqMethod == HttpGet) or
          (parts.len == 7 and parts[6] in ["steer","cancel"] and req.reqMethod == HttpPost):
        let payload = try: (if req.body.strip.len > 0: parseJson(req.body) else: newJObject())
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
        if payload.kind != JObject:
          await respondError(req, Http400, "Expected a JSON object")
          return
        let mgr = session.bundle.rt.getSubagentManager()
        if mgr.isNil:
          if parts.len == 5: await respondJson(req, Http200, %*{"agents":[]})
          else: await respondError(req, Http404, "Unknown agent")
          return
        let op = if parts.len == 5: "list_agents" elif parts[6] == "cancel": "cancel_agent" else: "send_agent"
        let id = if parts.len == 5: "" else: parts[5]
        let job = AgentHttpJob(manager: mgr, op: op, id: id, task: payload{"text"}.getStr)
        await runAgentJob(session, job)
        if job.failed: await respondError(req, Http400, "Agent operation failed")
        else: await respondRawJson(req, Http200, job.body)
      elif parts.len == 7 and parts[6] in ["merge", "discard"] and req.reqMethod == HttpPost:
        let reply = await callWorker(session, woAgentsWorktree,
          %*{"id": parts[5], "action": parts[6]}, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      else:
        await respondError(req, Http404, "Not found")
    of "btw":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      let reply = await callWorker(session, woBtw, body, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "compact":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      let body = if req.body.strip().len == 0: newJObject()
        else:
          try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
      let reply = await callWorker(session, woCompact, body, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "fork":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      if state.stop.load(moAcquire):
        await respondError(req, Http503, "Server is shutting down")
        return
      if state.sessions.len >= state.opts.maxSessions:
        await respondError(req, Http429, "Too many sessions")
        return
      let body = if req.body.strip().len == 0: newJObject()
        else:
          try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
      let reply = await callWorker(session, woForkFile, body, requireIdle = true)
      if reply.status != 200:
        await respondRawJson(req, HttpCode(reply.status), reply.body)
        return
      if state.stop.load(moAcquire):
        await respondError(req, Http503, "Server is shutting down")
        return
      if state.sessions.len >= state.opts.maxSessions:
        await respondError(req, Http429, "Too many sessions")
        return
      let info = parseJson(reply.body)
      let forkedPath = info{"sessionPath"}.getStr("")
      try:
        let forkedSession = await buildHttpSessionAsync(state, session.cwd, existingSessionPath = forkedPath)
        if state.stop.load(moAcquire):
          await closeHttpSession(state, forkedSession)
          await respondError(req, Http503, "Server is shutting down")
          return
        if state.sessions.len >= state.opts.maxSessions:
          await closeHttpSession(state, forkedSession)
          await respondError(req, Http429, "Too many sessions")
          return
        state.sessions[forkedSession.id] = forkedSession
        await respondJson(req, Http201, sessionDescriptor(forkedSession))
      except CatchableError as e:
        await respondError(req, Http500, e.msg)
    of "close", "delete":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      if parts.len != 5:
        await respondError(req, Http404, "Unknown operation")
        return
      if action == "close" and header(req, "x-niya-idle-only") == "1" and session.busy.load():
        await respondError(req, Http409, "Session is busy")
        return
      var deleteFile = false
      if action == "delete" and req.body.strip.len > 0:
        try:
          let body = parseJson(req.body)
          if body.kind != JObject or (body.hasKey("deleteFile") and body["deleteFile"].kind != JBool):
            await respondError(req, Http400, "Invalid delete request")
            return
          deleteFile = body{"deleteFile"}.getBool
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      if deleteFile and session.busy.load():
        await respondError(req, Http409, "Session is busy")
        return
      let path = session.metadata().sessionPath
      await closeHttpSession(state, session)
      if deleteFile and path.len > 0 and session.threadJoined.load():
        deleteClosedSession(path)
      await respondJson(req, Http202, %*{"closed": true})
    of "rewind":
      if parts.len == 5:
        if req.reqMethod != HttpPost:
          await respondError(req, Http405, "Method not allowed")
          return
        let body = try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
        let reply = await callWorker(session, woRewind, body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and parts[5] == "plan":
        if req.reqMethod != HttpPost:
          await respondError(req, Http405, "Method not allowed")
          return
        let body = try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
        let reply = await callWorker(session, woRewindPlan, body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and parts[5] == "journal":
        if req.reqMethod == HttpGet:
          let reply = await callWorker(session, woRewindJournalGet, requireIdle = true)
          await respondRawJson(req, HttpCode(reply.status), reply.body)
        elif req.reqMethod == HttpPost:
          let body = if req.body.strip().len == 0: newJObject()
            else:
              try: parseJson(req.body)
              except CatchableError:
                await respondError(req, Http400, "Invalid JSON body")
                return
          let reply = await callWorker(session, woRewindJournalRecover, body, requireIdle = true)
          await respondRawJson(req, HttpCode(reply.status), reply.body)
        elif req.reqMethod == HttpDelete:
          let reply = await callWorker(session, woRewindJournalClear, requireIdle = true)
          await respondRawJson(req, HttpCode(reply.status), reply.body)
        else:
          await respondError(req, Http405, "Method not allowed")
      else:
        await respondError(req, Http404, "Not found")
    else:
      await respondError(req, Http404, "Not found")
  except ValueError, JsonParsingError:
    await respondError(req, Http400, "Invalid request")
  except CatchableError:
    try:
      await respondError(req, Http500, "Internal server error")
    except CatchableError:
      discard

proc parseServeOptions(args: seq[string], ok: var bool): ServeOptions =
  ok = true
  result.host = "127.0.0.1"
  result.port = 4096
  result.workspace = getCurrentDir()
  result.agentDir = getAgentDir("")
  result.maxSessions = 8
  result.timeout = 600
  result.token = getEnv("NIYA_HTTP_TOKEN")
  var remoteOptIn = false
  var i = 0
  while i < args.len:
    case args[i]
    of "--allow-remote": remoteOptIn = true
    of "--host":
      result.host = optionValue(args, i)
      result.allowRemote = result.host.toLowerAscii().strip(chars = {'[', ']'}) notin ["127.0.0.1", "localhost", "::1"]
    of "--port":
      result.port = integerOption(optionValue(args, i), "--port", 0, 65535)
    of "--token":
      result.token = optionValue(args, i)
    of "--token-file":
      result.token = readFile(optionValue(args, i)).strip()
      if result.token.len == 0:
        raise newException(CliArgumentError, "--token-file must contain a token")
    of "--print-ready": result.printReady = true
    of "--permission-timeout": result.timeout = integerOption(optionValue(args, i), "--permission-timeout", 0, high(int) div 1000)
    of "--parent-pid": result.parentPid = integerOption(optionValue(args, i), "--parent-pid", 1, high(int32))
    of "--exit-on-stdin-close": result.stdinClose = true
    of "--add-dir":
      let root = resolvePathFrom(optionValue(args, i), getCurrentDir())
      if not dirExists(root): raise newException(CliArgumentError, "Invalid --add-dir")
      result.roots.add(root)
    of "--workspace":
      result.workspace = resolvePathFrom(optionValue(args, i), getCurrentDir())
    of "--agent-dir":
      result.agentDir = optionValue(args, i)
    of "--model": result.modelPattern = optionValue(args, i)
    of "--provider": result.providerOverride = optionValue(args, i)
    of "--api-key": result.cliApiKey = optionValue(args, i)
    of "--security":
      result.security = some(securityOption(optionValue(args, i)))
    of "--yolo":
      result.security = some(smYolo)
    of "--sandbox":
      result.sandboxMode = sandboxOption(optionValue(args, i))
    of "--no-mcp": result.noMcp = true
    of "--subagents": result.subagentsEnabled = true
    of "--max-sessions":
      result.maxSessions = integerOption(optionValue(args, i), "--max-sessions", 1, high(int))
    of "-h", "--help":
      stdout.writeLine("""Usage: niya serve [options]

Network & Auth:
      --host <addr>                 Bind address (default: 127.0.0.1)
      --allow-remote                Allow binding to non-loopback --host addresses
      --port <n>                    TCP port (default: 4096; 0 picks an ephemeral port)
      --token <token>               Bearer auth token (or NIYA_HTTP_TOKEN; random if omitted)
      --token-file <path>           Read Bearer auth token from file

Host Integration:
      --print-ready                 Print single-line JSON readiness handshake on stdout
      --permission-timeout <sec>    Seconds before pending dialogs auto-reject (default: 600; 0 disables)
      --parent-pid <pid>            Exit automatically when host PID terminates
      --exit-on-stdin-close         Exit automatically when stdin closes
      --max-sessions <n>            Maximum concurrent active sessions (default: 8)

Runtime & Security:
      --workspace <dir>             Default workspace root (default: cwd)
      --add-dir <dir>               Authorize an additional workspace root (repeatable)
      --agent-dir <dir>             Override ~/.niya/agent directory
      --model <pattern>             Default model (`provider/id` or pattern)
      --provider <name>             Default provider override
      --api-key <key>               Runtime API key override
      --security <auto|yolo>        Permission policy: auto (default) or yolo
      --yolo                        Alias for --security yolo
      --sandbox <mode>              Process sandbox: off (default), read-only, workspace-write
      --no-mcp                      Skip connecting MCP servers
      --subagents                   Enable parallel subagents""")
      ok = false
      return
    else:
      raise newException(CliArgumentError, "Unknown serve option: " & args[i])
    inc i
  if result.allowRemote and not remoteOptIn:
    raise newException(CliArgumentError, "Non-loopback --host requires --allow-remote")
  if result.token.len == 0:
    result.token = randomToken()
    result.tokenGenerated = true

var terminationRequested: Atomic[bool]

when not defined(windows):
  proc requestTermination(sig: cint) {.noconv.} =
    terminationRequested.store(true)

proc hostGone(opts: ServeOptions): bool =
  if opts.stdinClose:
    let fd = when defined(windows): FileHandle(getStdHandle(STD_INPUT_HANDLE))
             else: stdin.getFileHandle()
    if readAvailableFd(fd).eof: return true
  if opts.parentPid > 0:
    when defined(windows):
      let handle = openProcess(0x00100000, 0, int32(opts.parentPid))
      if handle == 0: return true
      defer: discard closeHandle(handle)
      return waitForSingleObject(handle, 0) == 0
    else:
      return kill(Pid(opts.parentPid), 0) != 0 and osLastError() == OSErrorCode(ESRCH)

proc monitorHost(state: ServeState) {.async.} =
  while not state.stop.load():
    await sleepAsync(250)
    if terminationRequested.load() or state.opts.hostGone():
      state.stop.store(true)
      state.server.close()
      break

proc runServer(opts: ServeOptions): int =
  if not dirExists(opts.workspace): raise newException(CliArgumentError, "Invalid workspace")
  terminationRequested.store(false)
  when not defined(windows):
    let previous = posix.signal(SIGTERM, requestTermination)
    defer: discard posix.signal(SIGTERM, previous)
  let server = newAsyncHttpServer(maxBody = 8 * 1024 * 1024, readTimeout = HttpReadTimeoutMs)
  server.listen(Port(opts.port), opts.host)
  # Count accepted sockets before parsing, including incomplete requests and SSE.
  let descriptorLimit = activeDescriptors() + MaxHttpConnections
  let state = ServeState(opts: opts, sessions: initTable[string, HttpSession](),
    server: server)
  stderr.writeLine("Niya HTTP API listening on http://" & opts.host & ":" &
    $server.getPort() & " (token required)")
  if opts.allowRemote:
    stderr.writeLine("Warning: niya serve speaks plain HTTP without built-in TLS; place it behind a TLS reverse proxy or private mesh on non-loopback interfaces.")
  if opts.printReady:
    let host = if ':' in opts.host: "[" & opts.host & "]" else: opts.host
    let ready = %*{"type":"ready","protocolVersion":1,"niyaVersion":NiyaVersion,
      "url":"http://" & host & ":" & $server.getPort(), "workspace":opts.workspace,
      "pid":getCurrentProcessId()}
    if opts.tokenGenerated: ready["token"] = %opts.token
    stdout.writeLine(encodeJsonUtf8(ready))
    stdout.flushFile()
  elif opts.tokenGenerated:
    stderr.writeLine("Token: " & opts.token)
  try:
    waitFor (proc() {.async.} =
      asyncCheck monitorHost(state)
      while not state.stop.load(moAcquire):
        try:
          if activeDescriptors() < descriptorLimit and server.shouldAcceptRequest():
            await server.acceptRequest(proc(req: Request): Future[void] {.gcsafe.} =
              {.cast(gcsafe).}: handleRequest(state, req))
          else:
            await sleepAsync(20)
        except CatchableError:
          if state.stop.load(moAcquire):
            break
          await sleepAsync(20)
      while state.catalogJobs > 0: await sleepAsync(10)
      var remaining: seq[HttpSession] = @[]
      for session in state.sessions.values:
        remaining.add(session)
        session.abort.aborted = true
        discard session.commands.trySend(WorkerRequest(op: woClose))
      for session in remaining:
        await closeHttpSession(state, session)
      server.close()
    )()
  finally:
    server.close()
  0

proc runServeSubcommand*(args: seq[string]): int =
  var ok = true
  let opts = parseServeOptions(args, ok)
  if not ok:
    return 0
  # Consume the transport secret before starting workers, tools, hooks or MCP.
  delEnv("NIYA_HTTP_TOKEN")
  runServer(opts)
