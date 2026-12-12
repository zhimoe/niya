# Session-scoped shell processes. Workers stream output to disk independently of turns.

import std/[atomics, locks, os, strtabs, strutils, tempfiles]
import ./[process_io, types, utf8]

const
  MaxRunningShellTasks* = 8
  MaxShellTasks = 32
  ShellTaskTailBytes* = 16 * 1024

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
    state*: ShellTaskState
    exitCode*: int
    error*: string

  ShellTaskLog* = object
    task*: ShellTaskInfo
    text*, error*: string
    truncated*: bool

  ShellTask = ref object
    id: int
    command, logPath, exe, cwd: string
    args: seq[string]
    env: StringTableRef
    timeout: float
    abort: AbortFlag
    done: Atomic[bool]
    state: ShellTaskState
    exitCode: int
    error: string
    thread: Thread[ShellTask]

  ShellTaskManager* = ref object
    lock: Lock
    jobs: seq[ShellTask]
    logDir: string
    nextId: int

proc newShellTaskManager*(): ShellTaskManager =
  result = ShellTaskManager(nextId: 1)
  initLock(result.lock)

proc runTask(job: ShellTask) {.thread.} =
  try:
    if job.abort.aborted:
      job.state = stsCancelled
      return
    let log = open(job.logPath, fmWrite)
    defer: log.close()
    let outcome = block:
      # The worker owns the process and log; this callback never reaches the UI.
      {.cast(gcsafe).}:
        runProcessCapture(job.exe, job.args, job.cwd, job.env, job.timeout, job.abort,
          onOutput = proc(chunk: string) =
            log.write(chunk)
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
  result = ShellTaskInfo(id: job.id, command: job.command, logPath: job.logPath)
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

proc runningCount*(m: ShellTaskManager): int =
  if m.isNil: return 0
  withLock m.lock:
    result = m.runningCountLocked()

proc list*(m: ShellTaskManager): seq[ShellTaskInfo] =
  withLock m.lock:
    for i in countdown(m.jobs.high, 0):
      result.add(m.jobs[i].info())

proc start*(m: ShellTaskManager, command, exe, cwd: string, args: seq[string],
            env: StringTableRef, timeout = 0.0): int =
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
      args: args, env: env, timeout: timeout, abort: newAbortFlag())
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
  withLock m.lock:
    for job in m.jobs:
      if job.id == id:
        if job.done.load(moAcquire): return "Shell task #" & $id & " has already finished."
        job.abort.aborted = true
        return ""
    result = "Unknown shell task #" & $id

proc readTail*(m: ShellTaskManager, id: int): ShellTaskLog =
  withLock m.lock:
    for job in m.jobs:
      if job.id != id: continue
      result.task = job.info()
      try:
        let log = open(job.logPath)
        defer: log.close()
        let size = getFileSize(log)
        let offset = max(0'i64, size - ShellTaskTailBytes)
        result.truncated = offset > 0
        log.setFilePos(offset)
        var data = newString(int(size - offset))
        if data.len > 0:
          data.setLen(log.readBuffer(addr data[0], data.len))
        let first = if offset > 0: utf8BoundaryAfter(data, 0) else: 0
        result.text = replaceInvalidUtf8(data[first .. ^1]).replace("\r\n", "\n")
      except CatchableError as e:
        result.error = e.msg
      return
    result.error = "Unknown shell task #" & $id

proc clear*(m: ShellTaskManager) =
  if m.isNil: return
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
  if m.isNil: return
  m.clear()
  deinitLock(m.lock)
