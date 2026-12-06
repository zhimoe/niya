# OS process sandbox profiles and the reserved Codemode interface.

import std/[json, os, strutils, tables, tempfiles]
import ./[types, trust]

proc configureSandbox*(policy: SecurityPolicy, mode: SandboxMode, scratchDir = "") =
  if mode == sandboxOff:
    return
  when defined(macosx) or defined(linux):
    let workspace = expandFilename(policy.cwd)
    let agentDir = if dirExists(policy.agentDir): expandFilename(policy.agentDir) else: absolutePath(policy.agentDir)
    if isPathWithinDir(agentDir, workspace):
      raise newException(IOError, "The sandbox workspace cannot be inside the agent configuration directory")
    when defined(macosx):
      let sandboxExe = "/usr/bin/sandbox-exec"
      if not fileExists(sandboxExe):
        raise newException(IOError, "macOS sandbox-exec is unavailable")
    else:
      let sandboxExe = findExe("bwrap")
      if sandboxExe.len == 0:
        raise newException(IOError, "The Linux sandbox requires bubblewrap (bwrap)")
    let scratch = if scratchDir.len > 0: scratchDir
      else: expandFilename(createTempDir("ni-sandbox-", ""))
    policy.sandboxTempDir = scratch
    policy.sandboxMode = mode
    let rawHome = getHomeDir().strip(leading = false, chars = {'/', '\\'})
    let homeDir = if rawHome.len > 0 and dirExists(rawHome):
        try: expandFilename(rawHome) except OSError: rawHome
      else: rawHome
    var allowedHomeToolDirs: seq[string] = @[]
    var sensitiveReadDirs: seq[string] = @[]
    if homeDir.len > 0 and homeDir != "/":
      for rel in [".local", ".cargo", ".rustup", ".nimble", ".choosenim", ".nvm",
                  ".pyenv", ".rbenv", ".asdf", ".mise", ".bun", "go/bin"]:
        let p = homeDir / rel
        if dirExists(p):
          let canon = try: expandFilename(p) except OSError: p
          if not isPathWithinDir(agentDir, canon):
            allowedHomeToolDirs.add(canon)
      for rel in [".ssh", ".aws", ".kube", ".gnupg"]:
        let p = homeDir / rel
        if dirExists(p):
          try: sensitiveReadDirs.add(expandFilename(p))
          except OSError: sensitiveReadDirs.add(p)
    let gitHooksDir = workspace / ".git" / "hooks"
    let gitConfigFile = workspace / ".git" / "config"
    when defined(macosx):
      policy.sandboxKind = sbSeatbelt
      # Seatbelt uses last-match-wins: deny $HOME reads broadly first, then selectively
      # allow workspace, scratch, and read-only toolchain dirs, then explicitly deny secrets/agentDir.
      var profile = "(version 1) (allow default) (deny network*) (deny file-write*) "
      if homeDir.len > 0 and homeDir != "/":
        profile.add("(deny file-read* (subpath " & escapeJson(homeDir) & ")) ")
        var ancestorDirs: seq[string] = @[]
        proc addHomeAncestors(target: string) =
          if target.len == 0 or not isPathWithinDir(homeDir, target):
            return
          var cur = parentDir(target)
          while cur.len > 0 and isPathWithinDir(homeDir, cur):
            if cur notin ancestorDirs:
              ancestorDirs.add(cur)
            if cur == homeDir:
              break
            let parent = parentDir(cur)
            if parent == cur:
              break
            cur = parent
        addHomeAncestors(workspace)
        addHomeAncestors(scratch)
        for tdir in allowedHomeToolDirs:
          addHomeAncestors(tdir)
        for adir in ancestorDirs:
          profile.add("(allow file-read-metadata (literal " & escapeJson(adir) & ")) ")
        for tdir in allowedHomeToolDirs:
          profile.add("(allow file-read* (subpath " & escapeJson(tdir) & ")) ")
      profile.add("(allow file-read* (subpath " & escapeJson(workspace) & ")) ")
      profile.add("(allow file-read* (subpath " & escapeJson(scratch) & ")) ")
      profile.add("(allow file-write-data (literal \"/dev/null\")) ")
      profile.add("(allow file-write* (subpath " & escapeJson(scratch) & ")) ")
      if mode == sandboxWorkspaceWrite:
        profile.add("(allow file-write* (subpath " & escapeJson(workspace) & ")) ")
        profile.add("(deny file-write* (subpath " & escapeJson(gitHooksDir) & ")) ")
        profile.add("(deny file-write* (literal " & escapeJson(gitConfigFile) & ")) ")
      profile.add("(deny file-read* file-write* (subpath " & escapeJson(agentDir) & ")) ")
      for sdir in sensitiveReadDirs:
        if not isPathWithinDir(sdir, workspace):
          profile.add("(deny file-read* file-write* (subpath " & escapeJson(sdir) & ")) ")
      if homeDir.len > 0 and fileExists(homeDir / ".netrc"):
        let netrc = try: expandFilename(homeDir / ".netrc") except OSError: homeDir / ".netrc"
        profile.add("(deny file-read* file-write* (literal " & escapeJson(netrc) & ")) ")
      policy.sandboxWrap = proc(exe: string, args: seq[string], cwd: string): tuple[exe: string, args: seq[string]] =
        (sandboxExe, @["-p", profile, exe] & args)
    else:
      policy.sandboxKind = sbBubblewrap
      policy.sandboxWrap = proc(exe: string, args: seq[string], cwd: string): tuple[exe: string, args: seq[string]] =
        # Use strict --unshare-user (fail closed rather than silently degrading user namespace isolation).
        var wrap = @["--die-with-parent", "--unshare-user", "--unshare-ipc", "--unshare-pid", "--unshare-net", "--ro-bind", "/", "/",
          "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--tmpfs", "/run"]
        let maskHome = homeDir.len > 0 and homeDir != "/" and dirExists(homeDir) and homeDir != workspace
        if maskHome:
          # Mount an empty tmpfs over $HOME first (writable while bwrap creates nested mountpoints,
          # then remounted read-only below) so host dotfiles/secrets are hidden by default.
          wrap.add(["--tmpfs", homeDir])
          for tdir in allowedHomeToolDirs:
            if dirExists(tdir):
              wrap.add(["--ro-bind", tdir, tdir])
        wrap.add([(if mode == sandboxReadOnly: "--ro-bind" else: "--bind"), workspace, workspace])
        if mode == sandboxWorkspaceWrite:
          if dirExists(gitHooksDir):
            wrap.add(["--ro-bind", gitHooksDir, gitHooksDir])
          if fileExists(gitConfigFile):
            wrap.add(["--ro-bind", gitConfigFile, gitConfigFile])
        wrap.add(["--bind", scratch, scratch])
        if dirExists(agentDir) and (not maskHome or not isPathWithinDir(homeDir, agentDir) or isPathWithinDir(workspace, agentDir)):
          wrap.add(["--tmpfs", agentDir, "--remount-ro", agentDir])
        for sdir in sensitiveReadDirs:
          if dirExists(sdir) and not isPathWithinDir(sdir, workspace) and
             (not maskHome or isPathWithinDir(workspace, sdir)):
            wrap.add(["--tmpfs", sdir, "--remount-ro", sdir])
        if maskHome:
          wrap.add(["--remount-ro", homeDir])
        wrap.add(["--chdir", cwd, "--", exe])
        (sandboxExe, wrap & args)
  else:
    raise newException(IOError, "Restricted subprocess execution is unavailable on this platform")

