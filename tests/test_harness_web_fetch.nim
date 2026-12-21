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
