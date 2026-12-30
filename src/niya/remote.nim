# Terminal client for a Niya server. Never constructs a local runtime or runs tools.
import std/[asyncdispatch, base64, httpclient, json, monotimes, options, os, strutils, times, uri]
import ./[agent_events, cli_options, editor, event_json, goal, markdown, terminal_io, question_json, tui_dock, types, utf8, http_runtime]

type
  RemoteError = object of CatchableError
    status: int
  Remote = ref object
    http: AsyncHttpClient
    queuedInput: Option[EditorOutcome]
    origin, path, sessionId, turnId: string
    cursor: int
    busy, printing, jsonLines, ownsSession: bool
    dock: DockViewport
    emit: AgentEventCallback
    finalText, failure: string
    exitCode: int
    finished: bool

const Help = """Usage: niya connect <url> [--session <id>] [--token-file <file>]
                    [--cwd <server-dir>] [--no-alt-screen] [-p <prompt>] [--json]
                    [--image <local-path>]
  Connect with NIYA_HTTP_TOKEN or --token-file. Use HTTPS outside loopback.
  Without a prompt, open the remote terminal. Use --list to list saved sessions.
  --session attaches to an open session or reopens its saved history.
  -p prints the final response. --json with -p streams JSONL events.
  Supply -p, pipe stdin, or attach a local PNG/JPEG/GIF/WebP with --image.
  Remote prompts are literal. No local shell or @file expansion is performed."""

const Commands = [
  ("help", "Show remote commands"), ("status", "Show server session and workspace"),
  ("btw", "Ask a side question without changing history"),
  ("goal", "Set, inspect, pause, resume or cancel a goal"),
  ("diff", "Show session or workspace changes"), ("tree", "Inspect the conversation tree"),
  ("agents", "List remote subagents"), ("tasks", "List remote background jobs"),
  ("resources", "Inspect remote tools and skills"), ("search", "Search workspace sessions"),
  ("stats", "Show session usage"), ("cancel", "Interrupt the active turn"),
  ("followup", "Queue a follow-up"), ("model", "Change provider/model"),
  ("thinking", "Change reasoning level"), ("mode", "Set auto or yolo"),
  ("plan", "Draft a task, show, approve, enter or exit"), ("compact", "Compact history"),
  ("detach", "Leave the session running"), ("close", "Close an idle server session"),
  ("quit", "Disconnect")]

proc clean(s: string): string =
  for c in stripAnsi(replaceInvalidUtf8(s)):
    if c in {'\n', '\t'} or (c >= ' ' and c != '\x7f'): result.add(c)

proc validId(s: string): bool =
  s.len in 1..256 and s notin [".", ".."] and s.allCharsInSet(IdentChars + {'-', '.'})

proc exchange(r: Remote, path: string, body: JsonNode): Future[JsonNode] {.async.} =
  let resp = await r.http.request(r.origin & "/v1/" & path,
    httpMethod = (if body.isNil: HttpGet else: HttpPost),
    body = (if body.isNil: "" else: encodeJsonUtf8(body)))
  let raw = await resp.body
  if resp.code.int notin 200..299:
    let error = newException(RemoteError, "Server returned HTTP " & $resp.code.int & " for " & path.split('?')[0])
    error.status = resp.code.int
    raise error
  result = parseJson(raw)
  if result.kind != JObject: raise newException(IOError, "Invalid server response")

proc client(headers: HttpHeaders, origin: string): AsyncHttpClient =
  when defined(ssl):
    newAsyncHttpClient(maxRedirects = 0, headers = headers, maxBodySize = 64 * 1024 * 1024,
      sslContext = acquireThreadSslContext(origin, ""))
  else:
    newAsyncHttpClient(maxRedirects = 0, headers = headers, maxBodySize = 64 * 1024 * 1024)

