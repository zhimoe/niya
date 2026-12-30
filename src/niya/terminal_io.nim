# Cross-platform terminal I/O: ANSI/OSC8 styling, Unicode widths, raw keys, bracketed paste, and clipboard.

import std/[base64, options, os, strutils, terminal, unicode]
when defined(macosx) or defined(windows):
  import std/tempfiles
when defined(windows):
  import std/[monotimes, times, winlean]
else:
  import std/[posix, termios]
import ./[amber_theme, types, utf8, clipboard, process_io]
export clipboard

type
  KeyKind* = enum
    kkUp
    kkDown
    kkLeft
    kkRight
    kkHome
    kkEnd
    kkDelete
    kkPageUp
    kkPageDown
    kkScrollUp
    kkScrollDown
    kkMousePress
    kkMouseDrag
    kkMouseRelease
    kkMouseOther
    kkWordLeft
    kkWordRight
    kkEnter
    kkAltEnter
    kkAltM
    kkNewline
    kkEscape
    kkSpace
    kkTab
    kkShiftTab
    kkBackspace
    kkCtrlA
    kkCtrlC
    kkCtrlD
    kkEof
    kkCtrlE
    kkCtrlG
    kkCtrlK
    kkCtrlL
    kkCtrlN
    kkCtrlO
    kkCtrlP
    kkCtrlQ
    kkCtrlR
    kkCtrlS
    kkCtrlU
    kkCtrlV
    kkCtrlW
    kkCtrlY
    kkUndo
    kkPaste
    kkChar

  ScreenPoint* = tuple[row, col: int]

  KeyEvent* = object
    kind*: KeyKind
    ch*: char
    text*: string
    mouse*: ScreenPoint

var colorsEnabled = true

when defined(windows):
  const
    CP_UTF8_ID = 65001'u32

  type
    ConsoleOutputMode = object
      handle: Handle
      original: DWORD
      available: bool

    ConsoleSmallRect = object
      left, top, right, bottom: SHORT

    ConsoleScreenBufferInfoWin = object
      dwSize: COORD
      dwCursorPosition: COORD
      wAttributes: int16
      srWindow: ConsoleSmallRect
      dwMaximumWindowSize: COORD

  var windowsVtOutput = false
  var consoleOutputModes: array[2, ConsoleOutputMode]
  var originalInputCodePage, originalOutputCodePage: uint32

  proc getConsoleOutputCPWin(): uint32
    {.stdcall, dynlib: "kernel32", importc: "GetConsoleOutputCP".}
  proc getConsoleCPWin(): uint32
    {.stdcall, dynlib: "kernel32", importc: "GetConsoleCP".}
  proc setConsoleOutputCPWin(wCodePageID: uint32): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "SetConsoleOutputCP".}
  proc setConsoleCPWin(wCodePageID: uint32): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "SetConsoleCP".}
  proc getConsoleScreenBufferInfoWin(hConsoleOutput: Handle,
      lpConsoleScreenBufferInfo: ptr ConsoleScreenBufferInfoWin): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "GetConsoleScreenBufferInfo".}
  proc writeConsoleW(hConsoleOutput: Handle, lpBuffer: pointer, nNumberOfCharsToWrite: DWORD,
      lpNumberOfCharsWritten: ptr DWORD, lpReserved: pointer): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "WriteConsoleW".}

  proc isConsoleHandle(handle: Handle): bool =
    var mode: DWORD
    getConsoleMode(handle, addr mode) != 0

  proc enableConsoleVtOutput(output: ConsoleOutputMode): bool =
    if not output.available:
      return false
    let mode = output.original or ENABLE_PROCESSED_OUTPUT or ENABLE_VIRTUAL_TERMINAL_PROCESSING
    mode == output.original or setConsoleMode(output.handle, mode) != 0

  proc readWideConsole(handle: Handle, buffer: pointer, capacity: DWORD, count: ptr DWORD,
                       control: pointer): WINBOOL {.stdcall, dynlib: "kernel32", importc: "ReadConsoleW".}

  proc queryWindowsConsoleWindow(): tuple[ok: bool, left, top, cols, rows: int] =
    ## Query the active console screen buffer via CONOUT$ so alternate-screen dimensions stay accurate.
    var info: ConsoleScreenBufferInfoWin
    let conout = createFileW(newWideCString("CONOUT$"), DWORD(GENERIC_READ or GENERIC_WRITE),
      DWORD(FILE_SHARE_READ or FILE_SHARE_WRITE), nil, DWORD(OPEN_EXISTING), 0, 0)
    if conout != INVALID_HANDLE_VALUE and conout != 0:
      defer: discard closeHandle(conout)
      if getConsoleScreenBufferInfoWin(conout, addr info) != 0:
        let cols = int(info.srWindow.right - info.srWindow.left + 1)
        let rows = int(info.srWindow.bottom - info.srWindow.top + 1)
        if cols > 0 and rows > 0:
          return (true, int(info.srWindow.left), int(info.srWindow.top), cols, rows)
    let fallback = getStdHandle(STD_OUTPUT_HANDLE)
    if getConsoleScreenBufferInfoWin(fallback, addr info) != 0:
      let cols = int(info.srWindow.right - info.srWindow.left + 1)
      let rows = int(info.srWindow.bottom - info.srWindow.top + 1)
      if cols > 0 and rows > 0:
        return (true, int(info.srWindow.left), int(info.srWindow.top), cols, rows)

  proc writeWindowsConsole(text: string): bool =
    ## Write UTF-16 directly via WriteConsoleW to avoid CRT 4KB stdio buffer splits mid-UTF8/CSI.
    if text.len == 0:
      return true
    let handle = getStdHandle(STD_OUTPUT_HANDLE)
    if not isConsoleHandle(handle):
      return false
    try:
      stdout.flushFile()
    except IOError:
      discard
    let wide = newWideCString(text)
    let totalUnits = wide.len
    if totalUnits <= 0:
      return true
    let units = cast[ptr UncheckedArray[uint16]](addr wide[0])
    var offset = 0
    while offset < totalUnits:
      var chunk = min(8192, totalUnits - offset)
      if offset + chunk < totalUnits and units[offset + chunk - 1] in 0xD800'u16 .. 0xDBFF'u16 and chunk > 1:
        dec chunk
      var written: DWORD
      if writeConsoleW(handle, addr units[offset], DWORD(chunk), addr written, nil) == 0:
        return false
      if written == 0:
        return false
      offset += int(written)
    true

proc ensureWindowsVtOutput*() =
  ## Re-verify VT output processing and UTF-8 codepage after external processes or editor handoff.
  when defined(windows):
    for i, id in [STD_OUTPUT_HANDLE, STD_ERROR_HANDLE]:
      let handle = getStdHandle(id)
      var mode: DWORD
      if getConsoleMode(handle, addr mode) != 0:
        let desired = mode or ENABLE_PROCESSED_OUTPUT or ENABLE_VIRTUAL_TERMINAL_PROCESSING
        if desired != mode:
          discard setConsoleMode(handle, desired)
        if i == 0:
          windowsVtOutput = (desired == mode) or (getConsoleMode(handle, addr mode) != 0 and
            (mode and ENABLE_VIRTUAL_TERMINAL_PROCESSING) != 0)
    if consoleOutputModes[0].available or consoleOutputModes[1].available:
      if getConsoleOutputCPWin() != CP_UTF8_ID:
        discard setConsoleOutputCPWin(CP_UTF8_ID)
    if isConsoleHandle(getStdHandle(STD_INPUT_HANDLE)) and getConsoleCPWin() != CP_UTF8_ID:
      discard setConsoleCPWin(CP_UTF8_ID)

proc isStdinTty*(): bool =
  when defined(windows): isConsoleHandle(getStdHandle(STD_INPUT_HANDLE))
  else: stdin.isatty()

proc isStdoutTty*(): bool =
  when defined(windows): isConsoleHandle(getStdHandle(STD_OUTPUT_HANDLE))
  else: stdout.isatty()

proc supportsAnsiOutput*(): bool =
  if not isStdoutTty() or getEnv("TERM").toLowerAscii() == "dumb":
    return false
  when defined(windows): windowsVtOutput
  else: true

proc initTerminal*() =
  ## Enable UTF-8 and ANSI Virtual Terminal sequences (including native Windows Terminal / Conhost).
  when defined(windows):
    if isStdinTty():
      let codePage = getConsoleCPWin()
      if codePage != 0 and codePage != CP_UTF8_ID and setConsoleCPWin(CP_UTF8_ID) != 0:
        originalInputCodePage = codePage
    # Stdout and stderr can refer to the same console screen buffer. Read
    # both original modes before setting either one.
    for i, id in [STD_OUTPUT_HANDLE, STD_ERROR_HANDLE]:
      let handle = getStdHandle(id)
      var mode: DWORD
      let available = getConsoleMode(handle, addr mode) != 0
      consoleOutputModes[i] = ConsoleOutputMode(handle: handle, original: mode, available: available)
    if consoleOutputModes[0].available or consoleOutputModes[1].available:
      let codePage = getConsoleOutputCPWin()
      if codePage != 0 and codePage != CP_UTF8_ID and setConsoleOutputCPWin(CP_UTF8_ID) != 0:
        originalOutputCodePage = codePage
    windowsVtOutput = enableConsoleVtOutput(consoleOutputModes[0])
    discard enableConsoleVtOutput(consoleOutputModes[1])

  colorsEnabled = getEnv("NO_COLOR").len == 0 and isStdinTty() and supportsAnsiOutput()

proc restoreTerminal*() =
  when defined(windows):
    for output in consoleOutputModes.mitems:
      if output.available:
        discard setConsoleMode(output.handle, output.original)
        output.available = false
    windowsVtOutput = false
    if originalInputCodePage != 0:
      discard setConsoleCPWin(originalInputCodePage)
      originalInputCodePage = 0
    if originalOutputCodePage != 0:
      discard setConsoleOutputCPWin(originalOutputCodePage)
      originalOutputCodePage = 0

proc isInteractiveTerminal*(): bool =
  ## Return true when both stdin and stdout are attached to an interactive TTY.
  isStdinTty() and isStdoutTty()

var fullScreenActive = false

proc supportsFullScreen*(): bool =
  ## Return true when the terminal can host the fixed-layout alternate screen (interactive, non-dumb).
  if not isInteractiveTerminal() or not supportsAnsiOutput():
    return false
  when defined(windows): true # CMD and Windows Terminal can leave TERM unset.
  else: getEnv("TERM").len > 0

proc readTerminalLine*(line: var string, echoInput = true): bool =
  ## Let the console host edit and compose a full line when raw input is unavailable.
  when defined(windows):
    if isStdinTty():
      let handle = getStdHandle(STD_INPUT_HANDLE)
      var originalMode: DWORD
      if getConsoleMode(handle, addr originalMode) != 0:
        var cooked = (originalMode or ENABLE_LINE_INPUT or ENABLE_PROCESSED_INPUT) and
          not DWORD(ENABLE_VIRTUAL_TERMINAL_INPUT)
        if echoInput:
          cooked = cooked or ENABLE_ECHO_INPUT
        else:
          cooked = cooked and not DWORD(ENABLE_ECHO_INPUT)
        if cooked != originalMode and setConsoleMode(handle, cooked) == 0:
          return false
        defer:
          if cooked != originalMode: discard setConsoleMode(handle, originalMode)
        var units: seq[Utf16Char]
        var buffer: array[512, Utf16Char]
        while true:
          var count: DWORD
          if readWideConsole(handle, addr buffer[0], DWORD(buffer.len), addr count, nil) == 0 or count == 0:
            return false
          units.add(buffer.toOpenArray(0, count.int - 1))
          if cast[uint16](units[^1]) == 10:
            break
        units.add(Utf16Char(0))
        line = strutils.strip($cast[WideCString](addr units[0]), leading = false, chars = {'\r', '\n'})
        return line != "\x1a"
  stdin.readLine(line)

