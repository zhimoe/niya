# Headless JSONL RPC mode (`niya --mode rpc`) compatible with Pi's stdin/stdout embedding protocol.

import std/[atomics, deques, json, options, os, strutils]
import ./[types, config, trust, tools, skills, session, agent, event_json, state_json, rewind,
          utf8, taint, session_ops, turn_runner, shell_tasks, browser]

type
  RpcInputKind = enum
    rikLine
    rikEof

  RpcInput = object
    case kind: RpcInputKind
    of rikLine: line: string
    of rikEof: discard

  RpcInputBox = object
    ch: Channel[RpcInput]
    refs: Atomic[int]

  RpcCommand = object
    kind: string
    id: JsonNode
    payload: JsonNode

proc releaseInputBox(box: ptr RpcInputBox) {.gcsafe.} =
  if not box.isNil and box.refs.fetchSub(1, moAcquireRelease) == 1:
    while true:
      let (ok, _) = box.ch.tryRecv()
      if not ok:
        break
    box.ch.close()
    deallocShared(box)

proc readRpcInput(box: ptr RpcInputBox) {.thread.} =
  # The reader only transfers lines. The agent thread owns JSON parsing, state changes, and stdout.
  try:
    var line = ""
    while stdin.readLine(line):
      if line.len > 0:
        box.ch.send(RpcInput(kind: rikLine, line: line))
  except IOError:
    discard
  finally:
    box.ch.send(RpcInput(kind: rikEof))
    releaseInputBox(box)

proc writeRpcLine(node: JsonNode) =
  stdout.writeLine(encodeJsonUtf8(node))
  stdout.flushFile()

proc rpcOk(reqId: JsonNode, command: string, data: JsonNode = nil): JsonNode =
  result = %*{
    "type": "response",
    "command": command,
    "success": true
  }
  if not reqId.isNil and reqId.kind != JNull:
    result["id"] = reqId
  if not data.isNil:
    result["data"] = data

proc rpcErr(reqId: JsonNode, command: string, message: string): JsonNode =
  result = %*{
    "type": "response",
    "command": command,
    "success": false,
    "error": message
  }
  if not reqId.isNil and reqId.kind != JNull:
    result["id"] = reqId


