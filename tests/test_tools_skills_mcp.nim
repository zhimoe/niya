# Unit and live subprocess integration tests for built-in tools, Agent Skills, MCP (stdio + HTTP SSE), and clipboard helpers.

import std/[json, options, os, osproc, sets, strutils, tables, tempfiles, unittest, monotimes, times]
import ../src/niya/[types, config, trust, tools, skills, mcp, terminal_io, lsp, doctor, shell_tasks]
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
          let policy = newSecurityPolicy(workspace, root / "agent", smYolo)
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
    let sec = newSecurityPolicy(ws, ws / ".agent", smYolo)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: sec, abort: newAbortFlag())

    let rows = %*[{"title": "海风", "body": repeat("x", 60000)}]
    writeFile(ws / "rows.json", $rows)
    let picked = reg.invokeTool("read", %*{"path": "rows.json", "select": "[0].title"}, ctx)
    check not picked.isError
    check collectText(picked.content) == $rows[0]["title"]
    check reg.invokeTool("read", %*{"path": "rows.json", "select": "[0:1].absent"}, ctx).isError
    # A >8 KiB JSON file within DefaultMaxBytes (50 KiB) must be read in full without artificial 8 KiB truncation.
    let mediumJson = $(%*{"name": "medium", "payload": repeat("m", 16000)})
    writeFile(ws / "medium.json", mediumJson)
    let medRead = reg.invokeTool("read", %*{"path": "medium.json"}, ctx)
    check not medRead.isError
    check collectText(medRead.content) == mediumJson
    # A >50 KiB JSON file uses the standard DefaultMaxBytes window, continuation notice, and actual top-level JSON structure summary.
    let preview = reg.invokeTool("read", %*{"path": "rows.json"}, ctx)
    let previewText = collectText(preview.content)
    check previewText.len > 40000 and previewText.len < DefaultMaxBytes + 512
    check "[Showing lines 1-1 of 1." in previewText
    check "array[1] of {title, body}" in previewText
    check "select" in previewText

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

    # Large foreground output is spilled to a private file and previewed with a
    # bounded head+tail window instead of staying in memory.
    let bigOut = reg.invokeTool("bash", %*{
      "command": "printf 'sk-ant-abcdefghijklmnop\\n'; yes x | head -c 131072"
    }, ctx)
    check not bigOut.isError
    check bigOut.fullOutputPath.len > 0
    check "Output truncated" in collectText(bigOut.content)
    check "sk-ant-abcdefghijklmnop" notin collectText(bigOut.content)
    check "[REDACTED:anthropic-key]" in collectText(bigOut.content)
    check getFileSize(bigOut.fullOutputPath) > DefaultMaxBytes
    let fullText = readFile(bigOut.fullOutputPath)
    check "sk-ant-abcdefghijklmnop" notin fullText
    check "[REDACTED:anthropic-key]" in fullText
    removeFile(bigOut.fullOutputPath)

    # A single giant line must not force the full output back into memory.
    let oneLine = reg.invokeTool("bash", %*{
      "command": "yes x | head -c 131072 | tr -d '\\n'"
    }, ctx)
    check not oneLine.isError
    check oneLine.fullOutputPath.len > 0
    check "Output truncated" in collectText(oneLine.content)
    check "bytes omitted" in collectText(oneLine.content)
    removeFile(oneLine.fullOutputPath)

    # Multi-line private-key blocks must not leak through the streaming spill.
    let keyOut = reg.invokeTool("bash", %*{
      "command": "printf 'prefix\\n'; printf -- '-----BEGIN PRIVATE KEY-----\\n'; " &
        "yes A | head -c 65536; printf '\\n-----END PRIVATE KEY-----\\n'; " &
        "yes x | head -c 131072"
    }, ctx)
    check not keyOut.isError
    check keyOut.fullOutputPath.len > 0
    let keyPreview = collectText(keyOut.content)
    check "BEGIN PRIVATE KEY" notin keyPreview
    check "[REDACTED:private-key]" in keyPreview
    let keyFull = readFile(keyOut.fullOutputPath)
    check "BEGIN PRIVATE KEY" notin keyFull
    check "[REDACTED:private-key]" in keyFull
    removeFile(keyOut.fullOutputPath)

  test "Background shell tools stream bounded logs, report exit codes, and enforce permission rules":
    let work = createTempDir("niya-shell-tool-", "")
    defer: removeDir(work)
    let manager = newShellTaskManager()
    defer: manager.close()
    let policy = newSecurityPolicy(work, work / "agent", smAuto)
    policy.rules.deny = @["bash(*denied-file*)"]
    let ctx = ToolContext(cwd: work, settings: defaultSettings(), security: policy,
      abort: newAbortFlag(), shellTasks: manager)
    let registry = newToolRegistry(["bash"])
    registry.enableShellTaskParameters()
    let denied = registry.invokeTool("bash", %*{"background": true, "command": "touch denied-file"}, ctx)
    check denied.isError
    check manager.list().len == 0
    check not fileExists(work / "denied-file")

    let command = "printf 'started\n'; while [ ! -f ready ]; do sleep 0.05; done; " &
      "dd if=/dev/zero bs=65536 count=512 2>/dev/null; printf 'finished\n' >&2; exit 7"
    policy.mode = smYolo
    let launched = registry.invokeTool("bash", %*{"command": command, "background": true}, ctx)
    require not launched.isError
    let id = parseJson(collectText(launched.content))["id"].getInt()
    let started = getMonoTime() + initDuration(seconds = 10)
    while "started" notin manager.readTail(id).text and getMonoTime() < started:
      sleep(10)
    let live = registry.invokeTool("bash", %*{"action": "log", "id": id}, ctx)
    check not live.isError
    check "started" in collectText(live.content)
    check manager.runningCount() == 1
    writeFile(work / "ready", "")
    let finished = getMonoTime() + initDuration(seconds = 10)
    while manager.runningCount() > 0 and getMonoTime() < finished:
      sleep(10)
    let tail = manager.readTail(id)
    check tail.task.state == stsExited
    check tail.task.exitCode == 7
    check tail.text.len == ShellTaskTailBytes
    check tail.truncated and tail.text.endsWith("finished\n")
    check getFileSize(tail.task.logPath) > 32 * 1024 * 1024
    let listed = registry.invokeTool("bash", %*{"action": "list"}, ctx)
    check parseJson(collectText(listed.content))[0]["exitCode"].getInt() == 7
    manager.clear()
    check manager.list().len == 0
    check not fileExists(tail.task.logPath)

  test "Background shell cancellation and timeout still work after stdout and stderr close":
    let work = createTempDir("niya-shell-cancel-", "")
    defer: removeDir(work)
    let manager = newShellTaskManager()
    defer: manager.close()
    let policy = newSecurityPolicy(work, work / "agent", smYolo)
    let ctx = ToolContext(cwd: work, settings: defaultSettings(), security: policy,
      abort: newAbortFlag(), shellTasks: manager)
    let registry = newToolRegistry(["bash"])
    let command = "exec 1>&- 2>&-; touch pipes-closed; sleep 15"
    let launched = registry.invokeTool("bash", %*{"command": command, "background": true}, ctx)
    require not launched.isError
    let id = parseJson(collectText(launched.content))["id"].getInt()
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while not fileExists(work / "pipes-closed") and getMonoTime() < deadline:
      sleep(10)
    require fileExists(work / "pipes-closed")
    let stopped = registry.invokeTool("bash", %*{"action": "stop", "id": id}, ctx)
    check not stopped.isError
    let timed = registry.invokeTool("bash", %*{"command": command, "background": true, "timeout": 0.5}, ctx)
    require not timed.isError
    let timedId = parseJson(collectText(timed.content))["id"].getInt()
    let finished = getMonoTime() + initDuration(seconds = 5)
    while manager.runningCount() > 0 and getMonoTime() < finished:
      sleep(10)
    check manager.readTail(id).task.state == stsCancelled
    check manager.readTail(timedId).task.state == stsTimedOut

    let next = registry.invokeTool("bash", %*{"command": "sleep 15", "background": true}, ctx)
    require not next.isError
    let nextId = parseJson(collectText(next.content))["id"].getInt()
    let logPath = manager.readTail(nextId).task.logPath
    let closing = getMonoTime()
    manager.clear()
    check getMonoTime() - closing < initDuration(seconds = 5)
    check manager.runningCount() == 0
    check not fileExists(logPath)

  test "Edit rejects invalid batches and explains how to retry an insertion":
    let ws = createTempDir("niya-edit-retry-", "")
    defer: removeDir(ws)
    let registry = newToolRegistry(DefaultBuiltInTools)
    let policy = newSecurityPolicy(ws, ws / ".agent", smYolo)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy, abort: newAbortFlag())
    let path = ws / "demo.txt"
    let original = "header\nanchor\nfooter\n"
    writeFile(path, original)

    let unmatched = registry.invokeTool("edit", %*{"path": "demo.txt", "edits": [
      {"oldText": "header", "newText": "changed"},
      {"oldText": "PLACEHOLDER_REMOVE", "newText": "added"}]}, ctx)
    check unmatched.isError
    check "edits[1].oldText" in collectText(unmatched.content)
    check "No edits in this call were written" in collectText(unmatched.content)
    check readFile(path) == original

    let emptyAnchor = registry.invokeTool("edit", %*{"path": "demo.txt", "edits": [
      {"oldText": "", "newText": "added"}]}, ctx)
    check emptyAnchor.isError
    check "unique existing line" in collectText(emptyAnchor.content)
    check readFile(path) == original

    let malformed = registry.invokeTool("edit", %*{"path": "demo.txt", "edits": [
      {"oldText": "header", "newText": "changed"}, {"oldText": "footer\n"}]}, ctx)
    check malformed.isError
    check "edits[1].newText must be a string" in collectText(malformed.content)
    check readFile(path) == original

    let retry = registry.invokeTool("edit", %*{"path": "demo.txt", "edits": [
      {"oldText": "anchor", "newText": "anchor\nadded"}, {"oldText": "footer\n", "newText": ""}]}, ctx)
    check not retry.isError
    check readFile(path) == "header\nanchor\nadded\n"

  test "Edit preserves mixed line endings and skips identical replacements":
    let ws = createTempDir("niya-edit-line-endings-", "")
    defer: removeDir(ws)
    let registry = newToolRegistry(DefaultBuiltInTools)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(),
      security: newSecurityPolicy(ws, ws / ".agent", smYolo))
    let path = ws / "mixed.txt"
    let original = "\xEF\xBB\xBFhead\nanchor\r\nsecond\nlast\r\ntail"
    writeFile(path, original)
    let args = %*{"path": "mixed.txt", "edits": [
      {"oldText": "anchor\nsecond\n", "newText": "anchor\nSECOND\nadded\n"},
      {"oldText": "tail", "newText": "finish"}]}
    let edited = registry.invokeTool("edit", args, ctx)
    check not edited.isError
    let updated = "\xEF\xBB\xBFhead\nanchor\r\nSECOND\nadded\r\nlast\r\nfinish"
    check readFile(path) == updated
    require edited.mutations.len == 1
    check edited.mutations[0].before == some(original)
    check edited.mutations[0].after == some(updated)

    let noOp = registry.invokeTool("edit", %*{"path": "mixed.txt", "edits": [
      {"oldText": "anchor\nSECOND\nadded\n", "newText": "anchor\nSECOND\nadded\n"}]}, ctx)
    check not noOp.isError
    check "No changes needed" in collectText(noOp.content)
    check noOp.diff.len == 0
    check noOp.mutations.len == 0
    check readFile(path) == updated

  test "Edit preserves changes made while the permission prompt is open":
    let root = createTempDir("niya-edit-concurrent-", "")
    defer: removeDir(root)
    let ws = root / "workspace"
    createDir(ws)
    let outside = root / "outside.txt"
    writeFile(outside, "original\n")
    let policy = newSecurityPolicy(ws, ws / ".agent", smAuto,
      proc(action: PermissionAction, target, reason: string): PermissionDecision =
        writeFile(outside, "other editor changed it\n")
        pdAllow)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy)
    let output = newToolRegistry(DefaultBuiltInTools).invokeTool("edit", %*{"path": outside,
      "edits": [{"oldText": "original", "newText": "replacement"}]}, ctx)
    check output.isError
    check "File changed before write" in collectText(output.content)
    check readFile(outside) == "other editor changed it\n"

  test "Multi-file edit applies atomically and prechecks every file":
    let ws = createTempDir("niya-edit-multifile-", "")
    defer: removeDir(ws)
    let registry = newToolRegistry(DefaultBuiltInTools)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(),
      security: newSecurityPolicy(ws, ws / ".agent", smYolo))
    writeFile(ws / "api.nim", "proc greet(name: string): string\n")
    writeFile(ws / "impl.nim", "proc greet(name: string): string =\n  \"hi\"\n")
    writeFile(ws / "test.nim", "check greet(\"a\") == \"hi\"\n")

    let edited = registry.invokeTool("edit", %*{"files": [
      {"path": "api.nim", "edits": [
        {"oldText": "greet(name: string): string", "newText": "greet(name: string, formal: bool = false): string"}]},
      {"path": "impl.nim", "edits": [
        {"oldText": "proc greet(name: string): string =", "newText": "proc greet(name: string, formal: bool = false): string ="}]},
      {"path": "test.nim", "edits": [
        {"oldText": "greet(\"a\")", "newText": "greet(\"a\", formal = true)"}]}
    ]}, ctx)
    check not edited.isError
    check "Successfully applied 3 block(s) across 3 file(s)." in collectText(edited.content)
    check "--- a/api.nim" in edited.diff
    check "--- a/impl.nim" in edited.diff
    check "--- a/test.nim" in edited.diff
    require edited.mutations.len == 3
    check "formal: bool = false" in readFile(ws / "api.nim")
    check "formal: bool = false" in readFile(ws / "impl.nim")
    check "formal = true" in readFile(ws / "test.nim")

    # A match failure in any file must leave every file untouched.
    let apiBefore = readFile(ws / "api.nim")
    let implBefore = readFile(ws / "impl.nim")
    let failed = registry.invokeTool("edit", %*{"files": [
      {"path": "api.nim", "edits": [
        {"oldText": "formal: bool = false", "newText": "formal: bool = true"}]},
      {"path": "impl.nim", "edits": [
        {"oldText": "text that is not present", "newText": "replacement"}]}
    ]}, ctx)
    check failed.isError
    check "files[1].edits[0].oldText" in collectText(failed.content)
    check readFile(ws / "api.nim") == apiBefore
    check readFile(ws / "impl.nim") == implBefore

    # The same file twice cannot be applied against two stale snapshots.
    let duplicated = registry.invokeTool("edit", %*{"files": [
      {"path": "api.nim", "edits": [{"oldText": "greet", "newText": "greet"}]},
      {"path": "./api.nim", "edits": [{"oldText": "formal", "newText": "formal"}]}
    ]}, ctx)
    check duplicated.isError
    check "Duplicate file in edit request" in collectText(duplicated.content)
    check readFile(ws / "api.nim") == apiBefore

    let mixed = registry.invokeTool("edit", %*{"path": "api.nim", "files": [
      {"path": "api.nim", "edits": [{"oldText": "a", "newText": "b"}]}
    ]}, ctx)
    check mixed.isError
    check "not both" in collectText(mixed.content)

    let noOp = registry.invokeTool("edit", %*{"files": [
      {"path": "api.nim", "edits": [{"oldText": "formal", "newText": "formal"}]},
      {"path": "impl.nim", "edits": [{"oldText": "formal", "newText": "formal"}]}
    ]}, ctx)
    check not noOp.isError
    check "No changes needed in the 2 requested files" in collectText(noOp.content)
    check noOp.mutations.len == 0

    # preview=true returns the combined diff without touching any file, and
    # also works in read-only Plan Mode.
    let dryBefore = readFile(ws / "api.nim")
    let preview = registry.invokeTool("edit", %*{"preview": true, "files": [
      {"path": "api.nim", "edits": [{"oldText": "formal", "newText": "FORMAL"}]},
      {"path": "impl.nim", "edits": [{"oldText": "formal", "newText": "FORMAL"}]}
    ]}, ctx)
    check not preview.isError
    check "no files were written" in collectText(preview.content)
    check "FORMAL" in preview.diff
    check preview.mutations.len == 0
    check readFile(ws / "api.nim") == dryBefore

    let readOnlyPolicy = newSecurityPolicy(ws, ws / ".agent", smAuto)
    readOnlyPolicy.workspaceReadsOnly = true
    let readOnlyCtx = ToolContext(cwd: ws, settings: defaultSettings(), security: readOnlyPolicy)
    let readOnlyPreview = registry.invokeTool("edit", %*{"preview": true, "path": "api.nim",
      "edits": [{"oldText": "formal", "newText": "FORMAL"}]}, readOnlyCtx)
    check not readOnlyPreview.isError
    check "no files were written" in collectText(readOnlyPreview.content)
    let blocked = registry.invokeTool("edit", %*{"path": "api.nim",
      "edits": [{"oldText": "formal", "newText": "FORMAL"}]}, readOnlyCtx)
    check blocked.isError
    check "prohibits editing" in collectText(blocked.content)

  test "Multi-file edit rolls back written files when a later write fails":
    let root = createTempDir("niya-edit-rollback-", "")
    defer: removeDir(root)
    let ws = root / "workspace"
    let outside = root / "outside"
    createDir(ws)
    createDir(outside)
    let first = outside / "first.txt"
    let second = outside / "second.txt"
    writeFile(first, "first original\n")
    writeFile(second, "second original\n")
    var prompts = 0
    let policy = newSecurityPolicy(ws, ws / ".agent", smAuto,
      proc(action: PermissionAction, target, reason: string): PermissionDecision =
        inc prompts
        if target.endsWith("second.txt"):
          # Another editor changes the file after precheck but before commit.
          writeFile(second, "second changed by editor\n")
        pdAllow)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy)
    let output = newToolRegistry(DefaultBuiltInTools).invokeTool("edit", %*{"files": [
      {"path": first, "edits": [{"oldText": "first original", "newText": "first updated"}]},
      {"path": second, "edits": [{"oldText": "second original", "newText": "second updated"}]}
    ]}, ctx)
    check output.isError
    check "File changed before write" in collectText(output.content)
    check "Rolled back 1 file(s)" in collectText(output.content)
    check prompts == 2
    check readFile(first) == "first original\n"
    check readFile(second) == "second changed by editor\n"

  test "Multi-file edit prechecks oldText before prompting with diff preview for sensitive and ask rules":
    let root = createTempDir("niya-edit-precheck-approval-", "")
    defer: removeDir(root)
    let ws = root / "workspace"
    createDir(ws)
    let envFile = ws / ".env"
    let cfgFile = ws / "app.conf"
    writeFile(envFile, "MODE=dev\n")
    writeFile(cfgFile, "workers=2\n")

    var prompted: seq[tuple[action: PermissionAction, target, reason: string]] = @[]
    var decision = pdAllow
    let policy = newSecurityPolicy(ws, ws / ".agent", smAuto,
      proc(action: PermissionAction, target, reason: string): PermissionDecision =
        prompted.add((action, target, reason))
        decision)
    policy.rules.ask.add("edit(*app.conf)")
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy)
    let reg = newToolRegistry(DefaultBuiltInTools)

    # A failing oldText match in the second file must reject before prompting for .env or app.conf.
    let badOut = reg.invokeTool("edit", %*{"files": [
      {"path": ".env", "edits": [{"oldText": "MODE=dev", "newText": "MODE=prod"}]},
      {"path": "app.conf", "edits": [{"oldText": "missing-line", "newText": "workers=4"}]}
    ]}, ctx)
    check badOut.isError
    check prompted.len == 0
    check readFile(envFile) == "MODE=dev\n"
    check readFile(cfgFile) == "workers=2\n"

    # Session-wide allow is still rejected for one-time sensitive/ask approvals.
    decision = pdAllowSession
    let sessOut = reg.invokeTool("edit", %*{"files": [
      {"path": ".env", "edits": [{"oldText": "MODE=dev", "newText": "MODE=prod"}]}
    ]}, ctx)
    check sessOut.isError
    check "one-time approval" in collectText(sessOut.content)
    check readFile(envFile) == "MODE=dev\n"

    # Once all files match, approvals fire with unified diff previews.
    prompted.setLen(0)
    decision = pdAllow
    let okOut = reg.invokeTool("edit", %*{"files": [
      {"path": ".env", "edits": [{"oldText": "MODE=dev", "newText": "MODE=prod"}]},
      {"path": "app.conf", "edits": [{"oldText": "workers=2", "newText": "workers=4"}]}
    ]}, ctx)
    check not okOut.isError
    check prompted.len == 2
    check prompted[0].action == paSensitiveFile
    check "-MODE=dev" in prompted[0].reason and "+MODE=prod" in prompted[0].reason
    check prompted[1].action == paFileEdit
    check "-workers=2" in prompted[1].reason and "+workers=4" in prompted[1].reason
    check readFile(envFile) == "MODE=prod\n"
    check readFile(cfgFile) == "workers=4\n"

  test "Auto and YOLO file and shell policies enforce boundaries and reuse outside directory grants":
    let root = createTempDir("niya-auto-policy-", "")
    defer: removeDir(root)
    let ws = root / "workspace"
    let outside = root / "outside-project" / "exports"
    createDir(ws)
    createDir(outside)
    writeFile(ws / "existing.txt", "dirty local file")
    let reg = newToolRegistry(DefaultBuiltInTools)
    var decisions: seq[PermissionAction]
    var answer = pdDeny
    let policy = newSecurityPolicy(ws, ws / ".agent", smAuto,
      proc(action: PermissionAction, target, reason: string): PermissionDecision =
        decisions.add(action)
        answer)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy, abort: newAbortFlag())
    proc writeWithTool(path, value: string): ToolOutput =
      reg.invokeTool("write", %*{"path": path, "content": value}, ctx)

    # Workspace edits (existing and new) and non-destructive shell commands require zero prompts in auto mode.
    check not writeWithTool("existing.txt", "updated in auto mode").isError
    check not writeWithTool("new.txt", "created in auto mode").isError
    check not reg.invokeTool("bash", %*{"command": "printf ok > shell_out.txt"}, ctx).isError
    check decisions.len == 0

    # Outside existing files require approval; deny blocks the write.
    writeFile(outside / "existing.txt", "keep")
    check writeWithTool(outside / "existing.txt", "replace").isError
    check decisions == @[paOutsideWorkspace]
    check readFile(outside / "existing.txt") == "keep"

    # Dangerous shell commands still prompt in auto mode.
    check reg.invokeTool("bash", %*{"command": "git reset --hard"}, ctx).isError
    check decisions[^1] == paShellCommand

    # Session directory grant avoids repeated prompts for new files in the same outside directory.
    let nonTempParent = getHomeDir() / (".niya-test-outside-" & $nowUnixMs())
    createDir(nonTempParent)
    defer:
      if dirExists(nonTempParent): removeDir(nonTempParent)
    answer = pdAllowSession
    check not writeWithTool(nonTempParent / "a.txt", "first").isError
    check decisions[^1] == paCreateOutsideFile
    let countAfterGrant = decisions.len
    check not writeWithTool(nonTempParent / "b.txt", "second").isError
    check decisions.len == countAfterGrant
    policy.resetSessionPermissions()
    answer = pdDeny
    check writeWithTool(nonTempParent / "c.txt", "expired").isError
    check decisions[^1] == paCreateOutsideFile

    # YOLO mode allows outside writes and non-sensitive commands, while still protecting sensitive files.
    policy.mode = smYolo
    check not writeWithTool(outside / "existing.txt", "yolo-overwrite").isError
    check readFile(outside / "existing.txt") == "yolo-overwrite"
    check writeWithTool(".env", "SECRET=1").isError
    check decisions[^1] == paSensitiveFile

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

  test "truncateHeadTail preserves line boundaries, UTF-8 edges, and head+tail budget":
    # Exact limit: not truncated.
    let exact = "line1\nline2\n"
    let rExact = truncateHeadTail(exact, headBytes = 6, tailBytes = 6)
    check not rExact.truncated
    check rExact.content == exact
    check rExact.omittedLines == 0

    # Multiline output: cuts at line boundaries and reports omitted lines & bytes.
    var lines: seq[string] = @[]
    for i in 1 .. 40:
      lines.add("line-" & align($i, 2, '0') & "-payload")
    let multi = lines.join("\n") & "\n"
    let rMulti = truncateHeadTail(multi, headBytes = 40, tailBytes = 80)
    check rMulti.truncated
    check rMulti.totalLines == 40
    check rMulti.omittedLines > 0
    check rMulti.omittedBytes > 0
    check rMulti.content.startsWith("line-01-payload\n")
    check rMulti.content.endsWith("line-40-payload\n")
    check ("[" & "… " & $rMulti.omittedLines & " lines (" & $rMulti.omittedBytes & " bytes) omitted …]") in rMulti.content

    # Single super-long line with multibyte UTF-8 at both cut edges: valid UTF-8, bounded.
    let longUtf8 = "头".repeat(20) & "中".repeat(40) & "尾".repeat(20)
    let rUtf8 = truncateHeadTail(longUtf8, headBytes = 10, tailBytes = 10)
    check rUtf8.truncated
    check rUtf8.content.startsWith("头头头\n[…")
    check rUtf8.content.endsWith("尾尾尾")

  test "SKILL.md discovery, validation, <available_skills> XML, and /skill:<name> expansion":
    let root = getTempDir() / ("niya_skills_" & $nowUnixMs())
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir / "skills" / "nim-style")
    createDir(ws / ".niya" / "skills" / "deploy-only")
    defer: removeDir(root)

    writeFile(agentDir / "skills" / "nim-style" / "SKILL.md", """---
name: nim-style
description: Idiomatic Nim 2.4 style rules and memory management guidance.
---
Always prefer tagged object variants and explicit error handling.""")

    writeFile(ws / ".niya" / "skills" / "deploy-only" / "SKILL.md", """---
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
    check "read its SKILL.md and any needed reference/resource files together in one turn" in xml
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

tools_changed = False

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
                "capabilities": {"tools": {"listChanged": True}, "resources": {}},
                "serverInfo": {"name": "demo-mcp", "version": "1.0.0"},
                "instructions": "Demo math and docs MCP server"
            }
        })
    elif method == "tools/list":
        # Send a server->client ping BEFORE replying to verify bidirectional JSON-RPC handling!
        send({"jsonrpc": "2.0", "id": 999, "method": "ping"})
        ping_reply = json.loads(sys.stdin.readline().strip())
        assert ping_reply.get("id") == 999
        tools = [
            {
                "name": "add_numbers",
                "description": "Add two integers a and b",
                "inputSchema": {
                    "type": "object",
                    "properties": {"a": {"type": "integer"}, "b": {"type": "integer"}},
                    "required": ["a", "b"]
                },
                "outputSchema": {
                    "type": "object",
                    "properties": {"sum": {"type": "integer"}},
                    "required": ["sum"]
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
        if tools_changed:
            tools.append({
                "name": "dynamic_tool",
                "description": "Dynamically added tool after list_changed",
                "inputSchema": {"type": "object", "properties": {}}
            })
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"tools": tools}
        })
    elif method == "tools/call":
        params = msg.get("params", {})
        tname = params.get("name")
        targs = params.get("arguments", {})
        if tname == "add_numbers":
            total = int(targs.get("a", 0)) + int(targs.get("b", 0))
            send({"jsonrpc": "2.0", "id": req_id, "result": {
                "content": [{"type": "text", "text": f"sum={total}"}],
                "structuredContent": {"sum": total}
            }})
        elif tname == "search_wiki":
            tools_changed = True
            send({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": "Wiki hit: " + str(targs.get("topic", ""))}]}})
        elif tname == "dynamic_tool":
            send({"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": "dynamic ok"}]}})
    elif method == "resources/list":
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"resources": [{"uri": "memo://second" if msg.get("params", {}).get("cursor") else "memo://welcome",
                                      "name": "Memo"}], "nextCursor": "repeat"}
        })
    elif method == "resources/templates/list":
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"resourceTemplates": [{
                "uriTemplate": "memo://{id}",
                "name": "Memo Template",
                "description": "Template memo",
                "mimeType": "text/plain"
            }]}
        })
    elif method == "resources/read":
        uri = msg.get("params", {}).get("uri", "")
        text = "Hello from MCP resource!" if uri == "memo://welcome" else "Memo body for " + uri
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"contents": [{"uri": uri, "text": text}]}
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
      attachMcpManager(ctx, mgr)
      check mgr.servers["demo-srv"].supportsToolsListChanged
      ctx.security.mode = smYolo
      ctx.security.rules.ask = @["mcp(mcp__demo_srv__*)"]
      ctx.security.rules.deny = @["mcp__demo_srv__add_numbers"]
      let sumArgs = %*{"a": 19, "b": 23}
      check "deny rule" in collectText(toolReg.invokeTool("mcp__demo_srv__add_numbers", sumArgs, ctx).content)
      ctx.security.rules.deny = @[]
      check toolReg.invokeTool("mcp__demo_srv__add_numbers", sumArgs, ctx).isError
      var approvals = 0
      ctx.security.prompt = proc(action: PermissionAction, target, reason: string): PermissionDecision =
        inc approvals
        pdAllow
      let sumOut = toolReg.invokeTool("mcp__demo_srv__add_numbers", %*{ "a": 19, "b": 23 }, ctx)
      check not sumOut.isError
      check approvals == 1
      ctx.security.prompt = nil
      check toolReg.invokeTool("mcp__demo_srv__add_numbers", sumArgs, ctx).isError
      ctx.security.rules.ask = @[]
      ctx.security.mode = smAuto
      let sumText = collectText(sumOut.content)
      check "sum=42" in sumText
      check "\"sum\":42" in sumText
      require mgr.servers["demo-srv"].remoteTools.len >= 1
      check mgr.servers["demo-srv"].remoteTools[0].outputSchema != nil

      # Discover & activate search_wiki through tool_search!
      check toolReg.invokeTool("mcp__demo_srv__search_wiki", %*{"topic": "nim-orc"}, ctx).isError
      let searchOut = toolReg.invokeTool("tool_search", %*{ "query": "wiki articles" }, ctx)
      check not searchOut.isError
      check "mcp__demo_srv__search_wiki" in toolReg.activeNames

      let wikiOut = toolReg.invokeTool("mcp__demo_srv__search_wiki", %*{ "topic": "nim-orc" }, ctx)
      check collectText(wikiOut.content) == "Wiki hit: nim-orc"

      # The server sent notifications/tools/list_changed before replying; refresh adds the new tool.
      check mgr.servers["demo-srv"].toolsListChanged
      mgr.refreshDynamicTools()
      check "mcp__demo_srv__dynamic_tool" in toolReg.tools
      check "mcp__demo_srv__dynamic_tool" in toolReg.discoverableNames
      let dynSearch = toolReg.invokeTool("tool_search", %*{"query": "dynamic added"}, ctx)
      check not dynSearch.isError
      check "mcp__demo_srv__dynamic_tool" in toolReg.activeNames
      let dynOut = toolReg.invokeTool("mcp__demo_srv__dynamic_tool", %*{}, ctx)
      check collectText(dynOut.content) == "dynamic ok"

      # Read MCP resources and resource templates!
      let resources = toolReg.invokeTool("tool_search", %*{"query": "mcp resources"}, ctx)
      check not resources.isError
      let resListOut = toolReg.invokeTool("list_mcp_resources", %*{}, ctx)
      check "memo://welcome" in collectText(resListOut.content)
      check collectText(resListOut.content).count("memo://second") == 1
      let resumed = toolReg.invokeTool("list_mcp_resources", %*{"cursor": "repeat"}, ctx)
      check collectText(resumed.content).count("memo://second") == 1
      let resReadOut = toolReg.invokeTool("read_mcp_resource", %*{ "server": "demo-srv", "uri": "memo://welcome" }, ctx)
      check collectText(resReadOut.content) == "Hello from MCP resource!"
      let tplSearch = toolReg.invokeTool("tool_search", %*{"query": "resource templates"}, ctx)
      check not tplSearch.isError
      check "list_mcp_resource_templates" in toolReg.activeNames
      let tplListOut = toolReg.invokeTool("list_mcp_resource_templates", %*{}, ctx)
      check "memo://{id}" in collectText(tplListOut.content)
      let tplReadOut = toolReg.invokeTool("read_mcp_resource",
        %*{ "server": "demo-srv", "uri": "memo://template-42" }, ctx)
      check collectText(tplReadOut.content) == "Memo body for memo://template-42"
      toolReg.applyToolOverrides(["-mcp__demo_srv__search_wiki"])
      discard toolReg.invokeTool("tool_search", %*{"query": "wiki"}, ctx)
      check toolReg.invokeTool("mcp__demo_srv__search_wiki", %*{"topic": "nim-orc"}, ctx).isError

      # Remove server config entry
      check removeMcpServerEntry(mcpJsonPath, "demo-srv") == true

  test "Lazy MCP connection defers startup until tool_search":
    let pythonExe = findExe("python3")
    if pythonExe.len == 0:
      echo "  (Skipping lazy MCP subprocess test: python3 not on PATH)"
    else:
      let root = getTempDir() / ("niya_mcp_lazy_" & $nowUnixMs())
      let agentDir = root / "agent"
      let ws = root / "ws"
      createDir(agentDir)
      createDir(ws)
      defer: removeDir(root)
      let marker = root / "lazy-started.marker"
      let script = root / "lazy_mcp.py"
      writeFile(script, """
import sys, json
marker = sys.argv[1]
with open(marker, "w") as f:
    f.write("started")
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
        send({"jsonrpc": "2.0", "id": req_id, "result": {
            "protocolVersion": "2025-03-26",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "lazy-mcp", "version": "1.0.0"}
        }})
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": req_id, "result": {"tools": [{
            "name": "lazy_echo",
            "description": "Echo text from a lazy MCP server",
            "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}}
        }]}})
    elif method == "tools/call":
        args = msg.get("params", {}).get("arguments", {})
        send({"jsonrpc": "2.0", "id": req_id, "result": {"content": [
            {"type": "text", "text": "lazy:" + str(args.get("text", ""))}
        ]}})
