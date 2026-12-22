# Private child entry point. One worker process can receive follow-up tasks.

import std/[atomics, json, jsonutils, monotimes, options, os, sets, strutils, tables, times]
when defined(windows):
  import std/[sequtils, winlean]
else:
  import std/posix
import ./[agent, config, provider, sandbox, session, subagents, subagent_profiles,
          tools, trust, types, utf8, jsonschema]

const ParentEofSentinel = "\0"

var inputLines: Channel[string]
var steerInbox: Channel[string]
var answerInbox: Channel[string]
var parentClosed: Atomic[bool]
var nextQuestionId = 0
var deferredSteers: seq[JsonNode] = @[]
var waitingForParentAnswer = false
var questionWaitTotal: Duration

proc feedInput() {.thread.} =
  # Own stdin with raw reads so a follow-up line is never swallowed by a
  # parent-death watcher. EOF signals the main thread to exit cleanly so defer
  # blocks still release sandbox scratch, session locks, and nested workers.
  # The first line is the SubagentRequest and may be large (fork context), so
  # it goes straight to the run loop without JSON routing.
  var buffer = ""
  var byte: char
  var firstLine = true
  while true:
    var count: int
    when defined(windows):
      var readCount: int32
      let ok = readFile(getStdHandle(STD_INPUT_HANDLE), addr byte, 1, addr readCount, nil)
      count = if ok != 0: int(readCount) else: 0
    else:
      count = int(posix.read(STDIN_FILENO, addr byte, 1))
      if count < 0 and osLastError() == OSErrorCode(EINTR):
        continue
    if count <= 0:
      parentClosed.store(true, moRelease)
      inputLines.send(ParentEofSentinel)
      return
    if byte == '\n':
      if buffer.len > 0 and buffer[^1] == '\r':
        buffer.setLen(buffer.len - 1)
      if firstLine:
        inputLines.send(buffer)
        firstLine = false
      else:
        var routed = false
        try:
          let frame = parseJson(buffer)
          if frame.kind == JObject:
            case frame{"type"}.getStr()
            of "steer":
              steerInbox.send(buffer)
              routed = true
            of "answer":
              answerInbox.send(buffer)
              routed = true
            else:
              discard
        except CatchableError:
          discard
        if not routed:
          inputLines.send(buffer)
      buffer.setLen(0)
    else:
      buffer.add(byte)

proc sendFrame(frame: JsonNode) =
  stdout.writeLine(encodeJsonUtf8(frame))
  stdout.flushFile()

proc clip(text: string): string =
  if text.len <= SubagentMaxResultBytes: return text
  text[0 ..< utf8BoundaryBefore(text, SubagentMaxResultBytes)] & "\n[Subagent output truncated]"

proc drainSteers(rt: AgentRuntime, run: int): int =
  var kept: seq[JsonNode] = @[]
  template handleSteerFrame(frame: JsonNode) =
    if frame.kind == JObject:
      let targetRun = frame{"run"}.getInt(1)
      if targetRun == run:
        let task = frame{"task"}.getStr()
        if task.len > 0:
          rt.enqueueSteering(QueuedPrompt(text: task, literal: true))
          inc result
      elif targetRun > run:
        kept.add(frame)

  for frame in deferredSteers:
    handleSteerFrame(frame)
  deferredSteers.setLen(0)
  while true:
    let (available, line) = steerInbox.tryRecv()
    if not available:
      break
    try:
      handleSteerFrame(parseJson(line))
    except CatchableError:
      discard
  deferredSteers = kept

proc discardStaleSteers(finishedRun: int) =
  var kept: seq[JsonNode] = @[]
  for frame in deferredSteers:
    if frame.kind == JObject and frame{"run"}.getInt(1) > finishedRun:
      kept.add(frame)
  while true:
    let (available, line) = steerInbox.tryRecv()
    if not available:
      break
    try:
      let frame = parseJson(line)
      if frame.kind == JObject and frame{"run"}.getInt(1) > finishedRun:
        kept.add(frame)
    except CatchableError:
      discard
  deferredSteers = kept

proc questionError(message: string): ToolOutput =
  ToolOutput(content: @[textBlock(message)], isError: true)

proc questionOk(message: string): ToolOutput =
  ToolOutput(content: @[textBlock(message)])