proc runRpcMode*(rt: AgentRuntime): int =
  ## Dispatch JSONL commands and poll prompt controls while the model or a dialog is waiting.
  let createdShellTasks = rt.shellTasks.isNil
  if createdShellTasks:
    rt.shellTasks = newShellTaskManager(shellTaskStoreDir(rt.cfg.agentDir, rt.cfg.cwd))
    if not rt.noTools:
      rt.toolRegistry.enableShellTaskParameters()
  defer:
    if createdShellTasks and not rt.shellTasks.isNil:
      rt.shellTasks.close()
      rt.shellTasks = nil
  let inputBox = cast[ptr RpcInputBox](allocShared0(sizeof(RpcInputBox)))
  inputBox.ch.open(64)
  inputBox.refs.store(2, moRelease)
  var reader: Thread[ptr RpcInputBox]
  var inputClosed = false
  createThread(reader, readRpcInput, inputBox)
  defer:
    if inputClosed:
      joinThread(reader)
    releaseInputBox(inputBox)
  var deferred = initDeque[RpcCommand]()
  var currentAbort: AbortFlag = nil
  var compacting = false
  var compactAbortRequested = false
  var bashRunning = false
  var bashAbortRequested = false
  var abortRequests: seq[JsonNode] = @[]
  let emitAgentEventJson = makeJsonEventPrinter()

  proc decodeCommand(message: RpcInput): Option[RpcCommand] =
    if message.kind == rikEof:
      inputClosed = true
      return none(RpcCommand)
    let trimmed = message.line.strip()
    if trimmed.len == 0:
      return none(RpcCommand)

    let cmdNode = try: parseJson(trimmed) except CatchableError as e:
      writeRpcLine(rpcErr(nil, "parse", "Invalid JSON command: " & e.msg))
      return none(RpcCommand)

    if cmdNode.kind != JObject:
      writeRpcLine(rpcErr(nil, "parse", "RPC command must be a JSON object"))
      return none(RpcCommand)

    let reqId = cmdNode{"id"}
    let cmdType = cmdNode{"type"}.getStr("")
    if cmdType.len == 0:
      writeRpcLine(rpcErr(reqId, "unknown", "Missing `type` field on RPC command"))
      return none(RpcCommand)
    some(RpcCommand(kind: cmdType, id: reqId, payload: cmdNode))

  proc handlePromptControl(cmd: RpcCommand): bool =
    let active = not currentAbort.isNil or compacting
    case cmd.kind
    of "get_state":
      writeRpcLine(rpcOk(cmd.id, cmd.kind, buildRpcStateJson(rt, isStreaming = active and not compacting,
        isCompacting = compacting)))
    of "prompt", "steer", "follow_up":
      if cmd.kind == "prompt" and not active:
        return false
      let behavior = case cmd.kind
        of "steer": "steer"
        of "follow_up": "followUp"
        else: cmd.payload{"streamingBehavior"}.getStr("")
      if behavior notin ["steer", "followUp"]:
        writeRpcLine(rpcErr(cmd.id, cmd.kind, "A prompt is running. Use streamingBehavior steer or followUp."))
      else:
        let prompt = readPrompt(cmd.payload)
        if prompt.text.strip().len == 0 and prompt.images.len == 0:
          writeRpcLine(rpcErr(cmd.id, cmd.kind, "Provide a message or image"))
        else:
          if behavior == "steer":
            rt.enqueueSteering(prompt)
          else:
            rt.enqueueFollowUp(prompt)
          writeRpcLine(rpcOk(cmd.id, cmd.kind, %*{ "disposition": "queued" }))
          rt.emitQueueUpdate(emitAgentEventJson)
    of "clear_queue":
      let cleared = rt.clearQueuedPrompts()
      var steering = newJArray()
      for text in cleared.steering: steering.add(%text)
      var followUp = newJArray()
      for text in cleared.followUp: followUp.add(%text)
      writeRpcLine(rpcOk(cmd.id, cmd.kind, %*{ "steering": steering, "followUp": followUp }))
      rt.emitQueueUpdate(emitAgentEventJson)
    of "abort":
      if active:
        if not currentAbort.isNil:
          currentAbort.aborted = true
        if compacting:
          compactAbortRequested = true
        abortRequests.add(cmd.id)
      else:
        writeRpcLine(rpcOk(cmd.id, cmd.kind))
    of "abort_retry":
      if not currentAbort.isNil and currentAbort.retrying:
        currentAbort.aborted = true
      elif compacting:
        compactAbortRequested = true
      writeRpcLine(rpcOk(cmd.id, cmd.kind))
    of "abort_bash":
      if bashRunning:
        bashAbortRequested = true
      writeRpcLine(rpcOk(cmd.id, cmd.kind))
    of "set_steering_mode", "set_follow_up_mode":
      let mode = cmd.payload{"mode"}.getStr("")
      if mode notin [$qmOneAtATime, $qmAll]:
        writeRpcLine(rpcErr(cmd.id, cmd.kind, "Queue mode must be all or one-at-a-time"))
      else:
        let selected = if mode == $qmAll: qmAll else: qmOneAtATime
        if cmd.kind == "set_steering_mode": rt.setSteeringMode(selected)
        else: rt.setFollowUpMode(selected)
        writeRpcLine(rpcOk(cmd.id, cmd.kind))
    of "extension_ui_response":
      discard
    else:
      return false
    true

  proc drainActiveInput(): bool =
    while not inputClosed:
      let (available, message) = inputBox.ch.tryRecv()
      if not available:
        break
      let parsed = decodeCommand(message)
      if parsed.isSome and not handlePromptControl(parsed.get):
        deferred.addLast(parsed.get)
    false

  proc askOverRpc(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
    for q in questions:
      let reqUuid = "rpc_ui_" & genShortId()
      var opts = newJArray()
      var optionItems = newJArray()
      for opt in q.options:
        opts.add(%opt.label)
        optionItems.add(%*{"label": opt.label, "description": opt.description})
      writeRpcLine(%*{
        "type": "extension_ui_request",
        "id": reqUuid,
        "method": (if q.multiSelect: "multiselect" else: "select"),
        "title": q.question,
        "header": q.header,
        "multiSelect": q.multiSelect,
        "allowOther": q.allowOther,
        "options": opts,
        "optionItems": optionItems
      })
      var answer = AskQuestionAnswer(id: q.id, question: q.question, cancelled: true)
      while not inputClosed and (currentAbort.isNil or not currentAbort.aborted):
        let parsed = decodeCommand(inputBox.ch.recv())
        if parsed.isNone:
          continue
        let cmd = parsed.get
        if cmd.kind == "extension_ui_response" and cmd.id.getStr("") == reqUuid:
          answer.cancelled = cmd.payload{"cancelled"}.getBool(false)
          if not answer.cancelled:
            let valsNode = cmd.payload{"values"}
            if not valsNode.isNil and valsNode.kind == JArray:
              for v in valsNode.items:
                if v.kind == JString and v.getStr().len > 0:
                  answer.selected.add(v.getStr())
            let value = cmd.payload{"value"}.getStr("")
            if value.len > 0:
              if answer.selected.len == 0:
                answer.selected = @[value]
              answer.customText = value
            let custom = cmd.payload{"customText"}.getStr("")
            if custom.len > 0:
              answer.customText = custom
          break
        if not handlePromptControl(cmd):
          deferred.addLast(cmd)
      result.add(answer)
      if answer.cancelled:
        break

  proc askPermissionOverRpc(action: PermissionAction, target, reason: string): PermissionDecision =
    let reqUuid = "rpc_perm_" & genShortId()
    writeRpcLine(%*{
      "type": "extension_ui_request",
      "id": reqUuid,
      "method": "confirm_permission",
      "title": reason,
      "action": $action,
      "target": target,
      "options": ["allow", "allow_session", "deny"]
    })
    while not inputClosed and (currentAbort.isNil or not currentAbort.aborted):
      let parsed = decodeCommand(inputBox.ch.recv())
      if parsed.isNone:
        continue
      let cmd = parsed.get
      if cmd.kind == "extension_ui_response" and cmd.id.getStr("") == reqUuid:
        if cmd.payload{"cancelled"}.getBool(false):
          return pdDeny
        let raw = cmd.payload{"value"}.getStr(cmd.payload{"decision"}.getStr("deny")).toLowerAscii()
        return case raw
          of "allow", "allow_once": pdAllow
          of "allow_session", "allow_always": pdAllowSession
          else: pdDeny
      if not handlePromptControl(cmd):
        deferred.addLast(cmd)
    pdDeny

  let originalAsk = rt.askQuestion
  let originalSecPrompt = if not rt.security.isNil: rt.security.prompt else: nil

  while deferred.len > 0 or not inputClosed:
    let parsed = if deferred.len > 0: some(deferred.popFirst()) else: decodeCommand(inputBox.ch.recv())
    if parsed.isNone:
      continue
    let command = parsed.get
    if handlePromptControl(command):
      continue
    let reqId = command.id
    let cmdType = command.kind
    let cmdNode = command.payload

    case cmdType
    of "prompt":
      let prompt = readPrompt(cmdNode)
      if prompt.text.strip().len == 0 and prompt.images.len == 0:
        writeRpcLine(rpcErr(reqId, cmdType, "Provide a message or image"))
        continue
      currentAbort = newAbortFlag()
      writeRpcLine(rpcOk(reqId, cmdType, %*{ "disposition": "started" }))
      let runner = startTurn(
        rt,
        prompt.text,
        extraImages = prompt.images,
        abort = currentAbort,
        bridgeAsk = true,
        bridgePermission = true
      )
      defer:
        currentAbort.aborted = true
        let outcome = runner.waitAndClose()
        if outcome.error.len > 0:
          writeRpcLine(%*{"type": "agent_end", "messages": [], "willRetry": false, "error": outcome.error})
        currentAbort = nil
        compacting = false
      while true:
        let evs = runner.drainEvents()
        for ev in evs:
          if ev.kind == aekCompactionStart: compacting = true
          elif ev.kind == aekCompaction: compacting = false
          emitAgentEventJson(ev)
        let modal = runner.takeInteraction()
        if not modal.isNil:
          if modal.kind == tikAskQuestion:
            let ans = if originalAsk.isNil: askOverRpc(modal.questions)
              else: originalAsk(modal.questions)
            runner.replyAsk(modal, ans)
          elif modal.kind == tikPermission:
            let dec = if originalSecPrompt.isNil: askPermissionOverRpc(modal.action, modal.target, modal.reason)
              else: originalSecPrompt(modal.action, modal.target, modal.reason)
            runner.replyPermission(modal, dec)
        discard drainActiveInput()
        if runner.isFinished():
          for ev in runner.drainEvents():
            if ev.kind == aekCompactionStart: compacting = true
            elif ev.kind == aekCompaction: compacting = false
            emitAgentEventJson(ev)
          break
        if evs.len == 0:
          sleep(5)
      for id in abortRequests:
        writeRpcLine(rpcOk(id, "abort"))
      abortRequests.setLen(0)

    of "set_model":
      let prov = cmdNode{"provider"}.getStr("")
      let mid = cmdNode{"modelId"}.getStr("")
      let res = opSetModel(rt, prov, mid)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, "set_model", res.error))
      else:
        writeRpcLine(rpcOk(reqId, "set_model", modelToRpcJson(res.value)))

    of "get_available_models":
      writeRpcLine(rpcOk(reqId, "get_available_models", %*{ "models": opListModelsJson(rt) }))

    of "cycle_model":
      let res = opCycleModel(rt)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      elif res.value.isNone:
        writeRpcLine(rpcOk(reqId, cmdType, newJNull()))
      else:
        let chosen = res.value.get
        writeRpcLine(rpcOk(reqId, cmdType, %*{
          "model": modelToRpcJson(chosen.model),
          "thinkingLevel": $chosen.thinkingLevel,
          "isScoped": false
        }))

    of "set_thinking_level":
      discard opSetThinkingLevel(rt, cmdNode{"level"}.getStr("medium"))
      writeRpcLine(rpcOk(reqId, "set_thinking_level"))

    of "cycle_thinking_level":
      let res = opCycleThinkingLevel(rt)
      if res.ok and res.value.isSome:
        writeRpcLine(rpcOk(reqId, "cycle_thinking_level", %*{ "level": $res.value.get }))
      else:
        writeRpcLine(rpcOk(reqId, "cycle_thinking_level", newJNull()))

    of "get_available_thinking_levels":
      var lArr = newJArray()
      for lv in opAvailableThinkingLevels(rt):
        lArr.add(%($lv))
      writeRpcLine(rpcOk(reqId, "get_available_thinking_levels", %*{ "levels": lArr }))

    of "compact":
      let compactFlag = newAbortFlag()
      compacting = true
      compactAbortRequested = false
      compactFlag.onIdle = proc(): bool =
        discard drainActiveInput()
        compactAbortRequested
      defer:
        compactFlag.onIdle = nil
        compacting = false
        compactAbortRequested = false
      let instructions = cmdNode{"customInstructions"}.getStr("")
      let res = opCompactSession(rt, customInstructions = instructions,
        onEvent = emitAgentEventJson, abort = compactFlag)
      for id in abortRequests: writeRpcLine(rpcOk(id, "abort"))
      abortRequests.setLen(0)
      if res.ok:
        writeRpcLine(rpcOk(reqId, "compact", res.value))
      else:
        writeRpcLine(rpcErr(reqId, "compact", res.error))

    of "set_auto_compaction":
      rt.cfg.settings.compaction.enabled = cmdNode{"enabled"}.getBool(true)
      writeRpcLine(rpcOk(reqId, "set_auto_compaction"))

    of "set_auto_retry":
      rt.cfg.settings.retry.enabled = cmdNode{"enabled"}.getBool(true)
      writeRpcLine(rpcOk(reqId, "set_auto_retry"))

    of "get_goal":
      writeRpcLine(rpcOk(reqId, "get_goal", opGetGoal(rt)))

    of "set_goal":
      let text = cmdNode{"goal"}.getStr(cmdNode{"text"}.getStr(""))
      let res = opSetGoalJson(rt, cmdNode)
      if not res.ok:
        let msg = if text.strip().len == 0: "Missing `goal`" else: res.error
        writeRpcLine(rpcErr(reqId, "set_goal", msg))
      else:
        writeRpcLine(rpcOk(reqId, "set_goal", res.value))

    of "cancel_goal", "pause_goal", "resume_goal":
      let action = case cmdType
        of "cancel_goal": "cancel"
        of "pause_goal": "pause"
        else: "resume"
      let res = opUpdateGoal(rt, action)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, res.value))

    of "bash":
      let cmdStr = cmdNode{"command"}.getStr("")
      let excludeCtx = cmdNode{"excludeFromContext"}.getBool(false)
      if cmdStr.strip().len == 0:
        writeRpcLine(rpcErr(reqId, "bash", "Missing `command`"))
      else:
        let bashFlag = newAbortFlag()
        bashRunning = true
        bashAbortRequested = false
        bashFlag.onIdle = proc(): bool =
          discard drainActiveInput()
          bashAbortRequested
        defer:
          bashFlag.onIdle = nil
          bashRunning = false
          bashAbortRequested = false
        try:
          let res = runUserShell(cmdStr, rt.cfg.cwd, rt.cfg.settings, rt.security, bashFlag,
            onOutput = proc(delta: string) =
              let update = %*{"type": "bash_execution_update", "delta": delta}
              if not reqId.isNil and reqId.kind != JNull:
                update["id"] = reqId
              writeRpcLine(update))
          let trunc = truncateHead(res.output.replace("\r\n", "\n"))
          if not excludeCtx:
            let shellText = "<user_shell command=\"" & cmdStr & "\" exit_code=\"" & $res.exitCode & "\">\n" &
              redactToolText(trunc.content, rt.cfg.settings.safety) & "\n</user_shell>"
            discard rt.session.appendMessage(newUserMessage(
              if rt.cfg.settings.safety.taintData: taintUntrusted("shell:user", shellText)
              else: shellText
            ))
          let data = %*{"output": trunc.content, "exitCode": (if res.aborted: newJNull() else: %res.exitCode),
            "cancelled": res.aborted, "truncated": trunc.truncated}
          if trunc.truncated:
            let spillDir = if not rt.security.isNil: rt.security.sandboxTempDir else: ""
            let path = saveFullOutputTemp("bash", res.output, tempDir = spillDir)
            if path.len > 0: data["fullOutputPath"] = %path
            else: data["fullOutputError"] = %"Unable to save the full Bash output"
          writeRpcLine(rpcOk(reqId, "bash", data))
        except CatchableError as e:
          writeRpcLine(rpcErr(reqId, "bash", e.msg))

    of "new_session":
      let parentSess = cmdNode{"parentSession"}.getStr("")
      let res = opNewSession(rt, parentSess)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, "new_session", res.error))
      else:
        writeRpcLine(rpcOk(reqId, "new_session", %*{ "cancelled": false, "sessionId": res.value }))

    of "switch_session":
      let spath = cmdNode{"sessionPath"}.getStr("")
      let res = opSwitchSession(rt, spath)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        for diagnostic in res.value:
          stderr.writeLine("Warning: " & diagnostic)
        writeRpcLine(rpcOk(reqId, "switch_session", %*{ "cancelled": false }))

    of "fork":
      let entryId = cmdNode{"entryId"}.getStr("")
      let res = opForkSession(rt, entryId, before = true, requireUserMessage = true)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, %*{
          "text": res.value.text,
          "cancelled": false,
          "sessionId": res.value.sessionId
        }))

    of "clone":
      let res = opCloneSession(rt)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, %*{ "cancelled": false, "sessionId": res.value }))

    of "rewind":
      let entryId = cmdNode{"entryId"}.getStr("")
      let moveFiles = cmdNode{"files"}.getBool(true)
      let force = cmdNode{"force"}.getBool(false)
      let dryRun = cmdNode{"dryRun"}.getBool(false)
      let res = opRewindSession(rt, entryId, moveFiles = moveFiles, force = force, dryRun = dryRun)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, resultToJson(res.value)))

    of "get_rewind_plan":
      let entryId = cmdNode{"entryId"}.getStr("")
      let res = opGetRewindPlan(rt, entryId)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, planToJson(res.value)))

    of "get_rewind_journal":
      writeRpcLine(rpcOk(reqId, cmdType, journalInfoToJson(opGetRewindJournal(rt))))

    of "clear_rewind_journal":
      writeRpcLine(rpcOk(reqId, cmdType, %*{"cleared": opClearRewindJournal(rt)}))

    of "recover_rewind_journal":
      let rawMode = cmdNode{"mode"}.getStr("resume").toLowerAscii()
      let mode = case rawMode
        of "resume", "retry": rrmResume
        of "rollback", "abort": rrmRollback
        else:
          writeRpcLine(rpcErr(reqId, cmdType, "mode must be resume or rollback"))
          continue
      let force = cmdNode{"force"}.getBool(false)
      let res = opRecoverRewindJournal(rt, mode, force = force)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, resultToJson(res.value)))

    of "get_fork_messages":
      writeRpcLine(rpcOk(reqId, cmdType, opGetForkMessages(rt)))

    of "get_entries", "get_tree":
      if cmdType == "get_tree":
        writeRpcLine(rpcOk(reqId, cmdType, opGetTree(rt)))
      else:
        var sinceOpt = none(string)
        if cmdNode.hasKey("since"):
          let since = cmdNode["since"]
          if since.kind != JString:
            writeRpcLine(rpcErr(reqId, cmdType, "`since` must be an entry ID string"))
            continue
          sinceOpt = some(since.getStr())
        let res = opGetEntries(rt, sinceOpt)
        if not res.ok:
          writeRpcLine(rpcErr(reqId, cmdType, res.error))
        else:
          writeRpcLine(rpcOk(reqId, cmdType, res.value))

    of "get_messages":
      writeRpcLine(rpcOk(reqId, "get_messages", %*{ "messages": opGetMessages(rt, includeSystem = true) }))

    of "get_last_assistant_text":
      writeRpcLine(rpcOk(reqId, "get_last_assistant_text", %*{ "text": rt.lastAssistantText }))

    of "set_session_name":
      let res = opSetSessionName(rt, cmdNode{"name"}.getStr(""))
      if not res.ok:
        writeRpcLine(rpcErr(reqId, "set_session_name", res.error))
      else:
        writeRpcLine(rpcOk(reqId, "set_session_name"))

    of "get_session_stats":
      writeRpcLine(rpcOk(reqId, "get_session_stats", opGetSessionStats(rt)))

    of "export_html":
      let outPath = cmdNode{"outputPath"}.getStr("")
      let res = opExportSession(rt, outPath)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, "export_html", res.error))
      else:
        writeRpcLine(rpcOk(reqId, "export_html", %*{ "path": res.value }))

    of "set_security_mode":
      let res = opSetSecurityMode(rt, cmdNode{"mode"}.getStr(""))
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, %*{"mode": $res.value}))

    of "cycle_security_mode":
      let res = opCycleSecurityMode(rt)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, %*{"mode": $res.value}))

    of "get_browser_status":
      writeRpcLine(rpcOk(reqId, cmdType,
        browserStatusToJson(browserStatus(rt.cfg.agentDir, rt.cfg.settings.browser))))

    of "set_browser_config":
      let parsed = applyBrowserConfigJson(rt.cfg.settings.browser, cmdNode, rt.cfg.cwd)
      if not parsed.ok:
        writeRpcLine(rpcErr(reqId, cmdType, parsed.error))
      elif not saveBrowserSettings(rt.cfg.agentDir, parsed.cfg):
        writeRpcLine(rpcErr(reqId, cmdType, "Failed to save browser settings"))
      else:
        rt.cfg.settings.browser = normalizeBrowserSettings(parsed.cfg)
        writeRpcLine(rpcOk(reqId, cmdType,
          browserStatusToJson(browserStatus(rt.cfg.agentDir, rt.cfg.settings.browser))))

    of "connect_browser":
      let res = connectChrome(rt.cfg.agentDir, rt.cfg.settings.browser)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        var next = rt.cfg.settings.browser
        next.mode = "auto-connect"
        let saved = saveBrowserSettings(rt.cfg.agentDir, next)
        rt.cfg.settings.browser = normalizeBrowserSettings(next)
        var data = browserStatusToJson(browserStatus(rt.cfg.agentDir, rt.cfg.settings.browser))
        data["output"] = %res.output
        data["settingsSaved"] = %saved
        writeRpcLine(rpcOk(reqId, cmdType, data))

    of "open_browser_login":
      let url = cmdNode{"url"}.getStr(cmdNode{"startUrl"}.getStr(""))
      let res = openBrowserForLogin(rt.cfg.agentDir, rt.cfg.settings.browser, url)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType,
          browserStatusToJson(browserStatus(rt.cfg.agentDir, rt.cfg.settings.browser))))

    of "reset_browser_profile":
      let res = resetBrowserProfile(rt.cfg.agentDir, rt.cfg.settings.browser)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType,
          browserStatusToJson(browserStatus(rt.cfg.agentDir, rt.cfg.settings.browser))))

    of "open_browser_debug":
      let res = openChromeDebugPage(rt.cfg.settings.browser, allowOsc52 = false)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, %*{
          "copied": res.copied,
          "clipboard": res.clipboard,
          "chrome": res.chrome,
          "url": ChromeDebugURL
        }))

    of "get_plan":
      writeRpcLine(rpcOk(reqId, cmdType, opGetPlan(rt)))

    of "set_plan_mode":
      let res = opSetPlanMode(rt, cmdNode{"enabled"}.getBool(true))
      writeRpcLine(rpcOk(reqId, cmdType, res.value))

    of "approve_plan":
      let res = opApprovePlan(rt)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, %*{
          "planText": res.value.planText,
          "version": res.value.version,
          "prompt": res.value.prompt
        }))

    of "handoff_plan":
      let res = opHandoffPlan(rt, cmdNode{"notes"}.getStr(""))
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, %*{
          "sessionId": res.value.sessionId,
          "planText": res.value.planText,
          "prompt": res.value.handoffPrompt
        }))

    of "list_tasks":
      writeRpcLine(rpcOk(reqId, cmdType, %*{"tasks": opListShellTasks(rt)}))

    of "run_task":
      let permCb: PermissionPromptCallback = if originalSecPrompt.isNil:
          proc(a: PermissionAction, t, r: string): PermissionDecision {.closure.} = askPermissionOverRpc(a, t, r)
        else: originalSecPrompt
      let res = opStartShellTask(rt, cmdNode{"command"}.getStr(""), permCb)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, res.value))

    of "task_log":
      let taskId = cmdNode{"taskId"}.getInt(cmdNode{"task_id"}.getInt(cmdNode{"id"}.getInt(0)))
      let res = opReadShellTaskLog(rt, taskId)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, res.value))

    of "stop_task":
      let taskId = cmdNode{"taskId"}.getInt(cmdNode{"task_id"}.getInt(cmdNode{"id"}.getInt(0)))
      let res = opStopShellTask(rt, taskId)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, res.value))

    of "merge_agent_worktree", "discard_agent_worktree":
      let action = if cmdType == "merge_agent_worktree": "merge" else: "discard"
      let res = opManageAgentWorktree(rt, cmdNode{"id"}.getStr(""), action)
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, res.value))

    of "search_sessions":
      let hits = opSearchSessions(rt, cmdNode{"query"}.getStr(""),
        allWorkspaces = cmdNode{"allWorkspaces"}.getBool(true),
        limit = cmdNode{"limit"}.getInt(50))
      var arr = newJArray()
      for hit in hits:
        arr.add(searchHitToJson(hit))
      writeRpcLine(rpcOk(reqId, cmdType, %*{"sessions": arr}))

    of "btw":
      let res = opSideQuestion(rt, cmdNode{"question"}.getStr(cmdNode{"message"}.getStr("")))
      if not res.ok:
        writeRpcLine(rpcErr(reqId, cmdType, res.error))
      else:
        writeRpcLine(rpcOk(reqId, cmdType, res.value))

    of "get_commands":
      var cArr = newJArray()
      for sk in rt.skills:
        cArr.add(%*{
          "name": "skill:" & sk.name,
          "description": sk.description,
          "source": "skill",
          "path": sk.filePath
        })
      for tpl in rt.promptTemplates:
        cArr.add(%*{
          "name": tpl.name,
          "description": tpl.description,
          "source": "prompt",
          "path": tpl.filePath
        })
      writeRpcLine(rpcOk(reqId, "get_commands", %*{ "commands": cArr }))

    else:
      writeRpcLine(rpcErr(reqId, cmdType, "Unsupported RPC command: " & cmdType))

  0
