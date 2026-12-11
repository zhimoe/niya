# Sub-agent supervisor: profiles, background jobs, worktrees, structured reports.

import std/[json, jsonutils, monotimes, options, os, osproc, streams, strtabs, strutils, tables, times]
when defined(posix):
  import std/posix
import ./[config, provider, tools, types, trust, subagent_profiles, worktree, utf8, redaction]

const
  SubagentWorkerArg* = "--internal-subagent-worker"
  SubagentReadTools* = ["read", "grep", "find", "ls"]
  SubagentMaxTurns* = 8
  SubagentMaxOutputTokens* = 4096
  SubagentRunSeconds* = 120
  SubagentMaxTaskBytes* = 12 * 1024
  SubagentMaxResultBytes* = 12 * 1024
  SubagentMaxContextBytes* = 1024 * 1024
  SubagentMaxConcurrent = 4
  SubagentMaxPerRun = 12
  SubagentMaxWaitMs = 30000
  SubagentMaxDepth* = 2
  SubagentMaxFollowups = 8
  SubagentMaxIdleWorkers* = 4
  SubagentIdleTimeoutSeconds* = 300
  WorkerMaxReplyBytes = 160 * 1024

type
  SubagentRequest* = object
    task*, agentDir*: string
    profile*, profileBody*: string
    cwd*, sessionsRoot*, parentSessionPath*: string
    depth*: int
    allowSpawn*: bool
    maxDepth*: int
    profiles*: seq[AgentProfile]
    model*: ModelConfig
    access*: ProviderAccess
    thinking*: ThinkingLevel
    security*: SecurityMode
    readOnly*: bool
    network*: bool
    sandboxMode*: SandboxMode
    taintData*: bool
    redactSecrets*: bool
    tools*: seq[string]
    maxTurns*: int
    timeoutSeconds*: int
    outputSchema*: JsonNode
    contextMode*: string
    contextMessages*: JsonNode
    contextError*: string
    forkSystemPrompt*: string
    proxy*: string
    httpTimeoutMs*: int
    retry*: RetrySettings
    compaction*: CompactionSettings
    loopDetection*: LoopDetectionSettings
    emptyReply*: EmptyReplySettings

  SubagentState* = enum
    saRunning = "running"
    saCompleted = "completed"
    saFailed = "failed"
    saCancelled = "cancelled"
    saTimedOut = "timedOut"

  PendingSubagentResult = object
    output, stopReason, error, schemaError: string
    structured: JsonNode
    turns: int
    usage: Usage
    sessionId, sessionPath: string

  SubagentJob = ref object
    id: string
    task: string
    description: string
    profile: string
    state: SubagentState
    background: bool
    child: Process
    started: MonoTime
    completedAt: MonoTime
    timeoutSeconds: int
    pending: string
    turns: int
    usage: Usage
    resultText, stopReason, error, schemaError: string
    structured: JsonNode
    receivedResult, ready: bool
    runsOutstanding, followupCount: int
    results: seq[PendingSubagentResult]
    reportedUsage: Usage
    childSessionId, childSessionPath: string
    worktree: WorktreeInfo
    worktreeSummary: WorktreeSummary
    worktreeFinalized, reportQueued: bool
    repoCwd: string

  SubagentReport* = object
    id*: string
    profile*: string
    description*: string
    text*: string
    stopReason*: string
    error*: string
    turns*: int
    usage*: Usage
    structured*: JsonNode
    worktreeBranch*: string
    worktreePath*: string

  SubagentManager* = ref object
    cwd*: string
    agentDir*: string
    sessionId*: string
    safety*: SafetySettings
    jobs*: OrderedTable[string, SubagentJob]
    nextId*: int
    runSpawnCount*: int
    pendingReports*: seq[SubagentReport]
    maxIdleWorkers*: int
    idleTimeoutSeconds*: int