proc writeTerminalSeq(seqText: string) =
  when defined(windows):
    if writeWindowsConsole(seqText):
      return
  stdout.write(seqText)
  stdout.flushFile()

proc enterFullScreen*() =
  ## Enter the alternate screen buffer and capture wheel and drag events.
  if fullScreenActive or not supportsFullScreen():
    return
  ensureWindowsVtOutput()
  # Reset any stale synchronized-output, SGR, scroll region, or auto-wrap state left by an unclean exit.
  when defined(windows):
    # Native Win32 ReadConsoleInput handles mouse events directly; avoid conflicting VT mouse capture in ConPTY.
    writeTerminalSeq("\x1b[?2026l\x1b[?1049h\x1b[0m\x1b[r\x1b[?7h\x1b[H\x1b[2J\x1b[?25l")
  else:
    writeTerminalSeq("\x1b[?2026l\x1b[?1049h\x1b[0m\x1b[r\x1b[?7h\x1b[H\x1b[2J\x1b[?1002h\x1b[?1006h\x1b[?25l")
  fullScreenActive = true

proc exitFullScreen*() =
  ## Leave the alternate screen buffer, release mouse capture, and restore the cursor.
  if not fullScreenActive:
    return
  writeTerminalSeq("\x1b[?2026l\x1b[?1006l\x1b[?1002l\x1b[r\x1b[?7h\x1b[0m\x1b[?25h\x1b[?1049l")
  fullScreenActive = false

proc clearFullScreen*() =
  ## Erase the whole alternate screen and home the cursor (used before modal widgets).
  if fullScreenActive:
    writeTerminalSeq("\x1b[2J\x1b[H")

proc colorsActive*(): bool =
  ## Return true when ANSI styling sequences should be emitted.
  colorsEnabled

proc setColorsEnabled*(enabled: bool) =
  ## Override ANSI color output state (used by CLI flags or deterministic rendering tests).
  colorsEnabled = enabled

proc terminalSize*(): tuple[cols: int, rows: int] =
  ## Query current terminal dimensions with safe fallbacks when stdout is not a TTY.
  var cols = 80
  var rows = 24
  when defined(windows):
    let win = queryWindowsConsoleWindow()
    if win.ok:
      return (clamp(win.cols, 20, 512), clamp(win.rows, 8, 256))
  try:
    let w = terminalWidth()
    if w > 0: cols = w
  except CatchableError:
    let envCols = getEnv("COLUMNS").strip()
    if envCols.len > 0:
      try: cols = parseInt(envCols) except ValueError: discard
  try:
    let h = terminalHeight()
    if h > 0: rows = h
  except CatchableError:
    let envRows = getEnv("LINES").strip()
    if envRows.len > 0:
      try: rows = parseInt(envRows) except ValueError: discard
  (clamp(cols, 20, 512), clamp(rows, 8, 256))

const
  BeginSyncSequence = "\x1b[?2026h"
  EndSyncSequence = "\x1b[?2026l"

proc beginSyncOutput*() =
  ## Enter DEC mode 2026 synchronized terminal output to prevent redraw flicker.
  if supportsAnsiOutput():
    stdout.write(BeginSyncSequence)

proc endSyncOutput*() =
  ## Exit DEC mode 2026 synchronized terminal output and flush stdout.
  if supportsAnsiOutput():
    stdout.write(EndSyncSequence)
  stdout.flushFile()

proc writeSyncOutput*(output: string) =
  ## Submit an already composed frame in one buffered write.
  let payload = if supportsAnsiOutput():
    BeginSyncSequence & output & EndSyncSequence
  else:
    output
  writeTerminalSeq(payload)

proc enableBracketedPaste*() =
  ## Enable xterm bracketed paste mode (`\x1b[200~` ... `\x1b[201~`).
  when not defined(windows):
    if supportsAnsiOutput():
      writeTerminalSeq("\x1b[?2004h")

proc disableBracketedPaste*() =
  ## Disable xterm bracketed paste mode cleanly before running child processes or exiting.
  when not defined(windows):
    if supportsAnsiOutput():
      writeTerminalSeq("\x1b[?2004l")

# ANSI & OSC 8 styling helpers

proc ansiWrap(code, text: string): string =
  if not colorsEnabled or text.len == 0: text
  else: "\x1b[" & code & "m" & text & "\x1b[0m"

proc styleDim*(s: string): string = ansiWrap("2", s)
proc styleBold*(s: string): string = ansiWrap("1", s)
proc styleItalic*(s: string): string = ansiWrap("3", s)
proc styleUnderline*(s: string): string = ansiWrap("4", s)
proc styleStrike*(s: string): string = ansiWrap("9", s)
proc styleGreen*(s: string): string = ansiWrap("32", s)
proc styleYellow*(s: string): string = ansiWrap("33", s)
proc styleMagenta(s: string): string = ansiWrap("35", s)
proc styleCyan*(s: string): string = ansiWrap("36", s)
proc styleBrand*(s: string): string = ansiWrap(fg(AmberToken.accent), s)
proc styleSuccess*(s: string): string = ansiWrap(fg(AmberToken.success), s)
proc styleTool*(s: string): string = ansiWrap(fg(AmberToken.info), s)
proc styleError*(s: string): string = ansiWrap(fg(AmberToken.error), s)
proc styleText*(s: string): string = ansiWrap(fg(AmberToken.text), s)
proc styleMuted*(s: string): string = ansiWrap(fg(AmberToken.muted), s)
proc styleHint*(s: string): string = ansiWrap(fg(AmberToken.dim), s)
proc styleBorder*(s: string): string = ansiWrap(fg(AmberToken.border), s)
proc styleWarning*(s: string): string = ansiWrap(fg(AmberToken.warning), s)
proc styleLink*(s: string): string = ansiWrap(fg(AmberToken.link), s)
proc styleSpecial*(s: string): string = ansiWrap(fg(AmberToken.special), s)
proc styleDiffAdded*(s: string): string =
  ansiWrap(fg(AmberToken.success) & ";" & bg(AmberToken.diffAddBg), s)
proc styleDiffRemoved*(s: string): string =
  ansiWrap(fg(AmberToken.error) & ";" & bg(AmberToken.diffRemoveBg), s)
proc styleInlineCode*(s: string): string =
  ansiWrap(fg(AmberToken.accent) & ";" & bg(AmberToken.surface), s)
proc hasTerminalControl*(text: string): bool =
  for r in text.runes:
    if r.int < 32 or r.int in 0x7f .. 0x9f:
      return true

proc styleHyperlink*(url, label: string): string =
  ## Format an OSC 8 clickable terminal hyperlink when colors are active.
  if not colorsEnabled or url.len == 0 or url.hasTerminalControl():
    return label
  "\x1b]8;;" & url & "\x07" & styleUnderline(styleLink(label)) & "\x1b]8;;\x07"

# Unicode / CJK display width and ANSI-aware wrapping

proc isCjkOrWideRune(r: Rune): bool =
  ## Return true when Unicode codepoint occupies 2 terminal cells (East Asian Wide / Fullwidth / Emoji).
  let cp = int32(r)
  (cp >= 0x1100 and cp <= 0x115F) or
  (cp >= 0x231A and cp <= 0x231B) or
  (cp >= 0x2329 and cp <= 0x232A) or
  (cp >= 0x23E9 and cp <= 0x23F3) or
  (cp >= 0x23F8 and cp <= 0x23FA) or
  (cp >= 0x25FD and cp <= 0x25FE) or
  cp == 0x2614 or cp == 0x2615 or
  (cp >= 0x2648 and cp <= 0x2653) or
  cp == 0x267F or cp == 0x2693 or cp == 0x26A1 or
  (cp >= 0x26AA and cp <= 0x26AB) or
  (cp >= 0x26BD and cp <= 0x26BE) or
  (cp >= 0x26C4 and cp <= 0x26C5) or
  cp == 0x26CE or cp == 0x26D4 or cp == 0x26EA or
  (cp >= 0x26F2 and cp <= 0x26F3) or
  cp == 0x26F5 or cp == 0x26FA or cp == 0x26FD or
  cp == 0x2705 or (cp >= 0x270A and cp <= 0x270B) or
  cp == 0x2728 or cp == 0x274C or cp == 0x274E or
  (cp >= 0x2753 and cp <= 0x2755) or cp == 0x2757 or
  (cp >= 0x2795 and cp <= 0x2797) or cp == 0x27B0 or cp == 0x27BF or
  cp == 0x2B1B or cp == 0x2B1C or cp == 0x2B50 or cp == 0x2B55 or
  (cp >= 0x2E80 and cp <= 0x303E) or
  (cp >= 0x3040 and cp <= 0x33BF) or
  (cp >= 0x3400 and cp <= 0x4DBF) or
  (cp >= 0x4E00 and cp <= 0xA4CF) or
  (cp >= 0xA960 and cp <= 0xA97F) or
  (cp >= 0xAC00 and cp <= 0xD7A3) or
  (cp >= 0xF900 and cp <= 0xFAFF) or
  (cp >= 0xFE10 and cp <= 0xFE19) or
  (cp >= 0xFE30 and cp <= 0xFE6F) or
  (cp >= 0xFF01 and cp <= 0xFF60) or
  (cp >= 0xFFE0 and cp <= 0xFFE6) or
  (cp >= 0x1F300 and cp <= 0x1FAFF) or
  (cp >= 0x20000 and cp <= 0x3FFFD)

proc isZeroWidthRune(r: Rune): bool =
  let cp = int32(r)
  cp == 0 or
  (cp < 0x20) or
  (cp >= 0x7F and cp < 0xA0) or
  (cp >= 0x0300 and cp <= 0x036F) or
  (cp >= 0x1AB0 and cp <= 0x1AFF) or
  (cp >= 0x1DC0 and cp <= 0x1DFF) or
  (cp >= 0x200B and cp <= 0x200F) or
  (cp >= 0x20D0 and cp <= 0x20FF) or
  (cp >= 0xFE00 and cp <= 0xFE0F) or
  (cp >= 0xFE20 and cp <= 0xFE2F) or
  (cp >= 0x1F3FB and cp <= 0x1F3FF)

proc runeDisplayWidth*(r: Rune): int =
  ## Terminal column width of a single Unicode rune (0, 1, or 2).
  if r == Rune(ord('\t')):
    return 2
  if isZeroWidthRune(r):
    return 0
  if isCjkOrWideRune(r):
    return 2
  1

proc skipAnsiSeq(s: string, start: int): int =
  ## Return the end of an ESC-prefixed control sequence.
  if start >= s.len or s[start] != '\x1b':
    return start
  if start + 1 >= s.len:
    return start + 1
  let nxt = s[start + 1]
  if nxt == '[':
    var i = start + 2
    while i < s.len:
      let c = s[i]
      inc i
      if c >= '@' and c <= '~':
        return i
    return s.len
  elif nxt in {']', 'P', 'X', '^', '_'}:
    var i = start + 2
    while i < s.len:
      if nxt == ']' and s[i] == '\x07':
        return i + 1
      if s[i] == '\x1b' and i + 1 < s.len and s[i + 1] == '\\':
        return i + 2
      inc i
    return s.len
  else:
    var i = start + 1
    while i < s.len and s[i] in {' '..'/'}:
      inc i
    return i + (if i < s.len and s[i] in {'0'..'~'}: 1 else: 0)