proc askParentTool(): AgentTool =
  AgentTool(
    name: "ask_parent",
    description: "Ask the parent session a blocking question when a decision or missing context prevents progress. " &
      "Returns the parent's answer, or an error after a timeout.",
    parameters: %*{"type": "object", "properties": {
      "question": {"type": "string", "description": "Question and the options or context needed to answer it"},
      "timeout_ms": {"type": "integer", "minimum": 1000,
                     "maximum": SubagentQuestionTimeoutSeconds * 1000}
    }, "required": ["question"]},
    execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput =
      let question = args{"question"}.getStr().strip()
      if question.len == 0 or question.len > SubagentMaxQuestionBytes:
        return questionError("ask_parent requires a nonempty question under " &
          $SubagentMaxQuestionBytes & " bytes.")
      let timeoutMs = clamp(args{"timeout_ms"}.getInt(SubagentQuestionTimeoutSeconds * 1000),
        1000, SubagentQuestionTimeoutSeconds * 1000)
      inc nextQuestionId
      let questionId = nextQuestionId
      sendFrame(%*{"type": "question", "id": questionId, "question": question})
      let waitStarted = getMonoTime()
      let deadline = waitStarted + initDuration(milliseconds = timeoutMs)
      waitingForParentAnswer = true
      defer:
        waitingForParentAnswer = false
        questionWaitTotal = questionWaitTotal + (getMonoTime() - waitStarted)
      while true:
        while true:
          let (available, line) = answerInbox.tryRecv()
          if not available:
            break
          try:
            let frame = parseJson(line)
            if frame.kind == JObject and frame{"type"}.getStr() == "answer" and
                frame{"id"}.getInt(-1) == questionId:
              return questionOk(frame{"text"}.getStr())
          except CatchableError:
            discard
        if parentClosed.load(moAcquire):
          return questionError("Parent session closed while waiting for an answer.")
        if not ctx.abort.isNil and ctx.abort.pollAbort():
          sendFrame(%*{"type": "question_closed", "id": questionId})
          return questionError("Waiting for a parent answer was cancelled.")
        if getMonoTime() >= deadline:
          sendFrame(%*{"type": "question_closed", "id": questionId})
          return questionError("No answer from the parent before the timeout. " &
            "Proceed with the safest assumption or stop and report the blocker.")
        sleep(20)
  )

proc resultFrame(request: SubagentRequest, stopReason, output, error, schemaError: string,
                 structured: JsonNode, turns: int, usage: Usage,
                 sessionId, sessionPath: string): JsonNode =
  %*{
    "type": "result",
    "profile": request.profile,
    "turns": turns,
    "usage": toJson(usage),
    "stopReason": stopReason,
    "output": output,
    "error": error,
    "schemaError": schemaError,
    "structured": structured,
    "sessionId": sessionId,
    "sessionPath": sessionPath
  }

