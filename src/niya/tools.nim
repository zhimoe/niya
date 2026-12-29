# Built-in coding agent tools (read, write, edit, bash, powershell, grep, find, ls, ask_question, tool_search).

import std/[algorithm, atomics, base64, httpclient, json, locks, options, os, sets, strtabs, strutils, tables, tempfiles, times, uri]
when not defined(windows):
  import std/monotimes
import ./[types, config, trust, provider, utf8, redaction, taint, process_io, shell_tasks, browser, sha256, memory, session]
import ./network_policy
export network_policy, process_io

const
  DefaultMaxLines* = 2000
  DefaultMaxBytes* = 50 * 1024
  ShellSpillHeadBytes* = 4 * 1024
  ShellSpillTailBytes* = 12 * 1024
  DefaultSpillHeadBytes* = 12 * 1024
  DefaultSpillTailBytes* = 4 * 1024
  GrepMaxLineChars* = 500
  MaxSafeHttpRedirects* = 5
  BuiltInToolOrder* = [
    "read", "bash", "powershell", "edit", "write",
    "apply_patch", "delete_file", "move_file",
    "grep", "find", "ls", "git_status", "git_diff", "git_log",
    "web_fetch", "web_search", "memory", "search_sessions",
    "ask_question", "tool_search"
  ]

type
  FileStateEntry* = object
    mtime*: Time
    size*: BiggestInt
    contentHash*: string
    isPartial*: bool

  FileStateCacheObj = object
    lock: Lock
    lockInit: bool
    entries: Table[string, FileStateEntry]

  FileStateCache* = ref FileStateCacheObj

  ToolContext* = ref object
    cwd*: string
    agentDir*: string
    sessionsRoot*: string
    settings*: NiyaSettings
    security*: SecurityPolicy
    fileStateCache*: FileStateCache
    askQuestion*: AskQuestionCallback
    abort*: AbortFlag
    sessionId*: string
    modelId*: string
    onOutput*: proc(delta: string) {.closure.}
    shellTasks*: ShellTaskManager
    mcpRefresh*: proc() {.closure.}
    mcpEnsureLazyConnected*: proc() {.closure.}
    mcpIsLazyDirectTool*: proc(name: string): bool {.closure.}
    subagentTool*: proc(name: string, args: JsonNode): ToolOutput {.closure.}

  ToolExecuteProc* = proc(args: JsonNode, ctx: ToolContext): ToolOutput {.closure.}

  AgentTool* = object
    name*: string
    description*: string
    snippet*: string
    guidelines*: seq[string]
    parameters*: JsonNode
    exposure*: ToolExposure
    readOnly*: bool
    namespace*: string
    execute*: ToolExecuteProc

  ToolRegistry* = ref object
    tools*: OrderedTable[string, AgentTool]
    activeNames*: HashSet[string]
    discoverableNames*: HashSet[string]
    toolOrder*: seq[string]
    basePromptTools*: seq[string]

  EditBlock = object
    oldText: string
    newText: string

  MatchedSpan = object
    startIdx: int
    endIdx: int
    newText: string

# Truncation & temp-file spill helpers

proc truncateHead*(text: string, maxLines = DefaultMaxLines, maxBytes = DefaultMaxBytes): tuple[
  content: string, truncated: bool, shownLines: int, totalLines: int, totalBytes: int
] =
  ## Keep leading lines up to maxLines and maxBytes, matching Pi's read/grep/find/ls truncation.
  let totalBytes = text.len
  if totalBytes == 0:
    return ("", false, 0, 0, 0)
  let lines = text.split('\n')
  let totalLines = lines.len
  if totalLines <= maxLines and totalBytes <= maxBytes:
    return (text, false, totalLines, totalLines, totalBytes)

  var outLines: seq[string] = @[]
  var usedBytes = 0
  for i, line in lines.pairs:
    if i >= maxLines:
      break
    let addBytes = line.len + (if outLines.len > 0: 1 else: 0)
    if usedBytes + addBytes > maxBytes:
      if outLines.len == 0:
        let sliceLen = utf8BoundaryBefore(line, maxBytes)
        outLines.add(line[0 ..< sliceLen])
      break
    outLines.add(line)
    usedBytes += addBytes

  (outLines.join("\n"), true, outLines.len, totalLines, totalBytes)

proc countLogicalLines(s: string): int =
  if s.len == 0:
    return 0
  result = s.count('\n')
  if s[^1] != '\n':
    inc result

proc truncateHeadTail*(text: string, headBytes = ShellSpillHeadBytes,
                       tailBytes = ShellSpillTailBytes): tuple[
  content: string, truncated: bool, shownLines: int, totalLines: int,
  omittedLines: int, omittedBytes: int, totalBytes: int
] =
  ## Keep the first headBytes and last tailBytes cut at UTF-8 and line boundaries,
  ## inserting an omission marker in between.
  let totalBytes = text.len
  if totalBytes == 0:
    return ("", false, 0, 0, 0, 0, 0)
  let totalLines = countLogicalLines(text)
  let budget = max(0, headBytes) + max(0, tailBytes)
  if totalBytes <= budget:
    return (text, false, totalLines, totalLines, 0, 0, totalBytes)

  var h = if headBytes > 0: utf8BoundaryBefore(text, min(headBytes, totalBytes)) else: 0
  if h > 0:
    let lastNl = text.rfind('\n', last = h - 1)
    if lastNl >= 0:
      h = lastNl + 1

  var t = if tailBytes > 0: max(h, totalBytes - tailBytes) else: totalBytes
  while t < totalBytes and (ord(text[t]) and 0xC0) == 0x80:
    inc t
  if t < totalBytes:
    let nextNl = text.find('\n', start = t)
    if nextNl >= 0 and nextNl + 1 < totalBytes:
      t = nextNl + 1
  if t < h:
    t = h

  let head = text[0 ..< h]
  let tail = text[t .. ^1]
  let omittedBytes = t - h
  let shownLines = countLogicalLines(head) + countLogicalLines(tail)
  let omittedLines = max(0, totalLines - shownLines)
  let sep = if head.len > 0 and head[^1] != '\n': "\n" else: ""
  let marker = "[… " & $omittedLines & " lines (" & $omittedBytes & " bytes) omitted …]\n"
  (head & sep & marker & tail, true, shownLines, totalLines, omittedLines, omittedBytes, totalBytes)

type
  ShellSpillResult* = object
    content*: string
    fullPath*: string
    truncated*: bool
    shownLines*: int
    totalLines*: int
    totalBytes*: int

  ShellSpillCapture = ref object
    file: File
    path: string
    pending: string
    head, tail: string
    headFull: bool
    totalBytes, totalLines: int
    lastChar: char
    inPrivateKeyBlock: bool
    privateKeyLines: int
    safety: SafetySettings
    headBytes, tailBytes: int

const
  ShellSpillPendingBytes = 64 * 1024
  ShellSpillRedactionOverlap = 4 * 1024
  ShellSpillMaxPrivateKeyLines = 256

proc newShellSpillCapture*(prefix: string, safety: SafetySettings,
                           headBytes = ShellSpillHeadBytes,
                           tailBytes = ShellSpillTailBytes,
                           tempDir = ""): ShellSpillCapture =
  let (file, path) = if tempDir.len > 0 and dirExists(tempDir):
      createTempFile(prefix & "-", ".log", tempDir)
    else:
      createTempFile(prefix & "-", ".log")
  ShellSpillCapture(file: file, path: path, safety: safety,
    headBytes: max(0, headBytes), tailBytes: max(0, tailBytes))

proc appendSpillPreview(cap: ShellSpillCapture, text: string) =
  if text.len == 0:
    return
  if not cap.headFull and cap.head.len < cap.headBytes:
    let room = cap.headBytes - cap.head.len
    if text.len <= room:
      cap.head.add(text)
      if cap.head.len >= cap.headBytes:
        cap.headFull = true
    else:
      let cut = utf8BoundaryBefore(text, room)
      if cut > 0:
        cap.head.add(text[0 ..< cut])
      cap.headFull = true
  cap.tail.add(text)
  if cap.tail.len > cap.tailBytes * 2 + 1024:
    let start = utf8BoundaryAfter(cap.tail, cap.tail.len - cap.tailBytes)
    cap.tail = cap.tail[start .. ^1]
  cap.totalBytes += text.len
  for ch in text:
    if ch == '\n':
      inc cap.totalLines
  cap.lastChar = text[^1]

proc findUnclosedPrivateKeyBegin(text: string): int =
  let begin = text.find("-----BEGIN ")
  if begin < 0:
    return -1
  let limit = min(text.len, begin + 96)
  for marker in ["PRIVATE KEY-----", "PRIVATE KEY BLOCK-----"]:
    let header = text.find(marker, begin, limit - 1)
    if header >= 0:
      if text.find("-----END ", header) < 0:
        return begin
  -1

proc isPemBodyLine(text: string): bool =
  var line = text
  while line.len > 0 and line[^1] in {'\r', '\n'}:
    line.setLen(line.len - 1)
  if line.len == 0:
    return true
  if line.len > 128:
    return false
  # Allow a single leading diff marker ('+', '-', ' ') before PEM payload.
  var start = 0
  if line[0] in {'+', '-', ' '}:
    start = 1
  let body = line[start .. ^1]
  if body.len == 0:
    return true
  for prefix in ["Proc-Type:", "DEK-Info:", "Version:", "Comment:", "Hash:", "Charset:"]:
    if body.startsWith(prefix):
      return true
  for ch in body:
    if ch notin {'A'..'Z', 'a'..'z', '0'..'9', '+', '/', '='}:
      return false
  true

proc writeSpill(cap: ShellSpillCapture, text: string) =
  if text.len == 0:
    return
  if not cap.safety.redactSecrets:
    cap.file.write(text)
    cap.appendSpillPreview(text)
    return
  if cap.inPrivateKeyBlock:
    let endAt = text.find("-----END ")
    if endAt >= 0:
      cap.inPrivateKeyBlock = false
      cap.privateKeyLines = 0
      let after = text.find("-----", endAt + 9)
      if after >= 0:
        let suffixStart = after + 5
        if suffixStart < text.len:
          let suffix = text[suffixStart .. ^1]
          if suffix != "\n" and suffix != "\r\n":
            let redactedSuffix = redactToolText(suffix, cap.safety)
            if redactedSuffix.len > 0:
              cap.file.write(redactedSuffix)
              cap.appendSpillPreview(redactedSuffix)
      return
    if cap.privateKeyLines < ShellSpillMaxPrivateKeyLines and isPemBodyLine(text):
      inc cap.privateKeyLines
      return
    # Unclosed header followed by non-PEM text or oversized block: stop suppressing.
    cap.inPrivateKeyBlock = false
    cap.privateKeyLines = 0
  let begin = findUnclosedPrivateKeyBegin(text)
  if begin >= 0:
    cap.inPrivateKeyBlock = true
    cap.privateKeyLines = 0
    var emitted = ""
    if begin > 0:
      emitted.add(redactToolText(text[0 ..< begin], cap.safety))
    emitted.add("[REDACTED:private-key]\n")
    cap.file.write(emitted)
    cap.appendSpillPreview(emitted)
    return
  let redacted = redactToolText(text, cap.safety)
  if redacted.len == 0:
    return
  cap.file.write(redacted)
  cap.appendSpillPreview(redacted)

proc feedShellSpill*(cap: ShellSpillCapture, chunk: string) =
  if cap.isNil or chunk.len == 0:
    return
  cap.pending.add(chunk)
  var start = 0
  while start < cap.pending.len:
    let newline = cap.pending.find('\n', start)
    if newline < 0:
      break
    var lineEnd = newline
    if lineEnd > start and cap.pending[lineEnd - 1] == '\r':
      dec lineEnd
    var line = cap.pending[start ..< lineEnd]
    line.add('\n')
    cap.writeSpill(line)
    start = newline + 1
  if start > 0:
    cap.pending = if start < cap.pending.len: cap.pending[start .. ^1] else: ""
  if cap.pending.len > ShellSpillPendingBytes:
    let targetCut = cap.pending.len - ShellSpillRedactionOverlap
    var cut = utf8BoundaryBefore(cap.pending, targetCut)
    if cap.safety.redactSecrets:
      cut = utf8BoundaryBefore(cap.pending, potentialSecretTailStart(cap.pending[0..<cut]))
      if cut == 0 and cap.pending.len < 2 * ShellSpillPendingBytes: return
    cap.writeSpill(cap.pending[0 ..< cut])
    cap.pending = cap.pending[cut .. ^1]

proc takeFirstLines(text: string, maxLines: int): string =
  if maxLines <= 0 or text.len == 0:
    return ""
  var count = 0
  var i = 0
  while i < text.len:
    if text[i] == '\n':
      inc count
      if count >= maxLines:
        return text[0 .. i]
    inc i
  text

proc takeLastLines(text: string, maxLines: int): string =
  if maxLines <= 0 or text.len == 0:
    return ""
  var count = 0
  var endIdx = text.len
  if endIdx > 0 and text[endIdx - 1] == '\n':
    dec endIdx
  var i = endIdx - 1
  while i >= 0:
    if text[i] == '\n':
      inc count
      if count >= maxLines:
        return text[i + 1 .. ^1]
    dec i
  text

proc finishShellSpill*(cap: ShellSpillCapture): ShellSpillResult =
  if cap.isNil:
    return
  if cap.pending.len > 0:
    cap.writeSpill(cap.pending)
    cap.pending.setLen(0)
  if cap.totalBytes > 0 and cap.lastChar != '\n':
    inc cap.totalLines
  if not cap.file.isNil:
    cap.file.flushFile()
    cap.file.close()
    cap.file = nil
  result.totalBytes = cap.totalBytes
  result.totalLines = cap.totalLines
  if cap.totalBytes == 0:
    if cap.path.len > 0 and fileExists(cap.path):
      removeFile(cap.path)
    return
  if cap.totalBytes <= DefaultMaxBytes and cap.totalLines <= DefaultMaxLines:
    result.content = readFile(cap.path)
    removeFile(cap.path)
    return

  var headText = ""
  if cap.headBytes > 0 and cap.head.len > 0:
    var h = utf8BoundaryBefore(cap.head, min(cap.head.len, cap.headBytes))
    if h > 0:
      let lastNewline = cap.head.rfind('\n', last = h - 1)
      if lastNewline >= 0:
        h = lastNewline + 1
    headText = cap.head[0 ..< h]
  var tailText = ""
  if cap.tailBytes > 0 and cap.tail.len > 0:
    var t = utf8BoundaryAfter(cap.tail, max(0, cap.tail.len - cap.tailBytes))
    let nextNewline = cap.tail.find('\n', start = t)
    if nextNewline >= 0 and nextNewline + 1 < cap.tail.len:
      t = nextNewline + 1
    tailText = cap.tail[t .. ^1]
  if cap.totalLines > DefaultMaxLines:
    headText = takeFirstLines(headText, DefaultMaxLines div 4)
    tailText = takeLastLines(tailText, DefaultMaxLines div 2)

  if headText.len + tailText.len >= cap.totalBytes and cap.totalLines <= DefaultMaxLines:
    result.content = readFile(cap.path)
    removeFile(cap.path)
    return

  let shownLines = countLogicalLines(headText) + countLogicalLines(tailText)
  let omittedLines = max(0, cap.totalLines - shownLines)
  let omittedBytes = max(0, cap.totalBytes - headText.len - tailText.len)
  if omittedLines == 0 and omittedBytes == 0:
    result.content = readFile(cap.path)
    removeFile(cap.path)
    return
  let sep = if headText.len > 0 and headText[^1] != '\n': "\n" else: ""
  let marker = if omittedLines > 0:
      "[… " & $omittedLines & " lines (" & $omittedBytes & " bytes) omitted …]\n"
    else:
      "[… " & $omittedBytes & " bytes omitted …]\n"
  result.content = headText & sep & marker & tailText
  result.truncated = true
  result.fullPath = cap.path
  result.shownLines = shownLines

proc discardShellSpill*(cap: ShellSpillCapture) =
  if cap.isNil:
    return
  if not cap.file.isNil:
    try:
      cap.file.close()
    except CatchableError:
      discard
    cap.file = nil
  if cap.path.len > 0 and fileExists(cap.path):
    try:
      removeFile(cap.path)
    except OSError:
      discard

proc `=destroy`(x: FileStateCacheObj) =
  if x.lockInit:
    deinitLock(x.lock)

proc `=copy`(dest: var FileStateCacheObj, src: FileStateCacheObj) {.error.}

proc newFileStateCache*(): FileStateCache =
  result = FileStateCache(entries: initTable[string, FileStateEntry]())
  initLock(result.lock)
  result.lockInit = true

proc canonicalCacheKey(rawPath: string): string =
  try:
    safeCanonicalPath(rawPath)
  except CatchableError:
    normalizedPath(rawPath)

proc clear*(cache: FileStateCache) =
  if cache.isNil:
    return
  withLock cache.lock:
    cache.entries.clear()

proc lookup*(cache: FileStateCache, rawPath: string): Option[FileStateEntry] =
  if cache.isNil:
    return none(FileStateEntry)
  let key = canonicalCacheKey(rawPath)
  withLock cache.lock:
    if cache.entries.hasKey(key):
      return some(cache.entries[key])
  none(FileStateEntry)

proc currentFileMtime(path: string): Time =
  try:
    getLastModificationTime(path)
  except CatchableError:
    fromUnix(0)

proc recordRead*(cache: FileStateCache, rawPath, content: string, isPartial: bool) =
  if cache.isNil:
    return
  let key = canonicalCacheKey(rawPath)
  let digest = sha256Hex(content)
  let mtime = currentFileMtime(key)
  withLock cache.lock:
    var effectivePartial = isPartial
    if isPartial and cache.entries.hasKey(key):
      let prev = cache.entries[key]
      if not prev.isPartial and prev.contentHash == digest:
        effectivePartial = false
    cache.entries[key] = FileStateEntry(
      mtime: mtime,
      size: BiggestInt(content.len),
      contentHash: digest,
      isPartial: effectivePartial
    )

proc recordWrite*(cache: FileStateCache, rawPath, content: string, preservePartial = false) =
  if cache.isNil:
    return
  let key = canonicalCacheKey(rawPath)
  let digest = sha256Hex(content)
  let mtime = currentFileMtime(key)
  withLock cache.lock:
    var partial = false
    if preservePartial and cache.entries.hasKey(key):
      partial = cache.entries[key].isPartial
    cache.entries[key] = FileStateEntry(
      mtime: mtime,
      size: BiggestInt(content.len),
      contentHash: digest,
      isPartial: partial
    )

proc validateBeforeMutate*(cache: FileStateCache, fullPath, displayPath,
                           currentContent: string, isEdit: bool): string =
  if cache.isNil:
    return ""
  let key = canonicalCacheKey(fullPath)
  var found = none(FileStateEntry)
  withLock cache.lock:
    if cache.entries.hasKey(key):
      found = some(cache.entries[key])
  if found.isNone:
    if isEdit:
      return "File must be read before editing: " & displayPath &
        ". Call read on the file first so edits match its current contents."
    return "Existing file must be read before overwriting with write: " & displayPath &
      ". Call read on the file first (or use edit for targeted changes)."
  let currentHash = sha256Hex(currentContent)
  if currentHash != found.get.contentHash:
    return "File was modified externally on disk since it was last read: " & displayPath &
      ". Call read on the updated file first before modifying it."
  ""

