# Interactive multi-line TUI input editor: UTF-8/CJK cursor editing, undo/kill-ring, persistent history, bracketed paste markers, $EDITOR, and /command + @file autocomplete.

import std/[algorithm, json, monotimes, options, os, osproc, parseutils, sets, strutils, tables, tempfiles, times, unicode]
import ./[terminal_io, trust, config, redaction]

const
  MaxHistoryEntries* = 200
  MaxUndoSnapshots = 64
  AutocompleteMaxVisible = 6
  PasteCollapseMinLines* = 4
  PasteCollapseMinChars* = 240

type
  SlashCommandDef* = object
    name*: string         # Without leading '/', e.g. "model", "skill:review", "plan"
    argumentHint*: string # Optional e.g. "[provider/model]"
    description*: string
    source*: string       # "builtin", "skill", "prompt"

  AutocompleteItem* = object
    display*: string
    insertText*: string
    description*: string
    isDirectory*: bool
    score*: int

  AutocompleteKind* = enum
    ackNone
    ackSlash
    ackModelArg
    ackFile

  EditorSnapshot = object
    lines: seq[string]
    cursorLine: int
    cursorCol: int
    pastes: Table[int, string]
    pasteCounter: int

  HistorySearch = object
    active: bool
    query: string
    matches: seq[int]
    position: int

  EditorCaret* = tuple[row, col: int]

  EditorStatusInfo* = object
    cwd*: string
    gitBranch*: string
    sessionName*: string
    modelLabel*: string
    modeLabel*: string
    thinkingLabel*: string
    contextPct*: int
    contextWindow*: int
    inputTokens*: int
    outputTokens*: int
    cacheReadTokens*: int
    totalTokens*: int
    costUsd*: float
    isSubscription*: bool
    workingStatus*: string
    queuedMessages*: seq[string]
    hasFollowUpQueued*: bool
    attachmentRows*: seq[string]
    runningShellTasks*: int
    runningSubagents*: int
    waitingSubagents*: int
    goalActive*: bool
    goalCyclesDone*: int
    goalMaxCycles*: int

  EditorOutcomeKind* = enum
    eokSubmit
    eokCancel
    eokEof

  EditorOutcome* = object
    case kind*: EditorOutcomeKind
    of eokSubmit:
      text*: string        # Expanded prompt text (with [paste #N] markers resolved)
      displayText*: string # Text echoed after submission, with pastes expanded
    of eokCancel, eokEof:
      discard

  InputEditor* = ref object
    lines*: seq[string]
    cursorLine*: int
    cursorCol*: int        # UTF-8 byte offset within lines[cursorLine]
    pastes*: Table[int, string]
    pasteCounter*: int
    undoStack: seq[EditorSnapshot]
    killRing*: seq[string]
    history*: seq[string]
    historyFile*: string
    historyIndex*: int     # history.len means editing live draft
    draftBeforeHistory: string
    historySearch: HistorySearch
    commands*: seq[SlashCommandDef]
    modelItems*: seq[AutocompleteItem]
    workspaceRoot*: string
    cachedFiles: seq[tuple[relPath: string, isDir: bool]]
    filesCacheValid: bool
    acKind*: AutocompleteKind
    acItems*: seq[AutocompleteItem]
    acIndex*: int
    acTokenStart*: int     # Byte offset on cursorLine where completed token begins
    acMovedSelection*: bool

# UTF-8 & word boundary helpers

proc nextUtf8Index(s: string, byteIdx: int): int =
  ## Return next UTF-8 codepoint boundary after byteIdx.
  if byteIdx >= s.len:
    return s.len
  let step = runeLenAt(s, byteIdx)
  min(s.len, byteIdx + max(1, step))