proc newSubagentManager*(cwd, agentDir, sessionId: string,
                         safety = SafetySettings(taintData: true, redactSecrets: true)): SubagentManager =
  SubagentManager(
    cwd: cwd,
    agentDir: agentDir,
    sessionId: sessionId,
    safety: safety,
    jobs: initOrderedTable[string, SubagentJob](),
    nextId: 0,
    maxIdleWorkers: SubagentMaxIdleWorkers,
    idleTimeoutSeconds: SubagentIdleTimeoutSeconds
  )

proc toolReply(node: JsonNode): ToolOutput =
  ToolOutput(content: @[textBlock(encodeJsonUtf8(node))])

proc subagentToolError*(message: string): ToolOutput =
  ToolOutput(content: @[textBlock(message)], isError: true)

proc subagentJobJson(id: string, job: SubagentJob, includeOutput = false): JsonNode =
  result = %*{
    "id": id,
    "status": $job.state,
    "task": job.task,
    "profile": job.profile,
    "background": job.background,
    "turns": job.turns,
    "usage": toJson(job.usage)
  }
  if job.description.len > 0: result["description"] = %job.description
  if job.stopReason.len > 0: result["stopReason"] = %job.stopReason
  if job.error.len > 0: result["error"] = %job.error
  if job.schemaError.len > 0: result["schemaError"] = %job.schemaError
  if job.childSessionId.len > 0: result["sessionId"] = %job.childSessionId
  if job.childSessionPath.len > 0: result["sessionPath"] = %job.childSessionPath
  if job.worktree.ok:
    result["worktree"] = %*{
      "path": job.worktree.path,
      "branch": job.worktree.branch,
      "changed": job.worktreeSummary.changed,
      "commits": job.worktreeSummary.commits,
      "diffStat": job.worktreeSummary.diffStat
    }
  if includeOutput and job.receivedResult:
    result["output"] = %job.resultText
    if job.structured != nil and job.structured.kind != JNull:
      result["structured"] = job.structured

proc closeChild(job: SubagentJob, terminate: bool) =
  let child = job.child
  if child.isNil: return
  job.child = nil
  try:
    # Close stdin first so the worker observes EOF and runs its defer cleanup (sandbox/locks).
    try:
      if not child.inputStream.isNil:
        child.inputStream.close()
    except CatchableError:
      discard
    let deadline = getMonoTime() + initDuration(milliseconds = 500)
    while child.peekExitCode() == -1 and getMonoTime() < deadline:
      sleep(10)
    if child.peekExitCode() == -1:
      killProcessTree(child)
    discard child.waitForExit(timeout = 1000)
    if child.peekExitCode() == -1:
      killProcessTree(child)
      discard child.waitForExit(timeout = 500)
  except CatchableError:
    discard
  finally:
    child.close()
    job.pending.setLen(0)

proc finalizeWorktree(job: SubagentJob) =
  if job.worktreeFinalized:
    return
  job.worktreeFinalized = true
  if job.worktree.ok:
    job.worktreeSummary = finalizeWorktree(job.repoCwd, job.worktree)

proc usageDelta(current, previous: Usage): Usage =
  Usage(
    inputTokens: max(0, current.inputTokens - previous.inputTokens),
    outputTokens: max(0, current.outputTokens - previous.outputTokens),
    cacheReadTokens: max(0, current.cacheReadTokens - previous.cacheReadTokens),
    cacheWriteTokens: max(0, current.cacheWriteTokens - previous.cacheWriteTokens),
    totalTokens: max(0, current.totalTokens - previous.totalTokens),
    costTotal: max(0.0, current.costTotal - previous.costTotal)
  )

proc queueReport(m: SubagentManager, job: SubagentJob) =
  if job.reportQueued:
    return
  job.reportQueued = true
  let usage = usageDelta(job.usage, job.reportedUsage)
  job.reportedUsage = job.usage
  var text = if job.resultText.len > 0: job.resultText else: job.error
  if job.schemaError.len > 0:
    text.add("\n\n[structured report] " & job.schemaError)
  if job.worktree.ok and job.worktreeSummary.changed:
    text.add("\n\n[worktree] branch " & job.worktree.branch & " at " & job.worktree.path)
    if job.worktreeSummary.commits.len > 0:
      text.add("\ncommits: " & job.worktreeSummary.commits.join(", "))
    if job.worktreeSummary.diffStat.len > 0:
      text.add("\n" & job.worktreeSummary.diffStat)
  m.pendingReports.add(SubagentReport(
    id: job.id,
    profile: job.profile,
    description: job.description,
    text: text,
    stopReason: job.stopReason,
    error: job.error,
    turns: job.turns,
    usage: usage,
    structured: job.structured,
    worktreeBranch: (if job.worktree.ok: job.worktree.branch else: ""),
    worktreePath: (if job.worktree.ok: job.worktree.path else: "")
  ))

