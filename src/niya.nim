# CLI entry point for `niya` coding agent (`niya`, `niya mcp ...`, `niya auth ...`).

import std/[json, options, os, strutils, tables]
import ./niya/[types, config, trust, provider, tools, mcp, session, agent, terminal_io, tui, rpc, acp, serve, sandbox, subagents, subagent_profiles, subagent_worker, file_snapshots, rewind, checkpoint, utf8, release_info, cli_options, doctor, browser, shell_tasks]

proc printCliHelp() =
  stdout.writeLine("""
niya v""" & NiyaVersion & """ — Minimal, extensible coding agent in Nim (Pi config compatible)

Usage:
  niya [options] [--] [@files...] [prompt...]
  niya <command> [options]

Examples:
  niya                                     Start interactive TUI
  niya "Explain @src/niya.nim"             Start TUI and send an initial prompt
  niya -- "--flag-like prompt"             Pass prompt text starting with '-' or matching a command
  niya -p "Summarize git diff"             Run once, print final reply, and exit
  niya -c                                  Continue most recent session in this directory
  niya serve --port 4096                   Start local HTTP API + SSE server

Commands:
  serve         Start local HTTP API + SSE server
  auth          Manage provider API credentials (login, logout, check)
  mcp           Manage MCP servers and OAuth (list, add, remove, login, logout, enable, disable, reconnect)
  browser       Manage agent-browser connection, profile, and login
  log           Show the session tree for a workspace session
  rewind        Rewind conversation branch and tracked files (or recover a journal)
  checkpoint    Export or import portable session checkpoints
  doctor        Check environment, auth, sandbox, TLS, browser, and MCP
  completions   Generate bash, zsh, or fish shell completions

Mode & Output:
  -p, --print                      Run prompt once, print final assistant text, and exit
      --mode <text|json|rpc>       Interface: text (default), json (JSONL events), rpc (JSONL RPC)
      --acp                        Run ACP v1/v2 over stdio for editors (`niya --acp --help`)
      --no-alt-screen              Use the terminal's regular scrollback in interactive mode
      --max-turns <N>              Limit agent turns per run (exit code 3; unlimited by default)
      --max-cost <USD>             Stop run when total USD cost reaches this limit (exit code 4)
      --timeout <seconds>          Wall-clock run timeout in seconds (exit code 5)
      --output-schema <path|json>  Validate final headless output against a JSON Schema (exit code 6)
      --output-file <path>         Write final headless output atomically to file
      --goal <condition>           Arm a verified completion goal for this run

Model & Credentials:
  -m, --model <pattern>            Select model (`provider/id` or pattern, optional `:thinking` suffix)
      --provider <name>            Select provider (`deepseek`, `anthropic`, `openai`, `google`, or custom ID)
      --api-key <key>              Runtime API key override (not written to disk)
      --thinking <level>           Reasoning effort: off, minimal, low, medium, high, xhigh, max
      --list-models [filter]       List configured providers and models, then exit

Session:
  -c, --continue                   Continue most recent session for current directory
  -r, --resume                     Interactively pick a session to resume
      --session <id|path>          Open session by file path or ID prefix
      --session-id <id>            Continue or create the session with this ID in this workspace
      --fork <id|path>             Fork an existing session into a new session
      --session-dir <dir>          Override session storage root directory
      --no-session                 Run in-memory without writing session JSONL
  -n, --name <title>               Set session display title

Tools & Context:
  -t,  --tools <list>              Comma-separated tool allowlist or `+tool,-tool` deltas
  -nt, --no-tools                  Disable all tools
       --subagents                 Enable parallel subagents for this run
       --no-mcp                    Skip connecting MCP servers for this run
       --skill <path>              Load extra skill file or directory (repeatable)
  -ns, --no-skills                 Disable automatic skill discovery
       --prompt-template <path>    Load extra prompt template file or directory (repeatable)
  -np, --no-prompt-templates       Disable automatic prompt template discovery
  -nc, --no-context-files          Disable AGENTS.md / CLAUDE.md discovery
       --system-prompt <text|file> Replace base system prompt
       --append-system-prompt <v>  Append text or file contents to system prompt (repeatable)

Permissions & Workspace:
  -a,  --approve                   Trust project .pi / .agents configuration for this run
  -na, --no-approve                Ignore project .pi / .agents configuration for this run
       --security <auto|yolo>      Permission policy: auto (default) or yolo
       --yolo                      Alias for --security yolo
       --sandbox <mode>            Process sandbox: off (default), read-only, workspace-write
       --add-dir <dir>             Authorize an additional workspace root directory (repeatable)
       --agent-dir <dir>           Override ~/.pi/agent directory

General:
  -v, --version                    Print version and exit
  -h, --help                       Print help and exit

Run `niya <command> --help` or `niya --acp --help` for command-specific options.""")

proc hasHelpFlagBeforeDash(args: openArray[string]): bool =
  for a in args:
    if a == "--":
      return false
    if a in ["-h", "--help"]:
      return true
  false

proc printAuthHelp() =
  stdout.writeLine("""Usage:
  niya auth login <provider> [--api-key <key>] [--agent-dir <dir>]
  niya auth logout <provider> [--agent-dir <dir>]
  niya auth check --provider <provider> [--json] [--agent-dir <dir>]

Options:
      --provider <name>   Provider ID (may also be passed positionally)
      --api-key <key>     API key value (or !command / $ENV_VAR); prompts securely if omitted
      --json              Emit machine-readable JSON for `check`
      --agent-dir <dir>   Override ~/.pi/agent directory""")

proc printMcpHelp() =
  stdout.writeLine("""Usage:
  niya mcp list [--json] [--agent-dir <dir>]
  niya mcp add <name> [options] (--url <url> | -- <cmd> [args...])
  niya mcp remove <name> [-l|--local] [--agent-dir <dir>]
  niya mcp login <name> [--no-browser] [-a|--approve] [--agent-dir <dir>]
  niya mcp logout <name> [-a|--approve] [--agent-dir <dir>]
  niya mcp enable|disable <name> [--tool <tool-name>] [-a|--approve] [--agent-dir <dir>]
  niya mcp reconnect <name> [-a|--approve] [--agent-dir <dir>]

Options for `add`:
  -l, --local                       Write to .pi/mcp.json instead of ~/.pi/agent/mcp.json
      --url <url>                   Streamable HTTP MCP endpoint URL
      --exposure <mode>             Tool exposure: codemode (default) or direct
      --lazy                        Defer connecting until first tool_search or resource read
      --description <text>          Human-readable server description
      --env KEY=VAL                 Environment variable for stdio server (repeatable)
      --header KEY=VAL              HTTP header for HTTP server (repeatable)
      --bearer-token-env-var <VAR>  Add Authorization: Bearer ${VAR} header""")

proc printLogHelp() =
  stdout.writeLine("""Usage:
  niya log [--session <id|path>] [--session-dir <dir>] [--agent-dir <dir>] [--json]

Options:
      --session <id|path>   Inspect a specific session (defaults to most recent for cwd)
      --session-dir <dir>   Override session storage root directory
      --agent-dir <dir>     Override ~/.pi/agent directory
      --json                Emit session tree as JSON""")

proc printRewindHelp() =
  stdout.writeLine("""Usage:
  niya rewind <entry-id> [--session <id|path>] [--no-files] [--force] [--dry-run] [--json]
  niya rewind recover [status|resume|rollback|clear] [--session <id|path>] [--force] [--json]

Options:
      --session <id|path>   Target a specific session (defaults to most recent for cwd)
      --session-dir <dir>   Override session storage root directory
      --agent-dir <dir>     Override ~/.pi/agent directory
      --no-files            Move the conversation branch without restoring tracked files
      --force               Overwrite files modified outside Niya
      --dry-run             Preview file actions without modifying disk or branch
      --json                Emit machine-readable JSON""")