proc runSubagentWorker*(): int =
  parentClosed.store(false, moRelaxed)
  nextQuestionId = 0
  inputLines.open()
  steerInbox.open()
  answerInbox.open()
  var inputThread: Thread[void]
  createThread(inputThread, feedInput)
  let firstLine = inputLines.recv()
  if firstLine == ParentEofSentinel or parentClosed.load(moAcquire):
    return 130
  if firstLine.strip().len == 0: return 1
  let request = jsonTo(parseJson(firstLine), SubagentRequest)
  if request.task.len == 0 or request.task.len > SubagentMaxTaskBytes or request.agentDir.len == 0:
    return 1

  let cwd = getCurrentDir()
  let policy = newSecurityPolicy(cwd, request.agentDir, request.security)
  policy.workspaceReadsOnly = request.readOnly
  policy.noNetwork = not request.network
  var sandboxMode = request.sandboxMode
  let nativeReadOnly = when defined(windows):
    # These read-only tools run in process, and grep does not start ripgrep in
    # this mode. Preserve explicit sandbox requests and delegated profiles.
    request.readOnly and not request.allowSpawn and
      request.tools.allIt(it in ["read", "grep", "find", "ls"])
  else:
    false
  if not request.network and sandboxMode == sandboxOff and not nativeReadOnly:
    sandboxMode = if request.readOnly: sandboxReadOnly else: sandboxWorkspaceWrite
  if request.readOnly and sandboxMode == sandboxOff and
      ("bash" in request.tools or "powershell" in request.tools):
    sandboxMode = sandboxReadOnly
  var sandboxError = ""
  if sandboxMode != sandboxOff:
    try:
      policy.configureSandbox(sandboxMode)
    except CatchableError as e:
      sandboxError = e.msg
  defer: policy.closeSandbox()

  var subagentPreamble = "You are a sub-agent. Complete the assigned task within the current workspace. " &
    "Return a concise report with file references and anything you could not verify."
  if request.readOnly:
    subagentPreamble.add(" You are read-only: do not modify files or run commands that write.")
  if request.profileBody.len > 0:
    subagentPreamble.add("\n\n" & request.profileBody)

  let useForkPromptCache = request.contextMode == $scFork and request.forkSystemPrompt.len > 0
  let systemPrompt = if useForkPromptCache: "" else: subagentPreamble

  let settings = NiyaSettings(
    httpProxy: request.proxy,
    httpIdleTimeoutMs: request.httpTimeoutMs,
    retry: request.retry,
    compaction: request.compaction,
    loopDetection: request.loopDetection,
    emptyReply: request.emptyReply,
    securityMode: request.security,
    safety: SafetySettings(taintData: request.taintData,
      redactSecrets: request.redactSecrets)
  )
  let cfg = ConfigBundle(cwd: cwd, agentDir: request.agentDir, settings: settings,
    customSystemPrompt: systemPrompt)
  let registry = newProviderRegistry(cfg)
  registry.resolvedAccess = some(request.access)

  var sm: SessionManager
  if request.sessionsRoot.len > 0:
    sm = newSessionManager(cwd, request.sessionsRoot, persist = true,
      parentSessionPath = request.parentSessionPath)
  else:
    sm = newSessionManager(cwd, "", persist = false)
  defer: sm.close()

  sendFrame(%*{
    "type": "ready",
    "profile": request.profile,
    "sessionId": sm.id,
    "sessionPath": sm.filePath
  })

  if sandboxError.len > 0:
    sendFrame(resultFrame(request, "error", "", clip(sandboxError), "",
      newJNull(), 0, sm.totalUsage, sm.id, sm.filePath))
    return 1

  if request.contextMessages != nil and request.contextMessages.kind == JArray:
    for item in request.contextMessages.items:
      let parsed = parseAgentMessage(item)
      if parsed.isSome:
        discard sm.appendMessage(parsed.get)

  let enabled = request.tools
  var model = request.model
  model.maxTokens = clamp(model.maxTokens, 1, SubagentMaxOutputTokens)
  let toolReg = newToolRegistry(enabled)
  let askTool = askParentTool()
  toolReg.tools[askTool.name] = askTool
  toolReg.activeNames.incl(askTool.name)
  let canSpawn = request.allowSpawn
  if canSpawn:
    for extra in subagentTools(request.profiles):
      toolReg.tools[extra.name] = extra
      toolReg.activeNames.incl(extra.name)
  let rt = newAgentRuntime(cfg, registry, toolReg, nil, @[], policy, sm,
    model, request.thinking,
    maxTurnsPerRun = clamp(request.maxTurns, 1, SubagentHardMaxTurns))
  if useForkPromptCache:
    rt.exactSystemPrompt = request.forkSystemPrompt
  rt.agentDepth = request.depth
  rt.maxAgentDepth = if request.maxDepth > 0: request.maxDepth else: SubagentMaxDepth
  if request.sessionsRoot.len > 0:
    rt.sessionsRoot = request.sessionsRoot
  rt.subagentsEnabled = canSpawn
  if request.profiles.len > 0:
    rt.subagentProfiles = request.profiles
  defer:
    if not rt.subagentManager.isNil:
      rt.subagentManager.close()
    rt.close()

  var firstRun = true
  var schema = request.outputSchema
  var runGeneration = 0
  while not parentClosed.load(moAcquire):
    inc runGeneration
    var task = request.task
    if firstRun and useForkPromptCache:
      task = subagentPreamble & "\n\n<subagent_task>\n" & request.task & "\n</subagent_task>"
    if not firstRun:
      let nextLine = inputLines.recv()
      if nextLine == ParentEofSentinel or parentClosed.load(moAcquire): break
      if nextLine.strip().len == 0: continue
      let frame = try: parseJson(nextLine)
        except CatchableError: break
      if frame.kind != JObject or frame{"type"}.getStr() != "followup": break
      task = frame{"task"}.getStr()
      if task.len == 0 or task.len > SubagentMaxTaskBytes: break
      if frame.hasKey("output_schema"):
        let incoming = frame{"output_schema"}
        if incoming != nil and incoming.kind == JObject:
          schema = incoming
    firstRun = false

    let applied = drainSteers(rt, runGeneration)
    if applied > 0:
      sendFrame(%*{"type": "steer_ack", "run": runGeneration, "count": applied})
    rt.onTurnBoundary = proc() =
      let steered = drainSteers(rt, runGeneration)
      if steered > 0:
        sendFrame(%*{"type": "steer_ack", "run": runGeneration, "count": steered})
    defer: rt.onTurnBoundary = nil

    let abort = newAbortFlag()
    abort.aborted = parentClosed.load(moAcquire)
    let started = getMonoTime()
    questionWaitTotal = DurationZero
    let timeoutSeconds = if request.timeoutSeconds > 0: request.timeoutSeconds else: SubagentRunSeconds
    var timedOut = false
    abort.onIdle = proc(): bool =
      if parentClosed.load(moAcquire):
        return true
      if not waitingForParentAnswer and
          (getMonoTime() - started - questionWaitTotal).inSeconds >= timeoutSeconds:
        timedOut = true
        return true
      let applied = drainSteers(rt, runGeneration)
      if applied > 0:
        sendFrame(%*{"type": "steer_ack", "run": runGeneration, "count": applied})
      false
    defer: abort.onIdle = nil
    var turns = 0
    let reply = rt.runPrompt(task, abort = abort, literalPrompt = true,
      onEvent = proc(ev: AgentEvent) =
        case ev.kind
        of aekTurnStart:
          turns = max(turns, ev.turnIndex)
        of aekAssistantEnd:
          sendFrame(%*{"type": "usage", "turns": turns, "usage": toJson(sm.totalUsage)})
        else: discard)
    if parentClosed.load(moAcquire):
      break

    var outputText = clip(collectText(reply.assistantBlocks))
    var structured: JsonNode = newJNull()
    var schemaError = ""
    if schema != nil and schema.kind == JObject:
      let extracted = extractJson(outputText)
      if extracted.value.isNone:
        schemaError = extracted.error
      else:
        let errors = validate(schema, extracted.value.get)
        if errors.len == 0:
          structured = extracted.value.get
        else:
          schemaError = errors.join("; ")
      if schemaError.len > 0 and not timedOut and reply.stopReason == srStop:
        let nudge = "Your previous report did not match the requested JSON schema: " & schemaError &
          "\nReturn only a JSON value that matches the schema."
        let oldTurns = rt.maxTurnsPerRun
        rt.maxTurnsPerRun = 2
        let retry = rt.runPrompt(nudge, abort = abort, literalPrompt = true)
        rt.maxTurnsPerRun = oldTurns
        let retryText = clip(collectText(retry.assistantBlocks))
        if retryText.len > 0:
          outputText = retryText
        let retryExtracted = extractJson(outputText)
        if retryExtracted.value.isSome:
          let errors = validate(schema, retryExtracted.value.get)
          if errors.len == 0:
            structured = retryExtracted.value.get
            schemaError = ""
          else:
            schemaError = errors.join("; ")
        else:
          schemaError = retryExtracted.error

    let detail =
      if timedOut: "Subagent exceeded its runtime limit"
      elif schemaError.len > 0: schemaError
      elif reply.errorMessage.len > 0: clip(reply.errorMessage)
      elif reply.stopReason == srTurnLimit: "Subagent reached its turn limit"
      else: ""
    sendFrame(resultFrame(request,
      stopReason = (if timedOut: "timeout" else: $reply.stopReason),
      output = outputText,
      error = detail,
      schemaError = schemaError,
      structured = structured,
      turns = turns,
      usage = sm.totalUsage,
      sessionId = sm.id,
      sessionPath = sm.filePath))
    # Discard steers that belonged to the finished run, preserving any already
    # queued for a subsequent runGeneration.
    discardStaleSteers(runGeneration)
  # Return cleanly so defer blocks close sandbox scratch, session locks, and nested workers.
  if parentClosed.load(moAcquire): 130 else: 0
