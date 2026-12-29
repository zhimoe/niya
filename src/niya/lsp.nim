# Lightweight zero-dependency stdio JSON-RPC 2.0 LSP client for post-edit diagnostics.

import std/[json, monotimes, options, os, osproc, streams, strutils, tables, times]
import ./[config, tools, trust, utf8]

const
  MaxLspDiagnosticsPerFile* = 20
  MaxLspBufferBytes = 4 * 1024 * 1024

type
  LspDiagnostic* = object
    filePath*: string
    line*: int
    col*: int
    severity*: string # "error", "warning", "info", "hint"
    message*: string
    source*: string

  LspServerSession = ref object
    name: string
    cfg: LspServerConfig
    process: Process
    nextId: int
    pendingBuf: string
    initialized: bool
    failed: bool
    docVersions: Table[string, int]
    latestDiagnostics: Table[string, seq[LspDiagnostic]]

  LspManager* = ref object
    cwd*: string
    settings*: LspSettings
    policy*: SecurityPolicy
    sessions: OrderedTable[string, LspServerSession]

proc filePathToUri*(path: string): string =
  ## Convert a local filesystem path into a standards-compliant file:// URI.
  let canon = normalizedPath(if path.isAbsolute: path else: getCurrentDir() / path)
  var p = canon.replace('\\', '/')
  if not p.startsWith("/"):
    p = "/" & p
  var encoded = newStringOfCap(p.len + 16)
  for ch in p:
    if ch in {'a'..'z', 'A'..'Z', '0'..'9', '/', '-', '_', '.', '~', ':'}:
      encoded.add(ch)
    else:
      encoded.add('%')
      encoded.add(toHex(ord(ch), 2))
  "file://" & encoded

proc defaultLspPresets(timeoutMs: int): seq[tuple[name: string, cfg: LspServerConfig]] =
  @[
    ("nim", LspServerConfig(command: "nimlangserver", args: @[], extensions: @[".nim", ".nims"], languageId: "nim", timeoutMs: timeoutMs)),
    ("typescript", LspServerConfig(command: "typescript-language-server", args: @["--stdio"], extensions: @[".ts", ".tsx", ".js", ".jsx", ".mts", ".cts"], languageId: "typescript", timeoutMs: timeoutMs)),
    ("python", LspServerConfig(command: "pyright-langserver", args: @["--stdio"], extensions: @[".py"], languageId: "python", timeoutMs: timeoutMs)),
    ("go", LspServerConfig(command: "gopls", args: @[], extensions: @[".go"], languageId: "go", timeoutMs: timeoutMs)),
    ("rust", LspServerConfig(command: "rust-analyzer", args: @[], extensions: @[".rs"], languageId: "rust", timeoutMs: timeoutMs))
  ]

proc newLspManager*(cwd: string, settings: LspSettings, policy: SecurityPolicy = nil): LspManager =
  LspManager(
    cwd: normalizedPath(if cwd.isAbsolute: cwd else: getCurrentDir() / cwd),
    settings: settings,
    policy: policy,
    sessions: initOrderedTable[string, LspServerSession]()
  )

proc writeLspFrame(s: LspServerSession, payload: JsonNode): bool =
  if s.isNil or s.process.isNil:
    return false
  try:
    let body = encodeJsonUtf8(payload)
    let frame = "Content-Length: " & $body.len & "\r\n\r\n" & body
    s.process.inputStream.write(frame)
    s.process.inputStream.flush()
    true
  except CatchableError:
    s.failed = true
    false

proc tryPopLspMessage(s: LspServerSession): Option[JsonNode] =
  let headerEnd = s.pendingBuf.find("\r\n\r\n")
  if headerEnd < 0:
    return none(JsonNode)
  let headerBlock = s.pendingBuf[0 ..< headerEnd]
  var contentLen = -1
  for line in headerBlock.split("\r\n"):
    let colon = line.find(':')
    if colon > 0 and line[0 ..< colon].strip().toLowerAscii() == "content-length":
      try:
        contentLen = parseInt(line[colon + 1 .. ^1].strip())
      except ValueError:
        contentLen = -1
  if contentLen < 0 or contentLen > MaxLspBufferBytes:
    s.pendingBuf.setLen(0)
    s.failed = true
    return none(JsonNode)
  let bodyStart = headerEnd + 4
  let totalLen = bodyStart + contentLen
  if s.pendingBuf.len < totalLen:
    return none(JsonNode)
  let body = s.pendingBuf[bodyStart ..< totalLen]
  s.pendingBuf = if totalLen < s.pendingBuf.len: s.pendingBuf[totalLen .. ^1] else: ""
  try:
    return some(parseJson(body))
  except CatchableError:
    return none(JsonNode)

proc parseSeverity(code: int): string =
  case code
  of 1: "error"
  of 2: "warning"
  of 3: "info"
  of 4: "hint"
  else: "warning"