proc printCheckpointHelp() =
  stdout.writeLine("""Usage:
  niya checkpoint export <session> <dir> [--cwd <dir>] [--session-dir <dir>] [--agent-dir <dir>] [--json]
  niya checkpoint import <dir> [--force] [--cwd <dir>] [--session-dir <dir>] [--agent-dir <dir>] [--json]

Options:
      --cwd <dir>           Resolve session lookup and target workspace against <dir>
      --force               Overwrite an existing session with the same ID on import
      --session-dir <dir>   Override session storage root directory
      --agent-dir <dir>     Override ~/.pi/agent directory
      --json                Emit machine-readable JSON""")

proc printDoctorHelp() =
  stdout.writeLine("""Usage:
  niya doctor [--json] [--check-mcp] [--agent-dir <dir>]

Options:
      --json                Emit diagnostics as JSON
      --check-mcp           Actively connect and probe configured MCP servers
      --agent-dir <dir>     Override ~/.pi/agent directory""")

proc readTextOrFileArg(val, cwd: string): string =
  let candidate = resolvePathFrom(val, cwd)
  if fileExists(candidate):
    try:
      return stripUtf8Bom(readFile(candidate))
    except CatchableError:
      return val
  val

# Subcommand: `niya auth ...`

proc runAuthSubcommand(args: seq[string]): int =
  if args.len == 0 or hasHelpFlagBeforeDash(args):
    printAuthHelp()
    return 0
  let action = args[0].toLowerAscii()
  var providerId = ""
  var explicitKey = ""
  var asJson = false
  var agentDirOv = ""

  var i = 1
  while i < args.len:
    let a = args[i]
    case a
    of "--provider":
      providerId = optionValue(args, i)
    of "--api-key":
      explicitKey = optionValue(args, i)
    of "--agent-dir":
      agentDirOv = optionValue(args, i)
    of "--json":
      asJson = true
    else:
      if not a.startsWith("-") and providerId.len == 0:
        providerId = a
    inc i

  let cfg = loadConfigBundle(getCurrentDir(), agentDirOv, projectTrusted = false, loadContext = false)
  let reg = newProviderRegistry(cfg)

  case action
  of "login":
    if providerId.len == 0:
      stderr.writeLine("Usage: niya auth login <provider> [--api-key <key>]")
      return 1
    var keyVal = explicitKey.strip()
    if keyVal.len == 0:
      stdout.write("API key for '" & providerId & "': ")
      stdout.flushFile()
      if not readSecretTerminalLine(keyVal):
        return 1
      keyVal = keyVal.strip()
    if keyVal.len == 0:
      stderr.writeLine("Error: empty API key")
      return 1
    saveApiKeyCredential(cfg.agentDir, providerId, keyVal)
    stdout.writeLine("Saved API key for '" & providerId & "' in " & (cfg.agentDir / "auth.json"))
    return 0
  of "logout":
    if providerId.len == 0:
      stderr.writeLine("Usage: niya auth logout <provider>")
      return 1
    discard removeStoredCredential(cfg.agentDir, providerId)
    stdout.writeLine("Removed stored credentials (if any) for '" & providerId & "'")
    return 0
  of "check":
    if providerId.len == 0:
      stderr.writeLine("Usage: niya auth check --provider <provider> [--json]")
      return 2
    let resolved = reg.resolveProviderApiKey(cfg, providerId)
    let status = if resolved.isSome: "ready" else: "not_ready"
    if asJson:
      stdout.writeLine(encodeJsonUtf8(%*{ "provider": providerId, "status": status }))
    else:
      stdout.writeLine(status)
    return (if resolved.isSome: 0 else: 1)
  else:
    stderr.writeLine("Unknown auth command: " & action)
    return 1

# Subcommand: `niya mcp ...`

