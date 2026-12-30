# Sub-agent supervisor: profiles, background jobs, worktrees, structured reports.

import std/[json, jsonutils, monotimes, options, os, osproc, streams, strtabs, strutils, tables, times]
when defined(posix):
  import std/posix
import ./[shared_mutex, config, provider, tools, types, trust, subagent_profiles, worktree, utf8, redaction,
          jsonschema]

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
  SubagentMaxSteers = 16
  SubagentQuestionTimeoutSeconds* = 300
  SubagentMaxQuestionBytes* = 8 * 1024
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

  SpawnPlan = object
    profile: AgentProfile
    task, description: string
    background: bool
    contextMode: SubagentContext
    isolation: SubagentIsolation
    outputSchema: JsonNode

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
    questionWaitStarted: Option[MonoTime]
    questionWaitDuration: Duration
    pending: string
    turns: int
    usage: Usage
    resultText, error, schemaError: string
    stopReason: Option[StopReason]
    structured: JsonNode
    receivedResult, ready: bool
    runsOutstanding, followupCount: int
    runGeneration, steersApplied, steerCount: int
    pendingQuestions: OrderedTable[int, string]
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
    pollLock, ioLock, questionLock: SharedMutex
    closed: bool

proc newSubagentManager*(cwd, agentDir, sessionId: string,
                         safety = SafetySettings(taintData: true, redactSecrets: true)): SubagentManager =
  result = SubagentManager(
    cwd: cwd,
    agentDir: agentDir,
    sessionId: sessionId,
    safety: safety,
    jobs: initOrderedTable[string, SubagentJob](),
    nextId: 0,
    maxIdleWorkers: SubagentMaxIdleWorkers,
    idleTimeoutSeconds: SubagentIdleTimeoutSeconds
  )
  result.pollLock = newSharedMutex()
  result.ioLock = newSharedMutex()
  result.questionLock = newSharedMutex()

proc toolReply(node: JsonNode): ToolOutput =
  ToolOutput(content: @[textBlock(encodeJsonUtf8(node))])

proc subagentToolError(message: string): ToolOutput =
  ToolOutput(content: @[textBlock(message)], isError: true)

proc subagentJobJson(m: SubagentManager, id: string, job: SubagentJob,
                     includeOutput = false, includeQuestions = false): JsonNode =
  result = %*{
    "id": id,
    "status": $job.state,
    "task": job.task,
    "profile": job.profile,
    "background": job.background,
    "turns": job.turns,
    "usage": toJson(job.usage)
  }
  acquire(m.questionLock)
  let questionCount = job.pendingQuestions.len
  let steersApplied = job.steersApplied
  var questionPairs: seq[tuple[id: int, question: string]] = @[]
  if includeQuestions:
    for qid, text in job.pendingQuestions.pairs:
      questionPairs.add((id: qid, question: text))
  release(m.questionLock)
  result["pendingQuestions"] = %questionCount
  result["steersApplied"] = %steersApplied
  if questionPairs.len > 0:
    var questions = newJArray()
    for item in questionPairs:
      questions.add(%*{"id": item.id, "question": item.question})
    result["questions"] = questions
  if job.description.len > 0: result["description"] = %job.description
  if job.stopReason.isSome: result["stopReason"] = %($job.stopReason.get)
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
      "diffStat": job.worktreeSummary.diffStat,
      "merged": job.worktreeSummary.merged,
      "removed": job.worktreeSummary.removed
    }
  if includeOutput and job.receivedResult:
    result["output"] = %job.resultText
    if job.structured != nil and job.structured.kind != JNull:
      result["structured"] = job.structured

proc closeChild(m: SubagentManager, job: SubagentJob, terminate: bool) =
  var child: Process = nil
  acquire(m.ioLock)
  child = job.child
  if not child.isNil:
    job.child = nil
    try:
      # Close stdin first so the worker observes EOF and runs its defer cleanup (sandbox/locks).
      if not child.inputStream.isNil:
        child.inputStream.close()
    except CatchableError:
      discard
  release(m.ioLock)
  if child.isNil: return
  try:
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
    try: child.close()
    except CatchableError: discard
    job.pending.setLen(0)

proc writeChildFrame(m: SubagentManager, job: SubagentJob, frame: JsonNode): bool =
  acquire(m.ioLock)
  defer: release(m.ioLock)
  if m.closed or job.child.isNil:
    return false
  try:
    job.child.inputStream.write(encodeJsonUtf8(frame) & "\n")
    job.child.inputStream.flush()
    true
  except CatchableError:
    false