proc call(r: Remote, path: string, body: JsonNode = nil): JsonNode =
  # Keep network I/O on the main dispatcher. While waiting for a response the
  # dock can still repaint, scroll and edit. Serialize submissions in input order.
  let pending = r.exchange(path, body)
  let deadline = getMonoTime() + initDuration(seconds = (if path.endsWith("/compact") or path.endsWith("/btw"): 180 else: 10))
  while not pending.finished:
    if getMonoTime() >= deadline:
      r.http.close()
      raise newException(IOError, "Server timeout during " & path.split('?')[0])
    if not r.dock.isNil and r.dock.fullScreen and not r.dock.suspended and r.queuedInput.isNone:
      r.queuedInput = r.dock.pollRemoteInput(0, r.busy)
    poll(8)
  pending.read()

proc sessionCall(r: Remote, action: string, body: JsonNode = nil): JsonNode =
  r.call(r.path & "/" & action, body)

proc display(r: Remote, s: string) =
  if not r.printing: r.dock.printAboveDock(clean(s))

proc setBusy(r: Remote, value: bool) =
  if r.busy == value: return
  r.busy = value
  r.dock.remoteWorking(value)

proc requireArray(node: JsonNode, key: string): JsonNode =
  result = node{key}
  if result.isNil or result.kind != JArray:
    raise newException(IOError, "Expected an array for " & key)

proc respondDialog(r: Remote, ev: JsonNode) =
  let id = ev{"dialogId"}.getStr
  if not validId(id): raise newException(IOError, "Invalid dialog ID")
  # A second client may have resolved the dialog while we were offline.
  var pending = false
  for current in r.sessionCall("dialogs").requireArray("dialogs"):
    if current{"dialogId"}.getStr == id: pending = true
  if not pending: return
  let questions = ev{"kind"}.getStr == "question"
  var answer = newJObject()
  if r.printing:
    # Unattended input never grants permissions.
    if questions:
      answer["answers"] = newJArray()
      for q in ev.requireArray("questions"):
        answer["answers"].add(%*{"id":q["id"], "cancelled":true})
    else: answer["decision"] = %"deny"
    stderr.writeLine("Remote interaction declined in print mode")
  else:
    r.dock.suspendDock()
    if r.dock.fullScreen: exitRawTerminalMode()
    try:
      if questions:
        var items = parseAskQuestions(ev)
        for q in items.mitems:
          q.question = clean(q.question)
          q.header = clean(q.header)
          for opt in q.options.mitems:
            opt.label = clean(opt.label)
            opt.description = clean(opt.description)
        answer["answers"] = %promptAskQuestionsInteractive(items)
      else:
        let action = parseEnum[PermissionAction](ev{"action"}.getStr, paRuleAsk)
        let decision = interactiveSecurityPrompt(action, clean(ev{"target"}.getStr),
          "Remote session " & r.sessionId & "\n" & clean(ev{"reason"}.getStr))
        answer["decision"] = %(case decision
          of pdAllow: "allow"
          of pdAllowSession: "allow_session"
          of pdDeny: "deny")
    finally:
      if r.dock.fullScreen: enterRawTerminalMode()
      r.dock.resumeDock()
  try: discard r.sessionCall("dialogs/" & id, answer)
  except RemoteError as e:
    if e.status != 404: raise
    r.display("Dialog expired or was answered by another client")

proc messageText(msg: JsonNode): string =
  if msg.isNil: return
  let content = msg{"content"}
  if content.isNil: return
  if content.kind == JString: return content.getStr
  if content.kind == JArray:
    for b in content:
      if b{"type"}.getStr == "text": result.add(b{"text"}.getStr)