proc stop(m: SubagentManager, job: SubagentJob, state: SubagentState, reason: string) =
  job.state = state
  job.completedAt = getMonoTime()
  job.error = reason
  job.runsOutstanding = 0
  job.results.setLen(0)
  job.closeChild(terminate = true)
  job.finalizeWorktree()
  if job.background:
    m.queueReport(job)

proc readWorkerOutput(m: SubagentManager, job: SubagentJob) =
  while true:
    let (chunk, _) = readAvailableFd(job.child.outputHandle())
    if chunk.len == 0: break
    job.pending.add(chunk)
    if job.pending.len > WorkerMaxReplyBytes:
      raise newException(IOError, "Subagent exceeded its output limit")
    while true:
      let newline = job.pending.find('\n')
      if newline < 0: break
      var rawLine = job.pending[0 ..< newline]
      job.pending = job.pending[newline + 1 .. ^1]
      if rawLine.len > 0 and rawLine[^1] == '\r':
        rawLine.setLen(rawLine.len - 1)
      if rawLine.strip().len == 0:
        continue
      let frame = try: parseJson(rawLine)
        except CatchableError:
          raise newException(IOError, "Invalid response from subagent")
      if frame.kind != JObject:
        continue
      if frame.hasKey("turns"): job.turns = frame{"turns"}.getInt()
      if frame.hasKey("usage"): job.usage = parseUsage(frame{"usage"})
      case frame{"type"}.getStr()
      of "ready":
        job.ready = true
        job.profile = frame{"profile"}.getStr(job.profile)
        job.childSessionId = frame{"sessionId"}.getStr()
        job.childSessionPath = frame{"sessionPath"}.getStr()
      of "usage":
        discard
      of "result":
        var outputText = frame{"output"}.getStr()
        var errorText = frame{"error"}.getStr()
        var schemaError = frame{"schemaError"}.getStr()
        var structured = (if frame.hasKey("structured") and frame{"structured"}.kind != JNull:
          frame{"structured"} else: newJNull())
        if m.safety.redactSecrets:
          outputText = redactSecrets(outputText).text
          errorText = redactSecrets(errorText).text
          schemaError = redactSecrets(schemaError).text
          structured = redactJsonStrings(structured)
        job.results.add(PendingSubagentResult(
          output: outputText,
          stopReason: frame{"stopReason"}.getStr(),
          error: errorText,
          schemaError: schemaError,
          structured: structured,
          turns: frame{"turns"}.getInt(0),
          usage: (if frame.hasKey("usage"): parseUsage(frame{"usage"}) else: job.usage),
          sessionId: frame{"sessionId"}.getStr(),
          sessionPath: frame{"sessionPath"}.getStr()
        ))
      else:
        # Newer workers may add frames; ignore them instead of failing the job.
        discard