proc finalizeWorktree(job: SubagentJob) =
  if job.worktreeFinalized:
    return
  if not job.worktree.ok:
    job.worktreeFinalized = true
    return
  if job.worktreeSummary.merged:
    var summary = finalizeWorktree(job.repoCwd, job.worktree, keepIfChanged = false)
    summary.merged = true
    job.worktreeSummary = summary
    job.worktreeFinalized = summary.removed
  else:
    job.worktreeFinalized = true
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
    stopReason: (if job.stopReason.isSome: $job.stopReason.get else: ""),
    error: job.error,
    turns: job.turns,
    usage: usage,
    structured: job.structured,
    worktreeBranch: (if job.worktree.ok: job.worktree.branch else: ""),
    worktreePath: (if job.worktree.ok: job.worktree.path else: "")
  ))

proc finishQuestionWait(job: SubagentJob) =
  if job.questionWaitStarted.isSome:
    job.questionWaitDuration = job.questionWaitDuration + (getMonoTime() - job.questionWaitStarted.get)
    job.questionWaitStarted = none(MonoTime)

proc resetQuestionWait(job: SubagentJob) =
  job.questionWaitStarted = none(MonoTime)
  job.questionWaitDuration = DurationZero

proc stop(m: SubagentManager, job: SubagentJob, state: SubagentState, reason: string) =
  job.state = state
  job.completedAt = getMonoTime()
  job.error = reason
  job.runsOutstanding = 0
  job.results.setLen(0)
  acquire(m.questionLock)
  job.pendingQuestions.clear()
  release(m.questionLock)
  job.finishQuestionWait()
  m.closeChild(job, terminate = true)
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
      of "question":
        if job.state == saRunning:
          var questionText = frame{"question"}.getStr()
          if m.safety.redactSecrets:
            questionText = redactSecrets(questionText).text
          if questionText.len > SubagentMaxQuestionBytes:
            questionText = questionText[0 ..< utf8BoundaryBefore(questionText, SubagentMaxQuestionBytes)] & "…"
          if questionText.len > 0:
            acquire(m.questionLock)
            let wasEmpty = job.pendingQuestions.len == 0
            job.pendingQuestions[frame{"id"}.getInt()] = questionText
            release(m.questionLock)
            if wasEmpty and job.questionWaitStarted.isNone:
              job.questionWaitStarted = some(getMonoTime())
      of "question_closed":
        let qid = frame{"id"}.getInt(-1)
        acquire(m.questionLock)
        if qid >= 0:
          job.pendingQuestions.del(qid)
        let nowEmpty = job.pendingQuestions.len == 0
        release(m.questionLock)
        if nowEmpty:
          job.finishQuestionWait()
      of "steer_ack":
        acquire(m.questionLock)
        job.steersApplied += max(0, frame{"count"}.getInt(0))
        release(m.questionLock)
      of "result":
        acquire(m.questionLock)
        job.pendingQuestions.clear()
        release(m.questionLock)
        job.finishQuestionWait()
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
    job.stopReason = some(parseEnum[StopReason](res.stopReason, srError))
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
      inc job.runGeneration
      job.receivedResult = false
      job.resultText = ""
      job.stopReason = none(StopReason)
      job.error = ""
      job.schemaError = ""
      job.structured = newJNull()
      job.started = getMonoTime()
      job.resetQuestionWait()
      continue
    job.state = case job.stopReason.get(srError)
      of srStop: saCompleted
      of srTimeout: saTimedOut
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

proc evictIdleWorkersLocked(m: SubagentManager) =
  let now = getMonoTime()
  let maxIdle = max(0, m.maxIdleWorkers)
  let ttlSecs = max(0, m.idleTimeoutSeconds)
  var liveIdle: seq[SubagentJob] = @[]
  for job in m.jobs.values:
    if job.state == saRunning or job.child.isNil:
      continue
    if ttlSecs == 0 or (now - job.completedAt).inSeconds >= ttlSecs:
      m.closeChild(job, terminate = false)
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
    m.closeChild(victim, terminate = false)
    if not victim.worktreeFinalized:
      victim.finalizeWorktree()

proc drainUnreportedUsage*(m: SubagentManager): Usage =
  ## Collect any subagent token/cost usage not yet accounted on the parent session.
  if m.isNil:
    return
  acquire(m.pollLock)
  defer: release(m.pollLock)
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

