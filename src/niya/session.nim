# Pi v3 compatible JSONL tree session manager (persistence, branching, resume, fork, and compaction).

import std/[algorithm, json, locks, monotimes, options, os, random, sets, strutils, tables, tempfiles, times]
when defined(windows):
  import std/winlean
else:
  from std/posix import EINTR, EAGAIN, EWOULDBLOCK
import ./[types, config, utf8, storage_paths]

const SessionFormatVersion* = 3

type
  SessionLock = object
    when defined(windows):
      handle: Handle
    else:
      file: File

  SessionEntryKind* = enum
    sekMessage = "message"
    sekModelChange = "model_change"
    sekThinkingChange = "thinking_level_change"
    sekCompaction = "compaction"
    sekSessionInfo = "session_info"
    sekLabel = "label"
    sekOpaque = "opaque"

  SessionEntry* = object
    id*: string
    parentId*: string
    timestamp*: string
    case kind*: SessionEntryKind
    of sekMessage:
      message*: AgentMessage
    of sekModelChange:
      provider*: string
      modelId*: string
    of sekThinkingChange:
      thinkingLevel*: ThinkingLevel
    of sekCompaction:
      summary*: string
      firstKeptEntryId*: string
      tokensBefore*: int
      compactionUsage*: Usage
    of sekSessionInfo:
      name*: string
    of sekLabel:
      targetId*: string
      label*: Option[string]
    of sekOpaque:
      original*: JsonNode

  SessionSummaryInfo* = object
    id*: string
    filePath*: string
    cwd*: string
    timestamp*: string
    displayName*: string
    messageCount*: int
    modifiedTime*: Time

  ActiveContextSnapshot* = tuple[
    messages: seq[AgentMessage],
    lastModel: Option[tuple[provider, modelId: string]],
    lastThinking: Option[ThinkingLevel]
  ]

  SessionManager* = ref object
    id*: string
    cwd*: string
    parentSessionPath*: string
    filePath*: string
    persist*: bool
    createdAtIso*: string
    displayName*: string
    entries*: seq[SessionEntry]
    indexById*: Table[string, int]
    leafId*: string
    totalUsage*: Usage
    auxUsage*: Usage
    diagnostics*: seq[string]
    writer: SessionLock
    needsLineBreak: bool
    closed: bool
    revision: int
    cachedContextValid: bool
    cachedContextRev: int
    cachedLeafId: string
    cachedEntryCount: int
    cachedContext: ActiveContextSnapshot

proc `=destroy`(lock: SessionLock) =
  when defined(windows):
    if lock.handle != 0:
      discard closeHandle(lock.handle)
  else:
    if not lock.file.isNil:
      lock.file.close()

proc `=copy`(dest: var SessionLock, source: SessionLock) {.error.}

when not defined(windows):
  proc sessionFlock(fd, operation: cint): cint {.importc: "flock", header: "<sys/file.h>".}

proc lockFile(path, busyMessage: string, waitMs = 0): SessionLock =
  # Keep the sidecar so waiters always contend on the same file. The OS
  # releases the lock even if the writer is killed.
  createStorageDir(parentDir(path))
  when not defined(windows):
    result.file = open(path, fmAppend)
  let deadline = getMonoTime() + initDuration(milliseconds = waitMs)
  while true:
    when defined(windows):
      let handle = createFileW(newWideCString(storagePath(path)), GENERIC_WRITE, 0, nil,
                               OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0)
      if handle != INVALID_HANDLE_VALUE:
        result.handle = handle
        return
      let error = osLastError()
      const SharingViolation = 32
      if error.int32 != SharingViolation:
        raiseOSError(error, path)
    else:
      const ExclusiveNonBlocking = 2 or 4
      if sessionFlock(cint(result.file.getOsFileHandle()), ExclusiveNonBlocking) == 0:
        return
      let error = osLastError()
      if error.int32 == EINTR:
        continue
      if error.int32 notin [EAGAIN, EWOULDBLOCK]:
        raiseOSError(error, path)
    if getMonoTime() >= deadline:
      raise newException(IOError, busyMessage)
    sleep(20)

proc deleteClosedSession*(path: string) =
  ## A different process may have reopened the log during HTTP shutdown.
  let lockPath = path & ".lock"
  block:
    let writer {.used.} = lockFile(lockPath, "Session reopened for writing: " & path)
    let files = storagePath(path & ".files")
    if symlinkExists(files): removeFile(files)
    elif dirExists(files): removeDir(files)
    for suffix in [".leaf", ".goal", ".plan", ".usage", ""]:
      let item = storagePath(path & suffix)
      if fileExists(item) or symlinkExists(item): removeFile(item)
  removeFile(storagePath(lockPath))

proc acquireWriter(sm: SessionManager) =
  if sm.closed:
    raise newException(IOError, "Session is closed: " & sm.filePath)
  when defined(windows):
    if sm.writer.handle != 0: return
  else:
    if not sm.writer.file.isNil: return
  sm.writer = lockFile(sm.filePath & ".lock", "Session is already open for writing: " & sm.filePath)

proc close*(sm: SessionManager) =
  if not sm.isNil:
    reset(sm.writer)
    sm.closed = true

var rngLock: Lock
initLock(rngLock)
var rngInitialized = false

proc ensureRngLocked() =
  if not rngInitialized:
    randomize()
    rngInitialized = true

proc genShortId*(): string =
  ## Generate an 8-character lowercase hex entry ID matching Pi's session entries.
  const hexChars = "0123456789abcdef"
  result = newString(8)
  acquire(rngLock)
  try:
    ensureRngLocked()
    for i in 0 ..< 8:
      result[i] = hexChars[rand(15)]
  finally:
    release(rngLock)

proc genSessionUuid*(): string =
  ## Generate a random v4-style UUID for session headers and filenames.
  const hexChars = "0123456789abcdef"
  let lengths = [8, 4, 4, 4, 12]
  var parts: seq[string] = @[]
  acquire(rngLock)
  try:
    ensureRngLocked()
    for segLen in lengths:
      var s = newString(segLen)
      for i in 0 ..< segLen:
        s[i] = hexChars[rand(15)]
      parts.add(s)
  finally:
    release(rngLock)
  parts[2][0] = '4'
  parts.join("-")

proc sanitizeCwdBucket*(cwd: string): string =
  ## Encode workspace directory as `--<sanitized-path>--` matching Pi's session folder convention.
  var clean = normalizedPath(cwd).strip(chars = {'/', '\\'}, leading = true, trailing = true)
  var buf = newStringOfCap(clean.len + 4)
  buf.add("--")
  for ch in clean:
    if ch in {'/', '\\', ':'}:
      buf.add('-')
    else:
      buf.add(ch)
  buf.add("--")
  buf

proc resolveSessionsRoot*(cfg: ConfigBundle, cliSessionDir = ""): string =
  ## Resolve root sessions directory (--session-dir -> $NIYA_SESSION_DIR -> settings.sessionDir -> ~/.niya/agent/sessions).
  if cliSessionDir.strip().len > 0:
    return resolvePathFrom(cliSessionDir, cfg.cwd)
  let envDir = getEnv("NIYA_SESSION_DIR").strip()
  if envDir.len > 0:
    return resolvePathFrom(envDir, cfg.cwd)
  if cfg.settings.sessionDir.len > 0:
    return cfg.settings.sessionDir
  cfg.agentDir / "sessions"