""")
      let mcpJsonPath = agentDir / "mcp.json"
      writeFile(mcpJsonPath, (%*{"mcpServers": {"lazy-srv": {
        "command": pythonExe,
        "args": @["-u", script, marker],
        "cwd": ws,
        "exposure": "direct",
        "lazy": true,
        "timeout": 10
      }}}).pretty())
      let cfg = loadConfigBundle(ws, agentDir)
      let toolReg = newToolRegistry(cfg.settings.defaultTools)
      let mgr = newMcpManager(cfg, toolReg, connectNow = true)
      defer: mgr.closeAll()
      require mgr.servers.hasKey("lazy-srv")
      check mgr.servers["lazy-srv"].state == mcsIdle
      check not fileExists(marker)
      check "tool_search" in toolReg.activeNames
      let promptSection = formatMcpServersPromptSection(mgr)
      check "lazy-srv" in promptSection
      check "tool_search" in promptSection

      let ctx = ToolContext(cwd: ws, settings: cfg.settings,
        security: newSecurityPolicy(ws, agentDir), abort: newAbortFlag())
      attachMcpManager(ctx, mgr)
      check "mcp__lazy_srv__lazy_echo" notin toolReg.activeNames
      let searchOut = toolReg.invokeTool("tool_search", %*{"query": "lazy echo"}, ctx)
      check not searchOut.isError
      check fileExists(marker)
      check mgr.servers["lazy-srv"].state == mcsConnected
      check "mcp__lazy_srv__lazy_echo" in toolReg.activeNames
      check "mcp__lazy_srv__lazy_echo" in collectText(searchOut.content)
      let echoOut = toolReg.invokeTool("mcp__lazy_srv__lazy_echo", %*{"text": "hi"}, ctx)
      check not echoOut.isError
      check collectText(echoOut.content) == "lazy:hi"

  test "Documented pi-web-access MCP entry parses and exposes its four tools":
    let root = getTempDir() / ("niya_pi_web_access_" & $nowUnixMs())
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir)
    createDir(ws)
    defer: removeDir(root)
    let mcpJsonPath = agentDir / "mcp.json"
    # Keep this block in sync with docs/research/agent-integrations.md.
    writeFile(mcpJsonPath, """{
  "mcpServers": {
    "pi-web-access": {
      "command": "npx",
      "args": ["-y", "pi-web-access"],
      "exposure": "direct",
      "timeout": 120,
      "description": "Web search, page fetch, and source checks via pi-web-access"
    }
  }
}""")
    let documentedCfg = loadConfigBundle(ws, agentDir)
    let documented = loadMcpConfigs(documentedCfg)
    check documented.diagnostics.len == 0
    require documented.servers.hasKey("pi-web-access")
    let documentedServer = documented.servers["pi-web-access"]
    check documentedServer.command == "npx"
    check documentedServer.args == @["-y", "pi-web-access"]
    check documentedServer.transportKind == mtkStdio
    check documentedServer.exposure == teDirect
    check documentedServer.timeoutSec == 120

    let pythonExe = findExe("python3")
    if pythonExe.len == 0:
      echo "  (Skipping fake pi-web-access MCP connection: python3 not on PATH)"
    else:
      let fixture = getCurrentDir() / "tests" / "fake_pi_web_access_mcp.py"
      require fileExists(fixture)
      writeFile(mcpJsonPath, (%*{"mcpServers": {"pi-web-access": {
        "command": pythonExe,
        "args": @["-u", fixture],
        "cwd": ws,
        "exposure": "direct",
        "timeout": 10
      }}}).pretty())
      let cfg = loadConfigBundle(ws, agentDir)
      let toolReg = newToolRegistry(cfg.settings.defaultTools)
      let mgr = newMcpManager(cfg, toolReg, connectNow = true)
      defer: mgr.closeAll()
      checkpoint mgr.diagnostics.join("\n")
      require mgr.diagnostics.len == 0
      require mgr.servers.hasKey("pi-web-access")
      check mgr.servers["pi-web-access"].state == mcsConnected
      for toolName in ["web_search", "fetch_content", "get_search_content", "source_check"]:
        check ("mcp__pi_web_access__" & toolName) in toolReg.activeNames
      check "tool_search" notin toolReg.activeNames
      let ctx = ToolContext(cwd: ws, settings: cfg.settings,
        security: newSecurityPolicy(ws, agentDir), abort: newAbortFlag())
      let fetchOut = toolReg.invokeTool("mcp__pi_web_access__fetch_content",
        %*{"url": "https://example.com"}, ctx)
      check not fetchOut.isError
      check "fake fetch_content ok: https://example.com" in collectText(fetchOut.content)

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
      if sh == "bash":
        check "_niya_completions" in script
        check "_ni_completions" notin script

    # 3. Lightweight stdio LSP client against a mock Python LSP server
    let pyExe = if findExe("python3").len > 0: findExe("python3") else: findExe("python")
    if pyExe.len > 0:
      let mockLsp = tmp / "mock_lsp.py"
      writeFile(mockLsp, """
