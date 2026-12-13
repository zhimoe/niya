# Local HTTP API + SSE. One worker thread per session; the async loop only routes.

import std/[asynchttpserver, asyncdispatch, asyncnet, atomics, deques, httpcore, json, locks,
            net, options, os, strutils, sysrand, tables, times, uri]
import ./[types, config, trust, provider, session, agent, runtime_factory, event_json,
          state_json, release_info, rewind, utf8, cli_options, session_ops]

const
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
    maxSessions: int

  DialogInfo = ref object
    resolved: Atomic[bool]
    decision: string
    kind: string
    action: string
    target: string
    reason: string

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

  WorkerRequest = object
    op: string
    payload: string
    replyBox: WorkerReplyBox

  SessionMetadata = object
    modelId: string
    modelProvider: string
    thinkingLevel: string
    securityMode: string
    planMode: bool
    messageCount: int
    sessionPath: string
    goalJson: string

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
    activeWorkerCalls: Atomic[int]
    metaLock: Lock
    meta: SessionMetadata
    subscribers: seq[ptr SseSubscriber]
    subscribersLock: Lock
    eventSeq: int
    eventHistory: Deque[tuple[id: int, payload: string]]
    dialogs: Table[string, DialogInfo]
    dialogsLock: Lock
    nextDialogId: int
    thread: Thread[HttpSession]

  ServeState = ref object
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

proc respondError(req: Request, code: HttpCode, message: string) {.async.} =
  await respondJson(req, code, %*{"error": message})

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
  WorkerReply(status: status, body: encodeJsonUtf8(%*{"error": message}))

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

proc refreshSessionMeta(session: HttpSession) =
  ## Must be called only before worker start or from the owning worker thread.
  let rt = session.bundle.rt
  let modelId = rt.currentModel.id
  let modelProvider = rt.currentModel.provider
  let thinking = $rt.thinkingLevel
  let secMode = if not rt.security.isNil: $rt.security.mode else: "auto"
  let isPlan = rt.planMode
  let msgCount = rt.session.entries.len
  let sessionPath = rt.session.filePath
  let goalJson = encodeJsonUtf8(%*{"goal": opGetGoal(rt)})
  acquire(session.metaLock)
  session.meta = SessionMetadata(
    modelId: modelId,
    modelProvider: modelProvider,
    thinkingLevel: thinking,
    securityMode: secMode,
    planMode: isPlan,
    messageCount: msgCount,
    sessionPath: sessionPath,
    goalJson: goalJson
  )
  release(session.metaLock)

proc publish(session: HttpSession, payload: string) =
  acquire(session.subscribersLock)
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
  release(session.subscribersLock)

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
    for item in session.eventHistory:
      if item.id > requested:
        result.replay.add($item.id & "\t" & item.payload)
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

proc newDialog(session: HttpSession, kind, action, target, reason: string):
    tuple[id: string, dialog: DialogInfo] =
  let dialog = DialogInfo(kind: kind, action: action, target: target, reason: reason)
  dialog.resolved.store(false, moRelaxed)
  acquire(session.dialogsLock)
  inc session.nextDialogId
  let id = "dlg-" & $session.nextDialogId
  session.dialogs[id] = dialog
  release(session.dialogsLock)
  (id, dialog)

proc removeDialog(session: HttpSession, id: string, dialog: DialogInfo) =
  acquire(session.dialogsLock)
  if session.dialogs.hasKey(id) and session.dialogs[id] == dialog:
    session.dialogs.del(id)
  release(session.dialogsLock)

proc sessionPermissionOption(action: string): string =
  for candidate in PermissionAction:
    if action == $candidate:
      return candidate.sessionPermissionLabel()

