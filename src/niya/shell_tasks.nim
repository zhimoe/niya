# Background shell processes. Workers stream output to disk independently of turns.
# When constructed with a storeDir, tasks are supervised by a detached helper
# process and persisted across sessions and Niya processes.

import std/[algorithm, atomics, json, locks, monotimes, options, os, osproc, strtabs, strutils, tempfiles, times]
when defined(windows):
  import std/winlean
else:
  import std/posix
import ./[process_io, redaction, sha256, types, utf8]

const
  MaxRunningShellTasks* = 8
  MaxShellTasks = 32
  ShellTaskTailBytes* = 16 * 1024
  ShellTaskMaxLogBytes* = 64 * 1024 * 1024
  ShellTaskSupervisorArg* = "--internal-shell-task-supervisor"
  ShellTaskStoreVersion = 1
  ShellTaskHeartbeatMs = 1000

type
  ShellTaskState* = enum
    stsRunning = "running"
    stsStopping = "stopping"
    stsExited = "exited"
    stsCancelled = "cancelled"
    stsTimedOut = "timed out"
    stsFailed = "failed"

  ShellTaskInfo* = object
    id*: int
    command*, logPath*: string
    cwd*: string
    createdAt*: string
    state*: ShellTaskState
    exitCode*: int
    error*: string

  ShellTaskLog* = object
    task*: ShellTaskInfo
    text*, error*: string
    truncated*, diskCapped*: bool

  ShellTask = ref object
    id: int
    command, logPath, exe, cwd, createdAt: string
    args: seq[string]
    env: StringTableRef
    timeout: float
    redactSecrets: bool
    maxLogBytes: int
    abort: AbortFlag
    done: Atomic[bool]
    diskCapped: Atomic[bool]
    state: ShellTaskState
    exitCode: int
    error: string
    thread: Thread[ShellTask]

  ShellTaskManager* = ref object
    lock: Lock
    jobs: seq[ShellTask]
    logDir: string
    nextId: int
    storeDir: string

  StoreLock = object
    when defined(windows):
      handle: Handle
    else:
      file: File

proc `=destroy`(lock: StoreLock) =
  when defined(windows):
    if lock.handle != 0:
      discard closeHandle(lock.handle)
  else:
    if not lock.file.isNil:
      lock.file.close()

proc `=copy`(dest: var StoreLock, source: StoreLock) {.error.}

when not defined(windows):
  proc storeFlock(fd, operation: cint): cint {.importc: "flock", header: "<sys/file.h>".}

proc shellTaskStoreDir*(agentDir, cwd: string): string =
  ## Shared per-workspace task store so other sessions/processes can take over.
  let base = if agentDir.strip.len > 0: agentDir else: getHomeDir() / ".niya" / "agent"
  let ws = normalizedPath(if cwd.isAbsolute: cwd else: getCurrentDir() / cwd)
  normalizedPath(base / "shell-tasks" / sha256Hex(ws)[0 .. 15])

proc newShellTaskManager*(storeDir = ""): ShellTaskManager =
  result = ShellTaskManager(nextId: 1,
    storeDir: (if storeDir.strip.len > 0: normalizedPath(storeDir) else: ""))
  initLock(result.lock)

# Legacy in-process task runner (used by direct unit tests and embedded SDK)

