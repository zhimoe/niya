import std/[json, options, strutils, tables, unittest]
import ../src/niya/[config, mcp, prompt, tools]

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

  test "system prompt and tool descriptions include evidence-first and web_fetch guidance":
    let reg = newToolRegistry(DefaultBuiltInTools)
    let p = buildSystemPrompt(PromptBuildInput(
      cwd: "/work/demo",
      provider: "test",
      modelId: "test-model",
      toolRegistry: reg
    ))
    check "primary file" in p
    check "stop after confirming that single file" in p
    check "items[0:5].[a,b]" in reg.tools["web_fetch"].description
    check "items[0:5].{alias:path}" in reg.tools["web_fetch"].description
    check "urls" in reg.tools["web_fetch"].guidelines.join(" ")
    check "Avoid redundant full-document re-fetches" in reg.tools["web_fetch"].guidelines.join(" ")

  test "isPrivateHost blocks loopback and private addresses":
    check isPrivateHost("localhost")
    check isPrivateHost("127.0.0.1")
    check isPrivateHost("10.0.0.1")
    check isPrivateHost("172.16.5.1")
    check isPrivateHost("192.168.1.2")
    check isPrivateHost("::1")
    check not isPrivateHost("api.zhihu.com")
    check not isPrivateHost("8.8.8.8")

  test "shellRecoveryHint covers 127, sandbox, and 403":
    check "exit 127" in shellRecoveryHint(127, "sh: foo: command not found")
    check "sandbox" in shellRecoveryHint(1, "Operation not permitted")
    check "401/403" in shellRecoveryHint(22, "HTTP/2 403 Forbidden")

  test "MCP read-only network tools are eligible for parallel execution":
    check isLikelyReadOnlyMcpTool("fetch_content", false)
    check isLikelyReadOnlyMcpTool("web_search", false)
    check isLikelyReadOnlyMcpTool("get_search_content", false)
    check isLikelyReadOnlyMcpTool("custom_tool", true)
    check not isLikelyReadOnlyMcpTool("delete_record", false)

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