proc finishRun(m: SubagentManager, job: SubagentJob) =
  while job.results.len > 0 and job.state == saRunning:
    let res = job.results[0]
    job.results.delete(0)
    job.receivedResult = true
    job.resultText = res.output
    job.stopReason = res.stopReason
    job.error = res.error
    job.schemaError = res.schemaError
    job.structured = res.structured
    job.turns = res.turns
    job.usage = res.usage
    if res.sessionId.len > 0: job.childSessionId = res.sessionId
    if res.sessionPath.len > 0: job.childSessionPath = res.sessionPath
    if job.runsOutstanding > 0:
      dec job.runsOutstanding
    if job.runsOutstanding > 0:
      # A queued follow-up is still running; keep the job active.
      job.receivedResult = false
      job.resultText = ""
      job.stopReason = ""
      job.error = ""
      job.schemaError = ""
      job.structured = newJNull()
      job.started = getMonoTime()
      continue
    job.state = case job.stopReason
      of $srStop: saCompleted
      of "timeout": saTimedOut
      else: saFailed
    job.completedAt = getMonoTime()
    if job.schemaError.len > 0 and job.error.len == 0:
      job.error = job.schemaError
      job.state = saFailed
    if job.worktree.ok:
      job.worktreeSummary = summarizeWorktree(job.worktree.path, job.worktree.baseCommit)
    if job.background:
      m.queueReport(job)
    break

proc evictIdleWorkers*(m: SubagentManager) =
  ## Reclaim completed idle subagent worker processes that exceeded the TTL or idle pool cap.
  if m.isNil:
    return
  let now = getMonoTime()
  let maxIdle = max(0, m.maxIdleWorkers)
  let ttlSecs = max(0, m.idleTimeoutSeconds)
  var liveIdle: seq[SubagentJob] = @[]
  for job in m.jobs.values:
    if job.state == saRunning or job.child.isNil:
      continue
    if ttlSecs == 0 or (now - job.completedAt).inSeconds >= ttlSecs:
      job.closeChild(terminate = false)
      if not job.worktreeFinalized:
        job.finalizeWorktree()
    else:
      liveIdle.add(job)
  while liveIdle.len > maxIdle:
    var oldestIdx = 0
    for i in 1 ..< liveIdle.len:
      if liveIdle[i].completedAt < liveIdle[oldestIdx].completedAt:
        oldestIdx = i
    let victim = liveIdle[oldestIdx]
    liveIdle.delete(oldestIdx)
    victim.closeChild(terminate = false)
    if not victim.worktreeFinalized:
      victim.finalizeWorktree()

proc drainUnreportedUsage*(m: SubagentManager): Usage =
  ## Collect any subagent token/cost usage not yet accounted on the parent session.
  if m.isNil:
    return
  for job in m.jobs.values:
    let delta = usageDelta(job.usage, job.reportedUsage)
    if delta.totalTokens > 0 or delta.inputTokens > 0 or delta.outputTokens > 0 or delta.costTotal > 0:
      job.reportedUsage = job.usage
      result.inputTokens += delta.inputTokens
      result.outputTokens += delta.outputTokens
      result.cacheReadTokens += delta.cacheReadTokens
      result.cacheWriteTokens += delta.cacheWriteTokens
      result.totalTokens += delta.totalTokens
      result.costTotal += delta.costTotal

proc poll*(m: SubagentManager) =
  for job in m.jobs.values:
    if job.child.isNil: continue
    try:
      m.readWorkerOutput(job)
      m.finishRun(job)
      let code = job.child.peekExitCode()
      if code != -1:
        m.readWorkerOutput(job)
        m.finishRun(job)
        job.closeChild(terminate = false)
        if job.state == saRunning:
          job.state = saFailed
          job.completedAt = getMonoTime()
          job.error = "Subagent process exited without a result (exit code " & $code & ")"
          job.runsOutstanding = 0
          job.results.setLen(0)
          if job.background:
            m.queueReport(job)
        job.finalizeWorktree()
      elif job.state == saRunning and
          (getMonoTime() - job.started).inSeconds >= job.timeoutSeconds:
        m.stop(job, saTimedOut, "Subagent exceeded its runtime limit")
    except CatchableError:
      m.stop(job, saFailed, "Could not read the subagent result")
  m.evictIdleWorkers()

proc beginRun*(m: SubagentManager) =
  m.runSpawnCount = 0
  m.poll()

proc endRun*(m: SubagentManager, keepForeground = true) =
  m.poll()
  for job in m.jobs.values:
    if job.state == saRunning and not job.background:
      if keepForeground:
        job.background = true
      else:
        m.stop(job, saCancelled, "Parent run ended")