proc resolveDialog(session: HttpSession, id, decision: string): bool =
  acquire(session.dialogsLock)
  if not session.dialogs.hasKey(id):
    release(session.dialogsLock)
    return false
  let dialog = session.dialogs[id]
  if decision == "allow_session" and sessionPermissionOption(dialog.action).len == 0:
    release(session.dialogsLock)
    raise newException(ValueError, "This dialog does not offer session approval")
  dialog.decision = decision
  dialog.resolved.store(true, moRelease)
  session.dialogs.del(id)
  release(session.dialogsLock)
  true

proc listDialogs(session: HttpSession): JsonNode =
  result = newJArray()
  acquire(session.dialogsLock)
  for id, dialog in session.dialogs:
    result.add(%*{"dialogId": id, "kind": dialog.kind, "action": dialog.action,
      "target": dialog.target, "reason": dialog.reason,
      "sessionPermissionLabel": sessionPermissionOption(dialog.action)})
  release(session.dialogsLock)

proc httpPermission(session: HttpSession, action: PermissionAction,
                    target, reason: string): PermissionDecision =
  if session.closed.load(moAcquire) or session.closing.load(moAcquire):
    return pdDeny
  let (id, dialog) = newDialog(session, "permission", $action, target, reason)
  try:
    publish(session, encodeJsonUtf8(%*{
      "type": "dialog",
      "dialogId": id,
      "kind": "permission",
      "action": $action,
      "target": target,
      "reason": reason,
      "sessionPermissionLabel": action.sessionPermissionLabel()
    }))
    let deadline = epochTime() + 60
    while epochTime() < deadline:
      if dialog.resolved.load(moAcquire):
        acquire(session.dialogsLock)
        let decision = dialog.decision
        release(session.dialogsLock)
        return (case decision
          of "allow": pdAllow
          of "allow_session": pdAllowSession
          else: pdDeny)
      if session.closed.load(moAcquire) or session.closing.load(moAcquire):
        return pdDeny
      if session.abort.aborted:
        return pdDeny
      sleep(20)
    pdDeny
  finally:
    removeDialog(session, id, dialog)

proc sendWorkerReply(req: WorkerRequest, reply: WorkerReply) =
  if not req.replyBox.isNil:
    req.replyBox.reply = reply
    req.replyBox.ready.store(true, moRelease)

