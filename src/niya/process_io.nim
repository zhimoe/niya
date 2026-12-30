# Process groups and bounded, cancellable stdout/stderr capture.

import std/[monotimes, os, osproc, streams, strtabs, times]
when defined(windows):
  import std/winlean
else:
  import std/posix
  when defined(macosx) or defined(freebsd) or defined(openbsd) or defined(netbsd):
    const PtyHeader = "<util.h>"
    const TiocscttyVal = culong(0x20007461)
    const TiocswinszVal = culong(0x80087467)
  else:
    const PtyHeader = "<pty.h>"
    {.passl: "-lutil".}
    const TiocscttyVal = culong(0x540E)
    const TiocswinszVal = culong(0x5414)
  type
    PtyWinsize {.importc: "struct winsize", header: "<sys/ioctl.h>".} = object
      ws_row: cushort
      ws_col: cushort
      ws_xpixel: cushort
      ws_ypixel: cushort
  proc cOpenPty(amaster, aslave: ptr cint, name: cstring, termp: pointer,
                winp: ptr PtyWinsize): cint {.importc: "openpty", header: PtyHeader.}
  proc cIoctl(fd: cint, req: culong): cint {.importc: "ioctl", header: "<sys/ioctl.h>", varargs.}
  proc cChdir(path: cstring): cint {.importc: "chdir", header: "<unistd.h>".}
  proc cExecve(path: cstring, argv, envp: cstringArray): cint {.importc: "execve", header: "<unistd.h>".}
  proc cExecvp(file: cstring, argv: cstringArray): cint {.importc: "execvp", header: "<unistd.h>".}
import ./[types, utf8]

# Cross-platform process helpers (timeout, non-blocking drain, process-tree termination)

when defined(windows):
  proc peekNamedPipeWin(
    hNamedPipe: Handle,
    lpBuffer: pointer,
    nBufferSize: int32,
    lpBytesRead: ptr int32,
    lpTotalBytesAvail: ptr int32,
    lpBytesLeftThisMessage: ptr int32
  ): WINBOOL {.stdcall, dynlib: "kernel32", importc: "PeekNamedPipe".}

proc killProcessTree*(p: Process) =
  ## Terminate a child process and its descendants across POSIX and Windows.
  if p.isNil:
    return
  let pid = p.processID()
  when defined(windows):
    if pid > 0 and p.running():
      try:
        discard execCmdEx("taskkill /pid " & $pid & " /T /F", options = {poUsePath, poDaemon})
      except CatchableError:
        discard
    try:
      p.terminate()
    except CatchableError:
      discard
  else:
    if pid > 0:
      # Try process group first when available, then direct PID.
      discard kill(Pid(-pid), SIGTERM)
      discard kill(Pid(pid), SIGTERM)
      sleep(80)
      discard kill(Pid(-pid), SIGKILL)
      if p.running():
        discard kill(Pid(pid), SIGKILL)

proc readAvailableFd*(fd: FileHandle): tuple[data: string, eof: bool] =
  when defined(windows):
    var avail: int32 = 0
    if peekNamedPipeWin(Handle(fd), nil, 0, nil, addr avail, nil) == 0:
      return ("", true)
    if avail <= 0:
      return ("", false)
    let toRead = min(avail.int, 16384)
    var buf = newString(toRead)
    var bytesRead: int32 = 0
    if readFile(Handle(fd), addr buf[0], toRead.int32, addr bytesRead, nil) == 0 or bytesRead <= 0:
      return ("", true)
    buf.setLen(bytesRead.int)
    return (buf, false)
  else:
    var pfd: TPollfd
    pfd.fd = cint(fd)
    pfd.events = cshort(POLLIN or POLLHUP)
    pfd.revents = 0
    let rc = poll(addr pfd, 1, 0)
    if rc <= 0:
      return ("", false)
    if (pfd.revents and POLLIN) != 0:
      var buf = newString(16384)
      let n = posix.read(cint(fd), addr buf[0], buf.len)
      if n > 0:
        buf.setLen(n)
        return (buf, false)
      elif n == 0:
        return ("", true)
      elif osLastError() == OSErrorCode(EINTR):
        return ("", false)
    if (pfd.revents and POLLHUP) != 0:
      return ("", true)
    ("", false)