proc saveFullOutputTemp*(prefix, content: string, redact = true, tempDir = ""): string =
  ## Save large command/MCP output to a private temporary file and return its path.
  try:
    let dir = if tempDir.len > 0 and dirExists(tempDir):
      tempDir / "niya-output"
    else:
      niyaOutputTempDir()
    createDir(dir)
    when defined(posix):
      try: setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
      except OSError: discard
    let (f, path) = createTempFile(prefix & "-", ".log", dir)
    try:
      when defined(posix):
        try: setFilePermissions(path, {fpUserRead, fpUserWrite})
        except OSError: discard
      let payload = if redact: redactSecrets(content).text else: content
      f.write(payload)
      f.flushFile()
    finally:
      f.close()
    return path
  except CatchableError:
    return ""

proc errorOutput(msg: string): ToolOutput =
  ToolOutput(content: @[textBlock(msg)], isError: true)

proc okTextOutput(msg: string, diff = "", fullPath = ""): ToolOutput =
  ToolOutput(content: @[textBlock(msg)], isError: false, diff: diff, fullOutputPath: fullPath)

# Glob matcher (pure Nim, zero external PCRE/minimatch dependencies)

proc globMatchHere(pat, str: string, caseInsensitive: bool): bool =
  let pStr = if caseInsensitive: pat.toLowerAscii() else: pat
  let sStr = if caseInsensitive: str.toLowerAscii() else: str
  # Preserve `**/` matching zero or more directories by delegating to O(P*S) globMatchImpl.
  if "**/" in pStr:
    let parts = pStr.split("**/")
    # Convert `a/**/b` into matching either `a/b` or `a/**b` via DP over globMatchImpl.
    let collapsed = parts.join("")
    if globMatchImpl(collapsed, sStr, isPath = true):
      return true
  globMatchImpl(pStr, sStr, isPath = true)

proc matchGlob*(pattern, relPosixPath: string): bool =
  ## Match a relative POSIX path against a glob pattern (`*`, `?`, `**`, leading `!` negation).
  var pat = pattern.strip().replace('\\', '/')
  while pat.startsWith("./"):
    pat = pat[2 .. ^1]
  if pat.len == 0 or pat == "*":
    return true
  let cleanPath = relPosixPath.replace('\\', '/')
  if '/' notin pat:
    let base = extractFilename(cleanPath)
    return globMatchHere(pat, base, defined(windows))
  globMatchHere(pat, cleanPath, defined(windows))

# 1. `read` tool

proc detectImageMime(path: string): string =
  case splitFile(path).ext.toLowerAscii()
  of ".png": "image/png"
  of ".jpg", ".jpeg": "image/jpeg"
  of ".gif": "image/gif"
  of ".webp": "image/webp"
  else: ""

proc looksBinary(sample: string): bool =
  let limit = min(sample.len, 8192)
  for i in 0 ..< limit:
    if sample[i] == '\0':
      return true
  false

proc selectJsonPath*(root: JsonNode, exprIn: string): Option[JsonNode]
proc describeJsonStructure*(node: JsonNode, maxKeys = 20): JsonNode

proc execReadTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let rawPath = args{"path"}.getStr("").strip()
  if rawPath.len == 0:
    return errorOutput("Missing required parameter: path")
  let fullPath = resolvePathFrom(rawPath, ctx.cwd)
  let deny = ctx.security.checkFileRead(fullPath)
  if deny.len > 0:
    return errorOutput(deny)
  if not fileExists(fullPath):
    return errorOutput("File not found: " & rawPath)

  let selector = args{"select"}.getStr("").strip()
  if selector.len > 0 and (args.hasKey("offset") or args.hasKey("limit")):
    return errorOutput("Use select without offset or limit")
  let mime = detectImageMime(fullPath)
  if selector.len > 0 and mime.len > 0:
    return errorOutput("select requires a JSON file")
  if mime.len > 0:
    try:
      let rawBytes = readFile(fullPath)
      if not ctx.fileStateCache.isNil:
        ctx.fileStateCache.recordRead(fullPath, rawBytes, isPartial = false)
      let encoded = base64.encode(rawBytes)
      return ToolOutput(
        content: @[
          textBlock("Read image file " & rawPath & " (" & $rawBytes.len & " bytes, " & mime & ")"),
          imageBlock(encoded, mime)
        ],
        isError: false
      )
    except CatchableError as e:
      return errorOutput("Failed to read image " & rawPath & ": " & e.msg)

  var rawContent = ""
  try:
    rawContent = readFile(fullPath)
  except CatchableError as e:
    return errorOutput("Failed to read file " & rawPath & ": " & e.msg)

  if looksBinary(rawContent):
    return errorOutput("Cannot read binary file as text: " & rawPath & " (" & $rawContent.len & " bytes)")

  let clean = stripUtf8Bom(rawContent).replace("\r\n", "\n")
  if selector.len > 0:
    try:
      let parsedRoot = parseJson(clean)
      let selected = selectJsonPath(parsedRoot, selector)
      if selected.isNone:
        let structStr = $describeJsonStructure(parsedRoot)
        var msg = "JSON selector '" & selector & "' did not match. Structure: " & structStr
        if clean.len <= 1024:
          if not ctx.fileStateCache.isNil:
            ctx.fileStateCache.recordRead(fullPath, rawContent, isPartial = false)
          msg.add(". Content: " & $parsedRoot)
        return errorOutput(msg)
      let encoded = $selected.get()
      if encoded.len > DefaultMaxBytes:
        return errorOutput("JSON result too large (" & $encoded.len & " bytes). Structure: " &
          $describeJsonStructure(selected.get()) & ". Select a narrower field or slice.")
      if not ctx.fileStateCache.isNil:
        ctx.fileStateCache.recordRead(fullPath, rawContent, isPartial = true)
      return okTextOutput(encoded)
    except ValueError:
      return errorOutput("Invalid JSON in " & rawPath)

  let allLines = clean.split('\n')
  let totalFileLines = allLines.len

  let offset1 = max(1, args{"offset"}.getInt(1))
  let startIdx = offset1 - 1
  if startIdx >= totalFileLines:
    return errorOutput("Offset " & $offset1 & " is past end of file (" & $totalFileLines & " lines in " & rawPath & ")")

  let hasLimit = args.hasKey("limit") and args["limit"].kind in {JInt, JFloat}
  let endIdx = if hasLimit:
    min(totalFileLines, startIdx + max(1, args["limit"].getInt()))
  else:
    totalFileLines

  let sliceText = allLines[startIdx ..< endIdx].join("\n")
  let jsonFile = rawPath.toLowerAscii().endsWith(".json")
  let trunc = truncateHead(sliceText)
  var outText = trunc.content
  let lastShownLine = startIdx + trunc.shownLines
  let isPartial = (offset1 > 1) or trunc.truncated or (lastShownLine < totalFileLines)
  if not ctx.fileStateCache.isNil:
    ctx.fileStateCache.recordRead(fullPath, rawContent, isPartial = isPartial)
  if trunc.truncated or lastShownLine < totalFileLines:
    let nextOffset = lastShownLine + 1
    outText.add("\n\n[Showing lines " & $offset1 & "-" & $lastShownLine & " of " & $totalFileLines &
                ". Use offset=" & $nextOffset & " to read more.]")
    if jsonFile and clean.len <= 10 * 1024 * 1024:
      try:
        let parsedRoot = parseJson(clean)
        outText.add("\n[JSON structure: " & $describeJsonStructure(parsedRoot) &
                    ". Use select (e.g. key, data[0:5].[a,b]) for targeted extraction.]")
      except CatchableError:
        discard
  okTextOutput(outText)

# 2. `write` tool

proc buildSimpleUnifiedDiff*(displayPath, beforeText, afterText: string, contextLines = 3): string

proc permissionPreview(path, before, after: string): string =
  const maxPreviewBytes = 3000
  if before.len + after.len <= maxPreviewBytes and '\0' notin before and '\0' notin after:
    let diff = buildSimpleUnifiedDiff(path, before, after)
    if diff.len <= maxPreviewBytes:
      return diff
  "Replace " & $before.len & " bytes with " & $after.len & " bytes"

proc execWriteTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let rawPath = args{"path"}.getStr("").strip()
  if rawPath.len == 0:
    return errorOutput("Missing required parameter: path")
  if not args.hasKey("content") or args["content"].kind != JString:
    return errorOutput("Missing required string parameter: content")
  let content = args["content"].getStr()
  let fullPath = resolvePathFrom(rawPath, ctx.cwd)

  var permit = ctx.security.beginFileMutation(fullPath, isEdit = false)
  if permit.error.len > 0:
    return errorOutput(permit.error)

  var expected = none(string)
  var before: Option[string] = none(string)
  var skipped = ""
  if fileExists(fullPath):
    let diskBytes = try: readFile(fullPath)
      except CatchableError: return errorOutput("Cannot verify previous contents: " & rawPath)
    expected = some(diskBytes)
    if diskBytes.len > MaxFileSnapshotBytes:
      skipped = "file exceeds the snapshot size limit"
    else:
      before = expected
    if not ctx.fileStateCache.isNil:
      let stateErr = ctx.fileStateCache.validateBeforeMutate(fullPath, rawPath, diskBytes, isEdit = false)
      if stateErr.len > 0:
        return errorOutput(stateErr)
  if skipped.len == 0 and content.len > MaxFileSnapshotBytes:
    skipped = "new contents exceed the snapshot size limit"

  let preview = if permit.needsConfirmation() and before.isSome:
      redactToolText(permissionPreview(rawPath, before.get, content), ctx.settings.safety)
    else: ""
  let denial = ctx.security.confirmFileMutation(permit, preview)
  if denial.len > 0:
    return errorOutput(denial)

  try:
    let dir = parentDir(fullPath)
    if dir.len > 0 and not dirExists(dir):
      createDir(dir)
    ctx.security.commitFileMutation(permit, content, expectedContent = expected)
    if not ctx.fileStateCache.isNil:
      ctx.fileStateCache.recordWrite(fullPath, content, preservePartial = false)
    var outp = okTextOutput("Successfully wrote " & $content.len & " bytes to " & rawPath)
    outp.mutations = @[FileMutation(
      path: fullPath,
      displayPath: rawPath,
      before: before,
      after: (if skipped.len == 0: some(content) else: none(string)),
      skippedReason: skipped
    )]
    return outp
  except CatchableError as e:
    return errorOutput("Failed to write " & rawPath & ": " & e.msg)

# 3. `edit` tool (exact unique non-overlapping replacements, BOM + CRLF preservation, unified diff)

proc normalizeEditArgs(args: JsonNode, labelPrefix = ""): tuple[edits: seq[EditBlock], error: string] =
  let editsLabel = labelPrefix & "edits"
  var editsNode = args{"edits"}
  if not editsNode.isNil and editsNode.kind == JString:
    try:
      editsNode = parseJson(editsNode.getStr())
    except CatchableError:
      return (@[], "`" & editsLabel & "` must contain a valid JSON array of replacements.")

  var blocks: seq[JsonNode]
  if not editsNode.isNil:
    case editsNode.kind
    of JArray: blocks = editsNode.elems
    of JObject: blocks.add(editsNode)
    else: return (@[], "`" & editsLabel & "` must be an array of replacements.")
  if args.hasKey("oldText") or args.hasKey("newText"):
    blocks.add(args)
  if blocks.len == 0:
    return (@[], "Edit tool requires a non-empty `" & editsLabel & "` array of {oldText, newText}.")

  for idx, item in blocks.pairs:
    let oldText = item{"oldText"}
    let newText = item{"newText"}
    let label = labelPrefix & "edits[" & $idx & "]"
    if oldText.isNil or oldText.kind != JString:
      return (@[], label & ".oldText must be a string copied from the file.")
    if oldText.getStr().len == 0:
      return (@[], label & ".oldText must not be empty.\n" &
        "To insert text, put a unique existing line in oldText and include that line plus the insertion in newText.")
    if newText.isNil or newText.kind != JString:
      return (@[], label & ".newText must be a string. Use an empty string to delete oldText.")
    result.edits.add(EditBlock(oldText: oldText.getStr(), newText: newText.getStr()))

proc buildSimpleUnifiedDiff*(displayPath, beforeText, afterText: string, contextLines: int): string =
  ## Produce a concise, readable unified diff around changed line ranges.
  let oldLines = beforeText.split('\n')
  let newLines = afterText.split('\n')
  var prefix = 0
  while prefix < oldLines.len and prefix < newLines.len and oldLines[prefix] == newLines[prefix]:
    inc prefix
  if prefix == oldLines.len and prefix == newLines.len:
    return ""

  var oldTail = oldLines.high
  var newTail = newLines.high
  while oldTail >= prefix and newTail >= prefix and oldLines[oldTail] == newLines[newTail]:
    dec oldTail
    dec newTail

  let ctxStart = max(0, prefix - contextLines)
  let oldCtxEnd = min(oldLines.high, oldTail + contextLines)
  let newCtxEnd = min(newLines.high, newTail + contextLines)

  var lines: seq[string] = @[
    "--- a/" & displayPath.replace('\\', '/'),
    "+++ b/" & displayPath.replace('\\', '/'),
    "@@ -" & $(ctxStart + 1) & "," & $(oldCtxEnd - ctxStart + 1) &
    " +" & $(ctxStart + 1) & "," & $(newCtxEnd - ctxStart + 1) & " @@"
  ]
  for i in ctxStart ..< prefix:
    lines.add(" " & oldLines[i])
  for i in prefix .. oldTail:
    lines.add("-" & oldLines[i])
  for i in prefix .. newTail:
    lines.add("+" & newLines[i])
  for i in (oldTail + 1) .. oldCtxEnd:
    lines.add(" " & oldLines[i])
  lines.join("\n")

proc normalizeFuzzyLine(line: string): string =
  ## Normalize trailing whitespace, smart quotes, Unicode dashes, and non-breaking spaces for fuzzy line matching.
  let trimmedRight = line.strip(leading = false, trailing = true)
  trimmedRight
    .multiReplace([
      ("\xE2\x80\x98", "'"), ("\xE2\x80\x99", "'"), ("\xE2\x80\x9A", "'"), ("\xE2\x80\x9B", "'"),
      ("\xE2\x80\x9C", "\""), ("\xE2\x80\x9D", "\""), ("\xE2\x80\x9E", "\""), ("\xE2\x80\x9F", "\""),
      ("\xE2\x80\x90", "-"), ("\xE2\x80\x91", "-"), ("\xE2\x80\x92", "-"), ("\xE2\x80\x93", "-"),
      ("\xE2\x80\x94", "-"), ("\xE2\x80\x95", "-"), ("\xE2\x88\x92", "-"),
      ("\xC2\xA0", " "), ("\xE2\x80\xAF", " "), ("\xE3\x80\x80", " ")
    ])

proc findFuzzyLineMatchSpan(normContent, needle: string): tuple[count: int, startIdx: int, endIdx: int, trailingLf: bool] =
  ## Line-aligned fuzzy fallback matching Pi's edit-diff semantics: matches normalized lines while keeping untouched lines byte-exact.
  var needleClean = needle
  let hadTrailingLf = needleClean.endsWith("\n")
  if hadTrailingLf and needleClean.len > 1:
    needleClean.setLen(needleClean.len - 1)

  let needleLines = needleClean.split('\n')
  if needleLines.len == 0:
    return (0, -1, -1, false)
  var normNeedle = newSeq[string](needleLines.len)
  for i, nl in needleLines.pairs:
    normNeedle[i] = normalizeFuzzyLine(nl)

  type FileLineSpan = tuple[startPos: int, endPosNoLf: int, endPosWithLf: int, norm: string]
  var fileLines: seq[FileLineSpan] = @[]
  var pos = 0
  while pos <= normContent.len:
    let nlIdx = normContent.find('\n', pos)
    if nlIdx < 0:
      let seg = normContent[pos .. ^1]
      fileLines.add((pos, normContent.len, normContent.len, normalizeFuzzyLine(seg)))
      break
    else:
      let seg = normContent[pos ..< nlIdx]
      fileLines.add((pos, nlIdx, nlIdx + 1, normalizeFuzzyLine(seg)))
      pos = nlIdx + 1
      if pos == normContent.len:
        break

  if needleLines.len > fileLines.len:
    return (0, -1, -1, false)

  var matchCount = 0
  var matchedStart = -1
  var matchedEnd = -1
  for startLine in 0 .. (fileLines.len - needleLines.len):
    var ok = true
    for k in 0 ..< needleLines.len:
      if fileLines[startLine + k].norm != normNeedle[k]:
        ok = false
        break
    if ok:
      inc matchCount
      matchedStart = fileLines[startLine].startPos
      let lastLine = fileLines[startLine + needleLines.high]
      matchedEnd = if hadTrailingLf: lastLine.endPosWithLf else: lastLine.endPosNoLf
      if matchCount > 1:
        return (matchCount, -1, -1, hadTrailingLf)

  (matchCount, matchedStart, matchedEnd, hadTrailingLf)

proc applyEditSpans(original, normalized: string, spans: openArray[MatchedSpan]): string =
  ## Match on normalized LF offsets and copy untouched bytes from the original file.
  var crlfOffsets: seq[int]
  var scan = original.find("\r\n")
  while scan >= 0:
    crlfOffsets.add(scan - crlfOffsets.len)
    scan = original.find("\r\n", scan + 2)

  result = newStringOfCap(original.len)
  var cursor = 0
  for span in spans:
    let start = span.startIdx + crlfOffsets.lowerBound(span.startIdx)
    let stop = span.endIdx + crlfOffsets.lowerBound(span.endIdx)
    result.add(original[cursor ..< start])
    if crlfOffsets.len == 0:
      result.add(span.newText)
    else:
      var lineEnd = normalized.find('\n', span.startIdx)
      let localEnd = if lineEnd >= 0: lineEnd else: normalized.rfind('\n')
      let localCrlf = crlfOffsets.binarySearch(localEnd) >= 0
      for ch in span.newText:
        if ch == '\n':
          if lineEnd >= 0 and lineEnd < span.endIdx:
            if crlfOffsets.binarySearch(lineEnd) >= 0:
              result.add('\r')
            lineEnd = normalized.find('\n', lineEnd + 1)
          elif localCrlf:
            result.add('\r')
        result.add(ch)
    cursor = stop
  result.add(original[cursor ..< original.len])

const MaxEditFilesPerCall = 32

type
  EditFileRequest = object
    displayPath, labelPrefix: string
    edits: seq[EditBlock]

  EditFilePlan = object
    displayPath: string
    fullPath: string
    rawFile: string
    finalText: string
    diffText: string
    editCount: int
    changed: bool
    permit: FileWritePermit

proc normalizeEditRequests(args: JsonNode): tuple[requests: seq[EditFileRequest], error: string] =
  var filesNode = args{"files"}
  let rawPath = args{"path"}.getStr("").strip()
  let hasFiles = not filesNode.isNil
  if hasFiles and rawPath.len > 0:
    return (@[], "Provide either `path` with `edits` or a `files` array, not both.")
  if hasFiles:
    if filesNode.kind == JString:
      try:
        filesNode = parseJson(filesNode.getStr())
      except CatchableError:
        return (@[], "`files` must contain a valid JSON array of {path, edits} objects.")
    if filesNode.kind != JArray or filesNode.len == 0:
      return (@[], "`files` must be a non-empty array of {path, edits} objects.")
    if filesNode.len > MaxEditFilesPerCall:
      return (@[], "`files` supports at most " & $MaxEditFilesPerCall & " files per call.")
    for idx, item in filesNode.elems:
      if item.isNil or item.kind != JObject:
        return (@[], "files[" & $idx & "] must be an object with path and edits.")
      let displayPath = item{"path"}.getStr("").strip()
      if displayPath.len == 0:
        return (@[], "files[" & $idx & "].path is required.")
      let labelPrefix = "files[" & $idx & "]."
      let (edits, argError) = normalizeEditArgs(item, labelPrefix)
      if argError.len > 0:
        return (@[], argError)
      result.requests.add(EditFileRequest(
        displayPath: displayPath, labelPrefix: labelPrefix, edits: edits))
    return
  if rawPath.len == 0:
    return (@[], "Edit tool requires `path` with `edits`, or a non-empty `files` array.")
  let (edits, argError) = normalizeEditArgs(args)
  if argError.len > 0:
    return (@[], argError)
  result.requests.add(EditFileRequest(displayPath: rawPath, edits: edits))