proc pollLocked(m: SubagentManager) =
  for job in m.jobs.values:
    if job.child.isNil: continue
    try:
      m.readWorkerOutput(job)
      m.finishRun(job)
      let code = job.child.peekExitCode()
      if code != -1:
        m.readWorkerOutput(job)
        m.finishRun(job)
        m.closeChild(job, terminate = false)
        if job.state == saRunning:
          job.state = saFailed
          job.completedAt = getMonoTime()
          job.error = "Subagent process exited without a result (exit code " & $code & ")"
          job.runsOutstanding = 0
          job.results.setLen(0)
          acquire(m.questionLock)
          job.pendingQuestions.clear()
          release(m.questionLock)
          job.finishQuestionWait()
          if job.background:
            m.queueReport(job)
        job.finalizeWorktree()
      elif job.state == saRunning:
        let now = getMonoTime()
        if job.questionWaitStarted.isSome:
          if (now - job.questionWaitStarted.get).inSeconds >= SubagentQuestionTimeoutSeconds + 15:
            m.stop(job, saTimedOut, "Subagent question wait exceeded its runtime limit")
        elif (now - job.started - job.questionWaitDuration).inSeconds >= job.timeoutSeconds:
          m.stop(job, saTimedOut, "Subagent exceeded its runtime limit")
    except CatchableError:
      m.stop(job, saFailed, "Could not read the subagent result")
  m.evictIdleWorkersLocked()

proc poll*(m: SubagentManager) =
  if m.isNil:
    return
  acquire(m.pollLock)
  defer: release(m.pollLock)
  m.pollLocked()

proc beginRun*(m: SubagentManager) =
  if m.isNil:
    return
  acquire(m.pollLock)
  defer: release(m.pollLock)
  m.runSpawnCount = 0
  m.pollLocked()

proc endRun*(m: SubagentManager, keepForeground = true) =
  if m.isNil:
    return
  acquire(m.pollLock)
  defer: release(m.pollLock)
  m.pollLocked()
  for job in m.jobs.values:
    if job.state == saRunning and not job.background:
      if keepForeground:
        job.background = true
      else:
        m.stop(job, saCancelled, "Parent run ended")

proc takeReports*(m: SubagentManager): seq[SubagentReport] =
  if m.isNil:
    return
  acquire(m.pollLock)
  defer: release(m.pollLock)
  m.pollLocked()
  result = m.pendingReports
  m.pendingReports.setLen(0)

proc close*(m: SubagentManager) =
  if m.isNil:
    return
  acquire(m.pollLock)
  defer: release(m.pollLock)
  acquire(m.ioLock)
  let alreadyClosed = m.closed
  m.closed = true
  release(m.ioLock)
  if alreadyClosed:
    return
  m.pollLocked()
  for job in m.jobs.values:
    if not job.child.isNil:
      if job.state == saRunning:
        m.stop(job, saCancelled, "Subagent manager closed")
      else:
        m.closeChild(job, terminate = false)
        if not job.worktreeFinalized:
          job.finalizeWorktree()
    elif not job.worktreeFinalized:
      job.finalizeWorktree()

proc spawn*(m: SubagentManager, profile: AgentProfile, task, description: string,
            background: bool, contextMode: SubagentContext, isolation: SubagentIsolation,
            outputSchema: JsonNode,
            prepare: proc(profile: AgentProfile): SubagentRequest {.closure.}): ToolOutput =
  if profile.invalidOutputSchema:
    return subagentToolError("Invalid output_schema for agent profile: " & profile.name)
  if task.len == 0 or task.len > SubagentMaxTaskBytes:
    return subagentToolError("Provide a nonempty task under " & $SubagentMaxTaskBytes & " bytes.")
  var id = ""
  block:
    acquire(m.pollLock)
    defer: release(m.pollLock)
    m.pollLocked()
    if m.closed:
      return subagentToolError("Subagent manager is closed.")
    if m.runSpawnCount >= SubagentMaxPerRun:
      return subagentToolError("Reached the subagent task limit for this run.")
    var running = 0
    for job in m.jobs.values:
      if job.state == saRunning: inc running
    if running >= SubagentMaxConcurrent:
      return subagentToolError("All " & $SubagentMaxConcurrent & " subagent slots are in use. Wait for or cancel a running subagent.")
    inc m.nextId
    id = "agent-" & $m.nextId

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
    runsOutstanding: 1,
    runGeneration: 1,
    pendingQuestions: initOrderedTable[int, string]()
  )
  acquire(m.ioLock)
  try:
    when defined(posix):
      # Other processes launched by the parent must not keep this worker's pipe open.
      for fd in [child.inputHandle(), child.outputHandle()]:
        if fcntl(fd, F_SETFD, FD_CLOEXEC) == -1: raiseOSError(osLastError())
    child.inputStream.write(payload & "\n")
    child.inputStream.flush()
  except CatchableError:
    release(m.ioLock)
    m.closeChild(job, terminate = true)
    job.finalizeWorktree()
    return subagentToolError("Could not send the task to the subagent.")
  release(m.ioLock)
  acquire(m.pollLock)
  defer: release(m.pollLock)
  if m.closed:
    m.closeChild(job, terminate = true)
    job.finalizeWorktree()
    return subagentToolError("Subagent manager is closed.")
  inc m.runSpawnCount
  m.jobs[id] = job
  let replyNode = subagentJobJson(m, id, job)
  toolReply(replyNode)