proc runMcpSubcommand(args: seq[string]): int =
  if args.len == 0 or hasHelpFlagBeforeDash(args):
    printMcpHelp()
    return 0
  let action = args[0].toLowerAscii()
  let cwd = getCurrentDir()

  case action
  of "list":
    var asJson = false
    var agentDirOv = ""
    var i = 1
    while i < args.len:
      if args[i] == "--json": asJson = true
      elif args[i] == "--agent-dir": agentDirOv = optionValue(args, i)
      inc i
    let agentDir = getAgentDir(agentDirOv)
    let trusted = resolveProjectTrust(cwd, agentDir, ptmAsk)
    let cfg = loadConfigBundle(cwd, agentDir, projectTrusted = trusted, loadContext = false)
    let toolReg = newToolRegistry(cfg.settings.defaultTools)
    let mgr = newMcpManager(cfg, toolReg, connectNow = true)
    defer: mgr.closeAll()

    var hasFailure = cfg.diagnostics.len > 0 or mgr.diagnostics.len > 0
    if asJson:
      var arr = newJArray()
      for name, sess in mgr.servers.pairs:
        if sess.config.enabled and sess.state != mcsConnected and
            not (sess.config.lazy and sess.state == mcsIdle):
          hasFailure = true
        var tArr = newJArray()
        for rt in sess.remoteTools:
          tArr.add(%*{ "name": rt.rawName, "qualifiedName": rt.qualifiedName, "exposure": $rt.effectiveExposure })
        arr.add(%*{
          "name": name,
          "state": $sess.state,
          "transport": $sess.config.transportKind,
          "exposure": $sess.config.exposure,
          "lazy": sess.config.lazy,
          "source": sess.config.source,
          "tools": tArr,
          "error": sess.lastError,
          "errorKind": $sess.failureKind
        })
      stdout.writeLine(encodeJsonUtf8(%*{ "servers": arr, "diagnostics": mgr.diagnostics }))
    else:
      if mgr.servers.len == 0:
        stdout.writeLine("No MCP servers configured.")
      for name, sess in mgr.servers.pairs:
        if sess.config.enabled and sess.state != mcsConnected and
            not (sess.config.lazy and sess.state == mcsIdle):
          hasFailure = true
        stdout.writeLine(name & " (" & $sess.config.transportKind & ", " & sess.config.source & "): " &
                         $sess.state & " — " & $sess.remoteTools.len & " tool(s), exposure=" & $sess.config.exposure &
                         (if sess.config.lazy: ", lazy" else: ""))
        if sess.lastError.len > 0:
          stdout.writeLine("  " & $sess.failureKind & ": " & sess.lastError)
        for rt in sess.remoteTools:
          stdout.writeLine("  - " & rt.qualifiedName & " [" & $rt.effectiveExposure & "]")
      for d in mgr.diagnostics:
        stderr.writeLine("warning: " & d)
    return (if hasFailure: 1 else: 0)

  of "login", "logout", "enable", "disable", "reconnect":
    if args.len < 2 or not isValidServerName(args[1]):
      stderr.writeLine("Usage: niya mcp " & action & " <server-name>")
      return 1
    var agentDirOverride, tool: string
    var noBrowser, approve = false
    var i = 2
    while i < args.len:
      case args[i]
      of "--agent-dir", "--tool":
        let flag = args[i]
        let value = optionValue(args, i)
        if flag == "--agent-dir": agentDirOverride = value
        else: tool = value
      of "--no-browser": noBrowser = true
      of "-a", "--approve": approve = true
      else:
        stderr.writeLine("Unknown MCP option " & args[i])
        return 1
      inc i
    let agentDir = getAgentDir(agentDirOverride)
    let trusted = resolveProjectTrust(cwd, agentDir, ptmAsk, cliOverride = (if approve: some(true) else: none(bool)))
    let cfg = loadConfigBundle(cwd, agentDir, projectTrusted = trusted, loadContext = false)
    try:
      let config = findMcpConfig(cfg, args[1])
      case action
      of "login":
        signInMcp(cfg, config, openBrowser = not noBrowser, announce = proc(url: string) =
          stdout.writeLine("Authorize in a browser: " & url)
          stdout.flushFile())
        stdout.writeLine("Signed in to MCP server '" & config.name & "'.")
      of "logout":
        signOutMcp(cfg, config)
        stdout.writeLine("Removed stored MCP credentials for '" & config.name & "'.")
      of "enable", "disable":
        setMcpEnabled(cfg, config, action == "enable", tool)
        let target = if tool.len > 0: config.name & "/" & tool else: config.name
        stdout.writeLine(action.capitalizeAscii() & "d " & target & ".")
      of "reconnect":
        let session = McpServerSession(config: config)
        session.connectServer(cfg)
        defer: session.closeServer()
        if session.state != mcsConnected:
          stderr.writeLine("MCP reconnect failed: " & (if session.lastError.len > 0: session.lastError else: $session.state))
          return 1
        stdout.writeLine("Connected to MCP server '" & config.name & "'.")
      else: discard
    except CatchableError as e:
      stderr.writeLine(e.msg)
      return 1
    return 0

  of "add":
    if args.len < 2:
      stderr.writeLine("Usage: niya mcp add <name> [options] [--url <url> | -- <command> <args...>]")
      return 1
    let srvName = args[1]
    if not isValidServerName(srvName):
      stderr.writeLine("Invalid server name '" & srvName & "': use letters, digits, '_', or '-'")
      return 1

    var localScope = false
    var agentDirOv = ""
    var url = ""
    var exposure = teCodemode
    var lazyFlag = false
    var desc = ""
    var envMap = initTable[string, string]()
    var hdrMap = initTable[string, string]()
    var cmdParts: seq[string] = @[]
    var afterDash = false

    var i = 2
    while i < args.len:
      let a = args[i]
      if afterDash:
        cmdParts.add(a)
        inc i
        continue
      case a
      of "--":
        afterDash = true
      of "-l", "--local":
        localScope = true
      of "--agent-dir":
        agentDirOv = optionValue(args, i)
      of "--url":
        url = optionValue(args, i)
      of "--exposure":
        exposure = parseToolExposure(optionValue(args, i))
      of "--lazy":
        lazyFlag = true
      of "--description":
        desc = optionValue(args, i)
      of "--env":
        let kv = optionValue(args, i)
        let eq = kv.find('=')
        if eq > 0: envMap[kv[0 ..< eq]] = kv[eq + 1 .. ^1]
      of "--header":
        let kv = optionValue(args, i)
        let eq = kv.find('=')
        if eq > 0: hdrMap[kv[0 ..< eq]] = kv[eq + 1 .. ^1]
      of "--bearer-token-env-var":
        hdrMap["Authorization"] = "Bearer ${" & optionValue(args, i) & "}"
      else:
        cmdParts.add(a)
      inc i

    if url.len == 0 and cmdParts.len == 0:
      stderr.writeLine("Error: specify either `--url <https://...>` or `-- <command> [args...]`")
      return 1

    let targetFile = if localScope:
      cwd / ProjectConfigDirName / "mcp.json"
    else:
      getAgentDir(agentDirOv) / "mcp.json"

    let srvCfg = McpServerConfig(
      name: srvName,
      transportKind: (if url.len > 0: mtkHttp else: mtkStdio),
      command: (if cmdParts.len > 0: cmdParts[0] else: ""),
      args: (if cmdParts.len > 1: cmdParts[1 .. ^1] else: @[]),
      cwd: cwd,
      envRaw: envMap,
      url: url,
      headersRaw: hdrMap,
      timeoutSec: 60,
      enabled: true,
      lazy: lazyFlag,
      exposure: exposure,
      toolExposure: initOrderedTable[string, ToolExposure](),
      description: desc
    )
    saveMcpServerEntry(targetFile, srvCfg)
    stdout.writeLine("Saved MCP server '" & srvName & "' to " & targetFile)
    return 0

  of "remove":
    if args.len < 2:
      stderr.writeLine("Usage: niya mcp remove <name> [-l|--local]")
      return 1
    let srvName = args[1]
    var localScope = false
    var agentDirOv = ""
    var i = 2
    while i < args.len:
      if args[i] in ["-l", "--local"]: localScope = true
      elif args[i] == "--agent-dir": agentDirOv = optionValue(args, i)
      inc i
    let targetFile = if localScope:
      cwd / ProjectConfigDirName / "mcp.json"
    else:
      getAgentDir(agentDirOv) / "mcp.json"
    if removeMcpServerEntry(targetFile, srvName):
      stdout.writeLine("Removed MCP server '" & srvName & "' from " & targetFile)
      return 0
    stderr.writeLine("MCP server '" & srvName & "' not found in " & targetFile)
    return 1

  else:
    stderr.writeLine("Unknown mcp command: " & action)
    return 1

# Subcommands: session log, file rewind, checkpoints

proc cliSessionsRoot(cwd, agentDirOv, sessionDirOv: string): string =
  let agentDir = getAgentDir(agentDirOv)
  let cfg = loadConfigBundle(cwd, agentDir, projectTrusted = false, loadContext = false)
  resolveSessionsRoot(cfg, sessionDirOv)

proc cliSessionPath(sessionsRoot, cwd, spec: string): string =
  if spec.strip().len > 0:
    let found = findSessionByIdOrPath(sessionsRoot, cwd, spec.strip())
    if found.isNone:
      raise newException(IOError, "Session not found: " & spec)
    return found.get
  let sessions = listSessions(sessionsRoot, cwd)
  if sessions.len == 0:
    raise newException(IOError, "No saved sessions for this workspace.")
  sessions[0].filePath

proc runLogSubcommand(args: seq[string]): int =
  var sessionSpec, agentDirOv, sessionDirOv = ""
  var asJson = false
  var i = 0
  while i < args.len:
    case args[i]
    of "--session": sessionSpec = optionValue(args, i)
    of "--session-dir": sessionDirOv = optionValue(args, i)
    of "--agent-dir": agentDirOv = optionValue(args, i)
    of "--json": asJson = true
    of "-h", "--help":
      printLogHelp()
      return 0
    else:
      stderr.writeLine("Unknown log option: " & args[i])
      return 1
    inc i
  let cwd = normalizedPath(getCurrentDir())
  try:
    let sessionsRoot = cliSessionsRoot(cwd, agentDirOv, sessionDirOv)
    let path = cliSessionPath(sessionsRoot, cwd, sessionSpec)
    let sm = loadSessionFile(path, persist = false)
    defer: sm.close()
    if asJson:
      stdout.writeLine(encodeJsonUtf8(sessionTreeToJson(sm)))
    else:
      stdout.writeLine("Session " & sm.id)
      stdout.writeLine("File    " & sm.filePath)
      stdout.writeLine("Cwd     " & sm.cwd)
      let items = sm.buildSessionTreeItems()
      if items.len == 0:
        stdout.writeLine("(empty)")
      for item in items:
        var line = "  ".repeat(min(8, item.depth)) & "[" & item.entryId & "] " &
          item.roleLabel & "  " & item.preview
        if item.isActivePath:
          line.add("  ●")
        if item.isCurrentLeaf:
          line.add("  ← leaf")
        stdout.writeLine(line)
    return 0
  except CatchableError as e:
    stderr.writeLine("Error: " & e.msg)
    return 1