proc entryToJson*(e: SessionEntry): JsonNode =
  ## Serialize a session entry in the JSONL format shared with Pi.
  let parent = if e.parentId.len > 0: %e.parentId else: newJNull()
  if e.kind == sekOpaque:
    result = e.original.copy()
    result["id"] = %e.id
    result["parentId"] = parent
    return
  result = %*{
    "type": $e.kind,
    "id": e.id,
    "parentId": parent,
    "timestamp": e.timestamp
  }
  case e.kind
  of sekMessage:
    result["message"] = e.message.toJson()
  of sekModelChange:
    result["provider"] = %e.provider
    result["modelId"] = %e.modelId
  of sekThinkingChange:
    result["thinkingLevel"] = %($e.thinkingLevel)
  of sekCompaction:
    result["summary"] = %e.summary
    result["firstKeptEntryId"] = %e.firstKeptEntryId
    result["tokensBefore"] = %e.tokensBefore
    if e.compactionUsage.totalTokens > 0 or e.compactionUsage.inputTokens > 0 or
        e.compactionUsage.outputTokens > 0 or e.compactionUsage.costTotal > 0:
      result["usage"] = e.compactionUsage.toJson()
  of sekSessionInfo:
    result["name"] = %e.name
  of sekLabel:
    result["targetId"] = %e.targetId
    if e.label.isSome:
      result["label"] = %e.label.get
  of sekOpaque:
    discard

proc parseEntryJson(node: JsonNode): Option[SessionEntry] =
  if node.isNil or node.kind != JObject:
    return none(SessionEntry)
  let t = node{"type"}.getStr("")
  let id = node{"id"}.getStr("")
  if id.len == 0 or t.len == 0:
    return none(SessionEntry)
  let pid = if node.hasKey("parentId") and node["parentId"].kind == JString:
    node["parentId"].getStr()
  else:
    ""
  let ts = node{"timestamp"}.getStr("")
  template opaqueEntry(): untyped =
    some(SessionEntry(id: id, parentId: pid, timestamp: ts, kind: sekOpaque, original: node))

  case t
  of "message":
    let msgOpt = parseAgentMessage(node{"message"})
    if msgOpt.isNone:
      return opaqueEntry()
    some(SessionEntry(id: id, parentId: pid, timestamp: ts, kind: sekMessage, message: msgOpt.get))
  of "model_change":
    some(SessionEntry(
      id: id, parentId: pid, timestamp: ts, kind: sekModelChange,
      provider: node{"provider"}.getStr(""),
      modelId: node{"modelId"}.getStr("")
    ))
  of "thinking_level_change":
    some(SessionEntry(
      id: id, parentId: pid, timestamp: ts, kind: sekThinkingChange,
      thinkingLevel: parseThinkingLevel(node{"thinkingLevel"}.getStr("medium"))
    ))
  of "compaction":
    let compUsage = if node.hasKey("usage") and node["usage"].kind == JObject:
      parseUsage(node["usage"])
    else:
      Usage()
    some(SessionEntry(
      id: id, parentId: pid, timestamp: ts, kind: sekCompaction,
      summary: node{"summary"}.getStr(""),
      firstKeptEntryId: node{"firstKeptEntryId"}.getStr(id),
      tokensBefore: node{"tokensBefore"}.getInt(0),
      compactionUsage: compUsage
    ))
  of "session_info":
    some(SessionEntry(
      id: id, parentId: pid, timestamp: ts, kind: sekSessionInfo,
      name: node{"name"}.getStr("")
    ))
  of "label":
    let label = node{"label"}
    some(SessionEntry(
      id: id, parentId: pid, timestamp: ts, kind: sekLabel,
      targetId: node{"targetId"}.getStr(""),
      label: (if not label.isNil and label.kind == JString: some(label.getStr()) else: none(string))
    ))
  else:
    opaqueEntry()

proc sessionHeaderToJson*(sm: SessionManager): JsonNode =
  result = %*{
    "type": "session",
    "version": SessionFormatVersion,
    "id": sm.id,
    "timestamp": sm.createdAtIso,
    "cwd": sm.cwd
  }
  if sm.parentSessionPath.len > 0:
    result["parentSession"] = %sm.parentSessionPath

proc auxUsagePath(sm: SessionManager): string =
  ## Sidecar path storing auxiliary session usage (goal verifier, subagents, failed compactions).
  if sm.isNil or sm.filePath.len == 0: "" else: sm.filePath & ".usage"

proc addUsageTo(dest: var Usage, delta: Usage) =
  dest.inputTokens += delta.inputTokens
  dest.outputTokens += delta.outputTokens
  dest.cacheReadTokens += delta.cacheReadTokens
  dest.cacheWriteTokens += delta.cacheWriteTokens
  dest.totalTokens += delta.totalTokens
  dest.costTotal += delta.costTotal

proc recordAuxiliaryUsage*(sm: SessionManager, usage: Usage) =
  ## Add auxiliary token/cost usage (goal verifier, subagents, failed compactions) and persist sidecar.
  if sm.isNil:
    return
  if usage.totalTokens == 0 and usage.inputTokens == 0 and usage.outputTokens == 0 and usage.costTotal == 0.0:
    return
  addUsageTo(sm.auxUsage, usage)
  addUsageTo(sm.totalUsage, usage)
  let path = sm.auxUsagePath()
  if not sm.persist or path.len == 0:
    return
  try:
    let stPath = storagePath(path)
    createStorageDir(parentDir(stPath))
    let (f, temporary) = createTempFile(".niya-usage-", "", parentDir(stPath))
    try:
      try:
        f.writeLine(encodeJsonUtf8(%*{"version": 1, "usage": sm.auxUsage.toJson()}))
        f.flushFile()
      finally:
        f.close()
      moveFile(temporary, stPath)
    finally:
      if fileExists(temporary): removeFile(temporary)
  except CatchableError:
    discard

proc promptIdentityPath*(sm: SessionManager): string =
  ## Sidecar path for the prompt-cache identity; Pi ignores this file.
  if sm.isNil or sm.filePath.len == 0: "" else: sm.filePath & ".prompt-identity"

proc readPromptIdentity*(sm: SessionManager): string =
  ## Last recorded system-prompt/tool identity for this session, or "".
  let path = storagePath(sm.promptIdentityPath())
  if path.len == 0 or not fileExists(path):
    return ""
  try:
    let node = parseFile(path)
    node{"hash"}.getStr("")
  except CatchableError:
    ""

proc writePromptIdentity*(sm: SessionManager, identity: string): bool =
  ## Record the identity beside the JSONL so a resume can detect prefix drift.
  ## Read-only sessions (`--no-session`) never write the sidecar.
  if sm.isNil or not sm.persist:
    return false
  let path = sm.promptIdentityPath()
  if path.len == 0 or identity.len == 0:
    return false
  try:
    writeFile(storagePath(path), $ %*{"version": 1, "hash": identity})
    true
  except CatchableError:
    false

proc flushSessionFile(file: File, path: string) =
  proc fflush(stream: File): cint {.importc, header: "<stdio.h>".}
  if fflush(file) != 0:
    raise newException(IOError, "Could not flush session data: " & path)

proc writeHeaderIfNeeded(sm: SessionManager) =
  let path = storagePath(sm.filePath)
  if not sm.persist or path.len == 0 or fileExists(path):
    return
  let (f, temporary) = createTempFile(".niya-session-", "", storagePath(parentDir(sm.filePath)))
  try:
    try:
      f.writeLine(encodeJsonUtf8(sm.sessionHeaderToJson()))
      flushSessionFile(f, sm.filePath)
    finally:
      f.close()
    moveFile(temporary, path)
  finally:
    if fileExists(temporary): removeFile(temporary)

