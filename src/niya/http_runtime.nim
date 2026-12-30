import std/[asyncdispatch, deques, net, os, selectors, strutils, uri]
import ./ssl_trust
when defined(windows): import std/winlean

proc shouldBypassProxy(url: string): bool =
  ## Check NO_PROXY / no_proxy rules (exact host, .domain suffix, optional :port, or *).
  let noProxyRaw =
    if getEnv("NO_PROXY").strip().len > 0: getEnv("NO_PROXY")
    else: getEnv("no_proxy")
  if noProxyRaw.strip().len == 0:
    return false
  let parsed = try: parseUri(url) except CatchableError: Uri()
  let host = parsed.hostname.toLowerAscii().strip(chars = {'[', ']'})
  if host.len == 0:
    return false
  let port =
    if parsed.port.len > 0: parsed.port
    elif parsed.scheme.toLowerAscii() == "https": "443"
    elif parsed.scheme.toLowerAscii() == "http": "80"
    else: ""

  for rawEntry in noProxyRaw.split(','):
    var entry = rawEntry.strip().toLowerAscii()
    if entry.len == 0:
      continue
    if entry == "*":
      return true
    var entryPort = ""
    if not entry.startsWith("[") and entry.count(':') == 1:
      let idx = entry.rfind(':')
      entryPort = entry[idx + 1 .. ^1]
      entry = entry[0 ..< idx]
    elif entry.startsWith("["):
      let closeIdx = entry.find(']')
      if closeIdx > 0:
        if closeIdx + 1 < entry.len and entry[closeIdx + 1] == ':':
          entryPort = entry[closeIdx + 2 .. ^1]
        entry = entry[1 ..< closeIdx]
    if entryPort.len > 0 and port.len > 0 and entryPort != port:
      continue
    let bare = entry.strip(leading = true, trailing = false, chars = {'.'})
    if bare.len == 0:
      continue
    if host == bare or host.endsWith("." & bare):
      return true
  false

proc resolveEffectiveProxy*(url, proxyOverride: string): string =
  ## Resolve proxy URL supporting explicit override, uppercase/lowercase env vars, and NO_PROXY.
  if proxyOverride.strip().len > 0:
    return proxyOverride.strip()
  if shouldBypassProxy(url):
    return ""
  let isHttps = url.toLowerAscii().startsWith("https://")
  let candidates =
    if isHttps:
      @["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy", "HTTP_PROXY", "http_proxy"]
    else:
      @["HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"]
  for key in candidates:
    let val = getEnv(key).strip()
    if val.len > 0:
      return val
  ""

when defined(ssl):
  var workerSslCtx {.threadvar.}: SslContext

  proc acquireSslContext*(): SslContext =
    if workerSslCtx.isNil:
      workerSslCtx = newNiyaSslContext()
    workerSslCtx

  proc acquireThreadSslContext*(url, proxyUrl: string): SslContext =
    let needSsl = not url.toLowerAscii().startsWith("http://") or
      proxyUrl.toLowerAscii().startsWith("https://")
    if not needSsl:
      return nil
    acquireSslContext()

var threadUsedAsyncDisp {.threadvar.}: bool

proc markThreadUsedAsyncDispatcher*() =
  ## Record that the current thread initialized std/asyncdispatch so
  ## `cleanupThreadAsyncDispatcher` releases its selector/IOCP handles on exit.
  threadUsedAsyncDisp = true

proc cleanupThreadAsyncDispatcher*() =
  ## Release this worker thread's thread-local asyncdispatch selector/IOCP
  ## handles, FD array, and OpenSSL context before exit so worker threads do not leak.
  when defined(ssl):
    if not workerSslCtx.isNil:
      try: destroyContext(workerSslCtx)
      except CatchableError: discard
      workerSslCtx = nil
  if not threadUsedAsyncDisp:
    return
  threadUsedAsyncDisp = false
  try:
    let disp = getGlobalDispatcher()
    if not disp.isNil:
      while disp.callbacks.len > 0:
        discard disp.callbacks.popFirst()
      when defined(windows):
        let h = getIoHandler(disp)
        if h != 0 and h != INVALID_HANDLE_VALUE:
          discard closeHandle(h)
      else:
        let sel = getIoHandler(disp)
        if not sel.isNil:
          sel.close()
    setGlobalDispatcher(nil)
  except CatchableError:
    discard