proc event(r: Remote, ev: JsonNode) =
  if r.jsonLines: writeAgentJson(ev)
  let kind = ev{"type"}.getStr
  if kind == "dialog":
    r.respondDialog(ev)
    return
  if kind == "agent_start":
    r.setBusy(true)
    r.failure = ""
    r.finalText = ""
  if kind == "message_end" and ev{"message","role"}.getStr == "assistant":
    r.finalText = messageText(ev["message"])
  if kind == "error": r.failure = clean(ev{"message"}.getStr)
  if kind == "agent_end":
    r.finished = true
    r.exitCode = ev{"exitCode"}.getInt(1)
    if r.exitCode != 0: r.failure = clean(ev{"errorMessage"}.getStr(r.failure))
    r.setBusy(false)
  if r.printing: return
  case kind
  of "agent_start": r.emit(AgentEvent(kind: aekRunStart))
  of "turn_start": r.emit(AgentEvent(kind: aekTurnStart, modelId: ev{"model"}.getStr))
  of "text_delta":
    r.emit(AgentEvent(kind: aekStream, streamEvent: StreamEvent(kind: sekTextDelta,
      textDelta: clean(ev{"delta"}.getStr))))
  of "thinking_delta":
    r.emit(AgentEvent(kind: aekStream, streamEvent: StreamEvent(kind: sekThinkingDelta,
      thinkingDelta: clean(ev{"delta"}.getStr))))
  of "tool_execution_start":
    r.emit(AgentEvent(kind: aekToolStart, toolName: clean(ev{"toolName"}.getStr),
      toolCallId: ev{"toolCallId"}.getStr, toolArgs: ev{"args"}))
  of "tool_execution_update":
    r.emit(AgentEvent(kind: aekToolUpdate, updateToolCallId: ev{"toolCallId"}.getStr,
      updateToolName: ev{"toolName"}.getStr, partialOutput: messageText(ev{"partialResult"})))
  of "queue_update":
    r.dock.remoteStatus.queuedMessages.setLen(0)
    for key in ["steering", "followUp"]:
      if ev.hasKey(key) and ev[key].kind == JArray:
        for item in ev[key]:
          r.dock.remoteStatus.queuedMessages.add(clean(item.getStr))
    r.dock.redrawDock()
  of "tool_execution_end":
    r.emit(AgentEvent(kind: aekToolEnd, endToolName: clean(ev{"toolName"}.getStr),
      endToolCallId: ev{"toolCallId"}.getStr, toolOutput: ToolOutput(
        content: @[textBlock(clean(ev{"output"}.getStr))], isError: ev{"isError"}.getBool,
        diff: clean(ev{"diff"}.getStr))))
  of "turn_end": r.emit(AgentEvent(kind: aekTurnEnd))
  of "agent_end":
    let reason = parseEnum[StopReason](ev{"stopReason"}.getStr, srError)
    r.emit(AgentEvent(kind: aekRunEnd, finalMessage: AgentMessage(role: mrAssistant,
      stopReason: reason), totalTurns: ev{"turns"}.getInt))
    if reason in {srAborted, srError}: r.display(r.failure)
  of "error": r.display(r.failure)
  of "notice": r.display(ev{"text"}.getStr)
  of "message_end":
    if ev{"message","role"}.getStr == "user":
      let text = clean(messageText(ev["message"]))
      r.dock.beginUserTurn(text, terminalSize().cols)
      r.emit(AgentEvent(kind: aekMessage, observedMessage: newUserMessage(text),
        observedEntryId: ev{"entryId"}.getStr))
  else: discard

proc restore(r: Remote, snap: JsonNode) =
  r.cursor = snap["eventId"].getInt()
  let desc = snap["session"]
  r.setBusy(desc{"busy"}.getBool)
  if not r.printing:
    let vp = r.dock
    vp.remoteStatus = EditorStatusInfo(cwd: clean(desc{"cwd"}.getStr),
      sessionName: r.sessionId, modelLabel: clean(desc{"model"}.getStr),
      modeLabel: "remote " & clean(desc{"securityMode"}.getStr),
      thinkingLabel: clean(desc{"thinkingLevel"}.getStr))
    r.emit = makeInteractiveEventPrinter(false, if vp.fullScreen: vp else: nil)
    vp.restoreRemoteMessages(snap.requireArray("messages"))
    r.display("Niya · Remote · " & r.sessionId & " · /help")
    let draft = snap{"draft","text"}.getStr
    if draft.len > 0: r.event(%*{"type":"text_delta", "delta":draft})
  for dialog in snap.requireArray("dialogs"): r.respondDialog(dialog)