proc appendRawEntry(sm: SessionManager, entry: SessionEntry) =
  var e = entry
  while sm.indexById.hasKey(e.id):
    e.id = genShortId()
  if sm.persist:
    sm.acquireWriter()
    sm.writeHeaderIfNeeded()
    let f = open(storagePath(sm.filePath), fmAppend)
    defer: f.close()
    let separator = if sm.needsLineBreak: "\n" else: ""
    # If this write fails partway, the next append still starts on a fresh line.
    sm.needsLineBreak = true
    f.write(separator & encodeJsonUtf8(entryToJson(e)) & "\n")
    flushSessionFile(f, sm.filePath)
    sm.needsLineBreak = false
  sm.indexById[e.id] = sm.entries.len
  sm.entries.add(e)
  sm.leafId = e.id
  inc sm.revision
  sm.cachedContextValid = false

  if e.kind == sekMessage and e.message.role == mrAssistant:
    sm.totalUsage.inputTokens += e.message.usage.inputTokens
    sm.totalUsage.outputTokens += e.message.usage.outputTokens
    sm.totalUsage.cacheReadTokens += e.message.usage.cacheReadTokens
    sm.totalUsage.cacheWriteTokens += e.message.usage.cacheWriteTokens
    sm.totalUsage.totalTokens += e.message.usage.totalTokens
    sm.totalUsage.costTotal += e.message.usage.costTotal
  elif e.kind == sekSessionInfo and e.name.len > 0:
    sm.displayName = e.name

proc findSessionByExactId*(sessionsRoot, cwd, id: string): Option[string]

proc lockSessionCatalog(sessionsRoot, cwd: string): SessionLock =
  let path = sessionsRoot / sanitizeCwdBucket(cwd) / ".niya-session-catalog.lock"
  lockFile(path, "Session directory is busy: " & parentDir(path), waitMs = 5000)

proc createSessionManager(
  cwd: string,
  sessionsRoot: string,
  persist = true,
  customSessionId = "",
  sessionName = "",
  parentSessionPath = ""
): SessionManager =
  if customSessionId.contains({'/', '\\', ':', '\0'}) or customSessionId.strip() in [".", ".."]:
    raise newException(ValueError, "Invalid session ID")
  let sid = if customSessionId.strip().len > 0: customSessionId.strip() else: genSessionUuid()
  let tsIso = nowIsoUtc()
  let fileStamp = now().utc.format("yyyyMMdd'T'HHmmss")
  let bucketDir = sessionsRoot / sanitizeCwdBucket(cwd)
  var fpath = ""
  if persist:
    fpath = bucketDir / (fileStamp & "_" & sid & ".jsonl")
    while fileExists(storagePath(fpath)):
      fpath = bucketDir / (fileStamp & "-" & genShortId() & "_" & sid & ".jsonl")

  result = SessionManager(
    id: sid,
    cwd: normalizedPath(cwd),
    parentSessionPath: parentSessionPath,
    filePath: fpath,
    persist: persist,
    createdAtIso: tsIso,
    displayName: sessionName,
    entries: @[],
    indexById: initTable[string, int](),
    leafId: "",
    totalUsage: Usage()
  )
  if persist and customSessionId.strip().len > 0:
    result.acquireWriter()
    result.writeHeaderIfNeeded()
  if sessionName.strip().len > 0:
    result.appendRawEntry(SessionEntry(
      id: genShortId(),
      parentId: "",
      timestamp: nowIsoUtc(),
      kind: sekSessionInfo,
      name: sessionName.strip()
    ))

proc newSessionManager*(cwd, sessionsRoot: string, persist = true, customSessionId = "",
                        sessionName = "", parentSessionPath = ""): SessionManager =
  ## Automatically named sessions only write a log when they receive an entry.
  let id = customSessionId.strip()
  if persist and id.len > 0:
    let catalog {.used.} = lockSessionCatalog(sessionsRoot, cwd)
    if findSessionByExactId(sessionsRoot, cwd, id).isSome:
      raise newException(IOError, "Session already exists with ID: " & id)
    return createSessionManager(cwd, sessionsRoot, persist, id, sessionName, parentSessionPath)
  createSessionManager(cwd, sessionsRoot, persist, id, sessionName, parentSessionPath)

const IncompleteToolResultText* = "[recovered] Tool call was interrupted before a result was recorded."

proc repairIncompleteToolTransactions*(messages: seq[AgentMessage]): tuple[
  messages: seq[AgentMessage], repaired: int] {.gcsafe.}

proc loadSessionFile*(path: string, persist = true): SessionManager =
  ## Load an existing Pi v3 JSONL session file and reconstruct its tree and leaf state.
  let expanded = expandStoragePath(path)
  var writer: SessionLock
  if persist:
    writer = lockFile(expanded & ".lock", "Session is already open for writing: " & expanded)
  # Older versions could write raw bytes from files or command output into JSONL.
  let bytes = readFile(storagePath(expanded))
  let raw = replaceInvalidUtf8(stripUtf8Bom(bytes))
  let lines = raw.replace("\r\n", "\n").split('\n')

  result = SessionManager(
    id: genSessionUuid(),
    cwd: getCurrentDir(),
    filePath: expanded,
    persist: persist,
    createdAtIso: nowIsoUtc(),
    entries: @[],
    indexById: initTable[string, int](),
    leafId: "",
    totalUsage: Usage(),
    writer: move(writer),
    needsLineBreak: bytes.len > 0 and bytes[^1] != '\n'
  )

  var firstMalformed = 0
  var malformed = 0
  for index, line in lines.pairs:
    let trimmed = line.strip()
    if trimmed.len == 0:
      continue
    let node = try: parseJson(trimmed) except JsonParsingError:
      if firstMalformed == 0: firstMalformed = index + 1
      inc malformed
      continue
    if node.kind != JObject:
      continue
    if node{"type"}.getStr("") == "session":
      result.id = node{"id"}.getStr(result.id)
      result.cwd = node{"cwd"}.getStr(result.cwd)
      result.createdAtIso = node{"timestamp"}.getStr(result.createdAtIso)
      result.parentSessionPath = node{"parentSession"}.getStr("")
      continue

    let parsed = parseEntryJson(node)
    if parsed.isSome:
      let e = parsed.get
      result.indexById[e.id] = result.entries.len
      result.entries.add(e)
      result.leafId = e.id
      if e.kind == sekSessionInfo and e.name.len > 0:
        result.displayName = e.name
      elif e.kind == sekMessage and e.message.role == mrAssistant:
        addUsageTo(result.totalUsage, e.message.usage)
      elif e.kind == sekCompaction:
        addUsageTo(result.totalUsage, e.compactionUsage)

  let usageSidecar = storagePath(expanded & ".usage")
  if fileExists(usageSidecar):
    try:
      let uNode = parseFile(usageSidecar)
      if uNode.kind == JObject and uNode.hasKey("usage") and uNode["usage"].kind == JObject:
        result.auxUsage = parseUsage(uNode["usage"])
        addUsageTo(result.totalUsage, result.auxUsage)
    except CatchableError:
      discard

  # Keep Niya's branch cursor outside Pi's append-only JSONL. Ignore stale cursors
  # when a different process has appended to the file.
  if malformed > 0:
    result.diagnostics.add("Skipped " & $malformed & " malformed session record(s) in " & expanded &
      " (first at line " & $firstMalformed & ")")
  let cursorPath = storagePath(expanded & ".leaf")
  if result.entries.len > 0 and fileExists(cursorPath):
    try:
      let cursor = parseFile(cursorPath)
      let selected = cursor{"leafId"}.getStr("")
      if cursor{"lastEntryId"}.getStr("") == result.leafId and cursor{"size"}.getBiggestInt(-1) == bytes.len and
          (selected.len == 0 or result.indexById.hasKey(selected)):
        result.leafId = selected
    except CatchableError:
      discard

  var cur = result.leafId
  var seen = initHashSet[string]()
  var revBranch: seq[SessionEntry] = @[]
  while cur.len > 0 and result.indexById.hasKey(cur) and not seen.containsOrIncl(cur):
    let e = result.entries[result.indexById[cur]]
    revBranch.add(e)
    cur = e.parentId
  var branch = newSeqOfCap[SessionEntry](revBranch.len)
  for idx in countdown(revBranch.high, 0):
    branch.add(revBranch[idx])
  var latestCompactionIdx = -1
  for i, e in branch.pairs:
    if e.kind == sekCompaction:
      latestCompactionIdx = i
  var rawActive: seq[AgentMessage] = @[]
  if latestCompactionIdx >= 0:
    let comp = branch[latestCompactionIdx]
    var keepFrom = latestCompactionIdx + 1
    if comp.firstKeptEntryId != comp.id:
      for j in 0 ..< latestCompactionIdx:
        if branch[j].id == comp.firstKeptEntryId:
          keepFrom = j
          break
    for j in keepFrom ..< branch.len:
      if j == latestCompactionIdx: continue
      if branch[j].kind == sekMessage and branch[j].message.role != mrSystem:
        rawActive.add(branch[j].message)
  else:
    for e in branch:
      if e.kind == sekMessage and e.message.role != mrSystem:
        rawActive.add(e.message)
  let (_, repairedCalls) = repairIncompleteToolTransactions(rawActive)
  if repairedCalls > 0:
    result.diagnostics.add("Recovered " & $repairedCalls &
      " incomplete tool call(s) missing tool results on the active branch")

