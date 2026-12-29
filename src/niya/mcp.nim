# Model Context Protocol (MCP) client: stdio & streamable HTTP transports, mcp.json config, tools, and resources.

from std/rlocks import RLock, initRLock, deinitRLock
import std/[algorithm, asyncdispatch, asyncstreams, atomics, base64, hashes, httpclient, json, locks, monotimes, options, os, osproc, sets, streams, strtabs, strutils, tables, tempfiles, times, uri]
when defined(windows):
  import std/winlean
else:
  import std/posix
import ./[redaction, types, config, http_runtime, tools, trust, taint, utf8, mcp_oauth, release_info]

const
  McpProtocolVersion* = "2025-06-18"
  McpToolMaxTextBytes* = 20 * 1024
  MaxMcpServerInstructChars* = 4096
  MaxMcpTotalInstructChars* = 12288
  MaxMcpImagesBase64Bytes* = 11_184_810 # ~8 MiB raw image budget

type
  McpAbortError = object of IOError
  McpProtocolError = object of IOError
  McpSessionExpired = object of IOError
  McpAuthRejected = object of McpOAuthError

  McpFailureKind* = enum
    mcfNone = ""
    mcfAuth = "authentication"
    mcfNetwork = "network"
    mcfProtocol = "protocol"

  McpTransportKind* = enum
    mtkStdio = "stdio"
    mtkHttp = "streamable-http"
    mtkSse = "sse"

  McpServerConfig* = object
    name*: string
    transportKind*: McpTransportKind
    command*: string
    args*: seq[string]
    cwd*: string
    envRaw*: Table[string, string]
    url*: string
    headersRaw*: Table[string, string]
    timeoutSec*: int
    enabled*: bool
    lazy*: bool
    exposure*: ToolExposure
    toolExposure*: OrderedTable[string, ToolExposure]
    description*: string
    source*: string
    oauth*: McpOAuthOptions

  McpConnectionState* = enum
    mcsIdle = "idle"
    mcsConnecting = "connecting"
    mcsConnected = "connected"
    mcsFailed = "failed"
    mcsDisabled = "disabled"

  McpRemoteTool* = object
    rawName*: string
    qualifiedName*: string
    description*: string
    inputSchema*: JsonNode
    outputSchema*: JsonNode
    effectiveExposure*: ToolExposure
    readOnlyHint*: bool

  McpServerSessionObj = object
    config*: McpServerConfig
    state*: McpConnectionState
    lastError*: string
    failureKind*: McpFailureKind
    serverName*: string
    serverVersion*: string
    instructions*: string
    hasResources*: bool
    hasPrompts*: bool
    supportsToolsListChanged*: bool
    toolsListChanged*: bool
    resourcesListChanged*: bool
    promptsListChanged*: bool
    remoteTools*: seq[McpRemoteTool]
    nextReqId*: int
    rpcLock*: Lock
    connectionLock: RLock
    lockInit*: bool
    # Stdio state
    process*: Process
    stdoutBuf*: string
    stderrTail*: string
    # Streamable HTTP / Legacy SSE state
    httpSessionId*: string
    ssePostUrl*: string
    protocolVersion: string
    resolvedHeaders*: Table[string, string]
    proxyUrl*: string
    oauthFile: string
    bundle: ConfigBundle
    security: SecurityPolicy

  McpServerSession* = ref McpServerSessionObj

  McpManager* = ref object
    servers*: OrderedTable[string, McpServerSession]
    diagnostics*: seq[string]
    workspaceRoot*: string
    registry*: ToolRegistry
    cfg*: ConfigBundle
    security*: SecurityPolicy
    toolOverrides*: seq[seq[string]]
    resourcesRegistered*: bool
    promptsRegistered*: bool
    lazyDirectTools*: HashSet[string]
    bgPending*: Atomic[int]
    bgThreads*: seq[Thread[McpBgConnectJob]]
    bgStarted*: bool

  McpBgConnectJob = object
    sess: McpServerSession
    cfg: ConfigBundle
    security: SecurityPolicy
    pendingCounter: ptr Atomic[int]

when defined(windows):
  proc peekPipeMcp(
    hNamedPipe: Handle,
    lpBuffer: pointer,
    nBufferSize: int32,
    lpBytesRead: ptr int32,
    lpTotalBytesAvail: ptr int32,
    lpBytesLeftThisMessage: ptr int32
  ): WINBOOL {.stdcall, dynlib: "kernel32", importc: "PeekNamedPipe".}

# Naming & pattern rules (matching Pi's mcp__<server>__<tool> specification)

proc `=destroy`(x: McpServerSessionObj) =
  if x.lockInit:
    deinitLock(x.rpcLock)
    deinitRLock(x.connectionLock)

proc `=copy`(dest: var McpServerSessionObj, src: McpServerSessionObj) {.error.}

proc newMcpServerSession*(config: McpServerConfig, state = mcsIdle): McpServerSession =
  result = McpServerSession(config: config, state: state)
  initLock(result.rpcLock)
  initRLock(result.connectionLock)
  result.lockInit = true

proc sanitizeMcpIdent*(raw: string): string =
  ## Replace any character outside [A-Za-z0-9_] with '_'.
  result = newStringOfCap(raw.len)
  for ch in raw:
    if ch in {'A'..'Z', 'a'..'z', '0'..'9', '_'}:
      result.add(ch)
    else:
      result.add('_')

proc canonicalServerKey*(name: string): string =
  name.toLowerAscii().replace('-', '_')

proc isValidServerName*(name: string): bool =
  if name.len == 0:
    return false
  for ch in name:
    if ch notin {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}:
      return false
  true

proc resolveEffectiveExposure*(srv: McpServerConfig, rawToolName: string): ToolExposure =
  ## Resolve toolExposure overrides (exact match wins over first wildcard match, then server exposure).
  if srv.toolExposure.hasKey(rawToolName):
    return srv.toolExposure[rawToolName]
  for pat, exp in srv.toolExposure.pairs:
    if '*' in pat or '?' in pat:
      if matchGlob(pat, rawToolName):
        return exp
  srv.exposure

# mcp.json loading & CLI add/remove persistence

proc mergeMcpFile(
  servers: var OrderedTable[string, McpServerConfig],
  canonicalMap: var Table[string, string],
  path: string,
  source: string,
  cwd: string,
  diagnostics: var seq[string],
  isOverrideScope: bool
) =
  let parsed = readJsonFileSafe(path, diagnostics)
  if parsed.isNone or parsed.get.kind != JObject:
    return
  let root = parsed.get
  let srvObj = if root.hasKey("mcpServers") and root["mcpServers"].kind == JObject:
    root["mcpServers"]
  else:
    return

  for rawName, entry in srvObj.pairs:
    if entry.kind != JObject:
      diagnostics.add("MCP server '" & rawName & "' in " & path & " must be an object")
      continue
    if not isValidServerName(rawName):
      diagnostics.add("Invalid MCP server name '" & rawName & "' in " & path)
      continue

    let canon = canonicalServerKey(rawName)
    let hasCmd = entry.hasKey("command") and entry["command"].kind == JString
    let hasUrl = entry.hasKey("url") and entry["url"].kind == JString
    let rawType = entry{"type"}.getStr("").toLowerAscii()

    if rawType == "sse" and not hasUrl:
      diagnostics.add("MCP server '" & rawName & "' with type 'sse' requires a `url`.")
      continue

    # Project override without command/url/type patches enabled / exposure / toolExposure on existing user server
    if isOverrideScope and not hasCmd and not hasUrl and rawType.len == 0 and canonicalMap.hasKey(canon):
      let origName = canonicalMap[canon]
      var existing = servers[origName]
      if entry.hasKey("enabled") and entry["enabled"].kind == JBool:
        existing.enabled = entry["enabled"].getBool()
      if entry.hasKey("exposure") and entry["exposure"].kind == JString:
        existing.exposure = parseToolExposure(entry["exposure"].getStr(), existing.exposure)
      if entry.hasKey("toolExposure") and entry["toolExposure"].kind == JObject:
        for tk, tv in entry["toolExposure"].pairs:
          if tv.kind == JString:
            existing.toolExposure[tk] = parseToolExposure(tv.getStr(), existing.exposure)
      servers[origName] = existing
      continue

    if not hasCmd and not hasUrl:
      diagnostics.add("MCP server '" & rawName & "' in " & path & " requires either `command` (stdio) or `url` (streamable HTTP).")
      continue

    let tkind = if hasCmd: mtkStdio elif rawType == "sse": mtkSse else: mtkHttp
    var args: seq[string] = @[]
    if entry.hasKey("args") and entry["args"].kind == JArray:
      for a in entry["args"].items:
        if a.kind == JString:
          args.add(expandTilde(a.getStr()))

    var envMap = initTable[string, string]()
    if entry.hasKey("env") and entry["env"].kind == JObject:
      for ek, ev in entry["env"].pairs:
        if ev.kind == JString:
          envMap[ek] = ev.getStr()

    var hdrMap = initTable[string, string]()
    if entry.hasKey("headers") and entry["headers"].kind == JObject:
      for hk, hv in entry["headers"].pairs:
        if hv.kind == JString:
          hdrMap[hk] = hv.getStr()

    var toolExp = initOrderedTable[string, ToolExposure]()
    let srvExp = parseToolExposure(entry{"exposure"}.getStr("codemode"), teCodemode)
    if entry.hasKey("toolExposure") and entry["toolExposure"].kind == JObject:
      for tk, tv in entry["toolExposure"].pairs:
        if tv.kind == JString:
          toolExp[tk] = parseToolExposure(tv.getStr(), srvExp)

    let rawSrvCwd = entry{"cwd"}.getStr("")
    let srvCwd = if rawSrvCwd.len > 0: resolvePathFrom(rawSrvCwd, cwd) else: cwd

    if canonicalMap.hasKey(canon) and canonicalMap[canon] != rawName:
      servers.del(canonicalMap[canon])
    canonicalMap[canon] = rawName

    let oauth = entry{"oauth"}
    servers[rawName] = McpServerConfig(
      name: rawName,
      transportKind: tkind,
      command: expandTilde(entry{"command"}.getStr("")),
      args: args,
      cwd: srvCwd,
      envRaw: envMap,
      url: entry{"url"}.getStr(""),
      headersRaw: hdrMap,
      timeoutSec: max(1, entry{"timeout"}.getInt(60)),
      enabled: entry{"enabled"}.getBool(true),
      lazy: entry{"lazy"}.getBool(entry{"deferConnect"}.getBool(entry{"lazyConnect"}.getBool(false))),
      exposure: srvExp,
      toolExposure: toolExp,
      description: entry{"description"}.getStr(""),
      source: source,
      oauth: McpOAuthOptions(clientId: oauth{"clientId"}.getStr(), clientSecret: oauth{"clientSecret"}.getStr(),
        clientName: oauth{"clientName"}.getStr(), scope: oauth{"scope"}.getStr(),
        metadataUrl: oauth{"authServerMetadataUrl"}.getStr(), callbackUrl: oauth{"callbackUrl"}.getStr(),
        callbackPort: oauth{"callbackPort"}.getInt())
    )