proc updates(r: Remote): bool =
  var page: JsonNode
  for attempt in 0..2:
    try:
      page = r.sessionCall("updates?after=" & $r.cursor)
      break
    except RemoteError: raise
    except CatchableError:
      let headers = r.http.headers
      r.http.close()
      if attempt == 2: raise
      r.http = client(headers, r.origin)
      sleep(100 * (attempt + 1))
  if page{"resync"}.getBool:
    let snap = r.sessionCall("snapshot")
    if r.printing:
      if snap{"turnId"}.getStr != r.turnId:
        raise newException(IOError, "Remote turn changed. Inspect session " & r.sessionId)
      if r.jsonLines:
        writeAgentJson(%*{"type":"resync_required", "reason":"history_truncated"})
        writeAgentJson(snap)
      # The snapshot may cover message_end but precede agent_end. Once
      # restore advances the cursor, the completed message won't be replayed.
      let messages = snap.requireArray("messages")
      if messages.len > 0 and messages[messages.len - 1]{"role"}.getStr == "assistant":
        r.finalText = messageText(messages[messages.len - 1])
      if snap{"lastRun","turnId"}.getStr == r.turnId:
        r.event(snap["lastRun"])
        return false
      if not snap{"session","busy"}.getBool:
        raise newException(IOError, "Remote turn ended without a result")
    r.restore(snap)
    return false
  for ev in page.requireArray("events"):
    if ev.kind != JObject: raise newException(IOError, "Invalid remote event")
    r.event(ev)
    inc r.cursor
    if r.printing and r.finished: return false
  if r.cursor != page["cursor"].getInt: raise newException(IOError, "Inconsistent event cursor")
  result = r.cursor < page["latest"].getInt
  if not result:
    r.setBusy(page["busy"].getBool)
    if r.printing and not r.busy and not r.finished:
      raise newException(IOError, if r.failure.len > 0: r.failure else: "Remote turn ended without a result")

proc submit(r: Remote, text: string, images: JsonNode = nil) =
  let request = %*{"text":text}
  if not images.isNil: request["images"] = images
  let accepted = r.sessionCall("prompt", request)
  r.turnId = accepted["turnId"].getStr
  if r.printing: r.cursor = accepted["eventId"].getInt
  r.finished = false
  r.setBusy(true)