proc reopenSession*(sm: SessionManager, path: string): SessionManager =
  if cmpPaths(sm.filePath, expandStoragePath(path)) == 0:
    return sm
  loadSessionFile(path, persist = sm.persist)

proc appendMessage*(sm: SessionManager, msg: AgentMessage): string =
  ## Append a message node as a child of the current leaf and return its entry ID.
  let e = SessionEntry(
    id: genShortId(),
    parentId: sm.leafId,
    timestamp: nowIsoUtc(),
    kind: sekMessage,
    message: msg
  )
  sm.appendRawEntry(e)
  sm.leafId

proc appendModelChange*(sm: SessionManager, provider, modelId: string) =
  sm.appendRawEntry(SessionEntry(
    id: genShortId(),
    parentId: sm.leafId,
    timestamp: nowIsoUtc(),
    kind: sekModelChange,
    provider: provider,
    modelId: modelId
  ))

proc appendThinkingChange*(sm: SessionManager, level: ThinkingLevel) =
  sm.appendRawEntry(SessionEntry(
    id: genShortId(),
    parentId: sm.leafId,
    timestamp: nowIsoUtc(),
    kind: sekThinkingChange,
    thinkingLevel: level
  ))

proc appendSessionName*(sm: SessionManager, name: string) =
  sm.appendRawEntry(SessionEntry(
    id: genShortId(),
    parentId: sm.leafId,
    timestamp: nowIsoUtc(),
    kind: sekSessionInfo,
    name: name
  ))

proc openNamedSession*(cwd, sessionsRoot, id: string, name = ""): SessionManager =
  ## Hold the workspace catalog lock through lookup and reservation of a new ID.
  var existingPath: string
  block:
    let catalog {.used.} = lockSessionCatalog(sessionsRoot, cwd)
    let found = findSessionByExactId(sessionsRoot, cwd, id)
    if found.isNone:
      return createSessionManager(cwd, sessionsRoot, customSessionId = id, sessionName = name)
    existingPath = found.get
  result = loadSessionFile(existingPath)
  let title = name.strip()
  if title.len > 0 and title != result.displayName:
    result.appendSessionName(title)

proc appendCompaction*(sm: SessionManager, summary, firstKeptEntryId: string, tokensBefore: int,
                       usage = Usage()): string =
  ## Append a context compaction summary entry on the active branch.
  var id = genShortId()
  while id in sm.indexById:
    id = genShortId()
  let kept = if firstKeptEntryId.len > 0: firstKeptEntryId else: id
  sm.appendRawEntry(SessionEntry(
    id: id,
    parentId: sm.leafId,
    timestamp: nowIsoUtc(),
    kind: sekCompaction,
    summary: summary,
    firstKeptEntryId: kept,
    tokensBefore: tokensBefore,
    compactionUsage: usage
  ))
  addUsageTo(sm.totalUsage, usage)
  sm.leafId

proc branchTo*(sm: SessionManager, targetEntryId: string): bool =
  ## Move the active leaf pointer to an earlier entry (or "" for a fresh root branch).
  if targetEntryId.len > 0 and not sm.indexById.hasKey(targetEntryId):
    return false
  let path = storagePath(sm.filePath)
  if sm.persist and sm.entries.len > 0 and fileExists(path):
    sm.acquireWriter()
    let (f, temporary) = createTempFile(".niya-leaf-", "", storagePath(parentDir(sm.filePath)))
    try:
      try:
        f.writeLine(encodeJsonUtf8(%*{"leafId": targetEntryId, "lastEntryId": sm.entries[^1].id,
          "size": getFileSize(path)}))
        flushSessionFile(f, sm.filePath & ".leaf")
      finally:
        f.close()
      moveFile(temporary, storagePath(sm.filePath & ".leaf"))
    finally:
      if fileExists(temporary): removeFile(temporary)
  sm.leafId = targetEntryId
  inc sm.revision
  sm.cachedContextValid = false
  true

proc pathTo*(sm: SessionManager, entryId: string): seq[SessionEntry] =
  ## Root-to-entry path. A missing id or a cycle stops at the last valid entry.
  var rev: seq[SessionEntry] = @[]
  var cur = entryId
  var seen = initHashSet[string]()
  while cur.len > 0 and sm.indexById.hasKey(cur) and not seen.containsOrIncl(cur):
    let e = sm.entries[sm.indexById[cur]]
    rev.add(e)
    cur = e.parentId
  for i in countdown(rev.high, 0):
    result.add(rev[i])

proc activeBranchEntries*(sm: SessionManager): seq[SessionEntry] =
  ## Walk parent links from the active leaf and return entries in chronological order.
  sm.pathTo(sm.leafId)

proc repairIncompleteToolTransactions*(messages: seq[AgentMessage]): tuple[
    messages: seq[AgentMessage], repaired: int] {.gcsafe.} =
  ## Ensure every assistant toolCall block is followed by a matching toolResult message
  ## and drop orphaned toolResult messages (e.g. from compaction boundaries or duplicate recovery).
  result.messages = newSeqOfCap[AgentMessage](messages.len)
  var i = 0
  while i < messages.len:
    let msg = messages[i]
    if msg.role == mrToolResult:
      # Orphaned toolResult with no immediately preceding matching assistant toolCall.
      inc i
      continue
    result.messages.add(msg)
    inc i
    if msg.role != mrAssistant:
      continue
    let calls = collectToolCalls(msg.assistantBlocks)
    if calls.len == 0:
      continue
    var expectedIds, seenIds: HashSet[string]
    for call in calls:
      if call.id.len > 0: expectedIds.incl(call.id)
    while i < messages.len and messages[i].role == mrToolResult:
      let id = messages[i].toolCallId
      if id in expectedIds and id notin seenIds:
        seenIds.incl(id)
        result.messages.add(messages[i])
      inc i
    for tc in calls:
      if tc.id.len > 0 and tc.id notin seenIds:
        result.messages.add(newToolResultMessage(tc.id, tc.name, ToolOutput(
          content: @[textBlock(IncompleteToolResultText)],
          isError: true
        )))
        seenIds.incl(tc.id)
        inc result.repaired

proc trailingIncompleteToolCalls*(sm: SessionManager): seq[ContentBlock] =
  ## Return toolCall blocks on the trailing assistant turn that have no recorded toolResult yet.
  let branch = sm.activeBranchEntries()
  if branch.len == 0:
    return @[]
  var seenResults = initHashSet[string]()
  var i = branch.high
  while i >= 0:
    let e = branch[i]
    if e.kind != sekMessage:
      if e.kind == sekCompaction:
        return @[]
      dec i
      continue
    case e.message.role
    of mrToolResult:
      if e.message.toolCallId.len > 0:
        seenResults.incl(e.message.toolCallId)
      dec i
    of mrAssistant:
      for tc in collectToolCalls(e.message.assistantBlocks):
        if tc.id.len > 0 and tc.id notin seenResults:
          seenResults.incl(tc.id)
          result.add(tc)
      return
    of mrUser, mrSystem:
      return

