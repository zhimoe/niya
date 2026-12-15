# Clickable workspace file references and the read-only in-TUI file preview pane.

import std/[options, os, strutils]
import ./[terminal_io, utf8]

const
  MaxPreviewBytes* = 512 * 1024
  MaxPreviewLines* = 5000
  MinSplitPreviewCols* = 100

type
  FileLinkTarget* = object
    raw*: string       # Original text token, including an optional :line suffix.
    pathText*: string  # Path portion without the line suffix.
    absPath*: string
    line*: int         # 1-based line number, or 0 when absent.
    col*: int          # 1-based column number, or 0 when absent.

  FilePreviewState* = ref object
    open*: bool
    target*: FileLinkTarget
    display*: string
    lines*: seq[string]
    error*: string
    truncated*: bool
    scroll*: int
    centerPending*: bool
    visibleRows*: int

proc newFilePreviewState*(): FilePreviewState =
  FilePreviewState()

proc closePreview*(state: FilePreviewState) =
  if state.isNil:
    return
  state.open = false
  state.lines.setLen(0)
  state.error.setLen(0)
  state.truncated = false
  state.scroll = 0
  state.centerPending = false
  state.visibleRows = 0

proc rejectReferenceChars(text: string): bool =
  for ch in text:
    let code = ord(ch)
    if code < 32 or code == 127 or ch in {' ', '\t', '\r', '\n', '"', '\'', '`', '<', '>', '|', '*', '?'}:
      return true
  false

proc parseLineSuffix(text: string): tuple[pathText: string, line, col: int] =
  ## Split a trailing :line or :line:col suffix without stripping a Windows drive colon.
  result.pathText = text
  var numbers: seq[int] = @[]
  while numbers.len < 2:
    let colon = result.pathText.rfind(':')
    if colon <= 0:
      break
    if colon == 1 and result.pathText[0] in {'A'..'Z', 'a'..'z'}:
      break
    let tail = result.pathText[colon + 1 .. ^1]
    if tail.len == 0 or tail.len > 7 or not tail.allCharsInSet({'0'..'9'}):
      break
    var value = 0
    try:
      value = parseInt(tail)
    except ValueError:
      break
    if value <= 0:
      break
    numbers.insert(value, 0)
    result.pathText = result.pathText[0 ..< colon]
  if numbers.len == 2:
    result.line = numbers[0]
    result.col = numbers[1]
  elif numbers.len == 1:
    result.line = numbers[0]

proc resolveReferencePath*(pathText: string; cwd = ""): string =
  var path = pathText
  if path == "~":
    path = getHomeDir()
  elif path.startsWith("~/") or path.startsWith("~\\"):
    path = getHomeDir() / path[2 .. ^1]
  let base = if cwd.len > 0: cwd else: getCurrentDir()
  if isAbsolute(path):
    normalizedPath(path)
  else:
    normalizedPath(base / path)

proc percentEncodePath(path: string): string =
  const safeChars = {'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~', '/', ':'}
  for ch in path:
    if ch in safeChars:
      result.add(ch)
    else:
      result.add('%')
      result.add(toHex(ord(ch), 2))

proc percentDecodePath(text: string): string =
  var i = 0
  while i < text.len:
    if text[i] == '%' and i + 2 < text.len:
      let hi = text[i + 1]
      let lo = text[i + 2]
      if hi in HexDigits and lo in HexDigits:
        var value = 0
        for digit in [hi, lo]:
          value = value * 16
          if digit in {'0'..'9'}:
            value += ord(digit) - ord('0')
          elif digit in {'a'..'f'}:
            value += ord(digit) - ord('a') + 10
          else:
            value += ord(digit) - ord('A') + 10
        result.add(char(value))
        i += 3
        continue
    result.add(text[i])
    inc i

proc fileUrlFor*(target: FileLinkTarget): string =
  if target.absPath.len == 0:
    return ""
  var path = target.absPath.replace('\\', '/')
  when defined(windows):
    if path.len >= 2 and path[1] == ':' and not path.startsWith("/"):
      path = "/" & path
  if not path.startsWith("/"):
    path = "/" & path
  result = "file://" & percentEncodePath(path)
  if target.line > 0:
    result.add("#L" & $target.line)
    if target.col > 0:
      result.add("," & $target.col)