proc command(r: Remote, text: string): bool =
  let parts = text.splitWhitespace(maxsplit = 1)
  if parts.len == 0: return
  let arg = if parts.len > 1: parts[1] else: ""
  case parts[0]
  of "/quit", "/exit", "/detach": return true
  of "/close":
    if r.busy: r.display("Cancel the running turn before closing")
    else:
      discard r.sessionCall("close", newJObject())
      r.ownsSession = false
      return true
  of "/help":
    for (name, desc) in Commands: r.display("/" & name & "  " & desc)
  of "/status":
    r.display("Session " & r.sessionId & " · " & r.dock.remoteStatus.cwd & " · " &
      r.dock.remoteStatus.modelLabel & " · " & r.dock.remoteStatus.modeLabel)
  of "/stats":
    let stats = r.sessionCall("stats")
    let tokens = stats["tokens"]
    r.display($stats["totalMessages"].getInt & " messages · " & $stats["toolCalls"].getInt &
      " tool calls · " & $tokens["input"].getInt & " input · " & $tokens["output"].getInt &
      " output · $" & formatFloat(stats["cost"].getFloat, ffDecimal, 4))
  of "/btw":
    let reply = r.sessionCall("btw", %*{"question":arg})
    r.dock.printAboveDock(renderMarkdown(clean(reply{"text"}.getStr), max(20, terminalSize().cols - 4)))
  of "/tree", "/agents", "/resources", "/tasks":
    if r.busy and parts[0] == "/tasks":
      r.display("Task list is available after the current turn")
    else: r.display(r.sessionCall(parts[0][1..^1]).pretty())
  of "/goal":
    var response: JsonNode
    case arg
    of "", "status": response = r.sessionCall("goal")
    of "pause", "resume", "cancel": response = r.sessionCall("goal/" & arg, newJObject())
    else:
      let parsed = parseGoalArgs(arg)
      if parsed.error.len > 0 or parsed.goal.len == 0:
        r.display(if parsed.error.len > 0: parsed.error else: "Goal description required")
        return
      response = r.sessionCall("goal", %*{"goal":parsed.goal, "verifyCommand":parsed.verifyCommand,
        "maxCycles":parsed.maxCycles, "maxCostUsd":parsed.maxCostUsd})
      r.submit(goalKickoffPrompt(parsed.goal))
    let state = response{"goal"}
    if state.isNil or state.kind == JNull: r.display("No active goal")
    else:
      r.display("Goal · " & state{"status"}.getStr & " · " & $state{"cyclesDone"}.getInt &
        "/" & $state{"maxCycles"}.getInt & " cycles · " & state{"goal"}.getStr)
  of "/diff":
    let scope = if arg == "workspace": "workspace" else: "session"
    r.display(r.sessionCall("diff?scope=" & scope).pretty())
  of "/search":
    let data = r.call("sessions/search?all=false&cwd=" & encodeUrl(r.dock.remoteStatus.cwd) &
      "&q=" & encodeUrl(arg))
    for hit in data["sessions"]:
      r.display(hit{"sessionId"}.getStr & "  " & hit{"displayName"}.getStr)
  of "/cancel":
    if r.busy: discard r.sessionCall("cancel", newJObject())
  of "/followup":
    discard r.sessionCall("followup", %*{"text":arg})
    r.display("Follow-up queued")
  of "/mode", "/model", "/thinking":
    let action = parts[0][1..^1]
    let body = newJObject()
    body[if action == "thinking": "level" else: action] = %arg
    discard r.sessionCall(action, body)
    r.restore(r.sessionCall("snapshot"))
  of "/plan":
    case arg
    of "", "status", "show":
      let plan = r.sessionCall("plan")["plan"]
      r.display("Plan · " & plan{"status"}.getStr)
      let draft = plan{"draftText"}.getStr
      if draft.len > 0:
        r.dock.printAboveDock(renderMarkdown(clean(draft), max(20, terminalSize().cols - 4)))
    of "approve":
      let reply = r.sessionCall("plan/approve", newJObject())
      r.submit(reply["prompt"].getStr)
    of "exit", "off":
      discard r.sessionCall("plan/exit", newJObject())
      r.display("Exited Plan Mode")
    else:
      discard r.sessionCall("plan/enter", newJObject())
      r.display("Read-only Plan Mode · /plan approve to execute")
      if arg notin ["enter", "on"]: r.submit(arg)
  of "/compact":
    discard r.sessionCall("compact", newJObject())
    r.display("Compaction requested")
  else:
    if text.startsWith("/") or text.startsWith("!"):
      r.display("Unsupported remote command. Use /help")
    elif r.busy:
      try:
        discard r.sessionCall("steer", %*{"text":text})
        r.display("Steering queued")
      except RemoteError as e:
        # Only a definitive not-running response permits a new submission.
        if e.status != 409: raise
        r.submit(text)
    else: r.submit(text)