proc runProcessCapture*(
  exe: string,
  args: openArray[string],
  cwd: string,
  env: StringTableRef,
  timeoutSec: float,
  abort: AbortFlag,
  stdinPayload = "",
  onOutput: proc(delta: string) {.closure.} = nil,
  captureOutput = true,
  captureLimit = 8 * 1024 * 1024
): tuple[output: string, exitCode: int, timedOut: bool, aborted: bool, wallSec: float] =
  ## Spawn a process without shell injection, stream combined stdout+stderr with deadline & abort support.
  let startMono = getMonoTime()
  let opts: set[ProcessOption] =
    when defined(windows):
      {poUsePath, poStdErrToStdOut, poInteractive, poDaemon}
    else:
      {poUsePath, poStdErrToStdOut, poDaemon}

  let p = startProcess(exe, workingDir = cwd, args = args, env = env, options = opts)
  defer:
    try: p.close() except CatchableError: discard
  var settled = false
  defer:
    if not settled:
      killProcessTree(p)
      discard p.waitForExit(timeout = 1000)

  if stdinPayload.len > 0:
    try:
      p.inputStream.write(stdinPayload)
      p.inputStream.flush()
    except CatchableError:
      discard
  try:
    p.inputStream.close()
  except CatchableError:
    discard

  let outFd = p.outputHandle()
  var output = newStringOfCap(4096)
  var pending = ""
  proc addOutput(chunk: string) =
    if captureOutput and output.len < captureLimit:
      output.add(chunk[0 ..< min(chunk.len, captureLimit - output.len)])
    if not onOutput.isNil:
      pending.add(chunk)
      let endAt = completeUtf8Prefix(pending)
      if endAt > 0:
        onOutput(pending[0 ..< endAt])
        pending = pending[endAt .. ^1]
  var eof = false
  var timedOut = false
  var wasAborted = false
  let hasDeadline = timeoutSec > 0.0

  while true:
    if abort.pollAbort():
      wasAborted = true
      killProcessTree(p)
      break

    let elapsedSec = (getMonoTime() - startMono).inMilliseconds.float / 1000.0
    if hasDeadline and elapsedSec >= timeoutSec:
      timedOut = true
      killProcessTree(p)
      discard p.waitForExit(timeout = 500)
      for _ in 0 ..< 64:
        let (tailChunk, hitEof) = readAvailableFd(outFd)
        if tailChunk.len > 0:
          addOutput(tailChunk)
        if hitEof or tailChunk.len == 0:
          break
      break

    if eof:
      if not p.running(): break
      sleep(15)
      continue

    let (chunk, hitEof) = readAvailableFd(outFd)
    if chunk.len > 0:
      addOutput(chunk)
    elif hitEof:
      eof = true
    elif not p.running():
      # Drain any final bytes queued right as the process exited.
      let (tailChunk, _) = readAvailableFd(outFd)
      if tailChunk.len == 0: break
      addOutput(tailChunk)
    else:
      when defined(windows):
        sleep(15)
      else:
        var pfd: TPollfd
        pfd.fd = cint(outFd)
        pfd.events = cshort(POLLIN or POLLHUP)
        pfd.revents = 0
        discard poll(addr pfd, 1, 25)

  var code = 1
  if not timedOut and not wasAborted:
    code = p.waitForExit()
  else:
    discard p.waitForExit(timeout = 1000)
    if p.peekExitCode() == -1:
      killProcessTree(p)
      discard p.waitForExit(timeout = 500)
  settled = true
  if pending.len > 0:
    onOutput(pending)

  let wall = (getMonoTime() - startMono).inMilliseconds.float / 1000.0
  (output, code, timedOut, wasAborted, wall)

proc runInteractiveTtyCommand*(
  exe: string,
  args: openArray[string],
  cwd: string,
  env: StringTableRef
): int =
  ## Run an interactive command directly attached to the parent TTY streams.
  let p = startProcess(exe, workingDir = cwd, args = args, env = env,
    options = {poUsePath, poParentStreams})
  defer:
    try: p.close() except CatchableError: discard
  p.waitForExit()

