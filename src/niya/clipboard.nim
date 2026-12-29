import std/[base64, os, osproc, streams, terminal]
when defined(windows): import std/unicode

proc buildOsc52Sequence*(text: string): string =
  ## Encode text as an ANSI OSC 52 clipboard sequence (supported by Windows Terminal, iTerm2, WezTerm, Alacritty, Kitty, SSH).
  "\x1b]52;c;" & base64.encode(text) & "\x07"

when defined(windows):
  proc encodeUtf16LeBom(text: string): string =
    result = newStringOfCap(text.len * 2 + 2)
    result.add('\xFF')
    result.add('\xFE')
    for r in text.runes:
      let cp = uint32(r)
      if cp <= 0xFFFF'u32:
        result.add(char(cp and 0xFF'u32))
        result.add(char((cp shr 8) and 0xFF'u32))
      else:
        let u = cp - 0x10000'u32
        let hi = 0xD800'u32 or (u shr 10)
        let lo = 0xDC00'u32 or (u and 0x3FF'u32)
        result.add(char(hi and 0xFF'u32))
        result.add(char((hi shr 8) and 0xFF'u32))
        result.add(char(lo and 0xFF'u32))
        result.add(char((lo shr 8) and 0xFF'u32))

proc pipeToCommand(exe: string, args: openArray[string], text: string, detachOutput = false): bool =
  let fullExe = findExe(exe)
  if fullExe.len == 0:
    return false
  try:
    let p = when defined(posix):
      if detachOutput and findExe("sh").len > 0:
        # Redirect stdout/stderr to /dev/null so background clipboard owners (xclip/wl-copy) do not hold pipe FDs open.
        startProcess("/bin/sh", args = @["-c", "exec \"$@\" >/dev/null 2>&1", "_", fullExe] & @args,
          options = {poUsePath})
      else:
        startProcess(fullExe, args = args, options = {poUsePath})
    else:
      startProcess(fullExe, args = args, options = {poUsePath})
    defer:
      try: p.close() except CatchableError: discard
    p.inputStream.write(text)
    p.inputStream.close()
    let code = p.waitForExit(timeout = 1500)
    if code == -1 and p.peekExitCode() == -1:
      try: p.terminate() except CatchableError: discard
      discard p.waitForExit(timeout = 300)
      return false
    return code == 0
  except CatchableError:
    return false

proc copyToClipboard*(text: string, allowOsc52 = true): tuple[ok: bool, methodUsed: string] =
  ## Copy text to the user's clipboard using native OS clipboard commands plus OSC 52 terminal fallback.
  if text.len == 0:
    return (false, "empty")

  var oscSent = false
  if allowOsc52 and stdout.isatty():
    stdout.write(buildOsc52Sequence(text))
    stdout.flushFile()
    oscSent = true

  when defined(macosx):
    if pipeToCommand("pbcopy", [], text):
      return (true, if oscSent: "pbcopy + OSC52" else: "pbcopy")
  elif defined(windows):
    let payload = encodeUtf16LeBom(text)
    if pipeToCommand("clip", [], payload) or pipeToCommand("clip.exe", [], payload):
      return (true, if oscSent: "clip.exe + OSC52" else: "clip.exe")
  else:
    if getEnv("WAYLAND_DISPLAY").len > 0 and pipeToCommand("wl-copy", [], text, detachOutput = true):
      return (true, if oscSent: "wl-copy + OSC52" else: "wl-copy")
    if pipeToCommand("xclip", ["-selection", "clipboard"], text, detachOutput = true):
      return (true, if oscSent: "xclip + OSC52" else: "xclip")
    if pipeToCommand("xsel", ["--clipboard", "--input"], text, detachOutput = true):
      return (true, if oscSent: "xsel + OSC52" else: "xsel")

  if oscSent:
    return (true, "OSC52")
  (false, "unavailable")
