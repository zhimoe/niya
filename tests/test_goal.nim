# Goal sidecar and verifier loop tests.

import std/[json, os, sequtils, strutils, tables, unittest]
import ../src/niya/[types, config, trust, provider, tools, mcp, session, agent, goal]

suite "Goal state":
  test "goal sidecar saves, reloads, and cancels without touching JSONL":
    let tmp = getTempDir() / ("niya_goal_state_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let ws = tmp / "ws"
    let sessions = tmp / "sessions"
    createDir(ws)
    let sess = newSessionManager(ws, sessions, persist = true)
    defer: sess.close()
    let start = sess.appendMessage(newUserMessage("start"))
    let sessionPath = sess.filePath
    let jsonlBefore = readFile(sessionPath)
    var store = openGoalStore(sess)
    store.setGoal("tests pass", start)
    check store.isArmed()
    let sidecar = goalSidecarPath(sess)
    check fileExists(sidecar)
    check readFile(sess.filePath) == jsonlBefore
    sess.close()

    let reopened = loadSessionFile(sessionPath, persist = false)
    var loaded = openGoalStore(reopened)
    check loaded.state.goal == "tests pass"
    check loaded.state.startEntryId == start
    loaded.cancelGoal()
    check loaded.state.status == gsCancelled
    reopened.close()

  test "goal sidecar reload preserves cache tokens and costTotal":
    let tmp = getTempDir() / ("niya_goal_usage_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let ws = tmp / "ws"
    createDir(ws)
    let sess = newSessionManager(ws, tmp / "sessions", persist = true)
    defer: sess.close()
    let start = sess.appendMessage(newUserMessage("start"))
    let sessionPath = sess.filePath
    let store = openGoalStore(sess)
    store.setGoal("preserve usage", start)
    store.recordGoalCheck(GoalCheck(
      checkedAt: 123,
      satisfied: false,
      confidence: 0.5,
      feedback: "not yet",
      usage: Usage(inputTokens: 100, outputTokens: 20, cacheReadTokens: 80, cacheWriteTokens: 15,
        totalTokens: 215, costTotal: 0.042)
    ))
    sess.close()

    let reopened = loadSessionFile(sessionPath, persist = false)
    defer: reopened.close()
    let loaded = openGoalStore(reopened)
    require loaded.state.checks.len == 1
    let u = loaded.state.checks[0].usage
    check u.inputTokens == 100
    check u.outputTokens == 20
    check u.cacheReadTokens == 80
    check u.cacheWriteTokens == 15
    check u.costTotal > 0.041 and u.costTotal < 0.043

  test "in-memory goal has no sidecar":
    let tmp = getTempDir() / ("niya_goal_memory_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let sess = newSessionManager(tmp, "", persist = false)
    defer: sess.close()
    let store = openGoalStore(sess)
    store.setGoal("memory goal", sess.appendMessage(newUserMessage("start")))
    check store.isArmed()
    check goalSidecarPath(sess).len == 0

suite "Goal verifier loop":
  test "failed checks feed back and a satisfying check retires the goal":
    let tmp = getTempDir() / ("niya_goal_loop_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let agentDir = tmp / "agent"
    let ws = tmp / "ws"
    createDir(agentDir)
    createDir(ws)
    saveApiKeyCredential(agentDir, "deepseek", "sk-mock-goal")

    var verifierCalls = 0
    var mainCalls = 0
    var bodies: seq[JsonNode] = @[]
    let transport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      let payload = parseJson(body)
      bodies.add(payload)
      let system = payload{"messages"}[0]{"content"}.getStr("")
      if "strict completion verifier" in system:
        inc verifierCalls
        let satisfied = verifierCalls >= 2
        let verdict = %*{"satisfied": satisfied, "confidence": 0.9,
          "feedback": (if satisfied: "" else: "the tests have not run yet")}
        let content = $verdict
        onLine("data: " & $(%*{"choices": [{"delta": {"content": content}, "finish_reason": "stop"}]}))
      else:
        inc mainCalls
        let content = if mainCalls == 1: "claimed done" else: "fixed and verified"
        onLine("data: " & $(%*{"choices": [{"delta": {"content": content}, "finish_reason": "stop"}]}))
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(ws, agentDir)
    let provReg = newProviderRegistry(cfg, transport)
    let toolReg = newToolRegistry(@[])
    let mcpMgr = McpManager(servers: initOrderedTable[string, McpServerSession](),
      diagnostics: @[], workspaceRoot: ws)
    let sess = newSessionManager(ws, tmp / "sessions", persist = true)
    defer: sess.close()
    let sec = newSecurityPolicy(ws, agentDir, smAuto)
    let (model, _) = provReg.resolveModel(cfg, "deepseek/deepseek-reasoner")
    let rt = newAgentRuntime(cfg = cfg, providerRegistry = provReg, toolRegistry = toolReg,
      mcpManager = mcpMgr, skills = @[], security = sec, session = sess,
      initialModel = model, thinkingLevel = tlOff)
    check rt.setGoal("make the tests pass")
    var notices: seq[string]
    let finalMsg = rt.runPrompt(goalKickoffPrompt("make the tests pass"),
      onEvent = proc(ev: AgentEvent) =
        if ev.kind == aekNotice: notices.add(ev.text))
    check finalMsg.stopReason == srStop
    check collectText(finalMsg.assistantBlocks) == "fixed and verified"
    check mainCalls == 2
    check verifierCalls == 2
    check rt.goalStore.state.status == gsSatisfied
    check notices.anyIt("not yet satisfied" in it)
    check notices.anyIt("satisfied" in it)
    check rt.goalStore.state.checks.len == 2
    check bodies.len == 4
    mainCalls = 0
    verifierCalls = 0
    check rt.setGoal("one check only", maxCycles = 1)
    discard rt.runPrompt("verify once")
    check mainCalls == 1
    check verifierCalls == 1
    check rt.goalStore.state.cyclesDone == 1
    discard rt.runPrompt("another prompt")
    check verifierCalls == 1
    rt.close()

  test "compaction, goal verifier, and auxiliary usage persist across session reloads":
    let tmp = getTempDir() / ("niya_usage_persist_" & $nowUnixMs())
    let ws = tmp / "ws"
    let agentDir = tmp / "agent"
    createDir(ws)
    createDir(agentDir)
    defer: removeDir(tmp)

    let sess = newSessionManager(ws, tmp / "sessions", persist = true)
    let sessPath = sess.filePath
    let u1 = sess.appendMessage(newUserMessage("hello"))
    let a1 = sess.appendMessage(AgentMessage(
      role: mrAssistant,
      assistantBlocks: @[textBlock("world")],
      usage: Usage(inputTokens: 100, outputTokens: 20, totalTokens: 120, costTotal: 0.01)
    ))
    discard a1
    discard sess.appendCompaction("summary", u1, 120,
      Usage(inputTokens: 50, outputTokens: 10, totalTokens: 60, costTotal: 0.005))
    sess.recordAuxiliaryUsage(Usage(inputTokens: 30, outputTokens: 5, totalTokens: 35, costTotal: 0.002))
    check sess.totalUsage.totalTokens == 215
    check sess.totalUsage.inputTokens == 180
    check sess.totalUsage.outputTokens == 35
    sess.close()

    let reloaded = loadSessionFile(sessPath, persist = false)
    defer: reloaded.close()
    check reloaded.totalUsage.totalTokens == 215
    check reloaded.totalUsage.inputTokens == 180
    check reloaded.totalUsage.outputTokens == 35
    check abs(reloaded.totalUsage.costTotal - 0.017) < 0.0001