proc parseFileUrl*(url: string): Option[FileLinkTarget] =
  if not url.startsWith("file://"):
    return none(FileLinkTarget)
  var rest = url[7 .. ^1]
  if rest.startsWith("localhost/"):
    rest = rest[9 .. ^1]
  var line = 0
  var col = 0
  let hashPos = rest.find('#')
  if hashPos >= 0:
    let fragment = rest[hashPos + 1 .. ^1]
    rest = rest[0 ..< hashPos]
    if fragment.len >= 2 and fragment[0] in {'L', 'l'}:
      let parts = fragment[1 .. ^1].split(',')
      if parts.len in 1 .. 2 and parts[0].len > 0 and parts[0].allCharsInSet({'0'..'9'}):
        try:
          line = parseInt(parts[0])
        except ValueError:
          line = 0
        if parts.len == 2 and parts[1].len > 0 and parts[1].allCharsInSet({'0'..'9'}):
          try:
            col = parseInt(parts[1])
          except ValueError:
            col = 0
  if '?' in rest:
    rest = rest[0 ..< rest.find('?')]
  var decoded = percentDecodePath(rest)
  when defined(windows):
    if decoded.len >= 3 and decoded[0] == '/' and decoded[1] in {'A'..'Z', 'a'..'z'} and
        decoded[2] == ':':
      decoded = decoded[1 .. ^1]
  if decoded.len == 0 or '\0' in decoded or not isAbsolute(decoded):
    return none(FileLinkTarget)
  some(FileLinkTarget(raw: "", pathText: decoded, absPath: normalizedPath(decoded),
    line: line, col: col))

proc looksLikeFilePath(pathText: string, line: int, cwd: string): bool =
  if pathText.len == 0 or pathText.len > 4096 or pathText in [".", ".."]:
    return false
  if pathText.startsWith("-") or rejectReferenceChars(pathText):
    return false
  if "://" in pathText:
    return false
  let isDrive = pathText.len >= 3 and pathText[0] in {'A'..'Z', 'a'..'z'} and
    pathText[1] == ':' and pathText[2] in {'/', '\\'}
  if ':' in pathText and not isDrive:
    return false
  let absPath = resolveReferencePath(pathText, cwd)
  if fileExists(absPath):
    return true
  if dirExists(absPath):
    return false
  let isAbs = isAbsolute(pathText) or pathText.startsWith("/") or
    pathText.startsWith("\\") or isDrive
  let isHome = pathText == "~" or pathText.startsWith("~/") or pathText.startsWith("~\\")
  let hasSep = '/' in pathText or '\\' in pathText
  if not (isAbs or isHome or hasSep):
    return false
  if line > 0:
    return true
  let base = pathText.split({'/', '\\'})[^1]
  base.len > 0 and base != "." and base != ".." and '.' in base and not base.endsWith(".")

proc displayLabel*(target: FileLinkTarget, cwd = ""): string =
  if target.raw.len > 0:
    return target.raw
  var path = target.pathText
  if path.len == 0:
    path = target.absPath
  let base = if cwd.len > 0: cwd else: getCurrentDir()
  if isAbsolute(target.absPath):
    let rel = relativePath(target.absPath, base)
    if rel.len > 0 and rel != "." and not rel.startsWith("..") and not isAbsolute(rel):
      path = rel
  if target.line > 0:
    path.add(":" & $target.line)
    if target.col > 0:
      path.add(":" & $target.col)
  path

proc parseFileReference*(raw: string; cwd = ""): Option[FileLinkTarget] =
  let text = raw.strip()
  if text.len == 0 or text.len > 4096:
    return none(FileLinkTarget)
  if text.startsWith("file://"):
    let parsed = parseFileUrl(text)
    if parsed.isSome:
      var target = parsed.get
      target.raw = displayLabel(target, cwd)
      return some(target)
    return none(FileLinkTarget)
  if rejectReferenceChars(text):
    return none(FileLinkTarget)
  let parsed = parseLineSuffix(text)
  if not looksLikeFilePath(parsed.pathText, parsed.line, cwd):
    return none(FileLinkTarget)
  let absPath = resolveReferencePath(parsed.pathText, cwd)
  some(FileLinkTarget(raw: text, pathText: parsed.pathText, absPath: absPath,
    line: parsed.line, col: parsed.col))