proc prevUtf8Index*(s: string, byteIdx: int): int =
  ## Return previous UTF-8 codepoint boundary before byteIdx.
  if byteIdx <= 0:
    return 0
  var p = min(byteIdx, s.len) - 1
  while p > 0 and (uint8(s[p]) and 0xC0'u8) == 0x80'u8:
    dec p
  p

proc isWordRune(r: Rune): bool =
  let cp = int32(r)
  if cp < 128:
    let c = char(cp)
    return c in {'A'..'Z', 'a'..'z', '0'..'9', '_'}
  not (r == Rune(ord(' '))) and runeDisplayWidth(r) > 0

proc stepWordLeft(s: string, byteIdx: int): int =
  ## Move backward over whitespace/punctuation and then over one word or CJK run.
  var p = clamp(byteIdx, 0, s.len)
  while p > 0:
    let prev = prevUtf8Index(s, p)
    let r = runeAt(s, prev)
    if isWordRune(r):
      break
    p = prev
  while p > 0:
    let prev = prevUtf8Index(s, p)
    let r = runeAt(s, prev)
    if not isWordRune(r):
      break
    p = prev
  p

proc stepWordRight(s: string, byteIdx: int): int =
  ## Move forward over non-word characters and then to the end of the next word.
  var p = clamp(byteIdx, 0, s.len)
  while p < s.len:
    let r = runeAt(s, p)
    if isWordRune(r):
      break
    p = nextUtf8Index(s, p)
  while p < s.len:
    let r = runeAt(s, p)
    if not isWordRune(r):
      break
    p = nextUtf8Index(s, p)
  p

proc colVisualOffset(line: string, byteCol: int): int =
  let clamped = clamp(byteCol, 0, line.len)
  if clamped == 0: 0
  else: visibleWidth(line[0 ..< clamped])

proc byteColForVisualOffset(line: string, targetVis: int): int =
  var used = 0
  var i = 0
  while i < line.len:
    let prev = i
    var r: Rune
    fastRuneAt(line, i, r, doInc = true)
    let rw = runeDisplayWidth(r)
    if used + rw > targetVis:
      return prev
    used += rw
  line.len

# Paste marker helpers (`[paste #1 +12 lines]` / `[paste #2 320 chars]`)

proc parsePasteMarkerId(token: string): int =
  if not token.startsWith("[paste #") or not token.endsWith("]"):
    return -1
  var i = 8
  var numStr = ""
  while i < token.len and token[i] in {'0'..'9'}:
    numStr.add(token[i])
    inc i
  if numStr.len == 0:
    return -1
  if i < token.len and token[i] notin [' ', ']']:
    return -1
  try: parseInt(numStr) except ValueError: -1

proc findPasteMarkerEndingAt(line: string, endCol: int, pastes: Table[int, string]): int =
  ## If a valid `[paste #N ...]` marker ends right at endCol, return its start byte index; else -1.
  if endCol <= 0 or endCol > line.len or line[endCol - 1] != ']':
    return -1
  let startPos = line.rfind("[paste #", last = endCol - 1)
  if startPos < 0:
    return -1
  let candidate = line[startPos ..< endCol]
  let pid = parsePasteMarkerId(candidate)
  if pid > 0 and pastes.hasKey(pid):
    return startPos
  -1

proc expandPasteMarkers(text: string, pastes: Table[int, string]): string =
  ## Replace all valid `[paste #N ...]` placeholders with their stored pasted contents.
  if pastes.len == 0 or "[paste #" notin text:
    return text
  result = newStringOfCap(text.len + 256)
  var i = 0
  while i < text.len:
    if text[i] == '[' and i + 8 < text.len and text.continuesWith("[paste #", i):
      let closeIdx = text.find(']', i + 8)
      if closeIdx > i:
        let tok = text[i .. closeIdx]
        let pid = parsePasteMarkerId(tok)
        if pid > 0 and pastes.hasKey(pid):
          result.add(pastes[pid])
          i = closeIdx + 1
          continue
    result.add(text[i])
    inc i

# Persistent history helpers (`~/.niya/agent/niya_history.jsonl`)

proc loadEditorHistory*(historyFile: string): seq[string] =
  ## Load saved prompt history entries from JSONL file.
  if historyFile.len == 0 or not fileExists(historyFile):
    return @[]
  try:
    for line in readFile(historyFile).splitLines():
      let trimmed = line.strip()
      if trimmed.len == 0:
        continue
      let j = try: parseJson(trimmed) except CatchableError: nil
      if not j.isNil and j.kind == JObject and j.hasKey("text") and j["text"].kind == JString:
        let entry = j["text"].getStr()
        if entry.len > 0:
          result.add(entry)
    if result.len > MaxHistoryEntries:
      result = result[result.len - MaxHistoryEntries .. ^1]
  except CatchableError:
    discard

proc appendEditorHistory*(ed: InputEditor, promptText: string) =
  ## Record a non-empty prompt into in-memory and on-disk history, deduplicating consecutive entries and skipping secrets.
  let clean = promptText.strip()
  if clean.len == 0:
    return
  if containsKnownSecret(promptText):
    return
  if ed.history.len > 0 and ed.history[^1] == promptText:
    ed.historyIndex = ed.history.len
    return
  ed.history.add(promptText)
  if ed.history.len > MaxHistoryEntries:
    ed.history.delete(0)
  ed.historyIndex = ed.history.len
  if ed.historyFile.len > 0:
    try:
      createDir(parentDir(ed.historyFile))
      var outLines: seq[string] = @[]
      for item in ed.history:
        outLines.add($(%*{ "text": item }))
      writeFileAtomic(ed.historyFile, outLines.join("\n") & "\n", mode0600 = true)
    except CatchableError:
      discard

# Editor initialization & state management

proc newInputEditor*(
  workspaceRoot = "",
  historyFile = "",
  commands: seq[SlashCommandDef] = @[],
  modelItems: seq[AutocompleteItem] = @[]
): InputEditor =
  ## Create a new multi-line TUI input editor instance.
  let hist = loadEditorHistory(historyFile)
  InputEditor(
    lines: @[""],
    cursorLine: 0,
    cursorCol: 0,
    pastes: initTable[int, string](),
    pasteCounter: 0,
    undoStack: @[],
    killRing: @[],
    history: hist,
    historyFile: historyFile,
    historyIndex: hist.len,
    draftBeforeHistory: "",
    commands: commands,
    modelItems: modelItems,
    workspaceRoot: workspaceRoot,
    cachedFiles: @[],
    filesCacheValid: false,
    acKind: ackNone,
    acItems: @[],
    acIndex: 0,
    acTokenStart: 0,
    acMovedSelection: false
  )

proc currentText*(ed: InputEditor): string =
  ## Return raw editor buffer joined by `\n`.
  ed.lines.join("\n")

proc expandedText*(ed: InputEditor): string =
  ## Return editor buffer with any `[paste #N ...]` chips expanded to full text.
  expandPasteMarkers(ed.currentText(), ed.pastes)

func shellPrefixLen*(text: string, start = 0): int =
  ## Number of ASCII bangs consumed by the shell prefix at the first nonblank byte.
  let first = start + skipWhitespace(text, start)
  if first < text.len and text[first] == '!':
    return (if first + 1 < text.len and text[first + 1] == '!': 2 else: 1)

proc shellPrefixLen(ed: InputEditor): int =
  if ed.pastes.len > 0:
    return shellPrefixLen(ed.expandedText())
  for line in ed.lines:
    let first = skipWhitespace(line)
    if first < line.len:
      return shellPrefixLen(line, first)

proc setText*(ed: InputEditor, text: string) =
  ## Replace editor buffer with text and place cursor at the end.
  let norm = text.replace("\r\n", "\n").replace('\r', '\n')
  ed.lines = if norm.len == 0: @[""] else: norm.split('\n')
  if ed.lines.len == 0:
    ed.lines = @[""]
  ed.cursorLine = ed.lines.high
  ed.cursorCol = ed.lines[ed.cursorLine].len
  ed.acKind = ackNone
  ed.acItems.setLen(0)

proc resetBuffer(ed: InputEditor) =
  ## Clear lines, paste table, undo stack, and autocomplete state for the next prompt turn.
  ed.lines = @[""]
  ed.cursorLine = 0
  ed.cursorCol = 0
  ed.pastes.clear()
  ed.pasteCounter = 0
  ed.undoStack.setLen(0)
  ed.historyIndex = ed.history.len
  ed.draftBeforeHistory = ""
  ed.historySearch = HistorySearch()
  ed.acKind = ackNone
  ed.acItems.setLen(0)
  ed.acIndex = 0
  ed.acMovedSelection = false

proc invalidateFileCache*(ed: InputEditor) =
  ## Mark workspace `@file` completion cache stale so next `@` query rescans.
  ed.filesCacheValid = false

proc saveUndoSnapshot(ed: InputEditor) =
  var pastesCopy = initTable[int, string]()
  for k, v in ed.pastes.pairs:
    pastesCopy[k] = v
  let snap = EditorSnapshot(
    lines: ed.lines,
    cursorLine: ed.cursorLine,
    cursorCol: ed.cursorCol,
    pastes: pastesCopy,
    pasteCounter: ed.pasteCounter
  )
  if ed.undoStack.len >= MaxUndoSnapshots:
    ed.undoStack.delete(0)
  ed.undoStack.add(snap)

proc undoLastEdit(ed: InputEditor): bool =
  if ed.undoStack.len == 0:
    return false
  let snap = ed.undoStack.pop()
  ed.lines = snap.lines
  ed.cursorLine = clamp(snap.cursorLine, 0, ed.lines.high)
  ed.cursorCol = clamp(snap.cursorCol, 0, ed.lines[ed.cursorLine].len)
  ed.pastes = snap.pastes
  ed.pasteCounter = snap.pasteCounter
  true

proc pushKill(ed: InputEditor, killed: string) =
  if killed.len == 0:
    return
  ed.killRing.add(killed)
  if ed.killRing.len > 32:
    ed.killRing.delete(0)

# Fuzzy scoring & `/command` + `@file` autocomplete

proc fuzzyScore*(query, candidate: string): int =
  ## Score query against candidate (>0 means match; higher is better).
  if query.len == 0:
    return 10
  let q = query.toLowerAscii()
  let c = candidate.toLowerAscii()
  if c == q:
    return 1000
  if c.startsWith(q):
    return 800 - min(200, c.len - q.len)
  let base = extractFilename(c.strip(chars = {'/'}, leading = false, trailing = true))
  if base.startsWith(q):
    return 700 - min(150, c.len)
  let subIdx = c.find(q)
  if subIdx >= 0:
    return 500 - min(200, subIdx * 4 + (c.len - q.len))

  # Subsequence match
  var qi = 0
  var bonus = 0
  var prevMatch = -2
  for ci in 0 ..< c.len:
    if qi < q.len and c[ci] == q[qi]:
      if ci == prevMatch + 1:
        bonus += 12
      if ci == 0 or c[ci - 1] in {'/', '_', '-', '.'}:
        bonus += 15
      prevMatch = ci
      inc qi
  if qi == q.len:
    return max(1, 200 + bonus - min(150, c.len))
  0

proc ensureWorkspaceFilesCached(ed: InputEditor) =
  if ed.filesCacheValid or ed.workspaceRoot.len == 0 or not dirExists(ed.workspaceRoot):
    return
  ed.cachedFiles.setLen(0)
  const skipDirs = [".git", "node_modules", ".hg", ".svn", "nimcache", "dist", "target", ".next"]
  const maxIndexed = 4000
  const maxScanMs = 100
  let deadline = getMonoTime() + initDuration(milliseconds = maxScanMs)
  var visitedDirs = initHashSet[string]()
  visitedDirs.incl(safeCanonicalPath(ed.workspaceRoot))
  var stack: seq[string] = @[ed.workspaceRoot]
  while stack.len > 0 and ed.cachedFiles.len < maxIndexed:
    if getMonoTime() >= deadline:
      break
    let cur = stack.pop()
    var subDirs: seq[string] = @[]
    var entries: seq[tuple[relPath: string, isDir: bool]] = @[]
    try:
      for kind, full in walkDir(cur):
        let name = extractFilename(full)
        if kind in {pcDir, pcLinkToDir}:
          if name in skipDirs:
            continue
          let canon = safeCanonicalPath(full)
          if canon in visitedDirs:
            continue
          visitedDirs.incl(canon)
          let rel = relativePath(full, ed.workspaceRoot).replace('\\', '/') & "/"
          entries.add((rel, true))
          subDirs.add(full)
        elif kind in {pcFile, pcLinkToFile}:
          let rel = relativePath(full, ed.workspaceRoot).replace('\\', '/')
          entries.add((rel, false))
    except CatchableError:
      continue
    entries.sort(proc(a, b: tuple[relPath: string, isDir: bool]): int = cmpIgnoreCase(a.relPath, b.relPath))
    for item in entries:
      ed.cachedFiles.add(item)
      if ed.cachedFiles.len >= maxIndexed:
        break
    subDirs.sort(proc(a, b: string): int = cmpIgnoreCase(b, a))
    for d in subDirs:
      stack.add(d)
  ed.filesCacheValid = true

proc refreshAutocomplete*(ed: InputEditor) =
  ## Recompute `/command` or `@file` autocomplete candidates for current cursor position.
  ed.acKind = ackNone
  ed.acItems.setLen(0)
  ed.acIndex = 0
  ed.acMovedSelection = false
  if ed.shellPrefixLen() > 0: return

  let line = ed.lines[ed.cursorLine]
  let uptoCursor = line[0 ..< clamp(ed.cursorCol, 0, line.len)]

  # 1. Slash command completion at start of line 0 (`/...` with no space or path separator yet)
  if ed.cursorLine == 0 and uptoCursor.startsWith("/") and ' ' notin uptoCursor and '\t' notin uptoCursor:
    let query = uptoCursor[1 .. ^1]
    if '/' in query or '\\' in query:
      return
    var matches: seq[AutocompleteItem] = @[]
    for cmd in ed.commands:
      var sc = fuzzyScore(query, cmd.name)
      if query.len > 0 and cmd.name.toLowerAscii() == query.toLowerAscii():
        sc = 2000
      if sc > 0:
        let disp = "/" & cmd.name & (if cmd.argumentHint.len > 0: " " & cmd.argumentHint else: "")
        let ins = "/" & cmd.name & (if cmd.argumentHint.len > 0: " " else: "")
        matches.add(AutocompleteItem(
          display: disp,
          insertText: ins,
          description: cmd.description,
          isDirectory: false,
          score: sc
        ))
    if query.len > 0:
      matches.sort(proc(a, b: AutocompleteItem): int =
        let c = cmp(b.score, a.score)
        if c != 0: c else: cmp(a.display, b.display)
      )
    if matches.len > 0:
      ed.acKind = ackSlash
      ed.acItems = matches
      ed.acTokenStart = 0
    return

  # 1b. `/model <query>` inline model argument completion
  if ed.cursorLine == 0 and uptoCursor.toLowerAscii().startsWith("/model ") and ed.modelItems.len > 0:
    let argQuery = uptoCursor[7 .. ^1].strip()
    var matches: seq[AutocompleteItem] = @[]
    for mitem in ed.modelItems:
      let sc = fuzzyScore(argQuery, mitem.display & " " & mitem.description)
      if sc > 0:
        var copyItem = mitem
        copyItem.score = sc
        matches.add(copyItem)
    matches.sort(proc(a, b: AutocompleteItem): int =
      let c = cmp(b.score, a.score)
      if c != 0: c else: cmp(a.display, b.display)
    )
    if matches.len > 0:
      ed.acKind = ackModelArg
      ed.acItems = matches[0 ..< min(24, matches.len)]
      ed.acTokenStart = 7
    return

  # 2. `@filepath` completion when current token starts with `@` at start-of-line or after whitespace/open-paren
  var atPos = -1
  for i in countdown(uptoCursor.high, 0):
    let ch = uptoCursor[i]
    if ch in {' ', '\t'}:
      break
    if ch == '@':
      if i == 0 or uptoCursor[i - 1] in {' ', '\t', '(', '[', '"', '\''}:
        atPos = i
      break

  if atPos >= 0:
    let rawQuery = uptoCursor[atPos + 1 .. ^1].strip(chars = {'"'}, leading = true, trailing = false)
    ed.ensureWorkspaceFilesCached()
    var matches: seq[AutocompleteItem] = @[]
    for item in ed.cachedFiles:
      let sc = fuzzyScore(rawQuery, item.relPath)
      if sc > 0:
        let needsQuotes = ' ' in item.relPath
        let formatted = if needsQuotes: "@\"" & item.relPath & "\""
                        elif item.isDir: "@" & item.relPath
                        else: "@" & item.relPath & " "
        matches.add(AutocompleteItem(
          display: "@" & item.relPath,
          insertText: formatted,
          description: (if item.isDir: "dir" else: "file"),
          isDirectory: item.isDir,
          score: sc
        ))
    matches.sort(proc(a, b: AutocompleteItem): int =
      let c = cmp(b.score, a.score)
      if c != 0: c else: cmp(a.display.len, b.display.len)
    )
    if matches.len > 0:
      ed.acKind = ackFile
      ed.acItems = matches[0 ..< min(24, matches.len)]
      ed.acTokenStart = atPos

proc applySelectedAutocomplete(ed: InputEditor): bool =
  ## Replace the active `/command` or `@file` token with the highlighted suggestion.
  if ed.acKind == ackNone or ed.acItems.len == 0:
    return false
  ed.saveUndoSnapshot()
  let chosen = ed.acItems[clamp(ed.acIndex, 0, ed.acItems.high)]
  let line = ed.lines[ed.cursorLine]
  let prefix = if ed.acTokenStart > 0: line[0 ..< ed.acTokenStart] else: ""
  let suffix = if ed.cursorCol < line.len: line[ed.cursorCol .. ^1] else: ""
  ed.lines[ed.cursorLine] = prefix & chosen.insertText & suffix
  ed.cursorCol = prefix.len + chosen.insertText.len
  if chosen.isDirectory:
    ed.refreshAutocomplete()
  else:
    ed.acKind = ackNone
    ed.acItems.setLen(0)
    ed.acMovedSelection = false
  true

# Text insertion & paste handling

proc insertTextAtCursor*(ed: InputEditor, text: string, recordUndo = true) =
  ## Insert single-line or multi-line UTF-8 text at the current cursor position.
  if text.len == 0:
    return
  if recordUndo:
    ed.saveUndoSnapshot()
  let norm = text.replace("\r\n", "\n").replace('\r', '\n')
  let curLine = ed.lines[ed.cursorLine]
  let before = if ed.cursorCol > 0: curLine[0 ..< ed.cursorCol] else: ""
  let after = if ed.cursorCol < curLine.len: curLine[ed.cursorCol .. ^1] else: ""

  if '\n' notin norm:
    ed.lines[ed.cursorLine] = before & norm & after
    ed.cursorCol = before.len + norm.len
  else:
    let parts = norm.split('\n')
    var newLines: seq[string] = @[]
    for i in 0 ..< ed.cursorLine:
      newLines.add(ed.lines[i])
    newLines.add(before & parts[0])
    for i in 1 ..< parts.high:
      newLines.add(parts[i])
    let lastPart = parts[^1]
    newLines.add(lastPart & after)
    for i in (ed.cursorLine + 1) ..< ed.lines.len:
      newLines.add(ed.lines[i])
    ed.lines = newLines
    ed.cursorLine += parts.high
    ed.cursorCol = lastPart.len
  ed.refreshAutocomplete()

proc pasteIntoEditor(ed: InputEditor, pasted: string) =
  ## Insert pasted text; collapse large multi-line pastes into an atomic `[paste #N +M lines]` marker.
  if pasted.len == 0:
    return
  let norm = pasted.replace("\r\n", "\n").replace('\r', '\n')
  let lineCount = norm.count('\n') + 1
  if lineCount >= PasteCollapseMinLines or norm.len >= PasteCollapseMinChars:
    ed.saveUndoSnapshot()
    inc ed.pasteCounter
    let pid = ed.pasteCounter
    ed.pastes[pid] = norm
    let marker = if lineCount >= PasteCollapseMinLines:
      "[paste #" & $pid & " +" & $lineCount & " lines]"
    else:
      "[paste #" & $pid & " " & $norm.len & " chars]"
    ed.insertTextAtCursor(marker, recordUndo = false)
  else:
    ed.insertTextAtCursor(norm, recordUndo = true)

proc openExternalEditor(ed: InputEditor): bool =
  ## Open `$VISUAL` / `$EDITOR` on the current prompt text (`Ctrl+G`).
  var editorCmd = getEnv("VISUAL").strip()
  if editorCmd.len == 0:
    editorCmd = getEnv("EDITOR").strip()
  if editorCmd.len == 0:
    editorCmd = when defined(windows): "notepad" else: "vi"

  var tmpPath = ""
  try:
    let (tmpFile, path) = createTempFile("niya-prompt-", ".md")
    tmpPath = path
    when not defined(windows):
      try:
        setFilePermissions(tmpPath, {fpUserRead, fpUserWrite})
      except CatchableError:
        discard
    try:
      tmpFile.write(ed.expandedText())
      tmpFile.flushFile()
    finally:
      tmpFile.close()

    disableBracketedPaste()
    var exitCode = -1
    try:
      if colorsActive():
        stdout.write("\x1b[?25h")
        stdout.flushFile()
      exitCode = execCmd(editorCmd & " " & quoteShell(tmpPath))
    finally:
      enableBracketedPaste()
    if exitCode == 0 and fileExists(tmpPath):
      let updated = readFile(tmpPath).strip(chars = {'\r', '\n'}, leading = false, trailing = true)
      ed.saveUndoSnapshot()
      ed.pastes.clear()
      ed.setText(updated)
      return true
  except CatchableError:
    discard
  finally:
    if tmpPath.len > 0:
      try: removeFile(tmpPath) except CatchableError: discard
  false

# Deterministic single-key dispatcher (directly unit-testable without a TTY!)

proc searchingHistory*(ed: InputEditor): bool =
  ed.historySearch.active

proc updateHistorySearch(ed: InputEditor) =
  let query = unicode.toLower(ed.historySearch.query)
  ed.historySearch.matches.setLen(0)
  ed.historySearch.position = 0
  for i in countdown(ed.history.high, 0):
    if query in unicode.toLower(ed.history[i].replace('\n', ' ')):
      ed.historySearch.matches.add(i)

proc handleHistorySearchKey(ed: InputEditor, ev: KeyEvent) =
  case ev.kind
  of kkEscape, kkCtrlC, kkCtrlG:
    ed.historySearch = HistorySearch()
  of kkEnter:
    if ed.historySearch.matches.len == 0: return
    let index = ed.historySearch.matches[ed.historySearch.position]
    ed.historySearch = HistorySearch()
    ed.saveUndoSnapshot()
    if ed.historyIndex == ed.history.len:
      ed.draftBeforeHistory = ed.expandedText()
    ed.historyIndex = index
    ed.pastes.clear()
    ed.setText(ed.history[index])
  of kkCtrlR, kkUp, kkCtrlP:
    ed.historySearch.position = min(ed.historySearch.position + 1, max(0, ed.historySearch.matches.high))
  of kkDown, kkCtrlN:
    ed.historySearch.position = max(0, ed.historySearch.position - 1)
  of kkChar, kkSpace, kkPaste:
    let text = if ev.text.len > 0: ev.text elif ev.ch != '\0': $ev.ch else: ""
    ed.historySearch.query.add(text.replace('\n', ' ').replace('\r', ' '))
    ed.updateHistorySearch()
  of kkBackspace:
    let query = ed.historySearch.query
    ed.historySearch.query.setLen(prevUtf8Index(query, query.len))
    ed.updateHistorySearch()
  of kkCtrlU:
    ed.historySearch.query.setLen(0)
    ed.updateHistorySearch()
  else: discard

proc handleKeyEvent*(ed: InputEditor, ev: KeyEvent, allowExternalEditor = false): Option[EditorOutcome] =
  ## Process one KeyEvent in the editor; return `some(EditorOutcome)` when submitting/cancelling/EOF, or `none` to continue editing.
  if ed.searchingHistory() and ev.kind != kkEof:
    ed.handleHistorySearchKey(ev)
    return none(EditorOutcome)
  case ev.kind
  of kkEof:
    return some(EditorOutcome(kind: eokEof))

  of kkCtrlR:
    ed.historySearch = HistorySearch(active: true)
    ed.acKind = ackNone
    ed.acItems.setLen(0)
    ed.updateHistorySearch()
    return none(EditorOutcome)

  of kkCtrlC:
    if ed.acKind != ackNone:
      ed.acKind = ackNone
      ed.acItems.setLen(0)
      return none(EditorOutcome)
    if ed.currentText().len > 0:
      ed.resetBuffer()
      return none(EditorOutcome)
    return some(EditorOutcome(kind: eokCancel))

  of kkCtrlD:
    if ed.currentText().len == 0:
      return some(EditorOutcome(kind: eokEof))
    let line = ed.lines[ed.cursorLine]
    if ed.cursorCol < line.len:
      ed.saveUndoSnapshot()
      let nxt = nextUtf8Index(line, ed.cursorCol)
      ed.lines[ed.cursorLine] = line[0 ..< ed.cursorCol] & line[nxt .. ^1]
      ed.refreshAutocomplete()
    elif ed.cursorLine < ed.lines.high:
      ed.saveUndoSnapshot()
      ed.lines[ed.cursorLine].add(ed.lines[ed.cursorLine + 1])
      ed.lines.delete(ed.cursorLine + 1)
      ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkEscape:
    if ed.acKind != ackNone:
      ed.acKind = ackNone
      ed.acItems.setLen(0)
      ed.acMovedSelection = false
    elif ed.shellPrefixLen() > 0:
      ed.resetBuffer()
    return none(EditorOutcome)

  of kkTab:
    if ed.acKind == ackNone:
      ed.refreshAutocomplete()
    if ed.acKind != ackNone and ed.acItems.len > 0:
      discard ed.applySelectedAutocomplete()
    return none(EditorOutcome)

  of kkShiftTab:
    if ed.acKind != ackNone and ed.acItems.len > 0:
      ed.acIndex = if ed.acIndex == 0: ed.acItems.high else: ed.acIndex - 1
      ed.acMovedSelection = true
    return none(EditorOutcome)

  of kkNewline, kkAltEnter:
    ed.insertTextAtCursor("\n")
    return none(EditorOutcome)

  of kkEnter:
    # Trailing backslash continuation (`\` + Enter inserts a newline)
    let curLine = ed.lines[ed.cursorLine]
    if ed.cursorCol == curLine.len and curLine.endsWith("\\"):
      ed.saveUndoSnapshot()
      ed.lines[ed.cursorLine] = curLine[0 ..< curLine.high]
      ed.cursorCol = ed.lines[ed.cursorLine].len
      ed.insertTextAtCursor("\n", recordUndo = false)
      return none(EditorOutcome)

    # If user navigated the autocomplete menu with arrows, Enter applies the highlighted item first
    if ed.acKind != ackNone and ed.acItems.len > 0 and ed.acMovedSelection:
      discard ed.applySelectedAutocomplete()
      return none(EditorOutcome)

    let full = ed.expandedText()
    if full.strip() in ["!", "!!"]:
      return none(EditorOutcome)
    ed.appendEditorHistory(full)
    ed.resetBuffer()
    return some(EditorOutcome(kind: eokSubmit, text: full, displayText: full))

  of kkUp, kkCtrlP:
    if ed.acKind != ackNone and ed.acItems.len > 0 and ev.kind == kkUp:
      ed.acIndex = if ed.acIndex == 0: ed.acItems.high else: ed.acIndex - 1
      ed.acMovedSelection = true
      return none(EditorOutcome)
    if ed.cursorLine > 0 and ev.kind == kkUp:
      let vis = colVisualOffset(ed.lines[ed.cursorLine], ed.cursorCol)
      dec ed.cursorLine
      ed.cursorCol = byteColForVisualOffset(ed.lines[ed.cursorLine], vis)
      ed.refreshAutocomplete()
      return none(EditorOutcome)
    if ed.history.len > 0 and ed.historyIndex > 0:
      if ed.historyIndex == ed.history.len:
        ed.draftBeforeHistory = ed.expandedText()
      dec ed.historyIndex
      ed.pastes.clear()
      ed.setText(ed.history[ed.historyIndex])
    return none(EditorOutcome)

  of kkDown, kkCtrlN:
    if ed.acKind != ackNone and ed.acItems.len > 0 and ev.kind == kkDown:
      ed.acIndex = (ed.acIndex + 1) mod ed.acItems.len
      ed.acMovedSelection = true
      return none(EditorOutcome)
    if ed.cursorLine < ed.lines.high and ev.kind == kkDown:
      let vis = colVisualOffset(ed.lines[ed.cursorLine], ed.cursorCol)
      inc ed.cursorLine
      ed.cursorCol = byteColForVisualOffset(ed.lines[ed.cursorLine], vis)
      ed.refreshAutocomplete()
      return none(EditorOutcome)
    if ed.historyIndex < ed.history.len:
      inc ed.historyIndex
      ed.pastes.clear()
      if ed.historyIndex == ed.history.len:
        ed.setText(ed.draftBeforeHistory)
      else:
        ed.setText(ed.history[ed.historyIndex])
    return none(EditorOutcome)

  of kkLeft:
    if ed.cursorCol > 0:
      let markerStart = findPasteMarkerEndingAt(ed.lines[ed.cursorLine], ed.cursorCol, ed.pastes)
      if markerStart >= 0:
        ed.cursorCol = markerStart
      else:
        ed.cursorCol = prevUtf8Index(ed.lines[ed.cursorLine], ed.cursorCol)
    elif ed.cursorLine > 0:
      dec ed.cursorLine
      ed.cursorCol = ed.lines[ed.cursorLine].len
    ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkRight:
    let line = ed.lines[ed.cursorLine]
    if ed.cursorCol < line.len:
      if line.continuesWith("[paste #", ed.cursorCol):
        let closeIdx = line.find(']', ed.cursorCol + 8)
        if closeIdx > ed.cursorCol and parsePasteMarkerId(line[ed.cursorCol .. closeIdx]) in ed.pastes:
          ed.cursorCol = closeIdx + 1
          ed.refreshAutocomplete()
          return none(EditorOutcome)
      ed.cursorCol = nextUtf8Index(line, ed.cursorCol)
    elif ed.cursorLine < ed.lines.high:
      inc ed.cursorLine
      ed.cursorCol = 0
    ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkWordLeft:
    if ed.cursorCol > 0:
      ed.cursorCol = stepWordLeft(ed.lines[ed.cursorLine], ed.cursorCol)
    elif ed.cursorLine > 0:
      dec ed.cursorLine
      ed.cursorCol = ed.lines[ed.cursorLine].len
    ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkWordRight:
    let line = ed.lines[ed.cursorLine]
    if ed.cursorCol < line.len:
      ed.cursorCol = stepWordRight(line, ed.cursorCol)
    elif ed.cursorLine < ed.lines.high:
      inc ed.cursorLine
      ed.cursorCol = 0
    ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkHome, kkCtrlA:
    ed.cursorCol = 0
    ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkEnd, kkCtrlE:
    ed.cursorCol = ed.lines[ed.cursorLine].len
    ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkBackspace:
    let line = ed.lines[ed.cursorLine]
    if ed.cursorCol > 0:
      ed.saveUndoSnapshot()
      let markerStart = findPasteMarkerEndingAt(line, ed.cursorCol, ed.pastes)
      let cutFrom = if markerStart >= 0: markerStart else: prevUtf8Index(line, ed.cursorCol)
      ed.lines[ed.cursorLine] = line[0 ..< cutFrom] & line[ed.cursorCol .. ^1]
      ed.cursorCol = cutFrom
      ed.refreshAutocomplete()
    elif ed.cursorLine > 0:
      ed.saveUndoSnapshot()
      let prevLen = ed.lines[ed.cursorLine - 1].len
      ed.lines[ed.cursorLine - 1].add(line)
      ed.lines.delete(ed.cursorLine)
      dec ed.cursorLine
      ed.cursorCol = prevLen
      ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkDelete:
    let line = ed.lines[ed.cursorLine]
    if ed.cursorCol < line.len:
      ed.saveUndoSnapshot()
      let nxt = nextUtf8Index(line, ed.cursorCol)
      ed.lines[ed.cursorLine] = line[0 ..< ed.cursorCol] & line[nxt .. ^1]
      ed.refreshAutocomplete()
    elif ed.cursorLine < ed.lines.high:
      ed.saveUndoSnapshot()
      ed.lines[ed.cursorLine].add(ed.lines[ed.cursorLine + 1])
      ed.lines.delete(ed.cursorLine + 1)
      ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkCtrlU:
    let line = ed.lines[ed.cursorLine]
    if ed.cursorCol > 0:
      ed.saveUndoSnapshot()
      ed.pushKill(line[0 ..< ed.cursorCol])
      ed.lines[ed.cursorLine] = line[ed.cursorCol .. ^1]
      ed.cursorCol = 0
      ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkCtrlK:
    let line = ed.lines[ed.cursorLine]
    if ed.cursorCol < line.len:
      ed.saveUndoSnapshot()
      ed.pushKill(line[ed.cursorCol .. ^1])
      ed.lines[ed.cursorLine] = line[0 ..< ed.cursorCol]
      ed.refreshAutocomplete()
    elif ed.cursorLine < ed.lines.high:
      ed.saveUndoSnapshot()
      ed.pushKill("\n")
      ed.lines[ed.cursorLine].add(ed.lines[ed.cursorLine + 1])
      ed.lines.delete(ed.cursorLine + 1)
      ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkCtrlW:
    let line = ed.lines[ed.cursorLine]
    if ed.cursorCol > 0:
      ed.saveUndoSnapshot()
      let target = stepWordLeft(line, ed.cursorCol)
      ed.pushKill(line[target ..< ed.cursorCol])
      ed.lines[ed.cursorLine] = line[0 ..< target] & line[ed.cursorCol .. ^1]
      ed.cursorCol = target
      ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkCtrlY:
    if ed.killRing.len > 0:
      ed.insertTextAtCursor(ed.killRing[^1])
    return none(EditorOutcome)

  of kkUndo:
    discard ed.undoLastEdit()
    ed.refreshAutocomplete()
    return none(EditorOutcome)

  of kkCtrlG:
    if allowExternalEditor:
      discard ed.openExternalEditor()
    return none(EditorOutcome)

  of kkCtrlL:
    if colorsActive() and isInteractiveTerminal():
      stdout.write("\x1b[2J\x1b[H")
      stdout.flushFile()
    return none(EditorOutcome)

  of kkPaste:
    ed.pasteIntoEditor(ev.text)
    return none(EditorOutcome)

  of kkSpace, kkChar:
    let ins = if ev.text.len > 0: ev.text elif ev.ch != '\0': $ev.ch else: ""
    if ins.len > 0:
      ed.insertTextAtCursor(ins)
    return none(EditorOutcome)

  else:
    return none(EditorOutcome)

# Visual layout & rendering of the TUI input box, cursor, status bar, and autocomplete popup

proc formatEditorLineWithCursor(line: string, cursorCol, width: int): tuple[rows: seq[string], caret: EditorCaret] =
  ## Wrap one logical input line into terminal-width visual rows, rendering an inverse-video cursor cell on the active row.
  result.caret.row = -1
  var curRow = ""
  var curW = 0
  var i = 0

  while i < line.len:
    let atCursor = (i == cursorCol)
    let sb = i
    var r: Rune
    fastRuneAt(line, i, r, doInc = true)
    let glyph = if r == Rune(ord('\t')): "  " else: line[sb ..< i]
    let rw = runeDisplayWidth(r)
    if curW + rw > width and curW > 0:
      result.rows.add(curRow)
      curRow = ""
      curW = 0
    if atCursor:
      result.caret = (result.rows.len, curW)
      if colorsActive():
        curRow.add("\x1b[7m" & glyph & "\x1b[27m")
      else:
        curRow.add("▏" & glyph)
    else:
      curRow.add(glyph)
    curW += rw

  if cursorCol == line.len:
    if curW + 1 > width and curW > 0:
      result.rows.add(curRow)
      curRow = ""
      curW = 0
    result.caret = (result.rows.len, curW)
    if colorsActive():
      curRow.add("\x1b[7m \x1b[27m")
    else:
      curRow.add("▏")

  result.rows.add(curRow)

proc shortenPathForStatus(p: string, maxCols = 28): string =
  let home = normalizedPath(getHomeDir())
  let norm = normalizedPath(p)
  var disp = if home.len > 0 and norm.startsWith(home):
    "~" & norm[home.len .. ^1]
  else:
    norm
  disp = disp.replace('\\', '/')
  if visibleWidth(disp) <= maxCols:
    return disp
  let parts = disp.split('/')
  if parts.len >= 2:
    let tail2 = "…/" & parts[^2] & "/" & parts[^1]
    if visibleWidth(tail2) <= maxCols:
      return tail2
  "…/" & extractFilename(norm)

proc formatCompactCount*(n: int): string =
  ## Format token counts compactly (`1.2k`, `45k`, `1.0M`).
  if n < 1000:
    $n
  elif n < 10_000:
    formatFloat(n.float / 1000.0, ffDecimal, 1) & "k"
  elif n < 1_000_000:
    $(n div 1000) & "k"
  else:
    formatFloat(n.float / 1_000_000.0, ffDecimal, 1) & "M"

proc wrapUserPrompt*(displayText: string, width: int): seq[string] =
  ## Indent each displayed row of the submitted message.
  for line in stripAnsi(displayText).replace("\r\n", "\n").split('\n'):
    result.add(wrapAnsiText(line, width, firstIndent = "  ", contIndent = "  "))

# Unified status line shared with Mote and Angus:
#   ▪ <mode> · <model>[:<effort>] · <cwd> (<branch>)    ctx N% · ↑in ↓out tok

proc statusJoin(parts: seq[string]): string =
  var kept: seq[string] = @[]
  for part in parts:
    if part.len > 0:
      kept.add(part)
  kept.join(styleHint(" · "))

proc statusModeStyled(modeLabel: string): string =
  let raw = modeLabel.strip().toLowerAscii()
  let mode = if raw.len > 0: raw else: "auto"
  let text = "▪ " & mode
  case mode
  of "plan": styleBold(styleTool(text))
  of "yolo": styleBold(styleWarning(text))
  else: styleBold(styleBrand(text))

proc statusCwdPart(cwd, branch: string, maxCols: int, withBranch: bool): string =
  if cwd.len == 0:
    return ""
  result = styleMuted(shortenPathForStatus(cwd, maxCols))
  if withBranch and branch.len > 0:
    result.add(" " & styleTool("(" & branch & ")"))

proc composeStatusLine(left, stats: string, cols: int): string =
  let lw = visibleWidth(left)
  let rw = visibleWidth(stats)
  if stats.len == 0:
    if lw <= cols:
      return left
    return truncateVisible(left, cols)
  if lw + 2 + rw <= cols:
    return left & spaces(cols - lw - rw) & stats
  ""

proc renderEditorFrame*(ed: InputEditor, status: EditorStatusInfo, termCols: int,
                        maxRows = high(int), caret: ptr EditorCaret = nil): seq[string] =
  ## Render the dock with working status above the input and usage in the footer.
  let cols = clamp(termCols, 20, 300)
  let searching = ed.searchingHistory()
  let shellPrefix = if searching: 0 else: ed.shellPrefixLen()
  # Reserve the input and footer, then budget the optional mode and status rows.
  var spareRows = max(0, maxRows - 2)
  let showMode = (searching or shellPrefix > 0) and spareRows > 0
  spareRows -= int(showMode)
  let showWorking = status.workingStatus.len > 0 and spareRows > 0
  spareRows -= int(showWorking)
  let showMatch = searching and spareRows > 0
  spareRows -= int(showMatch)
  let attachmentRows = min(status.attachmentRows.len, spareRows)
  spareRows -= attachmentRows
  for i in 0 ..< attachmentRows:
    result.add(truncateVisible(status.attachmentRows[i], cols))
  let queueRows = min(status.queuedMessages.len, min(5, spareRows div 3))
  let totalSuggestions = if ed.acKind != ackNone: ed.acItems.len else: 0
  let menuRows = min(totalSuggestions, min(AutocompleteMaxVisible + 1, (spareRows - queueRows + 1) div 2))
  let inputRows = spareRows + 1 - queueRows - menuRows

  for i in 0 ..< queueRows:
    if i == queueRows - 1 and queueRows < status.queuedMessages.len:
      let summary = "  ▸ +" & $(status.queuedMessages.len - i) & " queued messages"
      result.add(styleBrand(truncateVisible(summary, cols)))
    else:
      let rawItem = status.queuedMessages[i]
      let lineCount = rawItem.count('\n') + 1
      let firstLine = rawItem.splitLines()[0].strip()
      let extraTag = if lineCount > 1: " (+" & $(lineCount - 1) & " lines)" else: ""
      let hintFull = if i == 0 and status.hasFollowUpQueued: "  (Alt+M to send immediately)" else: ""
      let hintShort = if i == 0 and status.hasFollowUpQueued: "  (Alt+M)" else: ""
      let basePrefix = "  " & styleBrand("▸ Queued: ")
      let avail = max(8, cols - 12)
      let previewText = firstLine & extraTag
      let rowHint =
        if hintFull.len > 0 and visibleWidth(previewText) + hintFull.len <= avail: hintFull
        elif hintShort.len > 0 and visibleWidth(previewText) + hintShort.len <= avail: hintShort
        else: ""
      let maxPreview = max(4, avail - rowHint.len)
      result.add(basePrefix & styleMuted(truncateVisible(previewText, maxPreview)) & styleHint(rowHint))

  # Suggestions grow upward so opening the menu keeps the input and footer in place.
  if menuRows > 0:
    let showCount = menuRows > 1 and (totalSuggestions > menuRows or menuRows > AutocompleteMaxVisible)
    let shown = menuRows - int(showCount)
    var startIdx = 0
    if ed.acIndex >= shown:
      startIdx = ed.acIndex - shown + 1

    var primaryWidth = 16
    for i in startIdx ..< startIdx + shown:
      primaryWidth = clamp(max(primaryWidth, visibleWidth(ed.acItems[i].display) + 2), 16, 36)
    primaryWidth = min(primaryWidth, cols - 4)

    for i in startIdx ..< startIdx + shown:
      let item = ed.acItems[i]
      let selected = (i == ed.acIndex)
      let marker = if selected: styleBrand("  ▸ ") else: "    "
      let col1Raw = padRightVisible(truncateVisible(item.display, primaryWidth - 1), primaryWidth)
      let col1 = if selected: styleBold(styleBrand(col1Raw)) else: col1Raw
      let descAvail = cols - 4 - primaryWidth
      let desc = if item.description.len > 0: styleMuted(truncateVisible(item.description, descAvail)) else: ""
      let row = marker & col1 & desc
      result.add(if selected: selectedRow(row, cols) else: row)

    if showCount:
      let hint = "    (" & $(ed.acIndex + 1) & "/" & $totalSuggestions & " — ↑/↓ select, Tab complete, Esc close)"
      result.add(styleHint(truncateVisible(hint, cols)))

  if showWorking:
    result.add(truncateVisible("  " & status.workingStatus, cols))
  if showMatch:
    let search = ed.historySearch
    if search.matches.len == 0:
      result.add(styleMuted("  No matching history"))
    else:
      let hit = ed.history[search.matches[search.position]].replace('\n', ' ')
      let index = $(search.position + 1) & "/" & $search.matches.len
      result.add(styleMuted(fitScreenRow("  " & index & "  " & stripAnsi(hit), cols)))
  if showMode:
    let label = if searching: styleSpecial("  History search")
                elif shellPrefix == 2: styleTool("  Bash · Local only")
                else: styleTool("  Bash")
    result.add(fitScreenRow(label, cols))

  let prefixFirst = if searching: styleSpecial("? ")
    elif shellPrefix > 0: styleTool("$ ") else: "  "
  let prefixCont = if shellPrefix > 0: styleTool("· ") else: "  "
  let contentWidth = max(10, cols - 3)

  let inputStart = result.len
  let inputLines = if searching: @[ed.historySearch.query] else: ed.lines
  let isEmpty = inputLines.len == 1 and inputLines[0].len == 0
  if isEmpty:
    if not caret.isNil: caret[] = (result.len, 2)
    let hintStr = if searching:
      "Type to filter · Ctrl+R older · Enter recall · Esc cancel"
    elif status.workingStatus.len > 0:
      when defined(windows): "Type to steer · Ctrl+Q queues follow-up"
      else: "Type to steer · Alt+Enter queues follow-up"
    else:
      "Ask anything · / commands · @file · !shell · Ctrl+J newline"
    let placeholder = styleHint(hintStr)
    let clippedHint = truncateVisible(placeholder, max(8, contentWidth - 2))
    let cursorBlock = if colorsActive(): "\x1b[7m \x1b[27m" else: "▏"
    result.add(userBarRow(prefixFirst & cursorBlock & " " & clippedHint, termCols))
  else:
    var wrappedInput: seq[string] = @[]
    var cursor: EditorCaret
    for lineIdx, line in inputLines.pairs:
      let col = if searching: line.len elif lineIdx == ed.cursorLine: ed.cursorCol else: -1
      let (wrapped, lineCaret) = formatEditorLineWithCursor(line, col, contentWidth)
      if lineCaret.row >= 0:
        cursor = (wrappedInput.len + lineCaret.row, lineCaret.col)
      for wIdx, wLine in wrapped.pairs:
        let pfx = if lineIdx == 0 and wIdx == 0: prefixFirst else: prefixCont
        wrappedInput.add(pfx & wLine)

    # Only the visible rows can be erased on the next redraw.
    let firstRow = max(0, cursor.row - inputRows + 1)
    if not caret.isNil:
      caret[] = (result.len + cursor.row - firstRow, cursor.col + 2)
    for i in firstRow ..< min(wrappedInput.len, firstRow + inputRows):
      result.add(userBarRow(wrappedInput[i], termCols))

  # Add breathing room only when both rows fit alongside the visible draft.
  if result.len - inputStart + 2 <= inputRows:
    let padding = userBarRow("", termCols)
    result.insert(padding, inputStart)
    result.add(padding)
    if not caret.isNil: inc caret[].row

  # Unified status line shared with Mote and Angus:
  # Left:  ▪ <mode> · <model>[:<effort>] · <cwd> (<branch>) [status badges]
  # Right: ctx N% · ↑in ↓out tok (no cost)
  let modeLabel = if status.modeLabel.len > 0: status.modeLabel else: "auto"
  let modeStyled = statusModeStyled(modeLabel)
  let modelDisp = if status.modelLabel.len > 0:
    (if status.thinkingLabel.len > 0 and status.thinkingLabel != "off":
      status.modelLabel & ":" & status.thinkingLabel
    else:
      status.modelLabel)
  else:
    ""
  let modelStyled = if modelDisp.len > 0: styleText(modelDisp) else: ""
  let cwdFull = statusCwdPart(status.cwd, status.gitBranch, 28, true)
  let cwdShort = statusCwdPart(status.cwd, status.gitBranch, 16, false)
  var extraParts: seq[string] = @[]
  if status.goalActive:
    let maxC = if status.goalMaxCycles > 0: status.goalMaxCycles else: 8
    extraParts.add(styleTool("goal " & $status.goalCyclesDone & "/" & $maxC))
  if status.runningShellTasks > 0:
    extraParts.add(styleTool($status.runningShellTasks & " bg"))
  if status.waitingSubagents > 0:
    extraParts.add(styleWarning($status.waitingSubagents & " agent?"))
  elif status.runningSubagents > 0:
    extraParts.add(styleTool($status.runningSubagents & " sub"))
  if status.sessionName.len > 0:
    extraParts.add(styleMuted(truncateVisible(status.sessionName, 18)))

  var fullParts: seq[string] = @[modeStyled, modelStyled]
  if cwdFull.len > 0:
    fullParts.add(cwdFull)
  for extra in extraParts:
    fullParts.add(extra)
  var compactParts: seq[string] = @[modeStyled, modelStyled]
  if cwdShort.len > 0:
    compactParts.add(cwdShort)
  for extra in extraParts:
    compactParts.add(extra)
  let leftFull = statusJoin(fullParts)
  let leftCompact = statusJoin(compactParts)
  let leftMin = statusJoin(@[modeStyled, modelStyled])

  var ctxPart = ""
  if status.contextWindow > 0 or status.contextPct > 0:
    let ctxText = "ctx " & $status.contextPct & "%"
    if status.contextPct >= 90:
      ctxPart = styleError(ctxText)
    elif status.contextPct >= 70:
      ctxPart = styleWarning(ctxText)
    else:
      ctxPart = styleMuted(ctxText)
  var tokPart = ""
  if status.inputTokens > 0 or status.outputTokens > 0:
    tokPart = styleMuted("↑" & formatCompactCount(status.inputTokens) &
      " ↓" & formatCompactCount(status.outputTokens) & " tok")
  let statsFull = statusJoin(@[ctxPart, tokPart])
  let statsShort = if ctxPart.len > 0: ctxPart else: tokPart

  var footerLine = composeStatusLine(leftFull, statsFull, cols)
  if footerLine.len == 0:
    footerLine = composeStatusLine(leftCompact, statsFull, cols)
  if footerLine.len == 0:
    footerLine = composeStatusLine(leftMin, statsFull, cols)
  if footerLine.len == 0:
    footerLine = composeStatusLine(leftMin, statsShort, cols)
  if footerLine.len == 0:
    footerLine = truncateVisible(leftMin, cols)
  result.add(footerLine)

# Interactive prompt read loop

proc readPromptInteractive*(ed: InputEditor, status: EditorStatusInfo): EditorOutcome =
  ## Run the live TUI editor loop on TTY, or read from stdin line-by-line when non-interactive.
  let interactive = isInteractiveTerminal()
  if not interactive or not supportsAnsiOutput():
    if interactive:
      stdout.write("niya> ")
      stdout.flushFile()
    var line = ""
    if not readTerminalLine(line):
      return EditorOutcome(kind: eokEof)
    var lines = @[line]
    while lines[^1].endsWith("\\"):
      lines[^1] = lines[^1][0 ..< lines[^1].high]
      var nxt = ""
      if not readTerminalLine(nxt):
        break
      lines.add(nxt)
    let joined = lines.join("\n")
    return EditorOutcome(kind: eokSubmit, text: joined, displayText: joined)

  var renderedCount = 0
  stdout.write("\n")
  enterRawTerminalMode()
  defer: exitRawTerminalMode()

  while true:
    let (cols, rows) = terminalSize()
    let frame = renderEditorFrame(ed, status, cols - 1, rows - 1)

    beginSyncOutput()
    clearRenderedLines(renderedCount)
    for line in frame:
      stdout.write(fitScreenRow(line, cols - 1) & "\n")
    renderedCount = frame.len
    endSyncOutput()

    let ev = readRawKey()
    if ev.kind == kkCtrlL:
      continue
    if ev.kind == kkCtrlG and not ed.searchingHistory():
      exitRawTerminalMode()
      try:
        discard ed.handleKeyEvent(ev, allowExternalEditor = true)
      finally:
        enterRawTerminalMode()
      continue
    let outcomeOpt = ed.handleKeyEvent(ev)
    if outcomeOpt.isSome:
      let outcome = outcomeOpt.get
      beginSyncOutput()
      clearRenderedLines(renderedCount)
      renderedCount = 0
      if outcome.kind == eokSubmit and outcome.displayText.strip().len > 0 and shellPrefixLen(outcome.text) == 0:
        for line in wrapUserPrompt(outcome.displayText, cols - 1):
          stdout.writeLine(userBarRow(line, cols - 1))
      endSyncOutput()
      return outcome