proc prepareEditFilePlan(req: EditFileRequest, ctx: ToolContext, previewOnly: bool):
    tuple[plan: EditFilePlan, error: string] =
  result.plan.displayPath = req.displayPath
  result.plan.editCount = req.edits.len
  result.plan.fullPath = resolvePathFrom(req.displayPath, ctx.cwd)
  if not fileExists(result.plan.fullPath):
    return (result.plan, "Could not edit file (not found): " & req.displayPath)

  if previewOnly:
    let readError = ctx.security.checkFileRead(result.plan.fullPath)
    if readError.len > 0:
      return (result.plan, readError)
  else:
    result.plan.permit = ctx.security.beginFileMutation(result.plan.fullPath, isEdit = true)
    if result.plan.permit.error.len > 0:
      return (result.plan, result.plan.permit.error)

  try:
    result.plan.rawFile = readFile(result.plan.fullPath)
  except CatchableError as e:
    return (result.plan, "Failed to read " & req.displayPath & ": " & e.msg)

  if not previewOnly and not ctx.fileStateCache.isNil:
    let stateErr = ctx.fileStateCache.validateBeforeMutate(
      result.plan.fullPath, req.displayPath, result.plan.rawFile, isEdit = true)
    if stateErr.len > 0:
      return (result.plan, stateErr)

  let rawFile = result.plan.rawFile
  let hasBom = rawFile.startsWith("\xEF\xBB\xBF")
  let withoutBom = if hasBom: rawFile[3 .. ^1] else: rawFile
  let normContent = withoutBom.replace("\r\n", "\n")

  var spans: seq[MatchedSpan] = @[]
  for idx, ed in req.edits.pairs:
    let label = req.labelPrefix & "edits[" & $idx & "]"
    let needle = ed.oldText.replace("\r\n", "\n")
    var replacement = ed.newText.replace("\r\n", "\n")
    let firstPos = normContent.find(needle)
    if firstPos >= 0:
      let secondPos = normContent.find(needle, firstPos + 1)
      if secondPos >= 0:
        return (result.plan, label & ".oldText matched multiple locations in " &
          req.displayPath & ". Include more surrounding context lines to make it unique.")
      spans.add(MatchedSpan(startIdx: firstPos, endIdx: firstPos + needle.len,
        newText: replacement))
    else:
      let fuzzy = findFuzzyLineMatchSpan(normContent, needle)
      if fuzzy.count == 0:
        return (result.plan, "Could not find exact or fuzzy match for " & label &
          ".oldText in " & req.displayPath &
          ".\nNo edits in this call were written. Read the target section again and retry with a short, " &
          "unique excerpt copied from the current file as oldText.")
      if fuzzy.count > 1:
        return (result.plan, label & ".oldText matched multiple locations (fuzzy) in " &
          req.displayPath & ". Include more surrounding context lines to make it unique.")
      if replacement.len > 0 and fuzzy.trailingLf and not replacement.endsWith("\n") and
          fuzzy.endIdx <= normContent.len and fuzzy.endIdx > 0 and
          normContent[fuzzy.endIdx - 1] == '\n':
        replacement.add("\n")
      spans.add(MatchedSpan(startIdx: fuzzy.startIdx, endIdx: fuzzy.endIdx,
        newText: replacement))

  spans.sort(proc(a, b: MatchedSpan): int = cmp(a.startIdx, b.startIdx))
  for i in 1 ..< spans.len:
    if spans[i].startIdx < spans[i - 1].endIdx:
      return (result.plan, "Overlapping edits detected in " & req.displayPath &
        ". Merge nearby replacements into a single edit.")

  let updated = applyEditSpans(withoutBom, normContent, spans)
  if updated == withoutBom:
    result.plan.finalText = rawFile
    return (result.plan, "")
  result.plan.changed = true
  result.plan.finalText = (if hasBom: "\xEF\xBB\xBF" else: "") & updated
  result.plan.diffText = buildSimpleUnifiedDiff(req.displayPath, normContent,
    updated.replace("\r\n", "\n"))
  (result.plan, "")

proc formatEditDiffSummary(diffText: string): string =
  if diffText.len == 0:
    return ""
  var added = 0
  var removed = 0
  let lines = diffText.split('\n')
  for line in lines:
    if line.startsWith("+") and not line.startsWith("+++"):
      inc added
    elif line.startsWith("-") and not line.startsWith("---"):
      inc removed
  const maxLines = 24
  const maxChars = 1200
  var shownLines: seq[string] = @[]
  var used = 0
  var clipped = false
  for line in lines:
    if shownLines.len >= maxLines or used + line.len > maxChars:
      clipped = true
      break
    shownLines.add(line)
    used += line.len + 1
  result = "\nDiff summary (+" & $added & " -" & $removed & " lines):\n" & shownLines.join("\n")
  if clipped:
    result.add("\n... [diff preview truncated]")

proc commitAndSummarizeEditPlans(plans: seq[EditFilePlan], changedCount: int,
                                 combinedDiff: string, ctx: ToolContext): ToolOutput =
  var committed: seq[int] = @[]
  for i in 0 ..< plans.len:
    if not plans[i].changed:
      continue
    try:
      ctx.security.commitFileMutation(plans[i].permit, plans[i].finalText,
        expectedContent = some(plans[i].rawFile))
      committed.add(i)
    except CatchableError as e:
      var rollbackFailures: seq[string] = @[]
      var dirtyMutations: seq[FileMutation] = @[]
      for j in committed:
        try:
          ctx.security.commitFileMutation(plans[j].permit, plans[j].rawFile,
            expectedContent = some(plans[j].finalText))
        except CatchableError as rollbackError:
          if not ctx.fileStateCache.isNil:
            ctx.fileStateCache.recordWrite(plans[j].fullPath, plans[j].finalText, preservePartial = true)
          rollbackFailures.add(plans[j].displayPath & ": " & rollbackError.msg)
          let skipped = if plans[j].rawFile.len > MaxFileSnapshotBytes or
              plans[j].finalText.len > MaxFileSnapshotBytes:
              "file exceeds the snapshot size limit"
            else:
              ""
          dirtyMutations.add(FileMutation(
            path: plans[j].fullPath,
            displayPath: plans[j].displayPath,
            before: (if skipped.len == 0: some(plans[j].rawFile) else: none(string)),
            after: (if skipped.len == 0: some(plans[j].finalText) else: none(string)),
            skippedReason: skipped
          ))
      let rolledBack = committed.len - rollbackFailures.len
      var message = "Failed to write " & plans[i].displayPath & ": " & e.msg
      if rolledBack > 0:
        message.add("\nRolled back " & $rolledBack &
          " file(s) written earlier in this call.")
      if rollbackFailures.len > 0:
        message.add("\nRollback failed for " & rollbackFailures.join("; ") &
          ". Inspect these files before retrying.")
      return ToolOutput(content: @[textBlock(message)], isError: true, mutations: dirtyMutations)

  var mutations: seq[FileMutation] = @[]
  var totalBlocks = 0
  for plan in plans:
    if not plan.changed:
      continue
    if not ctx.fileStateCache.isNil:
      ctx.fileStateCache.recordWrite(plan.fullPath, plan.finalText, preservePartial = true)
    inc totalBlocks, plan.editCount
    let skipped = if plan.rawFile.len > MaxFileSnapshotBytes or
        plan.finalText.len > MaxFileSnapshotBytes:
        "file exceeds the snapshot size limit"
      else:
        ""
    mutations.add(FileMutation(
      path: plan.fullPath,
      displayPath: plan.displayPath,
      before: (if skipped.len == 0: some(plan.rawFile) else: none(string)),
      after: (if skipped.len == 0: some(plan.finalText) else: none(string)),
      skippedReason: skipped
    ))

  var message = if plans.len == 1:
      "Successfully replaced " & $plans[0].editCount & " block(s) in " &
        plans[0].displayPath & "."
    else:
      "Successfully applied " & $totalBlocks & " block(s) across " &
        $changedCount & " file(s)."
  message.add(formatEditDiffSummary(combinedDiff))
  var outp = okTextOutput(message, diff = combinedDiff)
  outp.mutations = mutations
  outp

proc execEditTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let (requests, argError) = normalizeEditRequests(args)
  if argError.len > 0:
    return errorOutput(argError)
  let previewNode = args{"preview"}
  if not previewNode.isNil and previewNode.kind != JNull and previewNode.kind != JBool:
    return errorOutput("Invalid 'preview' parameter: expected boolean.")
  let previewOnly = if not previewNode.isNil and previewNode.kind == JBool: previewNode.getBool() else: false

  # Reject duplicates before permissions or reads so the same file is never
  # prompted or snapshotted twice.
  var seenPaths = initHashSet[string]()
  for req in requests:
    let fullPath = resolvePathFrom(req.displayPath, ctx.cwd)
    let canonicalPath = try:
        safeCanonicalPath(fullPath)
      except CatchableError:
        fullPath
    if canonicalPath in seenPaths:
      return errorOutput("Duplicate file in edit request: " & req.displayPath &
        ". Combine its edits into one entry.")
    seenPaths.incl(canonicalPath)

  var plans: seq[EditFilePlan] = @[]
  for req in requests:
    let (plan, planError) = prepareEditFilePlan(req, ctx, previewOnly)
    if planError.len > 0:
      return errorOutput(planError)
    plans.add(plan)

  var changedCount = 0
  var combinedDiff = ""
  for plan in plans:
    if not plan.changed:
      continue
    inc changedCount
    if combinedDiff.len > 0:
      combinedDiff.add("\n")
    combinedDiff.add(plan.diffText)

  if changedCount == 0:
    if plans.len == 1:
      return okTextOutput("No changes needed in " & plans[0].displayPath &
        ". The content already matches the requested edits.")
    return okTextOutput("No changes needed in the " & $plans.len &
      " requested files. Their content already matches the requested edits.")

  if previewOnly:
    var previewBlocks = 0
    for plan in plans:
      if plan.changed:
        inc previewBlocks, plan.editCount
    return okTextOutput("Preview: " & $previewBlocks & " block(s) across " &
      $changedCount & " file(s); no files were written.", diff = combinedDiff)

  for i in 0 ..< plans.len:
    if not plans[i].changed:
      continue
    var permit = plans[i].permit
    let preview = if permit.needsConfirmation():
        redactToolText(if plans[i].diffText.len <= 3000 and '\0' notin plans[i].diffText:
            plans[i].diffText
          else:
            "Replace " & $plans[i].rawFile.len & " bytes with " &
              $plans[i].finalText.len & " bytes", ctx.settings.safety)
      else:
        ""
    let denial = ctx.security.confirmFileMutation(permit, preview)
    if denial.len > 0:
      return errorOutput(denial)
    plans[i].permit = permit

  commitAndSummarizeEditPlans(plans, changedCount, combinedDiff, ctx)

# 4. `bash` & `powershell` tools (cross-platform POSIX + native Windows Git Bash & PowerShell)

proc resolveBashShell*(configuredShell: string): tuple[exe: string, baseArgs: seq[string]] =
  ## Resolve Bash executable following Pi's Windows & POSIX rules.
  if configuredShell.strip().len > 0:
    return (configuredShell.strip(), @["-c"])
  when defined(windows):
    let pf = getEnv("ProgramFiles", "C:\\Program Files")
    let pfx86 = getEnv("ProgramFiles(x86)", "C:\\Program Files (x86)")
    for candidate in [
      pf / "Git" / "bin" / "bash.exe",
      pfx86 / "Git" / "bin" / "bash.exe"
    ]:
      if fileExists(candidate):
        return (candidate, @["-c"])
    let pathBash = findExe("bash")
    if pathBash.len > 0:
      return (pathBash, @["-c"])
    let cmdExe = getEnv("COMSPEC", "cmd.exe")
    return (cmdExe, @["/d", "/s", "/c"])
  else:
    let bashExe = findExe("bash")
    if bashExe.len > 0:
      return (bashExe, @["-c"])
    return ("/bin/sh", @["-c"])

proc resolvePowerShellExe*(): tuple[exe: string, baseArgs: seq[string]] =
  ## Resolve PowerShell executable in Pi's documented order (pwsh -> powershell).
  let baseFlags = @["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command"]
  let pwshOnPath = findExe("pwsh")
  if pwshOnPath.len > 0:
    return (pwshOnPath, baseFlags)
  when defined(windows):
    let pf = getEnv("ProgramFiles", "C:\\Program Files")
    let pwsh7 = pf / "PowerShell" / "7" / "pwsh.exe"
    if fileExists(pwsh7):
      return (pwsh7, baseFlags)
    let psOnPath = findExe("powershell")
    if psOnPath.len > 0:
      return (psOnPath, baseFlags)
    let sysRoot = getEnv("SystemRoot", "C:\\Windows")
    let winPs = sysRoot / "System32" / "WindowsPowerShell" / "v1.0" / "powershell.exe"
    if fileExists(winPs):
      return (winPs, baseFlags)
  return ("", @[])

proc buildShellEnv(settings: NiyaSettings, policy: SecurityPolicy): StringTableRef =
  result = policy.processEnvironment()
  let agentDir = if not policy.isNil and policy.agentDir.len > 0:
      policy.agentDir
    else:
      getAgentDir()
  applyBrowserEnv(result, agentDir, settings.browser)

proc buildChildEnv(ctx: ToolContext): StringTableRef =
  result = buildShellEnv(ctx.settings, ctx.security)
  result["NIYA_CWD"] = ctx.cwd
  if ctx.modelId.len > 0:
    result["NIYA_MODEL"] = ctx.modelId
  if ctx.sessionId.len > 0:
    result["NIYA_SESSION_ID"] = ctx.sessionId

proc shellTaskResponse(task: ShellTaskInfo): JsonNode =
  result = %*{"id": task.id, "status": $task.state, "command": task.command}
  if task.state == stsExited:
    result["exitCode"] = %task.exitCode
  if task.error.len > 0:
    result["error"] = %task.error

proc manageShellTask(manager: ShellTaskManager, action: string, args: JsonNode): ToolOutput =
  if manager.isNil:
    return errorOutput("Background shell tasks are unavailable in this run.")
  if action == "list":
    var tasks = newJArray()
    for task in manager.list():
      tasks.add(shellTaskResponse(task))
    return okTextOutput($tasks)
  let id = args{"id"}.getInt()
  if id <= 0:
    return errorOutput("A positive shell task id is required.")
  case action
  of "log":
    let tail = manager.readTail(id)
    if tail.error.len > 0: return errorOutput(tail.error)
    var reply = shellTaskResponse(tail.task)
    reply["truncated"] = %tail.truncated
    return okTextOutput($reply & "\n" & tail.text)
  of "stop":
    let error = manager.stop(id)
    if error.len > 0: return errorOutput(error)
    return okTextOutput("Stop requested for shell task #" & $id & ".")
  else:
    return errorOutput("Unknown shell task action: " & action)

proc shellRecoveryHint*(exitCode: int, output: string): string =
  if exitCode == 127 or "command not found" in output:
    return "[hint] Command not found (exit 127). Verify the executable is installed or use an available alternative tool instead of retrying."
  if "Operation not permitted" in output or "Read-only file system" in output:
    return "[hint] Operation denied by sandbox. Keep temporary files inside the workspace or $TMPDIR (not /tmp), and use web_fetch for HTTP requests if shell networking is restricted."
  if "HTTP/1.1 401" in output or "HTTP/1.1 403" in output or "HTTP/2 401" in output or "HTTP/2 403" in output:
    return "[hint] Endpoint returned HTTP 401/403 (unauthorized/forbidden). Try another legitimate public source instead of retrying the same URL."
  ""

proc execShellCommon(shellKind: string, exe: string, baseArgs: seq[string], args: JsonNode, ctx: ToolContext): ToolOutput =
  let action = args{"action"}.getStr("run")
  if action != "run":
    return manageShellTask(ctx.shellTasks, action, args)
  let background = args{"background"}.getBool()
  let usePty = args{"pty"}.getBool()
  let stdinInput = args{"input"}.getStr("")
  if background and ctx.shellTasks.isNil:
    return errorOutput("Background shell tasks are unavailable in this run.")
  if background and usePty:
    return errorOutput("Cannot combine background=true with pty=true.")
  let rawCmd = args{"command"}.getStr("").strip()
  if rawCmd.len == 0:
    return errorOutput("Missing required parameter: command")
  if exe.len == 0:
    return errorOutput(shellKind & " executable was not found on this system.")

  let timeoutSec = if args.hasKey("timeout") and args["timeout"].kind in {JInt, JFloat}:
    args["timeout"].getFloat()
  else:
    0.0
  if not (timeoutSec >= 0.0 and timeoutSec < Inf):
    return errorOutput("Invalid timeout: must be a positive number of seconds")

  let fullCmd = if ctx.settings.shellCommandPrefix.len > 0 and shellKind == "bash":
    ctx.settings.shellCommandPrefix & "\n" & rawCmd
  else:
    rawCmd

  if not dirExists(ctx.cwd):
    return errorOutput("Working directory does not exist: " & ctx.cwd)

  try:
    let deny = ctx.security.checkShellExecution(rawCmd)
    if deny.len > 0:
      return errorOutput(deny)
    let argv = baseArgs & @[fullCmd]
    let (spawnExe, spawnArgs) = ctx.security.wrapProcess(exe, argv, ctx.cwd)
    let env = buildChildEnv(ctx)
    if background:
      if ctx.abort.pollAbort(): return errorOutput("Command aborted by user")
      let id = ctx.shellTasks.start(rawCmd, spawnExe, ctx.cwd, spawnArgs, env, timeoutSec,
        redactSecrets = ctx.settings.safety.redactSecrets)
      return okTextOutput($(%*{"id": id, "status": "running"}))
    let spillDir = if not ctx.security.isNil and ctx.security.sandboxTempDir.len > 0:
        ctx.security.sandboxTempDir
      else: ""
    let spill = newShellSpillCapture(shellKind, ctx.settings.safety, tempDir = spillDir)
    let res = try:
      if usePty:
        runProcessPtyCapture(spawnExe, spawnArgs, ctx.cwd, env, timeoutSec, ctx.abort,
          stdinPayload = stdinInput,
          onOutput = proc(chunk: string) =
            spill.feedShellSpill(chunk)
            if not ctx.onOutput.isNil:
              ctx.onOutput(chunk),
          captureOutput = false)
      else:
        runProcessCapture(spawnExe, spawnArgs, ctx.cwd, env, timeoutSec, ctx.abort,
          stdinPayload = stdinInput,
          onOutput = proc(chunk: string) =
            spill.feedShellSpill(chunk)
            if not ctx.onOutput.isNil:
              ctx.onOutput(chunk),
          captureOutput = false)
    except CatchableError:
      spill.discardShellSpill()
      raise
    let captured = try:
      spill.finishShellSpill()
    except CatchableError:
      spill.discardShellSpill()
      raise
    if res.aborted:
      spill.discardShellSpill()
      return errorOutput("Command aborted by user")
    if res.timedOut:
      var msg = "Command timed out after " & $timeoutSec & "s."
      if captured.content.len > 0:
        msg.add("\nPartial output:\n" & captured.content)
        if captured.fullPath.len > 0:
          msg.add("\n[Full partial output saved to " & captured.fullPath &
                  "; page through it with read(offset/limit) or search it with grep.]")
      return ToolOutput(content: @[textBlock(msg)], isError: true, fullOutputPath: captured.fullPath)

    var rendered = if captured.content.len > 0: captured.content else: "(no command output)"
    if captured.truncated:
      rendered.add("\n\n[Output truncated: showing " & $captured.shownLines & " of " & $captured.totalLines &
                   " lines (" & $captured.totalBytes & " bytes)." &
                   (if captured.fullPath.len > 0: " Full output saved to " & captured.fullPath &
                    "; page through it with read(offset/limit) or search it with grep." else: "") & "]")
    if res.exitCode != 0:
      rendered.add("\n[Command exited with code " & $res.exitCode & "]")
      let hint = shellRecoveryHint(res.exitCode, rendered)
      if hint.len > 0:
        rendered.add("\n" & hint)
      return ToolOutput(content: @[textBlock(rendered)], isError: true,
        fullOutputPath: captured.fullPath)
    return okTextOutput(rendered, fullPath = captured.fullPath)
  except CatchableError as e:
    return errorOutput("Failed to execute " & shellKind & ": " & e.msg)