proc styleFileLink*(url, label: string): string =
  ## Emit an OSC 8 file link even when colors are disabled so TUI hit-testing still works.
  if url.len == 0:
    return label
  for ch in url:
    if ord(ch) < 32 or ord(ch) == 127:
      return label
  let shown = if colorsActive(): styleUnderline(styleLink(label)) else: label
  "\x1b]8;;" & url & "\x07" & shown & "\x1b]8;;\x07"

proc sanitizePreviewLine(line: string): string =
  let cleaned = stripAnsi(replaceInvalidUtf8(line))
  result = newStringOfCap(min(cleaned.len, 8192))
  var i = 0
  while i < cleaned.len:
    let ch = cleaned[i]
    if ch == '\t':
      result.add("  ")
      inc i
    elif ord(ch) < 32 or ord(ch) == 127:
      result.add(' ')
      inc i
    elif ch == '\xC2' and i + 1 < cleaned.len and ord(cleaned[i + 1]) in 0x80 .. 0x9F:
      result.add(' ')
      i += 2
    else:
      result.add(ch)
      inc i
  if result.len > 8192:
    result = result[0 ..< utf8BoundaryBefore(result, 8192)]

proc loadPreview*(state: FilePreviewState, target: FileLinkTarget, cwd = "") =
  if state.isNil:
    return
  state.open = true
  state.target = target
  state.display = displayLabel(target, cwd)
  state.lines.setLen(0)
  state.error.setLen(0)
  state.truncated = false
  state.scroll = 0
  state.centerPending = target.line > 0
  state.visibleRows = 0
  if target.absPath.len == 0:
    state.error = "Invalid file path"
    return
  if not fileExists(target.absPath):
    if dirExists(target.absPath):
      state.error = "Directory preview is not supported"
    else:
      state.error = "File not found"
    return
  var file: File
  if not open(file, target.absPath, fmRead):
    state.error = "Could not open file"
    return
  defer:
    try:
      close(file)
    except IOError:
      discard
  var data = ""
  try:
    let size = getFileSize(target.absPath)
    let limit = max(0, min(size, MaxPreviewBytes))
    if limit > 0:
      data = newString(limit)
      var total = 0
      while total < limit:
        let readNow = readBuffer(file, addr data[total], limit - total)
        if readNow <= 0:
          break
        total += readNow
      if total < data.len:
        data.setLen(total)
      if size > MaxPreviewBytes:
        state.truncated = true
  except IOError:
    state.error = "Could not read file"
    return
  if data.len == 0:
    return
  for i in 0 ..< min(data.len, 8192):
    if data[i] == '\0':
      state.error = "Binary file not shown"
      return
  var text = replaceInvalidUtf8(data)
  if text.startsWith("\xEF\xBB\xBF"):
    text = text[3 .. ^1]
  text = text.replace("\r\n", "\n").replace('\r', '\n')
  var rawLines = text.split('\n')
  if text.endsWith("\n") and rawLines.len > 0 and rawLines[^1].len == 0:
    rawLines.setLen(rawLines.len - 1)
  if rawLines.len > MaxPreviewLines:
    rawLines.setLen(MaxPreviewLines)
    state.truncated = true
  state.lines = newSeqOfCap[string](rawLines.len)
  for line in rawLines:
    state.lines.add(sanitizePreviewLine(line))

proc openPreviewUrl*(state: FilePreviewState; url: string; cwd = ""): bool =
  let parsed = parseFileUrl(url)
  if parsed.isNone:
    return false
  loadPreview(state, parsed.get, cwd)
  true

proc openPreviewReference*(state: FilePreviewState; raw: string; cwd = ""): bool =
  let parsed = parseFileReference(raw, cwd)
  if parsed.isNone:
    return false
  loadPreview(state, parsed.get, cwd)
  true

proc previewContentRows(rows: int, truncated: bool): int =
  max(0, rows - 2 - (if truncated: 1 else: 0))

