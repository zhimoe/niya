# ACP (Agent Client Protocol) stdio adapter with v1/v2 negotiation.
# One connection speaks exactly one negotiated version; business logic is shared.

import std/[json, options, os, strutils]
when defined(windows):
  import std/winlean
import ./[question_json, types, config, trust, session, agent, runtime_factory, tools, release_info, utf8, cli_options, session_ops, turn_runner, shell_tasks]

const
  AcpProtocols = [1, 2]
  AcpUsage = """
Usage: niya --acp [--agent-dir <dir>] [--model <provider/model>] [--provider <name>]
                 [--api-key <key>] [--thinking <level>] [--security <mode>] [--yolo]
                 [--sandbox <mode>] [--tools <list>] [--no-mcp] [--subagents] [--max-turns <n>]
  """

type
  AcpOptions = object
    agentDir, modelPattern, providerOverride, cliApiKey: string
    thinking: Option[ThinkingLevel]
    security: Option[SecurityMode]
    sandboxMode: SandboxMode
    tools: seq[string]
    noMcp, subagentsEnabled: bool
    maxTurns: int

  AcpState = ref object
    opts: AcpOptions
    inputBuffer: string
    version: int
    initialized, questionsEnabled: bool
    inputClosed: bool
    session: RuntimeBundle
    cwd: string
    busy: bool
    activeAbort: AbortFlag
    nextRequestId: int
    deferred: seq[string]

proc parseAcpOptions(args: seq[string], ok: var bool): AcpOptions =
  ok = true
  result.agentDir = getAgentDir("")
  result.maxTurns = 0
  var i = 0
  while i < args.len:
    case args[i]
    of "--acp": discard
    of "--agent-dir": result.agentDir = optionValue(args, i)
    of "--model", "-m": result.modelPattern = optionValue(args, i)
    of "--provider": result.providerOverride = optionValue(args, i)
    of "--api-key": result.cliApiKey = optionValue(args, i)
    of "--thinking":
      let raw = optionValue(args, i).toLowerAscii()
      if raw notin ["off", "minimal", "low", "medium", "high", "xhigh", "max"]:
        raise newException(CliArgumentError, "--thinking expects off, minimal, low, medium, high, xhigh, or max")
      result.thinking = some(parseThinkingLevel(raw))
    of "--security":
      result.security = some(securityOption(optionValue(args, i)))
    of "--yolo":
      result.security = some(smYolo)
    of "--sandbox":
      result.sandboxMode = sandboxOption(optionValue(args, i))
    of "--tools":
      for part in optionValue(args, i).split(','):
        if part.strip().len > 0:
          result.tools.add(part.strip())
    of "--no-mcp": result.noMcp = true
    of "--subagents": result.subagentsEnabled = true
    of "--max-turns":
      result.maxTurns = integerOption(optionValue(args, i), "--max-turns", 1, high(int))
    of "-h", "--help":
      stderr.writeLine(AcpUsage)
      ok = false
      return
    else:
      raise newException(CliArgumentError, "Unknown ACP option: " & args[i])
    inc i

proc writeFrame(node: JsonNode) =
  stdout.writeLine(encodeJsonUtf8(node))
  stdout.flushFile()

proc sendResult(id: JsonNode, result: JsonNode) =
  var frame = %*{"jsonrpc": "2.0", "result": result}
  if not id.isNil and id.kind != JNull:
    frame["id"] = id
  writeFrame(frame)

proc sendError(id: JsonNode, code: int, message: string, data: JsonNode = nil) =
  var error = %*{"code": code, "message": message}
  if not data.isNil:
    error["data"] = data
  var frame = %*{"jsonrpc": "2.0", "error": error}
  if not id.isNil and id.kind != JNull:
    frame["id"] = id
  writeFrame(frame)

proc sendNotification(methodName: string, params: JsonNode) =
  writeFrame(%*{"jsonrpc": "2.0", "method": methodName, "params": params})

proc sendUpdate(state: AcpState, update: JsonNode) =
  if state.session.isNil:
    return
  sendNotification("session/update", %*{
    "sessionId": state.session.rt.session.id,
    "update": update
  })