proc loadMcpConfigs*(cfg: ConfigBundle): tuple[servers: OrderedTable[string, McpServerConfig], diagnostics: seq[string]] =
  ## Load MCP servers from ~/.niya/agent/mcp.json and (when project is trusted) .niya/mcp.json.
  var servers = initOrderedTable[string, McpServerConfig]()
  var canonMap = initTable[string, string]()
  var diags: seq[string] = @[]

  mergeMcpFile(servers, canonMap, cfg.agentDir / "mcp.json", "user", cfg.cwd, diags, isOverrideScope = false)
  if cfg.projectTrusted:
    mergeMcpFile(servers, canonMap, cfg.cwd / ProjectConfigDirName / "mcp.json", "project", cfg.cwd, diags, isOverrideScope = true)

  (servers, diags)

proc findMcpConfig*(cfg: ConfigBundle, name: string): McpServerConfig =
  for serverName, server in loadMcpConfigs(cfg).servers.pairs:
    if canonicalServerKey(serverName) == canonicalServerKey(name):
      return server
  raise newException(ValueError, "Unknown MCP server '" & name & "'")

proc signInMcp*(cfg: ConfigBundle, server: McpServerConfig, openBrowser = true,
                announce: proc(url: string) {.closure.}) =
  if server.transportKind != mtkHttp:
    raise newException(ValueError, "OAuth is available only for Streamable HTTP servers")
  for key in server.headersRaw.keys:
    if key.toLowerAscii() == "authorization":
      raise newException(ValueError, "Remove the configured Authorization header before OAuth sign-in")
  var options = server.oauth
  if options.clientSecret.len > 0:
    let userScope = server.source != "project"
    let resolved = resolveConfigValue(options.clientSecret, cfg.commandCache, cacheCommands = true,
      allowCommands = userScope, allowHostEnv = userScope)
    if resolved.isNone:
      raise newException(ValueError, "The configured OAuth client secret could not be resolved")
    options.clientSecret = resolved.get
  loginMcpOAuth(server.url, cfg.settings.httpProxy, oauthPath(cfg.agentDir, server.name, server.url),
    options, openBrowser, announce)

proc signOutMcp*(cfg: ConfigBundle, server: McpServerConfig) =
  signOutOAuth(oauthPath(cfg.agentDir, server.name, server.url))

proc setMcpEnabled*(cfg: ConfigBundle, server: McpServerConfig, enabled: bool, tool = "") =
  let path = if server.source == "project": cfg.cwd / ProjectConfigDirName / "mcp.json"
    else: cfg.agentDir / "mcp.json"
  let root = parseJson(stripUtf8Bom(readFile(path)))
  let servers = root{"mcpServers"}
  if servers.isNil or servers.kind != JObject:
    raise newException(ValueError, "MCP configuration does not contain a server map")
  var entry: JsonNode
  for name, node in servers.pairs:
    if canonicalServerKey(name) == canonicalServerKey(server.name):
      entry = node
      break
  if entry.isNil or entry.kind != JObject:
    raise newException(ValueError, "MCP server configuration could not be found")
  if tool.len == 0:
    entry["enabled"] = %enabled
  else:
    if not entry.hasKey("toolExposure"): entry["toolExposure"] = newJObject()
    if entry["toolExposure"].kind != JObject:
      raise newException(ValueError, "MCP toolExposure must be an object")
    entry["toolExposure"][tool] = %(if enabled: "direct" else: "hidden")
  let permissions = getFilePermissions(path)
  let (file, temporary) = createTempFile(".niya-mcp-", "", parentDir(path))
  try:
    try:
      file.writeLine(encodeJsonUtf8(root))
    finally:
      file.close()
    setFilePermissions(temporary, permissions)
    moveFile(temporary, path)
  finally:
    if fileExists(temporary): removeFile(temporary)

proc saveMcpServerEntry*(mcpFilePath: string, srv: McpServerConfig) =
  ## Add or replace one server entry inside mcp.json while preserving unrelated entries.
  createDir(parentDir(mcpFilePath))
  var root = newJObject()
  if fileExists(mcpFilePath):
    root = parseJson(stripUtf8Bom(readFile(mcpFilePath)))
    if root.kind != JObject or (root.hasKey("mcpServers") and root["mcpServers"].kind != JObject):
      raise newException(IOError, "Invalid MCP configuration: " & mcpFilePath)
  if not root.hasKey("mcpServers"):
    root["mcpServers"] = newJObject()

  var entry = newJObject()
  case srv.transportKind
  of mtkStdio:
    entry["command"] = %srv.command
    if srv.args.len > 0:
      var a = newJArray()
      for item in srv.args: a.add(%item)
      entry["args"] = a
    if srv.envRaw.len > 0:
      var e = newJObject()
      for k, v in srv.envRaw.pairs: e[k] = %v
      entry["env"] = e
  of mtkHttp, mtkSse:
    entry["url"] = %srv.url
    if srv.transportKind == mtkSse:
      entry["type"] = %"sse"
    if srv.headersRaw.len > 0:
      var h = newJObject()
      for k, v in srv.headersRaw.pairs: h[k] = %v
      entry["headers"] = h

  if srv.exposure != teCodemode:
    entry["exposure"] = %($srv.exposure)
  if srv.description.len > 0:
    entry["description"] = %srv.description
  if srv.lazy:
    entry["lazy"] = %true
  if not srv.enabled:
    entry["enabled"] = %false

  root["mcpServers"][srv.name] = entry
  writeFileAtomic(mcpFilePath, root.pretty() & "\n")

proc removeMcpServerEntry*(mcpFilePath, serverName: string): bool =
  ## Remove a server entry from mcp.json.
  if not fileExists(mcpFilePath):
    return false
  try:
    let root = parseJson(stripUtf8Bom(readFile(mcpFilePath)))
    if root.kind != JObject or not root.hasKey("mcpServers") or root["mcpServers"].kind != JObject:
      return false
    if not root["mcpServers"].hasKey(serverName):
      return false
    root["mcpServers"].delete(serverName)
    writeFileAtomic(mcpFilePath, root.pretty() & "\n")
    return true
  except CatchableError:
    return false

# Stdio JSON-RPC 2.0 transport (non-blocking poll/PeekNamedPipe with timeout & server request handling)

proc drainStderr(sess: McpServerSession) =
  if sess.process.isNil:
    return
  let errFd = sess.process.errorHandle()
  when defined(windows):
    var avail: int32 = 0
    if peekPipeMcp(Handle(errFd), nil, 0, nil, addr avail, nil) != 0 and avail > 0:
      var buf = newString(min(avail.int, 4096))
      var n: int32 = 0
      if readFile(Handle(errFd), addr buf[0], buf.len.int32, addr n, nil) != 0 and n > 0:
        buf.setLen(n.int)
        sess.stderrTail.add(buf)
  else:
    var pfd: TPollfd
    pfd.fd = cint(errFd)
    pfd.events = cshort(POLLIN)
    if poll(addr pfd, 1, 0) > 0 and (pfd.revents and POLLIN) != 0:
      var buf = newString(4096)
      let n = posix.read(cint(errFd), addr buf[0], buf.len)
      if n > 0:
        buf.setLen(n)
        sess.stderrTail.add(buf)
  if sess.stderrTail.len > 8192:
    sess.stderrTail = sess.stderrTail[sess.stderrTail.len - 8192 .. ^1]

proc handleServerNotification(sess: McpServerSession, msg: JsonNode) =
  ## Track server-initiated notifications so the manager can refresh dynamic tools/resources/prompts.
  if msg.isNil or msg.kind != JObject:
    return
  case msg{"method"}.getStr("")
  of "notifications/tools/list_changed":
    sess.toolsListChanged = true
  of "notifications/resources/list_changed":
    sess.resourcesListChanged = true
  of "notifications/prompts/list_changed":
    sess.promptsListChanged = true
  else:
    discard

proc readStdioLine(sess: McpServerSession, timeoutMs: int, abort: AbortFlag): Option[string] =
  let start = getMonoTime()
  let outFd = sess.process.outputHandle()

  while true:
    if abort.pollAbort():
      raise newException(McpAbortError, "MCP request cancelled")
    let nl = sess.stdoutBuf.find('\n')
    if nl >= 0:
      var line = sess.stdoutBuf[0 ..< nl]
      sess.stdoutBuf = sess.stdoutBuf[nl + 1 .. ^1]
      if line.endsWith("\r"):
        line.setLen(line.len - 1)
      return some(line)

    sess.drainStderr()
    let elapsed = (getMonoTime() - start).inMilliseconds
    if timeoutMs > 0 and elapsed >= timeoutMs:
      raise newException(IOError, "MCP stdio server '" & sess.config.name & "' timed out after " & $(timeoutMs div 1000) & "s")

    let remainMs = if timeoutMs > 0: max(1, (timeoutMs - elapsed).int) else: 50
    when defined(windows):
      var avail: int32 = 0
      if peekPipeMcp(Handle(outFd), nil, 0, nil, addr avail, nil) == 0:
        return none(string)
      if avail > 0:
        var buf = newString(min(avail.int, 16384))
        var n: int32 = 0
        if readFile(Handle(outFd), addr buf[0], buf.len.int32, addr n, nil) == 0 or n <= 0:
          return none(string)
        buf.setLen(n.int)
        if sess.stdoutBuf.len + buf.len > 8 * 1024 * 1024: raise newException(IOError, "MCP frame too large")
        sess.stdoutBuf.add(buf)
      elif not sess.process.running():
        return none(string)
      else:
        sleep(min(15, remainMs))
    else:
      var pfd: TPollfd
      pfd.fd = cint(outFd)
      pfd.events = cshort(POLLIN or POLLHUP)
      pfd.revents = 0
      let rc = poll(addr pfd, 1, cint(min(50, remainMs)))
      if rc > 0 and (pfd.revents and POLLIN) != 0:
        var buf = newString(16384)
        let n = posix.read(cint(outFd), addr buf[0], buf.len)
        if n > 0:
          buf.setLen(n)
          if sess.stdoutBuf.len + buf.len > 8 * 1024 * 1024: raise newException(IOError, "MCP frame too large")
          sess.stdoutBuf.add(buf)
        elif n == 0:
          return none(string)
      elif rc > 0 and (pfd.revents and POLLHUP) != 0:
        return none(string)
      elif not sess.process.running():
        return none(string)

proc handleIncomingServerRequest(sess: McpServerSession, msg: JsonNode,
    workspaceRoot: string): Option[JsonNode]

proc sendStdioJson(sess: McpServerSession, payload: JsonNode) =
  if sess.process.isNil or not sess.process.running():
    raise newException(IOError, "MCP stdio server '" & sess.config.name & "' is not running")
  sess.process.inputStream.write(encodeJsonUtf8(payload) & "\n")
  sess.process.inputStream.flush()

