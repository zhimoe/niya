import std/[atomics, httpclient, json, options, os, strutils, sets, times, uri]
import ./[types, trust, http_runtime, network_policy, tool_output, utf8]
export network_policy

const MaxSafeHttpRedirects* = 5

proc selectJsonPath*(root: JsonNode, exprIn: string): Option[JsonNode]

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
  when defined(ssl):
    result = newHttpClient(
      userAgent = "Mozilla/5.0 (compatible; niya-agent/1.0)",
      maxRedirects = 0,
      maxBodySize = 8 * 1024 * 1024,
      timeout = timeoutMs,
      sslContext = acquireThreadSslContext(url, proxyUrl),
      proxy = proxy
    )
  else:
    result = newHttpClient(
      userAgent = "Mozilla/5.0 (compatible; niya-agent/1.0)",
      maxRedirects = 0,
      maxBodySize = 8 * 1024 * 1024,
      timeout = timeoutMs,
      proxy = proxy
    )

proc resolveRedirectTarget(baseUrl, location: string): string =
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

proc httpGetWithSafeRedirects(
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
    # fetchWeb preflights every candidate on the caller thread before racing.
    # Search requests and each redirect still need their own policy check.
    if not security.isNil and (hop > 0 or toolKind != "web_fetch"):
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

proc fetchWeb*(args: JsonNode, security: SecurityPolicy, abort: AbortFlag, proxy: string,
                                transport: RawHttpFetchProc = nil): ToolOutput =
  let candidates = collectCandidateUrls(args)
  if candidates.len == 0:
    return errorOutput("url or urls is required")

  if not security.isNil:
    for u in candidates:
      let netDeny = security.checkNetworkAccess("web_fetch", u)
      if netDeny.len > 0:
        return errorOutput(netDeny)

  let responseType = args{"response_type"}.getStr("auto").toLowerAscii().strip()
  let selectExpr = args{"select"}.getStr("").strip()
  let timeoutMs = clamp(args{"timeout_ms"}.getInt(8000), 1000, 60000)
  let maxChars = clamp(args{"max_chars"}.getInt(20000), 500, 200000)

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

proc searchWeb*(args: JsonNode, security: SecurityPolicy, abort: AbortFlag, proxy: string): ToolOutput =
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

  let reqHeaders = newHttpHeaders({"Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"})
  let fetched = httpGetWithSafeRedirects(
    initialUrl = searchUrl, configuredProxy = proxy,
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
            security.rememberSearchLink(u)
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
    security.rememberSearchLink(it.url)
    lines.add($(idx + 1) & ". " & it.title & "\n   " & it.url)
  okTextOutput(lines.join("\n\n"))