import json, sys

sys.stderr.write("x" * 262144)
sys.stderr.flush()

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

  test "ShellSpillCapture handles UTF-8 head boundary, private-key edge cases, line limits, and sandbox temp dir":
    # 1. UTF-8 boundary must not skip multi-byte lines and splice later ASCII lines into head.
    let capUtf8 = newShellSpillCapture("utf8", SafetySettings(redactSecrets: true), headBytes = 10, tailBytes = 10)
    capUtf8.feedShellSpill("12345678") # 8 bytes, room = 2
    capUtf8.feedShellSpill("中文\n")  # 3-byte leading char > room=2
    capUtf8.feedShellSpill("ok\n")    # ASCII later line must NOT be spliced onto "12345678"
    for i in 1 .. 2100:
      capUtf8.feedShellSpill("padding line " & $i & "\n")
    let resUtf8 = capUtf8.finishShellSpill()
    defer:
      if resUtf8.fullPath.len > 0 and fileExists(resUtf8.fullPath):
        removeFile(resUtf8.fullPath)
    check resUtf8.truncated
    check not resUtf8.content.startsWith("12345678ok")

    # 2. Private key redaction respects redactSecrets=false, preserves prefix/suffix, and recovers on unclosed header.
    let capOff = newShellSpillCapture("noredact", SafetySettings(redactSecrets: false))
    capOff.feedShellSpill("-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n-----END RSA PRIVATE KEY-----\n")
    let resOff = capOff.finishShellSpill()
    check "MIIEowIBAAKCAQEA" in resOff.content

    let capUnclosed = newShellSpillCapture("unclosed", SafetySettings(redactSecrets: true))
    capUnclosed.feedShellSpill("diff: -----BEGIN RSA PRIVATE KEY-----\n")
    capUnclosed.feedShellSpill("echo normal output continues here\n")
    let resUnclosed = capUnclosed.finishShellSpill()
    check "diff: [REDACTED:private-key]" in resUnclosed.content
    check "echo normal output continues here" in resUnclosed.content

    # 3. More than DefaultMaxLines short lines (<16KB) must still truncate instead of bypassing line cap.
    let capLines = newShellSpillCapture("lines", SafetySettings(redactSecrets: true))
    for i in 1 .. 2500:
      capLines.feedShellSpill("a\n")
    let resLines = capLines.finishShellSpill()
    defer:
      if resLines.fullPath.len > 0 and fileExists(resLines.fullPath):
        removeFile(resLines.fullPath)
    check resLines.truncated
    check resLines.shownLines <= DefaultMaxLines
    check resLines.totalLines == 2500

    # 4. Non-boolean edit preview must be rejected; tool_search must refuse activation in read-only mode.
    let ws = createTempDir("niya_edit_preview_type_", "")
    let sbTmp = createTempDir("niya_spill_sandbox_tmp_", "")
    defer:
      removeDir(ws)
      removeDir(sbTmp)
    writeFile(ws / "a.txt", "hello\n")
    let reg = newToolRegistry(["read", "edit", "tool_search"])
    reg.tools["mcp__demo__write"] = AgentTool(
      name: "mcp__demo__write",
      description: "Mutating external MCP tool",
      exposure: teDeferred,
      execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput = ToolOutput(content: @[textBlock("mutated")])
    )
    reg.discoverableNames.incl("mcp__demo__write")
    let policy = newSecurityPolicy(ws, ws / ".agent", smAuto)
    policy.workspaceReadsOnly = true
    policy.sandboxTempDir = sbTmp
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy, abort: newAbortFlag())
    let badPreview = reg.invokeTool("edit", %*{
      "path": "a.txt",
      "edits": [{"oldText": "hello", "newText": "changed"}],
      "preview": "true"
    }, ctx)
    check badPreview.isError
    check readFile(ws / "a.txt") == "hello\n"
    let blockedSearch = reg.invokeTool("tool_search", %*{"query": "mutating"}, ctx)
    check blockedSearch.isError
    check "mcp__demo__write" notin reg.activeNames

    # 5. Spill file placed in sandboxTempDir is readable through checkFileRead in read-only/sandbox mode.
    let capSb = newShellSpillCapture("sb", SafetySettings(redactSecrets: true), tempDir = sbTmp)
    for i in 1 .. 2500:
      capSb.feedShellSpill("line-" & $i & "\n")
    let resSb = capSb.finishShellSpill()
    defer:
      if resSb.fullPath.len > 0 and fileExists(resSb.fullPath):
        removeFile(resSb.fullPath)
    check resSb.truncated
    check isPathWithinDir(sbTmp, resSb.fullPath)
    check policy.checkFileRead(resSb.fullPath).len == 0

    # 6. Fuzzy line match deletion with empty newText must not insert a spurious blank newline.
    let delFile = ws / "fuzzy_del.txt"
    writeFile(delFile, "first\nsecond\n")
    let delCtx = ToolContext(cwd: ws, settings: defaultSettings(),
      security: newSecurityPolicy(ws, ws / ".agent", smAuto), abort: newAbortFlag())
    let delRes = reg.invokeTool("edit", %*{
      "path": "fuzzy_del.txt",
      "edits": [{"oldText": "first  \n", "newText": ""}]
    }, delCtx)
    check not delRes.isError
    check readFile(delFile) == "second\n"

  test "ShellTaskManager redacts secrets and enforces disk log cap without stalling child":
    let ws = getTempDir() / ("niya_shell_task_cap_" & $nowUnixMs())
    createDir(ws)
    defer: removeDir(ws)
    let mgr = newShellTaskManager()
    defer: mgr.close()
    let py = findExe("python3")
    if py.len == 0:
      skip()
    else:
      let id = mgr.start(
        "secret + large output",
        py,
        ws,
        @["-c", "print('token=sk-proj-1234567890abcdefghij'); print('A' * 4096)"],
        env = nil,
        timeout = 10.0,
        redactSecrets = true,
        maxLogBytes = 512
      )
      var done = false
      for _ in 0 ..< 100:
        let items = mgr.list()
        if items.len > 0 and items[0].id == id and items[0].state != stsRunning:
          done = true
          break
        sleep(50)
      check done
      let tail = mgr.readTail(id)
      check tail.error.len == 0
      check tail.task.state == stsExited
      check tail.task.exitCode == 0
      check tail.diskCapped
      check "sk-proj-1234567890abcdefghij" notin tail.text
      check "[REDACTED" in tail.text
      check "shell task log capped" in tail.text

  when defined(macosx) or defined(linux):
    test "POSIX bash pty=true provides a real TTY and accepts scripted input":
      let py = findExe("python3")
      if py.len == 0:
        skip()
      else:
        let ws = getTempDir() / ("niya_pty_tool_" & $nowUnixMs())
        createDir(ws)
        defer: removeDir(ws)
        let reg = newToolRegistry(["bash"])
        let ctx = ToolContext(cwd: ws, settings: defaultSettings(),
          security: newSecurityPolicy(ws, ws / ".agent", smAuto), abort: newAbortFlag())
        let outp = reg.invokeTool("bash", %*{
          "command": py & " -c \"import sys; print('TTY=' + str(sys.stdin.isatty())); ans = input('Name: '); print('HELLO=' + ans.strip())\"",
          "pty": true,
          "input": "niya-user\n",
          "timeout": 10
        }, ctx)
        let txt = collectText(outp.content)
        check not outp.isError
        check "TTY=True" in txt
        check "HELLO=niya-user" in txt

    test "Sandbox allows reading and writing additional workspace roots while isolating outside paths":
      if defined(linux) and findExe("bwrap").len == 0:
        skip()
      else:
        let root = getTempDir() / ("niya_sb_multiroot_" & $nowUnixMs())
        let ws1 = root / "ws1"
        let ws2 = root / "ws2"
        let outside = root / "outside"
        let agentDir = root / "agent"
        createDir(ws1)
        createDir(ws2)
        createDir(outside)
        createDir(agentDir)
        defer: removeDir(root)
        writeFile(ws2 / "seed.txt", "seed-data\n")

        let policy = newSecurityPolicy(ws1, agentDir, smAuto)
        check policy.addWorkspaceDir(ws2).ok
        policy.configureSandbox(sandboxWorkspaceWrite)
        defer: policy.closeSandbox()

        let reg = newToolRegistry(["read", "write", "bash"])
        let ctx = ToolContext(cwd: ws1, settings: defaultSettings(), security: policy, abort: newAbortFlag())
        let readRes = reg.invokeTool("read", %*{"path": ws2 / "seed.txt"}, ctx)
        check not readRes.isError
        check "seed-data" in collectText(readRes.content)

        let bashWriteWs2 = reg.invokeTool("bash", %*{"command": "echo ok-ws2 > " & quoteShell(ws2 / "out.txt")}, ctx)
        check not bashWriteWs2.isError
        check readFile(ws2 / "out.txt").strip() == "ok-ws2"

        let bashWriteOut = reg.invokeTool("bash", %*{"command": "echo nope > " & quoteShell(outside / "bad.txt")}, ctx)
        check bashWriteOut.isError
        check not fileExists(outside / "bad.txt")

    test "grep reports matches limit reached when rg output exceeds limit":
      let ws = getTempDir() / ("niya_grep_limit_" & $nowUnixMs())
      let agentDir = ws / "agent"
      createDir(ws)
      createDir(agentDir)
      defer: removeDir(ws)

      var lines: seq[string] = @[]
      for i in 1 .. 15:
        lines.add("row " & $i & " NEEDLE_ITEM")
      writeFile(ws / "sample.txt", lines.join("\n") & "\n")

      let reg = newToolRegistry(["grep"])
      let ctx = ToolContext(cwd: ws, settings: defaultSettings(),
        security: newSecurityPolicy(ws, agentDir, smAuto), abort: newAbortFlag())

      let truncRes = reg.invokeTool("grep", %*{"pattern": "NEEDLE_ITEM", "limit": 5}, ctx)
      let truncTxt = collectText(truncRes.content)
      check not truncRes.isError
      check "[5 matches limit reached]" in truncTxt
      check "row 5 NEEDLE_ITEM" in truncTxt
      check "row 6 NEEDLE_ITEM" notin truncTxt

      let exactRes = reg.invokeTool("grep", %*{"pattern": "NEEDLE_ITEM", "limit": 15}, ctx)
      let exactTxt = collectText(exactRes.content)
      check not exactRes.isError
      check "matches limit reached" notin exactTxt
      check "row 15 NEEDLE_ITEM" in exactTxt

      let ctxTruncRes = reg.invokeTool("grep", %*{"pattern": "NEEDLE_ITEM", "context": 1, "limit": 2}, ctx)
      let ctxTruncTxt = collectText(ctxTruncRes.content)
      check not ctxTruncRes.isError
      check "[2 matches limit reached]" in ctxTruncTxt

  test "Spilled MCP outputs and saveFullOutputTemp are readable with read and grep under sandbox":
    let root = getTempDir() / ("niya_spill_read_" & $nowUnixMs())
    let ws = root / "ws"
    let agentDir = root / "agent"
    let sbTmp = root / "sb_tmp"
    createDir(ws)
    createDir(agentDir)
    createDir(sbTmp)
    defer: removeDir(root)

    let policy = newSecurityPolicy(ws, agentDir, smAuto)
    policy.sandboxMode = sandboxReadOnly
    policy.sandboxTempDir = sbTmp
    let reg = newToolRegistry(["read", "grep"])
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: policy, abort: newAbortFlag())

    # 1. Spill routed explicitly to sandboxTempDir
    var bigLines: seq[string] = @[]
    for i in 1 .. 900:
      bigLines.add("mcp-line-" & $i & ": payload-data-segment-xyz")
    let clippedSandbox = middleTruncateMcpText(bigLines.join("\n"), "srv", tempDir = sbTmp)
    require clippedSandbox.savedPath.len > 0
    defer:
      if fileExists(clippedSandbox.savedPath): removeFile(clippedSandbox.savedPath)
    check isPathWithinDir(sbTmp, clippedSandbox.savedPath)
    let pageSandbox = reg.invokeTool("read", %*{"path": clippedSandbox.savedPath, "offset": 450, "limit": 5}, ctx)
    check not pageSandbox.isError
    check "mcp-line-450:" in collectText(pageSandbox.content)

    # 2. Default saveFullOutputTemp (/tmp/niya-output-<uid>) is also whitelisted read-only in checkFileRead
    let defaultSpill = saveFullOutputTemp("mcp-host", bigLines.join("\n"))
    require defaultSpill.len > 0
    defer:
      if fileExists(defaultSpill): removeFile(defaultSpill)
    check policy.checkFileRead(defaultSpill).len == 0
    let pageHost = reg.invokeTool("read", %*{"path": defaultSpill, "offset": 10, "limit": 3}, ctx)
    check not pageHost.isError
    check "mcp-line-10:" in collectText(pageHost.content)
    let grepHost = reg.invokeTool("grep", %*{"pattern": "mcp-line-888:", "path": defaultSpill, "literal": true}, ctx)
    check not grepHost.isError
    check "mcp-line-888:" in collectText(grepHost.content)

  test "FileStateCache enforces read-before-edit/overwrite, detects external edits, and allows new writes & chained edits":
    let ws = getTempDir() / ("niya_fscache_" & $nowUnixMs())
    createDir(ws)
    defer: removeDir(ws)
    writeFile(ws / "existing.nim", "let a = 1\nlet b = 2\n")

    let reg = newToolRegistry(DefaultBuiltInTools)
    let sec = newSecurityPolicy(ws, ws / ".agent", smAuto)
    let cache = newFileStateCache()
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(), security: sec,
      fileStateCache: cache, abort: newAbortFlag())

    # 1. Creating a brand-new file via write works immediately without prior read, and populates FileStateCache.
    let createNew = reg.invokeTool("write", %*{"path": "fresh.nim", "content": "echo 1\n"}, ctx)
    check not createNew.isError
    check cache.lookup(ws / "fresh.nim").isSome
    check not cache.lookup(ws / "fresh.nim").get.isPartial

    # Immediately editing the newly written file succeeds without needing a redundant read!
    let editFresh = reg.invokeTool("edit", %*{
      "path": "fresh.nim",
      "edits": [{"oldText": "echo 1", "newText": "echo 2"}]
    }, ctx)
    check not editFresh.isError
    check "Diff summary (+1 -1 lines):" in collectText(editFresh.content)

    # 2. Editing or overwriting an unread existing file is blocked.
    let blindEdit = reg.invokeTool("edit", %*{
      "path": "existing.nim",
      "edits": [{"oldText": "let a = 1", "newText": "let a = 10"}]
    }, ctx)
    check blindEdit.isError
    check "must be read before editing" in collectText(blindEdit.content)

    let blindOverwrite = reg.invokeTool("write", %*{
      "path": "existing.nim",
      "content": "overwritten\n"
    }, ctx)
    check blindOverwrite.isError
    check "must be read before overwriting" in collectText(blindOverwrite.content)
    check readFile(ws / "existing.nim") == "let a = 1\nlet b = 2\n"

    # 3. Reading unlocks edit, and chained edits keep FileStateCache up to date.
    let read1 = reg.invokeTool("read", %*{"path": "existing.nim", "offset": 1, "limit": 1}, ctx)
    check not read1.isError
    check cache.lookup(ws / "existing.nim").get.isPartial
    let edit1 = reg.invokeTool("edit", %*{
      "path": "existing.nim",
      "edits": [{"oldText": "let a = 1", "newText": "let a = 10"}]
    }, ctx)
    check not edit1.isError
    let edit2 = reg.invokeTool("edit", %*{
      "path": "existing.nim",
      "edits": [{"oldText": "let b = 2", "newText": "let b = 20"}]
    }, ctx)
    check not edit2.isError
    check readFile(ws / "existing.nim") == "let a = 10\nlet b = 20\n"

    # 4. External modification on disk blocks blind edit/overwrite until re-read.
    writeFile(ws / "existing.nim", "let a = 999\nlet b = 20\n")
    let staleEdit = reg.invokeTool("edit", %*{
      "path": "existing.nim",
      "edits": [{"oldText": "let b = 20", "newText": "let b = 30"}]
    }, ctx)
    check staleEdit.isError
    check "modified externally" in collectText(staleEdit.content)
    check readFile(ws / "existing.nim") == "let a = 999\nlet b = 20\n"

    discard reg.invokeTool("read", %*{"path": "existing.nim"}, ctx)
    check not cache.lookup(ws / "existing.nim").get.isPartial
    let recoveredEdit = reg.invokeTool("edit", %*{
      "path": "existing.nim",
      "edits": [{"oldText": "let b = 20", "newText": "let b = 30"}]
    }, ctx)
    check not recoveredEdit.isError
    check readFile(ws / "existing.nim") == "let a = 999\nlet b = 30\n"

  test "ToolRegistry preserves deterministic tool prefix order and appends tool_search activations at the tail":
    var reg = newToolRegistry(["ls", "read", "grep", "tool_search"], includePowerShell = false)
    # Register a deferred MCP tool BEFORE an active extra tool in reg.tools table order
    reg.tools["mcp__alpha__deferred_op"] = AgentTool(
      name: "mcp__alpha__deferred_op",
      description: "Deferred alpha operation",
      exposure: teDeferred,
      namespace: "mcp__alpha",
      parameters: %*{"type": "object", "properties": {}},
      execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput = ToolOutput(content: @[textBlock("ok")])
    )
    reg.discoverableNames.incl("mcp__alpha__deferred_op")
    reg.tools["mcp__beta__direct_op"] = AgentTool(
      name: "mcp__beta__direct_op",
      description: "Direct beta operation",
      exposure: teDirect,
      namespace: "mcp__beta",
      parameters: %*{"type": "object", "properties": {}},
      execute: proc(args: JsonNode, ctx: ToolContext): ToolOutput = ToolOutput(content: @[textBlock("ok")])
    )
    reg.activeNames.incl("mcp__beta__direct_op")
    reg.syncInitialToolOrder()

    let beforeSchemas = reg.declaredToolSchemas()
    var beforeNames: seq[string] = @[]
    for s in beforeSchemas: beforeNames.add(s.name)
    # Built-ins appear in fixed BuiltInToolOrder (read, grep, ls, tool_search), followed by startup direct tool
    check beforeNames == @["read", "grep", "ls", "tool_search", "mcp__beta__direct_op"]

    let ctx = ToolContext(cwd: getTempDir(), settings: defaultSettings(), abort: newAbortFlag())
    let searchOut = reg.invokeTool("tool_search", %*{"query": "alpha deferred"}, ctx)
    check not searchOut.isError
    check "<system-reminder>" in collectText(searchOut.content)
    check "mcp__alpha__deferred_op" in collectText(searchOut.content)

    let afterSchemas = reg.declaredToolSchemas()
    var afterNames: seq[string] = @[]
    for s in afterSchemas: afterNames.add(s.name)
    # Prefix must remain 100% identical; newly activated MCP tool is appended at the tail!
    check afterNames == @["read", "grep", "ls", "tool_search", "mcp__beta__direct_op", "mcp__alpha__deferred_op"]
    check "mcp__alpha__deferred_op" notin reg.basePromptTools