proc resolveSpawnPlan(profiles: seq[AgentProfile], item: JsonNode):
    tuple[plan: SpawnPlan, error: string] =
  if item.isNil or item.kind != JObject:
    return (SpawnPlan(), "Each task must be an object.")
  let task = item{"task"}.getStr().strip()
  if task.len == 0 or task.len > SubagentMaxTaskBytes:
    return (SpawnPlan(), "Provide a nonempty task under " & $SubagentMaxTaskBytes & " bytes.")
  let profileName = item{"agent"}.getStr("general").strip()
  let profileOpt = findProfile(profiles, profileName)
  if profileOpt.isNone:
    return (SpawnPlan(), "Unknown agent profile: " & profileName)
  let profile = profileOpt.get
  if profile.invalidOutputSchema:
    return (SpawnPlan(), "Invalid output_schema for agent profile: " & profile.name)
  let (contextMode, contextError) = resolveSpawnContext(profile, item{"context"}.getStr(""))
  if contextError.len > 0:
    return (SpawnPlan(), contextError)
  let (isolation, isolationError) = resolveSpawnIsolation(profile, item{"isolation"}.getStr(""))
  if isolationError.len > 0:
    return (SpawnPlan(), isolationError)
  var schemaOpt = profile.outputSchema
  let inputSchema = item{"output_schema"}
  if not inputSchema.isNil and inputSchema.kind != JNull:
    if inputSchema.kind != JObject:
      return (SpawnPlan(), "output_schema must be a JSON object.")
    schemaOpt = some(inputSchema)
  let schemaNode = if schemaOpt.isSome: schemaOpt.get else: newJNull()
  if schemaNode.kind == JObject:
    let unsupported = unsupportedKeywords(schemaNode)
    if unsupported.len > 0:
      return (SpawnPlan(), "output_schema cannot enforce " & unsupported.join("; "))
  (SpawnPlan(
    profile: profile,
    task: task,
    description: item{"description"}.getStr(""),
    background: item{"background"}.getBool(profile.background),
    contextMode: contextMode,
    isolation: isolation,
    outputSchema: schemaNode
  ), "")

proc spawnBatchError(errors: seq[tuple[index: int, error: string]]): ToolOutput =
  var arr = newJArray()
  for item in errors:
    arr.add(%*{"index": item.index, "error": item.error})
  ToolOutput(content: @[textBlock(encodeJsonUtf8(%*{"agents": newJArray(), "errors": arr}))],
    isError: true)