proc execBashTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let (exe, baseArgs) = resolveBashShell(ctx.settings.shellPath)
  execShellCommon("bash", exe, baseArgs, args, ctx)

proc execPowerShellTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let (exe, baseArgs) = resolvePowerShellExe()
  execShellCommon("powershell", exe, baseArgs, args, ctx)

proc prepareUserShell(command, cwd: string, settings: NiyaSettings, policy: SecurityPolicy):
    tuple[exe: string, args: seq[string]] =
  let (exe, args) = resolveBashShell(settings.shellPath)
  if exe.len == 0:
    raise newException(IOError, "bash executable was not found on this system")
  policy.wrapProcess(exe, args & @[command], cwd)

proc startUserShellTask*(manager: ShellTaskManager, command, cwd: string, settings: NiyaSettings,
                         policy: SecurityPolicy, prompt: PermissionPromptCallback): int =
  let deny = policy.checkShellExecution(command, prompt)
  if deny.len > 0:
    raise newException(IOError, deny)
  let (exe, args) = prepareUserShell(command, cwd, settings, policy)
  manager.start(command, exe, cwd, args, buildShellEnv(settings, policy),
    redactSecrets = settings.safety.redactSecrets)

proc runUserShell*(command, cwd: string, settings: NiyaSettings, policy: SecurityPolicy,
                   abort: AbortFlag, timeoutSec = 0.0,
                   onOutput: proc(delta: string) {.closure.} = nil):
    tuple[output: string, exitCode: int, timedOut: bool, aborted: bool, wallSec: float] =
  let (exe, args) = prepareUserShell(command, cwd, settings, policy)
  runProcessCapture(exe, args, cwd, buildShellEnv(settings, policy), timeoutSec, abort, onOutput = onOutput)

proc runPassthroughUserShell*(command, cwd: string, settings: NiyaSettings,
                              policy: SecurityPolicy,
                              prompt: PermissionPromptCallback = nil): int =
  ## Run an interactive command (or login/interactive shell when `command` is empty)
  ## attached directly to the parent terminal. Caller must suspend/resume TUI modes.
  let cleaned = command.strip()
  let checkCmd = if cleaned.len > 0: cleaned else: "(interactive shell)"
  let deny = policy.checkShellExecution(checkCmd, prompt)
  if deny.len > 0:
    raise newException(IOError, deny)
  var exe: string
  var args: seq[string]
  if cleaned.len > 0:
    (exe, args) = prepareUserShell(cleaned, cwd, settings, policy)
  else:
    when defined(windows):
      let (bashExe, _) = resolveBashShell(settings.shellPath)
      if bashExe.len > 0:
        exe = bashExe
        args = @[]
      else:
        exe = "cmd.exe"
        args = @[]
    else:
      let configured = settings.shellPath.strip()
      let preferred = if configured.len > 0: configured else: getEnv("SHELL")
      exe = if preferred.len > 0: preferred else: "/bin/sh"
      args = @[]
    (exe, args) = policy.wrapProcess(exe, args, cwd)
  runInteractiveTtyCommand(exe, args, cwd, buildShellEnv(settings, policy))

proc runInteractiveUserShell*(command, cwd: string, settings: NiyaSettings, policy: SecurityPolicy,
                              abort: AbortFlag, onOutput: proc(delta: string) {.closure.} = nil):
    tuple[output: string, exitCode: int, timedOut: bool, aborted: bool, wallSec: float] =
  ## Load user aliases for commands typed at the prompt. Automation and sandboxed commands keep their existing shell.
  when not defined(windows):
    if policy.isNil or policy.sandboxMode == sandboxOff:
      let configured = settings.shellPath.strip()
      let preferred = if configured.len > 0: configured else: getEnv("SHELL")
      let shell = if preferred.isAbsolute:
        (if fileExists(preferred): preferred else: "")
      elif preferred.len > 0 and DirSep notin preferred: findExe(preferred)
      else: ""
      let shellName = extractFilename(shell)
      if shellName in ["bash", "zsh"]:
        # Ignore prompt/plugin startup output once the shell reaches the user's command.
        let marker = "\x1eNi-shell-" & $getMonoTime().ticks & "\x1f"
        let script = "builtin printf '%s\\n' " & quoteShell(marker) & "\n" & command
        # The captured child is in its own process group, behind the TUI.
        let args = if shellName == "zsh": @["-o", "NO_MONITOR", "-ic", script]
          else: @["+m", "-ic", script]
        let boundary = marker & "\n"
        var startupTail = ""
        var started = false
        proc forwardCommandOutput(delta: string) =
          if started:
            onOutput(delta)
            return
          startupTail.add(delta)
          let index = startupTail.find(boundary)
          if index >= 0:
            started = true
            let first = index + boundary.len
            if first < startupTail.len:
              onOutput(startupTail[first .. ^1])
            startupTail.setLen(0)
          elif startupTail.len >= boundary.len:
            startupTail = startupTail[startupTail.len - boundary.len + 1 .. ^1]
        let forward = if onOutput.isNil: nil else: forwardCommandOutput
        result = runProcessCapture(shell, args, cwd, buildShellEnv(settings, policy), 0, abort, onOutput = forward)
        let start = result.output.find(boundary)
        if start >= 0:
          result.output = result.output[start + boundary.len .. ^1]
        elif not onOutput.isNil and result.output.len > 0:
          onOutput(result.output)
        return
  runUserShell(command, cwd, settings, policy, abort, onOutput = onOutput)

# 5. `ls` tool

proc execLsTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let rel = args{"path"}.getStr(".")
  let limit = max(1, args{"limit"}.getInt(500))
  let dirPath = resolvePathFrom(rel, ctx.cwd)
  let deny = ctx.security.checkFileRead(dirPath)
  if deny.len > 0:
    return errorOutput(deny)
  if not dirExists(dirPath):
    if fileExists(dirPath):
      return errorOutput("Not a directory: " & rel)
    return errorOutput("Path not found: " & rel)

  var names: seq[string] = @[]
  try:
    for kind, full in walkDir(dirPath):
      let base = extractFilename(full)
      let suffix = if kind in {pcDir, pcLinkToDir}: "/" else: ""
      names.add(base & suffix)
  except CatchableError as e:
    return errorOutput("Cannot read directory " & rel & ": " & e.msg)

  names.sort(proc(a, b: string): int = cmpIgnoreCase(a, b))
  if names.len == 0:
    return okTextOutput("(empty directory)")

  let hitLimit = names.len > limit
  let shown = if hitLimit: names[0 ..< limit] else: names
  let trunc = truncateHead(shown.join("\n"), maxLines = high(int))
  var outStr = trunc.content
  if hitLimit:
    outStr.add("\n\n[" & $limit & " entries limit reached. Use limit=" & $(limit * 2) & " for more]")
  elif trunc.truncated:
    outStr.add("\n\n[50KB output limit reached]")
  okTextOutput(outStr)

# 6. `find` tool (uses `fd` when installed, with pure-Nim recursive glob walker fallback!)

proc shouldSkipWalkDir(name: string): bool =
  name in [".git", "node_modules", ".hg", ".svn", "nimcache"]

proc walkProjectFilesPureNim(searchRoot, pattern: string, maxResults: int, ctx: ToolContext): seq[string] =
  var stack: seq[string] = @[searchRoot]
  var visitedDirs = initHashSet[string]()
  let rootCanon = safeCanonicalPath(searchRoot)
  if rootCanon.len > 0:
    visitedDirs.incl(rootCanon)
  while stack.len > 0 and result.len < maxResults:
    if ctx.abort.pollAbort():
      break
    let cur = stack.pop()
    var subDirs: seq[string] = @[]
    var files: seq[string] = @[]
    try:
      for kind, p in walkDir(cur):
        if ctx.security.checkFileRead(p).len > 0:
          continue
        let name = extractFilename(p)
        if kind in {pcDir, pcLinkToDir}:
          if not shouldSkipWalkDir(name):
            let canon = safeCanonicalPath(p)
            if canon.len > 0 and canon notin visitedDirs:
              visitedDirs.incl(canon)
              subDirs.add(p)
        elif kind in {pcFile, pcLinkToFile}:
          files.add(p)
    except CatchableError:
      continue

    subDirs.sort(proc(a, b: string): int = cmpIgnoreCase(b, a)) # reversed for LIFO stack
    files.sort(proc(a, b: string): int = cmpIgnoreCase(a, b))
    for d in subDirs:
      stack.add(d)
    for f in files:
      let rel = relativePath(f, searchRoot).replace('\\', '/')
      if matchGlob(pattern, rel):
        result.add(rel)
        if result.len >= maxResults:
          break

proc execFindTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let pattern = args{"pattern"}.getStr("").strip()
  if pattern.len == 0:
    return errorOutput("Missing required parameter: pattern")
  let relDir = args{"path"}.getStr(".")
  let limit = max(1, args{"limit"}.getInt(1000))
  let searchRoot = resolvePathFrom(relDir, ctx.cwd)
  let deny = ctx.security.checkFileRead(searchRoot)
  if deny.len > 0:
    return errorOutput(deny)
  if not dirExists(searchRoot) and not fileExists(searchRoot):
    return errorOutput("Path not found: " & relDir)

  let matches = walkProjectFilesPureNim(searchRoot, pattern, limit + 1, ctx)
  if not ctx.abort.isNil and ctx.abort.aborted:
    return errorOutput("Operation aborted")
  if matches.len == 0:
    return okTextOutput("No files found matching pattern")

  let hitLimit = matches.len > limit
  let slice = if hitLimit: matches[0 ..< limit] else: matches
  let trunc = truncateHead(slice.join("\n"), maxLines = high(int))
  var outStr = trunc.content
  if hitLimit:
    outStr.add("\n\n[" & $limit & " results limit reached]")
  elif trunc.truncated:
    outStr.add("\n\n[50KB output limit reached]")
  okTextOutput(outStr)

# 7. `grep` tool (uses `rg` when available on PATH, with pure-Nim search fallback for Windows/minimal systems)

proc clipGrepLine(s: string): string =
  if s.len <= GrepMaxLineChars: s
  else: s[0 ..< utf8BoundaryBefore(s, GrepMaxLineChars)] & "...[truncated]"

proc execGrepPureNim(
  pattern, searchPath, globPat: string,
  ignoreCase, contextCount, limit: int,
  ctx: ToolContext
): ToolOutput =
  let needle = if ignoreCase != 0: pattern.toLowerAscii() else: pattern
  let files = if fileExists(searchPath):
    @[searchPath]
  else:
    let rels = walkProjectFilesPureNim(searchPath, if globPat.len > 0: globPat else: "*", 10_000, ctx)
    var fulls: seq[string] = @[]
    for r in rels:
      fulls.add(searchPath / r)
    fulls

  var outLines: seq[string] = @[]
  var matches = 0
  var hitLimit = false

  let searchIsDir = dirExists(searchPath)
  for fp in files:
    if ctx.abort.pollAbort():
      return errorOutput("Operation aborted")
    var raw = ""
    try:
      raw = readFile(fp)
    except CatchableError:
      continue
    if looksBinary(raw):
      continue
    if ignoreCase == 0 and needle notin raw:
      continue
    let lines = raw.replace("\r\n", "\n").split('\n')
    let disp = if searchIsDir: relativePath(fp, searchPath).replace('\\', '/') else: extractFilename(fp)
    for idx, line in lines.pairs:
      let hay = if ignoreCase != 0: line.toLowerAscii() else: line
      if needle in hay:
        inc matches
        if matches > limit:
          hitLimit = true
          break
        let startCtx = max(0, idx - contextCount)
        let endCtx = min(lines.high, idx + contextCount)
        for c in startCtx .. endCtx:
          let sep = if c == idx: ":" else: "-"
          outLines.add(disp & sep & $(c + 1) & sep & " " & clipGrepLine(lines[c]))
    if hitLimit:
      break

  if matches == 0:
    return okTextOutput("No matches found")
  let trunc = truncateHead(outLines.join("\n"), maxLines = high(int))
  var text = trunc.content
  if hitLimit:
    text.add("\n\n[" & $limit & " matches limit reached]")
  elif trunc.truncated:
    text.add("\n\n[50KB output limit reached]")
  okTextOutput(text)

proc execGrepTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let pattern = args{"pattern"}.getStr("")
  if pattern.len == 0:
    return errorOutput("Missing required parameter: pattern")
  let relDir = args{"path"}.getStr(".")
  let globPat = args{"glob"}.getStr("")
  let ignoreCase = args{"ignoreCase"}.getBool(false)
  let literal = args{"literal"}.getBool(false)
  let ctxLines = max(0, args{"context"}.getInt(0))
  let limit = max(1, args{"limit"}.getInt(100))

  let searchPath = resolvePathFrom(relDir, ctx.cwd)
  let deny = ctx.security.checkFileRead(searchPath)
  if deny.len > 0:
    return errorOutput(deny)
  if not dirExists(searchPath) and not fileExists(searchPath):
    return errorOutput("Path not found: " & relDir)

  let rgExe = if not ctx.security.isNil and (ctx.security.workspaceReadsOnly or
      ctx.security.rules.deny.len > 0 or ctx.security.rules.ask.len > 0): "" else: findExe("rg")
  if rgExe.len == 0:
    return execGrepPureNim(pattern, searchPath, globPat, (if ignoreCase: 1 else: 0), ctxLines, limit, ctx)

  let isDir = dirExists(searchPath)
  var rgArgs = @["--no-config", "--line-number", "--color=never", "--hidden"]
  if ignoreCase: rgArgs.add("--ignore-case")
  if literal: rgArgs.add("--fixed-strings")
  if globPat.len > 0:
    var cleanGlob = globPat
    while cleanGlob.startsWith("./"):
      cleanGlob = cleanGlob[2 .. ^1]
    rgArgs.add(["--glob", cleanGlob])
  if ctxLines > 0:
    rgArgs.add(["--context", $ctxLines])
  rgArgs.add(["--", pattern, (if isDir: "." else: searchPath)])

  let runDir = if isDir: searchPath else: parentDir(searchPath)
  let (spawnExe, spawnArgs) = ctx.security.wrapProcess(rgExe, rgArgs, runDir)
  let res = runProcessCapture(spawnExe, spawnArgs, runDir, buildChildEnv(ctx), 30.0, ctx.abort)
  if res.aborted:
    return errorOutput("Operation aborted")
  if res.exitCode == 1 and res.output.strip().len == 0:
    return okTextOutput("No matches found")
  if res.exitCode > 1:
    return errorOutput("grep error: " & res.output.strip())

  var formatted: seq[string] = @[]
  let maxLines = limit * max(1, ctxLines * 2 + 1)
  var hitLimit = false
  for rawLine in res.output.replace("\r\n", "\n").split('\n'):
    if rawLine.len == 0:
      continue
    if formatted.len >= maxLines:
      hitLimit = true
      break
    var line = rawLine
    if line.startsWith("./"):
      line = line[2 .. ^1]
    formatted.add(clipGrepLine(line))

  if formatted.len == 0:
    return okTextOutput("No matches found")
  let trunc = truncateHead(formatted.join("\n"), maxLines = high(int))
  var finalOut = trunc.content
  if hitLimit:
    finalOut.add("\n\n[" & $limit & " matches limit reached]")
  elif trunc.truncated:
    finalOut.add("\n\n[50KB output limit reached]")
  okTextOutput(finalOut)

# 8. `ask_question` tool (interactive option selector + custom answer support)

proc parseAskQuestions*(args: JsonNode): seq[AskQuestionItem] =
  if args.isNil or args.kind != JObject:
    return @[]
  var qArr = args{"questions"}
  # Also allow single-question shorthand { question: "...", options: [...] }
  if qArr.isNil and args.hasKey("question"):
    qArr = newJArray()
    qArr.add(args)
  if qArr.isNil or qArr.kind != JArray:
    return @[]

  for idx, qnode in qArr.elems.pairs:
    if qnode.kind != JObject:
      continue
    let qText = qnode{"question"}.getStr("").strip()
    if qText.len == 0:
      continue
    var opts: seq[QuestionOption] = @[]
    if qnode.hasKey("options") and qnode["options"].kind == JArray:
      for optNode in qnode["options"].items:
        if optNode.kind == JString:
          let lbl = optNode.getStr().strip()
          if lbl.len > 0:
            opts.add(QuestionOption(label: lbl, description: ""))
        elif optNode.kind == JObject:
          let lbl = optNode{"label"}.getStr(optNode{"title"}.getStr("")).strip()
          let desc = optNode{"description"}.getStr("").strip()
          if lbl.len > 0:
            opts.add(QuestionOption(label: lbl, description: desc))
    result.add(AskQuestionItem(
      id: qnode{"id"}.getStr("q" & $(idx + 1)),
      header: qnode{"header"}.getStr(""),
      question: qText,
      options: opts,
      multiSelect: qnode{"multiSelect"}.getBool(qnode{"is_multi_select"}.getBool(false)),
      allowOther: qnode{"allowOther"}.getBool(true)
    ))

proc execAskQuestionTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let questions = parseAskQuestions(args)
  if questions.len == 0:
    return errorOutput("ask_question requires at least one question with a non-empty `question` string.")
  if ctx.askQuestion.isNil:
    return errorOutput("Interactive user prompt is unavailable in non-interactive mode (--print / --mode json). State any assumption clearly or proceed with the safest default.")

  let answers = ctx.askQuestion(questions)
  var outArr = newJArray()
  for ans in answers:
    var selArr = newJArray()
    for s in ans.selected:
      selArr.add(%s)
    var obj = %*{
      "id": ans.id,
      "question": ans.question,
      "selected": selArr,
      "cancelled": ans.cancelled
    }
    if ans.customText.len > 0:
      obj["customText"] = %ans.customText
    outArr.add(obj)

  okTextOutput($(%*{ "answers": outArr }))