proc pollStdioNotifications*(sess: McpServerSession, workspaceRoot: string) =
  ## Non-blocking drain of server notifications and requests between MCP calls.
  if sess.isNil or sess.config.transportKind != mtkStdio or sess.process.isNil:
    return
  if sess.lockInit:
    acquire(sess.rpcLock)
  defer:
    if sess.lockInit:
      release(sess.rpcLock)
  if sess.process.isNil:
    return
  let outFd = sess.process.outputHandle()
  while true:
    var gotData = false
    when defined(windows):
      var avail: int32 = 0
      if peekPipeMcp(Handle(outFd), nil, 0, nil, addr avail, nil) != 0 and avail > 0:
        var buf = newString(min(avail.int, 16384))
        var n: int32 = 0
        if readFile(Handle(outFd), addr buf[0], buf.len.int32, addr n, nil) != 0 and n > 0:
          buf.setLen(n.int)
          if sess.stdoutBuf.len + buf.len > 8 * 1024 * 1024: raise newException(IOError, "MCP frame too large")
          sess.stdoutBuf.add(buf)
          gotData = true
    else:
      var pfd: TPollfd
      pfd.fd = cint(outFd)
      pfd.events = cshort(POLLIN or POLLHUP)
      pfd.revents = 0
      let rc = poll(addr pfd, 1, 0)
      if rc > 0 and (pfd.revents and POLLIN) != 0:
        var buf = newString(16384)
        let n = posix.read(cint(outFd), addr buf[0], buf.len)
        if n > 0:
          buf.setLen(n)
          if sess.stdoutBuf.len + buf.len > 8 * 1024 * 1024: raise newException(IOError, "MCP frame too large")
          sess.stdoutBuf.add(buf)
          gotData = true
    if not gotData:
      break

  while true:
    let nl = sess.stdoutBuf.find('\n')
    if nl < 0:
      break
    var line = sess.stdoutBuf[0 ..< nl]
    sess.stdoutBuf = sess.stdoutBuf[nl + 1 .. ^1]
    if line.endsWith("\r"):
      line.setLen(line.len - 1)
    let trimmed = line.strip()
    if trimmed.len == 0:
      continue
    let msg = try: parseJson(trimmed) except CatchableError: continue
    if msg.kind != JObject:
      continue
    if msg.hasKey("method"):
      if msg.hasKey("id"):
        let reply = sess.handleIncomingServerRequest(msg, workspaceRoot)
        if reply.isSome:
          try: sess.sendStdioJson(reply.get)
          except CatchableError: discard
      else:
        sess.handleServerNotification(msg)

proc handleIncomingServerRequest(sess: McpServerSession, msg: JsonNode, workspaceRoot: string): Option[JsonNode] =
  let meth = msg{"method"}.getStr("")
  let reqId = msg{"id"}
  if reqId.isNil:
    return none(JsonNode)
  case meth
  of "ping":
    some(%*{ "jsonrpc": "2.0", "id": reqId, "result": {} })
  of "roots/list":
    let uri = "file://" & workspaceRoot.replace('\\', '/')
    some(%*{
      "jsonrpc": "2.0",
      "id": reqId,
      "result": {
        "roots": [{ "uri": uri, "name": extractFilename(workspaceRoot) }]
      }
    })
  else:
    some(%*{
      "jsonrpc": "2.0",
      "id": reqId,
      "error": { "code": -32601, "message": "Method not found: " & meth }
    })

proc rpcRequestStdio(sess: McpServerSession, meth: string, params: JsonNode, workspaceRoot: string, abort: AbortFlag): JsonNode =
  if sess.lockInit:
    acquire(sess.rpcLock)
  defer:
    if sess.lockInit:
      release(sess.rpcLock)
  inc sess.nextReqId
  let myId = sess.nextReqId
  var req = %*{
    "jsonrpc": "2.0",
    "id": myId,
    "method": meth
  }
  if not params.isNil:
    req["params"] = params

  sess.sendStdioJson(req)
  let timeoutMs = sess.config.timeoutSec * 1000

  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while true:
    let remaining = (deadline - getMonoTime()).inMilliseconds.int
    if remaining <= 0:
      raise newException(IOError, "MCP stdio server '" & sess.config.name & "' timed out")
    let lineOpt = try: sess.readStdioLine(remaining, abort)
    except McpAbortError:
      try:
        sess.sendStdioJson(%*{"jsonrpc": "2.0", "method": "notifications/cancelled",
          "params": {"requestId": myId, "reason": "Cancelled by user"}})
      except CatchableError:
        discard
      raise
    if lineOpt.isNone:
      sess.drainStderr()
      let extra = if sess.stderrTail.strip().len > 0: ": " & sess.stderrTail.strip() else: ""
      raise newException(IOError, "MCP server '" & sess.config.name & "' closed connection unexpectedly" & extra)
    let line = lineOpt.get.strip()
    if line.len == 0:
      continue
    let msg = try: parseJson(line) except CatchableError: continue
    if msg.kind != JObject:
      continue

    # Server-to-client request (e.g., ping or roots/list)
    if msg.hasKey("method") and msg.hasKey("id"):
      let reply = sess.handleIncomingServerRequest(msg, workspaceRoot)
      if reply.isSome:
        sess.sendStdioJson(reply.get)
      continue

    # Server notification (e.g. tools/list_changed)
    if msg.hasKey("method") and not msg.hasKey("id"):
      sess.handleServerNotification(msg)
      continue

    # Response matching myId
    if msg.hasKey("id"):
      let respId = if msg["id"].kind == JInt: msg["id"].getInt(-1)
                   elif msg["id"].kind == JString: (try: parseInt(msg["id"].getStr()) except ValueError: -1)
                   else: -1
      if respId == myId:
        if msg.hasKey("error") and msg["error"].kind == JObject:
          let errMsg = msg["error"]{"message"}.getStr("MCP RPC error")
          raise newException(IOError, "MCP '" & sess.config.name & "' " & meth & " error: " & errMsg)
        return if msg.hasKey("result"): msg["result"] else: newJObject()

# Streamable HTTP JSON-RPC 2.0 transport (supports both application/json and text/event-stream SSE)

proc processSseJsonRpcBlock(sess: McpServerSession, blockStr: string,
                            expectedId: int): Option[JsonNode] =
  var dataLines: seq[string] = @[]
  var matched = none(JsonNode)
  proc flush() =
    if dataLines.len == 0:
      return
    let joined = dataLines.join("\n").strip()
    dataLines.setLen(0)
    if joined.len == 0 or joined == "[DONE]":
      return
    try:
      let node = parseJson(joined)
      if node.kind != JObject:
        return
      if node.hasKey("method") and not node.hasKey("id"):
        sess.handleServerNotification(node)
      elif node.hasKey("id"):
        let rid = if node["id"].kind == JInt: node["id"].getInt(-1) else: -1
        if rid == expectedId:
          matched = some(node)
    except CatchableError:
      discard
  for rawLine in blockStr.replace("\r\n", "\n").split('\n'):
    if rawLine.len == 0:
      flush()
    elif rawLine.startsWith("data:"):
      var v = rawLine[5 .. ^1]
      if v.startsWith(" "): v = v[1 .. ^1]
      dataLines.add(v)
  flush()
  matched

proc processSseJsonRpcBody(sess: McpServerSession, rawBody: string,
                           expectedId: int): Option[JsonNode] =
  var matched = none(JsonNode)
  var blockLines: seq[string] = @[]
  proc processCurrent() =
    if blockLines.len == 0:
      return
    let blockText = blockLines.join("\n") & "\n\n"
    blockLines.setLen(0)
    let found = processSseJsonRpcBlock(sess, blockText, expectedId)
    if found.isSome and matched.isNone:
      matched = found
  for rawLine in rawBody.replace("\r\n", "\n").split('\n'):
    if rawLine.len == 0:
      processCurrent()
    else:
      blockLines.add(rawLine)
  processCurrent()
  matched

proc parseSseJsonRpcResponse*(sseBody: string, expectedId: int): Option[JsonNode] =
  var dataLines: seq[string] = @[]
  var found = none(JsonNode)

  proc flushEvent() =
    if dataLines.len == 0:
      return
    let joined = dataLines.join("\n").strip()
    dataLines.setLen(0)
    if joined.len == 0 or joined == "[DONE]":
      return
    try:
      let node = parseJson(joined)
      if node.kind == JObject and node.hasKey("id"):
        let rid = if node["id"].kind == JInt: node["id"].getInt(-1) else: -1
        if rid == expectedId:
          found = some(node)
    except CatchableError:
      discard

  for rawLine in sseBody.replace("\r\n", "\n").split('\n'):
    if rawLine.len == 0:
      flushEvent()
    elif rawLine.startsWith("data:"):
      var v = rawLine[5 .. ^1]
      if v.startsWith(" "): v = v[1 .. ^1]
      dataLines.add(v)
  flushEvent()
  found

proc waitForMcpHttp[T](future: Future[T], deadline: MonoTime, abort: AbortFlag): T =
  if abort.pollAbort():
    raise newException(McpAbortError, "MCP request cancelled")
  while not future.finished:
    if abort.pollAbort():
      raise newException(McpAbortError, "MCP request cancelled")
    let remaining = (deadline - getMonoTime()).inMilliseconds.int
    if remaining <= 0:
      raise newException(IOError, "MCP HTTP request timed out")
    discard waitFor withTimeout(future, min(50, remaining))
  future.read()

proc sameMcpOrigin*(baseUrl, targetUrl: string): bool =
  ## Enforce strict same-origin matching for legacy SSE endpoint discovery to block cross-origin hijacking.
  let b = webFetchOrigin(baseUrl)
  let t = webFetchOrigin(targetUrl)
  b.len > 0 and t.len > 0 and b == t

proc discoverLegacySseEndpoint(sess: McpServerSession, abort: AbortFlag): string =
  ## Open GET SSE stream on legacy SSE server, read `event: endpoint`, resolve relative URL, and verify same-origin.
  var proxy: Proxy = nil
  if sess.proxyUrl.len > 0:
    proxy = newProxy(sess.proxyUrl)
  markThreadUsedAsyncDispatcher()
  let client = when defined(ssl):
    newAsyncHttpClient(maxBodySize = 8 * 1024 * 1024, maxRedirects = 0, userAgent = "niya-mcp-client/" & NiyaVersion,
      sslContext = acquireThreadSslContext(sess.config.url, sess.proxyUrl), proxy = proxy)
  else:
    newAsyncHttpClient(maxBodySize = 8 * 1024 * 1024, maxRedirects = 0, userAgent = "niya-mcp-client/" & NiyaVersion, proxy = proxy)
  defer: client.close()
  var hdrs = newHttpHeaders()
  hdrs["Accept"] = "text/event-stream"
  for k, v in sess.resolvedHeaders.pairs: hdrs[k] = v
  let token = loadOAuthToken(sess.oauthFile).accessToken
  if token.len > 0: hdrs["Authorization"] = "Bearer " & token
  let deadline = getMonoTime() + initDuration(seconds = min(15, sess.config.timeoutSec))
  let resp = waitForMcpHttp(client.request(sess.config.url, httpMethod = HttpGet, headers = hdrs), deadline, abort)
  let code = resp.code.int
  if code < 200 or code >= 300:
    raise newException(IOError, "Legacy SSE endpoint discovery returned HTTP " & $code)
  var rawBody = ""
  var curEvent = ""
  while true:
    let (more, chunk) = waitForMcpHttp(resp.bodyStream.read(), deadline, abort)
    if chunk.len > 0:
      rawBody.add(chunk)
      for rawLine in rawBody.replace("\r\n", "\n").split('\n'):
        if rawLine.startsWith("event:"):
          curEvent = rawLine[6 .. ^1].strip().toLowerAscii()
        elif rawLine.startsWith("data:") and (curEvent == "endpoint" or curEvent.len == 0):
          let ep = rawLine[5 .. ^1].strip()
          if ep.len > 0:
            let resolved =
              if ep.startsWith("http://") or ep.startsWith("https://"): ep
              else:
                let baseUri = parseUri(sess.config.url)
                $(combine(baseUri, parseUri(ep)))
            if not sameMcpOrigin(sess.config.url, resolved):
              raise newException(McpProtocolError,
                "Legacy SSE server returned cross-origin endpoint: " & resolved)
            return resolved
    if not more or rawBody.len > 64 * 1024:
      break
  raise newException(McpProtocolError, "Legacy SSE stream did not advertise an endpoint URL")