proc spawnFromArgs*(m: SubagentManager, profiles: seq[AgentProfile], args: JsonNode,
                    prepare: proc(profile: AgentProfile, contextMode: SubagentContext,
                                  outputSchema: JsonNode): SubagentRequest {.closure.}): ToolOutput =
  ## Legacy single-task spawn or a batch `tasks` array with all-or-nothing validation.
  let tasksNode = args{"tasks"}
  let batch = not tasksNode.isNil and tasksNode.kind != JNull
  var plans: seq[SpawnPlan] = @[]
  if batch:
    if tasksNode.kind != JArray or tasksNode.len == 0:
      return subagentToolError("tasks must be a nonempty array.")
    if args{"task"}.getStr("").strip().len > 0:
      return subagentToolError("Provide either task or tasks, not both.")
    var planErrors: seq[tuple[index: int, error: string]] = @[]
    for idx in 0 ..< tasksNode.len:
      let (plan, error) = resolveSpawnPlan(profiles, tasksNode[idx])
      if error.len > 0:
        planErrors.add((index: idx, error: error))
      else:
        plans.add(plan)
    if planErrors.len > 0:
      return spawnBatchError(planErrors)
  else:
    let (plan, error) = resolveSpawnPlan(profiles, args)
    if error.len > 0:
      return subagentToolError(error)
    plans.add(plan)

  # Resolve credentials and forked context before starting anything.
  var requests: seq[SubagentRequest] = @[]
  for idx, plan in plans:
    let request = prepare(plan.profile, plan.contextMode, plan.outputSchema)
    var error = request.access.error
    if error.len == 0:
      error = request.contextError
    if error.len > 0:
      if batch:
        return spawnBatchError(@[(index: idx, error: error)])
      return subagentToolError(error)
    requests.add(request)

  var capacity: int
  block:
    acquire(m.pollLock)
    defer: release(m.pollLock)
    m.pollLocked()
    var running = 0
    for job in m.jobs.values:
      if job.state == saRunning:
        inc running
    capacity = min(SubagentMaxConcurrent - running, SubagentMaxPerRun - m.runSpawnCount)
  if plans.len > capacity:
    let message = "Cannot start " & $plans.len & " subagent(s); " &
      $max(0, capacity) & " slot(s) available."
    if batch:
      return spawnBatchError(@[(index: -1, error: message)])
    return subagentToolError(message)

  var agents = newJArray()
  var errors: seq[tuple[index: int, error: string]] = @[]
  for idx, plan in plans:
    let request = requests[idx]
    let output = m.spawn(plan.profile, plan.task, plan.description, plan.background,
      plan.contextMode, plan.isolation, plan.outputSchema,
      prepare = proc(p: AgentProfile): SubagentRequest = request)
    if output.isError:
      if batch:
        errors.add((index: idx, error: collectText(output.content)))
      else:
        return output
      continue
    if batch:
      try:
        agents.add(parseJson(collectText(output.content)))
      except CatchableError:
        errors.add((index: idx, error: "Invalid spawn response"))
    else:
      return output

  var errorArr = newJArray()
  for item in errors:
    errorArr.add(%*{"index": item.index, "error": item.error})
  let reply = %*{"agents": agents, "errors": errorArr}
  ToolOutput(content: @[textBlock(encodeJsonUtf8(reply))], isError: agents.len == 0)

proc sendFollowup*(m: SubagentManager, id, task: string): ToolOutput =
  if task.len == 0 or task.len > SubagentMaxTaskBytes:
    return subagentToolError("Provide a nonempty follow-up under " & $SubagentMaxTaskBytes & " bytes.")
  acquire(m.pollLock)
  defer: release(m.pollLock)
  m.pollLocked()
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
    inc job.runGeneration
    job.resultText = ""
    job.error = ""
    job.schemaError = ""
    job.stopReason = none(StopReason)
    job.structured = newJNull()
    job.turns = 0
    job.reportQueued = false
    job.started = getMonoTime()
    job.resetQuestionWait()
  let preview = if task.len <= 240: task else: task[0 ..< utf8BoundaryBefore(task, 240)] & "…"
  let frame = %*{"type": "followup", "task": task}
  if not m.writeChildFrame(job, frame):
    m.stop(job, saFailed, "Could not send the follow-up to the subagent")
    return subagentToolError("Could not send the follow-up to the subagent.")
  job.task = preview
  inc job.followupCount
  toolReply(subagentJobJson(m, id, job))

proc pendingQuestionCount(m: SubagentManager, job: SubagentJob): int =
  acquire(m.questionLock)
  result = job.pendingQuestions.len
  release(m.questionLock)

proc statusCounts*(m: SubagentManager): tuple[running, waiting: int] =
  ## Lock-ordered (pollLock -> questionLock) fast subagent badge counts for the TUI statusline.
  if m.isNil: return (0, 0)
  acquire(m.pollLock)
  defer: release(m.pollLock)
  if m.closed: return (0, 0)
  for _, job in m.jobs.pairs:
    let qCount = m.pendingQuestionCount(job)
    if qCount > 0:
      inc result.waiting
    elif job.state == saRunning:
      inc result.running