proc runTask(job: ShellTask) {.thread.} =
  try:
    if job.abort.aborted:
      job.state = stsCancelled
      return
    let log = open(job.logPath, fmWrite)
    defer: log.close()
    var writtenBytes = 0
    let maxBytes = if job.maxLogBytes > 0: job.maxLogBytes else: ShellTaskMaxLogBytes
    let outcome = block:
      # The worker owns the process and log; this callback never reaches the UI.
      {.cast(gcsafe).}:
        runProcessCapture(job.exe, job.args, job.cwd, job.env, job.timeout, job.abort,
          onOutput = proc(chunk: string) =
            if job.diskCapped.load(moRelaxed):
              return
            let text = if job.redactSecrets: redactSecrets(chunk).text else: chunk
            let remaining = maxBytes - writtenBytes
            if remaining <= 0:
              job.diskCapped.store(true, moRelease)
              log.write("\n[shell task log capped at " & $maxBytes & " bytes]\n")
              log.flushFile()
              return
            if text.len <= remaining:
              log.write(text)
              writtenBytes += text.len
            else:
              let cut = utf8BoundaryBefore(text, remaining)
              if cut > 0:
                log.write(text[0 ..< cut])
                writtenBytes += cut
              job.diskCapped.store(true, moRelease)
              log.write("\n[shell task log capped at " & $maxBytes & " bytes]\n")
            log.flushFile(),
          captureOutput = false)
    job.exitCode = outcome.exitCode
    job.state = if outcome.aborted: stsCancelled
                elif outcome.timedOut: stsTimedOut
                else: stsExited
  except CatchableError as e:
    job.error = e.msg
    job.state = stsFailed
  finally:
    job.args.setLen(0)
    job.env = nil
    job.done.store(true, moRelease)

proc info(job: ShellTask): ShellTaskInfo =
  result = ShellTaskInfo(id: job.id, command: job.command, logPath: job.logPath,
    cwd: job.cwd, createdAt: job.createdAt)
  if job.done.load(moAcquire):
    result.state = job.state
    result.exitCode = job.exitCode
    result.error = job.error
  elif job.abort.aborted:
    result.state = stsStopping

proc stateLabel*(task: ShellTaskInfo): string =
  if task.state == stsExited: "exit " & $task.exitCode
  else: $task.state

proc runningCountLocked(m: ShellTaskManager): int =
  for job in m.jobs:
    if not job.done.load(moAcquire):
      inc result