proc requestMcpHttp(sess: McpServerSession, payload: JsonNode, expectResponse: bool,
                    token: string, abort: AbortFlag): Option[JsonNode] =
  let postUrl = if sess.config.transportKind == mtkSse and sess.ssePostUrl.len > 0:
    sess.ssePostUrl else: sess.config.url
  if sess.config.transportKind == mtkSse and not sameMcpOrigin(sess.config.url, postUrl):
    raise newException(McpProtocolError, "Refusing cross-origin MCP SSE POST target: " & postUrl)
  var proxy: Proxy = nil
  if sess.proxyUrl.len > 0:
    proxy = newProxy(sess.proxyUrl)

  if abort.pollAbort():
    raise newException(McpAbortError, "MCP request cancelled")
  markThreadUsedAsyncDispatcher()
  let client = when defined(ssl):
    newAsyncHttpClient(maxBodySize = 8 * 1024 * 1024, maxRedirects = 0, userAgent = "niya-mcp-client/" & NiyaVersion,
      sslContext = acquireThreadSslContext(postUrl, sess.proxyUrl), proxy = proxy)
  else:
    newAsyncHttpClient(maxBodySize = 8 * 1024 * 1024, maxRedirects = 0, userAgent = "niya-mcp-client/" & NiyaVersion, proxy = proxy)
  defer: client.close()
  var hdrs = newHttpHeaders()
  hdrs["Content-Type"] = "application/json"
  hdrs["Accept"] = "application/json, text/event-stream"
  var curSessionId = ""
  if sess.lockInit:
    acquire(sess.rpcLock)
  if sess.protocolVersion.len > 0:
    hdrs["MCP-Protocol-Version"] = sess.protocolVersion
  for k, v in sess.resolvedHeaders.pairs: hdrs[k] = v
  curSessionId = sess.httpSessionId
  if sess.lockInit:
    release(sess.rpcLock)
  if token.len > 0: hdrs["Authorization"] = "Bearer " & token
  if curSessionId.len > 0: hdrs["Mcp-Session-Id"] = curSessionId
  let deadline = getMonoTime() + initDuration(seconds = sess.config.timeoutSec)
  let resp = waitForMcpHttp(client.request(postUrl, httpMethod = HttpPost,
    body = encodeJsonUtf8(payload), headers = hdrs), deadline, abort)
  let code = resp.code.int
  if code == 401:
    raise newException(McpAuthRejected, "MCP authorization rejected. Sign in with niya mcp login " & sess.config.name)
  if code == 403:
    raise newException(McpOAuthError, "MCP access forbidden. Check the credential or sign in with the required scope.")
  if code == 404 and curSessionId.len > 0:
    raise newException(McpSessionExpired, "MCP server no longer recognizes this session")
  if code < 200 or code >= 300:
    let message = "MCP HTTP " & $code & " from '" & sess.config.name & "'"
    if code < 500: raise newException(McpProtocolError, message)
    raise newException(IOError, message)
  let sessionId = resp.headers.getOrDefault("Mcp-Session-Id").strip()
  if sessionId.len > 0:
    if sess.lockInit:
      acquire(sess.rpcLock)
    sess.httpSessionId = sessionId
    if sess.lockInit:
      release(sess.rpcLock)
  if code == 202 or not expectResponse:
    return none(JsonNode)
  let isSse = "text/event-stream" in resp.headers.getOrDefault("Content-Type").toLowerAscii()
  let expectedId = payload{"id"}.getInt(-1)
  var rawBody = ""
  var sseScanPos = 0
  while true:
    let (more, chunk) = waitForMcpHttp(resp.bodyStream.read(), deadline, abort)
    if not more: break
    rawBody.add(chunk)
    if isSse:
      while true:
        let sepLf = rawBody.find("\n\n", sseScanPos)
        let sepCrlf = rawBody.find("\r\n\r\n", sseScanPos)
        let sepPos =
          if sepLf >= 0 and (sepCrlf < 0 or sepLf < sepCrlf): sepLf
          else: sepCrlf
        if sepPos < 0:
          break
        let sepLen = if sepPos == sepLf: 2 else: 4
        let blockStr = rawBody[sseScanPos ..< sepPos + sepLen]
        sseScanPos = sepPos + sepLen
        let matched = processSseJsonRpcBlock(sess, blockStr, expectedId)
        if matched.isSome: return matched
  if isSse or rawBody.strip().startsWith("event:") or rawBody.strip().startsWith("data:"):
    let matched = processSseJsonRpcBody(sess, rawBody, expectedId)
    if matched.isSome: return matched
    raise newException(McpProtocolError, "MCP SSE stream from '" & sess.config.name & "' ended without matching JSON-RPC response")
  try: some(parseJson(rawBody))
  except CatchableError:
    raise newException(McpProtocolError, "MCP server returned an invalid JSON response")

proc postMcpHttp(sess: McpServerSession, payload: JsonNode, expectResponse: bool, abort: AbortFlag = nil): Option[JsonNode] =
  let oauth = getOAuthToken(sess.oauthFile, sess.config.url, sess.proxyUrl, abort = abort)
  registerLiteralSecret(oauth.accessToken)
  registerLiteralSecret(oauth.refreshToken)
  try:
    return requestMcpHttp(sess, payload, expectResponse, oauth.accessToken, abort)
  except McpAuthRejected:
    if oauth.refreshToken.len == 0: raise
    let refreshed = getOAuthToken(sess.oauthFile, sess.config.url, sess.proxyUrl, force = true,
      rejectedToken = oauth.accessToken, abort = abort)
    registerLiteralSecret(refreshed.accessToken)
    registerLiteralSecret(refreshed.refreshToken)
    return requestMcpHttp(sess, payload, expectResponse, refreshed.accessToken, abort)

proc connectServer*(sess: McpServerSession, cfgBundle: ConfigBundle, security: SecurityPolicy = nil,
                    abort: AbortFlag = nil)

proc rpcRequest(sess: McpServerSession, meth: string, params: JsonNode, workspaceRoot: string, abort: AbortFlag = nil): JsonNode =
  # Reconnection runs initialize RPCs on the same thread.
  if sess.lockInit: rlocks.acquire(sess.connectionLock)
  defer:
    if sess.lockInit: rlocks.release(sess.connectionLock)
  case sess.config.transportKind
  of mtkStdio:
    rpcRequestStdio(sess, meth, params, workspaceRoot, abort)
  of mtkHttp, mtkSse:
    var myId: int
    if sess.lockInit:
      acquire(sess.rpcLock)
    inc sess.nextReqId
    myId = sess.nextReqId
    if sess.lockInit:
      release(sess.rpcLock)
    var req = %*{ "jsonrpc": "2.0", "id": myId, "method": meth }
    if not params.isNil:
      req["params"] = params
    var respOpt: Option[JsonNode]
    try:
      try:
        respOpt = postMcpHttp(sess, req, expectResponse = true, abort = abort)
      except McpSessionExpired:
        if sess.state != mcsConnected or sess.bundle.isNil: raise
        sess.connectServer(sess.bundle, sess.security, abort)
        if sess.state != mcsConnected:
          raise newException(IOError, "MCP reconnect failed: " & sess.lastError)
        respOpt = postMcpHttp(sess, req, expectResponse = true, abort = abort)
    except McpAbortError:
      if sess.state == mcsConnected:
        let timeout = newAbortFlag()
        let deadline = getMonoTime() + initDuration(milliseconds = 200)
        timeout.onIdle = proc(): bool =
          getMonoTime() >= deadline
        defer: timeout.onIdle = nil
        try:
          let token = loadOAuthToken(sess.oauthFile).accessToken
          discard requestMcpHttp(sess, %*{"jsonrpc": "2.0", "method": "notifications/cancelled",
            "params": {"requestId": myId, "reason": "Cancelled by user"}}, false, token, timeout)
        except CatchableError:
          discard
      raise
    if respOpt.isNone:
      raise newException(McpProtocolError, "MCP server accepted the request without returning a result")
    let msg = respOpt.get
    if msg.kind != JObject or msg{"id"}.getInt(-1) != myId:
      raise newException(McpProtocolError, "MCP server returned a mismatched JSON-RPC response")
    if msg.hasKey("error") and msg["error"].kind == JObject:
      raise newException(McpProtocolError, "MCP '" & sess.config.name & "' " & meth & " error: " & msg["error"]{"message"}.getStr(""))
    if msg.hasKey("result"): msg["result"] else: newJObject()

proc sendNotification(sess: McpServerSession, meth: string, params: JsonNode = nil) =
  var notif = %*{ "jsonrpc": "2.0", "method": meth }
  if not params.isNil:
    notif["params"] = params
  case sess.config.transportKind
  of mtkStdio:
    if sess.lockInit:
      acquire(sess.rpcLock)
    defer:
      if sess.lockInit:
        release(sess.rpcLock)
    sess.sendStdioJson(notif)
  of mtkHttp, mtkSse:
    discard postMcpHttp(sess, notif, expectResponse = false)

# Server lifecycle: connect, handshake, tool/resource discovery, tool invocation, close

proc qualifyServerTools*(serverName: string,
    rawTools: seq[tuple[name, desc: string, schema, outputSchema: JsonNode, readOnly: bool]],
    cfg: McpServerConfig): seq[McpRemoteTool] =
  ## Name tools `mcp__<server>__<tool>` and disambiguate collisions with a short hash suffix per Pi spec.
  let srvPart = sanitizeMcpIdent(serverName)
  var counts = initCountTable[string]()
  var baseNames: seq[string] = @[]
  for rt in rawTools:
    let q = "mcp__" & srvPart & "__" & sanitizeMcpIdent(rt.name)
    baseNames.add(q)
    counts.inc(q)

  for i, rt in rawTools.pairs:
    var q = baseNames[i]
    if counts[q] > 1:
      let h = toHex(abs(hash(rt.name)) and 0xFFFF, 4).toLowerAscii()
      q = q & "_" & h
    result.add(McpRemoteTool(
      rawName: rt.name,
      qualifiedName: q,
      description: rt.desc,
      inputSchema: (if rt.schema.isNil: %*{"type": "object", "properties": {}} else: rt.schema),
      outputSchema: (if rt.outputSchema.isNil or rt.outputSchema.kind == JNull: nil else: rt.outputSchema),
      effectiveExposure: resolveEffectiveExposure(cfg, rt.name),
      readOnlyHint: rt.readOnly
    ))