proc runRewindSubcommand(args: seq[string]): int =
  var sessionSpec, agentDirOv, sessionDirOv = ""
  var positionals: seq[string] = @[]
  var noFiles, force, dryRun, asJson = false
  var i = 0
  while i < args.len:
    case args[i]
    of "--session": sessionSpec = optionValue(args, i)
    of "--session-dir": sessionDirOv = optionValue(args, i)
    of "--agent-dir": agentDirOv = optionValue(args, i)
    of "--no-files": noFiles = true
    of "--force": force = true
    of "--dry-run": dryRun = true
    of "--json": asJson = true
    of "-h", "--help":
      printRewindHelp()
      return 0
    else:
      if args[i].startsWith("-"):
        stderr.writeLine("Unknown rewind option: " & args[i])
        return 1
      positionals.add(args[i].strip())
    inc i
  if positionals.len == 0:
    stderr.writeLine("Usage: niya rewind <entry-id> [--session <id|path>] [--no-files] [--force] [--dry-run]")
    stderr.writeLine("       niya rewind recover [status|resume|rollback|clear] [--session <id|path>] [--force] [--json]")
    return 1
  let cwd = normalizedPath(getCurrentDir())
  try:
    let sessionsRoot = cliSessionsRoot(cwd, agentDirOv, sessionDirOv)
    let path = cliSessionPath(sessionsRoot, cwd, sessionSpec)
    let sm = loadSessionFile(path, persist = true)
    defer: sm.close()

    if positionals[0].toLowerAscii() == "recover":
      let action = if positionals.len >= 2: positionals[1].toLowerAscii() else: "status"
      case action
      of "status":
        let info = inspectRewindJournal(sm)
        if asJson:
          stdout.writeLine(encodeJsonUtf8(journalInfoToJson(info)))
        elif not info.pending:
          stdout.writeLine("No pending rewind journal.")
        else:
          stdout.writeLine("Pending rewind journal: " & info.path)
          stdout.writeLine("  Status : " & info.status)
          if info.targetEntryId.len > 0:
            stdout.writeLine("  Target : " & info.targetEntryId)
          if info.startedAt.len > 0:
            stdout.writeLine("  Started: " & info.startedAt)
          stdout.writeLine("Run `niya rewind recover resume` or `niya rewind recover rollback`.")
        return 0
      of "clear":
        let cleared = clearPendingRewindJournal(sm)
        if asJson:
          stdout.writeLine(encodeJsonUtf8(%*{"cleared": cleared}))
        elif cleared:
          stdout.writeLine("Cleared pending rewind journal.")
        else:
          stdout.writeLine("No pending rewind journal to clear.")
        return 0
      of "resume", "retry", "rollback", "abort":
        let mode = if action in ["resume", "retry"]: rrmResume else: rrmRollback
        let rw = recoverRewindJournal(sm, mode, force = force)
        if asJson:
          stdout.writeLine(encodeJsonUtf8(resultToJson(rw)))
        else:
          stdout.writeLine((if mode == rrmResume: "Resume rewind to " else: "Rollback rewind for ") &
            (if rw.targetEntryId.len > 0: rw.targetEntryId else: sm.leafId))
          for file in rw.files:
            stdout.writeLine("  " & $file.status & "  " & file.displayPath &
              (if file.reason.len > 0: " — " & file.reason else: ""))
          if mode == rrmResume:
            stdout.writeLine(if rw.branchMoved: "Branch moved to " & rw.targetEntryId
                             else: "Branch was not moved.")
          elif rw.errorMessage.len == 0:
            stdout.writeLine("Rolled back tracked files and cleared rewind journal.")
          if rw.errorMessage.len > 0:
            stderr.writeLine("Error: " & rw.errorMessage)
            return 1
        for file in rw.files:
          if file.status == rfsFailed:
            return 1
        return 0
      else:
        stderr.writeLine("Unknown rewind recover action: " & action & " (expected status, resume, rollback, or clear)")
        return 1

    if positionals.len > 1:
      stderr.writeLine("Unexpected rewind argument: " & positionals[1])
      return 1
    let entryId = positionals[0]
    if not sm.indexById.hasKey(entryId):
      stderr.writeLine("Unknown session entry: " & entryId)
      return 1

    let outcome = executeRewind(sm, entryId, moveFiles = not noFiles,
      force = force, dryRun = dryRun)
    if outcome.pendingJournal.pending:
      stderr.writeLine("Warning: a previous rewind did not finish (" &
        outcome.pendingJournal.status & "). Journal: " & outcome.pendingJournal.path)
    let rw = outcome.result
    let plan = outcome.plan
    let hasPlan = outcome.hasPlan

    if asJson:
      stdout.writeLine(encodeJsonUtf8(resultToJson(rw)))
    else:
      let prefix = if dryRun: "Rewind plan for " else: "Rewind to "
      var suffix = ""
      if hasPlan:
        suffix = " (" & planSummary(plan) & ")"
      stdout.writeLine(prefix & entryId & suffix)
      for file in rw.files:
        stdout.writeLine("  " & $file.status & "  " & file.displayPath &
          (if file.reason.len > 0: " — " & file.reason else: ""))
      if not dryRun:
        stdout.writeLine(if rw.branchMoved: "Branch moved to " & entryId
                         else: "Branch was not moved.")
      if rw.errorMessage.len > 0:
        stderr.writeLine("Error: " & rw.errorMessage)
        return 1
    for file in rw.files:
      if file.status == rfsFailed:
        return 1
    return 0
  except CatchableError as e:
    stderr.writeLine("Error: " & e.msg)
    return 1

proc runCheckpointSubcommand(args: seq[string]): int =
  if args.len == 0 or hasHelpFlagBeforeDash(args):
    printCheckpointHelp()
    return 0
  let action = args[0].toLowerAscii()
  var agentDirOv, sessionDirOv, cwdOv = ""
  var force, asJson = false
  var positional: seq[string] = @[]
  var i = 1
  while i < args.len:
    case args[i]
    of "--agent-dir": agentDirOv = optionValue(args, i)
    of "--session-dir": sessionDirOv = optionValue(args, i)
    of "--cwd": cwdOv = optionValue(args, i)
    of "--force": force = true
    of "--json": asJson = true
    of "-h", "--help":
      printCheckpointHelp()
      return 0
    else:
      if args[i].startsWith("-"):
        stderr.writeLine("Unknown checkpoint option: " & args[i])
        return 1
      positional.add(args[i])
    inc i

  let baseCwd = normalizedPath(getCurrentDir())
  let cwd = if cwdOv.len > 0: normalizedPath(resolvePathFrom(cwdOv, baseCwd)) else: baseCwd
  try:
    let sessionsRoot = cliSessionsRoot(cwd, agentDirOv, sessionDirOv)
    case action
    of "export":
      if positional.len < 2:
        stderr.writeLine("Usage: niya checkpoint export <session> <dir>")
        return 1
      let path = cliSessionPath(sessionsRoot, cwd, positional[0])
      let outDir = resolvePathFrom(positional[1], cwd)
      let sm = loadSessionFile(path, persist = false)
      defer: sm.close()
      let res = exportCheckpoint(sm, openFileSnapshotStore(sm), outDir)
      if asJson:
        stdout.writeLine(encodeJsonUtf8(%*{
          "sessionId": res.sessionId,
          "path": res.path,
          "bytes": res.sessionBytes,
          "blobs": res.blobs,
          "redactedSession": res.redactedSession,
          "skippedSecrets": res.skippedSecrets
        }))
      else:
        stdout.writeLine("Exported session " & res.sessionId & " to " & res.path)
        stdout.writeLine("  " & $res.sessionBytes & " session bytes, " & $res.blobs & " snapshot blob(s)")
        if res.redactedSession:
          stdout.writeLine("  Session text was redacted for known secret patterns.")
        if res.skippedSecrets.len > 0:
          stdout.writeLine("  Skipped " & $res.skippedSecrets.len & " snapshot blob(s) containing secrets.")
      return 0
    of "import":
      if positional.len < 1:
        stderr.writeLine("Usage: niya checkpoint import <dir> [--force]")
        return 1
      let dir = resolvePathFrom(positional[0], cwd)
      let res = importCheckpoint(dir, sessionsRoot, cwd, force)
      if asJson:
        stdout.writeLine(encodeJsonUtf8(%*{
          "sessionId": res.sessionId,
          "originalSessionId": res.originalSessionId,
          "sessionPath": res.sessionPath,
          "renamed": res.renamed
        }))
      else:
        stdout.writeLine("Imported session " & res.sessionId & " into " & res.sessionPath)
        if res.renamed:
          stdout.writeLine("  Renamed from " & res.originalSessionId & " because that ID already exists.")
      return 0
    else:
      stderr.writeLine("Unknown checkpoint command: " & action)
      return 1
  except CatchableError as e:
    stderr.writeLine("Error: " & e.msg)
    return 1