proc readLogTail(logPath: string, redactSecrets: bool):
    tuple[text, error: string, truncated: bool] =
  try:
    let log = open(logPath)
    defer: log.close()
    let size = getFileSize(log)
    let offset = max(0'i64, size - ShellTaskTailBytes)
    let truncated = offset > 0
    log.setFilePos(offset)
    var data = newString(int(size - offset))
    if data.len > 0:
      data.setLen(log.readBuffer(addr data[0], data.len))
    let first = if offset > 0: utf8BoundaryAfter(data, 0) else: 0
    var cleaned = replaceInvalidUtf8(data[first .. ^1]).replace("\r\n", "\n")
    if redactSecrets:
      cleaned = redactSecrets(cleaned).text
    (cleaned, "", truncated)
  except CatchableError as e:
    ("", e.msg, false)

# Persistent cross-process store helpers

proc tasksDir(storeDir: string): string =
  storeDir / "tasks"

proc nextIdPath(storeDir: string): string =
  storeDir / "next-id"

proc metaPathFor(storeDir: string, id: int): string =
  tasksDir(storeDir) / ($id & ".json")

proc logPathFor(storeDir: string, id: int): string =
  tasksDir(storeDir) / ($id & ".log")

proc specPathFor(storeDir: string, id: int): string =
  tasksDir(storeDir) / ($id & ".spec.json")

proc stopPathFor(storeDir: string, id: int): string =
  tasksDir(storeDir) / ($id & ".stop")

proc ensureStoreLayout(storeDir: string) =
  try:
    if not dirExists(storeDir):
      createDir(storeDir)
    if not dirExists(tasksDir(storeDir)):
      createDir(tasksDir(storeDir))
    when not defined(windows):
      try:
        setFilePermissions(storeDir, {fpUserRead, fpUserWrite, fpUserExec})
        setFilePermissions(tasksDir(storeDir), {fpUserRead, fpUserWrite, fpUserExec})
      except OSError:
        discard
  except CatchableError:
    discard

proc writeFilePrivateAtomic(path, content: string) =
  let dir = parentDir(path)
  if dir.len > 0 and not dirExists(dir):
    createDir(dir)
  let (tmpFile, tmpPath) = createTempFile(".niya-task-", ".tmp", dir)
  var moved = false
  try:
    when not defined(windows):
      discard chmod(tmpPath.cstring, 0o600)
    try:
      tmpFile.write(content)
      tmpFile.flushFile()
    finally:
      tmpFile.close()
    when not defined(windows):
      discard chmod(tmpPath.cstring, 0o600)
    moveFile(tmpPath, path)
    moved = true
  finally:
    if not moved and fileExists(tmpPath):
      try: removeFile(tmpPath) except CatchableError: discard

proc acquireStoreLock(storeDir: string): StoreLock =
  ensureStoreLayout(storeDir)
  let path = storeDir / "store.lock"
  when not defined(windows):
    result.file = open(path, fmAppend)
  let deadline = getMonoTime() + initDuration(seconds = 10)
  while true:
    when defined(windows):
      let handle = createFileW(newWideCString(path), GENERIC_WRITE, 0, nil,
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
      if storeFlock(cint(result.file.getOsFileHandle()), ExclusiveNonBlocking) == 0:
        return
      let error = osLastError()
      if error.int32 == EINTR:
        continue
      if error.int32 notin [EAGAIN, EWOULDBLOCK]:
        raiseOSError(error, path)
    if getMonoTime() >= deadline:
      raise newException(IOError, "Timed out acquiring shell task store lock: " & path)
    sleep(10)

proc parseTaskState(raw: string): ShellTaskState =
  case raw
  of "running": stsRunning
  of "stopping": stsStopping
  of "exited": stsExited
  of "cancelled": stsCancelled
  of "timed out": stsTimedOut
  of "failed": stsFailed
  else: stsFailed

proc readTaskMeta(path: string): Option[JsonNode] =
  if not fileExists(path):
    return none(JsonNode)
  try:
    var raw = readFile(path)
    if raw.startsWith("\xEF\xBB\xBF"):
      raw = raw[3 .. ^1]
    let node = parseJson(raw)
    if node.kind == JObject:
      some(node)
    else:
      none(JsonNode)
  except CatchableError:
    none(JsonNode)

proc metaToInfo(meta: JsonNode): ShellTaskInfo =
  ShellTaskInfo(
    id: meta{"id"}.getInt(0),
    command: meta{"command"}.getStr(""),
    logPath: meta{"logPath"}.getStr(""),
    cwd: meta{"cwd"}.getStr(""),
    createdAt: meta{"createdAt"}.getStr(""),
    state: parseTaskState(meta{"state"}.getStr("failed")),
    exitCode: meta{"exitCode"}.getInt(0),
    error: meta{"error"}.getStr("")
  )

proc mergeMeta(meta: ShellTaskInfo, diskCapped: bool, supervisorPid: int): JsonNode =
  %*{
    "version": ShellTaskStoreVersion,
    "id": meta.id,
    "command": meta.command,
    "logPath": meta.logPath,
    "cwd": meta.cwd,
    "state": $meta.state,
    "exitCode": meta.exitCode,
    "error": meta.error,
    "diskCapped": diskCapped,
    "createdAt": meta.createdAt,
    "updatedAt": nowIsoUtc(),
    "supervisorPid": supervisorPid
  }

proc metaIdFromPath(path: string): int =
  let base = extractFilename(path)
  if not base.endsWith(".json") or base.endsWith(".spec.json"):
    return 0
  let stem = base[0 ..< base.len - 5]
  try: parseInt(stem) except ValueError: 0

proc readNextIdLocked(storeDir: string): int =
  let path = nextIdPath(storeDir)
  if fileExists(path):
    try:
      let n = parseInt(readFile(path).strip())
      if n > 0:
        return n
    except CatchableError:
      discard
  var maxId = 0
  for kind, path in walkDir(tasksDir(storeDir)):
    if kind == pcFile:
      let id = metaIdFromPath(path)
      if id > maxId:
        maxId = id
  maxId + 1

proc supervisorGone(meta: JsonNode): bool =
  let pid = meta{"supervisorPid"}.getInt()
  if pid <= 0 or pid > high(int32).int: return false
  when defined(windows):
    let handle = openProcess(0x00100000, 0, DWORD(pid))
    if handle == 0: return getLastError() == 87
    defer: discard closeHandle(handle)
    waitForSingleObject(handle, 0) == 0
  else:
    kill(Pid(pid), 0) != 0 and errno == ESRCH

proc persistentRunningCountLocked(storeDir: string): int =
  if not dirExists(tasksDir(storeDir)):
    return 0
  for kind, path in walkDir(tasksDir(storeDir)):
    if kind != pcFile:
      continue
    let id = metaIdFromPath(path)
    if id <= 0:
      continue
    let meta = readTaskMeta(path)
    if meta.isNone:
      continue
    let state = parseTaskState(meta.get{"state"}.getStr("failed"))
    if state in {stsRunning, stsStopping} and not supervisorGone(meta.get):
      inc result

proc pruneFinishedLocked(storeDir: string) =
  if not dirExists(tasksDir(storeDir)):
    return
  var items: seq[tuple[id: int, state: ShellTaskState]] = @[]
  for kind, path in walkDir(tasksDir(storeDir)):
    if kind != pcFile:
      continue
    let id = metaIdFromPath(path)
    if id <= 0:
      continue
    let meta = readTaskMeta(path)
    if meta.isNone:
      continue
    items.add((id, parseTaskState(meta.get{"state"}.getStr("failed"))))
  if items.len <= MaxShellTasks:
    return
  items.sort(proc(a, b: tuple[id: int, state: ShellTaskState]): int = cmp(a.id, b.id))
  var toRemove = items.len - MaxShellTasks
  for item in items:
    if toRemove <= 0:
      break
    if item.state in {stsRunning, stsStopping}:
      continue
    for p in [metaPathFor(storeDir, item.id), logPathFor(storeDir, item.id),
              stopPathFor(storeDir, item.id), specPathFor(storeDir, item.id)]:
      if fileExists(p):
        try: removeFile(p) except OSError: discard
    dec toRemove

proc launchDetachedSupervisor(exe: string, args: seq[string]): bool =
  try:
    when defined(windows):
      var cmdArgs = @["/d", "/c", "start", "", "/b", quoteShell(exe)]
      for arg in args:
        cmdArgs.add(quoteShell(arg))
      let p = startProcess("cmd.exe", args = cmdArgs, options = {poUsePath, poDaemon})
      defer:
        try: p.close() except CatchableError: discard
      let code = p.waitForExit(timeout = 5000)
      if code == -1 and p.peekExitCode() == -1:
        try: p.terminate() except CatchableError: discard
        if p.waitForExit(timeout = 500) == -1:
          p.kill()
          discard p.waitForExit(timeout = 500)
        return false
      code == 0
    else:
      let p = startProcess("/bin/sh",
        args = @["-c", "nohup \"$@\" </dev/null >/dev/null 2>&1 &", "sh", exe] & args,
        options = {poUsePath})
      defer:
        try: p.close() except CatchableError: discard
      let code = p.waitForExit(timeout = 3000)
      if code == -1 and p.peekExitCode() == -1:
        try: p.terminate() except CatchableError: discard
        if p.waitForExit(timeout = 500) == -1:
          p.kill()
          discard p.waitForExit(timeout = 500)
        return false
      code == 0
  except CatchableError:
    false

proc startPersistent(m: ShellTaskManager, command, exe, cwd: string, args: seq[string],
                     env: StringTableRef, timeout: float, redactSecrets: bool,
                     maxLogBytes: int): int =
  let storeDir = m.storeDir
  ensureStoreLayout(storeDir)
  var storeLock = acquireStoreLock(storeDir)
  defer: reset(storeLock)
  if persistentRunningCountLocked(storeDir) >= MaxRunningShellTasks:
    raise newException(IOError, "Too many running shell tasks (limit " & $MaxRunningShellTasks & ")")
  let id = readNextIdLocked(storeDir)
  writeFilePrivateAtomic(nextIdPath(storeDir), $(id + 1) & "\n")
  let logPath = logPathFor(storeDir, id)
  let metaPath = metaPathFor(storeDir, id)
  let specPath = specPathFor(storeDir, id)
  let stopPath = stopPathFor(storeDir, id)
  let preview = command[0 ..< utf8BoundaryBefore(command, 512)]
  let createdAt = nowIsoUtc()
  # Create an empty log immediately so readTail works while the supervisor starts.
  try:
    let log = open(logPath, fmWrite)
    log.close()
    when not defined(windows):
      discard chmod(logPath.cstring, 0o600)
    if fileExists(stopPath):
      removeFile(stopPath)
  except CatchableError:
    raise
  let meta = mergeMeta(ShellTaskInfo(id: id, command: preview, logPath: logPath,
    cwd: cwd, createdAt: createdAt, state: stsRunning, exitCode: 0, error: ""),
    diskCapped = false, supervisorPid = 0)
  var envObj = newJObject()
  if not env.isNil:
    for key, value in env.pairs:
      envObj[key] = %value
  var argsArr = newJArray()
  for arg in args:
    argsArr.add(%arg)
  let spec = %*{
    "version": ShellTaskStoreVersion,
    "id": id,
    "command": preview,
    "logPath": logPath,
    "metaPath": metaPath,
    "stopPath": stopPath,
    "exe": exe,
    "args": argsArr,
    "cwd": cwd,
    "env": envObj,
    "timeout": timeout,
    "redactSecrets": redactSecrets,
    "maxLogBytes": maxLogBytes,
    "createdAt": createdAt
  }
  try:
    writeFilePrivateAtomic(metaPath, encodeJsonUtf8(meta) & "\n")
    writeFilePrivateAtomic(specPath, encodeJsonUtf8(spec) & "\n")
  except CatchableError:
    for p in [metaPath, logPath, specPath, stopPath]:
      if fileExists(p):
        try: removeFile(p) except OSError: discard
    raise
  let app = getAppFilename()
  if app.len == 0 or not fileExists(app):
    for p in [metaPath, logPath, specPath, stopPath]:
      if fileExists(p):
        try: removeFile(p) except OSError: discard
    raise newException(IOError, "Niya executable is unavailable for the shell task supervisor")
  if not launchDetachedSupervisor(app, @[ShellTaskSupervisorArg, specPath]):
    for p in [metaPath, logPath, specPath, stopPath]:
      if fileExists(p):
        try: removeFile(p) except OSError: discard
    raise newException(IOError, "Failed to launch shell task supervisor")
  pruneFinishedLocked(storeDir)
  id

proc stopPersistent(m: ShellTaskManager, id: int): string =
  let storeDir = m.storeDir
  ensureStoreLayout(storeDir)
  var storeLock = acquireStoreLock(storeDir)
  defer: reset(storeLock)
  let meta = readTaskMeta(metaPathFor(storeDir, id))
  if meta.isNone:
    return "Unknown shell task #" & $id
  let state = parseTaskState(meta.get{"state"}.getStr("failed"))
  if state notin {stsRunning, stsStopping}:
    return "Shell task #" & $id & " has already finished."
  let stopPath = stopPathFor(storeDir, id)
  if not fileExists(stopPath):
    try:
      writeFilePrivateAtomic(stopPath, "")
    except CatchableError:
      return "Failed to request stop for shell task #" & $id
  ""

proc listPersistent(m: ShellTaskManager): seq[ShellTaskInfo] =
  let storeDir = m.storeDir
  if not dirExists(tasksDir(storeDir)):
    return @[]
  var storeLock = acquireStoreLock(storeDir)
  defer: reset(storeLock)
  for kind, path in walkDir(tasksDir(storeDir)):
    if kind != pcFile:
      continue
    let id = metaIdFromPath(path)
    if id <= 0:
      continue
    let meta = readTaskMeta(path)
    if meta.isNone:
      continue
    var task = metaToInfo(meta.get)
    if task.state in {stsRunning, stsStopping} and supervisorGone(meta.get):
      task.state = stsFailed
    if task.id <= 0:
      task.id = id
    if task.logPath.len == 0:
      task.logPath = logPathFor(storeDir, task.id)
    if task.state == stsRunning and fileExists(stopPathFor(storeDir, task.id)):
      task.state = stsStopping
    result.add(task)
  result.sort(proc(a, b: ShellTaskInfo): int = cmp(b.id, a.id))

proc readTailPersistent(m: ShellTaskManager, id: int): ShellTaskLog =
  let storeDir = m.storeDir
  if not dirExists(tasksDir(storeDir)):
    result.error = "Unknown shell task #" & $id
    return
  var storeLock = acquireStoreLock(storeDir)
  defer: reset(storeLock)
  let metaOpt = readTaskMeta(metaPathFor(storeDir, id))
  if metaOpt.isNone:
    result.error = "Unknown shell task #" & $id
    return
  let meta = metaOpt.get
  result.task = metaToInfo(meta)
  if result.task.logPath.len == 0:
    result.task.logPath = logPathFor(storeDir, id)
  if result.task.state == stsRunning and fileExists(stopPathFor(storeDir, id)):
    result.task.state = stsStopping
  result.diskCapped = meta{"diskCapped"}.getBool(false)
  let redact = meta{"redactSecrets"}.getBool(true)
  let tail = readLogTail(result.task.logPath, redact)
  result.text = tail.text
  result.error = tail.error
  result.truncated = tail.truncated

proc clearPersistent(m: ShellTaskManager) =
  let storeDir = m.storeDir
  if not dirExists(tasksDir(storeDir)):
    return
  var storeLock = acquireStoreLock(storeDir)
  defer: reset(storeLock)
  for kind, path in walkDir(tasksDir(storeDir)):
    if kind != pcFile:
      continue
    let id = metaIdFromPath(path)
    if id <= 0:
      continue
    let meta = readTaskMeta(path)
    if meta.isNone:
      continue
    let state = parseTaskState(meta.get{"state"}.getStr("failed"))
    if state in {stsRunning, stsStopping}:
      try: writeFilePrivateAtomic(stopPathFor(storeDir, id), "")
      except CatchableError: discard
  let deadline = getMonoTime() + initDuration(milliseconds = 2000)
  while persistentRunningCountLocked(storeDir) > 0 and getMonoTime() < deadline:
    sleep(20)
  if persistentRunningCountLocked(storeDir) > 0: return
  for kind, path in walkDir(tasksDir(storeDir)):
    if kind == pcFile:
      try: removeFile(path) except OSError: discard
  try:
    writeFilePrivateAtomic(nextIdPath(storeDir), "1\n")
  except CatchableError:
    discard

# Supervisor process entry point: owns the child process and persistent log.

proc buildTaskMeta(id: int, command, logPath, cwd, createdAt: string,
                   redactSecrets: bool, state: ShellTaskState, exitCode: int,
                   error: string, diskCapped: bool, supervisorPid: int): JsonNode =
  %*{
    "version": ShellTaskStoreVersion,
    "id": id,
    "command": command,
    "logPath": logPath,
    "cwd": cwd,
    "state": $state,
    "exitCode": exitCode,
    "error": error,
    "diskCapped": diskCapped,
    "redactSecrets": redactSecrets,
    "createdAt": createdAt,
    "updatedAt": nowIsoUtc(),
    "supervisorPid": supervisorPid
  }

proc runShellTaskSupervisor*(specPath: string): int =
  var spec: JsonNode
  try:
    var raw = readFile(specPath)
    if raw.startsWith("\xEF\xBB\xBF"):
      raw = raw[3 .. ^1]
    spec = parseJson(raw)
  except CatchableError:
    return 1
  if spec.kind != JObject:
    return 1
  try: removeFile(specPath) except OSError: discard
  let id = spec{"id"}.getInt(0)
  let command = spec{"command"}.getStr("")
  let logPath = spec{"logPath"}.getStr("")
  let metaPath = spec{"metaPath"}.getStr("")
  let stopPath = spec{"stopPath"}.getStr("")
  let exe = spec{"exe"}.getStr("")
  let cwd = spec{"cwd"}.getStr("")
  let timeout = spec{"timeout"}.getFloat(0.0)
  let redact = spec{"redactSecrets"}.getBool(true)
  let maxBytes = if spec.hasKey("maxLogBytes") and spec["maxLogBytes"].kind == JInt:
      max(1, spec["maxLogBytes"].getInt())
    else:
      ShellTaskMaxLogBytes
  let createdAt = spec{"createdAt"}.getStr(nowIsoUtc())
  var args: seq[string] = @[]
  if spec.hasKey("args") and spec["args"].kind == JArray:
    for item in spec["args"].items:
      if item.kind == JString:
        args.add(item.getStr())
  var env =
    when defined(windows): newStringTable(modeCaseInsensitive)
    else: newStringTable(modeCaseSensitive)
  if spec.hasKey("env") and spec["env"].kind == JObject:
    for key, value in spec["env"].pairs:
      if value.kind == JString:
        env[key] = value.getStr()

  let supPid = getCurrentProcessId()
  var diskCapped = false
  proc writeMeta(state: ShellTaskState, exitCode: int, error: string) =
    if metaPath.len == 0:
      return
    try:
      writeFilePrivateAtomic(metaPath, encodeJsonUtf8(buildTaskMeta(id, command,
        logPath, cwd, createdAt, redact, state, exitCode, error, diskCapped, supPid)) & "\n")
    except CatchableError:
      discard

  if fileExists(stopPath):
    writeMeta(stsCancelled, 0, "")
    try: removeFile(stopPath) except OSError: discard
    return 0

  writeMeta(stsRunning, 0, "")
  var lastBeat = getMonoTime()
  let abort = newAbortFlag()
  abort.onIdle = proc(): bool =
    let now = getMonoTime()
    if (now - lastBeat).inMilliseconds >= ShellTaskHeartbeatMs:
      lastBeat = now
      writeMeta(stsRunning, 0, "")
    fileExists(stopPath)

  var finalState = stsFailed
  var exitCode = 0
  var errorMsg = ""
  try:
    let log = open(logPath, fmWrite)
    defer: log.close()
    var writtenBytes = 0
    let outcome = runProcessCapture(exe, args, cwd, env, timeout, abort,
      onOutput = proc(chunk: string) =
        if diskCapped:
          return
        let text = if redact: redactSecrets(chunk).text else: chunk
        let remaining = maxBytes - writtenBytes
        if remaining <= 0:
          diskCapped = true
          log.write("\n[shell task log capped at " & $maxBytes & " bytes]\n")
          log.flushFile()
          return
        if text.len <= remaining:
          log.write(text)
          writtenBytes += text.len
        else:
          let cut = utf8BoundaryBefore(text, remaining)
          if cut > 0:
            log.write(text[0 ..< cut])
            writtenBytes += cut
          diskCapped = true
          log.write("\n[shell task log capped at " & $maxBytes & " bytes]\n")
        log.flushFile(),
      captureOutput = false)
    exitCode = outcome.exitCode
    if outcome.aborted:
      finalState = stsCancelled
    elif outcome.timedOut:
      finalState = stsTimedOut
    else:
      finalState = stsExited
  except CatchableError as e:
    finalState = stsFailed
    errorMsg = e.msg
  writeMeta(finalState, exitCode, errorMsg)
  try:
    if fileExists(stopPath):
      removeFile(stopPath)
  except OSError:
    discard
  if finalState == stsFailed: 1 else: 0

# Public manager interface

proc runningCount*(m: ShellTaskManager): int =
  if m.isNil:
    return 0
  if m.storeDir.len > 0:
    if not dirExists(tasksDir(m.storeDir)):
      return 0
    withLock m.lock:
      var storeLock = acquireStoreLock(m.storeDir)
      defer: reset(storeLock)
      return persistentRunningCountLocked(m.storeDir)
  withLock m.lock:
    result = m.runningCountLocked()

proc list*(m: ShellTaskManager): seq[ShellTaskInfo] =
  if m.isNil:
    return @[]
  if m.storeDir.len > 0:
    withLock m.lock:
      return listPersistent(m)
  withLock m.lock:
    for i in countdown(m.jobs.high, 0):
      result.add(m.jobs[i].info())

proc start*(m: ShellTaskManager, command, exe, cwd: string, args: seq[string],
            env: StringTableRef, timeout = 0.0, redactSecrets = true,
            maxLogBytes = ShellTaskMaxLogBytes): int =
  if m.storeDir.len > 0:
    withLock m.lock:
      return startPersistent(m, command, exe, cwd, args, env, timeout,
        redactSecrets, maxLogBytes)
  withLock m.lock:
    if m.runningCountLocked() >= MaxRunningShellTasks:
      raise newException(IOError, "Too many running shell tasks (limit " & $MaxRunningShellTasks & ")")
    if m.logDir.len == 0:
      let dir = createTempDir("niya-shell-", "")
      when defined(posix):
        try:
          setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
        except OSError:
          removeDir(dir)
          raise
      m.logDir = dir
    let id = m.nextId
    let (log, path) = createTempFile("shell-" & $id & "-", ".log", m.logDir)
    log.close()
    let preview = command[0 ..< utf8BoundaryBefore(command, 512)]
    let job = ShellTask(id: id, command: preview, logPath: path, exe: exe, cwd: cwd,
      createdAt: nowIsoUtc(), args: args, env: env, timeout: timeout,
      redactSecrets: redactSecrets, maxLogBytes: maxLogBytes, abort: newAbortFlag())
    try:
      createThread(job.thread, runTask, job)
    except CatchableError:
      removeFile(path)
      raise
    if m.jobs.len >= MaxShellTasks:
      for i, old in m.jobs:
        if old.done.load(moAcquire):
          joinThread(old.thread)
          try: removeFile(old.logPath)
          except OSError: discard # The session directory is also cleaned on exit.
          m.jobs.delete(i)
          break
    m.jobs.add(job)
    inc m.nextId
    result = id

proc stop*(m: ShellTaskManager, id: int): string =
  if m.isNil:
    return "Unknown shell task #" & $id
  if m.storeDir.len > 0:
    withLock m.lock:
      return stopPersistent(m, id)
  withLock m.lock:
    for job in m.jobs:
      if job.id == id:
        if job.done.load(moAcquire): return "Shell task #" & $id & " has already finished."
        job.abort.aborted = true
        return ""
    result = "Unknown shell task #" & $id

proc readTail*(m: ShellTaskManager, id: int): ShellTaskLog =
  if m.isNil:
    result.error = "Unknown shell task #" & $id
    return
  if m.storeDir.len > 0:
    withLock m.lock:
      return readTailPersistent(m, id)
  withLock m.lock:
    for job in m.jobs:
      if job.id != id:
        continue
      result.task = job.info()
      let tail = readLogTail(job.logPath, job.redactSecrets)
      result.text = tail.text
      result.error = tail.error
      result.truncated = tail.truncated
      result.diskCapped = job.diskCapped.load(moAcquire)
      return
    result.error = "Unknown shell task #" & $id

proc clear*(m: ShellTaskManager) =
  if m.isNil:
    return
  if m.storeDir.len > 0:
    withLock m.lock:
      clearPersistent(m)
    return
  withLock m.lock:
    for job in m.jobs:
      if not job.done.load(moAcquire):
        job.abort.aborted = true
    for job in m.jobs:
      joinThread(job.thread)
    m.jobs.setLen(0)
    if m.logDir.len > 0:
      try: removeDir(m.logDir)
      except OSError: discard
      m.logDir.setLen(0)

proc close*(m: ShellTaskManager) =
  if m.isNil:
    return
  if m.storeDir.len == 0:
    m.clear()
  deinitLock(m.lock)