proc buildActiveContext*(sm: SessionManager): ActiveContextSnapshot =
  ## Reconstruct LLM-ready message history from the active branch, honoring the latest CompactionEntry.
  if sm.cachedContextValid and sm.cachedContextRev == sm.revision and
      sm.cachedLeafId == sm.leafId and sm.cachedEntryCount == sm.entries.len:
    return sm.cachedContext

  let branch = sm.activeBranchEntries()
  var lastModel = none(tuple[provider, modelId: string])
  var lastThinking = none(ThinkingLevel)
  var latestCompactionIdx = -1

  for i, e in branch.pairs:
    case e.kind
    of sekModelChange:
      lastModel = some((e.provider, e.modelId))
    of sekThinkingChange:
      lastThinking = some(e.thinkingLevel)
    of sekCompaction:
      latestCompactionIdx = i
    else:
      discard

  var msgs: seq[AgentMessage] = @[]
  if latestCompactionIdx >= 0:
    let comp = branch[latestCompactionIdx]
    msgs.add(newUserMessage("<conversation_summary>\nSummary of earlier conversation context:\n" &
                            comp.summary & "\n</conversation_summary>"))
    var keepFrom = latestCompactionIdx + 1
    if comp.firstKeptEntryId != comp.id:
      for j in 0 ..< latestCompactionIdx:
        if branch[j].id == comp.firstKeptEntryId:
          keepFrom = j
          break
    for j in keepFrom ..< branch.len:
      if j == latestCompactionIdx:
        continue
      if branch[j].kind == sekMessage and branch[j].message.role != mrSystem:
        msgs.add(branch[j].message)
  else:
    for e in branch:
      if e.kind == sekMessage and e.message.role != mrSystem:
        msgs.add(e.message)

  let repaired = repairIncompleteToolTransactions(msgs)
  result = (repaired.messages, lastModel, lastThinking)
  sm.cachedContext = result
  sm.cachedContextRev = sm.revision
  sm.cachedLeafId = sm.leafId
  sm.cachedEntryCount = sm.entries.len
  sm.cachedContextValid = true

# Session discovery, continue, resume, and fork helpers

type
  SessionSummaryCacheEntry = object
    mtime: Time
    size: BiggestInt
    info: SessionSummaryInfo

const MaxSessionSummaryCacheEntries = 2048

var summaryCacheLock: Lock
initLock(summaryCacheLock)
var summaryCache = initTable[string, SessionSummaryCacheEntry]()

proc extractTopLevelJsonType(line: string): string =
  ## Fast scan for `"type":"..."` near the start of a JSONL line without full JSON allocation.
  ## Returns "" when ambiguous so callers fall back to parseJson.
  var i = 0
  let n = line.len
  while i < n and line[i] in {' ', '\t'}: inc i
  if i >= n or line[i] != '{': return ""
  inc i
  var depth = 1
  while i < n and depth > 0:
    while i < n and line[i] in {' ', '\t', ','}: inc i
    if i >= n or line[i] != '"':
      return ""
    inc i
    let keyStart = i
    while i < n and line[i] != '"':
      if line[i] == '\\':
        return ""
      inc i
    if i >= n: return ""
    let key = line[keyStart ..< i]
    inc i
    while i < n and line[i] in {' ', '\t'}: inc i
    if i >= n or line[i] != ':': return ""
    inc i
    while i < n and line[i] in {' ', '\t'}: inc i
    if i >= n: return ""
    if key == "type" and depth == 1:
      if line[i] != '"': return ""
      inc i
      let valStart = i
      while i < n and line[i] != '"':
        if line[i] == '\\': return ""
        inc i
      if i >= n: return ""
      return line[valStart ..< i]
    # Skip simple scalar values to find `"type"` if it isn't the first key.
    case line[i]
    of '"':
      inc i
      while i < n:
        if line[i] == '\\':
          i += 2
          continue
        if line[i] == '"':
          inc i
          break
        inc i
    of '{', '[':
      return ""
    else:
      while i < n and line[i] notin {',', '}', ' ', '\t'}:
        inc i
  ""

proc extractFirstUserPromptFromNode(node: JsonNode): string =
  if node.hasKey("message") and node["message"]{"role"}.getStr("") == "user":
    let c = node["message"]{"content"}
    if not c.isNil:
      if c.kind == JString:
        let s = c.getStr().strip()
        if s.len > 0: return s.splitLines()[0]
      elif c.kind == JArray and c.len > 0 and c[0].kind == JObject:
        let s = c[0]{"text"}.getStr("").strip()
        if s.len > 0: return s.splitLines()[0]
  ""

proc summarizeSessionFile*(path: string): Option[SessionSummaryInfo] =
  let native = storagePath(path)
  if not fileExists(native):
    return none(SessionSummaryInfo)
  try:
    let absPath = normalizedPath(absolutePath(path))
    let fInfo = getFileInfo(native)
    let mtime = fInfo.lastWriteTime
    let fsize = fInfo.size

    withLock summaryCacheLock:
      if summaryCache.hasKey(absPath):
        let cached = summaryCache[absPath]
        if cached.mtime == mtime and cached.size == fsize:
          return some(cached.info)

    var sid = extractFilename(path)
    var cwd = ""
    var ts = ""
    var customName = ""
    var firstPrompt = ""
    var msgCount = 0

    let f = open(native, fmRead)
    defer: f.close()
    var line = ""
    var firstLine = true
    while f.readLine(line):
      if firstLine:
        line = stripUtf8Bom(line)
        firstLine = false
      let t = line.strip()
      if t.len == 0: continue
      let fastType = extractTopLevelJsonType(t)
      case fastType
      of "session":
        let node = try: parseJson(replaceInvalidUtf8(t)) except CatchableError: continue
        if node.kind == JObject:
          sid = node{"id"}.getStr(sid)
          cwd = node{"cwd"}.getStr("")
          ts = node{"timestamp"}.getStr("")
      of "session_info":
        let node = try: parseJson(replaceInvalidUtf8(t)) except CatchableError: continue
        if node.kind == JObject:
          let n = node{"name"}.getStr("")
          if n.len > 0: customName = n
      of "message":
        inc msgCount
        if firstPrompt.len == 0 and "\"user\"" in t:
          let node = try: parseJson(replaceInvalidUtf8(t)) except CatchableError: continue
          if node.kind == JObject:
            firstPrompt = extractFirstUserPromptFromNode(node)
      of "model_change", "thinking_level_change", "compaction", "label", "branch_summary":
        discard
      else:
        let node = try: parseJson(replaceInvalidUtf8(t)) except CatchableError: continue
        if node.kind != JObject: continue
        case node{"type"}.getStr("")
        of "session":
          sid = node{"id"}.getStr(sid)
          cwd = node{"cwd"}.getStr("")
          ts = node{"timestamp"}.getStr("")
        of "session_info":
          let n = node{"name"}.getStr("")
          if n.len > 0: customName = n
        of "message":
          inc msgCount
          if firstPrompt.len == 0:
            firstPrompt = extractFirstUserPromptFromNode(node)
        else:
          discard

    var disp = if customName.len > 0: customName
               elif firstPrompt.len > 0: firstPrompt
               else: sid
    if disp.len > 72:
      disp = disp[0 ..< utf8BoundaryBefore(disp, 69)] & "..."

    let summary = SessionSummaryInfo(
      id: sid,
      filePath: absPath,
      cwd: cwd,
      timestamp: ts,
      displayName: disp,
      messageCount: msgCount,
      modifiedTime: mtime
    )
    withLock summaryCacheLock:
      if summaryCache.len >= MaxSessionSummaryCacheEntries:
        summaryCache.clear()
      summaryCache[absPath] = SessionSummaryCacheEntry(mtime: mtime, size: fsize, info: summary)
    return some(summary)
  except CatchableError:
    return none(SessionSummaryInfo)