proc closeSandbox*(policy: SecurityPolicy) =
  if not policy.isNil and policy.sandboxTempDir.len > 0:
    try: removeDir(policy.sandboxTempDir)
    except OSError: discard
    policy.sandboxTempDir = ""

proc ensureScratchShell*(policy: SecurityPolicy) =
  if policy.scratchDir.len == 0:
    let dir = createTempDir("ni-session-", "")
    try:
      when defined(posix):
        setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
      policy.scratchDir = expandFilename(dir)
    except CatchableError:
      removeDir(dir)
      raise
  if policy.scratchShell.isNil:
    let isolated = newSecurityPolicy(policy.cwd, policy.agentDir)
    isolated.configureSandbox(sandboxReadOnly, policy.scratchDir)
    policy.scratchShell = isolated.sandboxWrap

type
  CodeModeResult* = object
    completed*: bool
    output*: seq[ContentBlock]
    consoleOutput*: seq[string]
    errorMessage*: string
    wallTimeSeconds*: float

  CodeModeToolCaller* = proc(toolName: string, args: JsonNode): ToolOutput {.closure.}

  CodeModeEngine* = ref object of RootObj
    name*: string
    inlineBudget*: int
    store*: Table[string, JsonNode]

method isAvailable*(engine: CodeModeEngine): bool {.base.} =
  ## Return true when a concrete JS/script VM backend is linked.
  false

method runScript*(
  engine: CodeModeEngine,
  scriptSource: string,
  callTool: CodeModeToolCaller,
  abort: AbortFlag
): CodeModeResult {.base.} =
  ## Execute a sandboxed orchestration script against registered tools.
  CodeModeResult(
    completed: false,
    output: @[],
    consoleOutput: @[],
    errorMessage: "Codemode VM is not enabled in this build of ni (QuickJS/WASM omitted for single-binary portability; deferred MCP tools are reachable via `tool_search`).",
    wallTimeSeconds: 0.0
  )

proc newReservedCodeModeEngine*(inlineBudget = 3000): CodeModeEngine =
  ## Instantiate the default placeholder Codemode engine with persistent KV store slot.
  CodeModeEngine(
    name: "reserved-noop",
    inlineBudget: inlineBudget,
    store: initTable[string, JsonNode]()
  )