proc stripAnsi*(s: string): string =
  ## Strip all ANSI CSI/OSC escape sequences from s.
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '\x1b':
      i = skipAnsiSeq(s, i)
    else:
      result.add(s[i])
      inc i

proc nextDisplayClusterSpan(s: string, i: var int): tuple[start, stop, width: int, firstRune: Rune, isWide: bool] {.inline.} =
  ## Zero-allocation Unicode display cluster reader with printable-ASCII fast path.
  let start = i
  let b0 = ord(s[i])
  if b0 < 0x80:
    inc i
    if b0 >= 0x20 and b0 < 0x7F and (i >= s.len or ord(s[i]) < 0x80):
      return (start, i, 1, Rune(b0), false)
    var w = if b0 < 0x20 or b0 == 0x7F: 0 else: 1
    var baseCp = int32(b0)
    while i < s.len and ord(s[i]) >= 0x80:
      var nextI = i
      var nr: Rune
      fastRuneAt(s, nextI, nr, doInc = true)
      let ncp = int32(nr)
      if ncp == 0xFE0F:
        i = nextI
      elif ncp == 0x20E3:
        i = nextI
        w = max(w, 2)
      elif ncp == 0x200D:
        i = nextI
        if i < s.len and s[i] != '\x1b':
          var joinI = i
          var jr: Rune
          fastRuneAt(s, joinI, jr, doInc = true)
          i = joinI
          let jw = runeDisplayWidth(jr)
          if jw > w: w = jw
          baseCp = int32(jr)
      elif runeDisplayWidth(nr) == 0:
        i = nextI
      else:
        break
    return (start, i, w, Rune(b0), w >= 2)

  var r: Rune
  fastRuneAt(s, i, r, doInc = true)
  var baseCp = int32(r)
  var w = runeDisplayWidth(r)

  # Regional indicator flag pairs (e.g. 🇺🇸) occupy 2 cells as a single cluster.
  if baseCp >= 0x1F1E6 and baseCp <= 0x1F1FF and i < s.len and ord(s[i]) >= 0x80:
    var nextI = i
    var nr: Rune
    fastRuneAt(s, nextI, nr, doInc = true)
    let ncp = int32(nr)
    if ncp >= 0x1F1E6 and ncp <= 0x1F1FF:
      i = nextI
      w = 2

  while i < s.len and ord(s[i]) >= 0x80:
    var nextI = i
    var nr: Rune
    fastRuneAt(s, nextI, nr, doInc = true)
    let ncp = int32(nr)
    if ncp == 0xFE0F:
      # Emoji presentation selector widens eligible preceding 1-cell BMP symbols (e.g. ❤️, ⚠️).
      i = nextI
      if w == 1 and ((baseCp >= 0x2600 and baseCp <= 0x27BF) or baseCp == 0x203C or baseCp == 0x2049):
        w = 2
    elif ncp == 0x20E3:
      # Combining enclosing keycap (e.g. 1️⃣).
      i = nextI
      w = max(w, 2)
    elif ncp == 0x200D:
      # Zero-Width Joiner binds the following emoji/rune into the same display cell cluster (e.g. 👩‍💻).
      i = nextI
      if i < s.len and s[i] != '\x1b':
        var joinI = i
        var jr: Rune
        fastRuneAt(s, joinI, jr, doInc = true)
        i = joinI
        let jw = runeDisplayWidth(jr)
        if jw > w:
          w = jw
        baseCp = int32(jr)
    elif ncp >= 0x1F3FB and ncp <= 0x1F3FF:
      # Emoji Fitzpatrick skin-tone modifier (e.g. 👍🏽).
      i = nextI
      w = max(w, 2)
    elif runeDisplayWidth(nr) == 0:
      # Combining diacritical marks, variation selectors, etc.
      i = nextI
    else:
      break

  (start, i, w, r, isCjkOrWideRune(r) or w >= 2)

proc selectScreenCells*(line: string, first, past: int, paint = false, cursorMarker = -1): string =
  ## Copy selected cells as plain text, or paint the selection while keeping the row's existing styles.
  let selectionStyle = if colorsActive(): "\x1b[22;27;" & fg(AmberToken.text) & ";" & bg(AmberToken.selectedBg) & "m" else: "\x1b[7m"
  var styles = ""
  var i, col = 0
  var selected = false
  while i < line.len:
    let start = i
    if line[i] == '\x1b':
      i = skipAnsiSeq(line, i)
      if paint:
        let sequence = line[start ..< i]
        result.add(sequence)
        if sequence.startsWith("\x1b[") and sequence.endsWith("m"):
          if sequence in ["\x1b[m", "\x1b[0m"]: styles.setLen(0)
          else: styles.add(sequence)
          if selected: result.add(selectionStyle)
      continue

    let cluster = nextDisplayClusterSpan(line, i)
    if cluster.width > 0:
      let inside = col < past and col + cluster.width > first
      if paint and selected != inside:
        result.add(if inside: selectionStyle else: "\x1b[0m" & styles)
      selected = inside
    if paint or (selected and not (col == cursorMarker and cluster.firstRune == Rune(0x258F))):
      for k in cluster.start ..< cluster.stop:
        result.add(line[k])
    col += cluster.width
  if paint and selected:
    result.add("\x1b[0m")

proc visibleWidth*(s: string): int =
  ## Compute terminal column width of s ignoring ANSI escape codes and accounting for CJK/Emoji, ZWJ, skin tones, and FE0F.
  var i = 0
  while i < s.len:
    let ch = s[i]
    if ch == '\x1b':
      i = skipAnsiSeq(s, i)
      continue
    if ord(ch) >= 0x20 and ord(ch) < 0x7F and (i + 1 >= s.len or ord(s[i + 1]) < 0x80):
      inc result
      inc i
      continue
    let cluster = nextDisplayClusterSpan(s, i)
    result += cluster.width

proc padRightVisible*(s: string, targetWidth: int): string =
  ## Pad s with trailing spaces so its visible column width reaches targetWidth.
  let w = visibleWidth(s)
  if w >= targetWidth: s
  else: s & spaces(targetWidth - w)

proc truncateVisible*(s: string, maxWidth: int, ellipsis = "…"): string =
  ## Truncate an ANSI-styled string to fit within maxWidth columns, appending ellipsis and resetting SGR if needed.
  if maxWidth <= 0:
    return ""
  if visibleWidth(s) <= maxWidth:
    return s
  let ellW = visibleWidth(ellipsis)
  let limit = max(0, maxWidth - ellW)
  var outBuf = newStringOfCap(s.len)
  var used = 0
  var sawAnsi = false
  var sawHyperlink = false
  var i = 0
  while i < s.len:
    if s[i] == '\x1b':
      let nextI = skipAnsiSeq(s, i)
      for k in i ..< nextI:
        outBuf.add(s[k])
      sawAnsi = true
      if nextI - i >= 4 and s[i + 1] == ']' and s[i + 2] == '8' and s[i + 3] == ';':
        sawHyperlink = true
      i = nextI
      continue
    let cluster = nextDisplayClusterSpan(s, i)
    if (cluster.width == 0 and used == 0 and limit == 0) or (used + cluster.width > limit):
      break
    for k in cluster.start ..< cluster.stop:
      outBuf.add(s[k])
    used += cluster.width
  if sawAnsi:
    outBuf.add("\x1b[0m")
  if sawHyperlink:
    outBuf.add("\x1b]8;;\x07")
  if ellW <= maxWidth:
    outBuf.add(ellipsis)
  outBuf

proc fitScreenRow*(line: string, width: int): string =
  ## Convert content to one independently paintable row. Keep SGR and OSC 8
  ## styles, but let the renderer own cursor movement and terminal modes.
  let source = replaceInvalidUtf8(line)
  var row = newStringOfCap(source.len)
  var styled, linked = false
  var i = 0
  while i < source.len:
    case source[i]
    of '\x1b':
      let endSeq = skipAnsiSeq(source, i)
      let sequence = source[i ..< endSeq]
      if sequence.len >= 3 and sequence.startsWith("\x1b[") and sequence.endsWith("m"):
        let params = sequence[2 ..< sequence.high]
        if params.allCharsInSet({'0'..'9', ';', ':'}):
          row.add(sequence)
          styled = params notin ["", "0"]
      elif sequence.startsWith("\x1b]8;"):
        let ending = if sequence.endsWith("\x07"): 1 elif sequence.endsWith("\x1b\\"): 2 else: 0
        if ending > 0:
          let payload = sequence[4 ..< sequence.len - ending]
          let sep = payload.find(';')
          if sep >= 0 and not payload.hasTerminalControl():
            row.add(sequence)
            linked = sep + 1 < payload.len
      i = endSeq
    of '\t':
      row.add("  ")
      inc i
    of '\r', '\n':
      row.add(' ')
      inc i
    else:
      if source[i] in {'\x00'..'\x1f', '\x7f'}:
        inc i
      elif source[i] == '\xC2' and i + 1 < source.len and source[i + 1] in {'\x80'..'\x9f'}:
        i += 2
      else:
        row.add(source[i])
        inc i
  if styled:
    row.add("\x1b[0m")
  if linked:
    row.add("\x1b]8;;\x07")
  truncateVisible(row, width, ellipsis = "")

proc hyperlinkAtColumn*(line: string, col: int): Option[string] =
  ## Return the OSC 8 URL covering terminal column col in a rendered row, if any.
  if col < 0:
    return none(string)
  var activeUrl = ""
  var cell = 0
  var i = 0
  while i < line.len:
    if line[i] == '\x1b':
      let nextI = skipAnsiSeq(line, i)
      let sequence = line[i ..< nextI]
      if sequence.startsWith("\x1b]8;"):
        let ending = if sequence.endsWith("\x07"): 1 elif sequence.endsWith("\x1b\\"): 2 else: 0
        if ending > 0:
          let payload = sequence[4 ..< sequence.len - ending]
          let sep = payload.find(';')
          if sep >= 0 and not payload.hasTerminalControl():
            activeUrl = payload[sep + 1 .. ^1]
      i = nextI
      continue
    let cluster = nextDisplayClusterSpan(line, i)
    if cluster.width > 0 and activeUrl.len > 0 and col >= cell and col < cell + cluster.width:
      return some(activeUrl)
    cell += cluster.width
  none(string)

proc sgrResetsBackground*(params: string): bool =
  ## Return true when an SGR parameter list resets the active background color
  ## (bare/0 reset or 49 default background), skipping extended color payloads
  ## (`38`/`48`/`58` with `;5;n` or `;2;r;g;b` and colon subparameter forms).
  if params.len == 0:
    return true
  let parts = params.split(';')
  var i = 0
  while i < parts.len:
    let part = parts[i]
    let colonPos = part.find(':')
    let head = if colonPos >= 0: part[0 ..< colonPos] else: part
    if head.len == 0 or head == "0" or head == "00" or head == "49":
      return true
    if colonPos < 0 and (head == "38" or head == "48" or head == "58"):
      if i + 1 < parts.len:
        let mode = parts[i + 1]
        if mode == "5":
          i += 3
          continue
        elif mode == "2" or mode == "3":
          i += 5
          continue
        elif mode == "4":
          i += 6
          continue
    inc i
  false