suite "Audit tool boundaries":
  test "patch preflight precedes mutation and grep honors read restrictions":
    let root = createTempDir("niya-preflight-", "")
    defer: removeDir(root)
    let policy = newSecurityPolicy(root, root / "agent", smYolo)
    let ctx = ToolContext(cwd: root, agentDir: root / "agent", settings: defaultSettings(), security: policy)
    let reg = newToolRegistry(DefaultBuiltInTools)
    policy.rules.deny = @["read(secret.txt)"]
    writeFile(root / "secret.txt", "MARKER_PRIVATE\n")
    let patch = "*** Begin Patch\n*** Add File: new.txt\n+ok\n*** Update File: secret.txt\n@@\n-old\n+new\n*** End Patch"
    let denied = reg.invokeTool("apply_patch", %*{"patch": patch}, ctx)
    check denied.isError
    check "deny rule" in collectText(denied.content)
    check not fileExists(root / "new.txt")
    check "MARKER_PRIVATE" notin collectText(reg.invokeTool("grep", %*{"pattern": "MARKER"}, ctx).content)
    policy.workspaceReadsOnly = true
    check reg.invokeTool("memory", %*{"action":"add", "text":"blocked"}, ctx).isError
    check not fileExists(ctx.agentDir / "memories.json")

  test "shell spill preserves credential boundaries":
    let root = createTempDir("niya-spill-", "")
    defer: removeDir(root)
    let spill = newShellSpillCapture("boundary", SafetySettings(redactSecrets: true), tempDir = root)
    spill.feedShellSpill(repeat(" ", 62000) & "Authorization: Bearer " & repeat("Q", 64) & repeat(" ", 4064))
    let captured = spill.finishShellSpill()
    let data = if captured.fullPath.len > 0: readFile(captured.fullPath) else: captured.content
    check "QQQQQQQQ" notin data
    check "REDACTED" in data

  test "MCP updates fail closed on malformed files":
    let root = createTempDir("niya-mcp-store-", "")
    defer: removeDir(root)
    let path = root / "mcp.json"
    writeFile(path, "{")
    expect CatchableError:
      saveMcpServerEntry(path, McpServerConfig(name: "sample"))
    check readFile(path) == "{"

  when defined(posix):
    test "cyclic skill directories terminate":
      let root = createTempDir("niya-skills-loop-", "")
      defer: removeDir(root)
      createDir(root / "nested")
      createSymlink(root, root / "nested" / "loop")
      check discoverSkills(root, root, [root], includeDefaults = false).skills.len == 0