when not defined(windows):
  proc readAvailablePtyFd(fd: cint): tuple[data: string, eof: bool] =
    var pfd: TPollfd
    pfd.fd = fd
    pfd.events = cshort(POLLIN or POLLHUP)
    pfd.revents = 0
    let rc = poll(addr pfd, 1, 0)
    if rc <= 0:
      return ("", false)
    if (pfd.revents and POLLIN) != 0:
      var buf = newString(16384)
      let n = posix.read(fd, addr buf[0], buf.len)
      if n > 0:
        buf.setLen(n)
        return (buf, false)
      elif n == 0:
        return ("", true)
      else:
        let err = osLastError()
        if err == OSErrorCode(EINTR) or err == OSErrorCode(EAGAIN):
          return ("", false)
        if err == OSErrorCode(EIO):
          return ("", true)
    if (pfd.revents and POLLHUP) != 0:
      return ("", true)
    ("", false)

  proc killPtyProcessGroup(pid: Pid) =
    if pid <= 0: return
    discard kill(Pid(-pid), SIGTERM)
    discard kill(pid, SIGTERM)
    sleep(80)
    discard kill(Pid(-pid), SIGKILL)
    discard kill(pid, SIGKILL)

  proc reapPtyChild(pid: Pid, blocking: bool, exitCode: var int): bool =
    var status: cint = 0
    let flags = if blocking: cint(0) else: WNOHANG
    let rc = waitpid(pid, status, flags)
    if rc == pid:
      if WIFEXITED(status):
        exitCode = int(WEXITSTATUS(status))
      elif WIFSIGNALED(status):
        exitCode = 128 + int(WTERMSIG(status))
      else:
        exitCode = 1
      return true
    false