proc handleIncomingMessage(s: LspServerSession, msg: JsonNode, targetUri: string,
                           expectedRespId: int, sawResp: var bool, sawTargetDiag: var bool) =
  if msg.isNil or msg.kind != JObject:
    return
  if expectedRespId > 0 and msg.hasKey("id") and msg["id"].kind == JInt and msg["id"].getInt() == expectedRespId:
    sawResp = true
    return
  let meth = msg{"method"}.getStr("")
  if meth == "textDocument/publishDiagnostics":
    let params = msg{"params"}
    if not params.isNil and params.kind == JObject:
      let uri = params{"uri"}.getStr("")
      var list: seq[LspDiagnostic] = @[]
      let diags = params{"diagnostics"}
      if not diags.isNil and diags.kind == JArray:
        for d in diags.items:
          if d.kind != JObject: continue
          let sevCode = d{"severity"}.getInt(2)
          if sevCode > 2: continue # keep errors & warnings
          let startPos = d{"range"}{"start"}
          list.add(LspDiagnostic(
            filePath: uri,
            line: startPos{"line"}.getInt(0) + 1,
            col: startPos{"character"}.getInt(0) + 1,
            severity: parseSeverity(sevCode),
            message: d{"message"}.getStr("").replace("\r\n", " ").replace('\n', ' ').strip(),
            source: d{"source"}.getStr("")
          ))
      s.latestDiagnostics[uri] = list
      if uri == targetUri:
        sawTargetDiag = true
  elif msg.hasKey("id") and meth.len > 0:
    # Reply cleanly to server-initiated requests (e.g. workspace/configuration, client/registerCapability).
    let reqId = msg["id"]
    if meth == "workspace/configuration":
      discard s.writeLspFrame(%*{"jsonrpc": "2.0", "id": reqId, "result": [newJNull()]})
    else:
      discard s.writeLspFrame(%*{"jsonrpc": "2.0", "id": reqId, "result": newJNull()})

proc pollLspUntil(s: LspServerSession, timeoutMs: int, targetUri = "", expectedRespId = 0): bool =
  let deadline = getMonoTime() + initDuration(milliseconds = max(50, timeoutMs))
  var sawResp = false
  var sawTargetDiag = false
  while getMonoTime() < deadline and not s.failed and not s.process.isNil:
    discard readAvailableFd(s.process.errorHandle())
    let (chunk, eof) = readAvailableFd(s.process.outputHandle())
    if chunk.len > 0:
      s.pendingBuf.add(chunk)
      if s.pendingBuf.len > MaxLspBufferBytes:
        s.pendingBuf.setLen(0)
        s.failed = true
        return false
      while true:
        let msgOpt = s.tryPopLspMessage()
        if msgOpt.isNone: break
        s.handleIncomingMessage(msgOpt.get, targetUri, expectedRespId, sawResp, sawTargetDiag)
      if (expectedRespId > 0 and sawResp) or (targetUri.len > 0 and sawTargetDiag):
        return true
    elif eof:
      s.failed = true
      return false
    else:
      if s.process.peekExitCode() != -1:
        s.failed = true
        return false
      sleep(15)
  (expectedRespId > 0 and sawResp) or (targetUri.len > 0 and sawTargetDiag)

proc resolveServerForFile(mgr: LspManager, filePath: string): Option[tuple[name: string, cfg: LspServerConfig]] =
  let ext = splitFile(filePath).ext.toLowerAscii()
  if ext.len == 0:
    return none(tuple[name: string, cfg: LspServerConfig])
  for name, cfg in mgr.settings.servers.pairs:
    if ext in cfg.extensions:
      return some((name, cfg))
  if mgr.settings.servers.len == 0:
    for item in defaultLspPresets(mgr.settings.timeoutMs):
      if ext in item.cfg.extensions and findExe(item.cfg.command).len > 0:
        return some(item)
  none(tuple[name: string, cfg: LspServerConfig])