proc listSessions*(sessionsRoot: string, cwdFilter = ""): seq[SessionSummaryInfo] =
  ## List saved sessions sorted newest-first, optionally restricted to cwdFilter's bucket.
  if not dirExists(storagePath(sessionsRoot)):
    return @[]
  var dirsToScan: seq[string] = @[]
  if cwdFilter.len > 0:
    let bucket = sessionsRoot / sanitizeCwdBucket(cwdFilter)
    if dirExists(storagePath(bucket)):
      dirsToScan.add(bucket)
  else:
    for kind, d in walkDir(storagePath(sessionsRoot), relative = true):
      if kind in {pcDir, pcLinkToDir}:
        dirsToScan.add(sessionsRoot / d)

  for d in dirsToScan:
    try:
      for kind, f in walkDir(storagePath(d), relative = true):
        if kind in {pcFile, pcLinkToFile} and f.endsWith(".jsonl"):
          let s = summarizeSessionFile(d / f)
          if s.isSome:
            result.add(s.get)
    except CatchableError:
      discard

  result.sort(proc(a, b: SessionSummaryInfo): int = cmp(b.modifiedTime, a.modifiedTime))

type
  SessionSearchHit* = object
    summary*: SessionSummaryInfo
    snippet*: string
    matchedInBody*: bool

proc extractSessionLineText(line: string): string =
  if line.len == 0: return ""
  try:
    let node = parseJson(replaceInvalidUtf8(stripUtf8Bom(line)))
    if node.kind != JObject or node{"type"}.getStr("") != "message":
      return ""
    let msg = node{"message"}
    if msg.isNil or msg.kind != JObject:
      return ""
    let content = msg{"content"}
    if content.isNil: return ""
    if content.kind == JString:
      return content.getStr("")
    if content.kind == JArray:
      var parts: seq[string] = @[]
      for item in content.items:
        if item.kind == JObject and item{"type"}.getStr("") == "text":
          let t = item{"text"}.getStr("")
          if t.len > 0: parts.add(t)
      return parts.join(" ")
  except CatchableError:
    discard

proc makeSearchSnippet(text, firstTerm: string, maxLen = 120): string =
  let collapsed = text.replace("\r\n", " ").replace("\n", " ").strip()
  if collapsed.len <= maxLen:
    return collapsed
  let low = collapsed.toLowerAscii()
  let pos = if firstTerm.len > 0: low.find(firstTerm) else: 0
  let startPos = if pos < 0: 0 else: max(0, pos - 30)
  let alignedStart = if startPos > 0: utf8BoundaryAfter(collapsed, startPos) else: 0
  let endPos = min(collapsed.len, alignedStart + maxLen)
  let alignedEnd = utf8BoundaryBefore(collapsed, endPos)
  let prefix = if alignedStart > 0: "…" else: ""
  let suffix = if alignedEnd < collapsed.len: "…" else: ""
  prefix & collapsed[alignedStart ..< max(alignedStart, alignedEnd)] & suffix

proc searchSessions*(sessionsRoot, query: string, cwdFilter = "",
                     limit = 50,
                     includeSession: proc(info: SessionSummaryInfo): bool {.closure.} = nil): seq[SessionSearchHit] =
  ## Search saved sessions across one workspace (`cwdFilter`) or all workspaces (`cwdFilter == ""`).
  let sessions = listSessions(sessionsRoot, cwdFilter)
  var terms: seq[string] = @[]
  for tok in query.strip().toLowerAscii().splitWhitespace():
    if tok.len > 0:
      terms.add(tok)
  let maxResults = max(1, limit)
  if terms.len == 0:
    for info in sessions:
      if includeSession != nil and not includeSession(info): continue
      result.add(SessionSearchHit(summary: info, snippet: info.displayName, matchedInBody: false))
      if result.len >= maxResults:
        break
    return

  const MaxBodyScanBytes = 512 * 1024
  for info in sessions:
    if includeSession != nil and not includeSession(info): continue
    let metaLower = (info.displayName & " " & info.cwd & " " & info.id).toLowerAscii()
    var allInMeta = true
    for t in terms:
      if t notin metaLower:
        allInMeta = false
        break
    if allInMeta:
      result.add(SessionSearchHit(
        summary: info,
        snippet: makeSearchSnippet(info.displayName, terms[0]),
        matchedInBody: false
      ))
      if result.len >= maxResults:
        break
      continue

    # Stream message text from the JSONL file up to MaxBodyScanBytes.
    let nativePath = storagePath(info.filePath)
    if not fileExists(nativePath):
      continue
    var remaining = terms
    var matchedSnippet = ""
    try:
      let f = open(nativePath)
      defer: f.close()
      var scanned = 0
      var line: string
      while scanned < MaxBodyScanBytes and f.readLine(line):
        scanned += line.len + 1
        let text = extractSessionLineText(line)
        if text.len == 0:
          continue
        let lowerText = text.toLowerAscii()
        var nextRemaining: seq[string] = @[]
        for t in remaining:
          if t in metaLower or t in lowerText:
            if matchedSnippet.len == 0 and t in lowerText:
              matchedSnippet = makeSearchSnippet(text, t)
          else:
            nextRemaining.add(t)
        remaining = nextRemaining
        if remaining.len == 0:
          break
    except CatchableError:
      continue
    if remaining.len == 0:
      result.add(SessionSearchHit(
        summary: info,
        snippet: (if matchedSnippet.len > 0: matchedSnippet else: info.displayName),
        matchedInBody: true
      ))
      if result.len >= maxResults:
        break

proc findSessionByExactId*(sessionsRoot, cwd, id: string): Option[string] =
  ## Read session headers in the current workspace. Prefer the newest log if an
  ## older version created multiple files with the same ID.
  let bucket = sessionsRoot / sanitizeCwdBucket(cwd)
  let native = storagePath(bucket)
  if id.len == 0 or not dirExists(native):
    return none(string)
  var latest: Time
  for kind, name in walkDir(native, relative = true):
    if kind notin {pcFile, pcLinkToFile} or not name.endsWith(".jsonl"):
      continue
    let path = bucket / name
    let nativePath = storagePath(path)
    try:
      let f = open(nativePath)
      defer: f.close()
      var line: string
      if not f.readLine(line):
        continue
      let header = parseJson(replaceInvalidUtf8(stripUtf8Bom(line)))
      if header{"type"}.getStr("") != "session" or header{"id"}.getStr("") != id:
        continue
      let savedCwd = header{"cwd"}.getStr("")
      if savedCwd.len > 0 and cmpPaths(normalizedPath(savedCwd), normalizedPath(cwd)) != 0:
        continue
      let modified = getLastModificationTime(nativePath)
      if result.isNone or modified > latest or (modified == latest and path > result.get):
        latest = modified
        result = some(path)
    except CatchableError:
      continue

proc findSessionByIdOrPath*(sessionsRoot, cwd, spec: string): Option[string] =
  ## Locate a session file by direct file path or full/prefix session ID.
  let resolved = resolvePathFrom(spec, cwd)
  if fileExists(storagePath(resolved)):
    return some(resolved)

  for scopeCwd in [cwd, ""]:
    for info in listSessions(sessionsRoot, scopeCwd):
      if info.id == spec or info.id.startsWith(spec) or extractFilename(info.filePath).contains(spec):
        return some(info.filePath)
  none(string)