proc sendSteer(m: SubagentManager, id, task: string): ToolOutput =
  if task.len == 0 or task.len > SubagentMaxTaskBytes:
    return subagentToolError("Provide a nonempty steer task under " & $SubagentMaxTaskBytes & " bytes.")
  acquire(m.pollLock)
  defer: release(m.pollLock)
  m.pollLocked()
  if not m.jobs.hasKey(id):
    return subagentToolError("Unknown subagent ID: " & id)
  let job = m.jobs[id]
  if job.child.isNil:
    return subagentToolError("Subagent " & id & " is no longer running.")
  if job.state != saRunning:
    return subagentToolError("Subagent " & id & " is not running; send a follow-up instead.")
  if job.steerCount >= SubagentMaxSteers:
    return subagentToolError("Subagent " & id & " reached its steer limit.")
  let frame = %*{"type": "steer", "task": task, "run": job.runGeneration}
  if not m.writeChildFrame(job, frame):
    m.stop(job, saFailed, "Could not steer the subagent")
    return subagentToolError("Could not steer the subagent.")
  inc job.steerCount
  var reply = subagentJobJson(m, id, job)
  reply["mode"] = %"steer"
  toolReply(reply)

proc answerQuestion(m: SubagentManager, id: string, requestedId: int,
                    hasId: bool, text: string): ToolOutput =
  if text.len == 0 or text.len > SubagentMaxTaskBytes:
    return subagentToolError("Provide a nonempty answer under " & $SubagentMaxTaskBytes & " bytes.")
  acquire(m.pollLock)
  defer: release(m.pollLock)
  m.pollLocked()
  if not m.jobs.hasKey(id):
    return subagentToolError("Unknown subagent ID: " & id)
  let job = m.jobs[id]
  if job.child.isNil or job.state != saRunning:
    return subagentToolError("Subagent " & id & " is not running.")
  var questionId = -1
  acquire(m.questionLock)
  if hasId:
    if job.pendingQuestions.hasKey(requestedId):
      questionId = requestedId
  else:
    for qid in job.pendingQuestions.keys:
      questionId = qid
  release(m.questionLock)
  if questionId < 0:
    return subagentToolError("Subagent " & id & " has no pending question" &
      (if hasId: " with id " & $requestedId else: "") & ".")
  let frame = %*{"type": "answer", "id": questionId, "text": text}
  if not m.writeChildFrame(job, frame):
    m.stop(job, saFailed, "Could not answer the subagent question")
    return subagentToolError("Could not answer the subagent question.")
  acquire(m.questionLock)
  job.pendingQuestions.del(questionId)
  let nowEmpty = job.pendingQuestions.len == 0
  release(m.questionLock)
  if nowEmpty:
    job.finishQuestionWait()
  var reply = subagentJobJson(m, id, job)
  reply["answeredQuestion"] = %questionId
  toolReply(reply)

proc worktreeResultReply(id: string, summary: WorktreeSummary): ToolOutput =
  var payload = %*{
    "id": id,
    "changed": summary.changed,
    "merged": summary.merged,
    "removed": summary.removed,
    "commits": summary.commits,
    "diffStat": summary.diffStat
  }
  if summary.error.len > 0:
    payload["error"] = %summary.error
  if summary.merged or summary.removed:
    return toolReply(payload)
  ToolOutput(content: @[textBlock(encodeJsonUtf8(payload))], isError: true)

proc mergeAgentWorktree*(m: SubagentManager, id: string): ToolOutput =
  ## Integrate a completed worktree subagent's committed changes into the parent.
  acquire(m.pollLock)
  defer: release(m.pollLock)
  m.pollLocked()
  if not m.jobs.hasKey(id):
    return subagentToolError("Unknown subagent ID: " & id)
  let job = m.jobs[id]
  if job.state == saRunning:
    return subagentToolError("Subagent " & id &
      " is still running; wait for it or cancel it before merging.")
  if not job.worktree.ok:
    return subagentToolError("Subagent " & id & " does not have an isolated worktree.")
  if job.worktreeSummary.merged:
    return subagentToolError("Subagent " & id & "'s worktree has already been merged.")
  if job.worktreeSummary.removed:
    return subagentToolError("Subagent " & id & "'s worktree has already been removed.")
  let summary = mergeWorktree(job.repoCwd, job.worktree,
    beforeRemove = proc() = m.closeChild(job, terminate = false))
  job.worktreeSummary = summary
  if summary.removed:
    job.worktreeFinalized = true
  worktreeResultReply(id, summary)