proc takeReports*(m: SubagentManager): seq[SubagentReport] =
  m.poll()
  result = m.pendingReports
  m.pendingReports.setLen(0)

proc close*(m: SubagentManager) =
  m.poll()
  for job in m.jobs.values:
    if not job.child.isNil:
      if job.state == saRunning:
        m.stop(job, saCancelled, "Subagent manager closed")
      else:
        job.closeChild(terminate = false)
        if not job.worktreeFinalized:
          job.finalizeWorktree()
    elif not job.worktreeFinalized:
      job.finalizeWorktree()

proc spawn*(m: SubagentManager, profile: AgentProfile, task, description: string,
            background: bool, contextMode: SubagentContext, isolation: SubagentIsolation,
            outputSchema: JsonNode,
            prepare: proc(profile: AgentProfile): SubagentRequest {.closure.}): ToolOutput =
  if task.len == 0 or task.len > SubagentMaxTaskBytes:
    return subagentToolError("Provide a nonempty task under " & $SubagentMaxTaskBytes & " bytes.")
  m.poll()
  if m.runSpawnCount >= SubagentMaxPerRun:
    return subagentToolError("Reached the subagent task limit for this run.")
  var running = 0
  for job in m.jobs.values:
    if job.state == saRunning: inc running
  if running >= SubagentMaxConcurrent:
    return subagentToolError("All " & $SubagentMaxConcurrent & " subagent slots are in use. Wait for or cancel a running subagent.")

  var request = prepare(profile)
  if request.access.error.len > 0: return subagentToolError(request.access.error)
  if request.contextError.len > 0: return subagentToolError(request.contextError)
  request.task = task
  request.profile = profile.name
  request.profileBody = profile.body
  request.outputSchema = outputSchema
  request.contextMode = $contextMode
  if request.timeoutSeconds <= 0:
    request.timeoutSeconds = SubagentRunSeconds

  inc m.nextId
  let id = "agent-" & $m.nextId
  var jobCwd = m.cwd
  var worktreeInfo = WorktreeInfo()
  if isolation == siWorktree:
    worktreeInfo = createWorktree(m.cwd, m.agentDir, m.sessionId, id)
    if not worktreeInfo.ok:
      return subagentToolError("isolation worktree failed: " & worktreeInfo.error)
    jobCwd = worktreeInfo.path
    request.cwd = worktreeInfo.path

  if request.cwd.len == 0:
    request.cwd = jobCwd
  let payload = encodeJsonUtf8(toJson(request))
  # Pass only the runtime environment needed by the worker. Credentials go over the private pipe.
  let env = newStringTable(when defined(windows): modeCaseInsensitive else: modeCaseSensitive)
  for key, value in envPairs():
    if key.toUpperAscii() in ["PATH", "HOME", "USERPROFILE", "TMPDIR", "TMP", "TEMP",
        "SYSTEMROOT", "WINDIR", "COMSPEC", "PROGRAMFILES", "PROGRAMFILES(X86)",
        "APPDATA", "LOCALAPPDATA", "SSL_CERT_FILE", "SSL_CERT_DIR",
        "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "LANG", "TZ"]:
      env[key] = value
  var child: Process = nil
  try:
    child = startProcess(getAppFilename(), workingDir = jobCwd, args = [SubagentWorkerArg],
      env = env, options = {poDaemon, poStdErrToStdOut})
  except CatchableError as e:
    if worktreeInfo.ok:
      discard finalizeWorktree(m.cwd, worktreeInfo, keepIfChanged = false)
    return subagentToolError("Could not launch subagent worker: " & e.msg)
  let preview = if task.len <= 240: task else: task[0 ..< utf8BoundaryBefore(task, 240)] & "…"
  let job = SubagentJob(
    id: id,
    task: preview,
    description: description,
    profile: profile.name,
    child: child,
    started: getMonoTime(),
    timeoutSeconds: request.timeoutSeconds,
    background: background,
    worktree: worktreeInfo,
    repoCwd: m.cwd,
    runsOutstanding: 1
  )
  try:
    when defined(posix):
      # Other processes launched by the parent must not keep this worker's pipe open.
      for fd in [child.inputHandle(), child.outputHandle()]:
        if fcntl(fd, F_SETFD, FD_CLOEXEC) == -1: raiseOSError(osLastError())
    child.inputStream.write(payload & "\n")
    child.inputStream.flush()
  except CatchableError:
    job.closeChild(terminate = true)
    job.finalizeWorktree()
    return subagentToolError("Could not send the task to the subagent.")
  inc m.runSpawnCount
  m.jobs[id] = job
  toolReply(subagentJobJson(id, job))

proc sendFollowup*(m: SubagentManager, id, task: string): ToolOutput =
  if task.len == 0 or task.len > SubagentMaxTaskBytes:
    return subagentToolError("Provide a nonempty follow-up under " & $SubagentMaxTaskBytes & " bytes.")
  m.poll()
  if not m.jobs.hasKey(id):
    return subagentToolError("Unknown subagent ID: " & id)
  let job = m.jobs[id]
  if job.child.isNil:
    return subagentToolError("Subagent " & id & " is no longer running.")
  if job.state == saCancelled:
    return subagentToolError("Subagent " & id & " was cancelled.")
  if job.followupCount >= SubagentMaxFollowups:
    return subagentToolError("Subagent " & id & " reached its follow-up limit.")
  if job.state == saRunning:
    # The worker is already on a task; the frame is consumed after that result.
    inc job.runsOutstanding
    job.started = getMonoTime()
  else:
    job.state = saRunning
    job.receivedResult = false
    job.runsOutstanding = 1
    job.resultText = ""
    job.error = ""
    job.schemaError = ""
    job.stopReason = ""
    job.structured = newJNull()
    job.turns = 0
    job.reportQueued = false
    job.started = getMonoTime()
  let preview = if task.len <= 240: task else: task[0 ..< utf8BoundaryBefore(task, 240)] & "…"
  let frame = %*{"type": "followup", "task": task}
  try:
    job.child.inputStream.write(encodeJsonUtf8(frame) & "\n")
    job.child.inputStream.flush()
  except CatchableError:
    m.stop(job, saFailed, "Could not send the follow-up to the subagent")
    return subagentToolError("Could not send the follow-up to the subagent.")
  job.task = preview
  inc job.followupCount
  toolReply(subagentJobJson(id, job))

proc manage*(m: SubagentManager, name: string, args: JsonNode, abort: AbortFlag): ToolOutput =
  m.poll()
  case name
  of "list_agents":
    var agents = newJArray()
    for id, job in m.jobs.pairs:
      agents.add(subagentJobJson(id, job))
    return toolReply(%*{"agents": agents})
  of "send_agent":
    return m.sendFollowup(args{"to"}.getStr(), args{"task"}.getStr().strip())
  of "cancel_agent":
    let id = args{"id"}.getStr()
    if not m.jobs.hasKey(id): return subagentToolError("Unknown subagent ID: " & id)
    let job = m.jobs[id]
    if job.state == saRunning:
      m.stop(job, saCancelled, "Subagent cancelled")
    return toolReply(subagentJobJson(id, job, includeOutput = true))
  of "get_agent":
    let id = args{"id"}.getStr()
    if not m.jobs.hasKey(id): return subagentToolError("Unknown subagent ID: " & id)
    return toolReply(subagentJobJson(id, m.jobs[id], includeOutput = true))
  of "wait_agent":
    let requested = args{"ids"}
    if requested.isNil or requested.kind != JArray or requested.len == 0:
      return subagentToolError("Provide an array of one or more subagent IDs.")
    var ids: seq[string]
    for item in requested:
      let id = item.getStr()
      if not m.jobs.hasKey(id): return subagentToolError("Unknown subagent ID: " & id)
      if id notin ids: ids.add(id)
    let timeoutMs = clamp(args{"timeoutMs"}.getInt(SubagentMaxWaitMs), 0, SubagentMaxWaitMs)
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    while true:
      if abort.pollAbort(): return subagentToolError("Waiting for subagents was cancelled.")
      m.poll()
      var allDone = true
      for id in ids:
        if m.jobs[id].state == saRunning:
          allDone = false
          break
      if allDone or getMonoTime() >= deadline:
        var agents = newJArray()
        for id in ids: agents.add(subagentJobJson(id, m.jobs[id], includeOutput = true))
        return toolReply(%*{"agents": agents, "allDone": allDone})
      sleep(30)
  else:
    return subagentToolError("Unknown subagent tool: " & name)

proc subagentTools*(profiles: seq[AgentProfile] = @[]): seq[AgentTool] =
  var profileHint = ""
  if profiles.len > 0:
    var parts: seq[string] = @[]
    for profile in profiles:
      parts.add(profile.name & " — " & profile.description)
    profileHint = " Profiles: " & parts.join("; ") & "."
  proc tool(name, description: string, parameters: JsonNode): AgentTool =
    AgentTool(name: name, description: description, parameters: parameters,
      execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput =
        if ctx.subagentTool.isNil: subagentToolError("Subagents are unavailable in this run.")
        else: ctx.subagentTool(name, args))
  @[
    tool("spawn_agent",
      "Start a worker for a self-contained project task. Include the necessary context in task. " &
      "Use background for work that can finish after this reply, and worktree for parallel writers." & profileHint,
      %*{"type": "object", "properties": {
        "task": {"type": "string", "description": "Self-contained task and expected findings"},
        "description": {"type": "string", "description": "Short label for the UI"},
        "agent": {"type": "string", "description": "Agent profile (default general)"},
        "background": {"type": "boolean", "description": "Return at once; deliver the report later"},
        "context": {"type": "string", "enum": ["fresh", "fork"], "description": "fresh: task only; fork: inherit this conversation"},
        "isolation": {"type": "string", "enum": ["none", "worktree"], "description": "worktree: run in a separate Git worktree"},
        "output_schema": {"type": "object", "description": "JSON Schema for a structured report"}
      }, "required": ["task"]}),
    tool("send_agent",
      "Send a follow-up task to an existing subagent. A running worker receives it after its current task; " &
      "a completed worker is reused with its session and workspace.",
      %*{"type": "object", "properties": {
        "to": {"type": "string", "description": "Subagent ID, for example agent-1"},
        "task": {"type": "string", "description": "Self-contained follow-up task and expected findings"}
      }, "required": ["to", "task"]}),
    tool("list_agents", "List subagents with their profile, status, worktree, and reported token usage.",
      %*{"type": "object", "properties": {}}),
    tool("wait_agent", "Wait for the selected subagents and return their status, findings, and reported usage.",
      %*{"type": "object", "properties": {
        "ids": {"type": "array", "items": {"type": "string"}},
        "timeoutMs": {"type": "integer", "minimum": 0, "maximum": SubagentMaxWaitMs}},
        "required": ["ids"]}),
    tool("cancel_agent", "Stop a subagent and return its status.",
      %*{"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]})
  ]

proc subagentResultSummary*(name: string, output: ToolOutput): seq[string] =
  if name notin ["spawn_agent", "send_agent", "list_agents", "wait_agent", "cancel_agent"] or output.isError:
    return
  try:
    let reply = parseJson(collectText(output.content))
    let jobs = if reply.hasKey("agents"): reply["agents"] else: %*[reply]
    if jobs.kind != JArray: return
    for job in jobs:
      let id = job{"id"}.getStr()
      let status = job{"status"}.getStr()
      if not id.startsWith("agent-") or id.len <= 6 or not id[6 .. ^1].allCharsInSet(Digits):
        continue
      if status notin [$saRunning, $saCompleted, $saFailed, $saCancelled, $saTimedOut]:
        continue
      let profile = job{"profile"}.getStr()
      let tokens = job{"usage", "totalTokens"}.getInt()
      let usage = if tokens > 0: " · " & $tokens & " tok" else: ""
      let background = if job{"background"}.getBool(false): " · background" else: ""
      result.add(id & (if profile.len > 0: " · " & profile else: "") & " · " & status & usage & background)
  except CatchableError:
    discard