proc stopReasonAcp(reason: StopReason): string =
  case reason
  of srStop: "end_turn"
  of srLength: "max_tokens"
  of srTurnLimit, srBudgetLimit, srTimeout: "max_turn_requests"
  of srSchemaError: "refusal"
  of srAborted: "cancelled"
  of srError: "error"
  of srToolUse: "error"

proc toolKind(name: string): string =
  case name
  of "read", "ls": "read"
  of "grep", "find": "search"
  of "write", "edit": "edit"
  of "bash", "powershell": "execute"
  else: "other"

proc readAvailableInput(state: AcpState) =
  if state.inputClosed:
    return
  let stdinFd = when defined(windows):
    FileHandle(getStdHandle(STD_INPUT_HANDLE))
  else:
    stdin.getFileHandle()
  let (chunk, eof) = readAvailableFd(stdinFd)
  if chunk.len > 0:
    state.inputBuffer.add(chunk)
  if eof:
    state.inputClosed = true

proc takeBufferedLine(state: AcpState): string =
  let newline = state.inputBuffer.find('\n')
  if newline < 0:
    return ""
  result = state.inputBuffer[0 ..< newline]
  state.inputBuffer = state.inputBuffer[newline + 1 .. ^1]
  if result.endsWith("\r"):
    result.setLen(result.len - 1)

proc tryNextLine(state: AcpState): string =
  while true:
    result = state.takeBufferedLine()
    if result.len > 0:
      return
    if state.inputClosed:
      return ""
    state.readAvailableInput()
    if not state.inputClosed and state.inputBuffer.find('\n') < 0:
      return ""

proc nextLine(state: AcpState): string =
  while true:
    result = state.takeBufferedLine()
    if result.len > 0:
      return
    if state.inputClosed:
      return ""
    state.readAvailableInput()
    if state.inputBuffer.len == 0:
      sleep(5)

proc closeSession(state: AcpState) =
  if not state.session.isNil:
    state.session.close()
    state.session = nil

proc promptBlocks(params: JsonNode): tuple[text: string, images: seq[ContentBlock], error: string] =
  let prompt = params{"prompt"}
  if prompt.isNil or prompt.kind != JArray:
    return ("", @[], "prompt must be an array")
  for promptItem in prompt.items:
    case promptItem{"type"}.getStr()
    of "text":
      result.text.add(promptItem{"text"}.getStr())
    of "image":
      let data = promptItem{"data"}.getStr()
      if data.len > 0:
        result.images.add(imageBlock(data, promptItem{"mimeType"}.getStr("image/png")))
    of "resource":
      let resource = promptItem{"resource"}
      if not resource.isNil:
        result.text.add(resource{"text"}.getStr())
    else:
      discard
  if result.text.strip().len == 0 and result.images.len == 0:
    result.error = "prompt contains no text or images"

proc permissionOptions(action: PermissionAction): JsonNode
proc askPermission(state: AcpState, action: PermissionAction, target, reason: string): PermissionDecision