proc renderPreviewPane*(state: FilePreviewState, width, rows: int): seq[string] =
  ## Render the read-only right pane: header (row 0), rule (row 1), then source lines.
  if state.isNil or width <= 0 or rows <= 0:
    return @[]
  result = newSeq[string](rows)
  let title = if state.display.len > 0: state.display else: "file"
  let back = "← back"
  if width <= visibleWidth(back) + 2:
    result[0] = fitScreenRow(" " & styleBold(styleBrand(back)), width)
  else:
    let hint = if width >= 36: "Esc" else: ""
    let reserved = 1 + visibleWidth(back) + 2 + (if hint.len > 0: visibleWidth(hint) + 3 else: 0)
    let shownTitle = truncateVisible(title, max(1, width - reserved), "…")
    var header = " " & styleBold(styleBrand(back)) & "  " & styleBold(styleText(shownTitle))
    if hint.len > 0:
      let gap = width - visibleWidth(header) - visibleWidth(hint) - 1
      if gap > 0:
        header.add(spaces(gap) & styleHint(hint))
    result[0] = fitScreenRow(header, width)
  if rows > 1:
    result[1] = fitScreenRow(styleBorder("─".repeat(width)), width)
  if rows <= 2:
    state.visibleRows = 0
    return
  let contentRows = previewContentRows(rows, state.truncated)
  state.visibleRows = max(0, contentRows)
  var contentStart = 2
  if state.error.len > 0:
    if contentRows > 0:
      result[contentStart] = fitScreenRow("  " & styleError("✗ " &
        truncateVisible(state.error, max(1, width - 4), "…")), width)
    return
  if state.lines.len == 0:
    if contentRows > 0:
      result[contentStart] = fitScreenRow("  " & styleMuted("(empty file)"), width)
    return
  if contentRows <= 0:
    return
  let maxScroll = max(0, state.lines.len - contentRows)
  if state.centerPending:
    if state.target.line > 0:
      let targetIndex = clamp(state.target.line - 1, 0, state.lines.high)
      let lead = max(2, contentRows div 3)
      state.scroll = clamp(targetIndex - lead, 0, maxScroll)
    else:
      state.scroll = 0
    state.centerPending = false
  state.scroll = clamp(state.scroll, 0, maxScroll)
  let lineNoWidth = max(3, ($state.lines.len).len)
  let visibleEnd = min(state.lines.len, state.scroll + contentRows)
  var row = contentStart
  for idx in state.scroll ..< visibleEnd:
    let lineNo = idx + 1
    let isTarget = state.target.line > 0 and lineNo == state.target.line
    let numberText = align($lineNo, lineNoWidth)
    let marker = if isTarget: styleBrand("▎") else: " "
    var line = " " & styleMuted(numberText) & " " & marker & " " & state.lines[idx]
    if isTarget:
      result[row] = userBarRow(line, width)
    else:
      result[row] = fitScreenRow(line, width)
    inc row
  if state.truncated and rows > 2:
    result[rows - 1] = fitScreenRow(" " & styleHint("… preview truncated"), width)

proc maxPreviewScroll(state: FilePreviewState): int =
  max(0, state.lines.len - max(1, state.visibleRows))

proc scrollPreview*(state: FilePreviewState, delta: int): bool =
  ## Positive delta moves toward the end of the file; negative moves toward the start.
  if state.isNil or not state.open or state.error.len > 0 or state.lines.len == 0 or delta == 0:
    return false
  let next = clamp(state.scroll + delta, 0, maxPreviewScroll(state))
  if next == state.scroll:
    return false
  state.scroll = next
  state.centerPending = false
  true

proc scrollPreviewToTop*(state: FilePreviewState): bool =
  if state.isNil or not state.open:
    return false
  if state.scroll == 0:
    return false
  state.scroll = 0
  state.centerPending = false
  true

proc scrollPreviewToBottom*(state: FilePreviewState): bool =
  if state.isNil or not state.open or state.error.len > 0 or state.lines.len == 0:
    return false
  let target = maxPreviewScroll(state)
  if state.scroll == target:
    return false
  state.scroll = target
  state.centerPending = false
  true