proc runProcessPtyCapture*(
  exe: string,
  args: openArray[string],
  cwd: string,
  env: StringTableRef,
  timeoutSec: float,
  abort: AbortFlag,
  stdinPayload = "",
  cols = 120,
  rows = 36,
  onOutput: proc(delta: string) {.closure.} = nil,
  captureOutput = true
): tuple[output: string, exitCode: int, timedOut: bool, aborted: bool, wallSec: float] =
  ## Run a command attached to a real POSIX pseudo-terminal (PTY) with bounded capture,
  ## optional scripted input, timeout, and cancellation.
  when defined(windows):
    raise newException(IOError, "PTY tool execution is only supported on POSIX systems; use /shell for interactive commands on Windows.")
  else:
    let startMono = getMonoTime()
    let resolvedExe = if exe.isAbsolute: exe else: findExe(exe)
    let launchExe = if resolvedExe.len > 0: resolvedExe else: exe
    var masterFd: cint = -1
    var slaveFd: cint = -1
    var ws = PtyWinsize(
      ws_row: cushort(clamp(rows, 10, 500)),
      ws_col: cushort(clamp(cols, 20, 500))
    )
    if cOpenPty(addr masterFd, addr slaveFd, nil, nil, addr ws) != 0:
      raiseOSError(osLastError(), "openpty")
    var masterClosed = false
    defer:
      if not masterClosed and masterFd >= 0:
        discard posix.close(masterFd)
        masterClosed = true
      if slaveFd >= 0:
        discard posix.close(slaveFd)

    # Prepare all C arrays BEFORE fork() so the child stays strictly async-signal-safe.
    var argvSeq = @[launchExe]
    for a in args:
      argvSeq.add(a)
    let argvArr = allocCStringArray(argvSeq)
    defer: deallocCStringArray(argvArr)

    var envArr: cstringArray = nil
    if not env.isNil:
      var envSeq: seq[string] = @[]
      for k, v in env.pairs:
        envSeq.add(k & "=" & v)
      envArr = allocCStringArray(envSeq)
    defer:
      if not envArr.isNil:
        deallocCStringArray(envArr)

    let exeCstr = launchExe.cstring
    let cwdCstr = cwd.cstring
    let pid = fork()
    if pid < 0:
      raiseOSError(osLastError(), "fork")
    if pid == 0:
      discard posix.close(masterFd)
      discard setsid()
      discard cIoctl(slaveFd, TiocscttyVal, cint(0))
      discard cIoctl(slaveFd, TiocswinszVal, addr ws)
      discard dup2(slaveFd, 0)
      discard dup2(slaveFd, 1)
      discard dup2(slaveFd, 2)
      if slaveFd > 2:
        discard posix.close(slaveFd)
      if cwd.len > 0:
        discard cChdir(cwdCstr)
      if not envArr.isNil:
        discard cExecve(exeCstr, argvArr, envArr)
      else:
        discard cExecvp(exeCstr, argvArr)
      posix.exitnow(127)

    discard posix.close(slaveFd)
    slaveFd = -1

    var reaped = false
    var code = 1
    defer:
      if not reaped:
        killPtyProcessGroup(pid)
        for _ in 0 ..< 20:
          if reapPtyChild(pid, blocking = false, code):
            reaped = true
            break
          sleep(25)

    if stdinPayload.len > 0:
      var written = 0
      while written < stdinPayload.len:
        let n = posix.write(masterFd, unsafeAddr stdinPayload[written], stdinPayload.len - written)
        if n > 0:
          written += n
        elif n < 0 and osLastError() == OSErrorCode(EINTR):
          continue
        else:
          break

    var output = newStringOfCap(4096)
    var pending = ""
    proc addOutput(chunk: string) =
      if captureOutput: output.add(chunk)
      if not onOutput.isNil:
        pending.add(chunk)
        let endAt = completeUtf8Prefix(pending)
        if endAt > 0:
          onOutput(pending[0 ..< endAt])
          pending = pending[endAt .. ^1]

    var eof = false
    var timedOut = false
    var wasAborted = false
    let hasDeadline = timeoutSec > 0.0

    while true:
      if abort.pollAbort():
        wasAborted = true
        killPtyProcessGroup(pid)
        break

      let elapsedSec = (getMonoTime() - startMono).inMilliseconds.float / 1000.0
      if hasDeadline and elapsedSec >= timeoutSec:
        timedOut = true
        killPtyProcessGroup(pid)
        for _ in 0 ..< 64:
          let (tailChunk, hitEof) = readAvailablePtyFd(masterFd)
          if tailChunk.len > 0:
            addOutput(tailChunk)
          if hitEof or tailChunk.len == 0:
            break
        break

      if not reaped:
        reaped = reapPtyChild(pid, blocking = false, code)

      if eof:
        if reaped: break
        sleep(15)
        continue

      let (chunk, hitEof) = readAvailablePtyFd(masterFd)
      if chunk.len > 0:
        addOutput(chunk)
      elif hitEof:
        eof = true
      elif reaped:
        let (tailChunk, _) = readAvailablePtyFd(masterFd)
        if tailChunk.len == 0: break
        addOutput(tailChunk)
      else:
        var pfd: TPollfd
        pfd.fd = masterFd
        pfd.events = cshort(POLLIN or POLLHUP)
        pfd.revents = 0
        discard poll(addr pfd, 1, 25)

    if not reaped:
      if not timedOut and not wasAborted:
        reaped = reapPtyChild(pid, blocking = true, code)
      else:
        for _ in 0 ..< 25:
          if reapPtyChild(pid, blocking = false, code):
            reaped = true
            break
          sleep(20)
        if not reaped:
          killPtyProcessGroup(pid)
          for _ in 0 ..< 20:
            if reapPtyChild(pid, blocking = false, code):
              reaped = true
              break
            sleep(25)

    if pending.len > 0:
      onOutput(pending)
    let wall = (getMonoTime() - startMono).inMilliseconds.float / 1000.0
    (output, code, timedOut, wasAborted, wall)

proc launchDetached*(exe: string, args: seq[string]): tuple[ok: bool, error: string] =
  try:
    when defined(windows):
      # A detached supervisor must not keep its parent's RPC pipes alive.
      # osproc.startProcess enables handle inheritance even with poDaemon.
      var command = quoteShellWindows(exe)
      for arg in args: command.add(" " & quoteShellWindows(arg))
      var startup: STARTUPINFO
      startup.cb = sizeof(startup).cint
      var info: PROCESS_INFORMATION
      var line = newWideCString(command)
      if createProcessW(nil, line, nil, nil, 0, CREATE_NO_WINDOW,
                        nil, nil, startup, info) == 0:
        raiseOSError(osLastError())
      discard closeHandle(info.hThread)
      discard closeHandle(info.hProcess)
      (true, "")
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
        return (false, "Timed out launching process")
      if code != 0:
        return (false, "Failed to launch process (exit " & $code & ")")
      (true, "")
  except CatchableError as e:
    (false, e.msg)