proc forkSession*(sourcePath, targetCwd, sessionsRoot: string, customSessionId = "",
                  persist = true): SessionManager =
  ## Copy the active branch into a new session in targetCwd.
  let src = loadSessionFile(sourcePath, persist = false)
  result = newSessionManager(
    cwd = targetCwd,
    sessionsRoot = sessionsRoot,
    persist = persist,
    customSessionId = customSessionId,
    sessionName = (if src.displayName.len > 0: src.displayName & " (fork)" else: ""),
    parentSessionPath = src.filePath
  )
  result.diagnostics = src.diagnostics
  for e in src.activeBranchEntries():
    if e.kind == sekSessionInfo:
      continue
    var copyEntry = e
    copyEntry.parentId = result.leafId
    result.appendRawEntry(copyEntry)

# Interactive tree navigation, in-memory entry forking, and Markdown / HTML session export

type
  SessionTreeItem* = object
    entryId*: string
    parentId*: string
    depth*: int
    roleLabel*: string
    preview*: string
    isActivePath*: bool
    isCurrentLeaf*: bool

proc buildSessionTreeItems*(sm: SessionManager): seq[SessionTreeItem] =
  ## Flatten the session entry tree in DFS chronological order for `/tree` navigation.
  if sm.entries.len == 0:
    return @[]

  var activeIds = initTable[string, bool]()
  for ae in sm.activeBranchEntries():
    activeIds[ae.id] = true

  var childrenByParent = initTable[string, seq[int]]()
  for idx, e in sm.entries.pairs:
    let pid = e.parentId
    if not childrenByParent.hasKey(pid):
      childrenByParent[pid] = @[]
    childrenByParent[pid].add(idx)

  proc entrySummary(e: SessionEntry): tuple[roleLabel: string, preview: string] =
    case e.kind
    of sekMessage:
      case e.message.role
      of mrUser:
        let first = collectText(e.message.userBlocks).strip().splitLines()[0]
        ("user", if first.len > 64: first[0 ..< utf8BoundaryBefore(first, 61)] & "..." else: first)
      of mrAssistant:
        let tcs = collectToolCalls(e.message.assistantBlocks)
        let txt = collectText(e.message.assistantBlocks).strip()
        if txt.len > 0:
          let first = txt.splitLines()[0]
          ("assistant", if first.len > 64: first[0 ..< utf8BoundaryBefore(first, 61)] & "..." else: first)
        elif tcs.len > 0:
          var names: seq[string] = @[]
          for tc in tcs: names.add(tc.name)
          ("assistant", "tools: " & names.join(", "))
        else:
          ("assistant", "(empty)")
      of mrToolResult:
        ("tool:" & e.message.toolName, (if e.message.isError: "error" else: "ok"))
      of mrSystem:
        ("system", e.message.systemContent.strip().splitLines()[0])
    of sekModelChange:
      ("model", e.provider & "/" & e.modelId)
    of sekThinkingChange:
      ("thinking", $e.thinkingLevel)
    of sekCompaction:
      ("compaction", $e.tokensBefore & " tokens summarized")
    of sekSessionInfo:
      ("info", e.name)
    of sekLabel:
      ("label", e.label.get(""))
    of sekOpaque:
      (e.original{"type"}.getStr("opaque"), "")

  var visited = initHashSet[int]()

  proc walk(
    parentId: string,
    depth: int,
    entries: seq[SessionEntry],
    childrenByParent: Table[string, seq[int]],
    activeIds: Table[string, bool],
    leafId: string,
    visited: var HashSet[int],
    outItems: var seq[SessionTreeItem]
  ) =
    if not childrenByParent.hasKey(parentId):
      return
    let kids = childrenByParent[parentId]
    let branchExtra = if kids.len > 1: 1 else: 0
    for idx in kids:
      if idx in visited:
        continue
      visited.incl(idx)
      let e = entries[idx]
      let (rl, pv) = entrySummary(e)
      outItems.add(SessionTreeItem(
        entryId: e.id,
        parentId: e.parentId,
        depth: depth,
        roleLabel: rl,
        preview: pv,
        isActivePath: activeIds.hasKey(e.id),
        isCurrentLeaf: e.id == leafId
      ))
      walk(e.id, depth + branchExtra, entries, childrenByParent, activeIds, leafId, visited, outItems)

  walk("", 0, sm.entries, childrenByParent, activeIds, sm.leafId, visited, result)
  # Also surface orphaned or cyclic entries deterministically without crashing.
  for idx, e in sm.entries.pairs:
    if idx in visited:
      continue
    visited.incl(idx)
    let (rl, pv) = entrySummary(e)
    result.add(SessionTreeItem(
      entryId: e.id,
      parentId: e.parentId,
      depth: 0,
      roleLabel: rl,
      preview: pv,
      isActivePath: activeIds.hasKey(e.id),
      isCurrentLeaf: e.id == sm.leafId
    ))
    walk(e.id, 0, sm.entries, childrenByParent, activeIds, sm.leafId, visited, result)

proc sessionTreeToJson*(sm: SessionManager): JsonNode =
  ## Serialize every branch with its entries and the latest label for each node.
  var labels = initTable[string, tuple[text, timestamp: string]]()
  for e in sm.entries:
    if e.kind == sekLabel:
      let label = e.label.get("")
      if label.len > 0:
        labels[e.targetId] = (label, e.timestamp)
      else:
        labels.del(e.targetId)

  var nodes = newSeqOfCap[JsonNode](sm.entries.len)
  for e in sm.entries:
    let node = %*{"entry": entryToJson(e), "children": []}
    if labels.hasKey(e.id):
      let label = labels[e.id]
      node["label"] = %label.text
      node["labelTimestamp"] = %label.timestamp
    nodes.add(node)

  # Detect parent cycles before attaching child links so JSON serialization never recurses infinitely.
  var parentOf = newSeq[int](sm.entries.len)
  for i, e in sm.entries:
    let p = sm.indexById.getOrDefault(e.parentId, -1)
    parentOf[i] = if p == i: -1 else: p
  var color = newSeq[int8](sm.entries.len) # 0=unvisited, 1=visiting, 2=done
  for i in 0 ..< sm.entries.len:
    if color[i] != 0: continue
    var cur = i
    var path: seq[int] = @[]
    while cur >= 0 and color[cur] == 0:
      color[cur] = 1
      path.add(cur)
      let next = parentOf[cur]
      if next >= 0 and color[next] == 1:
        parentOf[cur] = -1
        break
      cur = next
    for idx in path:
      color[idx] = 2

  result = newJArray()
  for i, e in sm.entries:
    let parent = parentOf[i]
    if parent < 0:
      result.add(nodes[i])
    else:
      nodes[parent]["children"].add(nodes[i])

  for node in nodes:
    node["children"].elems.sort(proc(a, b: JsonNode): int =
      # Both Niya and Pi write timestamps in the same UTC ISO format.
      cmp(a["entry"]["timestamp"].getStr(), b["entry"]["timestamp"].getStr())
    )

proc forkSessionAtEntry*(sm: SessionManager, targetEntryId: string, sessionsRoot: string,
                         before = false): SessionManager =
  ## Fork an open SessionManager from targetEntryId (or current leaf when empty) into a new session file.
  let savedLeaf = sm.leafId
  if targetEntryId.len > 0:
    if not sm.indexById.hasKey(targetEntryId):
      raise newException(ValueError, "Unknown session entry: " & targetEntryId)
    sm.leafId = if before: sm.entries[sm.indexById[targetEntryId]].parentId else: targetEntryId
  let branch = sm.activeBranchEntries()
  sm.leafId = savedLeaf

  result = newSessionManager(
    cwd = sm.cwd,
    sessionsRoot = sessionsRoot,
    persist = sm.persist,
    sessionName = (if sm.displayName.len > 0: sm.displayName & " (fork)" else: ""),
    parentSessionPath = sm.filePath
  )
  for e in branch:
    if e.kind == sekSessionInfo:
      continue
    var copyEntry = e
    copyEntry.parentId = result.leafId
    result.appendRawEntry(copyEntry)