proc ensureSession(mgr: LspManager, name: string, cfg: LspServerConfig): LspServerSession =
  if mgr.sessions.hasKey(name):
    let existing = mgr.sessions[name]
    if not existing.failed and not existing.process.isNil and existing.process.peekExitCode() == -1:
      return existing
    if not existing.process.isNil:
      killProcessTree(existing.process)
      try: discard existing.process.waitForExit(timeout = 500) except CatchableError: discard
      try: existing.process.close() except CatchableError: discard
    mgr.sessions.del(name)

  let exePath = if cfg.command.isAbsolute: cfg.command else: findExe(cfg.command)
  if exePath.len == 0:
    return nil

  var launchExe = exePath
  var launchArgs = cfg.args
  let env = if not mgr.policy.isNil: mgr.policy.processEnvironment() else: nil
  if not mgr.policy.isNil and not mgr.policy.sandboxWrap.isNil:
    try:
      (launchExe, launchArgs) = mgr.policy.wrapProcess(exePath, cfg.args, mgr.cwd)
    except CatchableError:
      return nil

  let procObj = try:
    startProcess(launchExe, workingDir = mgr.cwd, args = launchArgs, env = env, options = {poUsePath})
  except CatchableError:
    return nil

  let sess = LspServerSession(
    name: name,
    cfg: cfg,
    process: procObj,
    nextId: 1,
    docVersions: initTable[string, int](),
    latestDiagnostics: initTable[string, seq[LspDiagnostic]]()
  )
  let initId = sess.nextId
  inc sess.nextId
  let rootUri = filePathToUri(mgr.cwd)
  let initReq = %*{
    "jsonrpc": "2.0",
    "id": initId,
    "method": "initialize",
    "params": {
      "processId": getCurrentProcessId(),
      "rootUri": rootUri,
      "capabilities": {
        "textDocument": {
          "publishDiagnostics": {}
        }
      },
      "workspaceFolders": [{ "uri": rootUri, "name": extractFilename(mgr.cwd) }]
    }
  }
  if not sess.writeLspFrame(initReq) or not sess.pollLspUntil(max(1500, cfg.timeoutMs), expectedRespId = initId):
    killProcessTree(procObj)
    try: discard procObj.waitForExit(timeout = 500) except CatchableError: discard
    try: procObj.close() except CatchableError: discard
    return nil

  discard sess.writeLspFrame(%*{ "jsonrpc": "2.0", "method": "initialized", "params": {} })
  sess.initialized = true
  mgr.sessions[name] = sess
  sess

proc notifyAndCollectDiagnostics*(mgr: LspManager, filePath: string, content: string): seq[LspDiagnostic] =
  ## Notify the matching LSP server about a newly written/edited file and wait briefly for diagnostics.
  if mgr.isNil or not mgr.settings.enabled:
    return @[]
  let serverOpt = mgr.resolveServerForFile(filePath)
  if serverOpt.isNone:
    return @[]
  let (name, cfg) = serverOpt.get
  let sess = mgr.ensureSession(name, cfg)
  if sess.isNil or sess.failed:
    return @[]

  let uri = filePathToUri(filePath)
  let ver = sess.docVersions.getOrDefault(uri, 0) + 1
  sess.docVersions[uri] = ver
  sess.latestDiagnostics.del(uri)

  if ver == 1:
    discard sess.writeLspFrame(%*{
      "jsonrpc": "2.0",
      "method": "textDocument/didOpen",
      "params": {
        "textDocument": {
          "uri": uri,
          "languageId": cfg.languageId,
          "version": ver,
          "text": content
        }
      }
    })
  else:
    discard sess.writeLspFrame(%*{
      "jsonrpc": "2.0",
      "method": "textDocument/didChange",
      "params": {
        "textDocument": { "uri": uri, "version": ver },
        "contentChanges": [{ "text": content }]
      }
    })
  discard sess.writeLspFrame(%*{
    "jsonrpc": "2.0",
    "method": "textDocument/didSave",
    "params": {
      "textDocument": { "uri": uri },
      "text": content
    }
  })

  discard sess.pollLspUntil(cfg.timeoutMs, targetUri = uri)
  let diags = sess.latestDiagnostics.getOrDefault(uri, @[])
  let relPath = try: relativePath(safeCanonicalPath(filePath), safeCanonicalPath(mgr.cwd)).replace('\\', '/')
    except CatchableError: filePath
  for i in 0 ..< min(MaxLspDiagnosticsPerFile, diags.len):
    var d = diags[i]
    d.filePath = relPath
    result.add(d)

proc formatLspDiagnostics*(diags: seq[LspDiagnostic]): string =
  if diags.len == 0:
    return ""
  var lines = @["[lsp diagnostics]"]
  for d in diags:
    let src = if d.source.len > 0: " (" & d.source & ")" else: ""
    lines.add(d.filePath & ":" & $d.line & ":" & $d.col & " [" & d.severity & "]" & src & " " & d.message)
  lines.join("\n")

proc closeAll*(mgr: LspManager) =
  if mgr.isNil:
    return
  for _, sess in mgr.sessions.pairs:
    if sess.process.isNil:
      continue
    if not sess.failed and sess.process.peekExitCode() == -1:
      let sid = sess.nextId
      inc sess.nextId
      discard sess.writeLspFrame(%*{ "jsonrpc": "2.0", "id": sid, "method": "shutdown", "params": newJNull() })
      discard sess.writeLspFrame(%*{ "jsonrpc": "2.0", "method": "exit", "params": newJNull() })
      try: sess.process.inputStream.close() except CatchableError: discard
      discard sess.process.waitForExit(timeout = 300)
    if sess.process.peekExitCode() == -1:
      killProcessTree(sess.process)
      discard sess.process.waitForExit(timeout = 300)
    try: sess.process.close() except CatchableError: discard
    sess.process = nil
  mgr.sessions.clear()