# 9. `tool_search` tool (discovers and activates deferred/codemode MCP tools)

proc scoreToolMatch(queryTerms: seq[string], tool: AgentTool): float =
  let nameLow = tool.name.toLowerAscii()
  let descLow = tool.description.toLowerAscii()
  let nsLow = tool.namespace.toLowerAscii()
  for term in queryTerms:
    if term.len == 0:
      continue
    if term == nameLow:
      result += 12.0
    elif term in nameLow:
      result += 6.0
    if term in nsLow:
      result += 3.0
    if term in descLow:
      result += 2.5

proc activateDeferredTool*(reg: ToolRegistry, name: string) =
  ## Activate a discovered/lazy tool and append it to the tail of `toolOrder`
  ## so existing active tool schema indices never shift.
  reg.activeNames.incl(name)
  if name notin reg.toolOrder:
    reg.toolOrder.add(name)

proc makeToolSearchTool*(reg: ToolRegistry): AgentTool =
  AgentTool(
    name: "tool_search",
    description: "Search indirect/deferred tools (such as MCP server tools) by keyword and activate matches so you can call them directly in your next turn.",
    snippet: "Search and load deferred MCP tools by keyword",
    guidelines: @["Use tool_search to discover and load tools from listed MCP servers before calling them."],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "query": { "type": "string", "description": "Keywords describing the tool capability you need" },
        "namespace": { "type": "string", "description": "Optional MCP server name filter" },
        "limit": { "type": "integer", "description": "Maximum tools to load (default: 8)" }
      },
      "required": ["query"]
    },
    execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput =
      let query = args{"query"}.getStr("").strip().toLowerAscii()
      let nsFilter = args{"namespace"}.getStr("").strip().toLowerAscii().replace("-", "_")
      let limit = clamp(args{"limit"}.getInt(8), 1, 25)
      if query.len == 0:
        return errorOutput("query must not be empty")
      if not ctx.security.isNil and
          (ctx.security.workspaceReadsOnly or ctx.security.sandboxMode == sandboxReadOnly):
        return errorOutput("tool_search cannot activate external tools in read-only mode.")
      if not ctx.mcpRefresh.isNil:
        ctx.mcpRefresh()
      if not ctx.mcpEnsureLazyConnected.isNil:
        ctx.mcpEnsureLazyConnected()
      if not ctx.mcpRefresh.isNil:
        ctx.mcpRefresh()

      var terms: seq[string] = @[]
      for part in query.split({' ', '\t', '_', '-', '/', '.'}):
        if part.len > 0:
          terms.add(part)
      if terms.len == 0:
        terms.add(query)

      var scored: seq[tuple[score: float, tool: AgentTool]] = @[]
      for tname, tool in reg.tools.pairs:
        if tool.exposure == teHidden:
          continue
        let isLazyDirect = not ctx.mcpIsLazyDirectTool.isNil and ctx.mcpIsLazyDirectTool(tname)
        if tname notin reg.discoverableNames:
          if not isLazyDirect or tname notin reg.activeNames:
            continue
        if nsFilter.len > 0:
          let normNs = tool.namespace.toLowerAscii().replace("-", "_")
          if nsFilter notin normNs and normNs notin nsFilter:
            continue
        let sc = scoreToolMatch(terms, tool)
        if sc > 0.0:
          scored.add((sc, tool))

      scored.sort(proc(a, b: tuple[score: float, tool: AgentTool]): int = cmp(b.score, a.score))
      if scored.len == 0:
        return okTextOutput("No matching tools found for query: " & query)

      let count = min(limit, scored.len)
      var activated: seq[string] = @[]
      var lines: seq[string] = @["Loaded " & $count & " tool(s) for direct invocation:"]
      for i in 0 ..< count:
        let t = scored[i].tool
        reg.activateDeferredTool(t.name)
        activated.add(t.name)
        lines.add("- " & t.name & ": " & t.description)
      lines.add("\n<system-reminder>\nActivated deferred tool(s) for direct tool_call invocation in subsequent turns: " &
        activated.join(", ") & ".\n</system-reminder>")

      ToolOutput(
        content: @[textBlock(lines.join("\n"))],
        isError: false,
        activatedTools: activated
      )
  )

# ToolRegistry construction and loadout preparation

proc splitTopLevel(s: string, delim: char): seq[string] =
  var bracketDepth = 0
  var braceDepth = 0
  var start = 0
  for i, ch in s:
    case ch
    of '[': inc bracketDepth
    of ']':
      if bracketDepth > 0: dec bracketDepth
    of '{': inc braceDepth
    of '}':
      if braceDepth > 0: dec braceDepth
    else:
      if ch == delim and bracketDepth == 0 and braceDepth == 0:
        result.add(s[start ..< i])
        start = i + 1
  result.add(s[start .. ^1])

proc findMatchingDelim(s: string, openPos: int, openCh, closeCh: char): int =
  var depth = 0
  for i in openPos ..< s.len:
    if s[i] == openCh:
      inc depth
    elif s[i] == closeCh:
      dec depth
      if depth == 0:
        return i
  -1

proc findTopLevelChar(s: string, target: char): int =
  var bracketDepth = 0
  var braceDepth = 0
  for i, ch in s:
    case ch
    of '[': inc bracketDepth
    of ']':
      if bracketDepth > 0: dec bracketDepth
    of '{': inc braceDepth
    of '}':
      if braceDepth > 0: dec braceDepth
    else:
      if ch == target and bracketDepth == 0 and braceDepth == 0:
        return i
  -1

proc parseNonNegIntOpt(s: string, defaultVal: int): tuple[ok: bool, val: int] =
  let trimmed = s.strip()
  if trimmed.len == 0:
    return (true, defaultVal)
  try:
    let v = parseInt(trimmed)
    if v < 0:
      return (false, 0)
    (true, v)
  except ValueError:
    (false, 0)

proc isIntLiteral(s: string): bool =
  let trimmed = s.strip()
  if trimmed.len == 0:
    return false
  try:
    discard parseInt(trimmed)
    true
  except ValueError:
    false

proc projectFieldsOnNode(node: JsonNode, specs: seq[tuple[alias, path: string]]): Option[JsonNode] =
  if node.isNil or specs.len == 0:
    return none(JsonNode)
  var obj = newJObject()
  for spec in specs:
    let sel = selectJsonPath(node, spec.path)
    if sel.isSome:
      obj[spec.alias] = sel.get()
  if obj.len == 0:
    return none(JsonNode)
  some(obj)

proc projectFields(cur: JsonNode, specs: seq[tuple[alias, path: string]]): Option[JsonNode] =
  if cur.isNil or specs.len == 0:
    return none(JsonNode)
  if cur.kind == JObject:
    return projectFieldsOnNode(cur, specs)
  if cur.kind == JArray:
    var arr = newJArray()
    for elem in cur.items:
      let projected = projectFieldsOnNode(elem, specs)
      if projected.isSome:
        arr.add(projected.get())
    if cur.len > 0 and arr.len == 0:
      return none(JsonNode)
    return some(arr)
  none(JsonNode)

proc selectJsonPath*(root: JsonNode, exprIn: string): Option[JsonNode] =
  let expr = exprIn.strip()
  if expr.len == 0:
    return some(root)
  let topParts = splitTopLevel(expr, ',')
  if topParts.len > 1:
    var specs: seq[tuple[alias, path: string]] = @[]
    for rawPart in topParts:
      let p = rawPart.strip()
      if p.len > 0:
        specs.add((alias: p, path: p))
    return projectFieldsOnNode(root, specs)

  var cur = root
  var i = 0
  while i < expr.len:
    if expr[i] == '.':
      inc i
      continue
    if expr[i] == '{':
      let closeIdx = findMatchingDelim(expr, i, '{', '}')
      if closeIdx < 0 or cur.isNil:
        return none(JsonNode)
      let inner = expr[i + 1 ..< closeIdx].strip()
      if inner.len == 0:
        return none(JsonNode)
      var specs: seq[tuple[alias, path: string]] = @[]
      for rawPart in splitTopLevel(inner, ','):
        let part = rawPart.strip()
        if part.len == 0:
          continue
        let colon = findTopLevelChar(part, ':')
        if colon >= 0:
          let alias = part[0 ..< colon].strip()
          let subPath = part[colon + 1 .. ^1].strip()
          if alias.len == 0 or subPath.len == 0:
            return none(JsonNode)
          specs.add((alias: alias, path: subPath))
        else:
          specs.add((alias: part, path: part))
      let projected = projectFields(cur, specs)
      if projected.isNone:
        return none(JsonNode)
      cur = projected.get()
      i = closeIdx + 1
      continue
    if expr[i] == '[':
      let closeIdx = findMatchingDelim(expr, i, '[', ']')
      if closeIdx < 0 or cur.isNil:
        return none(JsonNode)
      let inner = expr[i + 1 ..< closeIdx].strip()
      if inner.len == 0:
        return none(JsonNode)
      let listParts = splitTopLevel(inner, ',')
      let colon = if listParts.len == 1: findTopLevelChar(inner, ':') else: -1
      if listParts.len == 1 and colon >= 0:
        if cur.kind != JArray:
          return none(JsonNode)
        let leftParsed = parseNonNegIntOpt(inner[0 ..< colon], 0)
        let rightParsed = parseNonNegIntOpt(inner[colon + 1 .. ^1], cur.len)
        if not leftParsed.ok or not rightParsed.ok:
          return none(JsonNode)
        let lo = min(leftParsed.val, cur.len)
        let hi = min(rightParsed.val, cur.len)
        var sliced = newJArray()
        for k in lo ..< hi:
          sliced.add(cur[k])
        cur = sliced
      elif listParts.len == 1 and isIntLiteral(inner):
        if cur.kind != JArray:
          return none(JsonNode)
        let idx = parseInt(inner)
        if idx < 0 or idx >= cur.len:
          return none(JsonNode)
        cur = cur[idx]
      else:
        var specs: seq[tuple[alias, path: string]] = @[]
        for rawPart in listParts:
          let p = rawPart.strip()
          if p.len > 0:
            specs.add((alias: p, path: p))
        let projected = projectFields(cur, specs)
        if projected.isNone:
          return none(JsonNode)
        cur = projected.get()
      i = closeIdx + 1
      continue
    var endPos = i
    while endPos < expr.len and expr[endPos] notin {'.', '[', '{'}:
      inc endPos
    let key = expr[i ..< endPos]
    if key.len == 0 or cur.isNil:
      return none(JsonNode)
    if cur.kind == JObject:
      if not cur.hasKey(key):
        return none(JsonNode)
      cur = cur[key]
    elif cur.kind == JArray:
      var projected = newJArray()
      for elem in cur.items:
        if elem.kind == JObject and elem.hasKey(key):
          projected.add(elem[key])
      if cur.len > 0 and projected.len == 0:
        return none(JsonNode)
      cur = projected
    else:
      return none(JsonNode)
    i = endPos
  some(cur)

proc stripHtmlToText(html: string): string =
  var outStr = newStringOfCap(html.len)
  var i = 0
  var skipTag = ""
  while i < html.len:
    if skipTag.len > 0:
      let pos = html.toLowerAscii().find(skipTag, start = i)
      if pos < 0: break
      i = pos + skipTag.len
      skipTag = ""
      continue
    if html[i] == '<':
      let closePos = html.find('>', start = i + 1)
      if closePos < 0: break
      let tag = html[i + 1 ..< closePos].strip().toLowerAscii()
      if tag.startsWith("script"): skipTag = "</script>"
      elif tag.startsWith("style"): skipTag = "</style>"
      elif tag.startsWith("br") or tag.startsWith("p") or tag.startsWith("/p") or
          tag.startsWith("div") or tag.startsWith("li") or tag.startsWith("h"):
        if outStr.len > 0 and outStr[^1] != '\n':
          outStr.add('\n')
      i = closePos + 1
      continue
    outStr.add(html[i])
    inc i
  var lines: seq[string] = @[]
  for rawLine in outStr.splitLines():
    let cleaned = rawLine.splitWhitespace().join(" ").strip()
    if cleaned.len > 0:
      lines.add(cleaned)
  lines.join("\n")

proc collectCandidateUrls*(args: JsonNode): seq[string] =
  var seen = initHashSet[string]()
  let single = args{"url"}.getStr("").strip()
  if single.len > 0 and single notin seen:
    seen.incl(single)
    result.add(single)
  let urlsNode = args{"urls"}
  if not urlsNode.isNil and urlsNode.kind == JArray:
    for item in urlsNode.items:
      let u = item.getStr("").strip()
      if u.len > 0 and u notin seen and result.len < 6:
        seen.incl(u)
        result.add(u)

type
  RawHttpFetchResult* = object
    status*: int
    headers*: HttpHeaders
    body*: string

  RawHttpFetchProc* = proc(url: string, headers: HttpHeaders, timeoutMs: int): RawHttpFetchResult {.gcsafe.}

proc newProxiedHttpClient(url, configuredProxy: string, timeoutMs: int): HttpClient =
  let proxyUrl = resolveEffectiveProxy(url, configuredProxy)
  if proxyUrl.len == 0: checkPublicResolution(parseUri(url).hostname)
  let proxy = if proxyUrl.len > 0: newProxy(proxyUrl) else: nil
  newHttpClient(
    userAgent = "Mozilla/5.0 (compatible; niya-agent/1.0)",
    maxRedirects = 0,
    maxBodySize = 8 * 1024 * 1024,
    timeout = timeoutMs,
    proxy = proxy
  )

proc resolveRedirectTarget*(baseUrl, location: string): string =
  let loc = location.strip()
  if loc.len == 0:
    return ""
  if loc.startsWith("//"):
    let baseScheme = parseUri(baseUrl).scheme
    return (if baseScheme.len > 0: baseScheme else: "https") & ":" & loc
  let locUri = parseUri(loc)
  if locUri.scheme.len > 0:
    return loc
  $combine(parseUri(baseUrl), locUri)

proc validatePublicHttpUrl*(rawUrl: string): string =
  if rawUrl.contains({chr(0)..chr(32), chr(127)}): return "invalid URL character"
  let parsed = parseUri(rawUrl)
  if parsed.scheme.toLowerAscii() notin ["http", "https"]:
    return "only http:// and https:// URLs are supported"
  if parsed.hostname.len == 0:
    return "URL has no host"
  if isPrivateHost(parsed.hostname):
    return "refusing to fetch private/loopback host: " & parsed.hostname
  ""

proc httpGetWithSafeRedirects*(
  initialUrl: string,
  reqHeaders: HttpHeaders,
  timeoutMs: int,
  toolKind: string,
  security: SecurityPolicy = nil,
  abort: AbortFlag = nil,
  cancelFlag: ptr Atomic[bool] = nil,
  transport: RawHttpFetchProc = nil,
  maxHops = MaxSafeHttpRedirects, configuredProxy = ""
): tuple[ok: bool, finalUrl: string, status: int, headers: HttpHeaders, body, errMsg: string] =
  var curUrl = initialUrl
  for hop in 0 .. maxHops:
    if (not abort.isNil and abort.pollAbort()) or
        (not cancelFlag.isNil and cancelFlag[].load(moAcquire)):
      return (false, curUrl, 0, nil, "", "cancelled")
    let urlErr = validatePublicHttpUrl(curUrl)
    if urlErr.len > 0:
      return (false, curUrl, 0, nil, "", urlErr)
    if not security.isNil:
      let netDeny = security.checkNetworkAccess(toolKind, curUrl)
      if netDeny.len > 0:
        return (false, curUrl, 0, nil, "", netDeny)
    var fetched: RawHttpFetchResult
    try:
      if not transport.isNil:
        fetched = transport(curUrl, reqHeaders, timeoutMs)
      else:
        let client = newProxiedHttpClient(curUrl, configuredProxy, timeoutMs)
        defer: client.close()
        client.headers = reqHeaders
        let resp = client.get(curUrl)
        fetched = RawHttpFetchResult(
          status: resp.code.int,
          headers: resp.headers,
          body: resp.body
        )
    except CatchableError as e:
      return (false, curUrl, 0, nil, "", e.msg)

    if fetched.status in [301, 302, 303, 307, 308]:
      let loc = if fetched.headers.isNil: "" else: fetched.headers.getOrDefault("location").strip()
      if loc.len == 0:
        return (true, curUrl, fetched.status, fetched.headers, fetched.body, "")
      if hop >= maxHops:
        return (false, curUrl, fetched.status, fetched.headers, "",
          "too many redirects (exceeded " & $maxHops & " hops)")
      curUrl = resolveRedirectTarget(curUrl, loc)
      continue

    return (true, curUrl, fetched.status, fetched.headers, fetched.body, "")
  (false, curUrl, 0, nil, "", "too many redirects")

proc jsonKindLabel(node: JsonNode): string =
  if node.isNil: return "null"
  case node.kind
  of JNull: "null"
  of JBool: "bool"
  of JInt: "int"
  of JFloat: "float"
  of JString: "string"
  of JObject: "object"
  of JArray: "array"

proc summarizeObjectKeys(node: JsonNode, maxKeys = 8): string =
  var keys: seq[string] = @[]
  var total = 0
  for k, _ in node.pairs:
    inc total
    if keys.len < maxKeys:
      keys.add(k)
  if total > maxKeys:
    keys.add("...")
  "{" & keys.join(", ") & "}"

proc describeJsonValue(node: JsonNode): string =
  if node.isNil: return "null"
  case node.kind
  of JObject:
    "object" & summarizeObjectKeys(node)
  of JArray:
    if node.len == 0:
      "array[0]"
    elif node[0].kind == JObject:
      "array[" & $node.len & "] of " & summarizeObjectKeys(node[0])
    else:
      "array[" & $node.len & "] of " & jsonKindLabel(node[0])
  else:
    jsonKindLabel(node)

proc describeJsonStructure*(node: JsonNode, maxKeys = 20): JsonNode =
  if node.isNil:
    return %"null"
  if node.kind == JObject:
    var obj = newJObject()
    var count = 0
    for k, v in node.pairs:
      if count >= maxKeys:
        obj["..."] = %("+" & $(node.len - maxKeys) & " more keys")
        break
      obj[k] = %describeJsonValue(v)
      inc count
    return obj
  %describeJsonValue(node)

proc isGitHubReleasesApiUrl(rawUrl: string): bool =
  let u = try: parseUri(rawUrl) except CatchableError: Uri()
  let pathLow = u.path.toLowerAscii()
  u.hostname.toLowerAscii() == "api.github.com" and
    pathLow.startsWith("/repos/") and "/releases" in pathLow