proc interact(r: Remote): int =
  var next = getMonoTime()
  while not remoteExitRequested():
    if remoteAbortRequested() and r.busy:
      discard r.sessionCall("cancel", newJObject())
    if getMonoTime() >= next:
      let more = r.updates()
      next = getMonoTime() + initDuration(milliseconds = (if more: 0 elif r.busy: 45 else: 500))
    let input = if r.queuedInput.isSome:
        let queued = r.queuedInput
        r.queuedInput = none(EditorOutcome)
        queued
      elif r.dock.fullScreen: r.dock.pollRemoteInput(16, r.busy)
      elif r.busy:
        sleep(40)
        none(EditorOutcome)
      else: some(r.dock.ed.readPromptInteractive(r.dock.remoteStatus))
    if input.isNone: continue
    case input.get.kind
    of eokEof: break
    of eokCancel:
      if not r.busy: break
      discard r.sessionCall("cancel", newJObject())
    of eokSubmit:
      let text = input.get.text.strip()
      try:
        if r.command(text): break
      except RemoteError as e:
        r.display(e.msg)
        if e.status == 409: r.dock.ed.setText(text)
      next = getMonoTime()
  0

proc runConnect*(args: seq[string]): int =
  if args.len == 0 or args[0] in ["-h", "--help"]:
    echo Help
    return 0
  let origin = args[0].strip(leading = false, chars = {'/'})
  let url = parseUri(origin)
  if url.hostname.len == 0 or url.path.len > 0 or url.query.len > 0 or url.anchor.len > 0 or
      url.username.len > 0 or url.password.len > 0 or origin.contains({'\r','\n','\t',' ','\\'}) or
      (url.scheme != "https" and not (url.scheme == "http" and url.hostname in ["127.0.0.1","localhost","::1"])):
    raise newException(CliArgumentError, "Use an HTTPS origin or loopback HTTP without credentials or path")
  var token = getEnv("NIYA_HTTP_TOKEN").strip()
  var prompt, cwd, sid = ""
  var imagePaths: seq[string]
  var list, asJson, inline = false
  var i = 1
  while i < args.len:
    case args[i]
    of "--session": sid = optionValue(args, i)
    of "--cwd": cwd = optionValue(args, i)
    of "--token-file": token = readFile(optionValue(args, i)).strip()
    of "-p", "--print":
      inc i
      if i >= args.len or args[i].len == 0:
        raise newException(CliArgumentError, "Missing remote prompt")
      prompt = args[i]
    of "--image": imagePaths.add(optionValue(args, i))
    of "--list": list = true
    of "--json": asJson = true
    of "--no-alt-screen": inline = true
    else: raise newException(CliArgumentError, "Unknown connect option")
    inc i
  if token.len == 0 or token.contains({'\r','\n'}):
    raise newException(CliArgumentError, "Set NIYA_HTTP_TOKEN or --token-file")
  if sid.len > 0 and not validId(sid): raise newException(CliArgumentError, "Invalid session ID")
  if list and (prompt.len > 0 or sid.len > 0 or imagePaths.len > 0):
    raise newException(CliArgumentError, "--list cannot submit a prompt or attach a session")
  if not list and prompt.len == 0 and imagePaths.len == 0 and not isStdinTty():
    prompt = stdin.readAll()
  if not list and prompt.strip().len == 0 and imagePaths.len == 0 and (asJson or not isInteractiveTerminal()):
    raise newException(CliArgumentError, "Use -p <prompt> for noninteractive sessions")
  let images = newJArray()
  var bytes = 0'i64
  for path in imagePaths:
    let mime = detectPromptImageMime(path)
    if mime.len == 0 or not fileExists(path):
      raise newException(CliArgumentError, "Expected a PNG, JPEG, GIF or WebP image")
    let file = open(path)
    defer: file.close()
    let size = file.getFileSize()
    if size <= 0 or size > 6 * 1024 * 1024 - bytes:
      raise newException(CliArgumentError, "Remote image payload exceeds the HTTP limit")
    var data = newString(size.int)
    if file.readChars(data) != data.len or not file.endOfFile():
      raise newException(IOError, "Image changed while reading")
    bytes += size
    images.add(%*{"mimeType":mime, "data":base64.encode(data)})
  if encodeJsonUtf8(%*{"text":prompt,"images":images}).len > 8 * 1024 * 1024:
    raise newException(CliArgumentError, "Remote prompt exceeds the 8 MiB HTTP limit")
  let headers = newHttpHeaders({"Authorization":"Bearer " & token, "Content-Type":"application/json"})
  let r = Remote(http: client(headers, origin), origin: origin, printing: prompt.len > 0 or images.len > 0, jsonLines: asJson)
  defer: r.http.close()
  try:
    let caps = r.call("capabilities")
    if caps{"protocolVersion"}.getInt != 1 or caps{"features"}.isNil or caps{"features"}.kind != JArray or
        not caps["features"].elems.contains(%"updates"):
      raise newException(IOError, "Server lacks cursor updates. Upgrade niya serve")
    if list:
      writeAgentJson(r.call("sessions/history" & (if cwd.len > 0: "?cwd=" & encodeUrl(cwd) else: "")))
      return 0
    var snap: JsonNode
    if sid.len > 0:
      r.path = "sessions/" & sid
      let filter = if cwd.len > 0: "?cwd=" & encodeUrl(cwd) else: ""
      try: snap = r.sessionCall("snapshot" & filter)
      except RemoteError as e:
        if e.status != 404: raise
    if snap.isNil:
      var body = newJObject()
      if sid.len > 0: body["sessionId"] = %sid
      if cwd.len > 0: body["cwd"] = %cwd
      let created = r.call("sessions", body)
      sid = created{"sessionId"}.getStr
      if not validId(sid): raise newException(IOError, "Invalid session ID from server")
      r.path = "sessions/" & sid
      let createdInstance = created{"instanceId"}.getStr
      if not validId(createdInstance): raise newException(IOError, "Missing session instance ID")
      r.http.headers["X-Niya-Instance"] = createdInstance
      r.http.headers["X-Niya-Idle-Only"] = "1"
      r.ownsSession = true
    r.sessionId = sid
    defer:
      if r.printing and r.ownsSession and not r.busy:
        for attempt in 0..5:
          try:
            discard r.sessionCall("close", newJObject())
            break
          except RemoteError as e:
            if e.status == 409 and attempt < 5:
              sleep(40)
              continue
            stderr.writeLine("Session remains open: " & sid)
            break
          except CatchableError:
            stderr.writeLine("Could not confirm close: " & sid)
            break
    if snap.isNil: snap = r.sessionCall("snapshot")
    let instance = snap{"session","instanceId"}.getStr
    if not validId(instance): raise newException(IOError, "Missing session instance ID")
    r.http.headers["X-Niya-Instance"] = instance
    r.http.headers["X-Niya-Idle-Only"] = "1"
    if r.printing and snap{"session","busy"}.getBool:
      raise newException(IOError, "Session is busy")
    var commands: seq[SlashCommandDef]
    for (name, desc) in Commands:
      commands.add(SlashCommandDef(name: name, description: desc, source: "builtin"))
    r.dock = startRemoteDock(newInputEditor(commands = commands), EditorStatusInfo(),
      not r.printing and not inline and supportsFullScreen())
    defer: r.dock.endRemoteDock()
    if r.printing:
      r.submit(prompt, images)
      while not r.finished:
        if remoteExitRequested() or remoteAbortRequested():
          discard r.sessionCall("cancel", newJObject())
          if remoteExitRequested(): return 130
        if not r.updates() and not r.finished: sleep(45)
      if not asJson and r.finalText.len > 0: echo clean(r.finalText)
      if r.exitCode != 0: stderr.writeLine(r.failure)
      return r.exitCode
    stderr.writeLine("Remote session " & sid)
    r.restore(snap)
    return r.interact()
  except CatchableError as e:
    stderr.writeLine("Connection failed: " & clean(e.msg))
    if r.sessionId.len > 0: stderr.writeLine("Session: " & r.sessionId)
    return 1