# Subcommand: `niya browser ...`

proc printBrowserUsage() =
  stdout.writeLine("""Usage:
  niya browser status [--json] [--agent-dir <dir>]
  niya browser mode [<mode>] [--cdp <port|url>] [--json]
  niya browser cdp [<port|url>] [--json]
  niya browser headed [on|off] [--json]
  niya browser profile-dir [<dir>|clear] [--json]
  niya browser executable-path [<path>|clear] [--json]
  niya browser env [--json]
  niya browser connect [--timeout <seconds>] [--json]
  niya browser login [url] [--json]
  niya browser reset [--json]
  niya browser debug [--json]

Modes:
  auto-connect  Attach to the user's running Chrome/Edge via remote debugging (default)
  profile       Use the dedicated persistent profile, or CDP when the login window is open
  cdp           Attach to an explicit CDP target (default port 9222)
  isolated      Launch an isolated ephemeral browser per session

The agent-browser CLI receives AGENT_BROWSER_* variables and <agent-dir>/bin on
PATH in bash/powershell tool calls and `!` shell commands. Browser automation
requires an unsandboxed run.""")

proc runBrowserSubcommand(args: seq[string]): int =
  if args.len == 0 or args[0] in ["-h", "--help"]:
    printBrowserUsage()
    return 0
  var positionals: seq[string] = @[]
  var agentDirOv = ""
  var asJson = false
  var cdpFlag = ""
  var timeoutSec = 30.0
  var i = 0
  while i < args.len:
    case args[i]
    of "--agent-dir":
      agentDirOv = optionValue(args, i)
    of "--json":
      asJson = true
    of "--cdp":
      cdpFlag = optionValue(args, i)
    of "--timeout":
      let raw = optionValue(args, i)
      let parsed = try: parseFloat(raw) except ValueError: -1.0
      if parsed <= 0.0:
        stderr.writeLine("Error: --timeout expects a positive number of seconds")
        return 1
      timeoutSec = parsed
    of "-h", "--help":
      printBrowserUsage()
      return 0
    else:
      if args[i].startsWith("-"):
        stderr.writeLine("Unknown browser option: " & args[i])
        return 1
      positionals.add(args[i])
    inc i

  let action = if positionals.len > 0: positionals[0].toLowerAscii() else: "status"
  let rest = if positionals.len > 1: positionals[1 .. ^1] else: @[]
  let cfg = loadConfigBundle(getCurrentDir(), agentDirOv, projectTrusted = false, loadContext = false)
  let agentDir = cfg.agentDir
  var browserCfg = cfg.settings.browser

  proc emitStatus(st: BrowserStatus) =
    if asJson:
      stdout.writeLine(encodeJsonUtf8(browserStatusToJson(st)))
    else:
      for line in formatBrowserStatusLines(st):
        stdout.writeLine(line)

  proc emitConfig() =
    if asJson:
      stdout.writeLine(encodeJsonUtf8(browserConfigToJson(browserCfg)))
    else:
      stdout.writeLine("mode=" & browserCfg.mode & " headed=" & (if browserCfg.headed: "on" else: "off") &
        " cdp=" & (if browserCfg.cdp.len > 0: browserCfg.cdp else: DefaultCdpPort) &
        " profileDir=" & effectiveBrowserProfileDir(agentDir, browserCfg))

  proc saveAndEmit(updated: BrowserSettings): int =
    if not saveBrowserSettings(agentDir, updated):
      stderr.writeLine("Error: failed to update browser settings in " & (agentDir / "settings.json"))
      return 1
    browserCfg = updated
    if asJson:
      stdout.writeLine(encodeJsonUtf8(browserStatusToJson(browserStatus(agentDir, browserCfg))))
    else:
      stdout.writeLine("Updated browser settings in " & (agentDir / "settings.json"))
      emitStatus(browserStatus(agentDir, browserCfg))
    0

  case action
  of "status":
    if rest.len > 0:
      stderr.writeLine("Usage: niya browser status [--json] [--agent-dir <dir>]")
      return 1
    emitStatus(browserStatus(agentDir, browserCfg))
    return 0
  of "mode":
    if rest.len == 0:
      emitConfig()
      return 0
    if rest.len > 1:
      stderr.writeLine("Usage: niya browser mode [auto-connect|profile|cdp|isolated] [--cdp <port|url>]")
      return 1
    let mode = rest[0].strip().toLowerAscii()
    if mode notin BrowserModes:
      stderr.writeLine("Error: Invalid browser mode '" & rest[0] &
        "' (expected auto-connect, profile, cdp, or isolated)")
      return 1
    var next = browserCfg
    next.mode = mode
    if cdpFlag.len > 0:
      next.cdp = cdpFlag.strip()
    return saveAndEmit(next)
  of "cdp":
    if rest.len == 0:
      if asJson:
        stdout.writeLine(encodeJsonUtf8(browserConfigToJson(browserCfg)))
      else:
        stdout.writeLine(if browserCfg.cdp.len > 0: browserCfg.cdp else: DefaultCdpPort)
      return 0
    if rest.len > 1 or rest[0].strip().len == 0:
      stderr.writeLine("Usage: niya browser cdp <port|url>")
      return 1
    var next = browserCfg
    next.mode = "cdp"
    next.cdp = rest[0].strip()
    return saveAndEmit(next)
  of "headed":
    if rest.len == 0:
      if asJson:
        stdout.writeLine(encodeJsonUtf8(browserConfigToJson(browserCfg)))
      else:
        stdout.writeLine(if browserCfg.headed: "on" else: "off")
      return 0
    if rest.len > 1:
      stderr.writeLine("Usage: niya browser headed [on|off]")
      return 1
    let lowered = rest[0].strip().toLowerAscii()
    var value = false
    case lowered
    of "on", "true", "yes", "1": value = true
    of "off", "false", "no", "0": value = false
    else:
      stderr.writeLine("Error: headed expects on or off")
      return 1
    var next = browserCfg
    next.headed = value
    return saveAndEmit(next)
  of "profile-dir":
    if rest.len == 0:
      if asJson:
        stdout.writeLine(encodeJsonUtf8(browserConfigToJson(browserCfg)))
      else:
        stdout.writeLine(effectiveBrowserProfileDir(agentDir, browserCfg))
      return 0
    if rest.len > 1:
      stderr.writeLine("Usage: niya browser profile-dir [<dir>|clear]")
      return 1
    var next = browserCfg
    let raw = rest[0].strip()
    if raw.toLowerAscii() in ["clear", "default", ""]:
      next.profileDir = ""
    else:
      next.profileDir = resolvePathFrom(raw, getCurrentDir())
    return saveAndEmit(next)
  of "executable-path":
    if rest.len == 0:
      if asJson:
        stdout.writeLine(encodeJsonUtf8(browserConfigToJson(browserCfg)))
      else:
        stdout.writeLine(browserCfg.executablePath)
      return 0
    if rest.len > 1:
      stderr.writeLine("Usage: niya browser executable-path [<path>|clear]")
      return 1
    var next = browserCfg
    let raw = rest[0].strip()
    if raw.toLowerAscii() in ["clear", "default", ""]:
      next.executablePath = ""
    else:
      let resolved = resolvePathFrom(raw, getCurrentDir())
      if not fileExists(resolved) or dirExists(resolved):
        stderr.writeLine("Error: browser executable not found: " & resolved)
        return 1
      next.executablePath = resolved
    return saveAndEmit(next)
  of "env":
    let pairs = browserEnvironmentForDisplay(agentDir, browserCfg)
    if asJson:
      var obj = newJObject()
      for (key, value) in pairs:
        obj[key] = %value
      stdout.writeLine(encodeJsonUtf8(%*{"env": obj}))
    else:
      for (key, value) in pairs:
        stdout.writeLine(key & "=" & value)
    return 0
  of "connect":
    let res = connectChrome(agentDir, browserCfg, timeoutSec)
    if not res.ok:
      if asJson:
        stdout.writeLine(encodeJsonUtf8(%*{"connected": false, "error": res.error, "output": res.output}))
      stderr.writeLine("Error: " & res.error)
      return 1
    var next = browserCfg
    next.mode = "auto-connect"
    if saveBrowserSettings(agentDir, next):
      browserCfg = next
    else:
      stderr.writeLine("Warning: connected, but failed to update browser settings in " &
        (agentDir / "settings.json"))
    let st = browserStatus(agentDir, browserCfg)
    if asJson:
      var obj = browserStatusToJson(st)
      obj["connected"] = %true
      if res.output.len > 0:
        obj["output"] = %res.output
      stdout.writeLine(encodeJsonUtf8(obj))
    else:
      stdout.writeLine("Connected to Chrome via agent-browser (mode: auto-connect).")
      if res.output.len > 0:
        stdout.writeLine(res.output)
      emitStatus(st)
    return 0
  of "login":
    if rest.len > 1:
      stderr.writeLine("Usage: niya browser login [url]")
      return 1
    let url = if rest.len == 1: rest[0] else: ""
    let res = openBrowserForLogin(agentDir, browserCfg, url)
    if not res.ok:
      stderr.writeLine("Error: " & res.error)
      return 1
    let st = browserStatus(agentDir, browserCfg)
    if asJson:
      stdout.writeLine(encodeJsonUtf8(browserStatusToJson(st)))
    else:
      stdout.writeLine("Opened dedicated browser login window.")
      emitStatus(st)
      stdout.writeLine("Sign in once; future browser tasks reuse " &
        effectiveBrowserProfileDir(agentDir, browserCfg) & ".")
    return 0
  of "reset":
    let res = resetBrowserProfile(agentDir, browserCfg)
    if not res.ok:
      stderr.writeLine("Error: " & res.error)
      return 1
    let st = browserStatus(agentDir, browserCfg)
    if asJson:
      stdout.writeLine(encodeJsonUtf8(browserStatusToJson(st)))
    else:
      stdout.writeLine("Cleared browser profile directory: " &
        effectiveBrowserProfileDir(agentDir, browserCfg))
      emitStatus(st)
    return 0
  of "debug":
    let res = openChromeDebugPage(browserCfg)
    if asJson:
      stdout.writeLine(encodeJsonUtf8(%*{
        "ok": res.ok,
        "error": res.error,
        "copied": res.copied,
        "clipboard": res.clipboard,
        "chrome": res.chrome,
        "url": ChromeDebugURL
      }))
    if not res.ok:
      stderr.writeLine("Error: " & res.error)
      return 1
    if not asJson:
      stdout.writeLine("Copied " & ChromeDebugURL & " to the clipboard" &
        (if res.copied: " (" & res.clipboard & ")" else: " (clipboard unavailable)") & ".")
      stdout.writeLine("Paste it into Chrome's address bar, enable remote debugging, and click Allow when prompted.")
    return 0
  else:
    stderr.writeLine("Unknown browser command: " & action)
    return 1