proc formatWebFetchResponse*(rawUrl: string, status: int, contentTypeIn, lastMod, rawBody,
                             responseTypeIn, selectExpr: string, maxChars: int,
                             fetchedAtIn = ""): tuple[ok: bool, output: ToolOutput, errMsg: string] =
  let contentType = contentTypeIn.toLowerAscii().strip()
  let responseType = if responseTypeIn.strip().len > 0: responseTypeIn.toLowerAscii().strip() else: "auto"
  let fetchedAt = if fetchedAtIn.len > 0: fetchedAtIn else: now().utc().format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  if status == 401 or status == 403:
    let msg = "HTTP " & $status & " fetching " & rawUrl &
      "\n[hint] Source returned HTTP " & $status & " (unauthorized/forbidden). Try another legitimate public source instead of retrying unchanged."
    return (false, errorOutput(msg), "HTTP " & $status)
  if status == 404:
    var msg = "HTTP 404 fetching " & rawUrl
    if isGitHubReleasesApiUrl(rawUrl):
      msg.add("\n[hint] GitHub Releases endpoint returned 404; check /tags or releases.atom in case releases are published via Git tags.")
    return (false, errorOutput(msg), "HTTP 404")
  if status < 200 or status >= 300:
    let msg = "HTTP " & $status & " fetching " & rawUrl
    return (false, errorOutput(msg), "HTTP " & $status)

  let trimmedBody = rawBody.strip()
  let isJsonCt = "json" in contentType
  let isHtmlCt = "html" in contentType
  let isXmlCt = ("xml" in contentType) and not isHtmlCt
  let looksJsonBody = trimmedBody.len > 0 and trimmedBody[0] in {'{', '['}
  let shouldTryJson =
    if responseType == "json":
      true
    elif responseType in ["html", "text"]:
      false
    else:
      if isJsonCt:
        true
      elif isHtmlCt or isXmlCt:
        false
      else:
        looksJsonBody

  var fallbackNote = ""
  if shouldTryJson:
    try:
      let parsedJson = parseJson(rawBody)
      var selected = parsedJson
      if selectExpr.len > 0:
        let selOpt = selectJsonPath(parsedJson, selectExpr)
        if selOpt.isNone:
          let rawEncoded = $parsedJson
          let previewLimit = min(maxChars, 2000)
          let previewNode =
            if rawEncoded.len <= previewLimit:
              parsedJson
            else:
              %(rawEncoded[0 ..< utf8BoundaryBefore(rawEncoded, previewLimit)] & "... [truncated]")
          let envelope = %*{
            "status": status,
            "source": rawUrl,
            "fetched_at": fetchedAt,
            "selector_matched": false,
            "selector": selectExpr,
            "structure": describeJsonStructure(parsedJson),
            "preview": previewNode,
            "hint": "Selector '" & selectExpr & "' did not match. Supported syntax: a.b, arr[0:5], a,b, [a,b], arr[0:5].[a,b], arr[0:5].{alias:path}."
          }
          if lastMod.len > 0:
            envelope["last_modified"] = %lastMod
          var missOut = okTextOutput($envelope)
          missOut.selectorMissed = true
          return (true, missOut, "")
        selected = selOpt.get()
      let encoded = $selected
      let truncated = encoded.len > maxChars
      if not truncated:
        let envelope = %*{
          "status": status,
          "truncated": false,
          "source": rawUrl,
          "fetched_at": fetchedAt,
          "data": selected
        }
        if lastMod.len > 0:
          envelope["last_modified"] = %lastMod
        if selectExpr.len == 0 and selected.kind == JArray and selected.len == 0 and
            isGitHubReleasesApiUrl(rawUrl):
          envelope["hint"] = %"No GitHub Releases entries returned; check /tags or releases.atom in case releases are published via Git tags."
        return (true, okTextOutput($envelope), "")
      let cut = encoded[0 ..< utf8BoundaryBefore(encoded, maxChars)]
      return (true, okTextOutput("URL: " & rawUrl & "\nStatus: " & $status & "\nFetched-At: " & fetchedAt &
        "\nTruncated: true\n\n" & cut &
        "\n[truncated; pass a narrower `select` (e.g. \"data[0:5].[a,b]\") or larger `max_chars` to read complete data]"), "")
    except CatchableError as e:
      if responseType == "json":
        let msg = "response from " & rawUrl & " is not valid JSON: " & e.msg
        return (false, errorOutput(msg), msg)
      if selectExpr.len > 0:
        fallbackNote = "Ignored JSON select '" & selectExpr & "' because response is not valid JSON; returned text instead."
  elif selectExpr.len > 0 and responseType == "auto":
    let ctLabel = if contentType.len > 0: contentType else: "non-JSON"
    fallbackNote = "Ignored JSON select '" & selectExpr & "' because Content-Type is " & ctLabel & "; returned extracted text instead."

  let lowerTrimmed = trimmedBody.toLowerAscii()
  let isHtml = responseType == "html" or
    (responseType == "auto" and (isHtmlCt or lowerTrimmed.startsWith("<!doctype html") or lowerTrimmed.startsWith("<html")))
  let text = if isHtml: stripHtmlToText(rawBody) else: trimmedBody
  let truncated = text.len > maxChars
  let shown = if truncated: text[0 ..< utf8BoundaryBefore(text, maxChars)] else: text
  var header = "URL: " & rawUrl & "\nStatus: " & $status & "\nFetched-At: " & fetchedAt &
    "\nTruncated: " & $truncated
  if contentType.len > 0:
    header.add("\nContent-Type: " & contentType)
  if lastMod.len > 0:
    header.add("\nLast-Modified: " & lastMod)
  if fallbackNote.len > 0:
    header.add("\nNote: " & fallbackNote)
  header.add("\n\n" & shown)
  if truncated:
    header.add("\n[truncated; increase max_chars if more content is needed]")
  var outp = okTextOutput(header)
  if selectExpr.len > 0 and fallbackNote.len > 0:
    outp.selectorMissed = true
  (true, outp, "")

proc fetchSingleUrl(
  rawUrl, responseType, selectExpr: string,
  timeoutMs, maxChars: int,
  security: SecurityPolicy = nil,
  abort: AbortFlag = nil,
  cancelFlag: ptr Atomic[bool] = nil,
  transport: RawHttpFetchProc = nil, configuredProxy = ""
): tuple[ok: bool, output: ToolOutput, errMsg: string] =
  let acceptHeader =
    if responseType == "json":
      "application/json,text/plain;q=0.8,*/*;q=0.5"
    elif responseType == "auto" and selectExpr.len > 0:
      "application/json,text/html;q=0.8,application/xml;q=0.8,text/plain;q=0.8,*/*;q=0.5"
    else:
      "text/html,application/xhtml+xml,text/plain,application/json;q=0.9,*/*;q=0.5"
  let reqHeaders = newHttpHeaders({
    "Accept": acceptHeader,
    "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"
  })
  let fetched = httpGetWithSafeRedirects(
    initialUrl = rawUrl, configuredProxy = configuredProxy,
    reqHeaders = reqHeaders,
    timeoutMs = timeoutMs,
    toolKind = "web_fetch",
    security = security,
    abort = abort,
    cancelFlag = cancelFlag,
    transport = transport
  )
  if not fetched.ok:
    let msg =
      if fetched.errMsg.startsWith("only http://") or fetched.errMsg == "URL has no host" or
          fetched.errMsg.startsWith("refusing to fetch") or
          fetched.errMsg.startsWith("Blocked by") or fetched.errMsg.startsWith("Network access"):
        fetched.errMsg
      else:
        "web_fetch failed for " & rawUrl & ": " & fetched.errMsg
    return (false, errorOutput(msg), fetched.errMsg)
  let ct = if fetched.headers.isNil: "" else: fetched.headers.getOrDefault("content-type")
  let lm = if fetched.headers.isNil: "" else: fetched.headers.getOrDefault("last-modified")
  formatWebFetchResponse(
    rawUrl = fetched.finalUrl,
    status = fetched.status,
    contentTypeIn = ct,
    lastMod = lm,
    rawBody = fetched.body,
    responseTypeIn = responseType,
    selectExpr = selectExpr,
    maxChars = maxChars
  )

type
  FetchWorkerSlot = object
    ok: bool
    output: ToolOutput
    errMsg: string

  FetchWorkerJob = object
    configuredProxy: string
    url: string
    responseType: string
    selectExpr: string
    timeoutMs: int
    maxChars: int
    security: SecurityPolicy
    winnerFound: ptr Atomic[bool]
    transport: RawHttpFetchProc
    slot: ptr FetchWorkerSlot

proc runFetchWorker(job: FetchWorkerJob) {.thread, gcsafe.} =
  {.cast(gcsafe).}:
    if not job.winnerFound.isNil and job.winnerFound[].load(moAcquire):
      job.slot[] = FetchWorkerSlot(ok: false, errMsg: "cancelled after earlier candidate matched")
      return
    try:
      let res = fetchSingleUrl(job.url, job.responseType, job.selectExpr,
        job.timeoutMs, job.maxChars, security = job.security,
        cancelFlag = job.winnerFound, transport = job.transport, configuredProxy = job.configuredProxy)
      if res.ok and not res.output.selectorMissed and not job.winnerFound.isNil:
        job.winnerFound[].store(true, moRelease)
      job.slot[] = FetchWorkerSlot(ok: res.ok, output: res.output, errMsg: res.errMsg)
    except CatchableError as e:
      # Client/proxy setup can fail before any HTTP response is available.
      job.slot[] = FetchWorkerSlot(ok: false, errMsg: e.msg)

proc execWebFetchWithTransport*(args: JsonNode, ctx: ToolContext,
                                transport: RawHttpFetchProc = nil): ToolOutput =
  let candidates = collectCandidateUrls(args)
  if candidates.len == 0:
    return errorOutput("url or urls is required")

  let security = if ctx.isNil: nil else: ctx.security
  let abort = if ctx.isNil: nil else: ctx.abort
  if not security.isNil:
    for u in candidates:
      let netDeny = security.checkNetworkAccess("web_fetch", u)
      if netDeny.len > 0:
        return errorOutput(netDeny)

  let responseType = args{"response_type"}.getStr("auto").toLowerAscii().strip()
  let selectExpr = args{"select"}.getStr("").strip()
  let timeoutMs = clamp(args{"timeout_ms"}.getInt(8000), 1000, 60000)
  let maxChars = clamp(args{"max_chars"}.getInt(20000), 500, 200000)

  let proxy = if ctx.isNil: "" else: ctx.settings.httpProxy
  if candidates.len == 1:
    return fetchSingleUrl(candidates[0], responseType, selectExpr, timeoutMs, maxChars,
      security = security, abort = abort, transport = transport, configuredProxy = proxy).output

  let raceTimeout = min(timeoutMs, 4000)
  var winnerFound: Atomic[bool]
  winnerFound.store(false, moRelaxed)
  var slots = newSeq[FetchWorkerSlot](candidates.len)
  var threads = newSeq[Thread[FetchWorkerJob]](candidates.len)
  # Slot and atomic flag storage must outlive every started worker, even on partial creation.
  var started = 0
  try:
    for i, u in candidates.pairs:
      createThread(threads[i], runFetchWorker, FetchWorkerJob(
        configuredProxy: proxy,
        url: u,
        responseType: responseType,
        selectExpr: selectExpr,
        timeoutMs: raceTimeout,
        maxChars: maxChars,
        security: security,
        winnerFound: addr winnerFound,
        transport: transport,
        slot: addr slots[i]
      ))
      inc started
  finally:
    for i in 0 ..< started:
      joinThread(threads[i])
  # Prefer the first candidate that succeeded AND matched `select` (when provided).
  for i in 0 ..< slots.len:
    if slots[i].ok and not slots[i].output.selectorMissed:
      return slots[i].output
  # Fall back to the first 2xx structure/text response only if no candidate matched `select`.
  for i in 0 ..< slots.len:
    if slots[i].ok:
      return slots[i].output
  var summary: seq[string] = @[]
  for i, u in candidates.pairs:
    summary.add("- " & u & ": " & slots[i].errMsg)
  errorOutput("All " & $candidates.len & " candidate URLs failed:\n" & summary.join("\n") &
    "\n[hint] Prefer a distinct public API or feed maintained by the publisher. Avoid guessing mirrors, shell retry loops or probing site scripts. If no credible source remains, report the limitation.")

proc execWebFetchTool*(args: JsonNode, ctx: ToolContext): ToolOutput =
  execWebFetchWithTransport(args, ctx, transport = nil)

proc extractDdgResults*(html: string, maxResults: int): seq[tuple[title, url: string]] =
  var i = 0
  let lower = html.toLowerAscii()
  while result.len < maxResults:
    let clsPos = lower.find("result__a", start = i)
    if clsPos < 0: break
    let tagStart = lower.rfind("<a", last = clsPos)
    let tagEnd = html.find('>', start = clsPos)
    if tagStart < 0 or tagEnd < 0:
      i = clsPos + 9
      continue
    let openTag = html[tagStart .. tagEnd]
    var href = ""
    let hrefPos = openTag.toLowerAscii().find("href=\"")
    if hrefPos >= 0:
      let qEnd = openTag.find('"', start = hrefPos + 6)
      if qEnd > hrefPos + 6:
        href = openTag[hrefPos + 6 ..< qEnd]
    let closeTag = lower.find("</a>", start = tagEnd + 1)
    if closeTag < 0: break
    let title = stripHtmlToText(html[tagEnd + 1 ..< closeTag]).strip()
    if href.len > 0 and title.len > 0:
      # Unwrap DuckDuckGo uddg redirect parameter if present.
      let uddgIdx = href.find("uddg=")
      if uddgIdx >= 0:
        var enc = href[uddgIdx + 5 .. ^1]
        let amp = enc.find('&')
        if amp >= 0: enc = enc[0 ..< amp]
        href = decodeUrl(enc)
      elif href.startsWith("//"):
        href = "https:" & href
      if href.startsWith("http://") or href.startsWith("https://"):
        result.add((title: title, url: href))
    i = closeTag + 4

proc execWebSearchTool*(args: JsonNode, ctx: ToolContext): ToolOutput =
  let query = args{"query"}.getStr("").strip()
  if query.len == 0:
    return errorOutput("query is required")
  let maxResults = clamp(args{"max_results"}.getInt(5), 1, 10)
  let customBase = getEnv("NIYA_SEARCH_URL").strip()
  let searchUrl =
    if customBase.len > 0: customBase & encodeUrl(query)
    else: "https://html.duckduckgo.com/html/?q=" & encodeUrl(query)
  if validatePublicHttpUrl(searchUrl).len > 0:
    return errorOutput("invalid or private search endpoint")

  let security = if ctx.isNil: nil else: ctx.security
  let abort = if ctx.isNil: nil else: ctx.abort
  let reqHeaders = newHttpHeaders({"Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"})
  let fetched = httpGetWithSafeRedirects(
    initialUrl = searchUrl, configuredProxy = (if ctx.isNil: "" else: ctx.settings.httpProxy),
    reqHeaders = reqHeaders,
    timeoutMs = 3000,
    toolKind = "web_search",
    security = security,
    abort = abort
  )
  if not fetched.ok:
    if fetched.errMsg.startsWith("Blocked by") or fetched.errMsg.startsWith("Network access") or
        fetched.errMsg.startsWith("refusing to fetch"):
      return errorOutput(fetched.errMsg)
    return errorOutput("web_search failed: " & fetched.errMsg &
      "\n[hint] Search transport failed. Changing the query will not repair this endpoint. Use a known public first-party source if available, otherwise report the limitation (check NIYA_SEARCH_URL or HTTPS_PROXY).")

  let status = fetched.status
  if status < 200 or status >= 300:
    return errorOutput("web_search HTTP " & $status & " from search endpoint\n[hint] Search endpoint failed; use web_fetch(urls=[...]) with candidate public URLs directly instead.")
  let body = fetched.body
  let ct = if fetched.headers.isNil: "" else: fetched.headers.getOrDefault("content-type").toLowerAscii()
  if "json" in ct:
    try:
      let doc = parseJson(body)
      if doc.kind == JObject and doc.hasKey("results") and doc["results"].kind == JArray:
        var lines: seq[string] = @[]
        for item in doc["results"].items:
          if lines.len >= maxResults: break
          let t = item{"title"}.getStr("").strip()
          let u = item{"url"}.getStr("").strip()
          let s = item{"content"}.getStr(item{"snippet"}.getStr("")).strip()
          if u.len > 0:
            lines.add($(lines.len + 1) & ". " & t & "\n   " & u & (if s.len > 0: "\n   " & s else: ""))
        if lines.len > 0:
          return okTextOutput(lines.join("\n\n"))
    except CatchableError:
      discard
  let items = extractDdgResults(body, maxResults)
  if items.len == 0:
    return okTextOutput("No search results found for: " & query)
  var lines: seq[string] = @[]
  for idx, it in items.pairs:
    lines.add($(idx + 1) & ". " & it.title & "\n   " & it.url)
  okTextOutput(lines.join("\n\n"))

# Scoped nested AGENTS.md instructions discovery

proc discoverScopedInstructions*(cwd, targetPath: string, seenPaths: var HashSet[string],
                                 security: SecurityPolicy = nil): string =
  ## Discover nested AGENTS.override.md / AGENTS.md files along root -> target directory (excluding root itself).
  const MaxScopedBytes = 32 * 1024
  if cwd.len == 0 or targetPath.len == 0:
    return ""
  let rootCanon = safeCanonicalPath(cwd)
  let full = resolvePathFrom(targetPath, cwd)
  let targetDir = if dirExists(full): safeCanonicalPath(full) else: safeCanonicalPath(parentDir(full))
  if targetDir.len == 0 or targetDir == rootCanon or not isPathWithinDir(rootCanon, targetDir):
    return ""
  var chain: seq[string] = @[]
  var cur = targetDir
  while cur.len > 0 and cur != rootCanon and isPathWithinDir(rootCanon, cur):
    chain.add(cur)
    let p = parentDir(cur)
    if p == cur or p.len == 0: break
    cur = p
  chain.reverse()
  var sections: seq[string] = @[]
  var totalBytes = 0
  for dir in chain:
    for candidate in ["AGENTS.override.md", "AGENTS.md"]:
      let p = dir / candidate
      if not fileExists(p) or symlinkExists(p):
        continue
      let canon = safeCanonicalPath(p)
      if canon in seenPaths:
        break
      if not security.isNil and security.checkFileRead(canon).len > 0:
        break
      try:
        let raw = stripUtf8Bom(readFile(canon)).strip()
        seenPaths.incl(canon)
        if raw.len > 0 and totalBytes + raw.len <= MaxScopedBytes:
          let rel = try: relativePath(canon, rootCanon).replace('\\', '/') except CatchableError: canon
          sections.add("<scoped_instructions path=\"" & rel & "\">\n" & raw & "\n</scoped_instructions>")
          totalBytes += raw.len
      except CatchableError:
        discard
      break
  sections.join("\n\n")

# Additional coding tools: apply_patch, delete_file, move_file, git_status/diff/log, memory, search_sessions

proc filePermBits(path: string): int =
  when defined(posix):
    try:
      let perms = getFilePermissions(path)
      if fpUserRead in perms: result = result or 0o400
      if fpUserWrite in perms: result = result or 0o200
      if fpUserExec in perms: result = result or 0o100
      if fpGroupRead in perms: result = result or 0o040
      if fpGroupWrite in perms: result = result or 0o020
      if fpGroupExec in perms: result = result or 0o010
      if fpOthersRead in perms: result = result or 0o004
      if fpOthersWrite in perms: result = result or 0o002
      if fpOthersExec in perms: result = result or 0o001
    except CatchableError:
      result = 0o644
  else:
    result = 0o644