proc fetchServerTools(sess: McpServerSession, workspaceRoot: string,
                      abort: AbortFlag = nil): seq[McpRemoteTool] =
  var rawTools: seq[tuple[name, desc: string, schema, outputSchema: JsonNode, readOnly: bool]] = @[]
  var cursor = ""
  var seenCursors = initHashSet[string]()
  var pages = 0
  while pages < 50:
    inc pages
    let params = if cursor.len > 0: %*{ "cursor": cursor } else: newJObject()
    let listRes = sess.rpcRequest("tools/list", params, workspaceRoot, abort)
    if listRes.hasKey("tools") and listRes["tools"].kind == JArray:
      for tnode in listRes["tools"].items:
        if tnode.kind == JObject and tnode.hasKey("name"):
          let ann = tnode{"annotations"}
          let ro = not ann.isNil and ann.kind == JObject and ann{"readOnlyHint"}.getBool(false)
          rawTools.add((
            name: tnode["name"].getStr(),
            desc: tnode{"description"}.getStr(""),
            schema: tnode{"inputSchema"},
            outputSchema: tnode{"outputSchema"},
            readOnly: ro
          ))
    cursor = listRes{"nextCursor"}.getStr("")
    if cursor.len == 0 or cursor in seenCursors:
      break
    seenCursors.incl(cursor)
  qualifyServerTools(sess.config.name, rawTools, sess.config)

proc connectServer*(sess: McpServerSession, cfgBundle: ConfigBundle, security: SecurityPolicy = nil,
                    abort: AbortFlag = nil) =
  # Reconnection runs initialize RPCs on the same thread.
  if sess.lockInit: rlocks.acquire(sess.connectionLock)
  defer:
    if sess.lockInit: rlocks.release(sess.connectionLock)
  ## Start transport, run MCP initialize handshake, and fetch paginated tools/list.
  if not sess.config.enabled:
    sess.state = mcsDisabled
    return

  sess.bundle = cfgBundle
  sess.security = security
  sess.state = mcsIdle
  sess.httpSessionId = ""
  sess.protocolVersion = ""
  sess.toolsListChanged = false
  sess.resourcesListChanged = false
  sess.supportsToolsListChanged = false
  sess.remoteTools.setLen(0)
  try:
    case sess.config.transportKind
    of mtkStdio:
      let sandboxed = not security.isNil and security.sandboxMode != sandboxOff
      let envTable = security.processEnvironment()
      var safeEnv = initTable[string, string]()
      if sandboxed:
        for k, v in envTable.pairs:
          safeEnv[k] = v
      for ek, rawVal in sess.config.envRaw.pairs:
        if (sandboxed or sess.config.source == "project") and rawVal.startsWith("!"):
          raise newException(IOError, "Sandboxed MCP server cannot execute `!command` for env `" & ek & "`")
        let resolved = resolveConfigValue(
          rawVal, cfgBundle.commandCache,
          extraEnv = safeEnv,
          cacheCommands = true,
          allowCommands = not sandboxed and sess.config.source != "project",
          allowHostEnv = not sandboxed and sess.config.source != "project"
        )
        if resolved.isSome:
          envTable[ek] = resolved.get
      let opts: set[ProcessOption] =
        when defined(windows):
          # PeekNamedPipe works with anonymous pipes. Use blocking writes so
          # a JSONL request cannot be partially written into a full pipe.
          {poUsePath, poDaemon}
        else:
          {poUsePath}
      let runCwd = if dirExists(sess.config.cwd): sess.config.cwd else: cfgBundle.cwd
      let denial = security.checkFileRead(runCwd)
      if denial.len > 0:
        raise newException(IOError, denial)
      let (exe, args) = security.wrapProcess(sess.config.command, sess.config.args, runCwd)
      sess.process = startProcess(exe, workingDir = runCwd, args = args, env = envTable, options = opts)
    of mtkHttp, mtkSse:
      let sandboxed = not security.isNil and security.sandboxMode != sandboxOff
      let allowProjectSecrets = sess.config.source != "project" and not sandboxed
      sess.proxyUrl = cfgBundle.settings.httpProxy
      sess.resolvedHeaders = initTable[string, string]()
      sess.ssePostUrl = ""
      sess.oauthFile = oauthPath(cfgBundle.agentDir, sess.config.name, sess.config.url)
      for hk, rawVal in sess.config.headersRaw.pairs:
        if hk.toLowerAscii() == "authorization": sess.oauthFile = ""
        if not allowProjectSecrets and rawVal.startsWith("!"):
          raise newException(IOError, "Sandboxed project MCP server cannot execute `!command` for header `" & hk & "`")
        let resolved = resolveConfigValue(
          rawVal, cfgBundle.commandCache,
          cacheCommands = true,
          allowCommands = allowProjectSecrets,
          allowHostEnv = allowProjectSecrets
        )
        if resolved.isSome:
          sess.resolvedHeaders[hk] = resolved.get
      if sess.config.transportKind == mtkSse:
        sess.ssePostUrl = discoverLegacySseEndpoint(sess, abort)

    let initRes = sess.rpcRequest("initialize", %*{
      "protocolVersion": McpProtocolVersion,
      "capabilities": { "roots": { "listChanged": false } },
      "clientInfo": { "name": "niya", "version": NiyaVersion }
    }, cfgBundle.cwd, abort)
    sess.protocolVersion = initRes{"protocolVersion"}.getStr(McpProtocolVersion)

    if initRes.hasKey("serverInfo") and initRes["serverInfo"].kind == JObject:
      sess.serverName = initRes["serverInfo"]{"name"}.getStr(sess.config.name)
      sess.serverVersion = initRes["serverInfo"]{"version"}.getStr("")
    sess.instructions = initRes{"instructions"}.getStr("")
    let caps = initRes{"capabilities"}
    sess.hasResources = not caps.isNil and caps.kind == JObject and caps.hasKey("resources")
    sess.hasPrompts = not caps.isNil and caps.kind == JObject and caps.hasKey("prompts")
    let toolsCap = caps{"tools"}
    sess.supportsToolsListChanged = not toolsCap.isNil and toolsCap.kind == JObject and
      toolsCap{"listChanged"}.getBool(false)

    sess.sendNotification("notifications/initialized")

    # Fetch tools/list across pages if server advertises tools (or by default)
    let hasToolsCap = caps.isNil or caps.kind != JObject or caps.hasKey("tools")
    if hasToolsCap:
      sess.remoteTools = fetchServerTools(sess, cfgBundle.cwd, abort)
    else:
      sess.remoteTools = @[]
    sess.state = mcsConnected
    sess.lastError = ""
    sess.failureKind = mcfNone
  except CatchableError as e:
    sess.state = mcsFailed
    sess.lastError = e.msg
    sess.failureKind = if e of McpOAuthError: mcfAuth
      elif e of McpProtocolError or e of ValueError: mcfProtocol
      else: mcfNetwork
    if not sess.process.isNil:
      killProcessTree(sess.process)
      try: discard sess.process.waitForExit(timeout = 1000) except CatchableError: discard
      try: sess.process.close() except CatchableError: discard
      sess.process = nil

proc closeServer*(sess: McpServerSession) =
  if sess.isNil: return
  # Reconnection runs initialize RPCs on the same thread.
  if sess.lockInit: rlocks.acquire(sess.connectionLock)
  defer:
    if sess.lockInit: rlocks.release(sess.connectionLock)
  ## Gracefully close an MCP server connection (stdin close -> SIGTERM/taskkill or HTTP DELETE).
  case sess.config.transportKind
  of mtkStdio:
    if not sess.process.isNil:
      try: sess.process.inputStream.close() except CatchableError: discard
      try: discard sess.process.waitForExit(timeout = 100) except CatchableError: discard
      if sess.process.running():
        killProcessTree(sess.process)
        try: discard sess.process.waitForExit(timeout = 1000) except CatchableError: discard
      try: sess.process.close() except CatchableError: discard
      sess.process = nil
  of mtkHttp, mtkSse:
    if sess.httpSessionId.len > 0:
      try:
        let proxy = if sess.proxyUrl.len > 0: newProxy(sess.proxyUrl) else: nil
        let targetUrl = if sess.config.transportKind == mtkSse and sess.ssePostUrl.len > 0:
          sess.ssePostUrl else: sess.config.url
        let client = when defined(ssl):
          newHttpClient(maxRedirects = 0, timeout = 2000,
            sslContext = acquireThreadSslContext(targetUrl, sess.proxyUrl), proxy = proxy)
        else:
          newHttpClient(maxRedirects = 0, timeout = 2000, proxy = proxy)
        defer: client.close()
        for key, value in sess.resolvedHeaders.pairs:
          client.headers[key] = value
        if sess.protocolVersion.len > 0:
          client.headers["MCP-Protocol-Version"] = sess.protocolVersion
        let credentials = loadOAuthToken(sess.oauthFile)
        if credentials.accessToken.len > 0:
          client.headers["Authorization"] = "Bearer " & credentials.accessToken
        client.headers["Mcp-Session-Id"] = sess.httpSessionId
        discard client.request(targetUrl, httpMethod = HttpDelete)
      except CatchableError:
        discard
      sess.httpSessionId = ""
  if sess.state == mcsConnected:
    sess.state = mcsIdle

proc middleTruncateMcpText*(text, serverName: string, tempDir = ""): tuple[output: string, savedPath: string] =
  ## Match Pi's 20KB MCP middle-truncation behavior with full text saved to a temp file.
  if text.len <= McpToolMaxTextBytes:
    return (text, "")
  let saved = saveFullOutputTemp("mcp-" & sanitizeMcpIdent(serverName), text, tempDir = tempDir)
  let half = McpToolMaxTextBytes div 2
  let headEnd = utf8BoundaryBefore(text, half)
  let tailStart = utf8BoundaryAfter(text, text.len - half)
  let omitted = tailStart - headEnd
  var clipped = text[0 ..< headEnd] & "\n…" & $omitted & " bytes truncated…\n" & text[tailStart .. ^1]
  if saved.len > 0:
    clipped.add("\n[Full MCP tool result saved to " & saved & "]")
  (clipped, saved)

