import std/[json, options, strutils, unittest]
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
    let doc = parseJson("""{"data":[{"title":"A","heat":10},{"title":"B","heat":20},{"title":"C","heat":30}]}""")
    let sliced = selectJsonPath(doc, "data[0:2].title")
    check sliced.isSome
    check $sliced.get() == """["A","B"]"""
    let single = selectJsonPath(doc, "data[1].heat")
    check single.isSome
    check single.get().getInt() == 20
    check selectJsonPath(doc, "data[9].title").isNone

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