proc applyPatchChunks(origText: string, hunkLines: seq[string]): tuple[ok: bool, updated: string, error: string] =
  var fileLines = origText.replace("\r\n", "\n").split('\n')
  var pos = 0
  var i = 0
  while i < hunkLines.len:
    let line = hunkLines[i]
    if line.startsWith("@@"):
      let hint = line[2 .. ^1].strip()
      if hint.len > 0:
        for k in pos ..< fileLines.len:
          if hint in fileLines[k]:
            pos = k
            break
      inc i
      continue
    var oldChunk: seq[string] = @[]
    var newChunk: seq[string] = @[]
    while i < hunkLines.len and not hunkLines[i].startsWith("@@"):
      let hl = hunkLines[i]
      if hl == "*** End of File":
        inc i
        continue
      if hl.len == 0:
        oldChunk.add("")
        newChunk.add("")
      elif hl[0] == ' ':
        oldChunk.add(hl[1 .. ^1])
        newChunk.add(hl[1 .. ^1])
      elif hl[0] == '-':
        oldChunk.add(hl[1 .. ^1])
      elif hl[0] == '+':
        newChunk.add(hl[1 .. ^1])
      else:
        oldChunk.add(hl)
        newChunk.add(hl)
      inc i
    if oldChunk.len == 0 and newChunk.len == 0:
      continue
    if oldChunk.len == 0:
      let insertAt = min(pos, fileLines.len)
      for offset, nl in newChunk.pairs:
        fileLines.insert(nl, insertAt + offset)
      pos = insertAt + newChunk.len
      continue
    var foundAt = -1
    for startAt in pos .. (fileLines.len - oldChunk.len):
      var matches = true
      for k in 0 ..< oldChunk.len:
        if fileLines[startAt + k] != oldChunk[k]:
          matches = false
          break
      if matches:
        foundAt = startAt
        break
    if foundAt < 0:
      for startAt in 0 .. min(pos - 1, fileLines.len - oldChunk.len):
        if startAt < 0: break
        var matches = true
        for k in 0 ..< oldChunk.len:
          if fileLines[startAt + k] != oldChunk[k]:
            matches = false
            break
        if matches:
          foundAt = startAt
          break
    if foundAt < 0:
      # Trim-whitespace fallback
      for startAt in 0 .. (fileLines.len - oldChunk.len):
        if startAt < 0: break
        var matches = true
        for k in 0 ..< oldChunk.len:
          if fileLines[startAt + k].strip() != oldChunk[k].strip():
            matches = false
            break
        if matches:
          foundAt = startAt
          break
    if foundAt < 0:
      return (false, "", "Patch hunk did not match file contents near: " & oldChunk[0])
    var rebuilt = newSeqOfCap[string](fileLines.len - oldChunk.len + newChunk.len)
    for k in 0 ..< foundAt: rebuilt.add(fileLines[k])
    for nl in newChunk: rebuilt.add(nl)
    for k in (foundAt + oldChunk.len) ..< fileLines.len: rebuilt.add(fileLines[k])
    fileLines = rebuilt
    pos = foundAt + newChunk.len
  (true, fileLines.join("\n"), "")

proc execApplyPatchTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let rawPatch = args{"patch"}.getStr(args{"input"}.getStr("")).replace("\r\n", "\n")
  if rawPatch.strip().len == 0:
    return errorOutput("Missing required parameter: patch")
  let lines = rawPatch.split('\n')
  var idx = 0
  while idx < lines.len and lines[idx].strip() != "*** Begin Patch":
    inc idx
  if idx >= lines.len:
    return errorOutput("Patch must start with '*** Begin Patch'")
  inc idx

  type
    PatchOpKind = enum pokAdd, pokDelete, pokUpdate
    PatchOp = object
      kind: PatchOpKind
      path: string
      moveTo: string
      lines: seq[string]

  var ops: seq[PatchOp] = @[]
  var foundEnd = false
  while idx < lines.len:
    let line = lines[idx]
    if line.strip() == "*** End Patch":
      foundEnd = true
      break
    elif line.startsWith("*** Add File: "):
      var op = PatchOp(kind: pokAdd, path: line["*** Add File: ".len .. ^1].strip())
      inc idx
      while idx < lines.len and not lines[idx].startsWith("*** "):
        let l = lines[idx]
        if l.startsWith("+"): op.lines.add(l[1 .. ^1])
        else: op.lines.add(l)
        inc idx
      ops.add(op)
    elif line.startsWith("*** Delete File: "):
      ops.add(PatchOp(kind: pokDelete, path: line["*** Delete File: ".len .. ^1].strip()))
      inc idx
    elif line.startsWith("*** Update File: "):
      var op = PatchOp(kind: pokUpdate, path: line["*** Update File: ".len .. ^1].strip())
      inc idx
      if idx < lines.len and lines[idx].startsWith("*** Move to: "):
        op.moveTo = lines[idx]["*** Move to: ".len .. ^1].strip()
        inc idx
      while idx < lines.len and (not lines[idx].startsWith("*** ") or lines[idx] == "*** End of File"):
        op.lines.add(lines[idx])
        inc idx
      ops.add(op)
    else:
      inc idx
  if not foundEnd or ops.len == 0:
    return errorOutput("Patch must contain at least one file operation and terminate with '*** End Patch'")

  var diffs: seq[string] = @[]
  var mutations: seq[FileMutation] = @[]
  var summaries: seq[string] = @[]
  var sources, destinations: seq[FileWritePermit]
  for op in ops:
    let path = resolvePathFrom(op.path, ctx.cwd)
    var source = ctx.security.beginFileMutation(path, isEdit = op.kind != pokAdd)
    let denial = ctx.security.confirmFileMutation(source)
    if denial.len > 0: return errorOutput(denial)
    sources.add(source)
    var dest: FileWritePermit
    if op.moveTo.len > 0:
      let target = resolvePathFrom(op.moveTo, ctx.cwd)
      dest = ctx.security.beginFileMutation(target, isEdit = false)
      let err = ctx.security.confirmFileMutation(dest)
      if err.len > 0: return errorOutput(err)
      if fileExists(target): return errorOutput("Destination already exists: " & op.moveTo)
    destinations.add(dest)

  for index, op in ops:
    var permit = sources[index]
    let fullPath = resolvePathFrom(op.path, ctx.cwd)
    case op.kind
    of pokAdd:
      if fileExists(fullPath):
        return errorOutput("Add File target already exists: " & op.path)
      let content = op.lines.join("\n") & (if op.lines.len > 0: "\n" else: "")
      ctx.security.commitFileMutation(permit, content)
      if not ctx.fileStateCache.isNil:
        ctx.fileStateCache.recordWrite(fullPath, content)
      diffs.add(buildSimpleUnifiedDiff(op.path, "", content))
      mutations.add(FileMutation(path: safeCanonicalPath(fullPath), displayPath: op.path,
        before: none(string), after: some(content), mode: filePermBits(fullPath)))
      summaries.add("Added " & op.path)
    of pokDelete:
      if not fileExists(fullPath):
        return errorOutput("Delete File target not found: " & op.path)
      permit.verifySource(fullPath)
      let oldContent = readFile(fullPath)
      let oldMode = filePermBits(fullPath)
      permit.verifySource(fullPath, some(oldContent))
      removeFile(fullPath)
      diffs.add(buildSimpleUnifiedDiff(op.path, oldContent, ""))
      mutations.add(FileMutation(path: safeCanonicalPath(fullPath), displayPath: op.path,
        before: some(oldContent), after: none(string), mode: oldMode))
      summaries.add("Deleted " & op.path)
    of pokUpdate:
      if not fileExists(fullPath):
        return errorOutput("Update File target not found: " & op.path)
      permit.verifySource(fullPath)
      let oldContent = readFile(fullPath)
      let oldMode = filePermBits(fullPath)
      if not ctx.fileStateCache.isNil:
        let stErr = ctx.fileStateCache.validateBeforeMutate(fullPath, op.path, oldContent, isEdit = true)
        if stErr.len > 0: return errorOutput(stErr)
      let applied = applyPatchChunks(oldContent, op.lines)
      if not applied.ok:
        return errorOutput(op.path & ": " & applied.error)
      let targetDisplay = if op.moveTo.len > 0: op.moveTo else: op.path
      let targetFull = resolvePathFrom(targetDisplay, ctx.cwd)
      let diffText = buildSimpleUnifiedDiff(targetDisplay, oldContent, applied.updated)
      if op.moveTo.len > 0:
        permit.verifySource(fullPath, some(oldContent))
        ctx.security.commitFileMutation(destinations[index], applied.updated)
        permit.verifySource(fullPath, some(oldContent))
        removeFile(fullPath)
        mutations.add(FileMutation(path: safeCanonicalPath(fullPath), displayPath: op.path,
          before: some(oldContent), after: none(string), mode: oldMode))
        mutations.add(FileMutation(path: safeCanonicalPath(targetFull), displayPath: targetDisplay,
          before: none(string), after: some(applied.updated), mode: oldMode))
        summaries.add("Moved & updated " & op.path & " -> " & targetDisplay)
      else:
        ctx.security.commitFileMutation(permit, applied.updated, expectedContent = some(oldContent))
        mutations.add(FileMutation(path: safeCanonicalPath(fullPath), displayPath: op.path,
          before: some(oldContent), after: some(applied.updated), mode: oldMode))
        summaries.add("Updated " & op.path)
      if not ctx.fileStateCache.isNil:
        ctx.fileStateCache.recordWrite(targetFull, applied.updated)
      diffs.add(diffText)

  result = okTextOutput(summaries.join("\n"), diff = diffs.join("\n"))
  result.mutations = mutations

proc execDeleteFileTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let rawPath = args{"path"}.getStr("").strip()
  if rawPath.len == 0:
    return errorOutput("Missing required parameter: path")
  let fullPath = resolvePathFrom(rawPath, ctx.cwd)
  if not fileExists(fullPath):
    return errorOutput("File not found: " & rawPath)
  var permit = ctx.security.beginFileMutation(fullPath, isEdit = true)
  let err = ctx.security.confirmFileMutation(permit)
  if err.len > 0:
    return errorOutput(err)
  try:
    permit.verifySource(fullPath)
    let oldContent = readFile(fullPath)
    let oldMode = filePermBits(fullPath)
    let canon = safeCanonicalPath(fullPath)
    permit.verifySource(fullPath, some(oldContent))
    removeFile(fullPath)
    let diffText = buildSimpleUnifiedDiff(rawPath, oldContent, "")
    result = okTextOutput("Deleted " & rawPath, diff = diffText)
    result.mutations = @[FileMutation(path: canon, displayPath: rawPath,
      before: some(oldContent), after: none(string), mode: oldMode)]
  except CatchableError as e:
    return errorOutput("Failed to delete " & rawPath & ": " & e.msg)

proc execMoveFileTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let srcRaw = args{"source"}.getStr(args{"from"}.getStr("")).strip()
  let dstRaw = args{"destination"}.getStr(args{"to"}.getStr("")).strip()
  if srcRaw.len == 0 or dstRaw.len == 0:
    return errorOutput("Missing required parameters: source and destination")
  let srcFull = resolvePathFrom(srcRaw, ctx.cwd)
  let dstFull = resolvePathFrom(dstRaw, ctx.cwd)
  if not fileExists(srcFull):
    return errorOutput("Source file not found: " & srcRaw)
  if fileExists(dstFull):
    return errorOutput("Destination already exists: " & dstRaw)
  var srcPermit = ctx.security.beginFileMutation(srcFull, isEdit = true)
  let srcErr = ctx.security.confirmFileMutation(srcPermit)
  if srcErr.len > 0: return errorOutput(srcErr)
  var dstPermit = ctx.security.beginFileMutation(dstFull, isEdit = false)
  let dstErr = ctx.security.confirmFileMutation(dstPermit)
  if dstErr.len > 0: return errorOutput(dstErr)
  try:
    srcPermit.verifySource(srcFull)
    let oldContent = readFile(srcFull)
    let oldMode = filePermBits(srcFull)
    let srcCanon = safeCanonicalPath(srcFull)
    ctx.security.commitFileMutation(dstPermit, oldContent)
    let dstCanon = safeCanonicalPath(dstFull)
    srcPermit.verifySource(srcFull, some(oldContent))
    removeFile(srcFull)
    if not ctx.fileStateCache.isNil:
      ctx.fileStateCache.recordWrite(dstFull, oldContent)
    result = okTextOutput("Moved " & srcRaw & " -> " & dstRaw)
    result.mutations = @[
      FileMutation(path: srcCanon, displayPath: srcRaw, before: some(oldContent), after: none(string), mode: oldMode),
      FileMutation(path: dstCanon, displayPath: dstRaw, before: none(string), after: some(oldContent), mode: oldMode)
    ]
  except CatchableError as e:
    return errorOutput("Failed to move " & srcRaw & " -> " & dstRaw & ": " & e.msg)

proc runReadOnlyGitTool(gitArgs: seq[string], ctx: ToolContext): ToolOutput =
  let gitExe = findExe("git")
  if gitExe.len == 0:
    return errorOutput("git executable not found in PATH")
  let hardened = @[
    "--no-optional-locks", "--literal-pathspecs",
    "-c", "core.fsmonitor=false",
    "-c", "core.hooksPath=/dev/null",
    "-c", "diff.external="
  ] & gitArgs
  let env = ctx.security.processEnvironment()
  let wrapped = ctx.security.wrapProcess(gitExe, hardened, ctx.cwd)
  let cap = runProcessCapture(wrapped.exe, wrapped.args, ctx.cwd, env, 30.0, ctx.abort)
  if cap.aborted:
    return errorOutput("git command cancelled")
  if cap.timedOut:
    return errorOutput("git command timed out")
  let trunc = truncateHead(cap.output)
  let body = trunc.content & (if trunc.truncated: "\n\n[truncated output]" else: "")
  if cap.exitCode != 0:
    return errorOutput(if body.strip().len > 0: body else: "git exited with status " & $cap.exitCode)
  okTextOutput(if body.len > 0: body else: "(clean)")

proc execGitStatusTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  var gargs = @["status", "--short", "--branch"]
  let path = args{"path"}.getStr("").strip()
  if path.len > 0:
    gargs.add("--")
    gargs.add(path)
  runReadOnlyGitTool(gargs, ctx)

proc execGitDiffTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  var gargs = @["diff", "--no-ext-diff", "--no-textconv"]
  if args{"staged"}.getBool(false):
    gargs.add("--staged")
  let baseRef = args{"base"}.getStr("").strip()
  if baseRef.len > 0 and not baseRef.startsWith("-"):
    gargs.add(baseRef)
  let path = args{"path"}.getStr("").strip()
  if path.len > 0:
    gargs.add("--")
    gargs.add(path)
  runReadOnlyGitTool(gargs, ctx)

proc execGitLogTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let limit = clamp(args{"limit"}.getInt(20), 1, 100)
  var gargs = @["log", "--oneline", "-n", $limit]
  let path = args{"path"}.getStr("").strip()
  if path.len > 0:
    gargs.add("--")
    gargs.add(path)
  runReadOnlyGitTool(gargs, ctx)

proc execMemoryTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let agentDir = if ctx.agentDir.len > 0: ctx.agentDir else: getAgentDir()
  let action = args{"action"}.getStr("list").strip().toLowerAscii()
  if action != "list" and not ctx.security.isNil and (ctx.security.workspaceReadsOnly or ctx.security.sandboxMode != sandboxOff):
    return errorOutput("Sandbox prohibits persistent memory changes")
  case action
  of "list":
    let items = loadMemories(agentDir)
    if items.len == 0:
      return okTextOutput("No personal memories saved.")
    var lines: seq[string] = @[]
    for idx, it in items.pairs:
      lines.add($(idx + 1) & ". [" & it.id & "] " & it.text)
    okTextOutput(lines.join("\n"))
  of "add":
    let text = args{"text"}.getStr("").strip()
    var tags: seq[string] = @[]
    if args.hasKey("tags") and args["tags"].kind == JArray:
      for t in args["tags"].items:
        if t.kind == JString: tags.add(t.getStr())
    let res = addMemory(agentDir, text, tags)
    if not res.ok:
      return errorOutput(res.error)
    okTextOutput("Saved memory [" & res.item.id & "]: " & res.item.text)
  of "delete", "remove":
    let id = args{"id"}.getStr("").strip()
    let res = deleteMemory(agentDir, id)
    if not res.ok:
      return errorOutput(res.error)
    okTextOutput("Deleted memory: " & id)
  else:
    errorOutput("Unknown memory action: " & action & " (expected list, add, or delete)")

proc execSearchSessionsTool(args: JsonNode, ctx: ToolContext): ToolOutput =
  let query = args{"query"}.getStr("").strip()
  if query.len == 0:
    return errorOutput("Missing required parameter: query")
  let limit = clamp(args{"limit"}.getInt(10), 1, 50)
  let allWorkspaces = args{"all_workspaces"}.getBool(false) and (ctx.security.isNil or
    (not ctx.security.workspaceReadsOnly and ctx.security.sandboxMode == sandboxOff))
  let root = if ctx.sessionsRoot.len > 0: ctx.sessionsRoot
    else: (if ctx.agentDir.len > 0: ctx.agentDir / "sessions" else: getAgentDir() / "sessions")
  let cwdFilter = if allWorkspaces: "" else: ctx.cwd
  let hits = searchSessions(root, query, cwdFilter = cwdFilter, limit = limit)
  if hits.len == 0:
    return okTextOutput("No matching sessions found for: " & query)
  var lines: seq[string] = @[]
  for i, h in hits.pairs:
    lines.add($(i + 1) & ". " & h.summary.id & " · " & h.summary.displayName &
      "\n   cwd: " & h.summary.cwd & "\n   " & h.snippet)
  okTextOutput(lines.join("\n\n"))