proc callMcpTool*(sess: McpServerSession, rawToolName: string, args: JsonNode, workspaceRoot: string,
                  abort: AbortFlag = nil): ToolOutput =
  ## Invoke tools/call on a connected MCP server and convert CallToolResult to ToolOutput.
  if sess.state != mcsConnected:
    return ToolOutput(
      content: @[textBlock("MCP server '" & sess.config.name & "' is not connected: " & sess.lastError)],
      isError: true
    )
  try:
    let res = sess.rpcRequest("tools/call", %*{
      "name": rawToolName,
      "arguments": (if args.isNil: newJObject() else: args)
    }, workspaceRoot, abort)

    let isErr = res{"isError"}.getBool(false)
    let spillTempDir = if not sess.security.isNil: sess.security.sandboxTempDir else: ""
    var blocks: seq[ContentBlock] = @[]
    var savedPath = ""

    var totalImageB64 = 0
    if res.hasKey("content") and res["content"].kind == JArray:
      for item in res["content"].items:
        if item.kind != JObject:
          continue
        case item{"type"}.getStr("")
        of "text":
          let (txt, sp) = middleTruncateMcpText(item{"text"}.getStr(""), sess.config.name, tempDir = spillTempDir)
          if sp.len > 0: savedPath = sp
          blocks.add(textBlock(txt))
        of "image":
          let imgData = item{"data"}.getStr("")
          let imgMime = item{"mimeType"}.getStr("image/png").toLowerAscii()
          if imgMime in ["image/png", "image/jpeg", "image/gif", "image/webp"] and
              imgData.len > 0 and totalImageB64 + imgData.len <= MaxMcpImagesBase64Bytes:
            totalImageB64 += imgData.len
            blocks.add(imageBlock(imgData, imgMime))
          else:
            blocks.add(textBlock("[MCP image omitted: unsupported format or >8 MiB budget (" & imgMime & ")]"))
        of "audio":
          let mime = item{"mimeType"}.getStr("audio/wav")
          blocks.add(textBlock("[MCP audio content (" & mime & "), base64 length " &
            $item{"data"}.getStr("").len & "]"))
        of "resource":
          let r = item{"resource"}
          if not r.isNil and r.kind == JObject:
            if r.hasKey("text"):
              blocks.add(textBlock(r["text"].getStr()))
            else:
              blocks.add(textBlock("[MCP resource: " & r{"uri"}.getStr("") & "]"))
        of "resource_link":
          let uri = item{"uri"}.getStr("")
          let linkName = item{"name"}.getStr("")
          var link = "[MCP resource link"
          if linkName.len > 0: link.add(" " & linkName)
          link.add(": " & uri & "]")
          let desc = item{"description"}.getStr("")
          if desc.len > 0: link.add(" " & desc)
          blocks.add(textBlock(link))
        else:
          blocks.add(textBlock($item))

    if res.hasKey("structuredContent") and not res["structuredContent"].isNil and
        res["structuredContent"].kind != JNull:
      let structuredText = encodeJsonUtf8(res["structuredContent"])
      var duplicate = false
      for blk in blocks:
        if blk.kind == ckText and blk.text.strip() == structuredText.strip():
          duplicate = true
          break
      if not duplicate:
        let (txt, sp) = middleTruncateMcpText(structuredText, sess.config.name, tempDir = spillTempDir)
        if sp.len > 0: savedPath = sp
        blocks.add(textBlock(txt))

    if blocks.len == 0:
      blocks.add(textBlock("(empty MCP tool result)"))

    if isErr:
      let combined = collectText(blocks)
      if "401" in combined or "403" in combined:
        blocks.add(textBlock("[hint] Target source returned HTTP 401/403 (unauthorized/forbidden, not an MCP connection failure). Try another legitimate public source instead of retrying unchanged."))

    ToolOutput(content: blocks, isError: isErr, fullOutputPath: savedPath)
  except CatchableError as e:
    if not (e of McpAbortError):
      sess.lastError = e.msg
      sess.failureKind = if e of McpOAuthError: mcfAuth
        elif e of McpProtocolError or e of ValueError: mcfProtocol
        else: mcfNetwork
    ToolOutput(content: @[textBlock("MCP call failed: " & e.msg)], isError: true)

# Manager: connect servers, register tools & resource tools into ToolRegistry, build <mcp_servers> prompt section

proc ensureLazyConnected*(mgr: McpManager)
proc ensureServerConnected*(mgr: McpManager, serverName: string): bool
proc refreshDynamicTools*(mgr: McpManager)

proc mcpServerSummary(sess: McpServerSession): string =
  result = sess.config.description.strip()
  if result.len == 0 and sess.instructions.strip().len > 0:
    result = sess.instructions.strip().splitLines()[0]

proc makeMcpListTool(mgr: McpManager, exposure: ToolExposure, toolName, description,
    snippet, methodName, responseKey, outputKey, errorPrefix: string,
    skipUi: bool, ignoreMethodNotFound: bool): AgentTool =
  AgentTool(
    name: toolName,
    description: description,
    snippet: snippet,
    guidelines: @[],
    exposure: exposure,
    namespace: "mcp_resources",
    parameters: %*{
      "type": "object",
      "properties": {
        "server": { "type": "string", "description": "Optional MCP server name" },
        "cursor": { "type": "string", "description": "Optional pagination cursor" }
      }
    },
    execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput =
      let targetSrv = args{"server"}.getStr("").strip()
      let initialCursor = args{"cursor"}.getStr("")
      if targetSrv.len > 0:
        if not mgr.servers.hasKey(targetSrv):
          return ToolOutput(content: @[textBlock("Unknown MCP server: " & targetSrv)], isError: true)
        discard ensureServerConnected(mgr, targetSrv)
      else:
        ensureLazyConnected(mgr)
      refreshDynamicTools(mgr)
      var itemsArr = newJArray()
      for sname, sess in mgr.servers.pairs:
        if sess.state != mcsConnected or not sess.hasResources:
          continue
        if targetSrv.len > 0 and sname != targetSrv:
          continue
        try:
          var cursor = initialCursor
          var seenCursors = initHashSet[string]()
          if initialCursor.len > 0: seenCursors.incl(initialCursor)
          var pages = 0
          while pages < 50:
            inc pages
            let params = if cursor.len > 0: %*{ "cursor": cursor } else: newJObject()
            let res = try:
                sess.rpcRequest(methodName, params, mgr.workspaceRoot, ctx.abort)
              except CatchableError as e:
                if ignoreMethodNotFound and
                    ("-32601" in e.msg or "method not found" in e.msg.toLowerAscii()):
                  break
                raise e
            if res.hasKey(responseKey) and res[responseKey].kind == JArray:
              for item in res[responseKey].items:
                if item.kind == JObject:
                  if skipUi:
                    let uri = item{"uri"}.getStr(item{"uriTemplate"}.getStr(""))
                    if uri.startsWith("ui://"):
                      continue
                  var copyItem = copy(item)
                  copyItem["server"] = %sname
                  itemsArr.add(copyItem)
            cursor = res{"nextCursor"}.getStr("")
            if cursor.len == 0 or cursor in seenCursors:
              break
            seenCursors.incl(cursor)
        except CatchableError as e:
          return ToolOutput(content: @[textBlock(errorPrefix & e.msg)], isError: true)
      ToolOutput(content: @[textBlock($(%*{ outputKey: itemsArr }))], isError: false)
  )

proc registerMcpResourceTools(mgr: McpManager, reg: ToolRegistry, exposure: ToolExposure) =
  let listTool = makeMcpListTool(mgr, exposure,
    "list_mcp_resources",
    "List resources offered by connected MCP servers.",
    "List MCP server resources",
    "resources/list", "resources", "resources",
    "Failed to list MCP resources: ",
    skipUi = true, ignoreMethodNotFound = false)
  let templatesTool = makeMcpListTool(mgr, exposure,
    "list_mcp_resource_templates",
    "List resource templates offered by connected MCP servers.",
    "List MCP resource templates",
    "resources/templates/list", "resourceTemplates", "templates",
    "Failed to list MCP resource templates: ",
    skipUi = true, ignoreMethodNotFound = true)

  let readResTool = AgentTool(
    name: "read_mcp_resource",
    description: "Read a resource by server name and URI from a connected MCP server.",
    snippet: "Read an MCP resource by URI",
    guidelines: @[],
    exposure: exposure,
    namespace: "mcp_resources",
    parameters: %*{
      "type": "object",
      "properties": {
        "server": { "type": "string", "description": "MCP server name" },
        "uri": { "type": "string", "description": "Resource URI to read" }
      },
      "required": ["server", "uri"]
    },
    execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput =
      let sname = args{"server"}.getStr("").strip()
      let uri = args{"uri"}.getStr("").strip()
      if not mgr.servers.hasKey(sname):
        return ToolOutput(content: @[textBlock("Unknown MCP server: " & sname)], isError: true)
      discard ensureServerConnected(mgr, sname)
      refreshDynamicTools(mgr)
      let sess = mgr.servers[sname]
      if sess.state != mcsConnected:
        return ToolOutput(content: @[textBlock("MCP server '" & sname & "' is not connected")], isError: true)
      try:
        let res = sess.rpcRequest("resources/read", %*{ "uri": uri }, mgr.workspaceRoot, ctx.abort)
        var blocks: seq[ContentBlock] = @[]
        if res.hasKey("contents") and res["contents"].kind == JArray:
          for c in res["contents"].items:
            if c.kind == JObject:
              if c.hasKey("text") and c["text"].kind == JString:
                blocks.add(textBlock(c["text"].getStr()))
              elif c.hasKey("blob") and c["blob"].kind == JString:
                let mime = c{"mimeType"}.getStr("application/octet-stream")
                if mime.startsWith("image/"):
                  blocks.add(imageBlock(c["blob"].getStr(), mime))
                else:
                  let decoded = base64.decode(c["blob"].getStr())
                  let spillDir = if not ctx.security.isNil: ctx.security.sandboxTempDir else: ""
                  let p = saveFullOutputTemp("mcp-res", decoded, tempDir = spillDir)
                  blocks.add(textBlock("Saved binary MCP resource (" & mime & ") to " & p))
        if blocks.len == 0:
          blocks.add(textBlock("(empty resource)"))
        ToolOutput(content: blocks, isError: false)
      except CatchableError as e:
        ToolOutput(content: @[textBlock("Failed to read MCP resource: " & e.msg)], isError: true)
  )

  reg.tools[listTool.name] = listTool
  reg.tools[templatesTool.name] = templatesTool
  reg.tools[readResTool.name] = readResTool
  # Also register mote/ris canonical aliases (`mcp_list_resources`, `mcp_read_resource`).
  var aliasList = listTool
  aliasList.name = "mcp_list_resources"
  aliasList.readOnly = true
  var aliasRead = readResTool
  aliasRead.name = "mcp_read_resource"
  aliasRead.readOnly = true
  reg.tools[aliasList.name] = aliasList
  reg.tools[aliasRead.name] = aliasRead
  if exposure == teDirect:
    reg.activeNames.incl(listTool.name)
    reg.activeNames.incl(templatesTool.name)
    reg.activeNames.incl(readResTool.name)
    reg.activeNames.incl(aliasList.name)
    reg.activeNames.incl(aliasRead.name)
  else:
    reg.discoverableNames.incl(listTool.name)
    reg.discoverableNames.incl(templatesTool.name)
    reg.discoverableNames.incl(readResTool.name)
    reg.discoverableNames.incl(aliasList.name)
    reg.discoverableNames.incl(aliasRead.name)