# Main CLI entry

proc main(): int =
  let rawArgs = commandLineParams()
  if rawArgs == @[SubagentWorkerArg]:
    return runSubagentWorker()
  if rawArgs.len == 2 and rawArgs[0] == ShellTaskSupervisorArg:
    return runShellTaskSupervisor(rawArgs[1])
  if rawArgs.len > 0 and rawArgs[0] == "serve":
    return runServeSubcommand(rawArgs[1 .. ^1])
  if "--acp" in rawArgs:
    return runAcpMode(rawArgs)
  initTerminal()
  defer:
    when defined(windows):
      stdout.flushFile()
      stderr.flushFile()
    restoreTerminal()
  if rawArgs.len > 0:
    case rawArgs[0]
    of "mcp":
      return runMcpSubcommand(rawArgs[1 .. ^1])
    of "auth":
      return runAuthSubcommand(rawArgs[1 .. ^1])
    of "log":
      return runLogSubcommand(rawArgs[1 .. ^1])
    of "rewind":
      return runRewindSubcommand(rawArgs[1 .. ^1])
    of "checkpoint":
      return runCheckpointSubcommand(rawArgs[1 .. ^1])
    of "browser":
      return runBrowserSubcommand(rawArgs[1 .. ^1])
    of "doctor":
      var asJson = false
      var checkMcp = false
      var agentDirArg = ""
      var j = 1
      while j < rawArgs.len:
        case rawArgs[j]
        of "--json": asJson = true
        of "--check-mcp": checkMcp = true
        of "--agent-dir": agentDirArg = optionValue(rawArgs, j)
        of "-h", "--help":
          printDoctorHelp()
          return 0
        else:
          raise newException(CliArgumentError, "Unknown doctor option: " & rawArgs[j])
        inc j
      let cwd = getCurrentDir()
      let effAgentDir = getAgentDir(agentDirArg)
      let trusted = lookupSavedTrust(effAgentDir, cwd).get(false)
      let checks = runDoctorChecks(cwd, effAgentDir, projectTrusted = trusted, checkMcp = checkMcp)
      if asJson:
        stdout.writeLine(encodeJsonUtf8(doctorChecksToJson(checks)))
      else:
        stdout.writeLine(formatDoctorReport(checks))
      for c in checks:
        if c.status == "fail":
          return 1
      return 0
    of "completions":
      if rawArgs.len < 2 or rawArgs[1] in ["-h", "--help"]:
        stdout.writeLine("Usage: niya completions <bash|zsh|fish>")
        return 0
      try:
        stdout.write(generateShellCompletions(rawArgs[1]))
        return 0
      except ValueError as e:
        stderr.writeLine("Error: " & e.msg)
        return 1
    else:
      discard

  var printMode = false
  var outputMode = "text"
  var noAltScreen = false
  var maxTurns: Natural = MaxAgentTurnsPerRun
  var maxCostUsd = 0.0
  var timeoutSeconds = 0
  var outputSchemaRaw = ""
  var outputFile = ""
  var goalText = ""
  var modelPat = ""
  var providerOv = ""
  var cliApiKey = ""
  var thinkingOv = none(ThinkingLevel)
  var listModelsFlag = false
  var listModelsFilter = ""
  var continueSession = false
  var resumePicker = false
  var sessionSpec = ""
  var customSessionId = ""
  var forkSpec = ""
  var cliSessionDir = ""
  var noSession = false
  var sessionName = ""
  var toolsSpec: seq[string] = @[]
  var noTools = false
  var noMcp = false
  var subagentsEnabled = false
  var extraSkills: seq[string] = @[]
  var noSkills = false
  var extraPrompts: seq[string] = @[]
  var noPrompts = false
  var noContextFiles = false
  var sysPromptOv = ""
  var appendPrompts: seq[string] = @[]
  var trustOverride = none(bool)
  var securityOv = none(SecurityMode)
  var sandboxMode = sandboxOff
  var extraWorkspaceDirs: seq[string] = @[]
  var agentDirOv = ""
  var explicitFiles: seq[string] = @[]
  var promptWords: seq[string] = @[]
  var positionalOnly = false

  var i = 0
  while i < rawArgs.len:
    let a = rawArgs[i]
    if positionalOnly:
      if a.startsWith("@") and a.len > 1:
        explicitFiles.add(a[1 .. ^1])
      else:
        promptWords.add(a)
      inc i
      continue

    case a
    of "--":
      positionalOnly = true
    of "-h", "--help":
      printCliHelp()
      return 0
    of "-v", "--version":
      stdout.writeLine("niya " & NiyaVersion)
      return 0
    of "-p", "--print":
      printMode = true
    of "--mode":
      outputMode = optionValue(rawArgs, i).toLowerAscii()
      if outputMode notin ["text", "json", "rpc"]:
        raise newException(CliArgumentError, "--mode expects text, json, or rpc")
    of "--no-alt-screen":
      noAltScreen = true
    of "--max-turns":
      let raw = optionValue(rawArgs, i)
      let parsed = try: parseInt(raw) except ValueError: 0
      if parsed <= 0:
        raise newException(CliArgumentError, "--max-turns expects a positive integer")
      maxTurns = parsed
    of "--max-cost":
      let raw = optionValue(rawArgs, i)
      let parsed = try: parseFloat(raw) except ValueError: -1.0
      if parsed <= 0.0:
        raise newException(CliArgumentError, "--max-cost expects a positive USD number")
      maxCostUsd = parsed
    of "--timeout":
      let raw = optionValue(rawArgs, i)
      let parsed = try: parseInt(raw) except ValueError: 0
      if parsed <= 0:
        raise newException(CliArgumentError, "--timeout expects a positive integer (seconds)")
      timeoutSeconds = parsed
    of "--output-schema":
      outputSchemaRaw = optionValue(rawArgs, i)
    of "--output-file":
      outputFile = optionValue(rawArgs, i)
    of "--goal":
      goalText = optionValue(rawArgs, i)
    of "-m", "--model":
      modelPat = optionValue(rawArgs, i)
    of "--provider":
      providerOv = optionValue(rawArgs, i)
    of "--api-key":
      cliApiKey = optionValue(rawArgs, i)
    of "--thinking":
      let level = optionValue(rawArgs, i).strip().toLowerAscii()
      if level notin ["off", "none", "minimal", "low", "medium", "high", "xhigh", "max"]:
        raise newException(CliArgumentError, "--thinking expects off, minimal, low, medium, high, xhigh, or max")
      thinkingOv = some(parseThinkingLevel(level))
    of "--list-models":
      listModelsFlag = true
      if i + 1 < rawArgs.len and not rawArgs[i + 1].startsWith("-"):
        listModelsFilter = rawArgs[i + 1].toLowerAscii()
        inc i
    of "-c", "--continue":
      continueSession = true
    of "-r", "--resume":
      resumePicker = true
    of "--session":
      sessionSpec = optionValue(rawArgs, i)
    of "--session-id":
      customSessionId = optionValue(rawArgs, i)
      if customSessionId.strip().len == 0 or customSessionId.find({'\0'..'\31', '/', '\\', ':', '*', '?', '"', '<', '>', '|'}) >= 0:
        raise newException(CliArgumentError, "--session-id expects a nonempty ID without path separators or filename control characters")
    of "--fork":
      forkSpec = optionValue(rawArgs, i)
    of "--session-dir":
      cliSessionDir = optionValue(rawArgs, i)
    of "--no-session":
      noSession = true
    of "-n", "--name":
      sessionName = optionValue(rawArgs, i)
    of "-t", "--tools":
      for part in optionValue(rawArgs, i).split(','):
        if part.strip().len > 0: toolsSpec.add(part.strip())
    of "-nt", "--no-tools":
      noTools = true
    of "--no-mcp":
      noMcp = true
    of "--subagents":
      subagentsEnabled = true
    of "--skill":
      extraSkills.add(optionValue(rawArgs, i))
    of "-ns", "--no-skills":
      noSkills = true
    of "--prompt-template":
      extraPrompts.add(optionValue(rawArgs, i))
    of "-np", "--no-prompt-templates":
      noPrompts = true
    of "-nc", "--no-context-files":
      noContextFiles = true
    of "--system-prompt":
      sysPromptOv = optionValue(rawArgs, i)
    of "--append-system-prompt":
      appendPrompts.add(optionValue(rawArgs, i))
    of "-a", "--approve":
      trustOverride = some(true)
    of "-na", "--no-approve":
      trustOverride = some(false)
    of "--security":
      securityOv = some(securityOption(optionValue(rawArgs, i)))
    of "--yolo":
      securityOv = some(smYolo)
    of "--sandbox":
      sandboxMode = sandboxOption(optionValue(rawArgs, i))
    of "--add-dir":
      extraWorkspaceDirs.add(optionValue(rawArgs, i))
    of "--agent-dir":
      agentDirOv = optionValue(rawArgs, i)
    else:
      if a.startsWith("-"):
        stderr.writeLine("Unknown option: " & a & " (run `niya --help` for usage)")
        return 1
      if a.startsWith("@") and a.len > 1:
        explicitFiles.add(a[1 .. ^1])
      else:
        promptWords.add(a)
    inc i

  let cwd = normalizedPath(getCurrentDir())
  let agentDir = getAgentDir(agentDirOv)

  # Pre-load user settings to determine defaultProjectTrust before resolving project trust
  let preCfg = loadConfigBundle(cwd, agentDir, projectTrusted = false, loadContext = false)
  let isInteractive = isInteractiveTerminal() and not printMode and outputMode == "text"
  let projectTrusted = resolveProjectTrust(
    cwd = cwd,
    agentDir = agentDir,
    defaultMode = preCfg.settings.defaultProjectTrust,
    cliOverride = trustOverride,
    interactivePrompt = (if isInteractive: interactiveProjectTrustPrompt else: nil)
  )

  let configOverrides = RuntimeConfigOverrides(
    noContextFiles: noContextFiles, noSkills: noSkills, noPromptTemplates: noPrompts,
    systemPrompt: (if sysPromptOv.len > 0: some(readTextOrFileArg(sysPromptOv, cwd)) else: none(string)),
    securityMode: securityOv, extraSkills: extraSkills, extraPromptTemplates: extraPrompts
  )
  let cfg = loadRuntimeConfig(cwd, agentDir, projectTrusted, configOverrides)

  var resolvedAppends: seq[string] = @[]
  for ap in appendPrompts:
    resolvedAppends.add(readTextOrFileArg(ap, cwd))

  let provReg = newProviderRegistry(cfg)

  if listModelsFlag:
    let selectable = provReg.listSelectableModels(cfg, cliApiKey, includeUnconfigured = true)
    for (m, ready) in selectable:
      let fullId = m.provider & "/" & m.id
      if listModelsFilter.len == 0 or listModelsFilter in fullId.toLowerAscii() or listModelsFilter in m.name.toLowerAscii():
        stdout.writeLine(fullId.alignLeft(36) & "  " & m.name.alignLeft(28) & "  " &
                         (if ready: "[ready] " else: "[no key]") & "  (" & m.api & ")")
    return 0

  # Read piped stdin when stdin is redirected
  var pipedInput = ""
  if not isStdinTty() and outputMode != "rpc":
    try:
      pipedInput = stdin.readAll()
    except CatchableError:
      pipedInput = ""

  var initialPrompt = promptWords.join(" ")
  if pipedInput.strip().len > 0:
    if initialPrompt.len > 0:
      initialPrompt = "<stdin>\n" & pipedInput.strip() & "\n</stdin>\n\n" & initialPrompt
    else:
      initialPrompt = pipedInput.strip()

  # Redirected stdin/stdout defaults to print mode (matching Pi CLI behavior)
  if not isInteractiveTerminal() and outputMode == "text":
    printMode = true

  if initialPrompt.strip().len == 0 and explicitFiles.len == 0 and goalText.strip().len == 0:
    if outputMode == "json":
      raise newException(CliArgumentError, "--mode json requires a prompt argument or piped stdin")
    if outputMode == "text" and printMode:
      raise newException(CliArgumentError, "--print requires a prompt argument or piped stdin")

  let secPolicy = newSecurityPolicy(
    cwd, agentDir, cfg.settings.securityMode,
    (if isInteractive: interactiveSecurityPrompt else: nil)
  )
  for rawDir in cfg.settings.additionalDirs & extraWorkspaceDirs:
    let added = secPolicy.addWorkspaceDir(rawDir)
    if not added.ok and rawDir in extraWorkspaceDirs:
      stderr.writeLine("Error: " & added.error)
      return 1
  secPolicy.configureSandbox(sandboxMode)
  defer: secPolicy.closeSandbox()

  # Claim the session before connecting MCP servers or starting a model request.
  let sessionsRoot = resolveSessionsRoot(cfg, cliSessionDir)
  customSessionId = customSessionId.strip()
  var sessMgr: SessionManager = nil

  if forkSpec.len > 0:
    let found = findSessionByIdOrPath(sessionsRoot, cwd, forkSpec)
    if found.isNone:
      stderr.writeLine("Session not found to fork: " & forkSpec)
      return 1
    sessMgr = forkSession(found.get, cwd, sessionsRoot, customSessionId, persist = not noSession)
  elif sessionSpec.len > 0:
    let found = findSessionByIdOrPath(sessionsRoot, cwd, sessionSpec)
    if found.isNone:
      stderr.writeLine("Session not found: " & sessionSpec)
      return 1
    sessMgr = loadSessionFile(found.get, persist = not noSession)
  elif continueSession:
    let existing = listSessions(sessionsRoot, cwd)
    if existing.len > 0:
      sessMgr = loadSessionFile(existing[0].filePath, persist = not noSession)
  elif resumePicker and isInteractive:
    let existing = listSessions(sessionsRoot, cwd)
    let chosen = pickSavedSession(existing)
    if chosen >= 0:
      sessMgr = loadSessionFile(existing[chosen].filePath, persist = not noSession)
  elif not noSession and customSessionId.len > 0:
    sessMgr = openNamedSession(cwd, sessionsRoot, customSessionId, sessionName)

  if sessMgr.isNil:
    sessMgr = newSessionManager(cwd, sessionsRoot, persist = not noSession, customSessionId = customSessionId, sessionName = sessionName)
  defer: sessMgr.close()
  for diagnostic in sessMgr.diagnostics:
    stderr.writeLine("Warning: " & diagnostic)

  let toolOverrides = if toolsSpec.len > 0: @[toolsSpec] else: @[]
  let subagentProfileSet = discoverSubagentProfiles(cfg.agentDir, cfg.cwd, cfg.projectTrusted)
  let extraTools = if subagentsEnabled: subagentTools(subagentProfileSet.profiles) else: @[]
  let (toolReg, mcpMgr) = configureRuntimeTools(cfg, toolOverrides, noTools, noMcp, secPolicy, extraTools)
  defer: mcpMgr.closeAll()
  let (skillList, promptTplList, _) = discoverRuntimeResources(cfg, configOverrides)

  # Resolve startup model and thinking level
  let (resolvedModel, suffixThink) = provReg.resolveModel(cfg, modelPat, providerOv, cliApiKey)
  let fullModelKey = resolvedModel.provider & "/" & resolvedModel.id
  var startThinking = cfg.settings.defaultThinkingLevel
  if cfg.settings.modelThinkingLevels.hasKey(fullModelKey):
    startThinking = cfg.settings.modelThinkingLevels[fullModelKey]
  if suffixThink.isSome:
    startThinking = suffixThink.get
  if thinkingOv.isSome:
    startThinking = thinkingOv.get

  let rt = newAgentRuntime(
    cfg = cfg,
    providerRegistry = provReg,
    toolRegistry = toolReg,
    mcpManager = mcpMgr,
    skills = skillList,
    security = secPolicy,
    session = sessMgr,
    initialModel = resolvedModel,
    thinkingLevel = startThinking,
    cliApiKey = cliApiKey,
    cliAppendPrompts = resolvedAppends,
    askQuestion = (if isInteractive: promptAskQuestionsInteractive else: nil),
    promptTemplates = promptTplList,
    keepModel = modelPat.len > 0 or providerOv.len > 0,
    keepThinking = thinkingOv.isSome or suffixThink.isSome,
    maxTurnsPerRun = maxTurns
  )
  rt.configOverrides = configOverrides
  rt.toolOverrides = toolOverrides
  rt.noTools = noTools
  rt.noMcp = noMcp
  rt.subagentsEnabled = subagentsEnabled and not noTools
  rt.sessionsRoot = sessionsRoot
  if goalText.strip().len > 0:
    if not rt.setGoal(goalText):
      raise newException(CliArgumentError, "Goal mode is disabled in settings.")
    if outputMode != "rpc" and initialPrompt.strip().len == 0:
      initialPrompt = goalKickoffPrompt(goalText)
  defer: rt.close()
  defer:
    if not rt.mcpManager.isNil:
      rt.mcpManager.closeAll()
  defer: rt.session.close()
  defer:
    if not rt.subagentManager.isNil:
      rt.subagentManager.close()
  for diagnostic in rt.subagentProfileDiagnostics:
    stderr.writeLine("Warning: " & diagnostic)

  rt.maxCostUsd = maxCostUsd
  rt.timeoutSeconds = timeoutSeconds
  let headlessOpts = HeadlessOptions(
    outputSchemaRaw: outputSchemaRaw,
    outputFile: outputFile,
    maxCostUsd: maxCostUsd,
    timeoutSeconds: timeoutSeconds
  )

  if outputMode == "rpc":
    return runRpcMode(rt)

  if outputMode == "json":
    return runJsonMode(rt, initialPrompt, explicitFiles, headlessOpts)

  if printMode:
    return runPrintMode(rt, initialPrompt, explicitFiles, headlessOpts)

  runInteractiveRepl(rt, initialPrompt, explicitFiles, noAltScreen = noAltScreen)

when isMainModule:
  try:
    quit(main())
  except CliArgumentError, IOError, OSError:
    stderr.writeLine("Error: " & getCurrentExceptionMsg())
    quit(1)
