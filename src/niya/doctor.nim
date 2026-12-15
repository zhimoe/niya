# Environment diagnostics (`niya doctor`) and Shell completion generators (`niya completions`).

import std/[json, net, options, os, osproc, strutils, tables]
import ./[types, config, provider, tools, mcp, worktree, release_info, browser]

type
  DoctorCheck* = object
    name*: string
    status*: string # "ok", "warn", "fail"
    detail*: string
    hint*: string

proc runDoctorChecks*(cwd, agentDir: string, projectTrusted: bool,
                      checkMcp = false): seq[DoctorCheck] =
  ## Run environment, TLS, sandbox, Git, credential, proxy, and MCP readiness diagnostics.
  let normCwd = normalizedPath(if cwd.isAbsolute: cwd else: getCurrentDir() / cwd)
  let effAgentDir = getAgentDir(agentDir)

  # 1. Runtime & Toolchain
  let nimExe = findExe("nim")
  var nimDetail = "niya v" & NiyaVersion & " (" & hostOS & "/" & hostCPU & ", mm:yrc)"
  if nimExe.len > 0:
    try:
      let (outp, code) = execCmdEx(quoteShellCommand([nimExe, "--version"]))
      if code == 0:
        let firstLine = outp.strip().splitLines()[0]
        nimDetail.add("; " & firstLine)
    except CatchableError:
      discard
  result.add(DoctorCheck(name: "runtime", status: "ok", detail: nimDetail))

  # 2. TLS / OpenSSL & CA certificates
  when defined(ssl):
    try:
      let ctx = newContext(verifyMode = CVerifyPeer)
      discard ctx
      result.add(DoctorCheck(name: "tls", status: "ok", detail: "OpenSSL TLS context verified (CVerifyPeer)"))
    except CatchableError as e:
      result.add(DoctorCheck(
        name: "tls", status: "fail",
        detail: "Failed to initialize OpenSSL context: " & e.msg,
        hint: "Ensure OpenSSL 3 and system CA certificates (or cacert.pem on Windows) are available."
      ))
  else:
    result.add(DoctorCheck(name: "tls", status: "warn", detail: "Built without -d:ssl; HTTPS providers unavailable"))

  # 3. Process Sandbox Backend
  when defined(macosx):
    if fileExists("/usr/bin/sandbox-exec"):
      try:
        let (outp, code) = execCmdEx(quoteShellCommand(["/usr/bin/sandbox-exec", "-p", "(version 1) (allow default)", "/usr/bin/true"]))
        if code == 0:
          result.add(DoctorCheck(name: "sandbox", status: "ok", detail: "macOS Seatbelt (/usr/bin/sandbox-exec) operational"))
        else:
          result.add(DoctorCheck(name: "sandbox", status: "warn", detail: "sandbox-exec returned exit " & $code & ": " & outp.strip()))
      except CatchableError as e:
        result.add(DoctorCheck(name: "sandbox", status: "warn", detail: "sandbox-exec probe failed: " & e.msg))
    else:
      result.add(DoctorCheck(name: "sandbox", status: "warn", detail: "/usr/bin/sandbox-exec not found"))
  elif defined(linux):
    let bwrap = findExe("bwrap")
    if bwrap.len == 0:
      result.add(DoctorCheck(
        name: "sandbox", status: "warn",
        detail: "bubblewrap (bwrap) not found in PATH",
        hint: "Install bubblewrap (`apt install bubblewrap`) to enable --sandbox read-only / workspace-write."
      ))
    else:
      try:
        let (outp, code) = execCmdEx(quoteShellCommand([
          bwrap, "--unshare-user", "--unshare-ipc", "--unshare-pid", "--unshare-net",
          "--ro-bind", "/", "/", "--proc", "/proc", "--dev", "/dev", "--", "/bin/true"
        ]))
        if code == 0:
          result.add(DoctorCheck(name: "sandbox", status: "ok", detail: "Linux bubblewrap (" & bwrap & ") userns operational"))
        else:
          result.add(DoctorCheck(
            name: "sandbox", status: "warn",
            detail: "bwrap userns check failed (exit " & $code & "): " & outp.strip(),
            hint: "Check kernel.unprivileged_userns_clone or AppArmor bwrap-userns-restrict profile."
          ))
      except CatchableError as e:
        result.add(DoctorCheck(name: "sandbox", status: "warn", detail: "bwrap probe error: " & e.msg))
  else:
    result.add(DoctorCheck(
      name: "sandbox", status: "warn",
      detail: "OS process sandbox is unavailable on Windows; tool policy & path containment remain active."
    ))

  # 4. Git & Worktree root
  let gitExe = findExe("git")
  if gitExe.len == 0:
    result.add(DoctorCheck(
      name: "git", status: "warn",
      detail: "git not found in PATH",
      hint: "Install Git to enable /diff, /review, and subagent worktree isolation."
    ))
  else:
    try:
      let (outp, code) = execCmdEx(quoteShellCommand([gitExe, "-C", normCwd, "rev-parse", "--is-inside-work-tree"]))
      let wtRoot = worktreeRootDir(effAgentDir)
      if code == 0 and outp.strip() == "true":
        result.add(DoctorCheck(name: "git", status: "ok", detail: "Git worktree detected; subagent worktree root: " & wtRoot))
      else:
        result.add(DoctorCheck(name: "git", status: "ok", detail: "git available (" & gitExe & "); cwd is not a Git repository"))
    except CatchableError as e:
      result.add(DoctorCheck(name: "git", status: "warn", detail: "git check failed: " & e.msg))

  # 5. Config, Auth & Model readiness
  let cfg = loadConfigBundle(normCwd, effAgentDir, projectTrusted = projectTrusted, loadContext = false)
  let authPath = effAgentDir / "auth.json"
  when not defined(windows):
    if fileExists(authPath):
      try:
        let perms = getFilePermissions(authPath)
        if fpGroupRead in perms or fpGroupWrite in perms or fpOthersRead in perms or fpOthersWrite in perms:
          result.add(DoctorCheck(
            name: "auth_permissions", status: "warn",
            detail: authPath & " is readable/writable by group or others",
            hint: "Run `chmod 600 " & authPath & "` or re-save credentials via `niya auth login`."
          ))
        else:
          result.add(DoctorCheck(name: "auth_permissions", status: "ok", detail: authPath & " permissions are owner-only (0600)"))
      except CatchableError:
        discard

  let reg = newProviderRegistry(cfg)
  try:
    let (model, _) = reg.resolveModel(cfg, "", "", "")
    let keyOpt = reg.resolveProviderApiKey(cfg, model.provider)
    if keyOpt.isSome:
      var authNote = "Active model " & model.provider & "/" & model.id & " (credential ready)"
      if cfg.auth.hasKey(model.provider) and cfg.auth[model.provider].kind == ckOAuth:
        let exp = cfg.auth[model.provider].expiresMs
        if exp > 0 and exp < nowUnixMs():
          authNote.add(" — OAuth token expired, will refresh on next call")
      result.add(DoctorCheck(name: "model_auth", status: "ok", detail: authNote))
    else:
      result.add(DoctorCheck(
        name: "model_auth", status: "warn",
        detail: "Active model " & model.provider & "/" & model.id & " has no configured API key",
        hint: "Run `niya auth login " & model.provider & "` or set the provider API key environment variable."
      ))
  except CatchableError as e:
    result.add(DoctorCheck(name: "model_auth", status: "fail", detail: "Could not resolve default model: " & e.msg))

  if cfg.diagnostics.len > 0:
    result.add(DoctorCheck(name: "config", status: "warn", detail: cfg.diagnostics.join("; ")))
  else:
    result.add(DoctorCheck(name: "config", status: "ok", detail: "Config loaded cleanly from " & effAgentDir))

  # 6. Network & Proxy resolution
  let httpsProxy = resolveEffectiveProxy("https://api.openai.com/v1", cfg.settings.httpProxy)
  let noProxy = if getEnv("NO_PROXY").strip().len > 0: getEnv("NO_PROXY").strip() else: getEnv("no_proxy").strip()
  let proxyDetail = if httpsProxy.len > 0:
      "HTTPS proxy: " & httpsProxy & (if noProxy.len > 0: " (NO_PROXY=" & noProxy & ")" else: "")
    else:
      "Direct connection (no proxy configured)" & (if noProxy.len > 0: " (NO_PROXY=" & noProxy & ")" else: "")
  result.add(DoctorCheck(name: "network_proxy", status: "ok", detail: proxyDetail))

  # 7. Browser automation (agent-browser)
  let browserCfg = cfg.settings.browser
  let browserStat = browserStatus(cfg.agentDir, browserCfg)
  var browserParts = @["mode=" & browserStat.mode]
  if browserStat.chrome.len > 0:
    browserParts.add("chrome=" & browserStat.chrome)
  else:
    browserParts.add("chrome=not found")
  if browserStat.agentBrowser.len > 0:
    browserParts.add("agent-browser=" & browserStat.agentBrowser)
  else:
    browserParts.add("agent-browser=not installed")
  if browserStat.remoteDebugReady:
    browserParts.add("remoteDebug=" & browserStat.remoteDebugPort &
      (if browserStat.remoteDebugBrowser.len > 0: " (" & browserStat.remoteDebugBrowser & ")" else: ""))
  if browserStat.loginWindowOpen:
    browserParts.add("loginWindow=open(" & DedicatedBrowserPort & ")")
  var browserState = "ok"
  var browserHint = ""
  if browserStat.chrome.len == 0:
    browserState = "warn"
    browserHint = "Install Chrome/Chromium/Edge or set browser.executablePath / AGENT_BROWSER_EXECUTABLE_PATH."
  elif browserStat.agentBrowser.len == 0:
    browserState = "warn"
    browserHint = "Install agent-browser in " & (cfg.agentDir / "bin") & " or add it to PATH."
  elif browserStat.mode == "auto-connect" and not browserStat.remoteDebugReady:
    browserState = "warn"
    browserHint = "Open " & ChromeDebugURL &
      " in Chrome, enable remote debugging, then run `niya browser connect`."
  result.add(DoctorCheck(name: "browser", status: browserState,
    detail: browserParts.join(", "), hint: browserHint))

  # 8. MCP servers
  let toolReg = newToolRegistry(cfg.settings.defaultTools)
  let mgr = newMcpManager(cfg, toolReg, connectNow = checkMcp)
  defer: mgr.closeAll()
  if mgr.servers.len == 0:
    result.add(DoctorCheck(name: "mcp", status: "ok", detail: "No MCP servers configured"))
  else:
    var okCnt, failCnt, disabledCnt = 0
    var errNotes: seq[string] = @[]
    for name, s in mgr.servers.pairs:
      if not s.config.enabled:
        inc disabledCnt
      elif not checkMcp or s.state == mcsConnected:
        inc okCnt
      else:
        inc failCnt
        errNotes.add(name & ": " & s.lastError)
    let st = if failCnt > 0: "warn" else: "ok"
    let det = $mgr.servers.len & " server(s) (" & $okCnt & (if checkMcp: " connected" else: " enabled") &
      (if disabledCnt > 0: ", " & $disabledCnt & " disabled" else: "") &
      (if failCnt > 0: ", " & $failCnt & " failed: " & errNotes.join("; ") else: "") & ")"
    result.add(DoctorCheck(
      name: "mcp", status: st, detail: det,
      hint: (if not checkMcp and okCnt > 0: "Pass `niya doctor --check-mcp` to test live MCP connections." else: "")
    ))

