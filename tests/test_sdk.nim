# Embedding SDK tests: no TTY, mock transport, multiple isolated agents.

import std/[json, os, tables, unittest]
import ../src/niya/[types, provider, sdk]

suite "Embedding SDK":
  test "prompt, stream events, and two isolated agents":
    let root = getTempDir() / ("niya_sdk_" & $nowUnixMs())
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir)
    createDir(ws)
    defer: removeDir(root)
    writeFile(agentDir / "models.json", """{"providers":{"local-test":{
      "api":"openai-completions","apiKey":"test",
      "baseUrl":"http://127.0.0.1:9/v1",
      "models":[{"id":"sdk","contextWindow":6000}]}}}""")

    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      onLine("""data: {"choices":[{"delta":{"content":"hello from sdk"}}]}""")
      onLine("""data: {"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let opts = NiyaAgentOptions(
      cwd: ws,
      agentDir: agentDir,
      model: "local-test/sdk",
      noMcp: true,
      persist: false,
      transport: mockTransport
    )
    let first = newNiyaAgent(opts)
    defer: first.close()
    var text = ""
    var sawRunEnd = false
    let reply = first.prompt("say hello", onEvent = proc(ev: NiyaEvent) =
      case ev.kind
      of nieTextDelta: text.add(ev.text)
      of nieRunEnd:
        sawRunEnd = true
        expect IOError: discard first.sessionId()
        expect IOError: discard first.searchSessions("sample")
      else: discard)
    check collectText(reply.assistantBlocks) == "hello from sdk"
    check text == "hello from sdk"
    check sawRunEnd
    check first.sessionId.len > 0

    let second = newNiyaAgent(opts)
    defer: second.close()
    check second.sessionId != first.sessionId
    check first.setGoal("tests", verifyCommand = "echo done", maxCycles = 3, maxCostUsd = 0.5)
    check first.goal()["maxCycles"].getInt == 3
    check not first.setGoal("invalid", maxCycles = -1)
    check first.goal()["verifyCommand"].getStr == "echo done"
    let secondReply = second.prompt("again")
    check collectText(secondReply.assistantBlocks) == "hello from sdk"

    let models = first.listModels()
    var found = false
    for model in models.items:
      if model{"id"}.getStr() == "sdk": found = true
    check found

    var callbackClosed = false
    discard second.prompt("close from callback", onEvent = proc(ev: NiyaEvent) =
      if ev.kind == nieRunEnd:
        expect IOError:
          discard second.goal()
        second.close()
        callbackClosed = true)
    check callbackClosed
    first.close()
    first.close()
    first.interrupt()
    expect IOError:
      discard first.prompt("after close")

  test "SDK exposes mode switching, Plan Mode/handoff, shell tasks, btw, and image prompts":
    let root = getTempDir() / ("niya_sdk_parity_" & $nowUnixMs())
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir)
    createDir(ws)
    defer: removeDir(root)
    writeFile(agentDir / "models.json", """{"providers":{"local-test":{
      "api":"openai-completions","apiKey":"test",
      "baseUrl":"http://127.0.0.1:9/v1",
      "models":[{"id":"sdk","contextWindow":6000,"input":["text","image"]}]}}}""")

    var sawImage = false
    var sawAskQuestionTool = false
    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      if "image_url" in body:
        sawImage = true
      if "\"ask_question\"" in body:
        sawAskQuestionTool = true
      onLine("""data: {"choices":[{"delta":{"content":"## Plan\n1. Step one"},"finish_reason":"stop"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let agent = newNiyaAgent(NiyaAgentOptions(
      cwd: ws,
      agentDir: agentDir,
      model: "local-test/sdk",
      noMcp: true,
      persist: true,
      transport: mockTransport
    ))
    defer: agent.close()

    # Without an askQuestion callback, ask_question must not be exposed to the model.
    let imgReply = agent.prompt("", images = @[imageBlock("iVBORw0KGgo=", "image/png")])
    check imgReply.stopReason == srStop
    check sawImage
    check not sawAskQuestionTool

    # Security mode switching.
    check agent.securityMode() == smAuto
    agent.setSecurityMode(smYolo)
    check agent.securityMode() == smYolo
    agent.setSecurityMode(smAuto)
    check agent.securityMode() == smAuto

    # Plan Mode + draft capture + handoff.
    discard agent.setPlanMode(true)
    check agent.planMode()
    discard agent.prompt("draft a plan")
    check agent.plan(){"draftVersion"}.getInt(0) == 1
    let oldSessId = agent.sessionId()
    let handoff = agent.handoffPlan(notes = "keep it tight")
    check handoff.sessionId != oldSessId
    check not agent.planMode()
    check "Step one" in handoff.prompt

    # Side question (/btw).
    let btw = agent.askSideQuestion("quick check")
    check btw.stopReason == srStop
    check "Step one" in collectText(btw.assistantBlocks)

    # Background shell tasks.
    let tid = agent.startShellTask("echo sdk-task-ok")
    check tid > 0
    for _ in 0 ..< 40:
      let tasks = agent.listShellTasks()
      if tasks.len > 0 and tasks[0]{"state"}.getStr() != "running":
        break
      sleep(50)
    let logJson = agent.readShellTaskLog(tid)
    check "sdk-task-ok" in logJson{"text"}.getStr()

    # Cross-workspace session search.
    let hits = agent.searchSessions("Step one", allWorkspaces = true)
    check hits.len >= 1

  test "SDK exposes browser status, configuration, and validation":
    let root = getTempDir() / ("niya_sdk_browser_" & $nowUnixMs())
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir)
    createDir(ws)
    defer: removeDir(root)
    writeFile(agentDir / "models.json", """{"providers":{"local-test":{
      "api":"openai-completions","apiKey":"test",
      "baseUrl":"http://127.0.0.1:9/v1",
      "models":[{"id":"sdk"}]}}}""")
    let agent = newNiyaAgent(NiyaAgentOptions(
      cwd: ws, agentDir: agentDir, model: "local-test/sdk",
      noMcp: true, persist: false))
    defer: agent.close()

    let initial = agent.browserStatusJson()
    check initial["mode"].getStr() == "auto-connect"
    check initial["cdp"].getStr() == "9222"
    let updated = agent.setBrowserConfig(%*{"mode": "isolated", "headed": true, "cdp": "9333"})
    check updated["mode"].getStr() == "isolated"
    check updated["headed"].getBool()
    check updated["cdp"].getStr() == "9333"
    check agent.browserStatusJson()["mode"].getStr() == "isolated"
    check parseJson(readFile(agentDir / "settings.json"))["browser"]["mode"].getStr() == "isolated"
    expect ValueError:
      discard agent.setBrowserConfig(%*{"mode": "bogus"})
    expect ValueError:
      discard agent.setBrowserConfig(%*{"headed": "yes"})