proc registerMcpPromptTools(mgr: McpManager, reg: ToolRegistry, exposure: ToolExposure) =
  let listPromptsTool = AgentTool(
    name: "mcp_list_prompts",
    description: "List prompts advertised by connected MCP servers (paginated).",
    snippet: "List MCP server prompts",
    guidelines: @[],
    exposure: exposure,
    readOnly: true,
    namespace: "mcp_prompts",
    parameters: %*{
      "type": "object",
      "properties": {
        "server": { "type": "string", "description": "Optional MCP server name" },
        "cursor": { "type": "string", "description": "Optional pagination cursor" }
      }
    },
    execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput =
      let targetSrv = args{"server"}.getStr("").strip()
      let initialCursor = args{"cursor"}.getStr("")
      if targetSrv.len > 0:
        if not mgr.servers.hasKey(targetSrv):
          return ToolOutput(content: @[textBlock("Unknown MCP server: " & targetSrv)], isError: true)
        discard ensureServerConnected(mgr, targetSrv)
      else:
        ensureLazyConnected(mgr)
      refreshDynamicTools(mgr)
      var itemsArr = newJArray()
      for sname, sess in mgr.servers.pairs:
        if sess.state != mcsConnected or not sess.hasPrompts:
          continue
        if targetSrv.len > 0 and sname != targetSrv:
          continue
        try:
          var cursor = initialCursor
          var seenCursors = initHashSet[string]()
          if initialCursor.len > 0: seenCursors.incl(initialCursor)
          var pages = 0
          while pages < 50:
            inc pages
            let params = if cursor.len > 0: %*{"cursor": cursor} else: newJObject()
            let res = sess.rpcRequest("prompts/list", params, mgr.workspaceRoot, ctx.abort)
            if res.hasKey("prompts") and res["prompts"].kind == JArray:
              for item in res["prompts"].items:
                if item.kind == JObject:
                  var copyItem = copy(item)
                  copyItem["server"] = %sname
                  itemsArr.add(copyItem)
            cursor = res{"nextCursor"}.getStr("")
            if cursor.len == 0 or cursor in seenCursors:
              break
            seenCursors.incl(cursor)
        except CatchableError as e:
          return ToolOutput(content: @[textBlock("Failed to list MCP prompts: " & e.msg)], isError: true)
      ToolOutput(content: @[textBlock($(%*{"prompts": itemsArr}))], isError: false)
  )

  let getPromptTool = AgentTool(
    name: "mcp_get_prompt",
    description: "Fetch a named prompt from a connected MCP server with optional arguments.",
    snippet: "Get an MCP prompt by name",
    guidelines: @[],
    exposure: exposure,
    readOnly: true,
    namespace: "mcp_prompts",
    parameters: %*{
      "type": "object",
      "properties": {
        "name": { "type": "string", "description": "Prompt name" },
        "server": { "type": "string", "description": "Optional MCP server name (auto-resolved if unique)" },
        "arguments": { "type": "object", "description": "Optional prompt template arguments" }
      },
      "required": ["name"]
    },
    execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput =
      let promptName = args{"name"}.getStr("").strip()
      if promptName.len == 0:
        return ToolOutput(content: @[textBlock("Missing required parameter: name")], isError: true)
      var sname = args{"server"}.getStr("").strip()
      if sname.len == 0:
        var candidates: seq[string] = @[]
        for k, sess in mgr.servers.pairs:
          if sess.state == mcsConnected and sess.hasPrompts:
            candidates.add(k)
        if candidates.len == 1:
          sname = candidates[0]
        elif candidates.len == 0:
          return ToolOutput(content: @[textBlock("No connected MCP server advertises prompts")], isError: true)
        else:
          return ToolOutput(content: @[textBlock("Multiple MCP servers offer prompts (" & candidates.join(", ") & "); specify server.")], isError: true)
      if not mgr.servers.hasKey(sname):
        return ToolOutput(content: @[textBlock("Unknown MCP server: " & sname)], isError: true)
      discard ensureServerConnected(mgr, sname)
      let sess = mgr.servers[sname]
      if sess.state != mcsConnected:
        return ToolOutput(content: @[textBlock("MCP server '" & sname & "' is not connected")], isError: true)
      try:
        var rpcParams = %*{"name": promptName}
        if args.hasKey("arguments") and args["arguments"].kind == JObject:
          rpcParams["arguments"] = args["arguments"]
        let res = sess.rpcRequest("prompts/get", rpcParams, mgr.workspaceRoot, ctx.abort)
        var blocks: seq[ContentBlock] = @[]
        var totalImgB64 = 0
        if res.hasKey("messages") and res["messages"].kind == JArray:
          for m in res["messages"].items:
            if m.kind != JObject: continue
            let role = m{"role"}.getStr("user")
            let content = m{"content"}
            if not content.isNil and content.kind == JObject:
              case content{"type"}.getStr("")
              of "text":
                blocks.add(textBlock("[" & role & "]\n" & content{"text"}.getStr("")))
              of "image":
                let data = content{"data"}.getStr("")
                let mime = content{"mimeType"}.getStr("image/png").toLowerAscii()
                if mime in ["image/png", "image/jpeg", "image/gif", "image/webp"] and
                    data.len > 0 and totalImgB64 + data.len <= MaxMcpImagesBase64Bytes:
                  totalImgB64 += data.len
                  blocks.add(imageBlock(data, mime))
              of "resource":
                let r = content{"resource"}
                if not r.isNil and r.kind == JObject and r.hasKey("text"):
                  blocks.add(textBlock("[" & role & " resource " & r{"uri"}.getStr("") & "]\n" & r["text"].getStr()))
              else:
                blocks.add(textBlock($content))
        if blocks.len == 0:
          blocks.add(textBlock($res))
        ToolOutput(content: blocks, isError: false)
      except CatchableError as e:
        ToolOutput(content: @[textBlock("Failed to get MCP prompt: " & e.msg)], isError: true)
  )

  reg.tools[listPromptsTool.name] = listPromptsTool
  reg.tools[getPromptTool.name] = getPromptTool
  if exposure == teDirect:
    reg.activeNames.incl(listPromptsTool.name)
    reg.activeNames.incl(getPromptTool.name)
  else:
    reg.discoverableNames.incl(listPromptsTool.name)
    reg.discoverableNames.incl(getPromptTool.name)

proc buildMcpAgentTool(sess: McpServerSession, rt: McpRemoteTool, serverName, workspaceRoot: string): AgentTool =
  let rawToolName = rt.rawName
  AgentTool(
    name: rt.qualifiedName,
    description: (if rt.description.len > 0: rt.description else: "MCP tool " & rawToolName & " on " & serverName),
    snippet: rt.description.splitLines()[0],
    guidelines: @[],
    parameters: rt.inputSchema,
    exposure: rt.effectiveExposure,
    readOnly: rt.readOnlyHint,
    namespace: "mcp__" & sanitizeMcpIdent(serverName),
    execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput =
      callMcpTool(sess, rawToolName, args, workspaceRoot, ctx.abort)
  )

proc registerServerToolsInto(mgr: McpManager, srvName: string, sess: McpServerSession,
    oldTools: seq[McpRemoteTool], preserveActive: bool): bool =
  ## Add or refresh one server's tools in the registry. Returns true if any deferred tools exist.
  let reg = mgr.registry
  if reg.isNil:
    return false
  var oldNames = initHashSet[string]()
  var preservedActive = initHashSet[string]()
  for rt in oldTools:
    oldNames.incl(rt.qualifiedName)
    if rt.qualifiedName in reg.activeNames:
      preservedActive.incl(rt.qualifiedName)
  var newNames = initHashSet[string]()
  for rt in sess.remoteTools:
    newNames.incl(rt.qualifiedName)
    reg.tools[rt.qualifiedName] = buildMcpAgentTool(sess, rt, srvName, mgr.workspaceRoot)
    reg.activeNames.excl(rt.qualifiedName)
    reg.discoverableNames.excl(rt.qualifiedName)
    let keepActive = preserveActive and rt.qualifiedName in preservedActive
    if rt.effectiveExposure == teDirect:
      reg.activeNames.incl(rt.qualifiedName)
    elif rt.effectiveExposure in {teDeferred, teCodemode}:
      reg.discoverableNames.incl(rt.qualifiedName)
      if keepActive:
        reg.activeNames.incl(rt.qualifiedName)
      result = true
    if sess.config.lazy and rt.effectiveExposure == teDirect:
      mgr.lazyDirectTools.incl(rt.qualifiedName)
    else:
      mgr.lazyDirectTools.excl(rt.qualifiedName)
  for old in oldNames:
    if old notin newNames:
      if reg.tools.hasKey(old):
        reg.tools.del(old)
      reg.activeNames.excl(old)
      reg.discoverableNames.excl(old)
      mgr.lazyDirectTools.excl(old)

proc ensurePromptTools(mgr: McpManager) =
  if mgr.isNil or mgr.registry.isNil or mgr.promptsRegistered:
    return
  var anyPrompts = false
  var widestExp = teDeferred
  for _, sess in mgr.servers.pairs:
    if sess.state == mcsConnected and sess.hasPrompts and
        sess.config.exposure != teHidden:
      anyPrompts = true
      if sess.config.exposure == teDirect:
        widestExp = teDirect
  if anyPrompts:
    registerMcpPromptTools(mgr, mgr.registry, widestExp)
    mgr.promptsRegistered = true

proc ensureResourceTools(mgr: McpManager) =
  if mgr.isNil or mgr.registry.isNil or mgr.resourcesRegistered:
    return
  var anyResources = false
  var widestResExposure = teDeferred
  for _, sess in mgr.servers.pairs:
    if sess.state == mcsConnected and sess.hasResources and
        sess.config.exposure != teHidden:
      anyResources = true
      if sess.config.exposure == teDirect:
        widestResExposure = teDirect
  if anyResources:
    registerMcpResourceTools(mgr, mgr.registry, widestResExposure)
    mgr.resourcesRegistered = true

proc enableToolSearchIfNeeded(mgr: McpManager) =
  if mgr.isNil or mgr.registry.isNil:
    return
  var needed = false
  for _, sess in mgr.servers.pairs:
    if not sess.config.enabled:
      continue
    if sess.config.lazy and sess.state in {mcsIdle, mcsFailed}:
      needed = true
    if sess.state == mcsConnected:
      if (sess.hasResources or sess.hasPrompts) and sess.config.exposure in {teDeferred, teCodemode}:
        needed = true
      for rt in sess.remoteTools:
        if rt.effectiveExposure in {teDeferred, teCodemode}:
          needed = true
  if needed and mgr.registry.tools.hasKey("tool_search"):
    mgr.registry.activeNames.incl("tool_search")

proc applyRegisteredToolOverrides(mgr: McpManager) =
  if mgr.toolOverrides.len > 0 and not mgr.registry.isNil:
    for entries in mgr.toolOverrides:
      mgr.registry.applyToolOverrides(entries)

proc connectLazyServer(mgr: McpManager, srvName: string): bool =
  if mgr.isNil or mgr.registry.isNil or not mgr.servers.hasKey(srvName):
    return false
  let sess = mgr.servers[srvName]
  if not sess.config.enabled or not sess.config.lazy:
    return sess.state == mcsConnected
  if sess.state == mcsConnected:
    return true
  if sess.state != mcsIdle:
    return false
  sess.connectServer(mgr.cfg, mgr.security)
  if sess.state == mcsFailed:
    mgr.diagnostics.add("MCP server '" & srvName & "' failed to connect: " & sess.lastError)
    return false
  discard registerServerToolsInto(mgr, srvName, sess, @[], preserveActive = true)
  ensureResourceTools(mgr)
  ensurePromptTools(mgr)
  enableToolSearchIfNeeded(mgr)
  applyRegisteredToolOverrides(mgr)
  true