proc httpSessionWorker(session: HttpSession) {.thread, gcsafe.} =
  try:
    while not session.closing.load(moAcquire):
      let req = session.commands.recv()
      if req.op.len == 0 or req.op == "close":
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
      of "prompt":
        session.busy.store(true, moRelease)
        let emit = proc(record: JsonNode) =
          publish(session, encodeJsonUtf8(record))
        let baseOnEvent = makeJsonEventPrinter(emit)
        let onEvent = proc(ev: AgentEvent) =
          baseOnEvent(ev)
          if ev.kind in {aekMessage, aekRunEnd}:
            {.cast(gcsafe).}: refreshSessionMeta(session)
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
          session.busy.store(false, moRelease)

      of "compact":
        session.abort.aborted = false
        let emit = proc(record: JsonNode) =
          publish(session, encodeJsonUtf8(record))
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

      of "messages":
        {.cast(gcsafe).}:
          let arr = opGetMessages(session.bundle.rt, includeSystem = false)
          sendWorkerReply(req, replyOk(%*{"messages": arr}))

      of "tree":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(opGetTree(session.bundle.rt)))

      of "stats":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(opGetSessionStats(session.bundle.rt)))

      of "set_model":
        {.cast(gcsafe).}:
          let res = opSetModel(session.bundle.rt, payload{"provider"}.getStr(""),
            payload{"modelId"}.getStr(payload{"model"}.getStr("")), allowPatternFallback = true)
          if res.ok:
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{"model": modelToRpcJson(res.value), "thinkingLevel": $session.bundle.rt.thinkingLevel}))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of "set_thinking":
        {.cast(gcsafe).}:
          let res = opSetThinkingLevel(session.bundle.rt, payload{"level"}.getStr(""), strict = true)
          if res.ok:
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{"level": $res.value}))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of "set_mode":
        {.cast(gcsafe).}:
          let res = opSetSecurityMode(session.bundle.rt, payload{"mode"}.getStr(""))
          if res.ok:
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{"mode": $res.value}))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of "plan_get":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(%*{"plan": opGetPlan(session.bundle.rt)}))

      of "plan_action":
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

      of "tasks_list":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(%*{"tasks": opListShellTasks(session.bundle.rt)}))

      of "tasks_run":
        {.cast(gcsafe).}:
          let res = opStartShellTask(session.bundle.rt, payload{"command"}.getStr(""))
          sendWorkerReply(req, if res.ok: replyOk(res.value, status = 201)
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of "tasks_log":
        {.cast(gcsafe).}:
          let res = opReadShellTaskLog(session.bundle.rt, payload{"id"}.getInt(0))
          sendWorkerReply(req, if res.ok: replyOk(res.value)
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of "tasks_stop":
        {.cast(gcsafe).}:
          let res = opStopShellTask(session.bundle.rt, payload{"id"}.getInt(0))
          sendWorkerReply(req, if res.ok: replyOk(res.value)
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of "agents_worktree":
        {.cast(gcsafe).}:
          let res = opManageAgentWorktree(session.bundle.rt, payload{"id"}.getStr(""),
            payload{"action"}.getStr(""))
          sendWorkerReply(req, if res.ok: replyOk(res.value)
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of "btw":
        {.cast(gcsafe).}:
          let res = opSideQuestion(session.bundle.rt,
            payload{"question"}.getStr(payload{"text"}.getStr("")), abort = session.abort)
          sendWorkerReply(req, if res.ok: replyOk(res.value)
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of "goal_get":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(%*{"goal": opGetGoal(session.bundle.rt)}))

      of "goal_set", "goal_action":
        {.cast(gcsafe).}:
          let res = if req.op == "goal_set":
            opSetGoal(session.bundle.rt, payload{"goal"}.getStr(payload{"text"}.getStr("")), payload{"verifierModel"}.getStr(""))
          else:
            opUpdateGoal(session.bundle.rt, payload{"action"}.getStr(""))
          refreshSessionMeta(session)
          sendWorkerReply(req, if res.ok: replyOk(%*{"goal": res.value})
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of "rewind":
        {.cast(gcsafe).}:
          let res = opRewindSession(session.bundle.rt, payload{"entryId"}.getStr(""),
            moveFiles = payload{"files"}.getBool(true), force = payload{"force"}.getBool(false),
            dryRun = payload{"dryRun"}.getBool(false))
          refreshSessionMeta(session)
          sendWorkerReply(req, if res.ok: replyOk(resultToJson(res.value))
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of "rewind_plan":
        {.cast(gcsafe).}:
          let res = opGetRewindPlan(session.bundle.rt, payload{"entryId"}.getStr(""))
          sendWorkerReply(req, if res.ok: replyOk(planToJson(res.value))
                               else: replyErr(statusForOpError(res.errorKind), res.error))

      of "rewind_journal_get":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(journalInfoToJson(opGetRewindJournal(session.bundle.rt))))

      of "rewind_journal_clear":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(%*{"cleared": opClearRewindJournal(session.bundle.rt)}))

      of "rewind_journal_recover":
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

      of "fork_file":
        {.cast(gcsafe).}:
          let entryId = payload{"entryId"}.getStr("")
          let before = payload{"before"}.getBool(false)
          if entryId.len > 0 and not session.bundle.rt.session.indexById.hasKey(entryId):
            sendWorkerReply(req, replyErr(404, "Unknown session entry: " & entryId))
          else:
            try:
              let forked = session.bundle.rt.session.forkSessionAtEntry(
                entryId, session.bundle.rt.sessionsRoot, before = before)
              let forkedPath = forked.filePath
              let forkedId = forked.id
              forked.close()
              sendWorkerReply(req, replyOk(%*{"sessionId": forkedId, "sessionPath": forkedPath}))
            except CatchableError as e:
              sendWorkerReply(req, replyErr(500, e.msg))

      else:
        sendWorkerReply(req, replyErr(400, "Unknown worker operation: " & req.op))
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
    deinitLock(session.dialogsLock)
    session.bundle = nil

proc callWorker(session: HttpSession, op: string, payload: JsonNode = newJObject(),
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
      session.busy.store(false, moRelease)
    discard session.activeWorkerCalls.fetchSub(1, moRelease)
    tryReleaseSessionResources(session)

proc buildHttpSession(state: ServeState, cwd: string, existingSessionPath = ""): HttpSession =
  if not dirExists(cwd):
    raise newException(IOError, "Working directory does not exist: " & cwd)
  if state.opts.workspace.len > 0 and not isPathWithinDir(state.opts.workspace, cwd):
    raise newException(IOError, "cwd is outside the allowed workspace")
  let preCfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = false, loadContext = false)
  let trusted = resolveProjectTrust(cwd, state.opts.agentDir, preCfg.settings.defaultProjectTrust)
  let cfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = trusted, loadContext = true)
  let session =
    if existingSessionPath.len > 0:
      loadSessionFile(existingSessionPath, persist = true)
    else:
      newSessionManager(cwd, resolveSessionsRoot(cfg, ""), persist = true)
  let httpSession = HttpSession(cwd: cwd, abort: newAbortFlag())
  httpSession.commands.open(32)
  initLock(httpSession.metaLock)
  initLock(httpSession.subscribersLock)
  initLock(httpSession.dialogsLock)
  httpSession.dialogs = initTable[string, DialogInfo]()
  let buildOptions = RuntimeBuildOptions(
    cwd: cwd,
    agentDir: state.opts.agentDir,
    projectTrusted: trusted,
    overrides: RuntimeConfigOverrides(securityMode: state.opts.security),
    securityPrompt: proc(action: PermissionAction, target, reason: string): PermissionDecision =
      httpPermission(httpSession, action, target, reason),
    sandboxMode: state.opts.sandboxMode,
    modelPattern: state.opts.modelPattern,
    providerOverride: state.opts.providerOverride,
    cliApiKey: state.opts.cliApiKey,
    toolOverrides: @[],
    noMcp: state.opts.noMcp,
    subagentsEnabled: state.opts.subagentsEnabled,
    maxTurns: 0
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
    deinitLock(httpSession.dialogsLock)
    raise
  result = httpSession

proc sessionDescriptor(session: HttpSession): JsonNode =
  acquire(session.metaLock)
  let m = session.meta
  release(session.metaLock)
  %*{
    "sessionId": session.id,
    "cwd": session.cwd,
    "model": m.modelId,
    "modelProvider": m.modelProvider,
    "thinkingLevel": m.thinkingLevel,
    "securityMode": m.securityMode,
    "planMode": m.planMode,
    "busy": session.busy.load(moAcquire),
    "messageCount": m.messageCount,
    "sessionPath": m.sessionPath
  }

proc findSession(state: ServeState, id: string): HttpSession =
  state.sessions.getOrDefault(id)

type
  SessionBuildJob = ref object
    state: ServeState
    cwd: string
    existingSessionPath: string
    done: Atomic[bool]
    session: HttpSession
    errorMsg: string

proc buildSessionWorker(job: SessionBuildJob) {.thread, gcsafe.} =
  try:
    {.cast(gcsafe).}:
      job.session = buildHttpSession(job.state, job.cwd, job.existingSessionPath)
  except CatchableError as e:
    job.errorMsg = e.msg
  finally:
    {.cast(gcsafe).}: cleanupThreadAsyncDispatcher()
    job.done.store(true, moRelease)

proc buildHttpSessionAsync(state: ServeState, cwd: string, existingSessionPath = ""): Future[HttpSession] {.async.} =
  ## Run blocking config/MCP initialization off the async HTTP event loop.
  let job = SessionBuildJob(state: state, cwd: cwd, existingSessionPath: existingSessionPath)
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
  state.sessions.del(session.id)
  if not session.workerDone.load(moAcquire):
    session.abort.aborted = true
    var closeSent = session.commands.trySend(WorkerRequest(op: "close"))
    while not session.workerDone.load(moAcquire):
      if not closeSent:
        closeSent = session.commands.trySend(WorkerRequest(op: "close"))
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
      if not await sendSseChunk(req.client, "id: " & $subscription.latestEventId & "\ndata: " & resync & "\n\n"):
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
        if not await sendSseChunk(req.client, "id: " & $latest & "\ndata: " & resync & "\n\n"):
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
      await respondJson(req, Http200, %*{"status": "ok", "version": NiyaVersion})
      return
    if not path.startsWith("/v1/"):
      await respondError(req, Http404, "Not found")
      return

    if path == "/v1/models" and req.reqMethod == HttpGet:
      var models = newJArray()
      let preCfg = loadConfigBundle(state.opts.workspace, state.opts.agentDir,
        projectTrusted = false, loadContext = false)
      let trusted = resolveProjectTrust(state.opts.workspace, state.opts.agentDir,
        preCfg.settings.defaultProjectTrust)
      let cfg = loadConfigBundle(state.opts.workspace, state.opts.agentDir,
        projectTrusted = trusted, loadContext = false)
      let registry = newProviderRegistry(cfg)
      for item in registry.listSelectableModels(cfg, state.opts.cliApiKey):
        if item.configured:
          models.add(modelToRpcJson(item.model))
      await respondJson(req, Http200, %*{"models": models})
      return

    if path == "/v1/sessions/search" and req.reqMethod == HttpGet:
      var q = ""
      var allWs = true
      var limit = 50
      for key, val in decodeQuery(req.url.query):
        case key
        of "q", "query": q = val
        of "all", "allWorkspaces": allWs = val.toLowerAscii() notin ["0", "false", "no"]
        of "limit":
          try: limit = max(1, min(200, parseInt(val)))
          except ValueError: discard
        else: discard
      let preCfg = loadConfigBundle(state.opts.workspace, state.opts.agentDir,
        projectTrusted = false, loadContext = false)
      let sessionsRoot = resolveSessionsRoot(preCfg, "")
      let hits = searchSessions(sessionsRoot, q,
        cwdFilter = (if allWs: "" else: state.opts.workspace), limit = limit)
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
      let cwd = body{"cwd"}.getStr(state.opts.workspace)
      if state.sessions.len >= state.opts.maxSessions:
        await respondError(req, Http429, "Too many sessions")
        return
      try:
        let session = await buildHttpSessionAsync(state, cwd)
        if state.stop.load(moAcquire):
          await closeHttpSession(state, session)
          await respondError(req, Http503, "Server is shutting down")
          return
        if state.sessions.len >= state.opts.maxSessions:
          await closeHttpSession(state, session)
          await respondError(req, Http429, "Too many sessions")
          return
        state.sessions[session.id] = session
        await respondJson(req, Http201, sessionDescriptor(session))
      except CatchableError as e:
        await respondError(req, Http400, e.msg)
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
    let action = if parts.len >= 5: parts[4] else: ""

    case action
    of "":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
      else:
        await respondJson(req, Http200, sessionDescriptor(session))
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
      let turnId = $nowUnixMs()
      if session.busy.exchange(true, moAcquireRelease):
        await respondError(req, Http409, "Session is busy")
        return
      session.abort.aborted = false
      let command = %*{"text": text, "images": images}
      if not session.commands.trySend(WorkerRequest(op: "prompt", payload: encodeJsonUtf8(command))):
        session.busy.store(false, moRelease)
        await respondError(req, Http503, "Session queue is full")
        return
      await respondJson(req, Http202, %*{"turnId": turnId})
    of "cancel":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      session.abort.aborted = true
      await respondJson(req, Http202, %*{"cancelled": true})
    of "events":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
        return
      await handleEvents(state, req, session)
    of "dialogs":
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
        if decision notin ["allow", "allow_session", "deny"]:
          await respondError(req, Http400, "decision must be allow, allow_session, or deny")
          return
        let resolved = try: resolveDialog(session, parts[5], decision)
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
            let reply = await callWorker(session, "goal_get")
            await respondRawJson(req, HttpCode(reply.status), reply.body)
        elif req.reqMethod == HttpPost:
          let body = try: parseJson(req.body)
            except CatchableError:
              await respondError(req, Http400, "Invalid JSON body")
              return
          let reply = await callWorker(session, "goal_set", body, requireIdle = true)
          await respondRawJson(req, HttpCode(reply.status), reply.body)
        else:
          await respondError(req, Http405, "Method not allowed")
      elif parts.len == 6 and req.reqMethod == HttpPost:
        let reply = await callWorker(session, "goal_action", %*{"action": parts[5]}, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      else:
        await respondError(req, (if parts.len == 6: Http405 else: Http404), "Not found")
    of "messages":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
        return
      let reply = await callWorker(session, "messages", requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "tree":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
        return
      let reply = await callWorker(session, "tree", requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "stats":
      if req.reqMethod != HttpGet:
        await respondError(req, Http405, "Method not allowed")
        return
      let reply = await callWorker(session, "stats", requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "model":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      let reply = await callWorker(session, "set_model", body, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "thinking":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      let reply = await callWorker(session, "set_thinking", body, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "mode":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          await respondError(req, Http400, "Invalid JSON body")
          return
      let reply = await callWorker(session, "set_mode", body, requireIdle = true)
      await respondRawJson(req, HttpCode(reply.status), reply.body)
    of "plan":
      if parts.len == 5 and req.reqMethod == HttpGet:
        let reply = await callWorker(session, "plan_get", requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 5 and req.reqMethod == HttpPost:
        let body = try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
        let reply = await callWorker(session, "plan_action", body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and req.reqMethod == HttpPost:
        var body = if req.body.strip().len == 0: newJObject()
          else:
            try: parseJson(req.body)
            except CatchableError:
              await respondError(req, Http400, "Invalid JSON body")
              return
        body["action"] = %parts[5]
        let reply = await callWorker(session, "plan_action", body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      else:
        await respondError(req, Http405, "Method not allowed")
    of "tasks":
      if parts.len == 5 and req.reqMethod == HttpGet:
        let reply = await callWorker(session, "tasks_list")
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 5 and req.reqMethod == HttpPost:
        let body = try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
        let reply = await callWorker(session, "tasks_run", body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and req.reqMethod == HttpGet:
        let taskId = try: parseInt(parts[5]) except ValueError: 0
        let reply = await callWorker(session, "tasks_log", %*{"id": taskId})
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 7 and parts[6] == "stop" and req.reqMethod == HttpPost:
        let taskId = try: parseInt(parts[5]) except ValueError: 0
        let reply = await callWorker(session, "tasks_stop", %*{"id": taskId})
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      else:
        await respondError(req, Http404, "Not found")
    of "agents":
      if parts.len == 7 and parts[6] in ["merge", "discard"] and req.reqMethod == HttpPost:
        let reply = await callWorker(session, "agents_worktree",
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
      let reply = await callWorker(session, "btw", body, requireIdle = true)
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
      let reply = await callWorker(session, "compact", body, requireIdle = true)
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
      let reply = await callWorker(session, "fork_file", body, requireIdle = true)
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
    of "close":
      if req.reqMethod != HttpPost:
        await respondError(req, Http405, "Method not allowed")
        return
      await closeHttpSession(state, session)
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
        let reply = await callWorker(session, "rewind", body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and parts[5] == "plan":
        if req.reqMethod != HttpPost:
          await respondError(req, Http405, "Method not allowed")
          return
        let body = try: parseJson(req.body)
          except CatchableError:
            await respondError(req, Http400, "Invalid JSON body")
            return
        let reply = await callWorker(session, "rewind_plan", body, requireIdle = true)
        await respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and parts[5] == "journal":
        if req.reqMethod == HttpGet:
          let reply = await callWorker(session, "rewind_journal_get", requireIdle = true)
          await respondRawJson(req, HttpCode(reply.status), reply.body)
        elif req.reqMethod == HttpPost:
          let body = if req.body.strip().len == 0: newJObject()
            else:
              try: parseJson(req.body)
              except CatchableError:
                await respondError(req, Http400, "Invalid JSON body")
                return
          let reply = await callWorker(session, "rewind_journal_recover", body, requireIdle = true)
          await respondRawJson(req, HttpCode(reply.status), reply.body)
        elif req.reqMethod == HttpDelete:
          let reply = await callWorker(session, "rewind_journal_clear", requireIdle = true)
          await respondRawJson(req, HttpCode(reply.status), reply.body)
        else:
          await respondError(req, Http405, "Method not allowed")
      else:
        await respondError(req, Http404, "Not found")
    else:
      await respondError(req, Http404, "Not found")
  except CatchableError as e:
    try:
      await respondError(req, Http500, e.msg)
    except CatchableError:
      discard

proc parseServeOptions(args: seq[string], ok: var bool): ServeOptions =
  ok = true
  result.host = "127.0.0.1"
  result.port = 4096
  result.workspace = getCurrentDir()
  result.agentDir = getAgentDir("")
  result.maxSessions = 8
  result.token = getEnv("NIYA_HTTP_TOKEN")
  var i = 0
  while i < args.len:
    case args[i]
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
      stdout.writeLine("Usage: niya serve [--host <addr>] [--port <n>] [--token <token>] " &
        "[--token-file <path>] [--workspace <dir>] [--agent-dir <dir>] [--model <name>] " &
        "[--provider <name>] [--api-key <key>] [--security <mode>] [--sandbox <mode>] " &
        "[--no-mcp] [--subagents] [--max-sessions <n>]")
      ok = false
      return
    else:
      raise newException(CliArgumentError, "Unknown serve option: " & args[i])
    inc i
  if result.token.len == 0:
    result.token = randomToken()
    result.tokenGenerated = true

proc runServer*(opts: ServeOptions): int =
  let server = newAsyncHttpServer(maxBody = 8 * 1024 * 1024)
  server.listen(Port(opts.port), opts.host)
  let state = ServeState(opts: opts, sessions: initTable[string, HttpSession](),
    server: server)
  stderr.writeLine("Niya HTTP API listening on http://" & opts.host & ":" &
    $server.getPort() & " (token required)")
  if opts.allowRemote:
    stderr.writeLine("Warning: niya serve speaks plain HTTP without built-in TLS; place it behind a TLS reverse proxy or private mesh on non-loopback interfaces.")
  if opts.tokenGenerated:
    stderr.writeLine("Token: " & opts.token)
  try:
    waitFor (proc() {.async.} =
      while not state.stop.load(moAcquire):
        try:
          if server.shouldAcceptRequest():
            await server.acceptRequest(proc(req: Request): Future[void] {.gcsafe.} =
              {.cast(gcsafe).}: handleRequest(state, req))
          else:
            await sleepAsync(20)
        except CatchableError:
          if state.stop.load(moAcquire):
            break
          await sleepAsync(20)
      var remaining: seq[HttpSession] = @[]
      for session in state.sessions.values:
        remaining.add(session)
        session.abort.aborted = true
        discard session.commands.trySend(WorkerRequest(op: "close"))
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
  runServer(opts)
