# Unit and live subprocess integration tests for built-in tools, Agent Skills, MCP (stdio + HTTP SSE), and clipboard helpers.

import std/[json, options, os, osproc, sets, strutils, tables, tempfiles, unittest]
import ../src/niya/[types, config, trust, tools, skills, mcp, terminal_io, lsp, doctor]
when defined(macosx) or defined(linux):
  import ../src/niya/sandbox

suite "Tools, Agent Skills, Live Stdio MCP Server, and Clipboard":
  when defined(macosx) or defined(linux):
    test "Restricted workspaces enforce native tool paths and Shell write modes":
      if defined(linux) and findExe("bwrap").len == 0:
        skip()
      else:
        let root = getTempDir() / ("niya_sandbox_" & $nowUnixMs())
        let workspace = root / "workspace"
        createDir(workspace)
        defer: removeDir(root)
        writeFile(root / "outside.txt", "outside")
        writeFile(workspace / "inside.txt", "inside")
        createSymlink(root / "missing.txt", workspace / "dangling.txt")
        let registry = newToolRegistry(DefaultBuiltInTools)
        for mode in [sandboxReadOnly, sandboxWorkspaceWrite]:
          let policy = newSecurityPolicy(workspace, root / "agent", smPermissive)
          policy.configureSandbox(mode)
          defer: policy.closeSandbox()
          let ctx = ToolContext(cwd: workspace, settings: defaultSettings(), security: policy, abort: newAbortFlag())
          check registry.invokeTool("read", %*{"path": "inside.txt"}, ctx).isError == false
          check registry.invokeTool("read", %*{"path": "../outside.txt"}, ctx).isError
          check registry.invokeTool("write", %*{"path": "dangling.txt", "content": "denied"}, ctx).isError
          check not fileExists(root / "missing.txt")
          let writeInside = registry.invokeTool("write", %*{"path": "written.txt", "content": "yes"}, ctx)
          check writeInside.isError == (mode == sandboxReadOnly)
          let readShell = runUserShell("cat inside.txt",
            workspace, ctx.settings, policy, ctx.abort)
          checkpoint("sandbox " & $mode & " read shell output: " & readShell.output)
          check readShell.exitCode == 0
          check "inside" in readShell.output
          let inside = runUserShell("printf yes > shell-written.txt",
            workspace, ctx.settings, policy, ctx.abort)
          checkpoint("sandbox " & $mode & " shell output: " & inside.output)
          check (inside.exitCode == 0) == (mode == sandboxWorkspaceWrite)
          check fileExists(workspace / "shell-written.txt") == (mode == sandboxWorkspaceWrite)
          # A Linux sandbox may see a private /tmp at the same path. Verify the host's
          # contents independently of whether the shell can write into that private mount.
          let outside = runUserShell("printf no > ../outside.txt",
            workspace, ctx.settings, policy, ctx.abort)
          when defined(macosx):
            check outside.exitCode != 0
          else:
            discard outside
          check readFile(root / "outside.txt") == "outside"

  test "read, write, edit (BOM + CRLF preservation + uniqueness + diff), ls, find, grep, bash":
    let ws = getTempDir() / ("niya_tools_" & $nowUnixMs())
    createDir(ws)
    defer: removeDir(ws)

    let reg = newToolRegistry(DefaultBuiltInTools)
    let sec = newSecurityPolicy(ws, ws / ".agent", smPermissive)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: sec, abort: newAbortFlag())

    # Write & Read with offset/limit
    let wOut = reg.invokeTool("write", %*{
      "path": "src/demo.nim",
      "content": "line1\nline2\nline3\nline4\nline5"
    }, ctx)
    check not wOut.isError

    let rOut = reg.invokeTool("read", %*{ "path": "src/demo.nim", "offset": 2, "limit": 2 }, ctx)
    check not rOut.isError
    let rText = collectText(rOut.content)
    check "line2\nline3" in rText
    check "offset=4" in rText

    # Edit preserving UTF-8 BOM and Windows CRLF line endings!
    let crlfPath = ws / "win_file.txt"
    writeFile(crlfPath, "\xEF\xBB\xBFalpha\r\nbeta\r\ngamma\r\ndelta\r\n")
    let eOut = reg.invokeTool("edit", %*{
      "path": "win_file.txt",
      "edits": [
        { "oldText": "alpha\nbeta", "newText": "ALPHA\nBETA" },
        { "oldText": "delta", "newText": "DELTA" }
      ]
    }, ctx)
    check not eOut.isError
    check "+ALPHA" in eOut.diff
    let updatedRaw = readFile(crlfPath)
    check updatedRaw.startsWith("\xEF\xBB\xBF")
    check updatedRaw == "\xEF\xBB\xBFALPHA\r\nBETA\r\ngamma\r\nDELTA\r\n"

    # Duplicate oldText must fail safely without corrupting file
    writeFile(ws / "dup.txt", "same\nsame\n")
    let dupOut = reg.invokeTool("edit", %*{
      "path": "dup.txt",
      "edits": [{ "oldText": "same", "newText": "changed" }]
    }, ctx)
    check dupOut.isError

    # ls, find, grep
    let lsOut = reg.invokeTool("ls", %*{}, ctx)
    check "src/" in collectText(lsOut.content)

    let findOut = reg.invokeTool("find", %*{ "pattern": "**/*.nim" }, ctx)
    check collectText(findOut.content).strip() == "src/demo.nim"

    let grepOut = reg.invokeTool("grep", %*{ "pattern": "line3", "literal": true }, ctx)
    check "demo.nim:3:" in collectText(grepOut.content)

    # bash execution + timeout handling
    let bOk = reg.invokeTool("bash", %*{ "command": "printf 'niya-bash-ok'" }, ctx)
    check not bOk.isError
    check collectText(bOk.content) == "niya-bash-ok"

    let bTimeout = reg.invokeTool("bash", %*{ "command": "sleep 3", "timeout": 0.2 }, ctx)
    check bTimeout.isError
    check "timed out" in collectText(bTimeout.content).toLowerAscii()

  test "Balanced file tools reuse session permissions and recheck the approved version":
    let root = createTempDir("niya-balanced-", "")
    defer: removeDir(root)
    let ws = root / "workspace"
    createDir(ws)
    let reg = newToolRegistry(DefaultBuiltInTools)
    var decisions: seq[PermissionAction]
    var answer = pdDeny
    var changeDuringPrompt = false
    let policy = newSecurityPolicy(ws, ws / ".agent", smBalanced,
      proc(action: PermissionAction, target, reason: string): PermissionDecision =
        decisions.add(action)
        if changeDuringPrompt:
          writeFile(target, "changed during confirmation")
        answer)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy)
    proc writeWithTool(path, value: string): ToolOutput =
      reg.invokeTool("write", %*{"path": path, "content": value}, ctx)

    let temp = root / "diagnostic.txt"
    check not writeWithTool(temp, "first").isError
    for line in ["second", "third", "fourth"]:
      check not writeWithTool(temp, line).isError
    check decisions.len == 0

    writeFile(temp, "someone else's edit")
    check writeWithTool(temp, "overwrite").isError
    check decisions == @[paEditExistingFile]
    check readFile(temp) == "someone else's edit"
    answer = pdAllowSession
    changeDuringPrompt = true
    check writeWithTool(temp, "stale approval").isError
    check readFile(temp) == "changed during confirmation"
    changeDuringPrompt = false
    check not writeWithTool(temp, "approved edit").isError
    check not reg.invokeTool("edit", %*{"path": temp, "edits": [
      {"oldText": "approved edit", "newText": "second edit"}
    ]}, ctx).isError
    check decisions.len == 3
    policy.rules.deny = @["write(**/diagnostic.txt)"]
    check writeWithTool(temp, "denied by rule").isError
    check readFile(temp) == "second edit"
    policy.rules.deny = @[]

    let outputs = root / "other-project" / "exports"
    # A separate Git boundary inside the system temp directory requires approval.
    createDir(root / "other-project" / ".git")
    createDir(outputs)
    check not writeWithTool(outputs / "a.txt", "first report").isError
    check decisions[^1] == paCreateOutsideFile
    check not writeWithTool(outputs / "b.txt", "second report").isError
    check decisions.len == 4
    writeFile(outputs / "existing.txt", "user file")
    answer = pdDeny
    check writeWithTool(outputs / "existing.txt", "replace").isError
    check decisions[^1] == paEditExistingFile
    policy.resetSessionPermissions()
    check writeWithTool(outputs / "c.txt", "expired approval").isError
    check decisions[^1] == paCreateOutsideFile

  test "Balanced edits protect staged, unstaged and untracked Git files by path":
    if findExe("git").len == 0:
      skip()
    else:
      let root = createTempDir("niya-balanced-git-", "")
      defer: removeDir(root)
      proc gitFixture(args: varargs[string]) =
        let (output, code) = execCmdEx(quoteShellCommand(@["git", "-C", root] & @args))
        checkpoint(output)
        require code == 0
      gitFixture("init")
      for name in ["clean", "staged", "unstaged", "deleted"]:
        writeFile(root / name, "initial")
      writeFile(root / ".gitattributes", "windows.txt text eol=crlf\n")
      writeFile(root / "windows.txt", "initial\r\n")
      gitFixture("add", ".")
      gitFixture("-c", "user.name=Niya Test", "-c", "user.email=niya@example.test",
        "-c", "commit.gpgsign=false", "commit", "-m", "Baseline")
      writeFile(root / "staged", "staged")
      gitFixture("add", "staged")
      writeFile(root / "unstaged", "user edit")
      writeFile(root / "untracked", "user file")
      removeFile(root / "deleted")

      var targets: seq[string]
      let policy = newSecurityPolicy(root, root / ".agent", smBalanced,
        proc(action: PermissionAction, target, reason: string): PermissionDecision =
          targets.add(extractFilename(target))
          pdDeny)
      let ctx = ToolContext(cwd: root, settings: defaultSettings(), security: policy)
      let reg = newToolRegistry(DefaultBuiltInTools)
      for name in ["clean", "new", "clean", "new", "windows.txt"]:
        check not reg.invokeTool("write", %*{"path": name, "content": name & " by Niya"}, ctx).isError
      check targets.len == 0
      for name in ["staged", "unstaged", "untracked", "deleted"]:
        check reg.invokeTool("write", %*{"path": name, "content": "overwrite"}, ctx).isError
      check targets == @["staged", "unstaged", "untracked", "deleted"]
      check not fileExists(root / "deleted")
      writeFile(root / "clean", "outside edit")
      check reg.invokeTool("write", %*{"path": "clean", "content": "overwrite"}, ctx).isError
      check readFile(root / "clean") == "outside edit"

  when defined(macosx) or defined(linux):
    test "Balanced model Shell writes and cleans its own scratch before requesting broader access":
      if defined(linux) and findExe("bwrap").len == 0:
        skip()
      else:
        let ws = createTempDir("niya-balanced-shell-", "")
        defer: removeDir(ws)
        writeFile(ws / "user.txt", "keep me")
        var prompts = 0
        let policy = newSecurityPolicy(ws, ws / ".agent", smBalanced,
          proc(action: PermissionAction, target, reason: string): PermissionDecision =
            inc prompts
            pdDeny)
        defer: policy.resetSessionPermissions()
        let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy, abort: newAbortFlag())
        let reg = newToolRegistry(DefaultBuiltInTools)
        let scoped = reg.invokeTool("bash", %*{"command":
          """printf build > "$NIYA_SCRATCH_DIR/obj" && rm "$NIYA_SCRATCH_DIR/obj" && printf log > "$TMPDIR/log""""}, ctx)
        checkpoint(collectText(scoped.content))
        require not scoped.isError
        let scratch = policy.scratchDir
        check readFile(scratch / "log") == "log"
        check reg.invokeTool("bash", %*{"command": "rm user.txt"}, ctx).isError
        check prompts == 0
        check reg.invokeTool("bash", %*{"command": "rm user.txt", "requestWriteAccess": true}, ctx).isError
        check prompts == 1
        check readFile(ws / "user.txt") == "keep me"
        policy.resetSessionPermissions()
        check not dirExists(scratch)

    test "Balanced Shell runs git log/status without prompts and supports session shell approval":
      if (defined(linux) and findExe("bwrap").len == 0) or findExe("git").len == 0:
        skip()
      else:
        let ws = createTempDir("niya-balanced-git-shell-", "")
        defer: removeDir(ws)
        proc gitFixture(args: varargs[string]) =
          let (output, code) = execCmdEx(quoteShellCommand(@["git", "-C", ws] & @args))
          checkpoint(output)
          require code == 0
        gitFixture("init")
        writeFile(ws / "hello.txt", "initial\n")
        gitFixture("add", ".")
        gitFixture("-c", "user.name=Niya Test", "-c", "user.email=niya@example.test",
          "-c", "commit.gpgsign=false", "commit", "-m", "Baseline commit")

        var actions: seq[PermissionAction]
        var nextDecision = pdDeny
        let policy = newSecurityPolicy(ws, ws / ".agent", smBalanced,
          proc(action: PermissionAction, target, reason: string): PermissionDecision =
            actions.add(action)
            nextDecision)
        defer: policy.resetSessionPermissions()
        let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy, abort: newAbortFlag())
        let reg = newToolRegistry(DefaultBuiltInTools)

        # Read-only git commands succeed in scratch shell with zero prompts and no gitconfig warnings.
        let logRes = reg.invokeTool("bash", %*{"command": "git log -n 1 --oneline"}, ctx)
        checkpoint(collectText(logRes.content))
        require not logRes.isError
        check "Baseline commit" in collectText(logRes.content)
        check "Operation not permitted" notin collectText(logRes.content)
        let statusRes = reg.invokeTool("bash", %*{"command": "git status --short"}, ctx)
        checkpoint(collectText(statusRes.content))
        require not statusRes.isError
        check "Operation not permitted" notin collectText(statusRes.content)
        check actions.len == 0

        # Explicit allow rule permits requestWriteAccess without prompting.
        policy.rules.allow = @["bash(printf allowed*)"]
        let ruled = reg.invokeTool("bash", %*{"command": "printf allowed > ruled.txt", "requestWriteAccess": true}, ctx)
        checkpoint(collectText(ruled.content))
        require not ruled.isError
        check actions.len == 0
        policy.rules.allow = @[]

        # Approving paShellAccess for the session avoids repeated prompts for non-destructive commands.
        nextDecision = pdAllowSession
        let firstWrite = reg.invokeTool("bash", %*{"command": "printf one > one.txt", "requestWriteAccess": true}, ctx)
        require not firstWrite.isError
        check actions == @[paShellAccess]
        nextDecision = pdDeny
        let secondWrite = reg.invokeTool("bash", %*{"command": "printf two > two.txt", "requestWriteAccess": true}, ctx)
        require not secondWrite.isError
        check actions == @[paShellAccess]

        # Dangerous commands still require one-time approval even after session shell access is granted.
        let dangerous = reg.invokeTool("bash", %*{"command": "git reset --hard", "requestWriteAccess": true}, ctx)
        check dangerous.isError
        check actions == @[paShellAccess, paShellCommand]

        # Resetting session permissions revokes session shell access.
        policy.resetSessionPermissions()
        let afterReset = reg.invokeTool("bash", %*{"command": "printf three > three.txt", "requestWriteAccess": true}, ctx)
        check afterReset.isError
        check actions == @[paShellAccess, paShellCommand, paShellAccess]

  test "Tool output byte limits preserve UTF-8 characters at both edges":
    check truncateHead("ab中😀", maxBytes = 4).content == "ab"
    check truncateHead("ab中😀", maxBytes = 5).content == "ab中"
    check truncateHead("ab中😀", maxBytes = 8).content == "ab中"

    let half = McpToolMaxTextBytes div 2
    let prefix = repeat('a', half - 1)
    let suffix = repeat('b', half - 1)
    let raw = prefix & "中hidden😀" & suffix
    let clipped = middleTruncateMcpText(raw, "utf8-test")
    require clipped.savedPath.len > 0
    defer: removeFile(clipped.savedPath)
    check readFile(clipped.savedPath) == raw
    check clipped.output.startsWith(prefix & "\n…13 bytes truncated…\n" & suffix & "\n")

  test "SKILL.md discovery, validation, <available_skills> XML, and /skill:<name> expansion":
    let root = getTempDir() / ("niya_skills_" & $nowUnixMs())
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir / "skills" / "nim-style")
    createDir(ws / ".pi" / "skills" / "deploy-only")
    defer: removeDir(root)

    writeFile(agentDir / "skills" / "nim-style" / "SKILL.md", """---
name: nim-style
description: Idiomatic Nim 2.4 style rules and memory management guidance.
---
Always prefer tagged object variants and explicit error handling.""")

    writeFile(ws / ".pi" / "skills" / "deploy-only" / "SKILL.md", """---
name: deploy-only
description: Production deployment checklist.
disable-model-invocation: true
---
Step 1: Run full suite before tagging.""")

    let (skillsList, diags) = discoverSkills(ws, agentDir, projectTrusted = true, userAgentsSkillsDir = root / "empty_agents_skills")
    check diags.len == 0
    check skillsList.len == 2

    let xml = formatSkillsForPrompt(skillsList)
    check "<name>nim-style</name>" in xml
    # disable-model-invocation skill is hidden from automatic prompt XML
    check "deploy-only" notin xml

    # Explicit /skill:deploy-only command still works!
    let expanded = expandSkillCommand("/skill:deploy-only v1.2.0", skillsList)
    check expanded.isSome
    check "Step 1: Run full suite before tagging." in expanded.get
    check "v1.2.0" in expanded.get

  test "Live Stdio MCP server (handshake, server ping, direct & deferred tools, tool_search, resources, mcp add/remove)":
    let pythonExe = findExe("python3")
    if pythonExe.len == 0:
      echo "  (Skipping live Python MCP subprocess test: python3 not on PATH)"
    else:
      let root = getTempDir() / ("niya_mcp_" & $nowUnixMs())
      let agentDir = root / "agent"
      let ws = root / "ws"
      createDir(agentDir)
      createDir(ws)
      defer: removeDir(root)

      let serverScript = root / "mock_mcp_server.py"
      writeFile(serverScript, """
import sys, json

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": "2025-03-26",
                "capabilities": {"tools": {}, "resources": {}},
                "serverInfo": {"name": "demo-mcp", "version": "1.0.0"},
                "instructions": "Demo math and docs MCP server"
            }
        })
    elif method == "tools/list":
        # Send a server->client ping BEFORE replying to verify bidirectional JSON-RPC handling!
        send({"jsonrpc": "2.0", "id": 999, "method": "ping"})
        ping_reply = json.loads(sys.stdin.readline().strip())
        assert ping_reply.get("id") == 999
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "tools": [
                    {
                        "name": "add_numbers",
                        "description": "Add two integers a and b",
                        "inputSchema": {
                            "type": "object",
                            "properties": {"a": {"type": "integer"}, "b": {"type": "integer"}},
                            "required": ["a", "b"]
                        }
                    },
                    {
                        "name": "search_wiki",
                        "description": "Search internal engineering wiki articles",
                        "inputSchema": {
                            "type": "object",
                            "properties": {"topic": {"type": "string"}},
                            "required": ["topic"]
                        }
                    }
                ]
            }
        })
    elif method == "tools/call":
        params = msg.get("params", {})
        tname = params.get("name")
        targs = params.get("arguments", {})
        if tname == "add_numbers":
            total = int(targs.get("a", 0)) + int(targs.get("b", 0))
            send({"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": f"sum={total}"}]}})
        elif tname == "search_wiki":
            send({"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": "Wiki hit: " + str(targs.get("topic", ""))}]}})
    elif method == "resources/list":
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"resources": [{"uri": "memo://welcome", "name": "Welcome Memo"}]}
        })
    elif method == "resources/read":
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"contents": [{"uri": "memo://welcome", "text": "Hello from MCP resource!"}]}
        })
""")

      let mcpJsonPath = agentDir / "mcp.json"
      saveMcpServerEntry(mcpJsonPath, McpServerConfig(
        name: "demo-srv",
        transportKind: mtkStdio,
        command: pythonExe,
        args: @["-u", serverScript],
        cwd: ws,
        timeoutSec: 10,
        enabled: true,
        exposure: teDeferred,
        toolExposure: toOrderedTable({"add_numbers": teDirect}),
        description: "Demo math & wiki server"
      ))
      # Patch toolExposure into mcp.json to verify per-tool exposure override!
      var mcpNode = parseJson(readFile(mcpJsonPath))
      mcpNode["mcpServers"]["demo-srv"]["toolExposure"] = %*{ "add_numbers": "direct" }
      writeFile(mcpJsonPath, mcpNode.pretty())

      let cfg = loadConfigBundle(ws, agentDir)
      let toolReg = newToolRegistry(cfg.settings.defaultTools)
      let mgr = newMcpManager(cfg, toolReg, connectNow = true)
      defer: mgr.closeAll()

      checkpoint mgr.diagnostics.join("\n")
      require mgr.diagnostics.len == 0
      require mgr.servers["demo-srv"].state == mcsConnected

      # add_numbers is direct; search_wiki is deferred; tool_search was auto-enabled!
      check "mcp__demo_srv__add_numbers" in toolReg.activeNames
      check "mcp__demo_srv__search_wiki" notin toolReg.activeNames
      check "tool_search" in toolReg.activeNames

      let ctx = ToolContext(cwd: ws, settings: cfg.settings, security: newSecurityPolicy(ws, agentDir), abort: newAbortFlag())
      let sumOut = toolReg.invokeTool("mcp__demo_srv__add_numbers", %*{ "a": 19, "b": 23 }, ctx)
      check not sumOut.isError
      check collectText(sumOut.content) == "sum=42"

      # Discover & activate search_wiki through tool_search!
      check toolReg.invokeTool("mcp__demo_srv__search_wiki", %*{"topic": "nim-orc"}, ctx).isError
      let searchOut = toolReg.invokeTool("tool_search", %*{ "query": "wiki articles" }, ctx)
      check not searchOut.isError
      check "mcp__demo_srv__search_wiki" in toolReg.activeNames

      let wikiOut = toolReg.invokeTool("mcp__demo_srv__search_wiki", %*{ "topic": "nim-orc" }, ctx)
      check collectText(wikiOut.content) == "Wiki hit: nim-orc"

      # Read MCP resources!
      let resources = toolReg.invokeTool("tool_search", %*{"query": "mcp resources"}, ctx)
      check not resources.isError
      let resListOut = toolReg.invokeTool("list_mcp_resources", %*{}, ctx)
      check "memo://welcome" in collectText(resListOut.content)
      let resReadOut = toolReg.invokeTool("read_mcp_resource", %*{ "server": "demo-srv", "uri": "memo://welcome" }, ctx)
      check collectText(resReadOut.content) == "Hello from MCP resource!"
      toolReg.applyToolOverrides(["-mcp__demo_srv__search_wiki"])
      discard toolReg.invokeTool("tool_search", %*{"query": "wiki"}, ctx)
      check toolReg.invokeTool("mcp__demo_srv__search_wiki", %*{"topic": "nim-orc"}, ctx).isError

      # Remove server config entry
      check removeMcpServerEntry(mcpJsonPath, "demo-srv") == true

  test "Streamable HTTP SSE JSON-RPC parser and clipboard code-block extraction":
    let ssePayload = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"ok\":true}}\n\n"
    let parsed = parseSseJsonRpcResponse(ssePayload, 7)
    check parsed.isSome
    check parsed.get["result"]["ok"].getBool() == true

    let osc = buildOsc52Sequence("hello")
    check osc == "\x1b]52;c;aGVsbG8=\x07"

    let md = "Here is code:\n```nim\necho 123\n```\nAnd bash:\n```sh\nls -la\n```"
    let blocks = extractCodeBlocks(md)
    check blocks.len == 2
    check blocks[0] == "echo 123"
    check blocks[1] == "ls -la"

  test "niya doctor checks, shell completions, and stdio LSP diagnostics client":
    let tmp = getTempDir() / ("niya_doctor_lsp_" & $nowUnixMs())
    let ws = tmp / "ws"
    let agentDir = tmp / "agent"
    createDir(ws)
    createDir(agentDir)
    defer: removeDir(tmp)

    # 1. Doctor checks produce structured JSON with core sections
    let checks = runDoctorChecks(ws, agentDir, projectTrusted = false, checkMcp = false)
    let reportJson = doctorChecksToJson(checks)
    check reportJson.hasKey("checks")
    check reportJson["checks"].len >= 6
    check "niya doctor" in formatDoctorReport(checks)

    # 2. Shell completions for bash, zsh, and fish
    for sh in ["bash", "zsh", "fish"]:
      let script = generateShellCompletions(sh)
      check script.len > 100
      check "doctor" in script
      check "completions" in script
      check "output-schema" in script
      check "max-cost" in script

    # 3. Lightweight stdio LSP client against a mock Python LSP server
    let pyExe = if findExe("python3").len > 0: findExe("python3") else: findExe("python")
    if pyExe.len > 0:
      let mockLsp = tmp / "mock_lsp.py"
      writeFile(mockLsp, """
import json, sys

def read_msg():
    headers = {}
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            return None
        if line in (b'\r\n', b'\n'):
            break
        k, _, v = line.decode('utf-8').partition(':')
        headers[k.strip().lower()] = v.strip()
    n = int(headers.get('content-length', '0'))
    if n <= 0:
        return None
    body = sys.stdin.buffer.read(n)
    return json.loads(body.decode('utf-8'))

def send_msg(obj):
    data = json.dumps(obj).encode('utf-8')
    sys.stdout.buffer.write(f"Content-Length: {len(data)}\r\n\r\n".encode('ascii') + data)
    sys.stdout.buffer.flush()

while True:
    msg = read_msg()
    if msg is None:
        break
    m = msg.get('method')
    if m == 'initialize':
        send_msg({'jsonrpc': '2.0', 'id': msg['id'], 'result': {'capabilities': {}}})
    elif m == 'textDocument/didOpen':
        uri = msg['params']['textDocument']['uri']
        send_msg({
            'jsonrpc': '2.0',
            'method': 'textDocument/publishDiagnostics',
            'params': {
                'uri': uri,
                'diagnostics': [{
                    'range': {'start': {'line': 2, 'character': 4}, 'end': {'line': 2, 'character': 9}},
                    'severity': 1,
                    'source': 'mock-lsp',
                    'message': 'undefined identifier foo'
                }]
            }
        })
    elif m == 'shutdown':
        send_msg({'jsonrpc': '2.0', 'id': msg['id'], 'result': None})
    elif m == 'exit':
        break
""")
      var lspCfg = LspSettings(enabled: true, timeoutMs: 3000, servers: initOrderedTable[string, LspServerConfig]())
      lspCfg.servers["mock"] = LspServerConfig(
        command: pyExe,
        args: @[mockLsp],
        extensions: @[".demo"],
        languageId: "demo",
        timeoutMs: 3000
      )
      let mgr = newLspManager(ws, lspCfg)
      defer: mgr.closeAll()
      let demoFile = ws / "sample.demo"
      writeFile(demoFile, "line1\nline2\n    foo()\n")
      let diags = mgr.notifyAndCollectDiagnostics(demoFile, readFile(demoFile))
      check diags.len == 1
      check diags[0].line == 3
      check diags[0].col == 5
      check diags[0].severity == "error"
      check "undefined identifier foo" in formatLspDiagnostics(diags)