proc doctorChecksToJson*(checks: seq[DoctorCheck]): JsonNode =
  var arr = newJArray()
  var ok = true
  for c in checks:
    if c.status == "fail":
      ok = false
    var obj = %*{"name": c.name, "status": c.status, "detail": c.detail}
    if c.hint.len > 0:
      obj["hint"] = %c.hint
    arr.add(obj)
  %*{"ok": ok, "version": NiyaVersion, "checks": arr}

proc formatDoctorReport*(checks: seq[DoctorCheck]): string =
  var lines = @["niya doctor (v" & NiyaVersion & ")"]
  for c in checks:
    let badge = case c.status
      of "ok": "[OK]  "
      of "warn": "[WARN]"
      else: "[FAIL]"
    lines.add("  " & badge & " " & c.name & ": " & c.detail)
    if c.hint.len > 0:
      lines.add("         hint: " & c.hint)
  lines.join("\n")

proc generateShellCompletions*(shell: string): string =
  ## Generate shell autocompletion script for bash, zsh, or fish.
  const subcmds = "serve log rewind checkpoint browser mcp auth doctor completions"
  const flags = "-p --print --mode --no-alt-screen --max-turns --max-cost --timeout --output-schema --output-file --goal -m --model --provider --api-key --thinking --list-models -c --continue -r --resume --session --session-id --fork --session-dir --no-session -n --name -t --tools -nt --no-tools --subagents --no-mcp --skill -ns --no-skills --prompt-template -np --no-prompt-templates -nc --no-context-files --system-prompt --append-system-prompt -a --approve -na --no-approve --security --sandbox --add-dir --yolo --agent-dir --acp -v --version -h --help"

  case shell.toLowerAscii().strip()
  of "bash":
    result = """# bash completion for niya
_niya_completions() {
  local cur prev words cword
  COMPREPLY=()
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev="${COMP_WORDS[COMP_CWORD-1]}"

  if [[ ${COMP_CWORD} -eq 1 ]]; then
    COMPREPLY=( $(compgen -W """ & "\"" & subcmds & " " & flags & "\"" & """ -- "$cur") )
    return 0
  fi

  case "$prev" in
    --mode)
      COMPREPLY=( $(compgen -W "text json rpc" -- "$cur") )
      return 0 ;;
    --security)
      COMPREPLY=( $(compgen -W "auto yolo" -- "$cur") )
      return 0 ;;
    --sandbox)
      COMPREPLY=( $(compgen -W "off read-only workspace-write" -- "$cur") )
      return 0 ;;
    --thinking)
      COMPREPLY=( $(compgen -W "off minimal low medium high xhigh max" -- "$cur") )
      return 0 ;;
    completions)
      COMPREPLY=( $(compgen -W "bash zsh fish" -- "$cur") )
      return 0 ;;
    mcp)
      COMPREPLY=( $(compgen -W "list add remove login logout enable disable reconnect" -- "$cur") )
      return 0 ;;
    browser)
      COMPREPLY=( $(compgen -W "status mode cdp headed profile-dir executable-path env connect login reset debug" -- "$cur") )
      return 0 ;;
    auth)
      COMPREPLY=( $(compgen -W "login logout check" -- "$cur") )
      return 0 ;;
    checkpoint)
      COMPREPLY=( $(compgen -W "export import" -- "$cur") )
      return 0 ;;
    --output-schema|--output-file|--session|--skill|--prompt-template|--agent-dir|--session-dir)
      COMPREPLY=( $(compgen -f -- "$cur") )
      return 0 ;;
  esac

  if [[ "$cur" == -* ]]; then
    COMPREPLY=( $(compgen -W """ & "\"" & flags & "\"" & """ -- "$cur") )
  else
    COMPREPLY=( $(compgen -f -- "$cur") )
  fi
}
complete -F _niya_completions niya
"""
  of "zsh":
    result = """#compdef niya
# zsh completion for niya

_niya() {
  local -a subcommands
  subcommands=(
    'serve:Start local HTTP API + SSE server'
    'log:Show the session tree'
    'rewind:Restore conversation branch and tracked files'
    'checkpoint:Export or import portable session checkpoints'
    'browser:Manage agent-browser connection, profile, and login persistence'
    'mcp:Manage MCP servers and OAuth credentials'
    'auth:Manage provider API credentials'
    'doctor:Run environment, sandbox, TLS, and auth diagnostics'
    'completions:Generate shell completion scripts'
  )

  _arguments -C \
    '1: :->cmd' \
    '*::arg:->args' \
    '-p[Print final assistant text and exit]' \
    '--print[Print final assistant text and exit]' \
    '--mode[Output interface]:mode:(text json rpc)' \
    '--no-alt-screen[Use regular terminal scrollback]' \
    '--max-turns[Limit agent turns per run]:turns:' \
    '--max-cost[Maximum run USD cost budget]:usd:' \
    '--timeout[Maximum wall-clock run timeout in seconds]:seconds:' \
    '--output-schema[Validate final output against JSON Schema]:schema:_files' \
    '--output-file[Write final assistant output to file]:file:_files' \
    '--goal[Arm verified completion goal]:condition:' \
    '-m[Select model]:model:' \
    '--model[Select model]:model:' \
    '--provider[Select provider]:provider:(openai anthropic google deepseek kimi-coding openrouter)' \
    '--thinking[Set reasoning effort]:level:(off minimal low medium high xhigh max)' \
    '--security[Security policy]:mode:(auto yolo)' \
    '--yolo[Alias for --security yolo]' \
    '--sandbox[Process sandbox]:mode:(off read-only workspace-write)' \
    '--add-dir[Authorize additional workspace root]:dir:_directories' \
    '--subagents[Enable parallel subagents]' \
    '--acp[Run ACP v1/v2 over stdio]' \
    '--agent-dir[Override agent config dir]:dir:_directories' \
    '-v[Print version]' '--version[Print version]' \
    '-h[Print help]' '--help[Print help]'

  case $state in
    cmd)
      _describe 'subcommand' subcommands
      ;;
    args)
      case $words[1] in
        completions) _values 'shell' bash zsh fish ;;
        mcp) _values 'action' list add remove login logout enable disable reconnect ;;
        auth) _values 'action' login logout check ;;
        checkpoint) _values 'action' export import ;;
        browser) _values 'action' status mode cdp headed profile-dir executable-path env connect login reset debug ;;
        doctor) _arguments '--json[Emit JSON report]' '--check-mcp[Probe live MCP connections]' '--agent-dir[Override agent dir]:dir:_directories' ;;
      esac
      ;;
  esac
}

compdef _niya niya
"""
  of "fish":
    result = """# fish completion for niya
complete -c niya -n "__fish_use_subcommand" -a "serve" -d "Start local HTTP API + SSE server"
complete -c niya -n "__fish_use_subcommand" -a "log" -d "Show the session tree"
complete -c niya -n "__fish_use_subcommand" -a "rewind" -d "Restore conversation branch and tracked files"
complete -c niya -n "__fish_use_subcommand" -a "checkpoint" -d "Export or import portable session checkpoints"
complete -c niya -n "__fish_use_subcommand" -a "browser" -d "Manage agent-browser connection and profile"
complete -c niya -n "__fish_use_subcommand" -a "mcp" -d "Manage MCP servers"
complete -c niya -n "__fish_use_subcommand" -a "auth" -d "Manage provider credentials"
complete -c niya -n "__fish_use_subcommand" -a "doctor" -d "Run environment diagnostics"
complete -c niya -n "__fish_use_subcommand" -a "completions" -d "Generate shell completion scripts"

complete -c niya -n "__fish_seen_subcommand_from completions" -a "bash zsh fish"
complete -c niya -n "__fish_seen_subcommand_from mcp" -a "list add remove login logout enable disable reconnect"
complete -c niya -n "__fish_seen_subcommand_from auth" -a "login logout check"
complete -c niya -n "__fish_seen_subcommand_from checkpoint" -a "export import"
complete -c niya -n "__fish_seen_subcommand_from browser" -a "status mode cdp headed profile-dir executable-path env connect login reset debug"
complete -c niya -n "__fish_seen_subcommand_from doctor" -l json -d "Output JSON"
complete -c niya -n "__fish_seen_subcommand_from doctor" -l check-mcp -d "Test live MCP connections"

complete -c niya -s p -l print -d "Run once and print reply"
complete -c niya -l mode -x -a "text json rpc" -d "Output mode"
complete -c niya -l security -x -a "auto yolo" -d "Security policy"
complete -c niya -l sandbox -x -a "off read-only workspace-write" -d "Process sandbox"
complete -c niya -l thinking -x -a "off minimal low medium high xhigh max" -d "Thinking level"
complete -c niya -l max-turns -x -d "Maximum agent turns"
complete -c niya -l max-cost -x -d "Maximum USD cost budget"
complete -c niya -l timeout -x -d "Wall-clock timeout in seconds"
complete -c niya -l output-schema -r -d "JSON Schema path or inline JSON"
complete -c niya -l output-file -r -d "Write final output to file"
complete -c niya -l goal -x -d "Verified completion goal"
complete -c niya -l subagents -d "Enable subagents"
complete -c niya -l acp -d "Run ACP over stdio"
complete -c niya -s v -l version -d "Print version"
complete -c niya -s h -l help -d "Print help"
"""
  else:
    raise newException(ValueError, "Unsupported shell '" & shell & "'. Expected one of: bash, zsh, fish.")