proc discardAgentWorktree*(m: SubagentManager, id: string): ToolOutput =
  ## Remove a completed worktree subagent's changes without merging them.
  ## Also permits retrying cleanup when a prior merge succeeded but worktree
  ## removal failed.
  acquire(m.pollLock)
  defer: release(m.pollLock)
  m.pollLocked()
  if not m.jobs.hasKey(id):
    return subagentToolError("Unknown subagent ID: " & id)
  let job = m.jobs[id]
  if job.state == saRunning:
    return subagentToolError("Subagent " & id &
      " is still running; wait for it or cancel it before discarding.")
  if not job.worktree.ok:
    return subagentToolError("Subagent " & id & " does not have an isolated worktree.")
  if job.worktreeSummary.removed:
    if job.worktreeSummary.merged:
      return subagentToolError("Subagent " & id & "'s worktree has already been merged.")
    return subagentToolError("Subagent " & id & "'s worktree has already been removed.")
  let wasMerged = job.worktreeSummary.merged
  var summary = discardWorktree(job.repoCwd, job.worktree,
    beforeRemove = proc() = m.closeChild(job, terminate = false))
  if wasMerged:
    summary.merged = true
  job.worktreeSummary = summary
  if summary.removed:
    job.worktreeFinalized = true
  worktreeResultReply(id, summary)

