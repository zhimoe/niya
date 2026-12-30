# Unit and integration tests for LLM providers (SSE streaming, DeepSeek reasoning_content, OpenAI Responses), sessions, and Agent loop.

import std/[json, options, os, osproc, sets, strutils, tables, tempfiles, unittest]
import ../src/niya/[types, config, trust, provider, tools, mcp, session, session_ops, plan_state, agent,
                 loopguard, file_snapshots, rewind, sha256, storage_paths, turn_runner, tui]

suite "Provider SSE Streaming, Session Tree, and Multi-turn Agent Loop":
  test "OpenAI Completions SSE streaming with DeepSeek reasoning_content & multi-chunk tool_calls":
    let tmp = getTempDir() / ("niya_prov_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(storagePath(tmp))

    var capturedBodies: seq[JsonNode] = @[]
    var callNum = 0

    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc callNum
      capturedBodies.add(parseJson(body))
      if callNum == 1:
        # Simulate HTTP 429 on attempt 1 to verify automatic transient retry!
        return HttpStreamResponse(statusCode: 429, errorBody: """{"error":{"message":"Rate limit"}}""")
      elif callNum == 2:
        onLine("""data: {"choices":[{"delta":{"reasoning_content":"Let's ask "}}]}""")
        onLine("""data: {"choices":[{"delta":{"reasoning_content":"the user first."}}]}""")
        onLine("""data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_q1","type":"function","function":{"name":"ask_question","arguments":"{\"questions\":[{\"question\":\"Pick"}}]}}]}""")
        onLine("""data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":" target\",\"options\":[{\"label\":\"hello.txt\"}]}]}"}}]},"finish_reason":"tool_calls"}]}""")
        onLine("""data: {"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":40,"total_tokens":160}}""")
        onLine("data: [DONE]")
        return HttpStreamResponse(statusCode: 200)
      elif callNum == 3:
        onLine("""data: {"choices":[{"delta":{"reasoning_content":"Writing file now."}}]}""")
        onLine("""data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_w1","type":"function","function":{"name":"write","arguments":"{\"path\":\"hello.txt\",\"content\":\"Hello from niya!\\n\"}"}}]},"finish_reason":"tool_calls"}]}""")
        onLine("data: [DONE]")
        return HttpStreamResponse(statusCode: 200)
      else:
        onLine("""data: {"choices":[{"delta":{"content":"Created hello.txt successfully."},"finish_reason":"stop"}],"usage":{"prompt_tokens":200,"completion_tokens":12,"total_tokens":212}}""")
        onLine("data: [DONE]")
        return HttpStreamResponse(statusCode: 200)

    let agentDir = tmp / "agent"
    let ws = tmp / "ws"
    createDir(agentDir)
    createDir(ws)
    saveApiKeyCredential(agentDir, "deepseek", "sk-mock-deepseek")

    let cfg = loadConfigBundle(ws, agentDir)
    cfg.settings.retry.baseDelayMs = 100
    let provReg = newProviderRegistry(cfg, mockTransport)
    let toolReg = newToolRegistry(cfg.settings.defaultTools)
    let mcpMgr = McpManager(servers: initOrderedTable[string, McpServerSession](), diagnostics: @[], workspaceRoot: ws)
    let sess = newSessionManager(ws, tmp / "sessions", persist = true, sessionName = "Test Run")
    defer: sess.close()
    let sec = newSecurityPolicy(ws, agentDir, smAuto)
    let (dsReasoner, _) = provReg.resolveModel(cfg, "deepseek/deepseek-reasoner")

    var askInvoked = false
    let mockAsk: AskQuestionCallback = proc(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
      askInvoked = true
      check questions.len == 1
      check questions[0].question == "Pick target"
      @[AskQuestionAnswer(id: questions[0].id, question: questions[0].question, selected: @["hello.txt"])]

    let rt = newAgentRuntime(
      cfg = cfg,
      providerRegistry = provReg,
      toolRegistry = toolReg,
      mcpManager = mcpMgr,
      skills = @[],
      security = sec,
      session = sess,
      initialModel = dsReasoner,
      thinkingLevel = tlHigh,
      askQuestion = mockAsk
    )
    defer: rt.close()

    let finalMsg = rt.runPrompt("Create the chosen file")
    check askInvoked == true
    check finalMsg.stopReason == srStop
    check collectText(finalMsg.assistantBlocks) == "Created hello.txt successfully."
    check readFile(ws / "hello.txt") == "Hello from niya!\n"

    # Verify DeepSeek multi-turn tool call payload replayed reasoning_content on prior assistant turn!
    check capturedBodies.len == 4
    let thirdPayloadMsgs = capturedBodies[2]["messages"]
    var sawReplayedReasoning = false
    for m in thirdPayloadMsgs.items:
      if m{"role"}.getStr("") == "assistant" and m.hasKey("reasoning_content"):
        if m["reasoning_content"].getStr() == "Let's ask the user first.":
          sawReplayedReasoning = true
    check sawReplayedReasoning == true

    # Verify Pi v3 JSONL session reload, fork, and compaction
    check fileExists(sess.filePath)
    let reloaded = loadSessionFile(sess.filePath, persist = false)
    let (reloadedMsgs, _, _) = reloaded.buildActiveContext()
    check reloadedMsgs.len == 6 # user -> assistant(ask) -> toolResult -> assistant(write) -> toolResult -> assistant(done)

    let forked = forkSession(sess.filePath, ws, tmp / "sessions")
    defer: forked.close()
    let (forkMsgs, _, _) = forked.buildActiveContext()
    check forkMsgs.len == 6

    # The agent loop recorded the write's before/after snapshots.
    let snapStore = openFileSnapshotStore(reloaded).get()
    let snapIndex = snapStore.loadIndex()
    require snapIndex.len == 1
    check snapIndex[0].tool == "write"
    check snapIndex[0].rel == "hello.txt"
    check snapIndex[0].existedBefore == false
    check snapIndex[0].afterHash == sha256Hex("Hello from niya!\n")

    # Rewinding to before the write deletes the created file.
    let firstId = reloaded.entries[1].id # first message after session_info
    let plan = planRewind(reloaded, snapStore, firstId)
    check plan.actions.len == 1
    let rw = applyRewind(reloaded, snapStore, plan)
    check rw.branchMoved
    check not fileExists(ws / "hello.txt")

    # Test branching back to first entry
    check reloaded.branchTo(firstId) == true
    let (branchedMsgs, _, _) = reloaded.buildActiveContext()
    check branchedMsgs.len == 1

  test "DeepSeek replays tool output containing malformed UTF-8 from a saved session":
    let tmp = getTempDir() / ("niya_utf8_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)

    let sess = newSessionManager(tmp, tmp / "sessions", persist = true)
    defer: sess.close()
    discard sess.appendMessage(newUserMessage("检查输出 😀"))
    discard sess.appendMessage(AgentMessage(role: mrAssistant, assistantBlocks: @[
      toolCallBlock("call_utf8", "bash", %*{"command": "echo test"})
    ]))
    # A clipped CJK character and byte sequences encoding invalid Unicode scalar values.
    let legacyOutput = "中文\xE4\xB8\n\xED\xA0\x80|\xF4\x90\x80\x80|\xE0\x80\x80 😀"
    let validOutput = "中文�\n���|����|��� 😀"
    discard sess.appendMessage(AgentMessage(role: mrToolResult, toolCallId: "call_utf8",
      toolName: "bash", resultBlocks: @[textBlock(legacyOutput)]))
    let repairedJsonLine = readFile(sess.filePath).strip().splitLines()[^1]
    check parseJson(repairedJsonLine)["message"]["content"][0]["text"].getStr() == validOutput

    # Simulate a session written by an older version that emitted the raw bytes.
    let saved = readFile(sess.filePath)
    let legacyJsonl = saved.replace(escapeJson(validOutput), escapeJson(legacyOutput))
    require legacyJsonl != saved
    writeFile(sess.filePath, legacyJsonl)
    let (messages, _, _) = loadSessionFile(sess.filePath, persist = false).buildActiveContext()
    require messages.len == 3
    check collectText(messages[^1].resultBlocks) == validOutput
    check readFile(sess.filePath) == legacyJsonl

    let transport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string], body, proxyUrl: string,
      timeoutMs: int, abort: AbortFlag, onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      let payload = parseJson(body)["messages"]
      check payload[0]["content"].getStr() == "检查输出 😀"
      check payload[2]["tool_call_id"].getStr() == "call_utf8"
      check payload[2]["content"].getStr() == validOutput
      onLine("""data: {"choices":[{"delta":{"content":"OK"},"finish_reason":"stop"}]}""")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp, tmp / "agent")
    let registry = newProviderRegistry(cfg, transport)
    let (model, _) = registry.resolveModel(cfg, "deepseek/deepseek-chat", cliApiKey = "test-key")
    let reply = registry.streamCompletion(cfg = cfg, model = model, systemPrompt = "",
      messages = messages, tools = @[], thinkingLevel = tlOff, cliApiKey = "test-key")
    check reply.stopReason == srStop
    check collectText(reply.assistantBlocks) == "OK"

    let (liveMessages, _, _) = sess.buildActiveContext()
    check collectText(liveMessages[^1].resultBlocks) == legacyOutput
    let liveReply = registry.streamCompletion(cfg = cfg, model = model, systemPrompt = "",
      messages = liveMessages, tools = @[], thinkingLevel = tlOff, cliApiKey = "test-key")
    check liveReply.stopReason == srStop
    let exported = sess.exportSessionToFile(tmp / "export.jsonl")
    let (exportedMessages, _, _) = loadSessionFile(exported, persist = false).buildActiveContext()
    require exportedMessages.len == 3
    check escapeJson(validOutput) in readFile(exported)

  test "Context overflow compacts once and preserves all results for the retained tool call":
    let tmp = getTempDir() / ("niya_overflow_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let sess = newSessionManager(tmp, tmp / "sessions", persist = false)
    discard sess.appendMessage(newUserMessage(repeat("old context ", 120)))
    discard sess.appendMessage(AgentMessage(role: mrAssistant, assistantBlocks: @[textBlock("Earlier reply")]))
    discard sess.appendMessage(AgentMessage(role: mrAssistant, assistantBlocks: @[
      toolCallBlock("first_call", "read", %*{"path": "first"}),
      toolCallBlock("second_call", "read", %*{"path": "second"})]))
    for id in ["first_call", "second_call"]:
      discard sess.appendMessage(newToolResultMessage(id, "read", ToolOutput(content: @[textBlock(id)])))
    var requests: seq[JsonNode]
    let transport: HttpStreamTransport = proc(url, httpMethod: string, headers: Table[string, string],
        body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
        onLine: HttpLineChunkCallback): HttpStreamResponse =
      requests.add(parseJson(body)["messages"])
      if requests.len == 1:
        return HttpStreamResponse(statusCode: 400, errorBody: """{"error":{"message":"context_length_exceeded"}}""")
      let text = if requests.len == 2: "Earlier work summarized" else: "Recovered"
      onLine("data: " & $(%*{"choices": [{"delta": {"content": text}, "finish_reason": "stop"}]}))
      HttpStreamResponse(statusCode: 200)
    let cfg = loadConfigBundle(tmp, tmp / "agent")
    cfg.settings.compaction.keepRecentTokens = 250
    let registry = newProviderRegistry(cfg, transport)
    let (model, _) = registry.resolveModel(cfg, "deepseek/deepseek-flash", cliApiKey = "test-key")
    let runtime = newAgentRuntime(cfg, registry, newToolRegistry(@[]),
      McpManager(servers: initOrderedTable[string, McpServerSession]()), @[], newSecurityPolicy(tmp, cfg.agentDir),
      sess, model, tlOff, cliApiKey = "test-key")
    let reply = runtime.runPrompt("Continue")
    check collectText(reply.assistantBlocks) == "Recovered"
    require requests.len == 3
    check "Earlier work summarized" in requests[^1][1]["content"].getStr()
    check "old context" notin $requests[^1]
    var resultIds: seq[string]
    for index, message in requests[^1].elems:
      if message{"role"}.getStr() == "tool":
        if resultIds.len == 0:
          check requests[^1][index - 1]["tool_calls"].len == 2
        resultIds.add(message["tool_call_id"].getStr())
    check resultIds == @["first_call", "second_call"]

  test "Automatic compaction includes tool output after the provider's last reported usage":
    let tmp = createTempDir("niya-reported-context-", "")
    defer: removeDir(tmp)
    let cfg = loadConfigBundle(tmp, tmp / "agent")
    cfg.settings.compaction.keepRecentTokens = 50
    var summaryRequests = 0
    let transport: HttpStreamTransport = proc(url, httpMethod: string, headers: Table[string, string],
        body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
        onLine: HttpLineChunkCallback): HttpStreamResponse =
      inc summaryRequests
      check "Earlier instructions" in body
      onLine("""data: {"choices":[{"delta":{"content":"Checkpoint"},"finish_reason":"stop"}]}""")
      HttpStreamResponse(statusCode: 200)
    let registry = newProviderRegistry(cfg, transport)
    var (model, _) = registry.resolveModel(cfg, "deepseek/deepseek-flash", cliApiKey = "test-key")
    model.contextWindow = 8_000
    let session = newSessionManager(tmp, tmp / "sessions", persist = false)
    let runtime = newAgentRuntime(cfg, registry, newToolRegistry(@[]),
      McpManager(servers: initOrderedTable[string, McpServerSession]()), @[], newSecurityPolicy(tmp, cfg.agentDir),
      session, model, tlOff, cliApiKey = "test-key")
    discard session.appendMessage(newUserMessage("Earlier instructions"))
    discard session.appendMessage(AgentMessage(role: mrAssistant, stopReason: srToolUse,
      provider: model.provider, model: model.id, usage: Usage(inputTokens: 3800, outputTokens: 100, totalTokens: 3900),
      assistantBlocks: @[toolCallBlock("read_1", "read", %*{"path": "note.txt"})]))
    check runtime.compactSession().isNone
    discard session.appendMessage(newToolResultMessage("read_1", "read",
      ToolOutput(content: @[textBlock(repeat("result data\n", 80))])))

    let compacted = runtime.compactSession()
    require compacted.isSome
    check compacted.get.startsWith("Checkpoint")
    check "Earlier instructions" in compacted.get
    let (active, _, _) = session.buildActiveContext()
    require active.len == 3
    check active[1].role == mrAssistant
    check active[2].role == mrToolResult
    discard session.appendMessage(newUserMessage(repeat("Continue. ", 50)))
    check runtime.compactSession().isNone
    check summaryRequests == 1

  test "Compaction carries verbatim user messages and touched files, condenses huge history, and keeps truncated summaries":
    let tmp = createTempDir("niya-compact-carry-", "")
    defer: removeDir(tmp)
    let cfg = loadConfigBundle(tmp, tmp / "agent")
    cfg.settings.compaction.keepRecentTokens = 20
    var capturedPrompt = ""
    let transport: HttpStreamTransport = proc(url, httpMethod: string, headers: Table[string, string],
        body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
        onLine: HttpLineChunkCallback): HttpStreamResponse =
      capturedPrompt = body
      onLine("""data: {"choices":[{"delta":{"content":"Partial summary"},"finish_reason":"length"}]}""")
      HttpStreamResponse(statusCode: 200)
    let registry = newProviderRegistry(cfg, transport)
    var (model, _) = registry.resolveModel(cfg, "deepseek/deepseek-flash", cliApiKey = "test-key")
    model.contextWindow = 4_000
    let session = newSessionManager(tmp, tmp / "sessions", persist = false)
    let runtime = newAgentRuntime(cfg, registry, newToolRegistry(@[]),
      McpManager(servers: initOrderedTable[string, McpServerSession]()), @[], newSecurityPolicy(tmp, cfg.agentDir),
      session, model, tlOff, cliApiKey = "test-key")

    for i in 1 .. 25:
      discard session.appendMessage(newUserMessage("user-ask-" & $i & ": " & repeat("x", 400)))
      discard session.appendMessage(AgentMessage(role: mrAssistant, stopReason: srToolUse,
        provider: model.provider, model: model.id,
        assistantBlocks: @[
          toolCallBlock("r_" & $i, "read", %*{"path": tmp / "only_read.nim"}),
          toolCallBlock("e_" & $i, "edit", %*{"path": tmp / "changed.nim"})
        ]))
      discard session.appendMessage(newToolResultMessage("r_" & $i, "read",
        ToolOutput(content: @[textBlock("ok")])))
      discard session.appendMessage(newToolResultMessage("e_" & $i, "edit",
        ToolOutput(content: @[textBlock("ok")])))
    discard session.appendMessage(newUserMessage("final-verbatim-constraint"))
    discard session.appendMessage(AgentMessage(role: mrAssistant, stopReason: srStop,
      provider: model.provider, model: model.id, assistantBlocks: @[textBlock("done")]))

    let res = runtime.compactSession(force = true)
    require res.isSome
    check "Partial summary" in res.get
    check "[Note: summary was truncated at the output limit]" in res.get
    check "<earlier-user-messages>" in res.get
    check "user-ask-25:" in res.get
    check "<files-modified>" in res.get
    check "changed.nim" in res.get
    check "<files-read>" in res.get
    check "only_read.nim" in res.get
    check "earlier entries omitted to fit" in capturedPrompt

  test "Forked subagent exactSystemPrompt matches parent runtimeSystemPrompt byte-for-byte":
    let tmp = createTempDir("niya-fork-cache-", "")
    defer: removeDir(tmp)
    let cfg = loadConfigBundle(tmp, tmp / "agent")
    let registry = newProviderRegistry(cfg)
    var (model, _) = registry.resolveModel(cfg, "deepseek/deepseek-flash", cliApiKey = "test-key")
    let session = newSessionManager(tmp, tmp / "sessions", persist = false)
    let parent = newAgentRuntime(cfg, registry, newToolRegistry(@["read", "grep"]),
      McpManager(servers: initOrderedTable[string, McpServerSession]()), @[], newSecurityPolicy(tmp, cfg.agentDir),
      session, model, tlOff, cliApiKey = "test-key")
    let child = newAgentRuntime(cfg, registry, newToolRegistry(@["read", "grep"]),
      nil, @[], newSecurityPolicy(tmp, cfg.agentDir),
      newSessionManager(tmp, tmp / "sessions", persist = false), model, tlOff, cliApiKey = "test-key")
    child.exactSystemPrompt = parent.runtimeSystemPrompt()
    check child.runtimeSystemPrompt() == parent.runtimeSystemPrompt()
    check child.promptIdentityHash() == parent.promptIdentityHash()

  test "A selected session branch persists until another entry is appended":
    let tmp = getTempDir() / ("niya_leaf_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let session = newSessionManager(tmp, tmp / "sessions")
    defer: session.close()
    let first = session.appendMessage(newUserMessage("First"))
    let second = session.appendMessage(newUserMessage("Second"))
    check session.branchTo(first)
    let reopened = loadSessionFile(session.filePath, persist = false)
    check reopened.leafId == first
    require reopened.activeBranchEntries().len == 1
    let external = session.filePath
    let last = session.appendMessage(newUserMessage("Another branch"))
    check loadSessionFile(external, persist = false).leafId == last
    check session.branchTo(second)
    check loadSessionFile(external, persist = false).leafId == second
    check session.branchTo("")
    check loadSessionFile(external, persist = false).activeBranchEntries().len == 0

  test "Resume and fork keep Pi extension entries and their parent links":
    let tmp = getTempDir() / ("niya_extensions_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let sourcePath = tmp / "pi.jsonl"
    writeFile(sourcePath, """
{"type":"session","version":3,"id":"extended"}
{"type":"message","id":"before","parentId":null,"message":{"role":"user","content":"Before","timestamp":0}}
{"type":"branch_summary","id":"other","parentId":"before","fromId":"old","summary":"Prior branch"}
{"type":"message","id":"after","parentId":"other","message":{"role":"user","content":"After","timestamp":0}}
""")
    let resumed = loadSessionFile(sourcePath, persist = false)
    let branched = forkSession(sourcePath, tmp, tmp / "sessions")
    defer: branched.close()
    let forked = loadSessionFile(branched.filePath, persist = false)
    for sm in [resumed, forked]:
      let history = sm.buildActiveContext().messages
      require history.len == 2
      check collectText(history[0].userBlocks) == "Before"
      check collectText(history[1].userBlocks) == "After"
      let entries = sm.activeBranchEntries()
      require entries.len == 3
      let opaque = entries[1].entryToJson()
      check opaque["type"].getStr() == "branch_summary"
      check opaque["fromId"].getStr() == "old"
      check opaque["summary"].getStr() == "Prior branch"
      check opaque["parentId"].getStr() == "before"
      check entries[2].parentId == "other"

  test "Steering batches attachments and file references before one-at-a-time follow-ups":
    let tmp = getTempDir() / ("niya_queue_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    writeFile(tmp / "notes.txt", "queue context")

    var requests: seq[JsonNode]
    let transport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      requests.add(parseJson(body)["messages"])
      onLine("""data: {"choices":[{"delta":{"content":"Received"},"finish_reason":"stop"}]}""")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp, tmp / "agent")
    let registry = newProviderRegistry(cfg, transport)
    let (model, _) = registry.resolveModel(cfg, "deepseek/deepseek-chat", cliApiKey = "test-key")
    let rt = newAgentRuntime(
      cfg, registry, newToolRegistry(@[]),
      McpManager(servers: initOrderedTable[string, McpServerSession]()), @[],
      newSecurityPolicy(tmp, cfg.agentDir), newSessionManager(tmp, tmp / "sessions", persist = false),
      model, tlOff, cliApiKey = "test-key"
    )
    rt.steeringMode = qmAll
    rt.steeringQueue = @[
      QueuedPrompt(text: "steer with image", images: @[imageBlock("AQID", "image/png")]),
      QueuedPrompt(text: "check @notes.txt")
    ]
    rt.followUpQueue = @[QueuedPrompt(text: "first follow-up"), QueuedPrompt(text: "second follow-up")]

    discard rt.runPrompt("Start")
    require requests.len == 4
    let steerMessages = requests[1]
    check steerMessages[steerMessages.len - 2]["content"][1]["image_url"]["url"].getStr() == "data:image/png;base64,AQID"
    check "queue context" in steerMessages[steerMessages.len - 1]["content"].getStr()
    check requests[2][requests[2].len - 1]["content"].getStr() == "first follow-up"
    check requests[3][requests[3].len - 1]["content"].getStr() == "second follow-up"

  test "OpenAI Responses (/v1/responses) SSE streaming adapter":
    let tmp = getTempDir() / ("niya_resp_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)

    var truncated = false
    let mockResponsesTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      check url.endsWith("/responses")
      onLine("""data: {"type":"response.reasoning_summary_text.delta","delta":"Checking..."}""")
      onLine("""data: {"type":"response.output_text.delta","delta":"Responses API "}""")
      onLine("""data: {"type":"response.output_text.delta","delta":"works!"}""")
      if truncated:
        onLine("""data: {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":50,"output_tokens":10,"total_tokens":60}}}""")
      else:
        onLine("""data: {"type":"response.completed","response":{"usage":{"input_tokens":50,"output_tokens":10,"total_tokens":60}}}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp, tmp / "agent")
    let provReg = newProviderRegistry(cfg, mockResponsesTransport)
    let (gpt5, _) = provReg.resolveModel(cfg, "openai/gpt-5", cliApiKey = "sk-test-oai")
    check gpt5.api == "openai-responses"

    let reply = provReg.streamCompletion(
      cfg = cfg,
      model = gpt5,
      systemPrompt = "Be concise.",
      messages = @[newUserMessage("Ping")],
      tools = @[],
      thinkingLevel = tlMedium,
      cliApiKey = "sk-test-oai"
    )
    check reply.stopReason == srStop
    check collectThinking(reply.assistantBlocks) == "Checking..."
    check collectText(reply.assistantBlocks) == "Responses API works!"
    check reply.usage.totalTokens == 60

    truncated = true
    let partialReply = provReg.streamCompletion(cfg = cfg, model = gpt5, systemPrompt = "",
      messages = @[newUserMessage("Ping")], tools = @[], thinkingLevel = tlMedium,
      cliApiKey = "sk-test-oai")
    check partialReply.stopReason == srLength
    check collectText(partialReply.assistantBlocks) == "Responses API works!"
    check partialReply.usage.totalTokens == 60

  test "Provider errors classify into retryable categories and honor Retry-After":
    proc failure(status: int; text: string; retryAfterMs = 0): AgentMessage =
      AgentMessage(role: mrAssistant, stopReason: srError, errorMessage: text,
        errorStatus: status, retryAfterMs: retryAfterMs)

    check classifyProviderError(failure(429, "rate limit exceeded")) == pekRateLimit
    check retryableError(pekRateLimit, patient = false)
    check classifyProviderError(failure(529, "server overloaded")) == pekOverloaded
    check retryableError(pekOverloaded, patient = false)
    check classifyProviderError(failure(500, "internal server error")) == pekServer
    check classifyProviderError(failure(0, "connection reset by peer")) == pekNetwork
    check classifyProviderError(failure(0, "Provider 'x' HTTP 503: unavailable")) == pekServer
    check classifyProviderError(failure(401, "invalid api key")) == pekAuth
    check not retryableError(pekAuth, patient = true)
    check classifyProviderError(failure(400, "maximum context length exceeded")) == pekContext
    check not retryableError(pekContext, patient = true)
    check classifyProviderError(failure(400, "bad request")) == pekRequest
    check classifyProviderError(failure(402, "insufficient quota")) == pekQuota
    check not retryableError(pekQuota, patient = false)
    check retryableError(pekQuota, patient = true)

    check parseRetryAfterMs({"retry-after": "2"}.toTable) == 2000
    check parseRetryAfterMs({"retry-after": "0.25"}.toTable) == 250
    check parseRetryAfterMs({"retry-after-ms": "25"}.toTable) == 25
    check parseRetryAfterMs({"x-ratelimit-reset-requests": "6m0s"}.toTable) == 360_000
    check parseRetryAfterMs({"x-ratelimit-reset-after": "1.5s"}.toTable) == 1500
    check parseRetryAfterMs(initTable[string, string]()) == 0

  test "Loop guard warns once then aborts on identical repeated tool results":
    let guard = newLoopGuard(LoopGuardConfig(enabled: true, warnAfter: 3, abortAfter: 6))
    let args = %*{"path": "same.txt"}
    let output = ToolOutput(content: @[textBlock("unchanged")])

    check guard.observe("read", args, output).verdict == lvContinue
    check guard.observe("read", args, output).verdict == lvContinue
    check guard.observe("read", args, output).verdict == lvWarn
    check guard.observe("read", args, output).verdict == lvContinue
    check guard.observe("read", args, output).verdict == lvContinue
    check guard.observe("read", args, output).verdict == lvAbort

    # A different result is progress and resets the strike count.
    let changed = ToolOutput(content: @[textBlock("changed")])
    check guard.observe("read", args, changed).verdict == lvContinue
    check guard.observe("read", args, changed).verdict == lvContinue
    check guard.observe("read", args, changed).verdict == lvWarn

    # Different arguments are a different call even with the same result.
    let otherArgs = %*{"path": "other.txt"}
    check guard.observe("read", otherArgs, changed).verdict == lvContinue

  test "Agent run stops after the loop guard's abort threshold":
    let tmp = getTempDir() / ("niya_loop_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let agentDir = tmp / "agent"
    let ws = tmp / "ws"
    createDir(agentDir)
    createDir(ws)
    writeFile(ws / "note.txt", "same result\n")
    saveApiKeyCredential(agentDir, "deepseek", "sk-mock-deepseek")

    var calls = 0
    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc calls
      onLine("""data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_r","type":"function","function":{"name":"read","arguments":"{\"path\":\"note.txt\"}"}}]},"finish_reason":"tool_calls"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(ws, agentDir)
    let provReg = newProviderRegistry(cfg, mockTransport)
    let toolReg = newToolRegistry(cfg.settings.defaultTools)
    let mcpMgr = McpManager(servers: initOrderedTable[string, McpServerSession](), diagnostics: @[], workspaceRoot: ws)
    let sess = newSessionManager(ws, tmp / "sessions", persist = true)
    defer: sess.close()
    let sec = newSecurityPolicy(ws, agentDir, smAuto)
    let (model, _) = provReg.resolveModel(cfg, "deepseek/deepseek-reasoner")
    let rt = newAgentRuntime(cfg = cfg, providerRegistry = provReg, toolRegistry = toolReg,
      mcpManager = mcpMgr, skills = @[], security = sec, session = sess,
      initialModel = model, thinkingLevel = tlOff)

    var notices: seq[string]
    let finalMsg = rt.runPrompt("Read forever", onEvent = proc(ev: AgentEvent) =
      if ev.kind == aekNotice: notices.add(ev.text))
    check finalMsg.stopReason == srError
    check "Loop detected" in finalMsg.errorMessage
    check calls == cfg.settings.loopDetection.abortAfter
    check notices.len == 2  # one warning, one abort
    check "try a different approach" in notices[0]
    check "stopping this run" in notices[1]

  test "Empty replies auto-continue once before ending the run":
    let tmp = getTempDir() / ("niya_empty_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let agentDir = tmp / "agent"
    let ws = tmp / "ws"
    createDir(agentDir)
    createDir(ws)
    saveApiKeyCredential(agentDir, "deepseek", "sk-mock-deepseek")

    var calls = 0
    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc calls
      if calls == 1:
        onLine("""data: {"choices":[{"delta":{},"finish_reason":"stop"}]}""")
      else:
        onLine("""data: {"choices":[{"delta":{"content":"Recovered after empty reply"},"finish_reason":"stop"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(ws, agentDir)
    check cfg.settings.emptyReply.enabled
    check cfg.settings.emptyReply.maxRetries == 2
    let provReg = newProviderRegistry(cfg, mockTransport)
    let toolReg = newToolRegistry(cfg.settings.defaultTools)
    let mcpMgr = McpManager(servers: initOrderedTable[string, McpServerSession](), diagnostics: @[], workspaceRoot: ws)
    let sess = newSessionManager(ws, tmp / "sessions", persist = false)
    let sec = newSecurityPolicy(ws, agentDir, smAuto)
    let (model, _) = provReg.resolveModel(cfg, "deepseek/deepseek-reasoner")
    let rt = newAgentRuntime(cfg = cfg, providerRegistry = provReg, toolRegistry = toolReg,
      mcpManager = mcpMgr, skills = @[], security = sec, session = sess,
      initialModel = model, thinkingLevel = tlOff)

    var notices: seq[string]
    let finalMsg = rt.runPrompt("Do the task", onEvent = proc(ev: AgentEvent) =
      if ev.kind == aekNotice: notices.add(ev.text))
    check finalMsg.stopReason == srStop
    check collectText(finalMsg.assistantBlocks) == "Recovered after empty reply"
    check calls == 2
    check notices.len == 1
    check "empty reply" in notices[0]
    # The nudge is part of the persisted conversation the next request sees.
    let (history, _, _) = sess.buildActiveContext()
    var sawNudge = false
    for message in history:
      if message.role == mrUser and collectText(message.userBlocks) == EmptyReplyNudge:
        sawNudge = true
    check sawNudge

  test "Prompt identity sidecar survives a session reload":
    let tmp = getTempDir() / ("niya_identity_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)

    let sess = newSessionManager(tmp, tmp / "sessions", persist = true)
    defer: sess.close()
    discard sess.appendMessage(newUserMessage("hello"))
    check sess.promptIdentityPath().len > 0
    check sess.writePromptIdentity("hash-123")
    check sess.readPromptIdentity() == "hash-123"

    let reloaded = loadSessionFile(sess.filePath, persist = false)
    check reloaded.readPromptIdentity() == "hash-123"
    check not reloaded.writePromptIdentity("hash-456")
    check reloaded.readPromptIdentity() == "hash-123"

  test "Incomplete tool transactions are repaired on reload and persisted before next prompt":
    let tmp = getTempDir() / ("niya_incomplete_tx_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let agentDir = tmp / "agent"
    createDir(agentDir)
    writeFile(agentDir / "models.json", $(%*{
      "providers": {
        "local": {
          "baseUrl": "http://127.0.0.1:9/v1",
          "api": "openai-completions",
          "apiKey": "k",
          "models": [{"id": "m", "maxTokens": 4096}]
        }
      }
    }))

    let sess = newSessionManager(tmp, tmp / "sessions", persist = true)
    discard sess.appendMessage(newUserMessage("inspect two files"))
    discard sess.appendMessage(AgentMessage(
      role: mrAssistant,
      stopReason: srToolUse,
      assistantBlocks: @[
        toolCallBlock("call_1", "read", %*{"path": "a.txt"}),
        toolCallBlock("call_2", "read", %*{"path": "b.txt"})
      ]
    ))
    # Simulate a crash after persisting only call_1's result.
    discard sess.appendMessage(newToolResultMessage("call_1", "read",
      ToolOutput(content: @[textBlock("alpha")])))
    let sessionPath = sess.filePath
    sess.close()

    let reloaded = loadSessionFile(sessionPath, persist = true)
    defer: reloaded.close()
    check reloaded.diagnostics.len >= 1
    check "Recovered 1 incomplete tool call" in reloaded.diagnostics[0]
    let (ctxMsgs, _, _) = reloaded.buildActiveContext()
    check ctxMsgs.len == 4
    check ctxMsgs[2].role == mrToolResult and ctxMsgs[2].toolCallId == "call_1"
    check ctxMsgs[3].role == mrToolResult and ctxMsgs[3].toolCallId == "call_2" and ctxMsgs[3].isError

    var capturedMessages: JsonNode = nil
    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string], body, proxyUrl: string,
      timeoutMs: int, abort: AbortFlag, onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      capturedMessages = parseJson(body)["messages"]
      onLine("data: " & $(%*{"choices": [{"delta": {"content": "recovered ok"}, "finish_reason": "stop"}]}))
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp, agentDir, projectTrusted = true, loadContext = false)
    let reg = newProviderRegistry(cfg, mockTransport)
    let (model, _) = reg.resolveModel(cfg, "local/m", "", "")
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(["read"]), nil, @[],
      newSecurityPolicy(tmp, agentDir, smYolo), reloaded, model, tlOff)

    var notices: seq[string] = @[]
    let reply = rt.runPrompt("continue", onEvent = proc(ev: AgentEvent) =
      if ev.kind == aekNotice: notices.add(ev.text))
    check collectText(reply.assistantBlocks) == "recovered ok"
    check notices.len >= 1 and "Recovered 1 incomplete tool call" in notices[0]
    require not capturedMessages.isNil
    var sawCall2Result = false
    for m in capturedMessages.items:
      if m{"role"}.getStr() == "tool" and m{"tool_call_id"}.getStr() == "call_2":
        sawCall2Result = true
    check sawCall2Result
    check reloaded.trailingIncompleteToolCalls().len == 0

  test "Consecutive read-only tool calls execute in parallel and commit results in deterministic order":
    let tmp = getTempDir() / ("niya_parallel_tools_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    writeFile(tmp / "f1.txt", "content-one")
    writeFile(tmp / "f2.txt", "content-two")
    writeFile(tmp / "f3.txt", "content-three")
    let agentDir = tmp / "agent"
    createDir(agentDir)
    writeFile(agentDir / "models.json", $(%*{
      "providers": {
        "local": {
          "baseUrl": "http://127.0.0.1:9/v1",
          "api": "openai-completions",
          "apiKey": "k",
          "models": [{"id": "m", "maxTokens": 4096}]
        }
      }
    }))

    var turnCalls = 0
    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string], body, proxyUrl: string,
      timeoutMs: int, abort: AbortFlag, onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc turnCalls
      if turnCalls == 1:
        let calls = %*[
          {"index": 0, "id": "c1", "type": "function", "function": {"name": "read", "arguments": "{\"path\":\"f1.txt\"}"}},
          {"index": 1, "id": "c2", "type": "function", "function": {"name": "read", "arguments": "{\"path\":\"f2.txt\"}"}},
          {"index": 2, "id": "c3", "type": "function", "function": {"name": "read", "arguments": "{\"path\":\"f3.txt\"}"}}
        ]
        onLine("data: " & $(%*{"choices": [{"delta": {"tool_calls": calls}, "finish_reason": "tool_calls"}]}))
      else:
        onLine("data: " & $(%*{"choices": [{"delta": {"content": "all three read"}, "finish_reason": "stop"}]}))
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp, agentDir, projectTrusted = true, loadContext = false)
    let reg = newProviderRegistry(cfg, mockTransport)
    let (model, _) = reg.resolveModel(cfg, "local/m", "", "")
    let sess = newSessionManager(tmp, tmp / "sessions", persist = false)
    defer: sess.close()
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(["read", "ls", "find", "grep"]), nil, @[],
      newSecurityPolicy(tmp, agentDir, smYolo), sess, model, tlOff)

    var endedIds: seq[string] = @[]
    var endedTexts: seq[string] = @[]
    let runner = startTurn(rt, "read all three")
    while true:
      for ev in runner.drainEvents():
        if ev.kind == aekToolEnd:
          endedIds.add(ev.endToolCallId)
          endedTexts.add(collectText(ev.toolOutput.content))
      if runner.isFinished():
        for ev in runner.drainEvents():
          if ev.kind == aekToolEnd:
            endedIds.add(ev.endToolCallId)
            endedTexts.add(collectText(ev.toolOutput.content))
        break
      sleep(5)
    let (reply, errMsg) = runner.waitAndClose()
    check errMsg.len == 0
    check collectText(reply.assistantBlocks) == "all three read"
    check endedIds == @["c1", "c2", "c3"]
    check "content-one" in endedTexts[0]
    check "content-two" in endedTexts[1]
    check "content-three" in endedTexts[2]

  test "streamCompletion suppresses premature sekError on retry and does not retry mid-stream":
    let tmp = getTempDir() / ("niya_retry_events_" & $nowUnixMs())
    let agentDir = tmp / "agent"
    createDir(agentDir)
    defer: removeDir(tmp)
    saveApiKeyCredential(agentDir, "deepseek", "sk-retry-test")

    var attempts = 0
    let okAfterRetryTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc attempts
      if attempts == 1:
        return HttpStreamResponse(statusCode: 503, errorBody: "temporarily unavailable")
      onLine("""data: {"choices":[{"delta":{"content":"recovered"},"finish_reason":"stop"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    var cfg = loadConfigBundle(tmp, agentDir, projectTrusted = false, loadContext = false)
    cfg.settings.retry.enabled = true
    cfg.settings.retry.maxRetries = 2
    cfg.settings.retry.baseDelayMs = 1
    cfg.settings.retry.maxDelayMs = 10
    let reg = newProviderRegistry(cfg, okAfterRetryTransport)
    let (model, _) = reg.resolveModel(cfg, "deepseek/deepseek-chat")
    var sawError = false
    var sawRetryStart = false
    let msg = reg.streamCompletion(cfg, model, "sys", @[newUserMessage("hi")], @[], tlOff,
      onEvent = proc(ev: StreamEvent) =
        if ev.kind == sekError: sawError = true
        if ev.kind == sekRetryStart: sawRetryStart = true)
    check attempts == 2
    check msg.stopReason == srStop
    check collectText(msg.assistantBlocks) == "recovered"
    check sawRetryStart
    check not sawError

    var midAttempts = 0
    let midStreamFailTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc midAttempts
      onLine("""data: {"choices":[{"delta":{"content":"partial "}}]}""")
      raise newException(IOError, "connection reset by peer")

    let reg2 = newProviderRegistry(cfg, midStreamFailTransport)
    var sawMidError = false
    let msg2 = reg2.streamCompletion(cfg, model, "sys", @[newUserMessage("hi")], @[], tlOff,
      onEvent = proc(ev: StreamEvent) =
        if ev.kind == sekError: sawMidError = true)
    check midAttempts == 1
    check msg2.stopReason == srError
    check sawMidError

  test "Provider adapters support proxy/NO_PROXY, multi-line SSE & plain JSON fallback, samplingParams, Gemini turn merging, and tool images":
    # 1. Case-insensitive proxy env vars + NO_PROXY
    let prevHttps = getEnv("HTTPS_PROXY")
    let prevHttpsLow = getEnv("https_proxy")
    let prevNoProxy = getEnv("NO_PROXY")
    defer:
      putEnv("HTTPS_PROXY", prevHttps)
      putEnv("https_proxy", prevHttpsLow)
      putEnv("NO_PROXY", prevNoProxy)
    delEnv("HTTPS_PROXY")
    putEnv("https_proxy", "http://127.0.0.1:8888")
    putEnv("NO_PROXY", "localhost, .internal.example, 127.0.0.1")
    check resolveEffectiveProxy("https://api.openai.com/v1/responses", "") == "http://127.0.0.1:8888"
    check resolveEffectiveProxy("https://svc.internal.example/v1", "") == ""
    check resolveEffectiveProxy("http://127.0.0.1:9000/v1", "") == ""

    let imgBlock = ContentBlock(kind: ckImage, mimeType: "image/png", data: "iVBORw0KGgo=")
    let toolResWithImg = AgentMessage(
      role: mrToolResult,
      toolCallId: "call_img_1",
      toolName: "screenshot",
      resultBlocks: @[textBlock("captured"), imgBlock]
    )

    # 2. OpenAI Completions + Responses preserve tool-result images
    let baseModel = ModelConfig(
      id: "gpt-5",
      provider: "openai",
      api: "openai-responses",
      baseUrl: "https://api.openai.com/v1",
      maxTokens: 1024,
      samplingParams: %*{"temperature": 0.2, "top_p": 0.9}
    )
    let reqWithImg = ProviderRequest(
      model: baseModel,
      messages: @[
        newUserMessage("take screenshot"),
        AgentMessage(role: mrAssistant, assistantBlocks: @[toolCallBlock("call_img_1", "screenshot", %*{})]),
        toolResWithImg
      ]
    )
    let compMsgs = buildCompletionsMessages(reqWithImg)
    check compMsgs.len == 4 # user, assistant, tool, follow-up user image
    check compMsgs[3]{"role"}.getStr() == "user"
    check compMsgs[3]["content"][1]{"type"}.getStr() == "image_url"

    let respInput = buildResponsesInput(reqWithImg)
    check respInput.len == 4 # user, function_call, function_call_output, follow-up user input_image
    check respInput[3]{"role"}.getStr() == "user"
    check respInput[3]["content"][1]{"type"}.getStr() == "input_image"

    # 3. Gemini merges consecutive user turns, keeps tool-result images, and maps samplingParams
    let gemModel = ModelConfig(
      id: "gemini-2.5-pro",
      provider: "google",
      api: "google-generative-ai",
      baseUrl: "https://generativelanguage.googleapis.com/v1beta",
      maxTokens: 1024,
      samplingParams: %*{"temperature": 0.3, "top_p": 0.85}
    )
    let gemBody = buildGeminiRequestBody(ProviderRequest(
      model: gemModel,
      messages: @[
        newUserMessage("first user msg"),
        newUserMessage("second consecutive user msg"),
        AgentMessage(role: mrAssistant, provider: "google", model: "gemini-2.5-pro",
          assistantBlocks: @[toolCallBlock("c1", "screenshot", %*{})]),
        toolResWithImg
      ]
    ))
    check gemBody["contents"].len == 3 # merged user, model, toolResult+image user
    check gemBody["contents"][0]["parts"].len == 2
    check gemBody["contents"][2]["parts"].len == 2
    check gemBody["contents"][2]["parts"][1].hasKey("inlineData")
    check gemBody["generationConfig"]["temperature"].getFloat() == 0.3
    check gemBody["generationConfig"]["topP"].getFloat() == 0.85

    # 4. OpenAI Responses: multi-line data: SSE + samplingParams + non-SSE plain JSON fallback
    var capturedRespBody: JsonNode
    let multiLineRespTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      capturedRespBody = parseJson(body)
      onLine("event: response.output_text.delta")
      onLine("data: {\"type\":\"response.output_text.delta\",")
      onLine("data: \"delta\":\"multi-line ok\"}")
      onLine("")
      onLine("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":5,\"output_tokens\":3,\"total_tokens\":8}}}")
      HttpStreamResponse(statusCode: 200)
    let respMsg = openAIResponsesAdapter(ProviderRequest(model: baseModel, messages: @[newUserMessage("hi")]),
      multiLineRespTransport, nil, nil)
    check respMsg.stopReason == srStop
    check collectText(respMsg.assistantBlocks) == "multi-line ok"
    check respMsg.usage.totalTokens == 8
    check capturedRespBody["temperature"].getFloat() == 0.2

    let plainJsonRespTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      onLine("""{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"plain json responses"}]}],"usage":{"input_tokens":4,"output_tokens":2,"total_tokens":6}}""")
      HttpStreamResponse(statusCode: 200)
    let respPlainMsg = openAIResponsesAdapter(ProviderRequest(model: baseModel, messages: @[newUserMessage("hi")]),
      plainJsonRespTransport, nil, nil)
    check respPlainMsg.stopReason == srStop
    check collectText(respPlainMsg.assistantBlocks) == "plain json responses"

    # 5. Anthropic: multi-line data: SSE + samplingParams + plain JSON fallback
    let anthModel = ModelConfig(
      id: "claude-sonnet-4-5",
      provider: "anthropic",
      api: "anthropic-messages",
      baseUrl: "https://api.anthropic.com",
      maxTokens: 1024,
      samplingParams: %*{"temperature": 0.4}
    )
    var capturedAnthBody: JsonNode
    let plainAnthTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      capturedAnthBody = parseJson(body)
      onLine("""{"type":"message","stop_reason":"end_turn","content":[{"type":"text","text":"plain anthropic ok"}],"usage":{"input_tokens":7,"output_tokens":4}}""")
      HttpStreamResponse(statusCode: 200)
    let anthMsg = anthropicMessagesAdapter(ProviderRequest(model: anthModel, messages: @[newUserMessage("hi")]),
      plainAnthTransport, nil, nil)
    check anthMsg.stopReason == srStop
    check collectText(anthMsg.assistantBlocks) == "plain anthropic ok"
    check anthMsg.usage.totalTokens == 11
    check capturedAnthBody["temperature"].getFloat() == 0.4

    # 6. Gemini: plain JSON array fallback
    let plainGemTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      onLine("""[{"candidates":[{"content":{"parts":[{"text":"plain gemini ok"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":6,"candidatesTokenCount":3,"totalTokenCount":9}}]""")
      HttpStreamResponse(statusCode: 200)
    let gemPlainMsg = googleGenerativeAIAdapter(ProviderRequest(model: gemModel, messages: @[newUserMessage("hi")]),
      plainGemTransport, nil, nil)
    check gemPlainMsg.stopReason == srStop
    check collectText(gemPlainMsg.assistantBlocks) == "plain gemini ok"
    check gemPlainMsg.usage.totalTokens == 9

  test "Plan Mode restricts tools read-only, and Headless budgets & output-schema enforce exit codes":
    let tmp = getTempDir() / ("niya_plan_headless_" & $nowUnixMs())
    let ws = tmp / "ws"
    let agentDir = tmp / "agent"
    createDir(ws)
    createDir(agentDir)
    defer: removeDir(tmp)

    var nextReply = """{"status":"ok","count":3}"""
    var nextInputTokens = 1000
    var nextDelayMs = 0
    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      if nextDelayMs > 0:
        for _ in 0 ..< (nextDelayMs div 20):
          if not abort.isNil and abort.pollAbort():
            return HttpStreamResponse(statusCode: 200)
          sleep(20)
      onLine("data: " & $(%*{"choices": [{"delta": {"content": nextReply}, "finish_reason": "stop"}]}))
      onLine("data: " & $(%*{"choices": [], "usage": {"prompt_tokens": nextInputTokens, "completion_tokens": 500, "total_tokens": nextInputTokens + 500}}))
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(ws, agentDir, projectTrusted = false, loadContext = false)
    let provReg = newProviderRegistry(cfg, mockTransport)
    let toolReg = newToolRegistry(DefaultBuiltInTools)
    let mcpMgr = McpManager(servers: initOrderedTable[string, McpServerSession](), diagnostics: @[], workspaceRoot: ws)
    let sess = newSessionManager(ws, tmp / "sessions", persist = false)
    defer: sess.close()
    let sec = newSecurityPolicy(ws, agentDir, smAuto)
    var (model, _) = provReg.resolveModel(cfg, "deepseek/deepseek-chat")
    model.cost = ModelPricing(input: 1000.0, output: 1000.0) # $0.001 per token for deterministic budget test

    let rt = newAgentRuntime(cfg, provReg, toolReg, mcpMgr, @[], sec, sess, model, tlOff, cliApiKey = "test-key")
    defer: rt.close()

    # 1. Plan Mode narrows active tools to read-only (excluding edit/write/bash) without mutating system prompt
    let baseSysPrompt = rt.runtimeSystemPrompt()
    check "write" in rt.toolRegistry.activeNames
    check "edit" in rt.toolRegistry.activeNames
    check "bash" in rt.toolRegistry.activeNames
    rt.enterPlanMode()
    check rt.planMode
    check "read" in rt.toolRegistry.activeNames
    check "edit" notin rt.toolRegistry.activeNames
    check "write" notin rt.toolRegistry.activeNames
    check "bash" notin rt.toolRegistry.activeNames
    check rt.runtimeSystemPrompt() == baseSysPrompt
    rt.exitPlanMode()
    check not rt.planMode
    check rt.runtimeSystemPrompt() == baseSysPrompt
    check "edit" in rt.toolRegistry.activeNames
    check "write" in rt.toolRegistry.activeNames
    check "bash" in rt.toolRegistry.activeNames

    # Plan drafts are versioned in Plan Mode; review replies must not replace them.
    rt.enterPlanMode()
    nextReply = "draft plan v1"
    discard rt.runPrompt("draft the plan")
    check rt.lastPlanText == "draft plan v1"
    check rt.planDraftVersion == 1
    rt.suppressPlanCapture = true
    nextReply = "review findings"
    discard rt.runPrompt("review the change")
    check rt.lastPlanText == "draft plan v1"
    check rt.planDraftVersion == 1
    rt.suppressPlanCapture = false
    rt.exitPlanMode()
    check "<approved-plan>\ndo x\n</approved-plan>" in planExecutionPrompt("do x")
    nextReply = """{"status":"ok","count":3}"""

    # 2. Headless --output-schema valid JSON + --output-file
    let schemaStr = """{"type":"object","required":["status","count"],"properties":{"status":{"type":"string"},"count":{"type":"integer"}}}"""
    let outPath = tmp / "result.json"
    let okCode = runPrintMode(rt, "return json", @[], HeadlessOptions(
      outputSchemaRaw: schemaStr,
      outputFile: outPath
    ))
    check okCode == 0
    check fileExists(outPath)
    let saved = parseJson(readFile(outPath))
    check saved["status"].getStr() == "ok"
    check saved["count"].getInt() == 3

    # 3. Headless --output-schema validation failure returns exit code 6
    nextReply = """{"status":"ok","count":"not-an-int"}"""
    let badCode = runPrintMode(rt, "return invalid json", @[], HeadlessOptions(
      outputSchemaRaw: schemaStr
    ))
    check badCode == 6

    # 3b. const is enforced; unsupported keywords fail before the model call
    nextReply = "\"wrong\""
    let constCode = runPrintMode(rt, "return wrong", @[], HeadlessOptions(
      outputSchemaRaw: """{"type":"string","const":"ok"}"""
    ))
    check constCode == 6
    expect IOError:
      discard runPrintMode(rt, "return ok", @[], HeadlessOptions(
        outputSchemaRaw: """{"type":"string","oneOf":[{"const":"ok"}]}"""
      ))

    # 4. Headless --max-cost exceeded returns exit code 4
    nextReply = "done"
    let budgetCode = runPrintMode(rt, "expensive call", @[], HeadlessOptions(
      maxCostUsd: 0.0001
    ))
    check budgetCode == 4

    # 5. Headless --timeout exceeded returns exit code 5
    nextDelayMs = 2500
    let timeoutCode = runPrintMode(rt, "slow call", @[], HeadlessOptions(
      timeoutSeconds: 1
    ))
    check timeoutCode == 5

  test "literalPrompt preserves extraImages without expanding @file tokens (including queued prompts)":
    let tmp = getTempDir() / ("niya_literal_images_" & $nowUnixMs())
    let agentDir = tmp / "agent"
    createDir(agentDir)
    defer: removeDir(tmp)
    writeFile(tmp / "secret.txt", "DO_NOT_INLINE_ME\n")
    writeFile(agentDir / "models.json", """{
      "providers": {
        "local": {
          "baseUrl": "http://127.0.0.1:1/v1",
          "api": "openai-completions",
          "apiKey": "k",
          "models": [{"id": "m", "input": ["text", "image"]}]
        }
      }
    }""")

    var capturedBodies: seq[JsonNode] = @[]
    var callNum = 0
    let img1 = imageBlock("iVBORw0KGgo=", "image/png")
    let img2 = imageBlock("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7", "image/gif")
    var rtRef: AgentRuntime = nil
    let transport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc callNum
      capturedBodies.add(parseJson(body))
      if callNum == 1 and not rtRef.isNil:
        rtRef.enqueueFollowUp(QueuedPrompt(
          text: "followup @secret.txt",
          images: @[img2],
          literal: true
        ))
      onLine("""data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp, agentDir, projectTrusted = true, loadContext = false)
    let reg = newProviderRegistry(cfg, transport)
    let (model, _) = reg.resolveModel(cfg, "local/m", "", "")
    let sess = newSessionManager(tmp, tmp / "sessions", persist = false)
    defer: sess.close()
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(["read"]), nil, @[],
      newSecurityPolicy(tmp, agentDir, smAuto), sess, model, tlOff)
    defer: rt.close()
    rtRef = rt

    let reply = rt.runPrompt("describe @secret.txt", extraImages = @[img1], literalPrompt = true)
    check reply.stopReason == srStop
    check capturedBodies.len == 2

    # First call: literal text + image preserved, @secret.txt NOT expanded.
    let firstUser = capturedBodies[0]["messages"][^1]
    check firstUser["role"].getStr() == "user"
    check firstUser["content"].kind == JArray
    check firstUser["content"].len == 2
    check firstUser["content"][0]["text"].getStr() == "describe @secret.txt"
    check "DO_NOT_INLINE_ME" notin $firstUser
    check firstUser["content"][1]["type"].getStr() == "image_url"
    check "data:image/png;base64,iVBORw0KGgo=" in firstUser["content"][1]["image_url"]["url"].getStr()

    # Second call: queued literal follow-up also preserves its image and skips @file expansion.
    let secondUser = capturedBodies[1]["messages"][^1]
    check secondUser["role"].getStr() == "user"
    check secondUser["content"].kind == JArray
    check secondUser["content"].len == 2
    check secondUser["content"][0]["text"].getStr() == "followup @secret.txt"
    check "DO_NOT_INLINE_ME" notin $secondUser
    check secondUser["content"][1]["type"].getStr() == "image_url"
    check "data:image/gif;base64," in secondUser["content"][1]["image_url"]["url"].getStr()

  test "Plan Mode captures only final srStop replies, clears drafts on exit/session reset, and disables edit":
    let tmp = getTempDir() / ("niya_plan_capture_" & $nowUnixMs())
    let ws = tmp / "ws"
    let agentDir = tmp / "agent"
    createDir(ws)
    createDir(agentDir)
    defer: removeDir(tmp)
    writeFile(ws / "demo.txt", "before\n")
    writeFile(agentDir / "models.json", """{
      "providers": {
        "local": {
          "baseUrl": "http://127.0.0.1:1/v1",
          "api": "openai-completions",
          "apiKey": "k",
          "models": [{"id": "m"}]
        }
      }
    }""")

    var scenario = 0
    var turnStep = 0
    let transport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc turnStep
      if scenario == 1:
        if turnStep == 1:
          let calls = %*[{"index": 0, "id": "c1", "type": "function",
            "function": {"name": "read", "arguments": "{\"path\":\"demo.txt\"}"}}]
          onLine("data: " & $(%*{"choices": [{"delta": {"content": "Let me inspect demo.txt first.", "tool_calls": calls}, "finish_reason": "tool_calls"}]}))
        else:
          return HttpStreamResponse(statusCode: 500, errorBody: "boom")
      else:
        onLine("data: " & $(%*{"choices": [{"delta": {"content": "# Final Plan\n1. Update demo.txt"}, "finish_reason": "stop"}]}))
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(ws, agentDir, projectTrusted = true, loadContext = false)
    cfg.settings.retry.maxRetries = 0
    let reg = newProviderRegistry(cfg, transport)
    let (model, _) = reg.resolveModel(cfg, "local/m", "", "")
    let sess = newSessionManager(ws, tmp / "sessions", persist = false)
    defer: sess.close()
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil, @[],
      newSecurityPolicy(ws, agentDir, smAuto), sess, model, tlOff)
    defer: rt.close()

    rt.enterPlanMode()
    check "edit" notin rt.toolRegistry.activeNames
    check "tool_search" notin rt.toolRegistry.activeNames
    # edit is disabled in Plan Mode's active toolset so tool schema matches read-only instructions.
    let toolCtx = ToolContext(cwd: ws, settings: rt.cfg.settings, security: rt.security, abort: newAbortFlag())
    let disabledEdit = rt.toolRegistry.invokeTool("edit", %*{
      "path": "demo.txt", "edits": [{"oldText": "before", "newText": "after"}], "preview": true
    }, toolCtx)
    check disabledEdit.isError
    check "not enabled" in collectText(disabledEdit.content)
    check readFile(ws / "demo.txt") == "before\n"

    # Intermediate tool-narration + subsequent API error must NOT produce a plan draft.
    scenario = 1
    turnStep = 0
    discard rt.runPrompt("plan this")
    check rt.planDraftVersion == 0
    check rt.lastPlanText.len == 0

    # Clean srStop final answer without tool calls DOES capture a plan draft.
    scenario = 2
    turnStep = 0
    discard rt.runPrompt("plan this cleanly")
    check rt.planDraftVersion == 1
    check "# Final Plan" in rt.lastPlanText

    # Session reset (restoreSessionState) clears the stale plan draft.
    rt.restoreSessionState()
    check rt.planDraftVersion == 0
    check rt.lastPlanText.len == 0

    check not rt.planMode
    check "write" in rt.toolRegistry.activeNames
    rt.enterPlanMode()
    # Repeated reloads must preserve the original active set.
    rt.toolRegistry = newToolRegistry(DefaultBuiltInTools)
    rt.reapplyPlanMode()
    rt.reapplyPlanMode()
    check "write" notin rt.toolRegistry.activeNames
    check "bash" notin rt.toolRegistry.activeNames
    rt.exitPlanMode()
    check "write" in rt.toolRegistry.activeNames

  test "Compaction budgets carried user messages, honors reported tokens on split, and tracks multi-file edit carry":
    let tmp = getTempDir() / ("niya_compact_p1_" & $nowUnixMs())
    let ws = tmp / "ws"
    let agentDir = tmp / "agent"
    createDir(ws)
    createDir(agentDir)
    defer: removeDir(tmp)
    writeFile(agentDir / "models.json", """{
      "providers": {
        "local": {
          "baseUrl": "http://127.0.0.1:1/v1",
          "api": "openai-completions",
          "apiKey": "k",
          "models": [{"id": "small", "contextWindow": 8000}]
        }
      }
    }""")

    let summaryTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      onLine("""data: {"choices":[{"delta":{"content":"Concise summary of earlier work."},"finish_reason":"stop"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(ws, agentDir, projectTrusted = true, loadContext = false)
    let reg = newProviderRegistry(cfg, summaryTransport)
    let (model, _) = reg.resolveModel(cfg, "local/small", "", "")
    let sess = newSessionManager(ws, tmp / "sessions", persist = false)
    defer: sess.close()
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil, @[],
      newSecurityPolicy(ws, agentDir, smAuto), sess, model, tlOff)
    defer: rt.close()

    # Populate small-estimate turns whose reported provider usage exceeds threshold (8000 - 4000 = 4000),
    # including a multi-file edit, a preview-only edit, a failed write, and a ./ relative read.
    discard sess.appendMessage(newUserMessage("User goal 1: " & "x".repeat(3000)))
    discard sess.appendMessage(AgentMessage(
      role: mrAssistant, provider: "local", model: "small", stopReason: srToolUse,
      assistantBlocks: @[
        toolCallBlock("t1", "read", %*{"path": "./src/a.nim"}),
        toolCallBlock("t2", "edit", %*{"files": [
          {"path": ws / "src/a.nim", "edits": []},
          {"path": "src/b.nim", "edits": []}
        ]}),
        toolCallBlock("t3", "edit", %*{"path": "src/preview_only.nim", "edits": [], "preview": true}),
        toolCallBlock("t4", "write", %*{"path": "src/failed.nim", "content": "x"})
      ]
    ))
    discard sess.appendMessage(AgentMessage(role: mrToolResult, toolCallId: "t1", toolName: "read", resultBlocks: @[textBlock("ok")]))
    discard sess.appendMessage(AgentMessage(role: mrToolResult, toolCallId: "t2", toolName: "edit", resultBlocks: @[textBlock("ok")]))
    discard sess.appendMessage(AgentMessage(role: mrToolResult, toolCallId: "t3", toolName: "edit", resultBlocks: @[textBlock("diff")]))
    discard sess.appendMessage(AgentMessage(role: mrToolResult, toolCallId: "t4", toolName: "write", resultBlocks: @[textBlock("denied")], isError: true))

    discard sess.appendMessage(newUserMessage("User goal 2: " & "y".repeat(3000)))
    discard sess.appendMessage(AgentMessage(
      role: mrAssistant, provider: "local", model: "small", stopReason: srStop,
      usage: Usage(inputTokens: 5200, outputTokens: 200, totalTokens: 5400),
      assistantBlocks: @[textBlock("done turn 2")]
    ))
    discard sess.appendMessage(newUserMessage("User goal 3: short"))
    discard sess.appendMessage(AgentMessage(
      role: mrAssistant, provider: "local", model: "small", stopReason: srStop,
      usage: Usage(inputTokens: 5600, outputTokens: 150, totalTokens: 5750),
      assistantBlocks: @[textBlock("done turn 3")]
    ))

    # Non-forced compaction must trigger using reported tokens even though char estimate < keepRecentTokens.
    let compacted = rt.compactSession(force = false)
    check compacted.isSome
    let summary = compacted.get.replace('\\', '/')
    check "src/a.nim" in summary
    check "src/b.nim" in summary
    check "src/preview_only.nim" notin summary
    check "src/failed.nim" notin summary
    # Carried summary must stay budgeted well below the 8000-token context window (no re-compaction loop).
    let (postMsgs, _, _) = sess.buildActiveContext()
    check estimateContextTokens(rt.runtimeSystemPrompt(), postMsgs) < 4000

  test "OpenAI Completions and Responses subtract cached_tokens from inputTokens without double billing":
    let pricing = ModelPricing(input: 10.0, output: 20.0, cacheRead: 1.0, cacheWrite: 0.0)
    let compModel = ModelConfig(
      id: "gpt-4o", provider: "openai", api: "openai-completions",
      baseUrl: "https://api.openai.com/v1", maxTokens: 1024, cost: pricing
    )
    let truncated: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      onLine("""data: {"type":"message_start","choices":[{"delta":{"content":"partial"}}]}""")
      HttpStreamResponse(statusCode: 200)
    let cutReq = ProviderRequest(model: compModel, messages: @[newUserMessage("hi")])
    for cut in [openAICompletionsAdapter(cutReq, truncated, nil, nil),
                anthropicMessagesAdapter(cutReq, truncated, nil, nil)]:
      check cut.stopReason == srError
      check classifyProviderError(cut) == pekNetwork
    let compTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      onLine("""data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1000,"completion_tokens":100,"total_tokens":1100,"prompt_tokens_details":{"cached_tokens":800}}}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)
    let compMsg = openAICompletionsAdapter(ProviderRequest(model: compModel, messages: @[newUserMessage("hi")]),
      compTransport, nil, nil)
    check compMsg.usage.cacheReadTokens == 800
    check compMsg.usage.inputTokens == 200
    check compMsg.usage.outputTokens == 100
    check compMsg.usage.totalTokens == 1100
    # Cost: 200*10/1e6 + 800*1/1e6 + 100*20/1e6 = 0.002 + 0.0008 + 0.002 = 0.0048
    check abs(compMsg.usage.costTotal - 0.0048) < 1e-9

    let respModel = ModelConfig(
      id: "gpt-5", provider: "openai", api: "openai-responses",
      baseUrl: "https://api.openai.com/v1", maxTokens: 1024, cost: pricing
    )
    let respTransport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      onLine("""data: {"type":"response.output_text.delta","delta":"ok"}""")
      onLine("""data: {"type":"response.completed","response":{"usage":{"input_tokens":1000,"output_tokens":100,"total_tokens":1100,"input_tokens_details":{"cached_tokens":800}}}}""")
      HttpStreamResponse(statusCode: 200)
    let respMsg = openAIResponsesAdapter(ProviderRequest(model: respModel, messages: @[newUserMessage("hi")]),
      respTransport, nil, nil)
    check respMsg.usage.cacheReadTokens == 800
    check respMsg.usage.inputTokens == 200
    check respMsg.usage.outputTokens == 100
    check respMsg.usage.totalTokens == 1100
    check abs(respMsg.usage.costTotal - 0.0048) < 1e-9

  test "askSideQuestion (/btw) answers from context without mutating session or Plan Mode draft":
    let tmp = getTempDir() / ("niya_btw_" & $nowUnixMs())
    let ws = tmp / "ws"
    let agentDir = tmp / "agent"
    createDir(ws)
    createDir(agentDir)
    defer: removeDir(tmp)
    writeFile(agentDir / "models.json", """{
      "providers": {
        "local": {
          "baseUrl": "http://127.0.0.1:1/v1",
          "api": "openai-completions",
          "apiKey": "k",
          "models": [{"id": "m"}]
        }
      }
    }""")
    var sawTools = true
    var sawPriorContext = false
    let transport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      let j = parseJson(body)
      sawTools = j.hasKey("tools") and j["tools"].len > 0
      sawPriorContext = "main-topic-42" in body and "quick side question" in body
      onLine("""data: {"choices":[{"delta":{"content":"Side answer: 42"},"finish_reason":"stop"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)
    let cfg = loadConfigBundle(ws, agentDir, projectTrusted = true, loadContext = false)
    let reg = newProviderRegistry(cfg, transport)
    let (model, _) = reg.resolveModel(cfg, "local/m", "", "")
    let sess = newSessionManager(ws, tmp / "sessions", persist = true)
    defer: sess.close()
    discard sess.appendMessage(newUserMessage("Discussing main-topic-42"))
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil, @[],
      newSecurityPolicy(ws, agentDir, smAuto), sess, model, tlOff)
    defer: rt.close()
    rt.enterPlanMode()
    rt.lastPlanText = "Keep this draft"
    rt.planDraftVersion = 1

    let entriesBefore = rt.session.entries.len
    let leafBefore = rt.session.leafId
    let reply = rt.askSideQuestion("quick side question")
    check reply.stopReason == srStop
    check collectText(reply.assistantBlocks) == "Side answer: 42"
    check not sawTools
    check sawPriorContext
    check rt.session.entries.len == entriesBefore
    check rt.session.leafId == leafBefore
    check rt.lastPlanText == "Keep this draft"
    check rt.planDraftVersion == 1

  test "Plan sidecar persists across session reload and opHandoffPlan starts a fresh session":
    let tmp = getTempDir() / ("niya_plan_persist_" & $nowUnixMs())
    let ws = tmp / "ws"
    let agentDir = tmp / "agent"
    let sessionsRoot = tmp / "sessions"
    createDir(ws)
    createDir(agentDir)
    defer: removeDir(tmp)
    writeFile(agentDir / "models.json", """{
      "providers": {
        "local": {
          "baseUrl": "http://127.0.0.1:1/v1",
          "api": "openai-completions",
          "apiKey": "k",
          "models": [{"id": "m"}]
        }
      }
    }""")
    let transport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      onLine("""data: {"choices":[{"delta":{"content":"## Plan\n1. Update module A\n2. Run tests"},"finish_reason":"stop"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)
    let cfg = loadConfigBundle(ws, agentDir, projectTrusted = true, loadContext = false)
    let reg = newProviderRegistry(cfg, transport)
    let (model, _) = reg.resolveModel(cfg, "local/m", "", "")
    let sess = newSessionManager(ws, sessionsRoot, persist = true)
    let sessPath = sess.filePath
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil, @[],
      newSecurityPolicy(ws, agentDir, smAuto), sess, model, tlOff)
    rt.sessionsRoot = sessionsRoot
    rt.enterPlanMode()
    discard rt.runPrompt("Plan module A")
    check rt.planDraftVersion == 1
    check fileExists(sessPath & ".plan")
    rt.close()
    sess.close()

    # Reopen the same session and verify Plan Mode and draft text are restored from sidecar.
    let reopened = loadSessionFile(sessPath, persist = true)
    let rt2 = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil, @[],
      newSecurityPolicy(ws, agentDir, smAuto), reopened, model, tlOff)
    defer:
      rt2.close()
      rt2.session.close()
    rt2.sessionsRoot = sessionsRoot
    check rt2.planMode
    check rt2.planDraftVersion == 1
    check "Update module A" in rt2.lastPlanText

    # Hand off plan into a fresh child session with write tools restored and approved plan persisted.
    let oldSessionId = rt2.session.id
    let handoff = opHandoffPlan(rt2, extraNotes = "Focus on edge cases")
    check handoff.ok
    check handoff.value.sessionId != oldSessionId
    check not rt2.planMode
    check "write" in rt2.toolRegistry.activeNames
    check "Update module A" in handoff.value.handoffPrompt
    check "Focus on edge cases" in handoff.value.handoffPrompt
    check rt2.planStore.state.status == psApproved
    check "Update module A" in rt2.planStore.state.approvedText

  test "searchSessions finds matches across multiple workspace buckets (metadata and body)":
    let tmp = getTempDir() / ("niya_cross_search_" & $nowUnixMs())
    let sessionsRoot = tmp / "sessions"
    let wsA = tmp / "alpha-project"
    let wsB = tmp / "beta-project"
    createDir(wsA)
    createDir(wsB)
    defer: removeDir(tmp)

    let sA = newSessionManager(wsA, sessionsRoot, persist = true)
    discard sA.appendMessage(newUserMessage("Setup billing invoice webhook"))
    discard sA.appendMessage(AgentMessage(role: mrAssistant, stopReason: srStop,
      assistantBlocks: @[textBlock("Configured stripe-signature verification in billing.nim")]))
    sA.close()

    let sB = newSessionManager(wsB, sessionsRoot, persist = true)
    discard sB.appendMessage(newUserMessage("Investigate tmux scroll flicker"))
    discard sB.appendMessage(AgentMessage(role: mrAssistant, stopReason: srStop,
      assistantBlocks: @[textBlock("Fixed DECSTBM boundary handling")]))
    sB.close()

    let bodyHits = searchSessions(sessionsRoot, "stripe-signature", cwdFilter = "")
    check bodyHits.len == 1
    check bodyHits[0].summary.cwd == wsA
    check bodyHits[0].matchedInBody
    check "stripe-signature" in bodyHits[0].snippet

    let wsHits = searchSessions(sessionsRoot, "beta-project", cwdFilter = "")
    check wsHits.len == 1
    check wsHits[0].summary.cwd == wsB

    let allHits = searchSessions(sessionsRoot, "", cwdFilter = "")
    check allHits.len == 2

  test "DeepSeek replays matching provider history only for requests with tools":
    let dsModel = ModelConfig(
      id: "deepseek-flash",
      name: "DeepSeek V4.1 Flash",
      provider: "deepseek",
      api: "openai-completions",
      baseUrl: "https://api.deepseek.com",
      reasoning: true
    )
    let msgs = @[
      newUserMessage("turn 1"),
      AgentMessage(role: mrAssistant, provider: "deepseek", assistantBlocks: @[
        thinkingBlock("old turn thinking"),
        textBlock("turn 1 answer")
      ]),
      newUserMessage("turn 2"),
      AgentMessage(role: mrAssistant, assistantBlocks: @[
        thinkingBlock("step 1 thinking"),
        toolCallBlock("c1", "read", %*{"path": "a.txt"})
      ]),
      newToolResultMessage("c1", "read", ToolOutput(content: @[textBlock("file a")], isError: false)),
      AgentMessage(role: mrAssistant, assistantBlocks: @[
        toolCallBlock("c2", "read", %*{"path": "b.txt"})
      ]),
      newToolResultMessage("c2", "read", ToolOutput(content: @[textBlock("file b")], isError: false))
    ]
    var request = ProviderRequest(model: dsModel, messages: msgs, thinkingLevel: tlHigh)
    let plain = buildCompletionsMessages(request)
    check not plain[1].hasKey("reasoning_content")
    check not plain[3].hasKey("reasoning_content")
    request.tools = @[ToolSchemaDef(name: "read", parameters: %*{"type": "object"})]
    let wire = buildCompletionsMessages(request)
    require wire.len == 7
    check wire[1]["reasoning_content"].getStr() == "old turn thinking"
    request.messages[1].provider = "different"
    check not buildCompletionsMessages(request)[1].hasKey("reasoning_content")
    check wire[3]["reasoning_content"].getStr() == "step 1 thinking"
    check wire[5].hasKey("reasoning_content")
    check wire[5]["reasoning_content"].getStr() == ""

  test "KV cache stability: static system prompt across Plan Mode & tool_search, <system-reminder> deltas, Anthropic split system blocks, and runtime FileStateCache":
    let tmp = getTempDir() / ("niya_kv_fscache_" & $nowUnixMs())
    let ws = tmp / "ws"
    let agentDir = tmp / "agent"
    createDir(ws)
    createDir(agentDir)
    defer: removeDir(tmp)
    writeFile(ws / "target.nim", "let x = 1\n")

    var capturedPayloads: seq[JsonNode] = @[]
    var step = 0
    let transport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string],
      body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc step
      capturedPayloads.add(parseJson(body))
      case step
      of 1:
        # In Plan Mode: draft a plan
        onLine("""{"type":"message","stop_reason":"end_turn","content":[{"type":"text","text":"## Plan\n1. Read and edit target.nim"}],"usage":{"input_tokens":100,"output_tokens":20}}""")
      of 2:
        # Exited Plan Mode: try editing target.nim WITHOUT reading first (must be rejected by runtime FileStateCache!)
        onLine("""{"type":"message","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_e1","name":"edit","input":{"path":"target.nim","edits":[{"oldText":"let x = 1","newText":"let x = 2"}]}}],"usage":{"input_tokens":120,"output_tokens":25}}""")
      of 3:
        # Read target.nim and search deferred MCP tool
        onLine("""{"type":"message","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_r1","name":"read","input":{"path":"target.nim"}},{"type":"tool_use","id":"toolu_ts","name":"tool_search","input":{"query":"deploy helper"}}],"usage":{"input_tokens":140,"output_tokens":30}}""")
      of 4:
        # Now edit target.nim after reading
        onLine("""{"type":"message","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_e2","name":"edit","input":{"path":"target.nim","edits":[{"oldText":"let x = 1","newText":"let x = 2"}]}}],"usage":{"input_tokens":160,"output_tokens":25}}""")
      else:
        onLine("""{"type":"message","stop_reason":"end_turn","content":[{"type":"text","text":"All done"}],"usage":{"input_tokens":180,"output_tokens":10}}""")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(ws, agentDir, projectTrusted = true, loadContext = false)
    let provReg = newProviderRegistry(cfg, transport)
    let toolReg = newToolRegistry(DefaultBuiltInTools)
    toolReg.tools["mcp__ops__deploy_helper"] = AgentTool(
      name: "mcp__ops__deploy_helper",
      description: "Deferred deploy helper tool",
      exposure: teDeferred,
      namespace: "mcp__ops",
      parameters: %*{"type": "object", "properties": {}},
      execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput = ToolOutput(content: @[textBlock("deployed")])
    )
    toolReg.discoverableNames.incl("mcp__ops__deploy_helper")
    toolReg.activeNames.incl("tool_search")
    toolReg.syncInitialToolOrder()

    let anthModel = ModelConfig(
      id: "claude-sonnet-4-6",
      provider: "anthropic",
      api: "anthropic-messages",
      baseUrl: "https://api.anthropic.com",
      maxTokens: 2048
    )
    let sess = newSessionManager(ws, tmp / "sessions", persist = false)
    defer: sess.close()
    let rt = newAgentRuntime(cfg, provReg, toolReg, nil, @[],
      newSecurityPolicy(ws, agentDir, smAuto), sess, anthModel, tlOff, cliApiKey = "sk-ant-oat-test")
    defer: rt.close()

    # Turn 1: Enter Plan Mode -> system blocks stay split & static, <system-reminder> injected in user message
    rt.enterPlanMode()
    discard rt.runPrompt("Draft plan for target.nim")
    require capturedPayloads.len == 1
    let sysTurn1 = capturedPayloads[0]["system"]
    # OAuth header + staticPrefix (cached) + dynamicContext (cached) => 3 blocks, <= 4 total cache_control breakpoints!
    require sysTurn1.len == 3
    check not sysTurn1[0].hasKey("cache_control")
    check sysTurn1[1].hasKey("cache_control")
    check sysTurn1[2].hasKey("cache_control")
    check "Plan Mode" notin $sysTurn1
    check "<system-reminder>" in $capturedPayloads[0]["messages"]
    check "Plan Mode (Read-Only) is active" in $capturedPayloads[0]["messages"]

    # Turn 2+: Exit Plan Mode -> blind edit rejected, then read + tool_search activates MCP tool at tail, then edit succeeds!
    rt.exitPlanMode()
    let done = rt.runPrompt("Execute plan")
    check collectText(done.assistantBlocks) == "All done"
    check readFile(ws / "target.nim") == "let x = 2\n"
    require capturedPayloads.len == 5

    # System prompt blocks across all 5 LLM calls (Plan Mode, Exited Plan Mode, after tool_search activation) are 100% byte-identical!
    for idx in 1 ..< capturedPayloads.len:
      check capturedPayloads[idx]["system"] == sysTurn1

    # Exited Plan Mode <system-reminder> was injected on turn 2's user message
    check "Exited read-only Plan Mode" in $capturedPayloads[1]["messages"]
    # Blind edit in step 2 failed with read-before-edit message
    check "must be read before editing" in $capturedPayloads[2]["messages"]
    # Activated deferred MCP tool in step 3 was appended at the TAIL of tools in step 4 without shifting prefix!
    let toolsBefore = capturedPayloads[2]["tools"]
    let toolsAfter = capturedPayloads[3]["tools"]
    require toolsAfter.len == toolsBefore.len + 1
    for i in 0 ..< toolsBefore.len:
      check toolsAfter[i]["name"] == toolsBefore[i]["name"]
    check toolsAfter[toolsAfter.len - 1]["name"].getStr() == "mcp__ops__deploy_helper"

suite "Session transaction recovery":
  test "only the first matching result survives":
    let call = AgentMessage(role: mrAssistant, assistantBlocks: @[toolCallBlock("a", "read", %*{})])
    let good = newToolResultMessage("a", "read", ToolOutput(content: @[textBlock("first")]))
    let orphan = newToolResultMessage("b", "read", ToolOutput(content: @[textBlock("orphan")]))
    let repaired = repairIncompleteToolTransactions(@[call, orphan, good, good])
    require repaired.messages.len == 2
    check repaired.messages[1].toolCallId == "a"
