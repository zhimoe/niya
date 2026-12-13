# Process groups and bounded, cancellable stdout/stderr capture.

import std/[monotimes, os, osproc, streams, strtabs, times]
when defined(windows):
  import std/winlean
else:
  import std/posix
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
  captureOutput = true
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