proc escapeHtml(s: string): string =
  result = newStringOfCap(s.len + 16)
  for ch in s:
    case ch
    of '&': result.add("&amp;")
    of '<': result.add("&lt;")
    of '>': result.add("&gt;")
    of '"': result.add("&quot;")
    else: result.add(ch)

proc exportSessionMarkdown*(sm: SessionManager): string =
  ## Export the active conversation branch as a readable Markdown document.
  var lines: seq[string] = @[]
  let title = if sm.displayName.len > 0: sm.displayName else: "niya Session " & sm.id
  lines.add("# " & title)
  lines.add("")
  lines.add("- **Session ID**: `" & sm.id & "`")
  lines.add("- **Workspace**: `" & sm.cwd & "`")
  lines.add("- **Tokens**: " & $sm.totalUsage.totalTokens & " ($" & formatFloat(sm.totalUsage.costTotal, ffDecimal, 4) & ")")
  lines.add("")
  lines.add("---")
  lines.add("")

  for e in sm.activeBranchEntries():
    case e.kind
    of sekMessage:
      let m = e.message
      case m.role
      of mrUser:
        lines.add("## User")
        lines.add("")
        lines.add(collectText(m.userBlocks))
        lines.add("")
      of mrAssistant:
        lines.add("## Assistant (`" & m.provider & "/" & m.model & "`)")
        lines.add("")
        let th = collectThinking(m.assistantBlocks)
        if th.len > 0:
          lines.add("<details><summary>Thinking</summary>\n\n" & th & "\n\n</details>")
          lines.add("")
        let txt = collectText(m.assistantBlocks)
        if txt.len > 0:
          lines.add(txt)
          lines.add("")
        for tc in collectToolCalls(m.assistantBlocks):
          lines.add("- Tool Call `" & tc.name & "`: `" & (if tc.arguments.isNil: "{}" else: $tc.arguments) & "`")
        if collectToolCalls(m.assistantBlocks).len > 0:
          lines.add("")
      of mrToolResult:
        if m.diff.len > 0:
          lines.add("```diff\n" & m.diff & "\n```")
          lines.add("")
      of mrSystem:
        discard
    of sekCompaction:
      lines.add("> **Compacted Summary** (" & $e.tokensBefore & " tokens):\n> " & e.summary.replace("\n", "\n> "))
      lines.add("")
    else:
      discard

  lines.join("\n")

proc exportSessionHtml(sm: SessionManager): string =
  ## Export the active conversation branch as a self-contained HTML file (matching Pi's `/export` HTML mode).
  let title = if sm.displayName.len > 0: sm.displayName else: "niya Session " & sm.id
  var bodyParts: seq[string] = @[]

  for e in sm.activeBranchEntries():
    if e.kind == sekCompaction:
      bodyParts.add("<div class=\"card system\"><div class=\"role\">Compaction (" & $e.tokensBefore &
                    " tokens)</div><pre>" & escapeHtml(e.summary) & "</pre></div>")
      continue
    if e.kind != sekMessage:
      continue
    let m = e.message
    case m.role
    of mrUser:
      bodyParts.add("<div class=\"card user\"><div class=\"role\">User</div><pre>" &
                    escapeHtml(collectText(m.userBlocks)) & "</pre></div>")
    of mrAssistant:
      var inner = "<div class=\"role\">Assistant <span class=\"meta\">" &
                  escapeHtml(m.provider & "/" & m.model) & "</span></div>"
      let th = collectThinking(m.assistantBlocks)
      if th.len > 0:
        inner.add("<details class=\"thinking\"><summary>Thinking</summary><pre>" & escapeHtml(th) & "</pre></details>")
      let txt = collectText(m.assistantBlocks)
      if txt.len > 0:
        inner.add("<pre>" & escapeHtml(txt) & "</pre>")
      for tc in collectToolCalls(m.assistantBlocks):
        let aStr = if tc.arguments.isNil: "{}" else: $tc.arguments
        inner.add("<div class=\"tool-call\">● <code>" & escapeHtml(tc.name) & "</code> <span>" & escapeHtml(aStr) & "</span></div>")
      bodyParts.add("<div class=\"card assistant\">" & inner & "</div>")
    of mrToolResult:
      let cls = if m.isError: "tool-result error" else: "tool-result"
      let outTxt = if m.diff.len > 0: m.diff else: collectText(m.resultBlocks)
      bodyParts.add("<details class=\"card " & cls & "\"><summary>Tool Result: <code>" & escapeHtml(m.toolName) &
                    "</code>" & (if m.isError: " (error)" else: "") & "</summary><pre>" & escapeHtml(outTxt) & "</pre></details>")
    of mrSystem:
      discard

  """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>""" & escapeHtml(title) & """</title>
<style>
  body { background:#0d1117; color:#e6edf3; font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif; max-width:920px; margin:2rem auto; padding:0 1rem; line-height:1.5; }
  h1 { font-size:1.4rem; margin-bottom:0.25rem; }
  .header-meta { color:#8b949e; font-size:0.88rem; margin-bottom:1.5rem; }
  .card { border:1px solid #30363d; border-radius:8px; padding:0.9rem 1rem; margin-bottom:0.9rem; background:#161b22; }
  .card.user { border-left:3px solid #58a6ff; }
  .card.assistant { border-left:3px solid #3fb950; }
  .card.tool-result { background:#0d1117; font-size:0.88rem; }
  .card.tool-result.error { border-left:3px solid #f85149; }
  .role { font-weight:600; font-size:0.85rem; color:#8b949e; margin-bottom:0.4rem; }
  .meta { font-weight:400; color:#6e7681; }
  pre { white-space:pre-wrap; word-break:break-word; font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:0.9rem; margin:0.3rem 0; }
  .thinking { color:#8b949e; margin-bottom:0.5rem; }
  .tool-call { color:#79c0ff; font-family:ui-monospace,monospace; font-size:0.85rem; margin-top:0.35rem; }
</style>
</head>
<body>
<h1>""" & escapeHtml(title) & """</h1>
<div class="header-meta">Session <code>""" & escapeHtml(sm.id) & """</code> · Workspace <code>""" & escapeHtml(sm.cwd) & """</code> · Tokens """ & $sm.totalUsage.totalTokens & """ ($""" & formatFloat(sm.totalUsage.costTotal, ffDecimal, 4) & """)</div>
""" & bodyParts.join("\n") & """
</body>
</html>
"""

proc exportSessionToFile*(sm: SessionManager, rawTarget = ""): string =
  ## Export session to `.html` (default), `.md`, or `.jsonl` and return the written absolute path.
  var outPath = rawTarget.strip()
  if outPath.len == 0:
    outPath = sm.cwd / ("niya-session-" & sm.id[0 ..< min(8, sm.id.len)] & ".html")
  else:
    outPath = resolvePathFrom(outPath, sm.cwd)

  createStorageDir(parentDir(outPath))
  let ext = splitFile(outPath).ext.toLowerAscii()
  if ext == ".md" or ext == ".markdown":
    writeFile(storagePath(outPath), exportSessionMarkdown(sm))
  elif ext == ".jsonl":
    var lines: seq[string] = @[]
    var hdr = %*{
      "type": "session",
      "version": SessionFormatVersion,
      "id": sm.id,
      "timestamp": sm.createdAtIso,
      "cwd": sm.cwd
    }
    lines.add($hdr)
    for e in sm.activeBranchEntries():
      lines.add($entryToJson(e))
    writeFile(storagePath(outPath), replaceInvalidUtf8(lines.join("\n")) & "\n")
  else:
    writeFile(storagePath(outPath), exportSessionHtml(sm))
  outPath