proc ensureLazyConnected*(mgr: McpManager) =
  ## Connect enabled lazy servers on first use (tool search or resource listing).
  if mgr.isNil:
    return
  for name, sess in mgr.servers.pairs:
    if sess.config.enabled and sess.config.lazy and sess.state == mcsIdle:
      discard connectLazyServer(mgr, name)

proc ensureServerConnected*(mgr: McpManager, serverName: string): bool =
  if mgr.isNil or not mgr.servers.hasKey(serverName):
    return false
  let sess = mgr.servers[serverName]
  if sess.state == mcsConnected:
    return true
  if sess.config.enabled and sess.config.lazy and sess.state == mcsIdle:
    return connectLazyServer(mgr, serverName)
  false

proc refreshDynamicTools*(mgr: McpManager) =
  ## Poll stdio notifications and refresh tools/list after tools/list_changed.
  if mgr.isNil or mgr.registry.isNil:
    return
  for name, sess in mgr.servers.pairs:
    if sess.state != mcsConnected:
      continue
    if sess.config.transportKind == mtkStdio:
      try: sess.pollStdioNotifications(mgr.workspaceRoot)
      except CatchableError: discard
    sess.resourcesListChanged = false
    sess.promptsListChanged = false
    if not sess.toolsListChanged:
      continue
    sess.toolsListChanged = false
    let oldTools = sess.remoteTools
    try:
      let fresh = fetchServerTools(sess, mgr.workspaceRoot)
      sess.remoteTools = fresh
      discard registerServerToolsInto(mgr, name, sess, oldTools, preserveActive = true)
      ensureResourceTools(mgr)
      ensurePromptTools(mgr)
      enableToolSearchIfNeeded(mgr)
      applyRegisteredToolOverrides(mgr)
      sess.lastError = ""
    except CatchableError as e:
      sess.remoteTools = oldTools
      mgr.diagnostics.add("MCP server '" & name & "' tool refresh failed: " & e.msg)

proc runMcpBgConnect(job: McpBgConnectJob) {.thread, gcsafe.} =
  {.cast(gcsafe).}:
    try:
      job.sess.connectServer(job.cfg, job.security)
    except CatchableError as e:
      job.sess.state = mcsFailed
      job.sess.lastError = e.msg
    finally:
      cleanupThreadAsyncDispatcher()
      if not job.pendingCounter.isNil:
        discard job.pendingCounter[].fetchSub(1, moRelease)

proc finalizeBackgroundConnect*(mgr: McpManager) =
  if mgr.isNil or not mgr.bgStarted:
    return
  if mgr.bgPending.load(moAcquire) > 0:
    return
  for i in 0 ..< mgr.bgThreads.len:
    joinThread(mgr.bgThreads[i])
  mgr.bgThreads.setLen(0)
  mgr.bgStarted = false
  for name, sess in mgr.servers.pairs:
    if sess.state == mcsFailed and sess.lastError.len > 0:
      let msg = "MCP server '" & name & "' failed to connect: " & sess.lastError
      if msg notin mgr.diagnostics:
        mgr.diagnostics.add(msg)
    elif sess.state == mcsConnected:
      discard registerServerToolsInto(mgr, name, sess, @[], preserveActive = false)
  ensureResourceTools(mgr)
  ensurePromptTools(mgr)
  enableToolSearchIfNeeded(mgr)
  applyRegisteredToolOverrides(mgr)

proc waitForReady*(mgr: McpManager, abort: AbortFlag = nil) =
  ## Cancellably wait for any background concurrent MCP startup connections to finish before turn step 0.
  if mgr.isNil or not mgr.bgStarted:
    return
  while mgr.bgPending.load(moAcquire) > 0:
    if abort.pollAbort():
      return
    sleep(15)
  mgr.finalizeBackgroundConnect()

proc newMcpManager*(cfg: ConfigBundle, reg: ToolRegistry, connectNow = true,
                    security: SecurityPolicy = nil, background = false): McpManager =
  ## Load MCP configurations, connect enabled servers (concurrently when background=true), and bind tools.
  let (configs, diags) = loadMcpConfigs(cfg)
  result = McpManager(
    servers: initOrderedTable[string, McpServerSession](),
    diagnostics: diags,
    workspaceRoot: cfg.cwd,
    registry: reg,
    cfg: cfg,
    security: security,
    lazyDirectTools: initHashSet[string]()
  )
  result.bgPending.store(0, moRelaxed)

  var toConnect: seq[McpServerSession] = @[]
  for name, scfg in configs.pairs:
    let sess = newMcpServerSession(
      config = scfg,
      state = (if not scfg.enabled: mcsDisabled elif connectNow and background and not scfg.lazy: mcsConnecting else: mcsIdle)
    )
    result.servers[name] = sess
    if connectNow and scfg.enabled and not scfg.lazy:
      if background:
        toConnect.add(sess)
      else:
        sess.connectServer(cfg, security)
        if sess.state == mcsFailed:
          result.diagnostics.add("MCP server '" & name & "' failed to connect: " & sess.lastError)
        elif sess.state == mcsConnected:
          discard registerServerToolsInto(result, name, sess, @[], preserveActive = false)

  if background and toConnect.len > 0:
    result.bgPending.store(toConnect.len, moRelease)
    result.bgThreads = newSeq[Thread[McpBgConnectJob]](toConnect.len)
    result.bgStarted = true
    for i, sess in toConnect.pairs:
      try:
        createThread(result.bgThreads[i], runMcpBgConnect, McpBgConnectJob(
          sess: sess, cfg: cfg, security: security,
          pendingCounter: addr result.bgPending
        ))
      except ResourceExhaustedError as e:
        result.bgThreads.setLen(i)
        for j in i ..< toConnect.len:
          toConnect[j].state = mcsFailed
          toConnect[j].lastError = e.msg
        discard result.bgPending.fetchSub(toConnect.len - i, moRelease)
        break
  else:
    ensureResourceTools(result)
    ensurePromptTools(result)
    enableToolSearchIfNeeded(result)

proc configureRuntimeTools*(cfg: ConfigBundle, overrides: seq[seq[string]],
                            noTools, noMcp: bool, security: SecurityPolicy = nil,
                            additionalTools: seq[AgentTool] = @[],
                            backgroundMcp = false):
    tuple[tools: ToolRegistry, mcp: McpManager] =
  result.tools = newToolRegistry(if noTools: @[] else: cfg.settings.defaultTools)
  result.mcp = if noTools or noMcp:
    McpManager(servers: initOrderedTable[string, McpServerSession](), workspaceRoot: cfg.cwd)
  else:
    newMcpManager(cfg, result.tools, security = security, background = backgroundMcp)
  if not result.mcp.isNil:
    result.mcp.toolOverrides = overrides
  if not noTools:
    for tool in additionalTools:
      result.tools.tools[tool.name] = tool
      result.tools.activeNames.incl(tool.name)
    for entries in overrides:
      result.tools.applyToolOverrides(entries)
  result.tools.syncInitialToolOrder()

proc attachMcpManager*(ctx: ToolContext, mgr: McpManager) =
  ## Wire dynamic MCP refresh/lazy hooks into one tool execution context.
  if ctx.isNil or mgr.isNil:
    return
  ctx.mcpRefresh = proc() {.closure.} =
    mgr.refreshDynamicTools()
  ctx.mcpEnsureLazyConnected = proc() {.closure.} =
    mgr.ensureLazyConnected()
  ctx.mcpIsLazyDirectTool = proc(name: string): bool {.closure.} =
    name in mgr.lazyDirectTools

proc closeAll*(mgr: McpManager) =
  ## Shut down all connected MCP servers cleanly (including joining background startup threads).
  if mgr.isNil:
    return
  if mgr.bgStarted:
    while mgr.bgPending.load(moAcquire) > 0:
      sleep(10)
    for i in 0 ..< mgr.bgThreads.len:
      joinThread(mgr.bgThreads[i])
    mgr.bgThreads.setLen(0)
    mgr.bgStarted = false
  for _, sess in mgr.servers.pairs:
    sess.closeServer()

proc formatMcpInstructions*(mgr: McpManager): string =
  ## Collect initialize.instructions from ALL connected MCP servers, escape closing tags, and frame untrusted.
  if mgr.isNil or mgr.servers.len == 0:
    return ""
  var names: seq[string] = @[]
  for name in mgr.servers.keys:
    names.add(name)
  names.sort()
  var blocks: seq[string] = @[]
  var totalLen = 0
  for name in names:
    let sess = mgr.servers[name]
    if sess.state != mcsConnected:
      continue
    var inst = sess.instructions.strip()
    if inst.len == 0:
      continue
    if inst.len > MaxMcpServerInstructChars:
      inst = inst[0 ..< utf8BoundaryBefore(inst, MaxMcpServerInstructChars)] & "\n...[truncated]"
    # Prevent prompt-boundary breakout via </mcp_instructions>.
    inst = inst.replace("</mcp_instructions>", "&lt;/mcp_instructions&gt;")
               .replace("</MCP_INSTRUCTIONS>", "&lt;/MCP_INSTRUCTIONS&gt;")
    let safeName = name.replace("\r", "").replace("\n", "").replace("<", "").replace(">", "")
    let framed = taintUntrusted("mcp_instructions:" & safeName, inst)
    if totalLen + framed.len > MaxMcpTotalInstructChars:
      break
    blocks.add(framed)
    totalLen += framed.len
  blocks.join("\n\n")

proc formatMcpServersPromptSection*(mgr: McpManager): string =
  ## Build <mcp_servers> summary for lazy servers and deferred/codemode tools.
  if mgr.isNil or mgr.servers.len == 0:
    return ""
  var lines: seq[string] = @[]
  for name, sess in mgr.servers.pairs:
    let summary = mcpServerSummary(sess)
    if sess.config.lazy and sess.state in {mcsIdle, mcsFailed}:
      var line = "- " & name & " (lazy, namespace: mcp__" & sanitizeMcpIdent(name) &
        ", not connected yet — call `tool_search` to connect and load its tools)"
      if summary.len > 0:
        line.add(": " & summary)
      lines.add(line)
      continue
    if sess.state != mcsConnected:
      continue
    var indirectCount = 0
    for rt in sess.remoteTools:
      if rt.effectiveExposure in {teDeferred, teCodemode}:
        inc indirectCount
    if indirectCount == 0:
      continue
    let desc = if summary.len > 0: summary else: $indirectCount & " indirect tool(s)"
    lines.add("- " & name & " (namespace: mcp__" & sanitizeMcpIdent(name) & ", " &
              $indirectCount & " deferred tools — discover and load with `tool_search`): " & desc)
  if lines.len == 0:
    return ""
  "MCP servers with lazy or deferred tools (use `tool_search` to connect/search and load matching tools before calling):\n" & lines.join("\n")