proc buildSession(state: AcpState, cwd: string, existing: SessionManager = nil): RuntimeBundle =
  if cwd.len == 0 or not dirExists(cwd):
    raise newException(IOError, "Working directory does not exist: " & cwd)
  let preCfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = false, loadContext = false)
  let trusted = resolveProjectTrust(cwd, state.opts.agentDir, preCfg.settings.defaultProjectTrust)
  let cfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = trusted, loadContext = true)
  let sessionsRoot = resolveSessionsRoot(cfg, "")
  let session = if existing.isNil:
      newSessionManager(cwd, sessionsRoot, persist = true)
    else:
      existing
  let overrides = RuntimeConfigOverrides(securityMode: state.opts.security)
  let buildOptions = RuntimeBuildOptions(
    cwd: cwd,
    agentDir: state.opts.agentDir,
    projectTrusted: trusted,
    overrides: overrides,
    askQuestion: (if state.questionsEnabled: AskQuestionCallback(proc(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
      for q in questions: result.add(AskQuestionAnswer(id:q.id, question:q.question, cancelled:true)))
      else: nil),
    securityPrompt: proc(action: PermissionAction, target, reason: string): PermissionDecision =
      state.askPermission(action, target, reason),
    sandboxMode: state.opts.sandboxMode,
    modelPattern: state.opts.modelPattern,
    providerOverride: state.opts.providerOverride,
    cliApiKey: state.opts.cliApiKey,
    thinking: state.opts.thinking,
    toolOverrides: (if state.opts.tools.len > 0: @[state.opts.tools] else: @[]),
    noMcp: state.opts.noMcp,
    subagentsEnabled: state.opts.subagentsEnabled,
    maxTurns: state.opts.maxTurns,
    shellTaskStoreDir: shellTaskStoreDir(cfg.agentDir, cwd)
  )
  try:
    result = buildRuntimeBundle(buildOptions, session, cfg)
  except CatchableError:
    session.close()
    raise

proc openSessionById(state: AcpState, sessionId, cwd: string): RuntimeBundle =
  let preCfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = false, loadContext = false)
  let sessionsRoot = resolveSessionsRoot(preCfg, "")
  let found = findSessionByIdOrPath(sessionsRoot, cwd, sessionId)
  if found.isNone:
    raise newException(IOError, "Session not found: " & sessionId)
  let loaded = loadSessionFile(found.get, persist = true)
  buildSession(state, cwd, loaded)

proc versionResponse(state: AcpState): JsonNode =
  if state.version == 1:
    %*{
      "protocolVersion": 1,
      "agentCapabilities": {
        "loadSession": false,
        "promptCapabilities": {"image": true},
        "mcpCapabilities": {}
      },
      "agentInfo": {"name": "niya", "title": "Niya", "version": NiyaVersion},
      "authMethods": []
    }
  else:
    %*{
      "protocolVersion": 2,
      "capabilities": {
        "session": {
          "prompt": {"image": {}},
          "mcp": {}
        }
      },
      "info": {"name": "niya", "title": "Niya", "version": NiyaVersion},
      "authMethods": []
    }

proc permissionOptions(action: PermissionAction): JsonNode =
  result = %*[{"optionId": "allow", "name": "Allow once", "kind": "allow_once"}]
  let sessionLabel = action.sessionPermissionLabel()
  if sessionLabel.len > 0:
    result.add(%*{"optionId": "allow_session", "name": sessionLabel, "kind": "allow_always"})
  result.add(%*{"optionId": "reject", "name": "Reject", "kind": "reject_once"})

proc askPermission(state: AcpState, action: PermissionAction, target, reason: string): PermissionDecision =
  ## Called synchronously on the prompt thread; waits for a client response.
  if state.version == 0 or state.session.isNil:
    return pdDeny
  let requestId = %state.nextRequestId
  inc state.nextRequestId
  let title = if reason.len > 0: reason else: target
  let params =
    if state.version == 1:
      %*{
        "sessionId": state.session.rt.session.id,
        "toolCall": {"toolCallId": "niya-tool", "title": title & "\n" & target},
        "options": permissionOptions(action)
      }
    else:
      %*{
        "sessionId": state.session.rt.session.id,
        "title": title,
        "description": target,
        "subject": {"type": "tool_call", "toolCall": {"toolCallId": "niya-tool"}},
        "options": permissionOptions(action)
      }
  if state.version == 2:
    state.sendUpdate(%*{"sessionUpdate": "state_update", "state": "requires_action"})
  # This is an Agent-to-Client request, so it carries a JSON-RPC id.
  let request = %*{"jsonrpc": "2.0", "id": requestId, "method": "session/request_permission", "params": params}
  writeFrame(request)
  while true:
    let line = state.nextLine()
    if line.len == 0:
      return pdDeny
    let node = try: parseJson(line)
      except CatchableError: continue
    if node{"id"} != nil and node{"id"} == requestId:
      if node.hasKey("error"):
        return pdDeny
      let outcome = node{"result", "outcome"}
      if outcome.kind == JObject:
        let optionId = outcome{"optionId"}.getStr()
        if optionId in ["allow", "allow_once"]:
          return pdAllow
        if optionId == "allow_session" and action.sessionPermissionLabel().len > 0:
          return pdAllowSession
        return pdDeny
      if outcome.kind == JString and outcome.getStr() == "allow":
        return pdAllow
      return pdDeny
    if node{"method"}.getStr() == "session/cancel":
      if not state.activeAbort.isNil:
        state.activeAbort.aborted = true
      return pdDeny
    if node{"method"}.getStr() == "$/cancel_request":
      if not state.activeAbort.isNil:
        state.activeAbort.aborted = true
      if node.hasKey("id"):
        sendResult(node{"id"}, newJObject())
      return pdDeny
    # Keep other traffic for the main loop.
    state.deferred.add(line)