proc manage*(m: SubagentManager, name: string, args: JsonNode, abort: AbortFlag): ToolOutput =
  case name
  of "list_agents":
    acquire(m.pollLock)
    defer: release(m.pollLock)
    m.pollLocked()
    var agents = newJArray()
    for id, job in m.jobs.pairs:
      agents.add(subagentJobJson(m, id, job))
    return toolReply(%*{"agents": agents})
  of "send_agent":
    let mode = args{"mode"}.getStr("followup").strip().toLowerAscii()
    case mode
    of "", "followup":
      return m.sendFollowup(args{"to"}.getStr(), args{"task"}.getStr().strip())
    of "steer", "steering":
      return m.sendSteer(args{"to"}.getStr(), args{"task"}.getStr().strip())
    else:
      return subagentToolError("Unknown send mode '" & mode & "'. Use followup or steer.")
  of "answer_agent":
    return m.answerQuestion(args{"to"}.getStr(), args{"id"}.getInt(0),
      args.hasKey("id") and args{"id"}.kind == JInt, args{"text"}.getStr())
  of "cancel_agent":
    acquire(m.pollLock)
    defer: release(m.pollLock)
    m.pollLocked()
    let id = args{"id"}.getStr()
    if not m.jobs.hasKey(id): return subagentToolError("Unknown subagent ID: " & id)
    let job = m.jobs[id]
    if job.state == saRunning:
      m.stop(job, saCancelled, "Subagent cancelled")
    return toolReply(subagentJobJson(m, id, job, includeOutput = true, includeQuestions = true))
  of "get_agent":
    acquire(m.pollLock)
    defer: release(m.pollLock)
    m.pollLocked()
    let id = args{"id"}.getStr()
    if not m.jobs.hasKey(id): return subagentToolError("Unknown subagent ID: " & id)
    return toolReply(subagentJobJson(m, id, m.jobs[id], includeOutput = true, includeQuestions = true))
  of "wait_agent":
    let requested = args{"ids"}
    if requested.isNil or requested.kind != JArray or requested.len == 0:
      return subagentToolError("Provide an array of one or more subagent IDs.")
    var ids: seq[string]
    block:
      acquire(m.pollLock)
      defer: release(m.pollLock)
      m.pollLocked()
      for item in requested:
        let id = item.getStr()
        if not m.jobs.hasKey(id):
          return subagentToolError("Unknown subagent ID: " & id)
        if id notin ids: ids.add(id)
    let timeoutMs = clamp(args{"timeoutMs"}.getInt(SubagentMaxWaitMs), 0, SubagentMaxWaitMs)
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    while true:
      if abort.pollAbort(): return subagentToolError("Waiting for subagents was cancelled.")
      block:
        acquire(m.pollLock)
        defer: release(m.pollLock)
        m.pollLocked()
        var allDone = true
        var hasQuestions = false
        for id in ids:
          if m.jobs[id].state == saRunning:
            allDone = false
          if m.pendingQuestionCount(m.jobs[id]) > 0:
            hasQuestions = true
        if allDone or hasQuestions or getMonoTime() >= deadline:
          var agents = newJArray()
          for id in ids:
            agents.add(subagentJobJson(m, id, m.jobs[id], includeOutput = true, includeQuestions = true))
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
      "Start one worker for a self-contained project task, or several at once with tasks. " &
      "Include the necessary context in each task. Use background for work that can finish after this reply, " &
      "and worktree for parallel writers." & profileHint,
      %*{"type": "object", "properties": {
        "task": {"type": "string", "description": "Self-contained task and expected findings"},
        "tasks": {"type": "array", "description": "Start several workers in one call; provide task or tasks, not both.",
          "items": {"type": "object", "properties": {
            "task": {"type": "string", "description": "Self-contained task and expected findings"},
            "description": {"type": "string", "description": "Short label for the UI"},
            "agent": {"type": "string", "description": "Agent profile (default general)"},
            "background": {"type": "boolean", "description": "Return at once; deliver the report later"},
            "context": {"type": "string", "enum": ["fresh", "fork"], "description": "fresh: task only; fork: inherit this conversation"},
            "isolation": {"type": "string", "enum": ["none", "worktree"], "description": "worktree: run in a separate Git worktree"},
            "output_schema": {"type": "object", "description": "JSON Schema for a structured report"}
          }, "required": ["task"]}},
        "description": {"type": "string", "description": "Short label for the UI"},
        "agent": {"type": "string", "description": "Agent profile (default general)"},
        "background": {"type": "boolean", "description": "Return at once; deliver the report later"},
        "context": {"type": "string", "enum": ["fresh", "fork"], "description": "fresh: task only; fork: inherit this conversation"},
        "isolation": {"type": "string", "enum": ["none", "worktree"], "description": "worktree: run in a separate Git worktree"},
        "output_schema": {"type": "object", "description": "JSON Schema for a structured report"}
      }}),
    tool("send_agent",
      "Send a task to an existing subagent. mode=followup (default) queues it for the next run; " &
      "mode=steer injects guidance into a running worker at its next turn boundary without starting a new run.",
      %*{"type": "object", "properties": {
        "to": {"type": "string", "description": "Subagent ID, for example agent-1"},
        "task": {"type": "string", "description": "Self-contained follow-up or steering message"},
        "mode": {"type": "string", "enum": ["followup", "steer"], "description": "Defaults to followup."}
      }, "required": ["to", "task"]}),
    tool("answer_agent",
      "Answer a pending question from a subagent. Omit id to answer the newest question, then call wait_agent again.",
      %*{"type": "object", "properties": {
        "to": {"type": "string", "description": "Subagent ID, for example agent-1"},
        "id": {"type": "integer", "description": "Question id from wait_agent or list_agents"},
        "text": {"type": "string", "description": "Answer text delivered to the child"}
      }, "required": ["to", "text"]}),
    tool("list_agents", "List subagents with their profile, status, worktree, pending questions, and reported token usage.",
      %*{"type": "object", "properties": {}}),
    tool("get_agent", "Inspect a single subagent's current status, output, structured report, worktree, pending questions, and token usage without waiting.",
      %*{"type": "object", "properties": {"id": {"type": "string", "description": "Subagent ID, for example agent-1"}}, "required": ["id"]}),
    tool("wait_agent", "Wait for the selected subagents and return their status, findings, pending questions, and reported usage. " &
      "Returns early when a requested subagent asks a question.",
      %*{"type": "object", "properties": {
        "ids": {"type": "array", "items": {"type": "string"}},
        "timeoutMs": {"type": "integer", "minimum": 0, "maximum": SubagentMaxWaitMs}},
        "required": ["ids"]}),
    tool("cancel_agent", "Stop a subagent and return its status.",
      %*{"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]})
  ]

proc subagentResultSummary*(name: string, output: ToolOutput): seq[string] =
  if name notin ["spawn_agent", "send_agent", "answer_agent", "list_agents", "get_agent", "wait_agent", "cancel_agent"]:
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
      let mode = if job{"mode"}.getStr() == "steer": " · steer" else: ""
      let pending = job{"pendingQuestions"}.getInt(0)
      let questions = if pending > 0: " · ?" & $pending else: ""
      result.add(id & (if profile.len > 0: " · " & profile else: "") & " · " & status &
        mode & questions & usage & background)
    let errors = reply{"errors"}
    if errors != nil and errors.kind == JArray:
      for item in errors:
        let errorText = item{"error"}.getStr()
        if errorText.len > 0:
          result.add("spawn error · " & errorText)
  except CatchableError:
    discard