proc registerBuiltInTools*(reg: ToolRegistry, includePowerShell = defined(windows)) =
  ## Register all built-in coding agent tools into reg.
  reg.tools["read"] = AgentTool(
    name: "read",
    description: "Read the contents of a file (text or PNG/JPG/GIF/WebP image). Text output is capped at 2000 lines or 50KB; use offset (1-indexed) and limit for large files, or select for JSON extraction. Do not re-read a file immediately after editing or writing it just to verify — edit/write errors on failure and tracks file state.",
    snippet: "Read file contents",
    guidelines: @["Use read to examine files instead of shell commands like cat, head, tail, or sed; for JSON use select to extract only requested fields or slices."],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "path": { "type": "string", "description": "Path to the file to read (relative or absolute)" },
        "select": { "type": "string", "description": "JSON selector supporting paths, slices, and multi-field projections: [4].title, a,b, [a,b], data[0:5].[a,b], or data[0:5].{alias:path}" },
        "offset": { "type": "integer", "description": "1-indexed line number to start reading from" },
        "limit": { "type": "integer", "description": "Maximum number of lines to read" }
      },
      "required": ["path"]
    },
    execute: execReadTool
  )

  reg.tools["write"] = AgentTool(
    name: "write",
    description: "Write content to a file. Creates parent directories automatically. Existing files must be read in this session before overwriting; new files can be created directly.",
    snippet: "Create or overwrite files",
    guidelines: @["Use write only for new files or complete rewrites; read existing files before overwriting."],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "path": { "type": "string", "description": "Path to the file to write (relative or absolute)" },
        "content": { "type": "string", "description": "Full text content to write" }
      },
      "required": ["path", "content"]
    },
    execute: execWriteTool
  )

  reg.tools["edit"] = AgentTool(
    name: "edit",
    description: "Edit one file with path+edits, or several files atomically with files. " &
      "Every replacement is matched against the original content before any write. Set preview=true to return " &
      "the combined diff without writing. If a write fails, files written earlier in the same call are rolled back. " &
      "Preserves UTF-8 BOM and untouched line endings, including mixed LF/CRLF files. " &
      "Do not re-read a file immediately after editing or writing it just to verify — edit/write errors on failure and tracks file state.",
    snippet: "Make precise single- or multi-file edits with exact text replacement",
    guidelines: @[
      "Read the target file before editing. Copy a short, unique oldText from the current file without using placeholders or line numbers.",
      "Batch disjoint changes to one file (merging nearby overlapping edits), or use files for related atomic changes across multiple files.",
      "To insert after an existing line, use oldText=\"anchor\\n\" and newText=\"anchor\\nadded\\n\", with the actual line in place of anchor. To delete oldText, use an empty newText."
    ],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "path": { "type": "string", "description": "Path to the single file to edit (relative or absolute)" },
        "edits": {
          "type": "array",
          "minItems": 1,
          "description": "List of non-overlapping {oldText, newText} replacements matched against the original file",
          "items": {
            "type": "object",
            "properties": {
              "oldText": { "type": "string", "minLength": 1,
                "description": "Non-empty, unique text copied exactly from the current file. For an insertion, use an existing line as the anchor." },
              "newText": { "type": "string",
                "description": "Replacement text. For an insertion, keep the anchor and put the insertion before or after it. Use an empty string for deletion." }
            },
            "required": ["oldText", "newText"]
          }
        },
        "preview": {
          "type": "boolean",
          "description": "Return the combined diff and write nothing. Useful before applying a multi-file patch."
        },
        "files": {
          "type": "array",
          "minItems": 1,
          "maxItems": 32,
          "description": "Atomic multi-file edit. Provide either path+edits or files, not both.",
          "items": {
            "type": "object",
            "properties": {
              "path": { "type": "string", "description": "Path to the file to edit (relative or absolute)" },
              "edits": {
                "type": "array",
                "minItems": 1,
                "description": "List of non-overlapping {oldText, newText} replacements matched against this file",
                "items": {
                  "type": "object",
                  "properties": {
                    "oldText": { "type": "string", "minLength": 1,
                      "description": "Non-empty, unique text copied exactly from the current file." },
                    "newText": { "type": "string",
                      "description": "Replacement text. Use an empty string for deletion." }
                  },
                  "required": ["oldText", "newText"]
                }
              }
            },
            "required": ["path", "edits"]
          }
        }
      }
    },
    execute: execEditTool
  )

  reg.tools["bash"] = AgentTool(
    name: "bash",
    description: "Execute a shell command in the workspace directory (Bash on Linux/macOS, Git Bash on Windows). Commands already start in <cwd>, so do not prepend 'cd <cwd> && '.",
    snippet: "Execute shell commands (git, build, test, etc.)",
    guidelines: @[
      "Do not use bash for routine file reading, searching, or listing (cat, sed, head, tail, grep, rg, find, ls); use the dedicated read/grep/find/ls tools instead.",
      "Commands in bash already run in <cwd>; omit redundant 'cd <cwd> && ' prefixes."
    ],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "command": { "type": "string", "description": "Shell command line to execute" },
        "timeout": { "type": "number", "description": "Optional timeout in seconds" },
        "pty": { "type": "boolean", "description": "Optional POSIX pseudo-terminal mode for TTY-dependent CLIs/wizards" },
        "input": { "type": "string", "description": "Optional stdin/PTY input payload to feed to the command" }
      },
      "required": ["command"]
    },
    execute: execBashTool
  )

  if includePowerShell or findExe("pwsh").len > 0:
    reg.tools["powershell"] = AgentTool(
      name: "powershell",
      description: "Execute a PowerShell command (`pwsh` or Windows PowerShell) with -NoProfile -NonInteractive.",
      snippet: "Execute PowerShell commands (Windows native automation and cmdlets)",
      guidelines: @[],
      exposure: teDirect,
      namespace: "builtin",
      parameters: %*{
        "type": "object",
        "properties": {
          "command": { "type": "string", "description": "PowerShell script/command to execute" },
          "timeout": { "type": "number", "description": "Optional timeout in seconds" }
        },
        "required": ["command"]
      },
      execute: execPowerShellTool
    )

  reg.tools["grep"] = AgentTool(
    name: "grep",
    description: "Search file contents for a regex or literal string pattern. Uses ripgrep when installed with a built-in pure-Nim fallback.",
    snippet: "Search file contents for patterns",
    guidelines: @["Use grep instead of shell grep/rg to search file contents."],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "pattern": { "type": "string", "description": "Pattern to search for" },
        "path": { "type": "string", "description": "Directory or file to search (default: workspace root)" },
        "glob": { "type": "string", "description": "Optional file glob filter such as '*.nim' or 'src/**/*.ts'" },
        "ignoreCase": { "type": "boolean", "description": "Case-insensitive search" },
        "literal": { "type": "boolean", "description": "Treat pattern as fixed literal text" },
        "context": { "type": "integer", "description": "Context lines before and after each match" },
        "limit": { "type": "integer", "description": "Max matches to return (default: 100)" }
      },
      "required": ["pattern"]
    },
    execute: execGrepTool
  )

  reg.tools["find"] = AgentTool(
    name: "find",
    description: "Find files in the workspace matching a glob pattern (`*`, `?`, `**`).",
    snippet: "Find files by glob pattern",
    guidelines: @["Use find instead of shell find to locate files by glob pattern."],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "pattern": { "type": "string", "description": "Glob pattern such as '*.nim' or 'src/**/*.nim'" },
        "path": { "type": "string", "description": "Directory to search in (default: workspace root)" },
        "limit": { "type": "integer", "description": "Max file paths to return (default: 1000)" }
      },
      "required": ["pattern"]
    },
    execute: execFindTool
  )

  reg.tools["ls"] = AgentTool(
    name: "ls",
    description: "List directory entries sorted alphabetically with '/' appended to directories.",
    snippet: "List directory contents",
    guidelines: @["Use ls instead of shell ls to inspect directory contents."],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "path": { "type": "string", "description": "Directory to list (default: workspace root)" },
        "limit": { "type": "integer", "description": "Max entries to return (default: 500)" }
      }
    },
    execute: execLsTool
  )

  reg.tools["ask_question"] = AgentTool(
    name: "ask_question",
    description: "Ask the user one or more structured multiple-choice questions in the TUI (supports single-select, multi-select, option descriptions, and custom text answers).",
    snippet: "Ask the user interactive multiple-choice questions to clarify ambiguous requirements or choices",
    guidelines: @["Use ask_question when requirements or design choices have distinct options the user should pick from."],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "questions": {
          "type": "array",
          "description": "Questions to present to the user in sequence",
          "items": {
            "type": "object",
            "properties": {
              "id": { "type": "string", "description": "Short identifier for the question" },
              "header": { "type": "string", "description": "Optional short category tag (e.g. 'Database', 'Auth')" },
              "question": { "type": "string", "description": "Clear question prompt shown to the user" },
              "options": {
                "type": "array",
                "description": "Choices presented to the user (put recommended choice first)",
                "items": {
                  "type": "object",
                  "properties": {
                    "label": { "type": "string", "description": "Concise option title" },
                    "description": { "type": "string", "description": "Optional trade-off or explanation" }
                  },
                  "required": ["label"]
                }
              },
              "multiSelect": { "type": "boolean", "description": "Allow selecting multiple options" },
              "allowOther": { "type": "boolean", "description": "Include a custom free-text 'Other' option (default: true)" }
            },
            "required": ["question", "options"]
          }
        }
      },
      "required": ["questions"]
    },
    execute: execAskQuestionTool
  )

  reg.tools["web_fetch"] = AgentTool(
    name: "web_fetch",
    description: "Fetch one public HTTP(S) URL or race fallback candidate/mirror URLs for a single query via urls (returning the first matching 2xx response). To fetch multiple independent URLs, issue multiple parallel web_fetch calls in the same turn instead of passing urls. Auto-detects Content-Type (JSON, HTML, XML, or plain text) when response_type is omitted; supports JSON select expressions (a.b, a,b, [a,b], items[0:5].[a,b], items[0:5].{alias:path}) with structure/preview fallback on miss, plus fetched_at/last_modified freshness metadata.",
    snippet: "Fetch public HTTP(S) URLs with JSON selection and freshness metadata",
    guidelines: @[
      "Use web_fetch for public URLs: pass `urls` only for fallback mirrors/candidates of a single query; to fetch multiple independent URLs, issue multiple parallel single-URL web_fetch calls in one turn.",
      "Use `select` for focused JSON extraction (`a.b`, `a,b`, `[a,b]`, `items[0:5].[a,b]`, `items[0:5].{alias:path}`). Avoid redundant full-document re-fetches when a focused request already returned the needed answer."
    ],
    exposure: teDirect,
    readOnly: true,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "url": { "type": "string", "description": "Absolute http:// or https:// URL" },
        "urls": { "type": "array", "items": { "type": "string" }, "description": "Fallback mirrors/candidates for a single query raced concurrently (returns one best 2xx response, preferring selector matches). For multiple independent URLs, emit separate parallel web_fetch calls instead." },
        "response_type": { "type": "string", "enum": ["auto", "json", "text", "html"], "description": "Expected response handling (default auto; detects JSON/HTML/XML/text from Content-Type without forcing JSON on non-JSON responses)" },
        "select": { "type": "string", "description": "Optional JSON selector: path (a.b), slice (items[0:5]), comma paths (a,b), bracket list ([a,b] or items[0:5].[a,b]), or object projection (items[0:5].{alias:path}). Ignored for non-JSON in auto mode; returns structure/preview fallback on miss." },
        "timeout_ms": { "type": "integer", "description": "Request timeout in milliseconds (1000-60000, default 8000, capped at 4000 per candidate for multiple URLs)" },
        "max_chars": { "type": "integer", "description": "Max characters to return (default 20000)" }
      }
    },
    execute: execWebFetchTool
  )

  reg.tools["web_search"] = AgentTool(
    name: "web_search",
    description: "Search the web for current information and return ranked titles and URLs. Uses NIYA_SEARCH_URL when configured, or DuckDuckGo HTML otherwise.",
    snippet: "Search the web for current information and URLs",
    guidelines: @["Prefer web_fetch(urls=[...]) when you already know candidate public URLs/APIs; use web_search only when you need to discover unknown URLs (may be unavailable without NIYA_SEARCH_URL or proxy)."],
    exposure: teDirect,
    readOnly: true,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "query": { "type": "string", "description": "Search query" },
        "max_results": { "type": "integer", "description": "Number of results (default 5, max 10)" }
      },
      "required": ["query"]
    },
    execute: execWebSearchTool
  )

  reg.tools["apply_patch"] = AgentTool(
    name: "apply_patch",
    description: "Apply a multi-file patch in Codex/Mote format (`*** Begin Patch` ... `*** End Patch`, supporting Add File, Update File, Move to, and Delete File). Existing files must be read first.",
    snippet: "Apply multi-file structured patches",
    guidelines: @["Use apply_patch or edit for targeted source edits."],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "patch": { "type": "string", "description": "Patch payload starting with '*** Begin Patch' and ending with '*** End Patch'" }
      },
      "required": ["patch"]
    },
    execute: execApplyPatchTool
  )

  reg.tools["delete_file"] = AgentTool(
    name: "delete_file",
    description: "Delete a workspace file safely with rewind snapshot capture.",
    snippet: "Delete a file",
    guidelines: @[],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "path": { "type": "string", "description": "Path to the file to delete" }
      },
      "required": ["path"]
    },
    execute: execDeleteFileTool
  )

  reg.tools["move_file"] = AgentTool(
    name: "move_file",
    description: "Move or rename a file within the workspace safely with rewind snapshot capture.",
    snippet: "Move or rename a file",
    guidelines: @[],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "source": { "type": "string", "description": "Existing source file path" },
        "destination": { "type": "string", "description": "New destination file path" }
      },
      "required": ["source", "destination"]
    },
    execute: execMoveFileTool
  )

  reg.tools["git_status"] = AgentTool(
    name: "git_status",
    description: "Inspect repository working tree status safely (read-only).",
    snippet: "Show git working tree status",
    guidelines: @[],
    exposure: teDirect,
    readOnly: true,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "path": { "type": "string", "description": "Optional path filter" }
      }
    },
    execute: execGitStatusTool
  )

  reg.tools["git_diff"] = AgentTool(
    name: "git_diff",
    description: "Inspect repository git diff safely (read-only).",
    snippet: "Show git diff",
    guidelines: @[],
    exposure: teDirect,
    readOnly: true,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "staged": { "type": "boolean", "description": "Inspect staged changes (--staged)" },
        "base": { "type": "string", "description": "Optional base ref" },
        "path": { "type": "string", "description": "Optional path filter" }
      }
    },
    execute: execGitDiffTool
  )

  reg.tools["git_log"] = AgentTool(
    name: "git_log",
    description: "Inspect recent git commit history safely (read-only).",
    snippet: "Show recent git log",
    guidelines: @[],
    exposure: teDirect,
    readOnly: true,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "limit": { "type": "integer", "description": "Maximum number of commits (default 20, max 100)" },
        "path": { "type": "string", "description": "Optional path filter" }
      }
    },
    execute: execGitLogTool
  )

  reg.tools["memory"] = AgentTool(
    name: "memory",
    description: "List, add, or delete cross-session personal memories (rejects secrets automatically).",
    snippet: "Manage cross-session personal memory",
    guidelines: @[],
    exposure: teDirect,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "action": { "type": "string", "enum": ["list", "add", "delete"], "description": "Memory operation" },
        "text": { "type": "string", "description": "Memory text (for add, max 500 chars)" },
        "id": { "type": "string", "description": "Memory id or 1-based index (for delete)" },
        "tags": { "type": "array", "items": { "type": "string" }, "description": "Optional tags" }
      },
      "required": ["action"]
    },
    execute: execMemoryTool
  )

  reg.tools["search_sessions"] = AgentTool(
    name: "search_sessions",
    description: "Search persisted past sessions by title, path, or transcript content.",
    snippet: "Search persisted sessions",
    guidelines: @[],
    exposure: teDirect,
    readOnly: true,
    namespace: "builtin",
    parameters: %*{
      "type": "object",
      "properties": {
        "query": { "type": "string", "description": "Search query keywords" },
        "limit": { "type": "integer", "description": "Maximum hits to return (default 10)" },
        "all_workspaces": { "type": "boolean", "description": "Search across all workspaces instead of current cwd" }
      },
      "required": ["query"]
    },
    execute: execSearchSessionsTool
  )

  reg.tools["tool_search"] = makeToolSearchTool(reg)

proc enableShellTaskParameters*(reg: ToolRegistry) =
  for name in ["bash", "powershell"]:
    if not reg.tools.hasKey(name): continue
    var tool = reg.tools[name]
    let props = tool.parameters["properties"]
    if props.hasKey("background"): continue
    tool.description.add(" Set background=true to start a session shell task and return its id. " &
      "Use action=list to see tasks, or action=log/stop with an id. The log returns the latest output and task status.")
    tool.parameters.delete("required")
    props["action"] = %*{"type": "string", "enum": ["run", "list", "log", "stop"],
                        "description": "Defaults to run, which requires command."}
    props["background"] = %*{"type": "boolean", "description": "Start the command in the background."}
    props["id"] = %*{"type": "integer", "description": "Shell task id for log or stop."}
    reg.tools[name] = tool

proc syncInitialToolOrder*(reg: ToolRegistry) =
  ## Snapshot deterministic fixed prefix order for base active tools and static prompt `<tools>`/`<rules>`.
  if reg.isNil:
    return
  var ordered: seq[string] = @[]
  var seen = initHashSet[string]()
  for name in BuiltInToolOrder:
    if reg.tools.hasKey(name) and name in reg.activeNames and reg.tools[name].exposure != teHidden:
      ordered.add(name)
      seen.incl(name)
  for name, tool in reg.tools.pairs:
    if name notin seen and name in reg.activeNames and tool.exposure != teHidden:
      ordered.add(name)
      seen.incl(name)
  reg.toolOrder = ordered
  reg.basePromptTools = ordered

proc newToolRegistry*(enabledList: openArray[string], includePowerShell = defined(windows)): ToolRegistry =
  ## Create a ToolRegistry and activate the requested startup tool names.
  result = ToolRegistry(
    tools: initOrderedTable[string, AgentTool](),
    activeNames: initHashSet[string](),
    discoverableNames: initHashSet[string]()
  )
  result.registerBuiltInTools(includePowerShell)
  for name in enabledList:
    if result.tools.hasKey(name):
      result.activeNames.incl(name)
  result.syncInitialToolOrder()

proc applyToolOverrides*(reg: ToolRegistry, entries: openArray[string]) =
  ## Apply both execution and discovery restrictions to a loadout.
  var active, discoverable: seq[string]
  for name in reg.activeNames: active.add(name)
  for name in reg.discoverableNames: discoverable.add(name)
  reg.activeNames.clear()
  reg.discoverableNames.clear()
  for name in applyToolListSpec(active, entries):
    if reg.tools.hasKey(name) and reg.tools[name].exposure != teHidden:
      reg.activeNames.incl(name)
  for name in applyToolListSpec(discoverable, entries):
    if reg.tools.hasKey(name) and reg.tools[name].exposure in {teDeferred, teCodemode}:
      reg.discoverableNames.incl(name)
  for i in countdown(reg.basePromptTools.high, 0):
    let bname = reg.basePromptTools[i]
    if bname notin reg.activeNames or not reg.tools.hasKey(bname) or
        reg.tools[bname].exposure == teHidden:
      reg.basePromptTools.delete(i)
  for name in reg.activeNames:
    if name notin reg.toolOrder and reg.tools.hasKey(name) and reg.tools[name].exposure != teHidden:
      reg.toolOrder.add(name)

proc declaredToolSchemas*(reg: ToolRegistry): seq[ToolSchemaDef] =
  ## Build the list of tool JSON schemas exposed directly to the LLM on the next turn.
  ## Preserves fixed prefix ordering for initial tools and appends newly activated tools at the tail.
  var emitted = initHashSet[string]()
  for name in reg.toolOrder:
    if reg.tools.hasKey(name) and name in reg.activeNames:
      let tool = reg.tools[name]
      if tool.exposure != teHidden:
        emitted.incl(name)
        result.add(ToolSchemaDef(
          name: tool.name,
          description: tool.description,
          parameters: tool.parameters
        ))
  for name in BuiltInToolOrder:
    if name notin emitted and reg.tools.hasKey(name) and name in reg.activeNames:
      let tool = reg.tools[name]
      if tool.exposure != teHidden:
        emitted.incl(name)
        reg.toolOrder.add(name)
        result.add(ToolSchemaDef(
          name: tool.name,
          description: tool.description,
          parameters: tool.parameters
        ))
  for name, tool in reg.tools.pairs:
    if name notin emitted and name in reg.activeNames and tool.exposure != teHidden:
      emitted.incl(name)
      reg.toolOrder.add(name)
      result.add(ToolSchemaDef(
        name: tool.name,
        description: tool.description,
        parameters: tool.parameters
      ))

proc invokeTool*(reg: ToolRegistry, name: string, args: JsonNode, ctx: ToolContext): ToolOutput =
  ## Execute a registered tool by name, returning structured ToolOutput.
  if not reg.tools.hasKey(name):
    return errorOutput("Unknown tool: " & name)
  let tool = reg.tools[name]
  if tool.exposure == teHidden:
    return errorOutput("Tool '" & name & "' is hidden by configuration.")
  if name notin reg.activeNames:
    return errorOutput("Tool '" & name & "' is not enabled.")
  try:
    if not ctx.isNil and tool.namespace.startsWith("mcp_"):
      let denial = ctx.security.checkMcpAccess(name)
      if denial.len > 0: return errorOutput(denial)
    return tool.execute(if args.isNil: newJObject() else: args, ctx)
  except CatchableError as e:
    return errorOutput("Tool '" & name & "' raised an exception: " & e.msg)
