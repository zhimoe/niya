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
      of nieRunEnd: sawRunEnd = true
      else: discard)
    check collectText(reply.assistantBlocks) == "hello from sdk"
    check text == "hello from sdk"
    check sawRunEnd
    check first.sessionId.len > 0

    let second = newNiyaAgent(opts)
    defer: second.close()
    check second.sessionId != first.sessionId
    let secondReply = second.prompt("again")
    check collectText(secondReply.assistantBlocks) == "hello from sdk"

    let models = first.listModels()
    var found = false
    for model in models.items:
      if model{"id"}.getStr() == "sdk": found = true
    check found

    first.close()
    first.close()
    first.interrupt()
    expect IOError:
      discard first.prompt("after close")
