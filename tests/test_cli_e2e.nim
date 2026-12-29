# End-to-end blackbox CLI tests against the compiled `./niya` binary using a real local HTTP SSE LLM + Streamable HTTP MCP server.

import std/[json, os, osproc, streams, strutils, unittest]
import ../src/niya/[release_info, session, types]

suite "End-to-End CLI Binary + Live Local HTTP SSE Provider + Live Streamable HTTP MCP":
  test "Subagents run in parallel with read-only tools and stop when the parent ends":
    let pythonExe = findExe("python3")
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    if pythonExe.len == 0 or not fileExists(niyaBin):
      echo "  (Skipping subagent E2E test: requires python3 and compiled ./niya)"
    else:
      let fixture = getCurrentDir() / "tests" / "check_subagents.py"
      let (output, status) = execCmdEx(quoteShellCommand([pythonExe, fixture, niyaBin]))
      if status != 0: echo output
      check status == 0

  test "Live pi-web-access MCP integration (opt-in)":
    if getEnv("NIYA_LIVE_PI_WEB_ACCESS") notin ["1", "true", "yes"]:
      echo "  (Skipping live pi-web-access check: NIYA_LIVE_PI_WEB_ACCESS is not set)"
    else:
      let pythonExe = findExe("python3")
      let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
      if pythonExe.len == 0 or not fileExists(niyaBin):
        echo "  (Skipping live pi-web-access check: requires python3 and compiled ./niya)"
      else:
        let fixture = getCurrentDir() / "tests" / "check_pi_web_access.py"
        let (output, status) = execCmdEx(quoteShellCommand([pythonExe, fixture, niyaBin]))
        echo output
        check status == 0

  test "Browser environment, profile reset, doctor, and RPC controls":
    let pythonExe = findExe("python3")
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    if pythonExe.len == 0 or not fileExists(niyaBin):
      echo "  (Skipping browser E2E test: requires python3 and compiled ./niya)"
    else:
      let fixture = getCurrentDir() / "tests" / "check_browser.py"
      let (output, status) = execCmdEx(quoteShellCommand([pythonExe, fixture, niyaBin]))
      if status != 0: echo output
      check status == 0

  test "Persistent cross-process background shell tasks survive process exit and stop remotely":
    let pythonExe = findExe("python3")
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    if pythonExe.len == 0 or not fileExists(niyaBin):
      echo "  (Skipping cross-process task E2E test: requires python3 and compiled ./niya)"
    else:
      let fixture = getCurrentDir() / "tests" / "check_cross_process_tasks.py"
      let (output, status) = execCmdEx(quoteShellCommand([pythonExe, fixture, niyaBin]))
      if status != 0: echo output
      check status == 0

  test "HTTP MCP OAuth discovery, PKCE login, credential refresh and connection management":
    let pythonExe = findExe("python3")
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    if pythonExe.len == 0 or not fileExists(niyaBin):
      echo "  (Skipping MCP OAuth E2E test: requires python3 and compiled ./niya)"
    else:
      let fixture = getCurrentDir() / "tests" / "mock_mcp_oauth.py"
      let (output, status) = execCmdEx(quoteShellCommand([pythonExe, fixture, niyaBin]))
      if status != 0: echo output
      check status == 0

  test "CLI auth, MCP, model turns, session persistence, JSONL, and exit codes":
    let pythonExe = findExe("python3")
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    if pythonExe.len == 0 or not fileExists(niyaBin):
      echo "  (Skipping blackbox HTTP E2E test: requires python3 and compiled ./niya)"
    else:
      let root = getTempDir() / ("niya_e2e_" & $nowUnixMs())
      let agentDir = root / "agent"
      let ws = root / "ws"
      createDir(agentDir)
      createDir(ws)
      defer: removeDir(root)

      writeFile(ws / "note.txt", "NIM_SECRET_NUMBER=777\n")
      var longNotes: string
      for line in 1 .. 80:
        longNotes.add("line-" & $line & " " & repeat('x', 300) & "\n")
      writeFile(ws / "long-notes.txt", longNotes)
      let portFile = root / "port.txt"
      let serverPy = root / "mock_http_servers.py"
      writeFile(serverPy, """
import http.server, json, socketserver, sys

port_file = sys.argv[1]

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def do_DELETE(self):
        self.send_response(204)
        self.end_headers()

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}

        if self.path.endswith("/chat/completions"):
            msgs = body.get("messages", [])
            has_tool_result = any(m.get("role") == "tool" for m in msgs)
            user_msgs = [m.get("content", "") for m in msgs if m.get("role") == "user"]
            prompt = user_msgs[-1]
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            if body.get("model") == "long-run-coder":
                if any("You summarize coding agent transcripts" in m.get("content", "")
                       for m in msgs if m.get("role") == "system"):
                    choice = {"delta": {"content": "Keep reading long-notes.txt through line 80."}, "finish_reason": "stop"}
                else:
                    last_result = next((m for m in reversed(msgs) if m.get("role") == "tool"), None)
                    completed = int(last_result["tool_call_id"].removeprefix("line_")) if last_result else 0
                    if completed == 80:
                        has_summary = any("Keep reading long-notes.txt through line 80." in content for content in user_msgs)
                        text = "Finished reading all 80 lines" if has_summary and "line-80" in last_result["content"] else "Missing summary or line 80"
                        choice = {"delta": {"content": text}, "finish_reason": "stop"}
                    else:
                        upcoming = completed + 1
                        args = {"path": "long-notes.txt", "offset": upcoming, "limit": 1}
                        call = {"index": 0, "id": f"line_{upcoming}", "type": "function",
                                "function": {"name": "read", "arguments": json.dumps(args)}}
                        choice = {"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}
                self.wfile.write(("data: " + json.dumps({"choices": [choice]}) + "\n\n").encode("utf-8"))
                self.wfile.write(b"data: [DONE]\n\n")
                return
            if prompt == "Check exposed tools":
                names = sorted(t.get("function", {}).get("name", "") for t in body.get("tools", []))
                choice = {"delta": {"content": "TOOLS=" + ",".join(names)}, "finish_reason": "stop"}
                self.wfile.write(("data: " + json.dumps({"choices": [choice]}) + "\n\n").encode("utf-8"))
                self.wfile.write(b"data: [DONE]\n\n")
                return
            if prompt in ("Record the seed", "Recall the seed", "Finish on turn 2",
                          "Use tools forever", "Truncated tool call"):
                result_count = sum(m.get("role") == "tool" for m in msgs)
                call = {"index": 0, "id": f"call_{result_count}", "type": "function",
                        "function": {"name": "read", "arguments": '{"path":"note.txt"}'}}
                if prompt == "Record the seed":
                    choice = {"delta": {"content": "Recorded"}, "finish_reason": "stop"}
                elif prompt == "Recall the seed":
                    answer = "History was loaded" if "Record the seed" in user_msgs[:-1] else "History is missing"
                    choice = {"delta": {"content": answer}, "finish_reason": "stop"}
                elif prompt == "Truncated tool call":
                    choice = {"delta": {"content": "Partial reply", "tool_calls": [call]}, "finish_reason": "length"}
                elif prompt == "Finish on turn 2" and result_count == 1:
                    choice = {"delta": {"content": "Completed at the limit"}, "finish_reason": "stop"}
                else:
                    choice = {"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}
                self.wfile.write(("data: " + json.dumps({"choices": [choice]}) + "\n\n").encode("utf-8"))
                self.wfile.write(b"data: [DONE]\n\n")
                return
            if not has_tool_result:
                chunk1 = {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "c1", "type": "function", "function": {"name": "read", "arguments": "{\"path\":\"note.txt\"}"}}]}, "finish_reason": "tool_calls"}]}
                self.wfile.write(("data: " + json.dumps(chunk1) + "\n\n").encode("utf-8"))
                self.wfile.write(b"data: [DONE]\n\n")
            else:
                tool_text = [m.get("content", "") for m in msgs if m.get("role") == "tool"][-1]
                ans = "Found: " + tool_text.strip()
                chunk2 = {"choices": [{"delta": {"content": ans}, "finish_reason": "stop"}], "usage": {"prompt_tokens": 30, "completion_tokens": 8, "total_tokens": 38}}
                self.wfile.write(("data: " + json.dumps(chunk2) + "\n\n").encode("utf-8"))
                self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            return

        if self.path == "/mcp":
            method = body.get("method")
            req_id = body.get("id")
            if req_id is None:
                self.send_response(202)
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Mcp-Session-Id", "sess-http-123")
            self.end_headers()
            if method == "initialize":
                res = {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}}, "serverInfo": {"name": "http-mcp", "version": "1.0"}}
            elif method == "tools/list":
                res = {"tools": [{"name": "ping_http", "description": "HTTP MCP ping tool", "inputSchema": {"type": "object", "properties": {}}}]}
            elif method == "tools/call":
                res = {"content": [{"type": "text", "text": "pong-from-http"}]}
            else:
                res = {}
            rpc = {"jsonrpc": "2.0", "id": req_id, "result": res}
            self.wfile.write(("event: message\ndata: " + json.dumps(rpc) + "\n\n").encode("utf-8"))
            self.wfile.flush()
            return

        self.send_response(404)
        self.end_headers()

with socketserver.TCPServer(("127.0.0.1", 0), Handler) as httpd:
    port = httpd.server_address[1]
    with open(port_file, "w") as f:
        f.write(str(port))
    httpd.serve_forever()
""")

      let srvProc = startProcess(pythonExe, args = @["-u", serverPy, portFile], options = {poUsePath})
      defer:
        try:
          srvProc.terminate()
          discard srvProc.waitForExit(1000)
          srvProc.close()
        except CatchableError:
          discard

      var port = ""
      for _ in 0 ..< 50:
        if fileExists(portFile):
          port = readFile(portFile).strip()
          if port.len > 0:
            break
        sleep(40)
      check port.len > 0

      writeFile(agentDir / "models.json", """{
        "providers": {
          "mocklocal": {
            "baseUrl": "http://127.0.0.1:""" & port & """/v1",
            "api": "openai-completions",
            "models": [
              { "id": "local-coder", "contextWindow": 128000 },
              { "id": "long-run-coder", "contextWindow": 8000 }
            ]
          }
        }
      }""")
      # 1. Test `niya auth login` & `niya auth check`
      let (_, loginCode) = execCmdEx(quoteShell(niyaBin) & " auth login mocklocal --api-key test-key-99 --agent-dir " & quoteShell(agentDir))
      check loginCode == 0
      let login = quoteShellCommand([niyaBin, "auth", "login", "piped", "--api-key-stdin", "--agent-dir", agentDir])
      let (pipedOut, pipedCode) = execCmdEx(login, input = "!secret-$KEY\n")
      check pipedCode == 0
      check "secret" notin pipedOut
      check parseJson(readFile(agentDir / "auth.json"))["piped"]["key"].getStr == "$!secret-$$KEY"
      check execCmdEx(login, input = "\n").exitCode != 0
      check execCmdEx(login & " --api-key conflict", input = "ignored\n").exitCode != 0
      let (statusOut, statusCode) = execCmdEx(quoteShellCommand([niyaBin, "auth", "status", "piped", "--json", "--agent-dir", agentDir]))
      check statusCode == 0
      check "secret" notin statusOut
      let (chkOut, chkCode) = execCmdEx(quoteShell(niyaBin) & " auth check --provider mocklocal --json --agent-dir " & quoteShell(agentDir))
      check chkCode == 0
      check parseJson(chkOut.strip())["status"].getStr() == "ready"

      # 2. Test `niya mcp add --url` & `niya mcp list --json` against live Streamable HTTP SSE MCP server
      let mcpUrl = "http://127.0.0.1:" & port & "/mcp"
      let (_, addCode) = execCmdEx(quoteShell(niyaBin) & " mcp add remote-http --exposure direct --url " & quoteShell(mcpUrl) & " --agent-dir " & quoteShell(agentDir))
      check addCode == 0
      let (mcpOut, mcpCode) = execCmdEx(quoteShell(niyaBin) & " mcp list --json --agent-dir " & quoteShell(agentDir))
      check mcpCode == 0
      let mcpJson = parseJson(mcpOut.strip())
      check mcpJson["servers"][0]["state"].getStr() == "connected"
      check mcpJson["servers"][0]["tools"][0]["qualifiedName"].getStr() == "mcp__remote_http__ping_http"

      proc execInWorkspace(command: string): tuple[output: string, exitCode: int] =
        execCmdEx(command, workingDir = ws)

      let fresh = ws / "fresh-agent"
      let setup = quoteShellCommand([niyaBin, "login", "new-provider", "--model", "local-coder",
        "--thinking", "high", "--agent-dir", fresh, "--api-key-stdin", "--base-url"])
      check execCmdEx(setup & " http://example.com/v1", input = "secret\n").exitCode != 0
      check not fileExists(fresh / "auth.json")
      let endpoint = " http://127.0.0.1:" & port & "/v1"
      check execCmdEx(setup & endpoint, input = "test-key-99\n").exitCode == 0
      check parseJson(readFile(fresh / "settings.json"))["defaultThinkingLevel"].getStr == "high"
      check execCmdEx(setup & endpoint, input = "replacement\n").exitCode != 0
      let (freshOut, freshCode) = execInWorkspace(quoteShellCommand([niyaBin, "-p", "--no-session",
        "--agent-dir", fresh, "Read note.txt and report its content"]))
      check freshCode == 0
      check "NIM_SECRET_NUMBER=777" in freshOut

      # 3. Test `niya --print` over real AsyncHttpClient SSE + `read` tool execution in workspace
      let (pOut, pCode) = execInWorkspace(
        quoteShell(niyaBin) &
        " -p --model mocklocal/local-coder --agent-dir " & quoteShell(agentDir) &
        " \"Read note.txt and report its content\""
      )
      check pCode == 0
      check "NIM_SECRET_NUMBER=777" in pOut
      check "untrusted-data" in pOut
      let (disabledOut, disabledCode) = execInWorkspace(
        quoteShell(niyaBin) &
        " -p --no-tools --no-session --model mocklocal/local-coder --agent-dir " & quoteShell(agentDir) &
        " \"Inspect note.txt\""
      )
      check disabledCode == 0
      check "Tool 'read' is not enabled" in disabledOut
      check "NIM_SECRET_NUMBER=777" notin disabledOut

      # 4. Test `niya --mode json` structured JSONL event stream
      let (jOut, jCode) = execInWorkspace(
        quoteShell(niyaBin) &
        " --mode json --no-session --model mocklocal/local-coder --agent-dir " & quoteShell(agentDir) &
        " \"Inspect note.txt\""
      )
      check jCode == 0
      check "\"type\":\"tool_execution_start\"" in jOut
      check "\"type\":\"agent_end\"" in jOut
      let ephemeralHeader = parseJson(jOut.splitLines()[0])
      check ephemeralHeader["type"] == %"session"
      check ephemeralHeader["version"] == %3
      check ephemeralHeader["cwd"] == %expandFilename(ws)

      let sessions = root / "sessions"
      let cli = quoteShellCommand([niyaBin, "--no-mcp",
        "--model", "mocklocal/local-coder", "--agent-dir", agentDir, "--session-dir", sessions])
      let (versionOut, versionCode) = execCmdEx(quoteShellCommand([niyaBin, "--version"]))
      check versionCode == 0
      check versionOut.strip() == "niya " & NiyaVersion
      for (invalid, expected) in [
        (@["--mode", "invalid"], "--mode expects text, json, or rpc"),
        (@["--security", "invalid"], "--security expects auto or yolo"),
        (@["--mode"], "Missing value for --mode"),
        (@["--security", "--no-tools"], "Missing value for --security"),
        (@["--model"], "Missing value for --model"),
        (@["--session-id", "a/../bad"], "--session-id expects"),
        (@["--max-turns", "0"], "--max-turns expects a positive integer"),
        (@["--max-turns", "many"], "--max-turns expects a positive integer"),
        (@["--max-turns"], "Missing value for --max-turns")
      ]:
        let (outp, code) = execInWorkspace(cli & " " & quoteShellCommand(@["-p", "Record the seed"] & invalid))
        check code == 1
        check expected in outp
        check "Recorded" notin outp
      check not dirExists(sessions)

      let (_, seedCode) = execInWorkspace(cli & " -p --session-id audit-session " & quoteShell("Record the seed"))
      require seedCode == 0
      var savedFiles: seq[string]
      for path in walkDirRec(sessions):
        if path.endsWith(".jsonl"):
          savedFiles.add(path)
      require savedFiles.len == 1
      let savedPath = parentDir(savedFiles[0]) / "20260101T000000_audit-session.jsonl"
      moveFile(savedFiles[0], savedPath)

      let (resumeOut, resumeCode) = execInWorkspace(cli & " --mode json --session-id audit-session " & quoteShell("Recall the seed"))
      check resumeCode == 0
      check "History was loaded" in resumeOut
      let original = readFile(savedPath)
      check parseJson(resumeOut.splitLines()[0]) == parseJson(original.splitLines()[0])
      check "Recall the seed" in original

      var beforeFork: seq[string]
      for path in walkDirRec(sessions): beforeFork.add(path)
      let (forkOut, forkCode) = execInWorkspace(cli & " -p --no-session --fork " & quoteShell(savedPath) & " " &
        quoteShell("Recall the seed"))
      check forkCode == 0
      check "History was loaded" in forkOut
      check readFile(savedPath) == original
      var remaining: seq[string]
      for path in walkDirRec(sessions):
        remaining.add(path)
      check remaining == beforeFork

      # A complete line lacking its final newline must survive the next append.
      require original.endsWith("\n")
      let previous = loadSessionFile(savedPath, persist = false).activeBranchEntries()
      writeFile(savedPath, original[0 ..< original.len - 1])
      let (noNewlineOut, noNewlineCode) = execInWorkspace(cli & " -p --session-id audit-session " & quoteShell("Recall the seed"))
      require noNewlineCode == 0
      check noNewlineOut.strip() == "History was loaded"
      let complete = loadSessionFile(savedPath, persist = false).activeBranchEntries()
      require complete.len == previous.len + 2
      check complete[previous.high].id == previous[^1].id

      let damaged = readFile(savedPath) & "{\"type\":\"message\",\"id\":"
      writeFile(savedPath, damaged)
      let (repairOut, repairCode) = execInWorkspace(cli & " -p --session-id audit-session " & quoteShell("Recall the seed"))
      require repairCode == 0
      check "Skipped 1 malformed session record" in repairOut
      check "History was loaded" in repairOut
      check readFile(savedPath).startsWith(damaged & "\n")
      let restored = loadSessionFile(savedPath, persist = false).activeBranchEntries()
      require restored.len == complete.len + 2
      check restored[complete.high].id == complete[^1].id
      let (verifiedOut, verifiedCode) = execInWorkspace(cli & " -p --no-session --session " & quoteShell(savedPath) & " " &
        quoteShell("Recall the seed"))
      check verifiedCode == 0
      check "History was loaded" in verifiedOut

      let owner = startProcess(niyaBin, workingDir = ws, args = @["rpc", "--session-id", "parallel-session",
        "--no-mcp", "--model", "mocklocal/local-coder", "--agent-dir", agentDir, "--session-dir", sessions],
        options = {poStdErrToStdOut})
      defer:
        if owner.running(): owner.terminate()
        owner.close()
      owner.inputStream.writeLine("""{"id":"ready","type":"get_state"}""")
      owner.inputStream.flush()
      let ready = parseJson(owner.outputStream.readLine())
      require ready["success"].getBool()
      let parallelPath = ready["data"]["sessionFile"].getStr()
      require parallelPath.len > 0
      let reservedLog = readFile(parallelPath)
      for args in [@["--session-id", "parallel-session"], @["--session", parallelPath]]:
        let (busy, busyCode) = execInWorkspace(cli & " " & quoteShellCommand(@["-p"] & args & @["Record the seed"]))
        check busyCode == 1
        check "Session is already open for writing" in busy
        check "Recorded" notin busy
        check readFile(parallelPath) == reservedLog
      var parallelFiles = 0
      for path in walkDirRec(sessions):
        if path.endsWith("_parallel-session.jsonl"): inc parallelFiles
      check parallelFiles == 1

      owner.inputStream.writeLine("""{"id":"leave","type":"new_session"}""")
      owner.inputStream.flush()
      require parseJson(owner.outputStream.readLine())["success"].getBool()
      let (afterSwitch, afterSwitchCode) = execInWorkspace(cli & " -p --session-id parallel-session " & quoteShell("Record the seed"))
      require afterSwitchCode == 0
      check afterSwitch.strip() == "Recorded"
      owner.inputStream.writeLine($(%*{"id": "return", "type": "switch_session", "sessionPath": parallelPath}))
      owner.inputStream.flush()
      require parseJson(owner.outputStream.readLine())["success"].getBool()
      owner.terminate()
      discard owner.waitForExit(5000)
      let (afterOwner, afterOwnerCode) = execInWorkspace(cli & " -p --session-id parallel-session " & quoteShell("Recall the seed"))
      check afterOwnerCode == 0
      check afterOwner.strip() == "History was loaded"
      check loadSessionFile(parallelPath, persist = false).activeBranchEntries().len == 4

      let (partialOut, partialCode) = execInWorkspace(cli & " -p --no-session " & quoteShell("Truncated tool call"))
      check partialCode == 2
      check "Partial reply" in partialOut
      check "Model response reached its output limit" in partialOut
      let (lengthOut, lengthCode) = execInWorkspace(cli & " --mode json --no-session " & quoteShell("Truncated tool call"))
      check lengthCode == 2
      check "\"stopReason\":\"length\",\"exitCode\":2" in lengthOut
      check "\"type\":\"tool_execution_start\"" notin lengthOut

      let (customOut, customCode) = execInWorkspace(cli & " --mode json --max-turns 2 --no-session " & quoteShell("Use tools forever"))
      check customCode == 3
      check "\"turns\":2,\"stopReason\":\"turnLimit\",\"exitCode\":3" in customOut
      check "Agent reached the limit of 2 turns" in customOut
      let (rpcLimit, rpcCode) = execCmdEx(cli & " --mode rpc --max-turns 1 --no-session", workingDir = ws,
        input = $(%*{"type": "prompt", "message": "Use tools forever"}) & "\n")
      check rpcCode == 0
      check "\"turns\":1,\"stopReason\":\"turnLimit\",\"exitCode\":3" in rpcLimit
      let (customFinished, customFinishedCode) = execInWorkspace(cli & " -p --max-turns 2 --no-session " & quoteShell("Finish on turn 2"))
      check customFinishedCode == 0
      check customFinished.strip() == "Completed at the limit"

      # Non-interactive print/json modes must omit ask_question; RPC mode keeps it.
      let (toolsPrintOut, toolsPrintCode) = execInWorkspace(cli & " -p --no-session " & quoteShell("Check exposed tools"))
      check toolsPrintCode == 0
      check "TOOLS=" in toolsPrintOut
      check "ask_question" notin toolsPrintOut
      let (toolsJsonOut, toolsJsonCode) = execInWorkspace(cli & " --mode json --no-session " & quoteShell("Check exposed tools"))
      check toolsJsonCode == 0
      check "TOOLS=" in toolsJsonOut
      check "ask_question" notin toolsJsonOut
      let (toolsRpcOut, toolsRpcCode) = execCmdEx(cli & " --mode rpc --no-session", workingDir = ws,
        input = $(%*{"type": "prompt", "message": "Check exposed tools"}) & "\n")
      check toolsRpcCode == 0
      check "ask_question" in toolsRpcOut
      let (longOut, longCode) = execInWorkspace(cli &
        " --model mocklocal/long-run-coder --mode json --no-session --timeout 30 " & quoteShell("Read all 80 lines"))
      check longCode == 0
      check "Finished reading all 80 lines" in longOut
      check "\"type\":\"compaction_end\",\"reason\":\"threshold\"" in longOut
      check "\"turns\":81,\"stopReason\":\"stop\",\"exitCode\":0" in longOut

  test "CLI top-level and subcommand --help outputs are structured and command-specific":
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    if not fileExists(niyaBin):
      echo "  (Skipping CLI help test: requires compiled ./niya)"
    else:
      let (topHelp, topCode) = execCmdEx(quoteShellCommand([niyaBin, "--help"]))
      check topCode == 0
      check "Examples:" in topHelp
      check "Commands:" in topHelp
      check "Mode & Output:" in topHelp
      check "Model & Credentials:" in topHelp
      check "Permissions & Workspace:" in topHelp
      check "-nt, --no-tools" in topHelp
      check "--add-dir <dir>" in topHelp
      check "  browser       " notin topHelp

      let (authHelp, authCode) = execCmdEx(quoteShellCommand([niyaBin, "auth", "--help"]))
      check authCode == 0
      check "niya auth login" in authHelp
      check "Mode & Output:" notin authHelp

      let (mcpHelp, mcpCode) = execCmdEx(quoteShellCommand([niyaBin, "mcp", "add", "--help"]))
      check mcpCode == 0
      check "--bearer-token-env-var" in mcpHelp
      check "Mode & Output:" notin mcpHelp

      let (rewindHelp, rewindCode) = execCmdEx(quoteShellCommand([niyaBin, "rewind", "--help"]))
      check rewindCode == 0
      check "niya rewind recover" in rewindHelp
      check "Mode & Output:" notin rewindHelp

      let (logHelp, logCode) = execCmdEx(quoteShellCommand([niyaBin, "log", "--help"]))
      check logCode == 0
      check "niya log" in logHelp
      check "Mode & Output:" notin logHelp

      let (cpHelp, cpCode) = execCmdEx(quoteShellCommand([niyaBin, "checkpoint", "--help"]))
      check cpCode == 0
      check "--cwd <dir>" in cpHelp
      check "Mode & Output:" notin cpHelp

      let (serveHelp, serveCode) = execCmdEx(quoteShellCommand([niyaBin, "serve", "--help"]))
      check serveCode == 0
      check "Usage: niya serve" in serveHelp
      check "--yolo" in serveHelp

      let (doctorHelp, doctorCode) = execCmdEx(quoteShellCommand([niyaBin, "doctor", "--help"]))
      check doctorCode == 0
      check "--check-mcp" in doctorHelp