proc withRowColors(row: string, background: AmberToken): string =
  let base = "\x1b[" & fg(AmberToken.text) & ";" & bg(background) & "m"
  result = newStringOfCap(row.len + base.len * 4)
  result.add(base)
  var i = 0
  while i < row.len:
    if row[i] == '\x1b' and i + 1 < row.len and row[i + 1] == '[':
      let nextI = skipAnsiSeq(row, i)
      for k in i ..< nextI:
        result.add(row[k])
      if nextI > i + 2 and row[nextI - 1] == 'm':
        let params = row[i + 2 ..< nextI - 1]
        if sgrResetsBackground(params):
          result.add(base)
      i = nextI
    else:
      result.add(row[i])
      inc i
  result.add("\x1b[0m")

proc panelRow(line: string, width: int, background: AmberToken): string =
  let row = fitScreenRow(line, width)
  if not colorsEnabled: return row
  withRowColors(padRightVisible(row, width), background)

proc userBarRow*(line: string, width: int): string = panelRow(line, width, AmberToken.surface)
proc selectedRow*(line: string, width: int): string = panelRow(line, width, AmberToken.selectedBg)

proc paintCanvasRow*(row: string): string =
  # Erase the old tail using the canvas background before restoring terminal defaults.
  let content = row & "\x1b[K"
  if colorsEnabled: withRowColors(content, AmberToken.background) else: content

type
  RowCell = object
    text: string
    sgr: string
    isCont: bool

proc parseRowCells(row: string, cells: var seq[RowCell]): bool =
  ## Decompose an ANSI-styled row into display columns for intra-row diffing.
  ## Returns false when the row contains OSC sequences or unsupported escapes so
  ## the caller can safely fall back to a full-row repaint.
  cells.setLen(0)
  var activeSgr = ""
  var i = 0
  while i < row.len:
    if row[i] == '\x1b':
      let nextI = skipAnsiSeq(row, i)
      let seqStr = row[i ..< nextI]
      if nextI > i + 2 and row[i + 1] == '[' and row[nextI - 1] == 'm':
        let params = row[i + 2 ..< nextI - 1]
        if params.len == 0 or params == "0" or params == "00":
          activeSgr.setLen(0)
        elif sgrResetsBackground(params):
          return false
        else:
          activeSgr.add(seqStr)
        i = nextI
        continue
      return false
    let cluster = nextDisplayClusterSpan(row, i)
    if cluster.width <= 0:
      return false
    cells.add(RowCell(text: row[cluster.start ..< cluster.stop], sgr: activeSgr, isCont: false))
    for _ in 1 ..< cluster.width:
      cells.add(RowCell(text: "", sgr: activeSgr, isCont: true))
  true

proc paintRowDiff*(oldRow, newRow: string, rowNum: int): string =
  ## Emit a single-span intra-row update from oldRow to newRow at 1-based rowNum.
  ## Falls back to a full-row repaint when safe column boundaries cannot be determined.
  if oldRow == newRow:
    return ""
  if oldRow.len == 0:
    return "\x1b[" & $rowNum & ";1H" & paintCanvasRow(newRow)

  var oldCells, newCells: seq[RowCell]
  if not parseRowCells(oldRow, oldCells) or not parseRowCells(newRow, newCells):
    return "\x1b[" & $rowNum & ";1H" & paintCanvasRow(newRow)

  let maxCols = max(oldCells.len, newCells.len)
  var firstCol = -1
  var lastCol = -1
  for c in 0 ..< maxCols:
    let differs =
      if c >= oldCells.len or c >= newCells.len: true
      else:
        oldCells[c].isCont != newCells[c].isCont or
        oldCells[c].text != newCells[c].text or
        oldCells[c].sgr != newCells[c].sgr
    if differs:
      if firstCol < 0:
        firstCol = c
      lastCol = c
  if firstCol < 0:
    return ""

  # Never split a wide character in either the previous or updated row.
  while firstCol > 0 and (
      (firstCol < newCells.len and newCells[firstCol].isCont) or
      (firstCol < oldCells.len and oldCells[firstCol].isCont)):
    dec firstCol
  while (lastCol + 1 < newCells.len and newCells[lastCol + 1].isCont) or
        (lastCol + 1 < oldCells.len and oldCells[lastCol + 1].isCont):
    inc lastCol

  let needEraseTail = newCells.len < oldCells.len
  if firstCol == 0 and (lastCol >= newCells.len - 1 or needEraseTail):
    return "\x1b[" & $rowNum & ";1H" & paintCanvasRow(newRow)

  let baseSgr = if colorsEnabled: "\x1b[0;" & fg(AmberToken.text) & ";" & bg(AmberToken.background) & "m" else: ""
  result = newStringOfCap(newRow.len + 32)
  result.add("\x1b[" & $rowNum & ";" & $(firstCol + 1) & "H")
  var curSgr = ""
  var sgrDirty = false
  if colorsEnabled:
    result.add(baseSgr)
    sgrDirty = true

  let spanEnd = min(lastCol, newCells.high)
  for c in firstCol .. spanEnd:
    if newCells[c].isCont:
      continue
    if newCells[c].sgr != curSgr:
      if colorsEnabled:
        result.add(baseSgr)
        result.add(newCells[c].sgr)
      else:
        if sgrDirty or newCells[c].sgr.len == 0:
          result.add("\x1b[0m")
        result.add(newCells[c].sgr)
      curSgr = newCells[c].sgr
      sgrDirty = colorsEnabled or curSgr.len > 0
    result.add(newCells[c].text)

  if needEraseTail:
    if curSgr.len > 0:
      if colorsEnabled: result.add(baseSgr)
      else: result.add("\x1b[0m")
      curSgr.setLen(0)
    result.add("\x1b[K")
  if sgrDirty or curSgr.len > 0:
    result.add("\x1b[0m")

proc wrapAnsiText*(s: string, maxWidth: int, firstIndent = "", contIndent = ""): seq[string] =
  ## Word-wrap a single paragraph (preserving active ANSI SGR styles and OSC 8 links across wrapped lines and breaking cleanly on CJK).
  let firstW = visibleWidth(firstIndent)
  let contW = visibleWidth(contIndent)
  let availFirst = max(1, maxWidth - firstW)
  let availCont = max(1, maxWidth - contW)

  if s.len == 0:
    return @[firstIndent]

  type Token = object
    raw: string
    visWidth: int
    isSpace: bool
    activeSgr: string
    activeLink: string

  var tokens: seq[Token] = @[]
  var curRaw = ""
  var curW = 0
  var curIsSpace = false
  var haveToken = false
  var activeSgr = ""
  var activeLink = ""

  proc flushToken() =
    if haveToken or curRaw.len > 0:
      tokens.add(Token(raw: curRaw, visWidth: curW, isSpace: curIsSpace,
                       activeSgr: activeSgr, activeLink: activeLink))
      curRaw = ""
      curW = 0
      haveToken = false

  proc trackEscState(esc: string, sgrState, linkState: var string) =
    if esc.startsWith("\x1b[") and esc.endsWith("m"):
      if esc == "\x1b[0m" or esc == "\x1b[m":
        sgrState = ""
      else:
        sgrState.add(esc)
    elif esc.startsWith("\x1b]8;"):
      let ending = if esc.endsWith("\x07"): 1 elif esc.endsWith("\x1b\\"): 2 else: 0
      if ending > 0:
        let payload = esc[4 ..< esc.len - ending]
        let sep = payload.find(';')
        if sep >= 0 and sep + 1 < payload.len:
          linkState = esc
        else:
          linkState = ""

  var i = 0
  while i < s.len:
    if s[i] == '\x1b':
      let nextI = skipAnsiSeq(s, i)
      let seqStr = s[i ..< nextI]
      curRaw.add(seqStr)
      trackEscState(seqStr, activeSgr, activeLink)
      i = nextI
      continue

    let cluster = nextDisplayClusterSpan(s, i)
    let slice = s[cluster.start ..< cluster.stop]
    let rw = cluster.width
    let isSp = (cluster.firstRune == Rune(ord(' ')) or cluster.firstRune == Rune(ord('\t'))) and slice.len == 1
    let isCjk = cluster.isWide

    if isCjk:
      flushToken()
      tokens.add(Token(raw: slice, visWidth: rw, isSpace: false,
                       activeSgr: activeSgr, activeLink: activeLink))
    elif not haveToken:
      curRaw.add(slice)
      curW = rw
      curIsSpace = isSp
      haveToken = true
    elif curIsSpace == isSp:
      curRaw.add(slice)
      curW += rw
    else:
      flushToken()
      curRaw = slice
      curW = rw
      curIsSpace = isSp
      haveToken = true

  flushToken()
  if tokens.len == 0:
    return @[firstIndent]

  var outLines: seq[string] = @[]
  var lineBuf = firstIndent
  var lineW = 0
  var lineLimit = availFirst
  var lineHasSgr = false
  var lineHasLink = false
  var reopenSgr = ""
  var reopenLink = ""

  template pushLine(nextSgr, nextLink: string) =
    if lineHasLink:
      lineBuf.add("\x1b]8;;\x07")
    if lineHasSgr:
      lineBuf.add("\x1b[0m")
    outLines.add(lineBuf)
    lineBuf = contIndent & nextSgr & nextLink
    lineW = 0
    lineLimit = availCont
    lineHasSgr = nextSgr.len > 0
    lineHasLink = nextLink.len > 0

  for tok in tokens:
    if tok.isSpace and lineW == 0 and outLines.len > 0:
      if "\x1b[" in tok.raw or "\x1b]8;" in tok.raw:
        # Preserve style/link state transitions carried inside a dropped leading space token.
        var ti = 0
        while ti < tok.raw.len:
          if tok.raw[ti] == '\x1b':
            let nxt = skipAnsiSeq(tok.raw, ti)
            let esc = tok.raw[ti ..< nxt]
            lineBuf.add(esc)
            trackEscState(esc, reopenSgr, reopenLink)
            if esc.startsWith("\x1b["): lineHasSgr = true
            elif esc.startsWith("\x1b]8;"): lineHasLink = reopenLink.len > 0
            ti = nxt
          else:
            inc ti
      reopenSgr = tok.activeSgr
      reopenLink = tok.activeLink
      continue

    if lineW + tok.visWidth <= lineLimit:
      lineBuf.add(tok.raw)
      lineW += tok.visWidth
      if "\x1b[" in tok.raw or reopenSgr.len > 0:
        lineHasSgr = true
      if tok.activeLink.len > 0:
        lineHasLink = true
      elif "\x1b]8;" in tok.raw:
        lineHasLink = false
      reopenSgr = tok.activeSgr
      reopenLink = tok.activeLink
    elif tok.visWidth <= availCont and lineW > 0:
      if tok.isSpace:
        pushLine(tok.activeSgr, tok.activeLink)
        reopenSgr = tok.activeSgr
        reopenLink = tok.activeLink
      else:
        pushLine(reopenSgr, reopenLink)
        lineBuf.add(tok.raw)
        lineW += tok.visWidth
        if "\x1b[" in tok.raw:
          lineHasSgr = true
        if tok.activeLink.len > 0:
          lineHasLink = true
        elif "\x1b]8;" in tok.raw:
          lineHasLink = false
        reopenSgr = tok.activeSgr
        reopenLink = tok.activeLink
    else:
      # Hard-wrap an oversized single token (e.g. a long URL or file path) rune by rune
      var ti = 0
      while ti < tok.raw.len:
        if tok.raw[ti] == '\x1b':
          let nxt = skipAnsiSeq(tok.raw, ti)
          let esc = tok.raw[ti ..< nxt]
          lineBuf.add(esc)
          trackEscState(esc, reopenSgr, reopenLink)
          if esc.startsWith("\x1b["): lineHasSgr = true
          elif esc.startsWith("\x1b]8;"): lineHasLink = reopenLink.len > 0
          ti = nxt
          continue
        let cluster = nextDisplayClusterSpan(tok.raw, ti)
        if lineW + cluster.width > lineLimit and lineW > 0:
          pushLine(reopenSgr, reopenLink)
        for k in cluster.start ..< cluster.stop:
          lineBuf.add(tok.raw[k])
        lineW += cluster.width

  if lineW > 0 or outLines.len == 0:
    if lineHasLink:
      lineBuf.add("\x1b]8;;\x07")
    if lineHasSgr and not lineBuf.endsWith("\x1b[0m"):
      lineBuf.add("\x1b[0m")
    outLines.add(lineBuf)
  outLines