proc askQuestions(state: AcpState, questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
  for q in questions: result.add(AskQuestionAnswer(id:q.id, question:q.question, cancelled:true))
  let id = %state.nextRequestId
  inc state.nextRequestId
  writeFrame(%*{"jsonrpc":"2.0","id":id,"method":"_niya/ask_question",
    "params":{"sessionId":state.session.rt.session.id,"questions":questions}})
  while not state.activeAbort.aborted:
    let line = state.nextLine()
    if line.len == 0: return
    let node = try: parseJson(line)
      except ValueError: continue
    if node{"method"}.getStr in ["session/cancel", "$/cancel_request"]:
      state.activeAbort.aborted = true
      if node.hasKey("id"): sendResult(node["id"], newJObject())
      return
    if node{"method"}.isNil and node{"id"} == id:
      try: result = validateAnswers(%questions, node{"result","answers"})
      except ValueError: discard
      return
    state.deferred.add(line)

proc drainDuringPrompt(state: AcpState) =
  while true:
    let line = state.tryNextLine()
    if line.len == 0:
      if state.inputClosed and not state.activeAbort.isNil:
        state.activeAbort.aborted = true
      break
    let node = try: parseJson(line)
      except CatchableError: continue
    if node{"method"}.getStr() == "session/cancel":
      if not state.activeAbort.isNil:
        state.activeAbort.aborted = true
    elif node{"method"}.getStr() == "$/cancel_request":
      if not state.activeAbort.isNil:
        state.activeAbort.aborted = true
      if node.hasKey("id"):
        sendResult(node{"id"}, newJObject())
    else:
      state.deferred.add(line)

proc handlePrompt(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.session.isNil:
    sendError(id, -32002, "No active session")
    return
  if state.busy:
    sendError(id, -32000, "A prompt is already running")
    return
  let blocks = promptBlocks(params)
  if blocks.error.len > 0:
    sendError(id, -32602, blocks.error)
    return

  state.busy = true
  state.activeAbort = newAbortFlag()
  var acknowledged = state.version == 1
  var messageId = ""
  var agentMessageId = "msg_agent_" & $nowUnixMs()
  var thoughtMessageId = "msg_thought_" & $nowUnixMs()
  var toolTitles: seq[string] = @[]
  var v1Responded = false

  proc acknowledgeUser(entryId: string) =
    if acknowledged:
      return
    acknowledged = true
    messageId = entryId
    sendResult(id, %*{"messageId": messageId})
    if state.version == 2:
      state.sendUpdate(%*{
        "sessionUpdate": "user_message",
        "messageId": messageId,
        "content": [{"type": "text", "text": blocks.text}]
      })
      state.sendUpdate(%*{"sessionUpdate": "state_update", "state": "running"})

  let onEvent = proc(ev: AgentEvent) =
    case ev.kind
    of aekRunStart:
      discard
    of aekMessage:
      if ev.observedMessage.role == mrUser:
        acknowledgeUser(ev.observedEntryId)
    of aekStream:
      case ev.streamEvent.kind
      of sekTextDelta:
        state.sendUpdate(%*{
          "sessionUpdate": "agent_message_chunk",
          "messageId": agentMessageId,
          "content": {"type": "text", "text": ev.streamEvent.textDelta}
        })
      of sekThinkingDelta:
        state.sendUpdate(%*{
          "sessionUpdate": "agent_thought_chunk",
          "messageId": thoughtMessageId,
          "content": {"type": "text", "text": ev.streamEvent.thinkingDelta}
        })
      of sekError:
        if state.version == 1 and not v1Responded:
          v1Responded = true
          sendError(id, -32603, ev.streamEvent.errorMsg)
      else:
        discard
    of aekToolStart:
      toolTitles.add(ev.toolName)
      state.sendUpdate(%*{
        "sessionUpdate": (if state.version == 1: "tool_call" else: "tool_call_update"),
        "toolCallId": ev.toolCallId,
        "title": ev.toolName,
        "kind": toolKind(ev.toolName),
        "status": "in_progress",
        "rawInput": ev.toolArgs
      })
    of aekToolEnd:
      state.sendUpdate(%*{
        "sessionUpdate": "tool_call_update",
        "toolCallId": ev.endToolCallId,
        "status": (if ev.toolOutput.isError: "failed" else: "completed"),
        "_meta":{"diff":ev.toolOutput.diff,"fullOutputPath":ev.toolOutput.fullOutputPath},
        "rawOutput": collectText(ev.toolOutput.content)
      })
    of aekRunEnd:
      acknowledgeUser(state.session.rt.statusSnapshot().leafId)
      if state.version == 1:
        if not v1Responded:
          v1Responded = true
          sendResult(id, %*{"stopReason": stopReasonAcp(ev.finalMessage.stopReason)})
      else:
        state.sendUpdate(%*{
          "sessionUpdate": "state_update",
          "state": "idle",
          "stopReason": stopReasonAcp(ev.finalMessage.stopReason)
        })
    else:
      discard

  let runner = startTurn(
    state.session.rt,
    blocks.text,
    extraImages = blocks.images,
    literalPrompt = true,
    abort = state.activeAbort,
    bridgeAsk = state.questionsEnabled,
    bridgePermission = true
  )
  try:
    while true:
      let evs = runner.drainEvents()
      for ev in evs:
        onEvent(ev)
      let modal = runner.takeInteraction()
      if not modal.isNil and modal.kind == tikPermission:
        let decision = state.askPermission(modal.action, modal.target, modal.reason)
        runner.replyPermission(modal, decision)
      elif not modal.isNil and modal.kind == tikAskQuestion:
        runner.replyAsk(modal, state.askQuestions(modal.questions))
      drainDuringPrompt(state)
      if runner.isFinished():
        for ev in runner.drainEvents():
          onEvent(ev)
        break
      if evs.len == 0:
        sleep(5)
    let (reply, errMsg) = runner.waitAndClose()
    if errMsg.len > 0:
      if not acknowledged:
        sendError(id, -32603, errMsg)
      elif state.version == 2:
        state.sendUpdate(%*{"sessionUpdate": "state_update", "state": "idle", "stopReason": "error"})
    elif not acknowledged:
      # Fallback for an early failure before the user message was observed.
      if state.version == 1:
        sendResult(id, %*{"stopReason": stopReasonAcp(reply.stopReason)})
      else:
        sendResult(id, %*{"messageId": state.session.rt.session.leafId})
        state.sendUpdate(%*{"sessionUpdate": "state_update", "state": "idle",
          "stopReason": stopReasonAcp(reply.stopReason)})
  except CatchableError as e:
    state.activeAbort.aborted = true
    discard runner.waitAndClose()
    if not acknowledged:
      sendError(id, -32603, e.msg)
    elif state.version == 2:
      state.sendUpdate(%*{"sessionUpdate": "state_update", "state": "idle", "stopReason": "error"})
  finally:
    discard runner.waitAndClose()
    state.busy = false
    state.activeAbort = nil

proc handleInitialize(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.initialized:
    sendError(id, -32600, "Already initialized")
    return
  let versionNode = params{"protocolVersion"}
  if versionNode.isNil or versionNode.kind != JInt or
      versionNode.getInt() < 0 or versionNode.getInt() > 65535:
    sendError(id, -32602, "Invalid params")
    return
  let requested = versionNode.getInt()
  let selected = if requested >= 2: 2 elif requested == 1: 1 else: 0
  if selected == 0:
    sendError(id, -32022, "Unsupported protocol version",
      %*{"requested": requested, "supported": AcpProtocols})
    return
  state.version = selected
  state.initialized = true
  state.questionsEnabled = params{"_meta","niya","questions"}.getBool
  let response = state.versionResponse
  response["_meta"] = %*{"niya":{"questions":true,"diff":true}}
  sendResult(id, response)

proc handleSessionNew(state: AcpState, id: JsonNode, params: JsonNode) =
  let cwd = params{"cwd"}.getStr("")
  if cwd.len == 0:
    sendError(id, -32602, "cwd is required")
    return
  try:
    state.closeSession()
    state.session = buildSession(state, cwd)
    state.cwd = cwd
    sendResult(id, %*{"sessionId": state.session.rt.session.id})
  except CatchableError as e:
    sendError(id, -32603, e.msg)

proc handleSessionResume(state: AcpState, id: JsonNode, params: JsonNode) =
  let sessionId = params{"sessionId"}.getStr("")
  if sessionId.len == 0:
    sendError(id, -32602, "sessionId is required")
    return
  var cwd = params{"cwd"}.getStr("")
  if cwd.len == 0:
    cwd = state.cwd
  if cwd.len == 0:
    cwd = getCurrentDir()
  try:
    if state.session.isNil or state.session.rt.session.id != sessionId:
      state.closeSession()
      state.session = openSessionById(state, sessionId, cwd)
      state.cwd = cwd
    if state.version == 2:
      state.sendUpdate(%*{"sessionUpdate": "state_update", "state": "idle"})
    sendResult(id, newJObject())
  except CatchableError as e:
    sendError(id, -32002, e.msg, %*{"sessionId": sessionId})

proc handleSessionLoad(state: AcpState, id: JsonNode, params: JsonNode) =
  handleSessionResume(state, id, params)

proc handleSessionClose(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.version == 2:
    state.sendUpdate(%*{"sessionUpdate": "state_update", "state": "idle", "stopReason": "cancelled"})
  state.closeSession()
  sendResult(id, newJObject())

proc handleSessionList(state: AcpState, id: JsonNode, params: JsonNode) =
  var cwd = params{"cwd"}.getStr("")
  if cwd.len == 0:
    cwd = state.cwd
  if cwd.len == 0:
    cwd = getCurrentDir()
  let preCfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = false, loadContext = false)
  let sessionsRoot = resolveSessionsRoot(preCfg, "")
  var sessions = newJArray()
  let activeId = if not state.session.isNil: state.session.rt.session.id else: ""
  if not state.session.isNil:
    sessions.add(%*{"sessionId": activeId, "cwd": state.session.rt.session.cwd,
      "title": state.session.rt.session.displayName})
  for info in listSessions(sessionsRoot, cwd):
    if activeId.len > 0 and info.id == activeId:
      continue
    sessions.add(%*{"sessionId": info.id, "cwd": info.cwd, "title": info.displayName,
      "updatedAt": info.timestamp})
  sendResult(id, %*{"sessions": sessions})

proc handleSetConfigOption(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.session.isNil:
    sendError(id, -32002, "No active session")
    return
  let option = params{"optionId"}.getStr(params{"configId"}.getStr("")).toLowerAscii()
  let value = params{"value"}
  if option in ["model", "modelId"] and value.kind == JString:
    let res = opSetModel(state.session.rt, "", value.getStr(), allowPatternFallback = true)
    if not res.ok:
      sendError(id, -32602, res.error)
      return
  elif option in ["thinking", "effort"] and value.kind == JString:
    let res = opSetThinkingLevel(state.session.rt, value.getStr())
    if not res.ok:
      sendError(id, -32602, res.error)
      return
  elif option in ["security", "security_mode", "mode"] and value.kind == JString:
    let res = opSetSecurityMode(state.session.rt, value.getStr())
    if not res.ok:
      sendError(id, -32602, res.error)
      return
  elif option in ["plan", "plan_mode"]:
    let enabled = if value.kind == JBool: value.getBool()
      elif value.kind == JString: value.getStr().toLowerAscii() in ["on", "true", "1", "yes"]
      else: false
    discard opSetPlanMode(state.session.rt, enabled)
  sendResult(id, newJObject())

proc handleGoal(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.session.isNil:
    sendError(id, -32002, "No active session")
    return
  let rt = state.session.rt
  if rt.goalStore.isNil:
    sendError(id, -32603, "Goal store is unavailable")
    return
  let action = params{"action"}.getStr("get").toLowerAscii()
  let text = params{"goal"}.getStr(params{"text"}.getStr(""))
  case action
  of "get":
    sendResult(id, %*{"goal": opGetGoal(rt)})
  of "set", "arm":
    let res = opSetGoal(rt, text, params{"verifierModel"}.getStr(""))
    if not res.ok:
      sendError(id, -32602, res.error)
    else:
      sendResult(id, %*{"goal": res.value})
  of "cancel", "pause", "resume":
    let res = opUpdateGoal(rt, action)
    if not res.ok:
      if res.errorKind == soekNotFound:
        sendResult(id, %*{"goal": newJNull()})
      else:
        sendError(id, -32602, res.error)
    else:
      sendResult(id, %*{"goal": res.value})
  else:
    sendError(id, -32602, "Unknown goal action: " & action)

proc handleMode(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.session.isNil:
    sendError(id, -32002, "No active session")
    return
  let rt = state.session.rt
  let modeArg = params{"mode"}.getStr("")
  if modeArg.len == 0:
    let cur = if not rt.security.isNil: $rt.security.mode else: "auto"
    sendResult(id, %*{"mode": cur})
  else:
    let res = opSetSecurityMode(rt, modeArg)
    if not res.ok: sendError(id, -32602, res.error)
    else: sendResult(id, %*{"mode": $res.value})

proc handlePlan(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.session.isNil:
    sendError(id, -32002, "No active session")
    return
  let rt = state.session.rt
  let action = params{"action"}.getStr("get").toLowerAscii()
  case action
  of "get":
    sendResult(id, %*{"plan": opGetPlan(rt)})
  of "enter", "on":
    sendResult(id, %*{"plan": opSetPlanMode(rt, true).value})
  of "exit", "off":
    sendResult(id, %*{"plan": opSetPlanMode(rt, false).value})
  of "approve":
    let res = opApprovePlan(rt)
    if not res.ok: sendError(id, -32602, res.error)
    else: sendResult(id, %*{"planText": res.value.planText, "version": res.value.version, "prompt": res.value.prompt})
  of "handoff":
    let res = opHandoffPlan(rt, params{"notes"}.getStr(""))
    if not res.ok: sendError(id, -32602, res.error)
    else: sendResult(id, %*{"sessionId": res.value.sessionId, "planText": res.value.planText, "prompt": res.value.handoffPrompt})
  else:
    sendError(id, -32602, "Unknown plan action: " & action)

proc handleTasks(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.session.isNil:
    sendError(id, -32002, "No active session")
    return
  let rt = state.session.rt
  let action = params{"action"}.getStr("list").toLowerAscii()
  case action
  of "list":
    sendResult(id, %*{"tasks": opListShellTasks(rt)})
  of "run":
    let res = opStartShellTask(rt, params{"command"}.getStr(""))
    if not res.ok: sendError(id, -32602, res.error)
    else: sendResult(id, res.value)
  of "log":
    let res = opReadShellTaskLog(rt, params{"id"}.getInt(0))
    if not res.ok: sendError(id, -32602, res.error)
    else: sendResult(id, res.value)
  of "stop":
    let res = opStopShellTask(rt, params{"id"}.getInt(0))
    if not res.ok: sendError(id, -32602, res.error)
    else: sendResult(id, res.value)
  else:
    sendError(id, -32602, "Unknown tasks action: " & action)

proc handleAgentsWorktree(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.session.isNil:
    sendError(id, -32002, "No active session")
    return
  let action = params{"action"}.getStr("").toLowerAscii()
  let res = opManageAgentWorktree(state.session.rt, params{"id"}.getStr(""), action)
  if not res.ok: sendError(id, -32602, res.error)
  else: sendResult(id, res.value)

proc handleBtw(state: AcpState, id: JsonNode, params: JsonNode) =
  if state.session.isNil:
    sendError(id, -32002, "No active session")
    return
  let res = opSideQuestion(state.session.rt, params{"question"}.getStr(params{"text"}.getStr("")))
  if not res.ok: sendError(id, -32602, res.error)
  else: sendResult(id, res.value)

proc handleSearchSessions(state: AcpState, id: JsonNode, params: JsonNode) =
  var cwd = params{"cwd"}.getStr("")
  if cwd.len == 0: cwd = if state.cwd.len > 0: state.cwd else: getCurrentDir()
  let preCfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = false, loadContext = false)
  let sessionsRoot = resolveSessionsRoot(preCfg, "")
  let allWs = params{"allWorkspaces"}.getBool(true)
  let hits = searchSessions(sessionsRoot, params{"query"}.getStr(""),
    cwdFilter = (if allWs: "" else: cwd), limit = params{"limit"}.getInt(50))
  var arr = newJArray()
  for hit in hits:
    arr.add(searchHitToJson(hit))
  sendResult(id, %*{"sessions": arr})

proc handleRequest(state: AcpState, id: JsonNode, methodName: string, params: JsonNode) =
  if methodName == "initialize":
    handleInitialize(state, id, params)
    return
  if not state.initialized:
    sendError(id, -32600, "initialize must be called first")
    return
  case methodName
  of "session/new":
    handleSessionNew(state, id, params)
  of "session/resume":
    handleSessionResume(state, id, params)
  of "session/load":
    if state.version == 1: handleSessionLoad(state, id, params)
    else: sendError(id, -32601, "Method not found")
  of "session/close":
    handleSessionClose(state, id, params)
  of "session/list":
    if state.version == 2: handleSessionList(state, id, params)
    else: sendError(id, -32601, "Method not found")
  of "session/prompt":
    handlePrompt(state, id, params)
  of "session/set_config_option":
    if state.version == 2: handleSetConfigOption(state, id, params)
    else: sendError(id, -32601, "Method not found")
  of "session/cancel":
    if not state.activeAbort.isNil:
      state.activeAbort.aborted = true
    sendResult(id, newJObject())
  of "$/cancel_request":
    if not state.activeAbort.isNil:
      state.activeAbort.aborted = true
    sendResult(id, newJObject())
  of "_niya/goal":
    handleGoal(state, id, params)
  of "_niya/mode":
    handleMode(state, id, params)
  of "_niya/plan":
    handlePlan(state, id, params)
  of "_niya/tasks":
    handleTasks(state, id, params)
  of "_niya/agents":
    handleAgentsWorktree(state, id, params)
  of "_niya/btw":
    handleBtw(state, id, params)
  of "_niya/search_sessions":
    handleSearchSessions(state, id, params)
  of "authenticate", "auth/login", "auth/logout":
    sendError(id, -32601, "Authentication is not supported")
  else:
    sendError(id, -32601, "Method not found: " & methodName)

proc handleLine(state: AcpState, line: string) =
  if line.strip().len == 0:
    return
  let node = try: parseJson(line)
    except CatchableError:
      sendError(newJNull(), -32700, "Parse error")
      return
  if node.kind != JObject:
    sendError(newJNull(), -32600, "Invalid Request")
    return
  let methodName = node{"method"}.getStr("")
  let id = node{"id"}
  if methodName.len == 0:
    # A response in the main loop (permission responses are consumed elsewhere).
    return
  if id.isNil or id.kind == JNull:
    # Notifications.
    if methodName in ["session/cancel", "$/cancel_request"]:
      if not state.activeAbort.isNil:
        state.activeAbort.aborted = true
    return
  let params = if node{"params"}.isNil: newJObject() else: node{"params"}
  handleRequest(state, id, methodName, params)

proc runAcpMode*(rawArgs: seq[string]): int =
  ## Entry point for `niya --acp`; stdout is protocol-only.
  var ok = true
  let opts = parseAcpOptions(rawArgs, ok)
  if not ok:
    return 0
  let state = AcpState(opts: opts, version: 0)
  try:
    while true:
      var line: string
      if state.deferred.len > 0:
        line = state.deferred[0]
        state.deferred.delete(0)
      else:
        line = state.nextLine()
        if line.len == 0:
          break
      handleLine(state, line)
  finally:
    state.closeSession()
  0
