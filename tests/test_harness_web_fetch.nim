import std/[httpclient, json, options, os, strutils, tables, unittest]
import ../src/niya/[config, mcp, prompt, tools, trust, types]

suite "niya harness improvements":
  test "system prompt includes task judgment and runtime metadata":
    let reg = newToolRegistry(DefaultBuiltInTools)
    let p = buildSystemPrompt(PromptBuildInput(
      cwd: "/work/demo",
      provider: "deepseek",
      modelId: "deepseek-flash",
      toolRegistry: reg
    ))
    check "Determine what the user's request actually depends on" in p
    check "## When working on a software project" in p
    check "<runtime>" in p
    check "provider: deepseek" in p
    check "model: deepseek-flash" in p
    check "- web_fetch:" in p

  test "selectJsonPath slices arrays and projects fields":
    let doc = parseJson("""{"meta":{"total":3,"source":"api"},"data":[{"title":"A","heat":10,"nested":{"tag":"x"}},{"title":"B","heat":20,"nested":{"tag":"y"}},{"title":"C","heat":30}]}""")
    let sliced = selectJsonPath(doc, "data[0:2].title")
    check sliced.isSome
    check $sliced.get() == """["A","B"]"""
    let single = selectJsonPath(doc, "data[1].heat")
    check single.isSome
    check single.get().getInt() == 20
    check selectJsonPath(doc, "data[9].title").isNone

    # Comma-separated paths
    let commaObj = selectJsonPath(doc["meta"], "total, source")
    check commaObj.isSome
    check commaObj.get()["total"].getInt() == 3
    check commaObj.get()["source"].getStr() == "api"

    let commaNested = selectJsonPath(doc, "meta.total, data[0:2].title")
    check commaNested.isSome
    check commaNested.get()["meta.total"].getInt() == 3
    check $commaNested.get()["data[0:2].title"] == """["A","B"]"""
    check selectJsonPath(doc, "missing1, missing2").isNone

    # Bracket lists on object and array slices
    let bracketObj = selectJsonPath(doc["meta"], "[total, source]")
    check bracketObj.isSome
    check bracketObj.get()["total"].getInt() == 3
    check bracketObj.get()["source"].getStr() == "api"

    let sliceBracket = selectJsonPath(doc, "data[0:2].[title, heat]")
    check sliceBracket.isSome
    check $sliceBracket.get() == """[{"title":"A","heat":10},{"title":"B","heat":20}]"""

    let rootArrayBracket = selectJsonPath(doc["data"], "[title, heat]")
    check rootArrayBracket.isSome
    check rootArrayBracket.get().len == 3
    check rootArrayBracket.get()[2]["title"].getStr() == "C"
    check selectJsonPath(doc, "data[0:2].[nonexistent, also_missing]").isNone

    # Object projection with aliases, nested paths, shorthand, and embedded slices
    let proj = selectJsonPath(doc, "data[0:2].{name: title, tag: nested.tag}")
    check proj.isSome
    check $proj.get() == """[{"name":"A","tag":"x"},{"name":"B","tag":"y"}]"""

    let projShorthand = selectJsonPath(doc, "data[0:2].{title, heat}")
    check projShorthand.isSome
    check $projShorthand.get() == """[{"title":"A","heat":10},{"title":"B","heat":20}]"""

    let projRoot = selectJsonPath(doc, "{count: meta.total, top: data[0:2].title}")
    check projRoot.isSome
    check projRoot.get()["count"].getInt() == 3
    check $projRoot.get()["top"] == """["A","B"]"""

    check selectJsonPath(doc, "data[0:2].{x: missing}").isNone
    check selectJsonPath(doc, "data[0:2").isNone
    check selectJsonPath(doc, "data.{a:title").isNone

  test "formatWebFetchResponse auto-detects Content-Type and handles non-JSON with select":
    let htmlBody = "<!doctype html><html><body><h1>Status Page</h1><p>All systems operational</p></body></html>"
    let htmlRes = formatWebFetchResponse(
      "https://example.com/status", 200, "text/html; charset=utf-8", "", htmlBody,
      "", "items[0:3].title", 10000, "2026-01-01T00:00:00Z"
    )
    check htmlRes.ok
    check not htmlRes.output.isError
    check "Status Page" in htmlRes.output.content[0].text
    check "All systems operational" in htmlRes.output.content[0].text
    check "Ignored JSON select" in htmlRes.output.content[0].text

    let xmlBody = """<?xml version="1.0"?><feed><entry><title>Release 1.0</title></entry></feed>"""
    let xmlRes = formatWebFetchResponse(
      "https://example.com/feed.xml", 200, "application/rss+xml", "", xmlBody,
      "auto", "feed.entry", 10000, "2026-01-01T00:00:00Z"
    )
    check xmlRes.ok
    check not xmlRes.output.isError
    check "Release 1.0" in xmlRes.output.content[0].text
    check "Ignored JSON select" in xmlRes.output.content[0].text

    let plainTextRes = formatWebFetchResponse(
      "https://example.com/notes.txt", 200, "text/plain", "", "plain text body",
      "auto", "items[0:2]", 10000, "2026-01-01T00:00:00Z"
    )
    check plainTextRes.ok
    check not plainTextRes.output.isError
    check "plain text body" in plainTextRes.output.content[0].text

    # Plain-text Content-Type carrying valid JSON still parses and selects in auto mode
    let plainJsonRes = formatWebFetchResponse(
      "https://example.com/data.txt", 200, "text/plain", "", """{"items":[{"a":1,"b":2}]}""",
      "auto", "items[0:1].[a,b]", 10000, "2026-01-01T00:00:00Z"
    )
    check plainJsonRes.ok
    let parsedPlainJson = parseJson(plainJsonRes.output.content[0].text)
    check $parsedPlainJson["data"] == """[{"a":1,"b":2}]"""

    # Explicit response_type=json still errors on non-JSON
    let strictJsonRes = formatWebFetchResponse(
      "https://example.com/bad.json", 200, "text/html", "", "<html>not json</html>",
      "json", "", 10000, "2026-01-01T00:00:00Z"
    )
    check not strictJsonRes.ok
    check strictJsonRes.output.isError

  test "formatWebFetchResponse returns structure and preview fallback on selector miss":
    let smallJson = """{"meta":{"total":2},"items":[{"id":1,"name":"alpha"},{"id":2,"name":"beta"}]}"""
    let missSmall = formatWebFetchResponse(
      "https://example.com/api", 200, "application/json", "Wed, 01 Jan 2026 00:00:00 GMT",
      smallJson, "auto", "data[0:5].title", 10000, "2026-01-01T00:00:00Z"
    )
    check missSmall.ok
    check not missSmall.output.isError
    let envSmall = parseJson(missSmall.output.content[0].text)
    check envSmall["selector_matched"].getBool() == false
    check envSmall["selector"].getStr() == "data[0:5].title"
    check envSmall["structure"]["meta"].getStr() == "object{total}"
    check envSmall["structure"]["items"].getStr() == "array[2] of {id, name}"
    check envSmall["preview"]["items"][0]["name"].getStr() == "alpha"
    check "Supported syntax:" in envSmall["hint"].getStr()

    var largeItems = newJArray()
    for i in 0 ..< 80:
      largeItems.add(%*{"id": i, "payload": repeat("x", 40)})
    let largeJson = $(%*{"items": largeItems})
    let missLarge = formatWebFetchResponse(
      "https://example.com/big", 200, "application/json", "",
      largeJson, "auto", "nonexistent[0:2]", 10000, "2026-01-01T00:00:00Z"
    )
    check missLarge.ok
    let envLarge = parseJson(missLarge.output.content[0].text)
    check envLarge["selector_matched"].getBool() == false
    check envLarge["structure"]["items"].getStr() == "array[80] of {id, payload}"
    check envLarge["preview"].kind == JString
    check "... [truncated]" in envLarge["preview"].getStr()

  test "system prompt and tool descriptions include concise engineering judgment and web_fetch guidance":
    let reg = newToolRegistry(DefaultBuiltInTools)
    let p = buildSystemPrompt(PromptBuildInput(
      cwd: "/work/demo",
      provider: "test",
      modelId: "test-model",
      toolRegistry: reg
    ))
    check "read known paths directly" in p
    check "stop once you have reliable evidence" in p
    check "items[0:5].[a,b]" in reg.tools["web_fetch"].description
    check "items[0:5].{alias:path}" in reg.tools["web_fetch"].description
    check "fallback" in reg.tools["web_fetch"].description
    check "parallel web_fetch" in reg.tools["web_fetch"].description
    check "Do not re-read a file immediately after editing or writing it just to verify" in reg.tools["read"].description
    check "Do not re-read a file immediately after editing or writing it just to verify" in reg.tools["edit"].description

  test "isPrivateHost blocks loopback, private, and IPv4-mapped IPv6 addresses":
    check isPrivateHost("localhost")
    check isPrivateHost("127.0.0.1")
    check isPrivateHost("0.0.0.0")
    check isPrivateHost("10.0.0.1")
    check isPrivateHost("172.16.5.1")
    check isPrivateHost("192.168.1.2")
    check isPrivateHost("169.254.169.254")
    check isPrivateHost("::1")
    check isPrivateHost("[::ffff:127.0.0.1]")
    check isPrivateHost("::ffff:7f00:0001")
    check isPrivateHost("::ffff:a9fe:a9fe")
    check not isPrivateHost("api.zhihu.com")
    check not isPrivateHost("8.8.8.8")

  test "shellRecoveryHint covers 127, sandbox, and 403":
    check "exit 127" in shellRecoveryHint(127, "sh: foo: command not found")
    check "sandbox" in shellRecoveryHint(1, "Operation not permitted")
    check "401/403" in shellRecoveryHint(22, "HTTP/2 403 Forbidden")

  test "MCP tools are marked readOnly only when annotations.readOnlyHint is true":
    let srvCfg = McpServerConfig(name: "demo", exposure: teDirect)
    let nilJson: JsonNode = nil
    let qualified = qualifyServerTools("demo", @[
      (name: "get_user", desc: "Get user without annotation", schema: nilJson, outputSchema: nilJson, readOnly: false),
      (name: "fetch_content", desc: "Fetch without annotation", schema: nilJson, outputSchema: nilJson, readOnly: false),
      (name: "list_items", desc: "Explicitly annotated read-only", schema: nilJson, outputSchema: nilJson, readOnly: true),
      (name: "delete_record", desc: "Delete record", schema: nilJson, outputSchema: nilJson, readOnly: false)
    ], srvCfg)
    require qualified.len == 4
    check not qualified[0].readOnlyHint
    check not qualified[1].readOnlyHint
    check qualified[2].readOnlyHint
    check not qualified[3].readOnlyHint

  test "collectCandidateUrls deduplicates url and urls and caps at 6":
    let args = %*{
      "url": "https://a.example/1",
      "urls": ["https://a.example/1", "https://b.example/2", "https://c.example/3"]
    }
    let urls = collectCandidateUrls(args)
    check urls == @["https://a.example/1", "https://b.example/2", "https://c.example/3"]

  test "extractDdgResults parses and unwraps redirect URLs":
    let html = """<a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fapi.zhihu.com%2Ftopstory%2Fhot-list&rut=1">Zhihu Hot</a>"""
    let items = extractDdgResults(html, 5)
    check items.len == 1
    check items[0].title == "Zhihu Hot"
    check items[0].url == "https://api.zhihu.com/topstory/hot-list"

  test "execWebFetchTool handles multi-URL concurrent workers safely without crashing":
    let res = execWebFetchTool(%*{
      "urls": ["http://127.0.0.1:1/a", "http://localhost:2/b", "ftp://invalid.example/c"]
    }, nil)
    check res.isError
    check res.content.len > 0
    check "All 3 candidate URLs failed" in res.content[0].text
    check "Avoid guessing mirrors" in res.content[0].text

  test "repeated six-worker fetch failures join before slot storage is released":
    let requests = %*{"urls": ["ftp://a.invalid", "ftp://b.invalid", "ftp://c.invalid",
      "ftp://d.invalid", "ftp://e.invalid", "ftp://f.invalid"]}
    for i in 0 ..< 40:
      let failed = execWebFetchTool(requests, nil)
      require failed.isError
      check "All 6 candidate URLs failed" in failed.content[0].text

  test "web_fetch manual redirect handling blocks SSRF redirect hops and enforces 5-hop cap":
    # 1. Public URL redirecting to loopback / link-local / file:// must be blocked on the redirect hop!
    let ssrfTransport: RawHttpFetchProc = proc(url: string, headers: HttpHeaders, timeoutMs: int): RawHttpFetchResult {.gcsafe.} =
      if url == "https://public.example/go-local":
        return RawHttpFetchResult(status: 302, headers: newHttpHeaders({"Location": "http://127.0.0.1:8080/admin"}))
      if url == "https://public.example/go-meta":
        return RawHttpFetchResult(status: 301, headers: newHttpHeaders({"Location": "http://169.254.169.254/latest/meta-data/"}))
      if url == "https://public.example/go-file":
        return RawHttpFetchResult(status: 307, headers: newHttpHeaders({"Location": "file:///etc/passwd"}))
      if url == "https://public.example/rel-hop":
        return RawHttpFetchResult(status: 302, headers: newHttpHeaders({"Location": "/v2/items.json"}))
      if url == "https://public.example/v2/items.json":
        return RawHttpFetchResult(status: 200, headers: newHttpHeaders({"Content-Type": "application/json"}),
          body: """{"ok":true,"version":2}""")
      if url.startsWith("https://public.example/loop/"):
        return RawHttpFetchResult(status: 302, headers: newHttpHeaders({"Location": "/loop/next"}))
      RawHttpFetchResult(status: 500, headers: newHttpHeaders())

    var prompts = 0
    let policy = newSecurityPolicy(getCurrentDir(), "", smAuto,
      prompt = proc(action: PermissionAction, target, reason: string): PermissionDecision =
        inc prompts
        pdAllow)
    policy.turnTainted = true
    let direct = fetchWeb(%*{"url": "https://public.example/v2/items.json"}, policy, nil, "", ssrfTransport)
    check not direct.isError
    check prompts == 1
    policy.rememberSearchLink("https://public.example/rel-hop")
    let redirected = fetchWeb(%*{"url": "https://public.example/rel-hop"}, policy, nil, "", ssrfTransport)
    check not redirected.isError
    check prompts == 2

    let blockedLocal = execWebFetchWithTransport(%*{"url": "https://public.example/go-local"}, nil, ssrfTransport)
    check blockedLocal.isError
    check "private/loopback host" in blockedLocal.content[0].text

    let blockedMeta = execWebFetchWithTransport(%*{"url": "https://public.example/go-meta"}, nil, ssrfTransport)
    check blockedMeta.isError
    check "private/loopback host" in blockedMeta.content[0].text

    let blockedScheme = execWebFetchWithTransport(%*{"url": "https://public.example/go-file"}, nil, ssrfTransport)
    check blockedScheme.isError
    check "only http:// and https://" in blockedScheme.content[0].text

    # Safe relative redirect to public host succeeds and reports final source URL
    let safeRel = execWebFetchWithTransport(%*{"url": "https://public.example/rel-hop", "select": "version"}, nil, ssrfTransport)
    check not safeRel.isError
    check not safeRel.selectorMissed
    let safeEnv = parseJson(safeRel.content[0].text)
    check safeEnv["source"].getStr() == "https://public.example/v2/items.json"
    check safeEnv["data"].getInt() == 2

    # Redirect loops stop cleanly after 5 hops
    let loopRes = execWebFetchWithTransport(%*{"url": "https://public.example/loop/0"}, nil, ssrfTransport)
    check loopRes.isError
    check "too many redirects" in loopRes.content[0].text

  test "web_fetch(urls=[...], select=...) prefers selector_matched=true over earlier selector miss":
    let mirrorTransport: RawHttpFetchProc = proc(url: string, headers: HttpHeaders, timeoutMs: int): RawHttpFetchResult {.gcsafe.} =
      case url
      of "https://mirror1.example/api":
        # Returns HTTP 200 JSON quickly, but lacks the selected key `release.tag`
        RawHttpFetchResult(status: 200, headers: newHttpHeaders({"Content-Type": "application/json"}),
          body: """{"error":"rate_limited_soft"}""")
      of "https://mirror2.example/api":
        # Returns HTTP 200 HTML status page (non-JSON fallback)
        RawHttpFetchResult(status: 200, headers: newHttpHeaders({"Content-Type": "text/html"}),
          body: "<html><body>Maintenance</body></html>")
      of "https://mirror3.example/api":
        sleep(30)
        RawHttpFetchResult(status: 200, headers: newHttpHeaders({"Content-Type": "application/json"}),
          body: """{"release":{"tag":"v2.5.0"}}""")
      else:
        RawHttpFetchResult(status: 404, headers: newHttpHeaders())

    let matched = execWebFetchWithTransport(%*{
      "urls": ["https://mirror1.example/api", "https://mirror2.example/api", "https://mirror3.example/api"],
      "select": "release.tag"
    }, nil, mirrorTransport)
    check not matched.isError
    check not matched.selectorMissed
    let matchedEnv = parseJson(matched.content[0].text)
    check matchedEnv["source"].getStr() == "https://mirror3.example/api"
    check matchedEnv["data"].getStr() == "v2.5.0"

    # When NO candidate matches `select`, falls back to the first 2xx structure envelope with selectorMissed=true
    let allMiss = execWebFetchWithTransport(%*{
      "urls": ["https://mirror1.example/api", "https://mirror2.example/api"],
      "select": "nonexistent.field"
    }, nil, mirrorTransport)
    check not allMiss.isError
    check allMiss.selectorMissed
    let missEnv = parseJson(allMiss.content[0].text)
    check missEnv["selector_matched"].getBool() == false

  test "formatWebFetchResponse omits global 200 [] nagging while keeping targeted GitHub releases hint":
    let normalEmpty = formatWebFetchResponse(
      "https://api.example.com/v1/open-incidents", 200, "application/json", "", "[]",
      "auto", "", 10000, "2026-01-01T00:00:00Z"
    )
    check normalEmpty.ok
    let normalEnv = parseJson(normalEmpty.output.content[0].text)
    check not normalEnv.hasKey("hint")
    check normalEnv["data"].kind == JArray and normalEnv["data"].len == 0

    let ghEmpty = formatWebFetchResponse(
      "https://api.github.com/repos/demo/proj/releases", 200, "application/json", "", "[]",
      "auto", "", 10000, "2026-01-01T00:00:00Z"
    )
    check ghEmpty.ok
    let ghEnv = parseJson(ghEmpty.output.content[0].text)
    check ghEnv.hasKey("hint")
    check "/tags" in ghEnv["hint"].getStr()

  test "Concurrent threads calling stdio McpServerSession are serialized safely via rpcLock":
    let pyExe = findExe("python3")
    if pyExe.len > 0:
      let root = getTempDir() / ("niya_mcp_lock_" & $nowUnixMs())
      let agentDir = root / "agent"
      let ws = root / "ws"
      createDir(agentDir)
      createDir(ws)
      defer: removeDir(root)

      let script = root / "concurrent_mcp.py"
      writeFile(script, """
import json, sys, time

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    m = msg.get("method")
    rid = msg.get("id")
    if m == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {
            "protocolVersion": "2025-03-26",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "conc-mcp", "version": "1.0"}
        }})
    elif m == "tools/list":
        send({"jsonrpc": "2.0", "id": rid, "result": {"tools": [{
            "name": "echo_num",
            "description": "Thread-safe read-only echo",
            "annotations": {"readOnlyHint": True},
            "inputSchema": {"type": "object", "properties": {"n": {"type": "integer"}}}
        }]}})
    elif m == "tools/call":
        n = msg.get("params", {}).get("arguments", {}).get("n", -1)
        time.sleep(0.01)
        send({"jsonrpc": "2.0", "id": rid, "result": {
            "content": [{"type": "text", "text": f"num={n}"}]
        }})
""")
      saveMcpServerEntry(agentDir / "mcp.json", McpServerConfig(
        name: "conc",
        transportKind: mtkStdio,
        command: pyExe,
        args: @["-u", script],
        cwd: ws,
        timeoutSec: 10,
        enabled: true,
        exposure: teDirect
      ))
      let cfg = loadConfigBundle(ws, agentDir)
      let toolReg = newToolRegistry(cfg.settings.defaultTools)
      let mgr = newMcpManager(cfg, toolReg, connectNow = true)
      defer: mgr.closeAll()
      require mgr.servers["conc"].state == mcsConnected
      require toolReg.tools["mcp__conc__echo_num"].readOnly

      type McpThreadJob = object
        sess: McpServerSession
        ws: string
        n: int
        outText: ptr string

      proc mcpWorker(job: McpThreadJob) {.thread, gcsafe.} =
        {.cast(gcsafe).}:
          let res = callMcpTool(job.sess, "echo_num", %*{"n": job.n}, job.ws)
          job.outText[] = collectText(res.content)

      const N = 8
      var outputs = newSeq[string](N)
      var threads = newSeq[Thread[McpThreadJob]](N)
      var started = 0
      try:
        for i in 0 ..< N:
          createThread(threads[i], mcpWorker, McpThreadJob(
            sess: mgr.servers["conc"],
            ws: ws,
            n: i * 10,
            outText: addr outputs[i]
          ))
          inc started
      finally:
        for i in 0 ..< started:
          joinThread(threads[i])
      for i in 0 ..< N:
        check outputs[i] == "num=" & $(i * 10)

  test "web destinations reject ambiguous addresses and controls without blocking DNS prefixes":
    for host in ["fdroid.org", "fc2.com"]:
      check not isPrivateHost(host)
    for host in ["[0:0:0:0:0:0:0:1]", "2130706433", "100.100.100.200", "0x7f000001", "0177.0.0.1"]:
      check isPrivateHost(host)
    check validatePublicHttpUrl("https://example.org/a\nb").len > 0