# Raw single-keypress & bracketed-paste reader (POSIX termios + Windows Console _getch)

proc utf8ExpectedLen(firstByte: uint8): int =
  if (firstByte and 0x80'u8) == 0: 1
  elif (firstByte and 0xE0'u8) == 0xC0'u8: 2
  elif (firstByte and 0xF0'u8) == 0xE0'u8: 3
  elif (firstByte and 0xF8'u8) == 0xF0'u8: 4
  else: 1

proc normalizePastedText(raw: string): string =
  raw.replace("\r\n", "\n").replace('\r', '\n')

proc decodeCsiSequence(paramsStr: string, finalCh: char): KeyEvent =
  case finalCh
  of 'A':
    if paramsStr in ["1;2", "2"]:
      return KeyEvent(kind: kkScrollUp)
    return KeyEvent(kind: kkUp)
  of 'B':
    if paramsStr in ["1;2", "2"]:
      return KeyEvent(kind: kkScrollDown)
    return KeyEvent(kind: kkDown)
  of 'M', 'm':
    # SGR mouse reports encode Shift, Meta and Ctrl alongside the button code.
    # Horizontal wheel reports (66/67) must leave the vertical viewport alone.
    if paramsStr.len > 1 and paramsStr[0] == '<':
      let parts = paramsStr[1 .. ^1].split(';')
      const MouseModifierBits = 4 or 8 or 16
      if parts.len == 3:
        try:
          let button = parseInt(parts[0]) and not MouseModifierBits
          let (col, row) = (parseInt(parts[1]), parseInt(parts[2]))
          if col > 0 and row > 0:
            if finalCh == 'M':
              if button == 64: return KeyEvent(kind: kkScrollUp, mouse: (row - 1, col - 1))
              if button == 65: return KeyEvent(kind: kkScrollDown, mouse: (row - 1, col - 1))
            if button == 0 or (button == 32 and finalCh == 'M'):
              let kind = if finalCh == 'm': kkMouseRelease
                elif button == 32: kkMouseDrag else: kkMousePress
              return KeyEvent(kind: kind, mouse: (row - 1, col - 1))
        except ValueError:
          discard
    return KeyEvent(kind: kkMouseOther)
  of 'C':
    if paramsStr in ["1;3", "1;5", "3", "5"]:
      return KeyEvent(kind: kkWordRight)
    return KeyEvent(kind: kkRight)
  of 'D':
    if paramsStr in ["1;3", "1;5", "3", "5"]:
      return KeyEvent(kind: kkWordLeft)
    return KeyEvent(kind: kkLeft)
  of 'H':
    return KeyEvent(kind: kkHome)
  of 'F':
    return KeyEvent(kind: kkEnd)
  of 'Z':
    return KeyEvent(kind: kkShiftTab)
  of 'u':
    # Kitty keyboard protocol CSI-u (e.g. `13;2u` = Shift+Enter, `13;3u` = Alt+Enter, `9;2u` = Shift+Tab)
    let parts = paramsStr.split(';')
    let keyPart = if parts.len > 0: parts[0].split(':')[0] else: ""
    let keyCode = if keyPart.len > 0: (try: parseInt(keyPart) except ValueError: 0) else: 0
    var mods = 1
    if parts.len > 1:
      let modParts = parts[1].split(':')
      if modParts.len > 1 and modParts[1] == "3":
        # Ignore Kitty key-release events (`13;1:3u`).
        return KeyEvent(kind: kkMouseOther)
      mods = try: parseInt(modParts[0]) except ValueError: 1
    if keyCode == 13:
      if mods == 3:
        return KeyEvent(kind: kkAltEnter)
      if mods > 1:
        return KeyEvent(kind: kkNewline, ch: '\n', text: "\n")
      return KeyEvent(kind: kkEnter)
    if keyCode == 9 and mods == 2:
      return KeyEvent(kind: kkShiftTab)
    if keyCode == 27:
      return KeyEvent(kind: kkEscape)
    if mods == 5:
      case keyCode
      of ord('c'), ord('C'): return KeyEvent(kind: kkCtrlC)
      of ord('d'), ord('D'): return KeyEvent(kind: kkCtrlD)
      of ord('r'), ord('R'): return KeyEvent(kind: kkCtrlR)
      of ord('w'), ord('W'): return KeyEvent(kind: kkCtrlW)
      of ord('l'), ord('L'): return KeyEvent(kind: kkCtrlL)
      of ord('o'), ord('O'): return KeyEvent(kind: kkCtrlO)
      of ord('v'), ord('V'): return KeyEvent(kind: kkCtrlV)
      else: return KeyEvent(kind: kkMouseOther)
    if keyCode == 127:
      if mods in [3, 5]:
        return KeyEvent(kind: kkCtrlW)
      return KeyEvent(kind: kkBackspace)
    if keyCode >= 32 and keyCode <= 0x10FFFF and not (keyCode in 0xD800 .. 0xDFFF):
      let s = $Rune(keyCode)
      let c = if s.len == 1: s[0] else: '\0'
      return KeyEvent(kind: kkChar, ch: c, text: s)
  of '~':
    let parts = paramsStr.split(';')
    let code = if parts.len > 0: (try: parseInt(parts[0]) except ValueError: 0) else: 0
    let mods = if parts.len > 1: (try: parseInt(parts[1]) except ValueError: 1) else: 1
    case code
    of 1, 7: return KeyEvent(kind: kkHome)
    of 3: return KeyEvent(kind: kkDelete)
    of 4, 8: return KeyEvent(kind: kkEnd)
    of 5: return KeyEvent(kind: kkPageUp)
    of 6: return KeyEvent(kind: kkPageDown)
    of 27:
      # xterm modifyOtherKeys (`27;2;13~` = Shift+Enter)
      if parts.len >= 3 and parts[2] == "13" and mods > 1:
        if mods == 3:
          return KeyEvent(kind: kkAltEnter)
        return KeyEvent(kind: kkNewline, ch: '\n', text: "\n")
    else:
      discard
  else:
    discard
  KeyEvent(kind: kkEscape)

var rawModeDepth = 0

when defined(windows):
  var savedConsoleMode: DWORD
  var consoleLeftDown: bool
else:
  var savedOrigTerm: Termios

proc setRawInputMode(): bool =
  when defined(windows):
    let handle = getStdHandle(STD_INPUT_HANDLE)
    if getConsoleMode(handle, addr savedConsoleMode) == 0:
      return false
    # Clear ENABLE_PROCESSED_INPUT so Ctrl+C arrives as a normal kkCtrlC key event
    # (matching POSIX clearing ISIG) instead of echoing `^C` on the console caret and
    # risking an abrupt Ctrl+C exit that leaves the alternate screen active.
    let flags = ENABLE_LINE_INPUT or ENABLE_ECHO_INPUT or ENABLE_PROCESSED_INPUT or
                ENABLE_MOUSE_INPUT or ENABLE_VIRTUAL_TERMINAL_INPUT
    var raw = (savedConsoleMode and not DWORD(flags)) or DWORD(ENABLE_WINDOW_INPUT)
    if fullScreenActive:
      const EnableExtendedFlags = DWORD(0x0080)
      raw = (raw or DWORD(ENABLE_MOUSE_INPUT) or EnableExtendedFlags) and not DWORD(ENABLE_QUICK_EDIT_MODE)
    consoleLeftDown = false
    setConsoleMode(handle, raw) != 0
  else:
    let fd = getFileHandle(stdin)
    if tcGetAttr(fd, addr savedOrigTerm) != 0:
      return false
    var raw = savedOrigTerm
    # Extended line discipline can consume Ctrl+O as VDISCARD.
    raw.c_lflag = raw.c_lflag and not Cflag(ICANON or ECHO or ISIG or IEXTEN)
    raw.c_iflag = raw.c_iflag and not Cflag(IXON or ICRNL)
    raw.c_cc[VMIN] = 1.char
    raw.c_cc[VTIME] = 0.char
    tcSetAttr(fd, TCSANOW, addr raw) == 0

proc restoreInputMode() =
  when defined(windows):
    discard setConsoleMode(getStdHandle(STD_INPUT_HANDLE), savedConsoleMode)
  else:
    discard tcSetAttr(getFileHandle(stdin), TCSANOW, addr savedOrigTerm)

proc resetTerminalEmergency*() =
  ## Best-effort synchronous terminal reset for emergency/signal exits (leaves alt screen and restores modes).
  const ResetSeq = "\x1b[?2026l\x1b[?2004l\x1b[?1006l\x1b[?1002l\x1b[r\x1b[?7h\x1b[0m\x1b[?25h\x1b[?1049l\n"
  when defined(windows):
    if supportsAnsiOutput() or fullScreenActive:
      discard writeWindowsConsole(ResetSeq)
    fullScreenActive = false
    if rawModeDepth > 0:
      restoreInputMode()
      rawModeDepth = 0
    restoreTerminal()
  else:
    if rawModeDepth > 0:
      discard tcSetAttr(STDIN_FILENO, TCSANOW, addr savedOrigTerm)
      rawModeDepth = 0
    discard posix.write(STDOUT_FILENO, cstring(ResetSeq), ResetSeq.len)
    fullScreenActive = false

proc enterRawTerminalMode*() =
  ## Enable direct key input without echo and restore the original mode on exit.
  if not isInteractiveTerminal():
    return
  if rawModeDepth == 0:
    if not setRawInputMode():
      return
    if supportsAnsiOutput():
      stdout.write("\x1b[?25l")
      enableBracketedPaste()
  inc rawModeDepth

proc exitRawTerminalMode*() =
  ## Restore the original console mode and cursor when the last raw reader exits.
  if rawModeDepth == 0:
    return
  dec rawModeDepth
  if rawModeDepth != 0:
    return
  restoreInputMode()
  disableBracketedPaste()
  if supportsAnsiOutput():
    stdout.write("\x1b[?25h")
    stdout.flushFile()

when defined(windows):
  # Console records carry UTF-16 units and virtual keys. Convert both to the byte stream used by the shared decoder.
  type
    ConsoleMouseRecord = object
      eventType, padding: int16
      position: COORD
      buttons, controlState, flags: DWORD

    ConsoleInputRecord {.union.} = object
      key: KEY_EVENT_RECORD
      mouse: ConsoleMouseRecord

  static:
    doAssert sizeof(ConsoleMouseRecord) == sizeof(KEY_EVENT_RECORD)

  var consoleHighSurrogate: int
  var consoleBytes: string
  var consoleOffset: int
  var consoleRepeats: int

  proc consoleKeyBytes(record: KEY_EVENT_RECORD): string =
    const
      altMask = 0x03
      ctrlMask = 0x0c
      shiftMask = 0x10
    let alt = (record.dwControlKeyState and altMask) != 0
    let ctrl = (record.dwControlKeyState and ctrlMask) != 0
    let shift = (record.dwControlKeyState and shiftMask) != 0
    let unit = cast[uint16](record.uChar).int
    if unit in 0xd800 .. 0xdbff:
      consoleHighSurrogate = unit
      return ""
    let highSurrogate = consoleHighSurrogate
    consoleHighSurrogate = 0
    if unit in 0xdc00 .. 0xdfff:
      if highSurrogate != 0:
        return $Rune(0x10000 + ((highSurrogate - 0xd800) shl 10) + unit - 0xdc00)
      return ""

    # IME commits can carry the virtual key used to choose the candidate.
    # Prefer its translated Unicode unit over navigation or submission keys.
    if unit >= 0x80:
      return $Rune(unit)

    case record.wVirtualKeyCode
    of 0x08: return (if alt or ctrl: "\x17" else: "\x7f") # Backspace
    of 0x09: return (if shift: "\x1b[Z" else: "\t")
    of 0x0d:
      if alt: return "\x1b\r"
      if shift: return "\n"
      return "\r"
    of 0x1b: return "\x1b"
    of 0x21: return "\x1b[5~" # Page Up
    of 0x22: return "\x1b[6~"
    of 0x23: return "\x1b[F" # End
    of 0x24: return "\x1b[H"
    of 0x25: return (if alt or ctrl: "\x1b[1;5D" else: "\x1b[D") # Left
    of 0x26: return "\x1b[A"
    of 0x27: return (if alt or ctrl: "\x1b[1;5C" else: "\x1b[C")
    of 0x28: return "\x1b[B"
    of 0x2e: return "\x1b[3~" # Delete
    else: discard

    if unit == 0 and ctrl and not alt and record.wVirtualKeyCode == 0x43:
      return "\x03"
    if alt and not ctrl and unit in [ord('b'), ord('B'), ord('f'), ord('F')]:
      return "\x1b" & char(unit)
    if unit == 13:
      # A CR without VK_RETURN comes from pasted text. Do not submit it as a prompt.
      return "\n"
    if unit != 0:
      result = $Rune(unit)

  proc consoleMouseBytes(record: ConsoleMouseRecord): string =
    # Convert console buffer coordinates into 1-based viewport coordinates.
    let win = queryWindowsConsoleWindow()
    let originX = if win.ok: win.left else: 0
    let originY = if win.ok: win.top else: 0
    let col = max(0, record.position.x.int - originX)
    let row = max(0, record.position.y.int - originY)
    let coordinates = ";" & $(col + 1) & ";" & $(row + 1)
    if record.flags == 0x0004: # MOUSE_WHEELED
      let delta = cast[int16](uint16(cast[uint32](record.buttons) shr 16))
      if delta == 0: return ""
      let code = if delta > 0: "64" else: "65"
      return "\x1b[<" & code & coordinates & "M"
    if record.flags == 0x0008: return "" # MOUSE_HWHEELED

    let down = (record.buttons and 1) != 0
    let wasDown = consoleLeftDown
    consoleLeftDown = down
    if down != wasDown:
      return "\x1b[<0" & coordinates & (if down: "M" else: "m")
    if down and record.flags == 0x0001: # MOUSE_MOVED
      return "\x1b[<32" & coordinates & "M"

  var consolePasteText: string

  proc getPendingConsoleInput(handle: Handle, count: ptr cint): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "GetNumberOfConsoleInputEvents".}
  proc peekConsoleInput(handle: Handle, buffer: pointer, length: cint, count: ptr cint): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "PeekConsoleInputW".}
  proc openClipboard(owner: Handle): WINBOOL {.stdcall, dynlib: "user32", importc: "OpenClipboard".}
  proc closeClipboard(): WINBOOL {.stdcall, dynlib: "user32", importc: "CloseClipboard".}
  proc getClipboardData(format: cuint): Handle {.stdcall, dynlib: "user32", importc: "GetClipboardData".}
  proc lockGlobalMemory(memory: Handle): pointer {.stdcall, dynlib: "kernel32", importc: "GlobalLock".}
  proc unlockGlobalMemory(memory: Handle): WINBOOL {.stdcall, dynlib: "kernel32", importc: "GlobalUnlock".}
  proc globalMemorySize(memory: Handle): uint {.stdcall, dynlib: "kernel32", importc: "GlobalSize".}

  proc readWindowsClipboardText(): string =
    if openClipboard(0) == 0:
      # Conhost can still be releasing the clipboard after enqueuing the keys.
      sleep(5)
      if openClipboard(0) == 0: return
    defer: discard closeClipboard()
    const UnicodeText = 13
    let memory = getClipboardData(UnicodeText)
    if memory == 0: return
    let data = lockGlobalMemory(memory)
    if data.isNil: return
    defer: discard unlockGlobalMemory(memory)
    let wide = cast[WideCString](data)
    for i in 0 ..< (globalMemorySize(memory) div sizeof(Utf16Char).uint).int:
      if cast[uint16](wide[i]) == 0:
        return $wide

  proc consolePathPacket(records: openArray[ConsoleInputRecord]): string =
    # WriteConsoleInputW can queue a dropped path as a single VK_PACKET
    # batch. Avoid a clipboard lookup and several syscalls per character
    # within the dock's 12 ms key collection window.
    if records.len < 4 or records.len > 32768: return
    var units = newSeqOfCap[uint16](records.len + 1)
    for record in records:
      let key = record.key
      if key.eventType != 1 or key.wVirtualKeyCode != 0xe7 or key.dwControlKeyState != 0: return
      if key.bKeyDown == 0: continue
      let unit = cast[uint16](key.uChar)
      if unit < 32 or key.wRepeatCount != 1: return
      units.add(unit)
    if units.len < 4: return
    let offset = if units[0] == ord('"').uint16: 1 else: 0
    if offset == 1 and units[^1] != units[0]: return
    if units[offset] > 127 or char(units[offset]) notin Letters or
        units[offset + 1] != ord(':').uint16 or units[offset + 2] notin [47'u16, 92'u16]:
      return
    units.add(0)
    result = $cast[WideCString](addr units[0])

  proc takeConsolePaste(handle: Handle): bool =
    # A conhost paste can arrive in several writes. Only consume a complete
    # clipboard match, leaving ordinary keystrokes and trailing Enter queued.
    var count: cint
    if getPendingConsoleInput(handle, addr count) == 0 or count < 1: return false
    var records = newSeq[ConsoleInputRecord](count)
    if peekConsoleInput(handle, addr records[0], count, addr count) == 0: return false
    if count > 0:
      let path = consolePathPacket(records.toOpenArray(0, count.int - 1))
      if path.len > 0:
        var consumed: cint
        if readConsoleInput(handle, addr records[0], count, addr consumed) == 0 or consumed != count:
          return false
        consolePasteText = path
        return true
    # Avoid opening the clipboard for ordinary individual key presses.
    var candidate = false
    for record in records:
      if record.key.eventType == 1 and record.key.bKeyDown != 0 and
          (record.key.wVirtualKeyCode in [0x0d'i16, 0xe7'i16] or record.key.uChar == 13 or
           record.key.wRepeatCount > 1):
        candidate = true
        break
    if not candidate and count < 4: return false
    let text = normalizePastedText(readWindowsClipboardText())
    if '\n' notin text: return false
    let expected = newWideCString(text)
    let started = getMonoTime()
    var matched, lastRecord, scanned: int
    var previousCr, skippedBom: bool
    while true:
      for i in scanned ..< count.int:
        let key = records[i].key
        if key.eventType in [2, 16]: continue # Mouse movement or focus change.
        if key.eventType != 1: return false
        if key.bKeyDown == 0 and (key.wVirtualKeyCode != 0x12 or key.uChar == 0): continue
        if key.uChar == 0:
          if key.wVirtualKeyCode in [0x10'i16, 0x11'i16, 0x12'i16]: continue
          # Older conhost builds may synthesize Alt+numpad for Unicode text.
          if key.wVirtualKeyCode in 0x60 .. 0x69 and (key.dwControlKeyState and 0x02) != 0: continue
        let unit = cast[uint16](key.uChar)
        # clip.exe can keep the UTF-16 byte order mark in CF_UNICODETEXT
        # even when conhost emits only the following text as input events.
        if matched == 0 and cast[uint16](expected[0]) == 0xfeff and unit != 0xfeff:
          inc matched
          skippedBom = true
        if cast[uint16](expected[matched]) == 0 and not (previousCr and unit == 10): break
        for repetition in 0 ..< max(1, cast[uint16](key.wRepeatCount).int):
          if previousCr and unit == 10:
            previousCr = false
            continue
          let normalized = if unit == 13: 10'u16 else: unit
          if normalized == 0 or cast[uint16](expected[matched]) != normalized: return false
          previousCr = unit == 13
          inc matched
        lastRecord = i + 1
      if cast[uint16](expected[matched]) == 0: break
      if matched == 0: return false
      scanned = count.int
      while count.int <= scanned:
        if (getMonoTime() - started).inMilliseconds >= 80: return false
        sleep(2)
        if getPendingConsoleInput(handle, addr count) == 0: return false
      records.setLen(count)
      if peekConsoleInput(handle, addr records[0], count, addr count) == 0: return false
    if matched < 2: return false
    var consumed: cint
    if readConsoleInput(handle, addr records[0], lastRecord.cint, addr consumed) == 0 or consumed != lastRecord:
      return false
    consolePasteText = if skippedBom: text[3 .. ^1] else: text
    true

  proc readInputByte(timeoutMs: int, detectPaste = false): int =
    let handle = getStdHandle(STD_INPUT_HANDLE)
    let started = getMonoTime()
    while consoleRepeats == 0:
      let remaining = if timeoutMs < 0: INFINITE else:
        int32(max(0, timeoutMs.int64 - (getMonoTime() - started).inMilliseconds))
      case waitForSingleObject(handle, remaining)
      of WAIT_TIMEOUT: return -1
      of WAIT_OBJECT_0: discard
      else: return -2
      if detectPaste and takeConsolePaste(handle): return -3
      var record: ConsoleInputRecord
      var count: cint
      if readConsoleInput(handle, addr record, 1, addr count) == 0:
        return -2
      if count == 0: continue
      if record.key.eventType == 4: # WINDOW_BUFFER_SIZE_EVENT
        if timeoutMs >= 0:
          return -1
        continue
      if record.key.eventType == 2 and fullScreenActive:
        consoleBytes = consoleMouseBytes(record.mouse)
        if consoleBytes.len > 0: consoleRepeats = 1
        continue
      let key = record.key
      # Alt+numpad can report its resulting character on the Alt release.
      if key.eventType != 1 or (key.bKeyDown == 0 and (key.wVirtualKeyCode != 0x12 or key.uChar == 0)):
        continue
      consoleBytes = consoleKeyBytes(key)
      if consoleBytes.len > 0:
        consoleRepeats = max(1, cast[uint16](key.wRepeatCount).int)

    result = ord(consoleBytes[consoleOffset])
    inc consoleOffset
    if consoleOffset == consoleBytes.len:
      consoleOffset = 0
      dec consoleRepeats
else:
  proc readInputByte(timeoutMs: int, detectPaste = false): int =
    let fd = getFileHandle(stdin)
    var pfd = TPollfd(fd: fd, events: cshort(POLLIN))
    while true:
      let ready = poll(addr pfd, 1, cint(timeoutMs))
      if ready == 0:
        return -1
      if ready < 0:
        if errno == EINTR: continue
        return -2
      if (pfd.revents and POLLIN) == 0:
        return -2
      var b: uint8
      let n = posix.read(fd, addr b, 1)
      if n == 1:
        return b.int
      if n < 0 and errno == EINTR:
        continue
      return -2

proc readBracketedPaste(): string =
  const endMarker = "\x1b[201~"
  var buf = newStringOfCap(256)
  while true:
    let b = readInputByte(150)
    if b < 0:
      break
    if buf.len >= 8 * 1024 * 1024:
      # Drain the rest of the paste without interpreting it as key presses.
      var tail = buf[^endMarker.len..^1] & char(b)
      while not tail.endsWith(endMarker):
        let next = readInputByte(150)
        if next < 0: break
        tail = tail[1..^1] & char(next)
      return ""
    buf.add(char(b))
    if buf.endsWith(endMarker):
      buf.setLen(buf.len - endMarker.len)
      break
  normalizePastedText(buf)

proc decodeInputKey(first: int): KeyEvent =
  when defined(windows):
    if first == -3:
      return KeyEvent(kind: kkPaste, text: move(consolePasteText))
  case first
  of -2, -1: return KeyEvent(kind: kkEof)
  of 1: return KeyEvent(kind: kkCtrlA)
  of 2: return KeyEvent(kind: kkLeft)
  of 3: return KeyEvent(kind: kkCtrlC)
  of 4: return KeyEvent(kind: kkCtrlD)
  of 5: return KeyEvent(kind: kkCtrlE)
  of 6: return KeyEvent(kind: kkRight)
  of 7: return KeyEvent(kind: kkCtrlG)
  of 8, 127: return KeyEvent(kind: kkBackspace)
  of 9: return KeyEvent(kind: kkTab)
  of 10:
    if not isStdinTty():
      return KeyEvent(kind: kkEnter)
    return KeyEvent(kind: kkNewline, ch: '\n', text: "\n")
  of 11: return KeyEvent(kind: kkCtrlK)
  of 12: return KeyEvent(kind: kkCtrlL)
  of 13: return KeyEvent(kind: kkEnter)
  of 14: return KeyEvent(kind: kkCtrlN)
  of 15: return KeyEvent(kind: kkCtrlO)
  of 16: return KeyEvent(kind: kkCtrlP)
  of 17: return KeyEvent(kind: kkCtrlQ)
  of 18: return KeyEvent(kind: kkCtrlR)
  of 19: return KeyEvent(kind: kkCtrlS)
  of 21: return KeyEvent(kind: kkCtrlU)
  of 22: return KeyEvent(kind: kkCtrlV)
  of 23: return KeyEvent(kind: kkCtrlW)
  of 25: return KeyEvent(kind: kkCtrlY)
  of 26, 31: return KeyEvent(kind: kkUndo)
  of 32: return KeyEvent(kind: kkSpace, ch: ' ', text: " ")
  of 27:
    let second = readInputByte(35)
    case second
    of ord('['):
      var params = ""
      while true:
        let next = readInputByte(35)
        if next < 0:
          break
        let ch = char(next)
        if ch in {'@'..'~'}:
          if params == "200" and ch == '~':
            return KeyEvent(kind: kkPaste, text: readBracketedPaste())
          return decodeCsiSequence(params, ch)
        if params.len < 128: params.add(ch)
    of ord('O'):
      let next = readInputByte(35)
      if next in [ord('A'), ord('B'), ord('C'), ord('D'), ord('H'), ord('F')]:
        return decodeCsiSequence("", char(next))
    of 10, 13: return KeyEvent(kind: kkAltEnter)
    of ord('m'), ord('M'): return KeyEvent(kind: kkAltM)
    of ord('b'), ord('B'): return KeyEvent(kind: kkWordLeft)
    of ord('f'), ord('F'): return KeyEvent(kind: kkWordRight)
    of 8, 127: return KeyEvent(kind: kkCtrlW)
    else: discard
    return KeyEvent(kind: kkEscape)
  else:
    let len = utf8ExpectedLen(uint8(first))
    var text = newStringOfCap(len)
    text.add(char(first))
    for _ in 1 ..< len:
      let next = readInputByte(25)
      if next < 0:
        break
      text.add(char(next))
    return KeyEvent(kind: kkChar, ch: (if text.len == 1: text[0] else: '\0'), text: text)

proc readRawKey*(): KeyEvent =
  ## Read a navigation, control, Unicode text, or bracketed-paste event without echo.
  let temporaryRawMode = rawModeDepth == 0 and isStdinTty() and setRawInputMode()
  defer:
    if temporaryRawMode:
      restoreInputMode()
  decodeInputKey(readInputByte(-1, detectPaste = true))

proc pollRawKeyNonBlocking*(timeoutMs = 0): Option[KeyEvent] =
  ## Wait briefly for a key without blocking the interactive loop on an idle console.
  if not isInteractiveTerminal():
    return none(KeyEvent)
  let first = readInputByte(max(0, timeoutMs), detectPaste = true)
  if first == -1:
    return none(KeyEvent)
  some(decodeInputKey(first))

# Line-clearing helper for scrollback-native dynamic regions (widgets, input editor, streaming block tail)

proc clearRenderedLines*(lineCount: int) =
  ## Move cursor up lineCount rows and clear each row cleanly.
  if lineCount <= 0 or not supportsAnsiOutput():
    return
  for _ in 0 ..< lineCount:
    stdout.write("\x1b[1A\x1b[2K\r")
  stdout.flushFile()

# Interactive `ask_question` & selector TUI widget

proc searchTerms*(query: string): seq[string] =
  strutils.splitWhitespace(unicode.toLower(query))

proc searchExcerpt*(text: string, terms: openArray[string], width: int): string =
  let plain = strutils.splitWhitespace(stripAnsi(text)).join(" ")
  let folded = unicode.toLower(plain)
  var match = folded.find(terms.join(" "))
  if match < 0:
    for term in terms:
      match = max(match, folded.find(term))
  if match <= 0: return truncateVisible(plain, width)
  let firstRune = max(0, runeLen(folded[0 ..< match]) - width div 6)
  let first = max(0, runeOffset(plain, firstRune))
  let leading = if first > 0: "…" else: ""
  truncateVisible(leading & plain[first .. ^1], width)

proc selectSearchableOption*(title: string, options: openArray[QuestionOption], initialQuery = "",
                             selectedQuery: ptr string = nil,
                             allowToggleAll = false,
                             toggleAllHint = ""): int =
  ## Return the selected original index, -2 when Ctrl+A toggles scope (if allowToggleAll), or -1 on cancellation.
  if options.len == 0 and not allowToggleAll: return -1
  var searchable: seq[string]
  for option in options:
    searchable.add(unicode.toLower(option.label & " " & option.description))
  var query = initialQuery
  var cursor = 0
  var rendered = 0
  while true:
    let (cols, rows) = terminalSize()
    let visible = max(1, (rows - 5) div 2)
    let terms = searchTerms(query)
    var matches: seq[int]
    for index, text in searchable:
      var matched = true
      for term in terms:
        if term notin text:
          matched = false
          break
      if matched: matches.add(index)
    cursor = clamp(cursor, 0, max(0, matches.high))
    let first = clamp(cursor - visible + 1, 0, max(0, matches.len - visible))
    let togglePart = if allowToggleAll and toggleAllHint.len > 0: " · " & toggleAllHint else: ""
    var lines = @[styleBold(title), "  Filter: " & fitScreenRow(stripAnsi(query), max(1, cols - 12)),
      styleMuted("  ↑/↓ select" & togglePart & " · Enter resume · Esc cancel")]
    if matches.len == 0: lines.add(styleMuted("  No matching entries"))
    for position in first ..< min(matches.len, first + visible):
      let option = options[matches[position]]
      let pointer = if position == cursor: styleBrand("▸ ") else: "  "
      let row = "  " & pointer & truncateVisible(option.label, max(1, cols - 5))
      lines.add(if position == cursor: selectedRow(row, cols - 1) else: row)
      if option.description.len > 0:
        let width = max(1, cols - 5)
        let preview = if selectedQuery.isNil: truncateVisible(option.description, width)
          else: searchExcerpt(option.description, terms, width)
        lines.add("    " & styleMuted(fitScreenRow(preview, width)))
    beginSyncOutput()
    clearRenderedLines(rendered)
    for line in lines: stdout.writeLine(line)
    endSyncOutput()
    rendered = lines.len
    let key = readRawKey()
    case key.kind
    of kkUp: dec cursor
    of kkDown: inc cursor
    of kkHome: cursor = 0
    of kkEnd: cursor = matches.high
    of kkPageUp: cursor -= visible
    of kkPageDown: cursor += visible
    of kkChar, kkSpace:
      query.add(key.text)
      cursor = 0
    of kkPaste:
      query.add(strutils.splitWhitespace(stripAnsi(key.text)).join(" "))
      cursor = 0
    of kkBackspace:
      if query.len > 0: query.setLen(runeOffset(query, runeLen(query) - 1))
      cursor = 0
    of kkEnter, kkNewline:
      if matches.len > 0:
        clearRenderedLines(rendered)
        if not selectedQuery.isNil: selectedQuery[] = query
        return matches[cursor]
    of kkCtrlA:
      if allowToggleAll:
        clearRenderedLines(rendered)
        if not selectedQuery.isNil: selectedQuery[] = query
        return -2
    of kkEscape, kkCtrlC, kkCtrlD, kkEof:
      clearRenderedLines(rendered)
      return -1
    else: discard

proc promptQuestionWidget*(item: AskQuestionItem): AskQuestionAnswer =
  ## Render an interactive single/multi-select question menu with arrow keys, numbers, checkboxes, and custom 'Other' input.
  var displayOpts = item.options
  let hasOther = item.allowOther
  let otherIdx = if hasOther: displayOpts.len else: -1
  if hasOther:
    displayOpts.add(QuestionOption(label: "Other (type custom answer...)", description: ""))

  if displayOpts.len == 0:
    stdout.write("\n" & styleBrand("? ") & styleBold(item.question) & "\n  " & styleBrand("> "))
    stdout.flushFile()
    var line = ""
    if readTerminalLine(line):
      return AskQuestionAnswer(id: item.id, question: item.question, selected: @[line.strip()], customText: line.strip())
    return AskQuestionAnswer(id: item.id, question: item.question, cancelled: true)

  var cursor = 0
  var checked = newSeq[bool](displayOpts.len)
  var renderedLines = 0
  let (termCols, _) = terminalSize()

  let headerPrefix = if item.header.len > 0: styleMagenta("[" & item.header & "] ") else: ""
  stdout.write("\n" & styleBrand("? ") & headerPrefix & styleBold(item.question) & "\n")
  let hint = if item.multiSelect:
    "  (↑/↓ or 1-9 move, Space toggle, Enter confirm, Esc cancel)"
  else:
    "  (↑/↓ or j/k move, 1-9 quick select, Enter confirm, Esc cancel)"
  stdout.write(styleMuted(hint) & "\n")
  stdout.flushFile()

  while true:
    beginSyncOutput()
    clearRenderedLines(renderedLines)
    renderedLines = 0

    for i, opt in displayOpts.pairs:
      let isCur = i == cursor
      let pointer = if isCur: styleBrand("❯ ") else: "  "
      let box = if item.multiSelect:
        (if checked[i]: styleSuccess("[✓] ") else: styleMuted("[ ] "))
      else:
        ""
      let numTag = if i < 9: styleMuted($(i + 1) & ". ") else: "   "
      let lblClipped = truncateVisible(opt.label, max(20, termCols - 12))
      let lblStyled = if isCur: styleBold(lblClipped) else: lblClipped
      let row = "  " & pointer & box & numTag & lblStyled
      stdout.writeLine(if isCur: selectedRow(row, termCols - 1) else: row)
      inc renderedLines
      if opt.description.len > 0:
        let descClipped = truncateVisible(opt.description, max(20, termCols - 10))
        stdout.write("        " & styleMuted(descClipped) & "\n")
        inc renderedLines
    endSyncOutput()

    let ev = readRawKey()
    case ev.kind
    of kkUp, kkCtrlP, kkShiftTab:
      cursor = if cursor == 0: displayOpts.high else: cursor - 1
    of kkDown, kkTab, kkCtrlN:
      cursor = (cursor + 1) mod displayOpts.len
    of kkHome:
      cursor = 0
    of kkEnd:
      cursor = displayOpts.high
    of kkSpace:
      if item.multiSelect:
        checked[cursor] = not checked[cursor]
    of kkChar:
      if ev.ch == 'k':
        cursor = if cursor == 0: displayOpts.high else: cursor - 1
      elif ev.ch == 'j':
        cursor = (cursor + 1) mod displayOpts.len
      elif ev.ch in {'1'..'9'}:
        let idx = ord(ev.ch) - ord('1')
        if idx < displayOpts.len:
          cursor = idx
          if item.multiSelect:
            checked[idx] = not checked[idx]
          else:
            break
    of kkEnter, kkNewline, kkAltEnter:
      break
    of kkEscape, kkCtrlC, kkCtrlD, kkEof:
      clearRenderedLines(renderedLines)
      stdout.write("  " & styleBrand("Cancelled.") & "\n")
      stdout.flushFile()
      return AskQuestionAnswer(id: item.id, question: item.question, cancelled: true)
    else:
      discard

  clearRenderedLines(renderedLines)

  var chosenLabels: seq[string] = @[]
  var wantsCustom = false
  if item.multiSelect:
    var anyChecked = false
    for i in 0 ..< displayOpts.len:
      if checked[i]:
        anyChecked = true
        if i == otherIdx:
          wantsCustom = true
        else:
          chosenLabels.add(displayOpts[i].label)
    if not anyChecked:
      if cursor == otherIdx:
        wantsCustom = true
      else:
        chosenLabels.add(displayOpts[cursor].label)
  else:
    if cursor == otherIdx:
      wantsCustom = true
    else:
      chosenLabels.add(displayOpts[cursor].label)

  var customText = ""
  if wantsCustom:
    stdout.write("  " & styleBrand("Custom answer > "))
    stdout.flushFile()
    if readTerminalLine(customText):
      customText = customText.strip()
      if customText.len > 0:
        chosenLabels.add(customText)

  stdout.write("  " & styleSuccess("✓ ") & styleMuted(chosenLabels.join(", ")) & "\n")
  stdout.flushFile()
  AskQuestionAnswer(
    id: item.id,
    question: item.question,
    selected: chosenLabels,
    customText: customText,
    cancelled: false
  )

proc promptAskQuestionsInteractive*(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
  ## Run a sequence of structured agent questions interactively in the terminal.
  for q in questions:
    let ans = promptQuestionWidget(q)
    result.add(ans)
    if ans.cancelled:
      break

# Clipboard copy: OSC 52 escape sequence + native OS clipboard utilities (macOS pbcopy, Windows clip.exe, Linux wl-copy/xclip/xsel)

proc readSecretTerminalLine*(line: var string): bool =
  ## Read one line from stdin with terminal echo suppressed when interactive.
  if not isInteractiveTerminal():
    return readTerminalLine(line)
  when defined(windows):
    let handle = getStdHandle(STD_INPUT_HANDLE)
    var prevMode: DWORD
    if getConsoleMode(handle, addr prevMode) != 0:
      defer:
        discard setConsoleMode(handle, prevMode)
        stdout.writeLine("")
        stdout.flushFile()
      return readTerminalLine(line, echoInput = false)
    readTerminalLine(line, echoInput = false)
  else:
    let fd = getFileHandle(stdin)
    var prevTerm: Termios
    if tcGetAttr(fd, addr prevTerm) == 0:
      var noEcho = prevTerm
      noEcho.c_lflag = noEcho.c_lflag and not Cflag(ECHO)
      discard tcSetAttr(fd, TCSANOW, addr noEcho)
      defer:
        discard tcSetAttr(fd, TCSANOW, addr prevTerm)
        stdout.writeLine("")
        stdout.flushFile()
      return readTerminalLine(line)
    readTerminalLine(line)

proc readClipboardImage*(): tuple[ok: bool, dataBase64: string, mimeType: string, error: string] =
  ## Read a PNG image from the OS clipboard (macOS, Linux Wayland/X11, Windows) for multimodal prompts.
  const MaxClipImageBytes = 10 * 1024 * 1024

  proc capture(args: seq[string]): tuple[output: string, code: int] =
    let r = runProcessCapture(args[0], args[1..^1], getCurrentDir(), nil, 4.0, nil,
      captureLimit = MaxClipImageBytes + 1)
    (r.output, if r.timedOut: -1 else: r.exitCode)

  proc finalizePngBytes(raw: string): tuple[ok: bool, dataBase64: string, mimeType: string, error: string] =
    if raw.len < 8:
      return (false, "", "", "Clipboard does not contain an image.")
    if raw.len > MaxClipImageBytes:
      return (false, "", "", "Clipboard image exceeds 10 MB limit.")
    # Verify PNG magic header (`\x89PNG\r\n\x1a\n`)
    if not raw.startsWith("\x89PNG\r\n\x1a\n"):
      return (false, "", "", "Clipboard data is not a valid PNG image.")
    (true, base64.encode(raw), "image/png", "")

  when defined(macosx):
    if findExe("pngpaste").len > 0:
      try:
        let (outp, code) = capture(@[findExe("pngpaste"), "-"])
        if code == 0 and outp.len >= 8:
          return finalizePngBytes(outp)
      except CatchableError:
        discard
    if findExe("osascript").len > 0:
      let (tmpF, tmpPath) = createTempFile("niya-clip-", ".png")
      tmpF.close()
      try:
        when not defined(windows):
          try: setFilePermissions(tmpPath, {fpUserRead, fpUserWrite}) except CatchableError: discard
        const jxaScript = """function run(argv) {
  ObjC.import("AppKit");
  var outPath = argv[0];
  var pb = $.NSPasteboard.generalPasteboard;
  var img = $.NSImage.alloc.initWithPasteboard(pb);
  if (img.isNil()) { return "no_image"; }
  var tiff = img.TIFFRepresentation;
  if (tiff.isNil()) { return "no_image"; }
  var rep = $.NSBitmapImageRep.imageRepWithData(tiff);
  if (rep.isNil()) { return "no_image"; }
  var pngType = typeof $.NSBitmapImageFileTypePNG !== "undefined" ? $.NSBitmapImageFileTypePNG : 4;
  var png = rep.representationUsingTypeProperties(pngType, $({}));
  if (png.isNil()) { return "no_image"; }
  return png.writeToFileAtomically(outPath, true) ? "ok" : "write_failed";
}"""
        let (outp, code) = capture(@[findExe("osascript"), "-l", "JavaScript", "-e", jxaScript, tmpPath])
        if code == 0 and outp.strip() == "ok" and fileExists(tmpPath):
          if getFileSize(tmpPath) > MaxClipImageBytes: return (false, "", "", "Clipboard image exceeds 10 MB limit.")
          return finalizePngBytes(readFile(tmpPath))
      except CatchableError as e:
        return (false, "", "", "Failed to read macOS clipboard image: " & e.msg)
      finally:
        if fileExists(tmpPath):
          try: removeFile(tmpPath) except CatchableError: discard
    return (false, "", "", "No image found on macOS clipboard.")

  elif defined(windows):
    let ps = if findExe("powershell.exe").len > 0: findExe("powershell.exe") else: findExe("powershell")
    if ps.len == 0:
      return (false, "", "", "PowerShell is unavailable to read clipboard image.")
    let (tmpF, tmpPath) = createTempFile("niya-clip-", ".png")
    tmpF.close()
    try:
      let cmd = "Add-Type -AssemblyName System.Windows.Forms; Add-Type -AssemblyName System.Drawing; " &
        "$img = [System.Windows.Forms.Clipboard]::GetImage(); " &
        "if ($null -eq $img) { exit 2 }; " &
        "$img.Save('" & tmpPath.replace("'", "''") & "', [System.Drawing.Imaging.ImageFormat]::Png)"
      let (_, code) = capture(@[ps, "-NoProfile", "-STA", "-Command", cmd])
      if code == 0 and fileExists(tmpPath):
        if getFileSize(tmpPath) > MaxClipImageBytes: return (false, "", "", "Clipboard image exceeds 10 MB limit.")
        return finalizePngBytes(readFile(tmpPath))
      return (false, "", "", "No image found on Windows clipboard.")
    except CatchableError as e:
      return (false, "", "", "Failed to read Windows clipboard image: " & e.msg)
    finally:
      if fileExists(tmpPath):
        try: removeFile(tmpPath) except CatchableError: discard

  else:
    if getEnv("WAYLAND_DISPLAY").len > 0 and findExe("wl-paste").len > 0:
      try:
        let (outp, code) = capture(@[findExe("wl-paste"), "--no-newline", "--type", "image/png"])
        if code == 0 and outp.len >= 8:
          return finalizePngBytes(outp)
      except CatchableError:
        discard
    if findExe("xclip").len > 0:
      try:
        let (outp, code) = capture(@[findExe("xclip"), "-selection", "clipboard", "-t", "image/png", "-o"])
        if code == 0 and outp.len >= 8:
          return finalizePngBytes(outp)
      except CatchableError:
        discard
    return (false, "", "", "No PNG image found on clipboard (requires wl-paste on Wayland or xclip on X11).")

proc extractCodeBlocks*(markdown: string): seq[string] =
  ## Extract fenced ``` code blocks from an assistant message for `/copy code` or `/copy <N>`.
  let lines = markdown.replace("\r\n", "\n").split('\n')
  var inFence = false
  var buf: seq[string] = @[]
  for line in lines:
    let trimmed = line.strip()
    if trimmed.startsWith("```") or trimmed.startsWith("~~~"):
      if not inFence:
        inFence = true
        buf.setLen(0)
      else:
        inFence = false
        result.add(buf.join("\n"))
        buf.setLen(0)
    elif inFence:
      buf.add(line)
