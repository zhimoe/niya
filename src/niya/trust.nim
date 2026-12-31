# Project trust store (~/.niya/agent/trust.json) and core runtime security policies.

import std/[json, options, os, sets, strutils, strtabs, tables, algorithm, tempfiles, uri]
when defined(windows):
  import std/winlean
when defined(posix):
  import std/[locks, posix]
import ./[types, config, shared_mutex]

const ProtectedProjectEntries = [
  "settings.json",
  "mcp.json",
  "extensions",
  "skills",
  "agents",
  "prompts",
  "themes",
  "SYSTEM.md",
  "APPEND_SYSTEM.md"
]

type
  SandboxKind* = enum
    sbNone = "none"
    sbSeatbelt = "seatbelt"       # macOS sandbox-exec profile wrapper
    sbBubblewrap = "bubblewrap"   # Linux bwrap namespace isolation
    sbWindowsJob = "windows_job"  # Reserved: Windows Job Object / restricted token

  SandboxMode* = enum
    sandboxOff = "off"
    sandboxReadOnly = "read-only"
    sandboxWorkspaceWrite = "workspace-write"

  CommandSandboxProc* = proc(exe: string, args: seq[string], cwd: string): tuple[exe: string, args: seq[string]] {.closure.}

  PermissionRuleDecision* = enum
    prdNone = "none"
    prdAllow = "allow"
    prdAsk = "ask"
    prdDeny = "deny"

  FileWritePermit* = object
    error*: string
    path, original, directoryGrant, reason: string
    action: PermissionAction
    existed: bool
    permissions: set[FilePermission]
    parentIdentity: tuple[device: DeviceId, file: FileId]
    rememberOutputDir: bool

  SecurityPolicy* = ref object
    grantLock, promptLock: SharedMutex
    cwd*: string
    additionalWorkspaces*: seq[string]
    agentDir*: string
    mode*: SecurityMode
    prompt*: PermissionPromptCallback
    sandboxKind*: SandboxKind
    sandboxMode*: SandboxMode
    sandboxTempDir*: string
    sandboxWrap*: CommandSandboxProc
    workspaceReadsOnly*: bool
    noNetwork*: bool
    turnTainted*: bool
    searchLinks: HashSet[string]
    rules*: PermissionRules
    sessionOutputDirs: Table[string, tuple[device: DeviceId, file: FileId]]
    sessionFetchOrigins*: HashSet[string]

proc sessionPermissionLabel*(action: PermissionAction): string =
  case action
  of paCreateOutsideFile: "Allow new files in this directory for the session"
  of paMcpTool: "Allow this origin for the session"
  else: ""

proc resetSessionPermissions*(policy: SecurityPolicy) =
  if policy.isNil:
    return
  acquire(policy.grantLock)
  defer: release(policy.grantLock)
  policy.sessionOutputDirs.clear()
  policy.sessionFetchOrigins.clear()
  policy.turnTainted = false
  policy.searchLinks.clear()

proc beginWebTurn*(policy: SecurityPolicy) =
  if policy.isNil: return
  acquire(policy.grantLock)
  defer: release(policy.grantLock)
  policy.turnTainted = false
  policy.searchLinks.clear()

proc rememberSearchLink*(policy: SecurityPolicy, link: string) =
  # Only URLs parsed from result fields, never snippets or model text.
  if policy.isNil or link.len > 2048 or not link.startsWith("https://") or
      link.contains({'?', '#', '@', '\\', chr(0)..chr(32), chr(127)}): return
  let host = link[8..^1].split('/', 1)[0]
  if '.' notin host or host[^1] notin Letters or
      not host.allCharsInSet(Letters + Digits + {'.', '-'}): return
  acquire(policy.grantLock)
  defer: release(policy.grantLock)
  if policy.searchLinks.len < 256: policy.searchLinks.incl(link)

proc webFetchOrigin*(rawUrl: string): string =
  ## Normalize an HTTP(S) URL to canonical `scheme://host[:port]` (dropping default ports 80/443 and trailing dots).
  let cleaned = rawUrl.strip()
  if cleaned.len == 0:
    return ""
  try:
    let u = parseUri(cleaned)
    let scheme = u.scheme.toLowerAscii()
    if scheme notin ["http", "https"]:
      return ""
    let host = u.hostname.toLowerAscii().strip(leading = false, chars = {'.'})
    if host.len == 0:
      return ""
    let port = u.port.strip()
    let includePort = port.len > 0 and not ((scheme == "http" and port == "80") or (scheme == "https" and port == "443"))
    let hostFmt = if ':' in host and not host.startsWith("["): "[" & host & "]" else: host
    if includePort: scheme & "://" & hostFmt & ":" & port
    else: scheme & "://" & hostFmt
  except CatchableError:
    ""

proc hasProxyCredentials(rawVal: string): bool =
  let s = rawVal.strip()
  if s.len == 0: return false
  let sep = s.find("://")
  let rest = if sep >= 0: s[sep + 3 .. ^1] else: s
  let slash = rest.find('/')
  let authority = if slash >= 0: rest[0 ..< slash] else: rest
  '@' in authority

proc safeCanonicalPath*(p: string, linkDepth = 0): string =
  ## Canonicalize p by resolving symlinks component-by-component BEFORE collapsing `..`,
  ## matching OS kernel path resolution so `link/../secret` cannot bypass containment.
  if p.len == 0:
    return ""
  let rawAbs = if p.isAbsolute: p else: getCurrentDir() / p
  let unified = rawAbs.replace('\\', '/')
  var root = ""
  var restStart = 0
  when defined(windows):
    if unified.len >= 2 and unified[1] == ':':
      root = unified[0 .. 1] & "/"
      restStart = if unified.len >= 3 and unified[2] == '/': 3 else: 2
    elif unified.startsWith("//"):
      # UNC prefix //server/share
      let s1 = unified.find('/', 2)
      let s2 = if s1 >= 0: unified.find('/', s1 + 1) else: -1
      if s2 >= 0:
        root = unified[0 .. s2]
        restStart = s2 + 1
      else:
        root = unified
        restStart = unified.len
    elif unified.startsWith("/"):
      root = "/"
      restStart = 1
  else:
    if unified.startsWith("/"):
      root = "/"
      restStart = 1

  var segments: seq[string] = @[]
  for part in unified[restStart .. ^1].split('/'):
    if part.len > 0 and part != ".":
      segments.add(part)

  var cur = root
  if cur.len > 0 and dirExists(cur):
    try:
      cur = normalizedPath(expandFilename(cur))
    except CatchableError:
      discard

  for idx, seg in segments:
    if seg == "..":
      if symlinkExists(cur):
        if linkDepth >= 40:
          raise newException(IOError, "Too many symlinks while resolving " & p)
        var target = resolvePathFrom(expandSymlink(cur), parentDir(cur))
        for remIdx in idx ..< segments.len:
          target.add("/" & segments[remIdx])
        return safeCanonicalPath(target, linkDepth + 1)
      let parent = parentDir(cur)
      if parent.len > 0:
        cur = parent
      continue

    let next = if cur.len == 0 or cur.endsWith("/") or cur.endsWith("\\"): cur & seg
               else: cur / seg
    if symlinkExists(next):
      if linkDepth >= 40:
        raise newException(IOError, "Too many symlinks while resolving " & p)
      var target = resolvePathFrom(expandSymlink(next), cur)
      for remIdx in (idx + 1) ..< segments.len:
        target.add("/" & segments[remIdx])
      return safeCanonicalPath(target, linkDepth + 1)
    if dirExists(next) or fileExists(next):
      try:
        cur = normalizedPath(expandFilename(next))
      except CatchableError:
        cur = next
    else:
      cur = next

  result = normalizedPath(cur)
  when defined(windows):
    result = result.replace('/', '\\').toLowerAscii()

proc pathsEqualPlatform*(a, b: string): bool =
  safeCanonicalPath(a) == safeCanonicalPath(b)

proc isPathWithinDir*(baseDir, candidatePath: string): bool =
  ## Check whether candidatePath is equal to or nested inside baseDir after symlink resolution.
  let baseNorm = safeCanonicalPath(baseDir)
  let candNorm = safeCanonicalPath(candidatePath)
  if candNorm == baseNorm:
    return true
  let sep = when defined(windows): '\\' else: '/'
  let prefix = if baseNorm.endsWith($sep): baseNorm else: baseNorm & $sep
  candNorm.startsWith(prefix)

proc isSensitivePath*(policy: SecurityPolicy, targetPath: string): tuple[sensitive: bool, reason: string]
proc askOrDeny(policy: SecurityPolicy, action: PermissionAction, target, reason: string,
               promptOverride: PermissionPromptCallback = nil): string

proc globMatchImpl*(pattern, text: string, isPath: bool): bool =
  ## Polynomial O(P * S) glob matcher supporting `*`, `**`, and `?` without backtracking ReDoS.
  let tLen = text.len
  var prev = newSeq[bool](tLen + 1)
  var cur = newSeq[bool](tLen + 1)
  prev[0] = true

  var p = 0
  while p < pattern.len:
    for j in 0 .. tLen:
      cur[j] = false
    if pattern[p] == '*':
      if p + 1 < pattern.len and pattern[p + 1] == '*':
        while p < pattern.len and pattern[p] == '*':
          inc p
        cur[0] = prev[0]
        for j in 1 .. tLen:
          cur[j] = prev[j] or cur[j - 1]
      else:
        inc p
        cur[0] = prev[0]
        if isPath:
          for j in 1 .. tLen:
            cur[j] = prev[j] or (text[j - 1] != '/' and cur[j - 1])
        else:
          for j in 1 .. tLen:
            cur[j] = prev[j] or cur[j - 1]
    elif pattern[p] == '?':
      inc p
      if isPath:
        for j in 1 .. tLen:
          cur[j] = prev[j - 1] and text[j - 1] != '/'
      else:
        for j in 1 .. tLen:
          cur[j] = prev[j - 1]
    else:
      let ch = pattern[p]
      inc p
      for j in 1 .. tLen:
        cur[j] = prev[j - 1] and text[j - 1] == ch
    swap(prev, cur)
  prev[tLen]

proc matchPermissionRule*(rule, toolKind, target: string, cwd = ""): bool =
  ## Match rules like `bash(git status*)`, `shell(nimble test*)`, `read(src/**)`, `write(*.md)`, or bare `bash`.
  let trimmed = rule.strip()
  if trimmed.len == 0:
    return false
  let openParen = trimmed.find('(')
  var ruleTool = trimmed.toLowerAscii()
  var pattern = ""
  var hasPattern = false
  if openParen > 0 and trimmed.endsWith(")"):
    ruleTool = trimmed[0 ..< openParen].strip().toLowerAscii()
    pattern = trimmed[openParen + 1 ..< trimmed.high].strip()
    hasPattern = true

  let kindLow = toolKind.toLowerAscii()
  let toolMatch =
    if ruleTool == "*": true
    elif ruleTool == kindLow: true
    elif ruleTool == "shell" and kindLow in ["bash", "powershell"]: true
    elif ruleTool in ["bash", "powershell"] and kindLow in ["bash", "powershell"]: true
    else: false
  if not toolMatch:
    return false
  if not hasPattern or pattern == "*" or pattern == "**":
    return true

  if kindLow in ["mcp", "web_fetch", "web_search"]:
    return globMatchImpl(pattern, target, isPath = false)
  if kindLow in ["bash", "powershell", "shell"]:
    proc collapseWs(s: string): string =
      s.strip().splitWhitespace().join(" ")
    let normCmd = collapseWs(target)
    let normPat = collapseWs(pattern)
    when defined(windows):
      return globMatchImpl(normPat.toLowerAscii(), normCmd.toLowerAscii(), isPath = false)
    else:
      return globMatchImpl(normPat, normCmd, isPath = false)
  else:
    let normPat = pattern.replace('\\', '/')
    let canonTarget = safeCanonicalPath(target)
    let normAbs = canonTarget.replace('\\', '/')
    var candidates = @[normAbs]
    let baseDir = if cwd.len > 0: safeCanonicalPath(cwd) else: safeCanonicalPath(getCurrentDir())
    let rel = try: relativePath(canonTarget, baseDir).replace('\\', '/')
      except CatchableError: ""
    if rel.len > 0 and not rel.startsWith("..") and rel != ".":
      candidates.add(rel)
    for cand in candidates:
      when defined(windows):
        if globMatchImpl(normPat.toLowerAscii(), cand.toLowerAscii(), isPath = true):
          return true
      else:
        if globMatchImpl(normPat, cand, isPath = true):
          return true
    false

proc extractEmbeddedShellSubcommands(cmd: string): seq[string]
proc skipCommandWrappers(toks: seq[string]): int

proc matchesRestriction(rule, kind, target, cwd: string, depth = 0): bool =
  if matchPermissionRule(rule, kind, target, cwd): return true
  if kind notin ["bash", "shell", "powershell"]: return false
  for part in target.split({';', '&', '|', '(', ')', '\n'}):
    var words = part.splitWhitespace()
    let i = skipCommandWrappers(words)
    if i >= words.len: continue
    words[i] = words[i].replace("\\", "").replace("\"", "").replace("'", "")
    if matchPermissionRule(rule, kind, words[i..^1].join(" "), cwd): return true
    words[i] = extractFilename(words[i])
    if matchPermissionRule(rule, kind, words[i..^1].join(" "), cwd): return true
  if depth < 4:
    for sub in extractEmbeddedShellSubcommands(target):
      if sub != target and matchesRestriction(rule, kind, sub, cwd, depth + 1): return true

proc evaluatePermissionRules(policy: SecurityPolicy, toolKind, target: string):
    tuple[decision: PermissionRuleDecision, matchedRule: string] =
  ## Evaluate user-scoped permission rules with precedence: deny > ask > allow.
  if policy.isNil:
    return (prdNone, "")
  for r in policy.rules.deny:
    if matchesRestriction(r, toolKind, target, policy.cwd):
      return (prdDeny, r)
  for r in policy.rules.ask:
    if matchesRestriction(r, toolKind, target, policy.cwd):
      return (prdAsk, r)
  for r in policy.rules.allow:
    if matchPermissionRule(r, toolKind, target, policy.cwd):
      return (prdAllow, r)
  (prdNone, "")

proc isWithinWorkspace*(policy: SecurityPolicy, path: string): bool =
  ## Return true when `path` is inside the primary `cwd` or any authorized additional workspace root.
  if policy.isNil: return true
  if isPathWithinDir(policy.cwd, path):
    return true
  for extra in policy.additionalWorkspaces:
    if isPathWithinDir(extra, path):
      return true
  false

proc addWorkspaceDir*(policy: SecurityPolicy, rawDir: string): tuple[ok: bool, path, error: string] =
  ## Validate and register an additional workspace root directory.
  if policy.isNil:
    return (false, "", "Security policy is unavailable")
  let trimmed = rawDir.strip()
  if trimmed.len == 0:
    return (false, "", "Directory path is required")
  let resolved = safeCanonicalPath(resolvePathFrom(trimmed, policy.cwd))
  if not dirExists(resolved):
    return (false, "", "Directory does not exist: " & resolved)
  if isRootDir(resolved) or isPathWithinDir(resolved, safeCanonicalPath(getHomeDir())):
    return (false, "", "Cannot add a filesystem root, home or its ancestor: " & resolved)
  if policy.agentDir.len > 0 and (isPathWithinDir(policy.agentDir, resolved) or
      isPathWithinDir(resolved, policy.agentDir)):
    return (false, "", "Cannot add agent configuration directory as a workspace root: " & resolved)
  let (sensitive, why) = policy.isSensitivePath(resolved)
  if sensitive:
    return (false, "", "Cannot add sensitive directory as a workspace root: " & why)
  if isPathWithinDir(policy.cwd, resolved) and cmpPaths(policy.cwd, resolved) == 0:
    return (true, resolved, "")
  for existing in policy.additionalWorkspaces:
    if cmpPaths(existing, resolved) == 0:
      return (true, resolved, "")
  policy.additionalWorkspaces.add(resolved)
  (true, resolved, "")

proc niyaOutputTempDir*(): string =
  ## Default host spill directory for oversized MCP / command outputs.
  when defined(posix):
    getTempDir() / ("niya-output-" & $getuid())
  else:
    getTempDir() / "niya-output"

proc niyaOutputTempDirs*(): seq[string] =
  ## Candidate read-only spill directories (covering both TMPDIR and /tmp on POSIX).
  let primary = niyaOutputTempDir()
  if primary.len > 0:
    result.add(primary)
  when defined(posix):
    let slashTmp = "/tmp/niya-output-" & $getuid()
    if slashTmp != primary:
      result.add(slashTmp)

proc isSpillReadablePath(path: string): bool =
  for dir in niyaOutputTempDirs():
    if dir.len > 0 and isPathWithinDir(dir, path):
      return true
  false

proc isSkillReadablePath(policy: SecurityPolicy, path: string): bool =
  ## User and project skill files are intentionally readable inside the sandbox
  ## while the rest of the agent configuration directory remains protected.
  if policy.isNil:
    return false
  if policy.agentDir.len > 0 and isPathWithinDir(policy.agentDir / "skills", path):
    return true
  let home = getHomeDir()
  if home.len > 0 and isPathWithinDir(home / ".agents" / "skills", path):
    return true
  false

proc checkFileRead*(policy: SecurityPolicy, path: string,
                    promptOverride: PermissionPromptCallback = nil): string =
  if policy.isNil:
    return ""
  if policy.sandboxMode != sandboxOff or policy.workspaceReadsOnly:
    let inWorkspace = policy.isWithinWorkspace(path)
    let inSandboxTemp = policy.sandboxTempDir.len > 0 and
      isPathWithinDir(policy.sandboxTempDir, path)
    let inSpillTemp = isSpillReadablePath(path)
    let inSkillDir = policy.isSkillReadablePath(path)
    if (not inWorkspace and not inSandboxTemp and not inSpillTemp and not inSkillDir) or
        (policy.agentDir.len > 0 and isPathWithinDir(policy.agentDir, path) and not inSkillDir):
      return "Sandbox only allows file tools to access the workspace: " & path
    if policy.workspaceReadsOnly and policy.isSensitivePath(path).sensitive:
      return "Subagents cannot read sensitive workspace files: " & path
  let (ruleDec, matchedRule) = policy.evaluatePermissionRules("read", path)
  case ruleDec
  of prdDeny:
    return "Blocked by permission deny rule (" & matchedRule & "): " & path
  of prdAsk:
    return policy.askOrDeny(paSensitiveFile, path, "Matched permission ask rule: " & matchedRule, promptOverride)
  else:
    discard
  ""

proc checkUserAttachedImageRead*(policy: SecurityPolicy, path: string,
                                 promptOverride: PermissionPromptCallback = nil): string =
  ## Validate a local image explicitly pasted or dragged by the user (e.g. Rex temp PNG or Desktop screenshot).
  ## Unlike LLM file tools, user-pasted images may live outside the workspace, while sensitive/denied paths stay blocked.
  if policy.isNil:
    return ""
  let (sensitive, why) = policy.isSensitivePath(path)
  if sensitive:
    return "Cannot attach sensitive file: " & why
  if policy.agentDir.len > 0 and isPathWithinDir(policy.agentDir, path):
    return "Cannot attach file inside agent configuration directory: " & path
  let (ruleDec, matchedRule) = policy.evaluatePermissionRules("read", path)
  case ruleDec
  of prdDeny:
    return "Blocked by permission deny rule (" & matchedRule & "): " & path
  of prdAsk:
    return policy.askOrDeny(paSensitiveFile, path, "Matched permission ask rule: " & matchedRule, promptOverride)
  else:
    discard
  ""

proc checkMcpAccess*(policy: SecurityPolicy, name: string): string =
  ## Check both spellings of resource aliases before dispatching to the transport.
  if policy.isNil: return ""
  let names = case name
    of "list_mcp_resources", "mcp_list_resources": @["list_mcp_resources", "mcp_list_resources"]
    of "read_mcp_resource", "mcp_read_resource": @["read_mcp_resource", "mcp_read_resource"]
    else: @[name]
  var ask = ""
  for target in names:
    for kind in ["mcp", target]:
      let (decision, rule) = policy.evaluatePermissionRules(kind, target)
      case decision
      of prdDeny: return "Blocked by permission deny rule (" & rule & "): " & name
      of prdAsk: ask = rule
      else: discard
  if ask.len > 0:
    return policy.askOrDeny(paRuleAsk, name, "Matched permission ask rule: " & ask)
  ""

proc checkNetworkAccess*(policy: SecurityPolicy, toolKind, target: string,
                         promptOverride: PermissionPromptCallback = nil): string =
  if policy.isNil:
    return ""
  if policy.noNetwork:
    return "Network access is disabled for this subagent profile."
  let (ruleDec, matchedRule) = policy.evaluatePermissionRules(toolKind, target)
  case ruleDec
  of prdDeny:
    return "Blocked by permission deny rule (" & matchedRule & "): " & target
  of prdAsk:
    return policy.askOrDeny(paRuleAsk, target, "Matched permission ask rule: " & matchedRule, promptOverride)
  of prdAllow:
    return ""
  else:
    discard
  # Taint reapproval for web_fetch when the turn has ingested untrusted external data.
  # web_search intentionally skips taint reapproval (while keeping its own output tainted).
  if toolKind == "web_fetch" and policy.turnTainted and policy.mode != smYolo:
    acquire(policy.promptLock)
    defer: release(policy.promptLock)
    let origin = webFetchOrigin(target)
    block:
      acquire(policy.grantLock)
      defer: release(policy.grantLock)
      if policy.mode == smAuto and target in policy.searchLinks: return ""
      if origin.len > 0 and origin in policy.sessionFetchOrigins: return ""
    let prompt = if promptOverride.isNil: policy.prompt else: promptOverride
    if not prompt.isNil:
      let labelTarget = if origin.len > 0: origin else: target
      let dec = prompt(paMcpTool, labelTarget, "Tainted turn requests web_fetch to " & labelTarget)
      case dec
      of pdAllow:
        return ""
      of pdAllowSession:
        if origin.len > 0:
          acquire(policy.grantLock)
          defer: release(policy.grantLock)
          policy.sessionFetchOrigins.incl(origin)
        return ""
      of pdDeny:
        return "Blocked by user security prompt: tainted turn web_fetch to " & labelTarget
  ""

proc processEnvironment*(policy: SecurityPolicy): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  let sandboxed = not policy.isNil and policy.sandboxMode != sandboxOff
  const passthrough = ["PATH", "HOME", "USER", "SHELL", "TERM", "LANG", "TZ",
    "GOCACHE", "GOPATH", "GOMODCACHE", "GOROOT", "GOTMPDIR",
    "RUSTUP_HOME", "CARGO_HOME", "RUSTUP_TOOLCHAIN"]
  const proxyKeys = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
    "http_proxy", "https_proxy", "all_proxy", "no_proxy"]
  let allowProxy = policy.isNil or not policy.noNetwork
  for key, value in envPairs():
    if not sandboxed or key in passthrough or key.startsWith("LC_"):
      result[key] = value
    elif allowProxy and key in proxyKeys and not hasProxyCredentials(value):
      result[key] = value
  if not policy.isNil:
    let temp = policy.sandboxTempDir
    for key in ["TMPDIR", "TMP", "TEMP"]:
      if temp.len > 0:
        result[key] = temp
    if sandboxed:
      if policy.sandboxMode == sandboxReadOnly:
        result["GIT_OPTIONAL_LOCKS"] = "0"
      when defined(posix):
        result["GIT_CONFIG_GLOBAL"] = "/dev/null"
      if temp.len > 0:
        result["XDG_CONFIG_HOME"] = temp / ".config"
        result["XDG_CACHE_HOME"] = temp / ".cache"
        if not result.hasKey("GOCACHE") or result["GOCACHE"].len == 0:
          result["GOCACHE"] = temp / "go-build"
        if not result.hasKey("GOPATH") or result["GOPATH"].len == 0:
          result["GOPATH"] = temp / "gopath"
        if not result.hasKey("GOMODCACHE") or result["GOMODCACHE"].len == 0:
          result["GOMODCACHE"] = temp / "gomodcache"
        if not result.hasKey("GOTMPDIR") or result["GOTMPDIR"].len == 0:
          result["GOTMPDIR"] = temp / "go-tmp"
        if not result.hasKey("CARGO_HOME") or result["CARGO_HOME"].len == 0:
          result["CARGO_HOME"] = temp / "cargo"

proc wrapProcess*(policy: SecurityPolicy, exe: string, args: seq[string], cwd: string):
    tuple[exe: string, args: seq[string]] =
  if not policy.isNil and not policy.sandboxWrap.isNil:
    let resolved = if exe.isAbsolute: exe elif DirSep in exe: cwd / exe else: findExe(exe)
    if resolved.len == 0:
      raise newException(IOError, "Executable not found: " & exe)
    return policy.sandboxWrap(resolved, args, cwd)
  (exe, args)

# Project trust (~/.niya/agent/trust.json)

proc hasProtectedProjectResources*(cwd: string): bool =
  ## Return true when cwd contains trust-gated .niya/* resources, ancestor .agents/skills,
  ## or project instruction files (AGENTS.override.md / AGENTS.md / CLAUDE.md).
  let absCwd = normalizedPath(if cwd.isAbsolute: cwd else: getCurrentDir() / cwd)
  let projectDir = absCwd / ProjectConfigDirName
  for entry in ProtectedProjectEntries:
    let candidate = projectDir / entry
    if fileExists(candidate) or dirExists(candidate):
      return true

  let homeCanon = safeCanonicalPath(getHomeDir())
  let userAgentsSkills = safeCanonicalPath(getHomeDir() / ".agents" / "skills")
  var cur = absCwd
  while cur.len > 0:
    let curCanon = safeCanonicalPath(cur)
    if curCanon == homeCanon:
      break
    for group in ContextCandidateGroups:
      for name in group:
        if fileExists(cur / name):
          return true
    let projAgentsSkills = cur / ".agents" / "skills"
    if dirExists(projAgentsSkills) and safeCanonicalPath(projAgentsSkills) != userAgentsSkills:
      return true
    if dirExists(cur / ".git") or fileExists(cur / ".git"):
      break
    let parent = parentDir(cur)
    if parent == cur or parent.len == 0:
      break
    cur = parent
  false

proc readTrustStore(agentDir: string, strict = false): Table[string, Option[bool]] =
  ## Load ~/.niya/agent/trust.json mapping canonical paths to true, false, or null.
  result = initTable[string, Option[bool]]()
  let path = agentDir / "trust.json"
  if not fileExists(path):
    return
  try:
    let node = parseJson(stripUtf8Bom(readFile(path)))
    if node.kind != JObject:
      if strict: raise newException(IOError, "Invalid trust store")
      return
    for k, v in node.pairs:
      case v.kind
      of JBool:
        result[k] = some(v.getBool())
      of JNull:
        result[k] = none(bool)
      else:
        if strict: raise newException(IOError, "Invalid trust entry: " & k)
  except CatchableError:
    if strict: raise

proc saveProjectTrust*(agentDir, dirPath: string, decision: Option[bool]) =
  ## Persist a project trust decision (true, false, or null to clear) into trust.json.
  createDir(agentDir)
  let path = agentDir / "trust.json"
  var store = readTrustStore(agentDir, strict = true)
  let normTarget = safeCanonicalPath(dirPath)
  var matchedKey = ""
  for k in store.keys:
    if safeCanonicalPath(k) == normTarget:
      matchedKey = k
      break
  let targetKey = if matchedKey.len > 0: matchedKey else: normalizedPath(if dirPath.isAbsolute: dirPath else: getCurrentDir() / dirPath)
  store[targetKey] = decision

  var sortedKeys: seq[string] = @[]
  for k in store.keys:
    sortedKeys.add(k)
  sortedKeys.sort()

  var outObj = newJObject()
  for k in sortedKeys:
    let v = store[k]
    if v.isSome:
      outObj[k] = %v.get
    else:
      outObj[k] = newJNull()
  writeFileAtomic(path, outObj.pretty() & "\n")

proc lookupSavedTrust*(agentDir, cwd: string): Option[bool] =
  ## Find nearest saved boolean trust decision for cwd or any parent directory.
  let store = readTrustStore(agentDir)
  if store.len == 0:
    return none(bool)
  var cur = normalizedPath(if cwd.isAbsolute: cwd else: getCurrentDir() / cwd)
  while cur.len > 0:
    let curCanon = safeCanonicalPath(cur)
    for k, val in store.pairs:
      if val.isSome and safeCanonicalPath(k) == curCanon:
        return val
    let parent = parentDir(cur)
    if parent == cur or parent.len == 0:
      break
    cur = parent
  none(bool)

proc resolveProjectTrust*(
  cwd, agentDir: string,
  defaultMode: ProjectTrustMode,
  cliOverride = none(bool),
  interactivePrompt: proc(projectPath: string): Option[ tuple[trusted: bool, persist: bool] ] = nil
): bool =
  ## Resolve project trust in order: CLI flag -> trust.json -> defaultProjectTrust / prompt.
  if cliOverride.isSome:
    return cliOverride.get

  if not hasProtectedProjectResources(cwd):
    return false

  let saved = lookupSavedTrust(agentDir, cwd)
  if saved.isSome:
    return saved.get

  case defaultMode
  of ptmAlways:
    return true
  of ptmNever:
    return false
  of ptmAsk:
    if interactivePrompt.isNil:
      return false
    let answer = interactivePrompt(cwd)
    if answer.isNone:
      return false
    if answer.get.persist:
      saveProjectTrust(agentDir, cwd, some(answer.get.trusted))
    return answer.get.trusted

proc sessionLookupConfig*(cwd, agentDir: string): ConfigBundle =
  ## Match noninteractive session creation without reading untrusted project settings.
  result = loadConfigBundle(cwd, agentDir, projectTrusted = false, loadContext = false)
  if resolveProjectTrust(cwd, result.agentDir, result.settings.defaultProjectTrust):
    result = loadConfigBundle(cwd, result.agentDir, projectTrusted = true, loadContext = false)

# Runtime SecurityPolicy (file boundaries, sensitive credentials, destructive commands)

proc newSecurityPolicy*(
  cwd, agentDir: string,
  mode = smAuto,
  prompt: PermissionPromptCallback = nil
): SecurityPolicy =
  SecurityPolicy(
    grantLock: newSharedMutex(), promptLock: newSharedMutex(),
    cwd: normalizedPath(if cwd.isAbsolute: cwd else: getCurrentDir() / cwd),
    agentDir: agentDir,
    mode: mode,
    prompt: prompt,
    sandboxKind: sbNone,
    sandboxWrap: nil
  )

proc isSensitivePath*(policy: SecurityPolicy, targetPath: string): tuple[sensitive: bool, reason: string] =
  ## Detect credential files, SSH keys, dotenv secrets, and git hook executables.
  let canon = safeCanonicalPath(targetPath)
  let base = extractFilename(canon).toLowerAscii()
  let posixCanon = canon.replace('\\', '/').toLowerAscii()

  if policy.agentDir.len > 0 and isPathWithinDir(policy.agentDir, targetPath) and
      (base in ["auth.json", "mcp-auth.json", "trust.json", "settings.json", "mcp.json", "models.json"] or
       isPathWithinDir(policy.agentDir / "mcp-credentials", targetPath)):
    return (true, "Modifies protected agent credential/config store (" & base & ")")
  if "/.ssh/" in posixCanon or base in ["id_rsa", "id_ed25519", "authorized_keys"]:
    return (true, "Touches SSH key or configuration (" & base & ")")
  if "/.aws/credentials" in posixCanon or "/.kube/config" in posixCanon or
      "/.gnupg/" in posixCanon or base == ".netrc":
    return (true, "Touches cloud/credential configuration (" & base & ")")
  if base == ".env" or base.startsWith(".env."):
    if not base.endsWith(".example") and not base.endsWith(".sample") and not base.endsWith(".template"):
      return (true, "Touches environment secret file (" & base & ")")
  if "/.git/hooks/" in posixCanon or posixCanon.endsWith("/.git/config"):
    return (true, "Modifies executable Git hook or repository config")
  (false, "")

proc askOrDeny(policy: SecurityPolicy, action: PermissionAction, target, reason: string,
               promptOverride: PermissionPromptCallback): string =
  let prompt = if promptOverride.isNil: policy.prompt else: promptOverride
  if not prompt.isNil:
    acquire(policy.promptLock)
    defer: release(policy.promptLock)
    let dec = prompt(action, target, reason)
    if dec == pdAllow:
      return ""
    return "Blocked by user security prompt: " & reason
  "Blocked by security policy (" & $policy.mode & " mode, non-interactive): " & reason

proc systemTempPath(path: string): bool =
  let temp = getTempDir()
  if temp.len > 0 and dirExists(temp):
    let root = safeCanonicalPath(temp)
    if path != root and parentDir(root).len > 0 and root != safeCanonicalPath(getHomeDir()) and
        isPathWithinDir(root, path):
      return true
  when defined(posix):
    for root in ["/tmp", "/var/tmp"]:
      if dirExists(root) and not pathsEqualPlatform(root, path) and isPathWithinDir(root, path):
        return true
  false

proc beginFileMutation*(policy: SecurityPolicy, targetPath: string, isEdit: bool): FileWritePermit =
  result.path = targetPath
  result.original = targetPath
  if policy.isNil:
    return
  if policy.sandboxMode == sandboxReadOnly or policy.workspaceReadsOnly:
    result.error = "Read-only sandbox prohibits editing workspace files"
    return
  try:
    result.path = safeCanonicalPath(targetPath)
    let path = result.path
    if symlinkExists(targetPath):
      result.error = "Write to the resolved file directly: " & targetPath
      return
    let (rule, matched) = policy.evaluatePermissionRules(if isEdit: "edit" else: "write", targetPath)
    if rule == prdDeny:
      result.error = "Blocked by permission deny rule (" & matched & "): " & targetPath
      return
    result.error = policy.checkFileRead(targetPath)
    if result.error.len > 0:
      return
    if fileExists(path):
      let info = getFileInfo(path, followSymlink = false)
      if info.kind != pcFile or info.isSpecial:
        result.error = "Expected a regular file: " & path
        return
      result.existed = true
      result.permissions = info.permissions
    let segments = path.replace('\\', '/').toLowerAscii().split('/')
    let originalSegments = normalizedPath(targetPath).replace('\\', '/').toLowerAscii().split('/')
    let (sensitive, why) = policy.isSensitivePath(path)
    if sensitive or ".git" in segments or ".git" in originalSegments or
        ProjectConfigDirName in segments or ProjectConfigDirName in originalSegments or
        (policy.agentDir.len > 0 and isPathWithinDir(policy.agentDir, path)):
      result.action = paSensitiveFile
      result.reason = if sensitive: why else: "Modifies protected Git or agent metadata"
      return
    if rule == prdAsk:
      result.action = if isEdit: paFileEdit else: paFileWrite
      result.reason = "Matched permission ask rule: " & matched
      return
    if rule == prdAllow or policy.mode == smYolo:
      return
    if policy.isWithinWorkspace(path):
      return
    if not result.existed and systemTempPath(path):
      return
    if not result.existed:
      let parent = parentDir(path)
      if dirExists(parent):
        let identity = getFileInfo(parent).id
        acquire(policy.grantLock)
        defer: release(policy.grantLock)
        if policy.sessionOutputDirs.hasKey(parent) and policy.sessionOutputDirs[parent] == identity:
          result.directoryGrant = parent
          result.parentIdentity = identity
          return
        result.action = paCreateOutsideFile
        result.directoryGrant = parent
        result.parentIdentity = identity
        result.reason = "Create file in " & parent
        return
    result.action = paOutsideWorkspace
    result.reason = "Target path is outside workspace root (" & policy.cwd & ")"
  except CatchableError as e:
    result.error = "Cannot check write permissions: " & e.msg

proc confirmFileMutation*(policy: SecurityPolicy, permit: var FileWritePermit, diff = ""): string =
  if permit.error.len > 0 or permit.reason.len == 0:
    return permit.error
  let reason = if diff.len > 0: permit.reason & "\n" & diff else: permit.reason
  if policy.prompt.isNil:
    return "Blocked by security policy (" & $policy.mode & " mode, non-interactive): " & permit.reason
  acquire(policy.promptLock)
  defer: release(policy.promptLock)
  case policy.prompt(permit.action, permit.path, reason)
  of pdAllow: discard
  of pdAllowSession:
    if permit.action.sessionPermissionLabel().len == 0:
      return "This operation requires one-time approval"
    permit.rememberOutputDir = permit.action == paCreateOutsideFile
  of pdDeny: return "Blocked by user security prompt: " & permit.reason
  ""

proc verifySource*(permit: FileWritePermit, path: string, expected = none(string)) =
  if symlinkExists(path) or not pathsEqualPlatform(safeCanonicalPath(path), permit.path) or
      not fileExists(path) or (expected.isSome and readFile(path) != expected.get):
    raise newException(IOError, "Source changed during mutation: " & path)

proc needsConfirmation*(permit: FileWritePermit): bool =
  permit.reason.len > 0

proc checkFileMutation*(policy: SecurityPolicy, targetPath: string, isEdit: bool): string =
  var permit = policy.beginFileMutation(targetPath, isEdit)
  policy.confirmFileMutation(permit)

when defined(posix):
  var umaskProbeLock: Lock
  initLock(umaskProbeLock)

  proc currentProcessUmask(): int =
    when defined(linux):
      try:
        for line in readFile("/proc/self/status").splitLines():
          if line.startsWith("Umask:"):
            let oct = line[6 .. ^1].strip()
            if oct.len > 0:
              return parseOctInt(oct)
      except CatchableError:
        discard
    acquire(umaskProbeLock)
    defer: release(umaskProbeLock)
    let m = posix.umask(0)
    discard posix.umask(m)
    int(m)

  proc defaultNewFilePermissions*(): set[FilePermission] =
    ## Compute default permissions for a newly created regular file (`0666 & ~umask`).
    let mode = 0o666 and (not currentProcessUmask())
    if (mode and 0o400) != 0: result.incl(fpUserRead)
    if (mode and 0o200) != 0: result.incl(fpUserWrite)
    if (mode and 0o040) != 0: result.incl(fpGroupRead)
    if (mode and 0o020) != 0: result.incl(fpGroupWrite)
    if (mode and 0o004) != 0: result.incl(fpOthersRead)
    if (mode and 0o002) != 0: result.incl(fpOthersWrite)

proc commitFileMutation*(policy: SecurityPolicy, permit: FileWritePermit, content: string,
                         expectedContent = none(string)) =
  template checkExpectedContent(path: string) =
    if expectedContent.isSome and (not fileExists(path) or readFile(path) != expectedContent.get):
      raise newException(IOError, "File changed before write. Read the current file and retry: " & path)
  if policy.isNil:
    checkExpectedContent(permit.path)
    writeFile(permit.path, content)
    return
  let path = permit.path
  let parent = parentDir(path)
  if safeCanonicalPath(permit.original) != path:
    raise newException(IOError, "Target path changed before write: " & path)
  if parent.len > 0 and not dirExists(parent):
    createDir(parent)
  let (file, temp) = createTempFile(".niya-write-", "", parent)
  defer:
    if fileExists(temp):
      try: removeFile(temp)
      except OSError: discard
  try: file.write(content)
  finally: file.close()
  if getFileSize(temp) != content.len:
    raise newException(IOError, "Could not write all bytes to " & path)
  if permit.existed:
    setFilePermissions(temp, permit.permissions)
  else:
    when defined(posix):
      let keepPrivate = policy.isSensitivePath(path).sensitive or
        (policy.agentDir.len > 0 and isPathWithinDir(policy.agentDir, path))
      if not keepPrivate:
        setFilePermissions(temp, defaultNewFilePermissions())
  if symlinkExists(permit.original) or safeCanonicalPath(permit.original) != path or
      (permit.directoryGrant.len > 0 and getFileInfo(parent).id != permit.parentIdentity):
    raise newException(IOError, "Target changed before write. Review its current version: " & path)
  checkExpectedContent(path)
  if permit.existed:
    moveFile(temp, path)
  else:
    if fileExists(path):
      raise newException(IOError, "File was created before write. Read the current file and retry: " & path)
    when defined(windows):
      if moveFileW(newWideCString(temp), newWideCString(path)) == 0:
        raiseOSError(osLastError(), path)
    else:
      createHardlink(temp, path)
      removeFile(temp)
  if permit.rememberOutputDir:
    acquire(policy.grantLock)
    defer: release(policy.grantLock)
    policy.sessionOutputDirs[parent] = permit.parentIdentity

proc normalizeCommandForCheck(cmd: string): string =
  ## Lowercase, strip simple shell quote obfuscation, and collapse whitespace.
  var buf = newStringOfCap(cmd.len)
  var prevSpace = true
  for ch in cmd:
    if ch in {'"', '\'', '\\'}:
      continue
    if ch in {' ', '\t', '\r', '\n'}:
      if not prevSpace:
        buf.add(' ')
        prevSpace = true
    else:
      buf.add(ch.toLowerAscii())
      prevSpace = false
  buf.strip()

proc isDangerousRmTarget(raw: string): bool =
  var t = raw
  while "//" in t:
    t = t.replace("//", "/")
  while t.len > 1 and t.endsWith("/."):
    t = t[0 ..< t.len - 2]
    if t.len == 0: t = "/"
  t in ["/", "/*", "~", "~/", "~/*", "$home", "$home/", "$home/*", "${home}", "${home}/", "${home}/*"]

proc skipCommandWrappers(toks: seq[string]): int =
  var i = 0
  while i < toks.len:
    let t = toks[i]
    if t in ["sudo", "env", "command", "nohup", "exec", "time", "setsid", "builtin",
             "timeout", "nice", "ionice", "stdbuf", "xargs"]:
      inc i
      while i < toks.len:
        if toks[i].startsWith("-"):
          let flag = toks[i]
          inc i
          if flag in ["-u", "-g", "-C", "-h", "-p", "-U", "-n", "-s", "-k", "-I", "-L", "-P", "-c", "-i", "-o", "-e"] and i < toks.len:
            inc i
        elif t == "timeout" and toks[i].len > 0 and toks[i][0] in {'0'..'9'}:
          inc i
        elif '=' in toks[i] and not toks[i].startsWith("="):
          inc i
        else:
          break
    elif '=' in t and not t.startsWith("="):
      inc i
    else:
      break
  i

proc lexShellRawWords(cmd: string): seq[string] =
  ## Lightweight quote-aware shell word lexer preserving sub-command strings for recursive inspection.
  var cur = ""
  var inSingle = false
  var inDouble = false
  var i = 0
  template flushCur() =
    if cur.len > 0:
      result.add(cur)
      cur.setLen(0)
  while i < cmd.len:
    let ch = cmd[i]
    if inSingle:
      if ch == '\'':
        inSingle = false
      else:
        cur.add(ch)
      inc i
    elif inDouble:
      if ch == '"':
        inDouble = false
        inc i
      elif ch == '\\' and i + 1 < cmd.len:
        cur.add(cmd[i + 1])
        i += 2
      else:
        cur.add(ch)
        inc i
    else:
      case ch
      of '\'':
        inSingle = true
        inc i
      of '"':
        inDouble = true
        inc i
      of '\\':
        if i + 1 < cmd.len:
          cur.add(cmd[i + 1])
          i += 2
        else:
          inc i
      of ' ', '\t', '\r', '\n':
        flushCur()
        inc i
      of ';', '|', '&':
        flushCur()
        if (ch == '|' or ch == '&') and i + 1 < cmd.len and cmd[i + 1] == ch:
          result.add(cmd[i .. i + 1])
          i += 2
        else:
          result.add($ch)
          inc i
      else:
        cur.add(ch)
        inc i
  flushCur()

proc extractEmbeddedShellSubcommands(cmd: string): seq[string] =
  ## Extract $(...) and `...` command substitutions plus inline `sh -c`, `eval`, `pwsh -Command`, `cmd /c`, `find -exec`.
  var i = 0
  while i < cmd.len:
    if cmd[i] == '$' and i + 1 < cmd.len and cmd[i + 1] == '(':
      var depth = 1
      var j = i + 2
      while j < cmd.len and depth > 0:
        if cmd[j] == '(': inc depth
        elif cmd[j] == ')': dec depth
        inc j
      if depth == 0 and j - 1 > i + 2:
        result.add(cmd[i + 2 ..< j - 1])
      i = j
      continue
    if cmd[i] == '`':
      let closeIdx = cmd.find('`', i + 1)
      if closeIdx > i + 1:
        result.add(cmd[i + 1 ..< closeIdx])
        i = closeIdx + 1
        continue
    inc i

  let words = lexShellRawWords(cmd)
  var segStart = 0
  while segStart < words.len:
    var segEnd = segStart
    while segEnd < words.len and words[segEnd] notin [";", "|", "||", "&", "&&"]:
      inc segEnd
    let seg = words[segStart ..< segEnd]
    segStart = segEnd + 1
    if seg.len == 0: continue
    let idx = skipCommandWrappers(seg)
    if idx >= seg.len: continue
    let exe = extractFilename(seg[idx]).toLowerAscii()
    if exe in ["sh", "bash", "zsh", "dash", "ksh", "fish", "ash"]:
      var j = idx + 1
      while j < seg.len:
        let tok = seg[j]
        if tok == "-c" or tok == "-lc" or (tok.startsWith("-") and not tok.startsWith("--") and 'c' in tok):
          if j + 1 < seg.len:
            result.add(seg[j + 1])
          break
        inc j
    elif exe == "eval" and idx + 1 < seg.len:
      result.add(seg[idx + 1 .. ^1].join(" "))
    elif exe in ["pwsh", "powershell", "powershell.exe"]:
      var j = idx + 1
      while j < seg.len:
        if seg[j].toLowerAscii() in ["-c", "-command", "-encodedcommand"] and j + 1 < seg.len:
          result.add(seg[j + 1])
          break
        inc j
    elif exe in ["cmd", "cmd.exe"]:
      var j = idx + 1
      while j < seg.len:
        if seg[j].toLowerAscii() in ["/c", "/k"] and j + 1 < seg.len:
          result.add(seg[j + 1 .. ^1].join(" "))
          break
        inc j
    elif exe == "find":
      var j = idx + 1
      while j < seg.len:
        if seg[j] in ["-exec", "-execdir", "-ok"] and j + 1 < seg.len:
          var endExec = j + 1
          while endExec < seg.len and seg[endExec] notin [";", "+"]:
            inc endExec
          if endExec > j + 1:
            result.add(seg[j + 1 ..< endExec].join(" "))
          j = endExec
        inc j

proc classifyProtectedWriteCommand(cmd: string): tuple[protected: bool, reason: string] =
  ## Detect shell writes/redirections targeting `.git/` internals or protected credential/agent config paths.
  let norm = normalizeCommandForCheck(cmd)
  if "git config " in norm and "core.hookspath" in norm:
    return (true, "Command changes protected Git hooks configuration")
  let protectedTargets = [".git/hooks", ".git/config", "/.ssh/", "/.aws/", "/.gnupg/", "/.kube/", ".netrc",
                            "/.pi/agent/", ".pi/settings.json", ".pi/mcp.json",
                            ".niya/"]
  var touchesProtected = false
  for target in protectedTargets:
    if target in norm:
      touchesProtected = true
      break
  if not touchesProtected:
    return (false, "")
  # Check redirections or mutating tools in the same command.
  if ">" in cmd:
    return (true, "Shell redirection modifies protected Git or config path")
  for seg in norm.split({';', '&', '|', '(', ')'}):
    let toks = seg.strip().splitWhitespace()
    let idx = skipCommandWrappers(toks)
    if idx >= toks.len: continue
    let exe = extractFilename(toks[idx])
    if exe in ["tee", "cp", "mv", "rm", "chmod", "chown", "ln", "touch", "truncate", "patch", "install", "dd"]:
      return (true, "Shell command `" & exe & "` modifies protected Git or config path")
    if exe in ["sed", "perl", "ruby", "awk"] and (" -i" in seg or "--in-place" in seg):
      return (true, "In-place edit command `" & exe & "` modifies protected Git or config path")
    if exe == "find" and ("-delete" in toks or "-exec" in toks):
      return (true, "Shell `find` modifies protected Git or config path")
    if exe in ["python", "python3", "node", "deno", "bun", "php", "lua", "perl", "ruby"] and
        ("open(" in norm or "write" in norm or "unlink" in norm or "remove" in norm or "fs." in norm):
      return (true, "Script interpreter writes to protected Git or config path")
  (false, "")

proc hasDestructiveRm(norm: string): bool =
  ## Detect `rm` with recursive + force flags targeting `/`, `/*`, `~`, or `$home`
  ## regardless of flag ordering, wrappers, subshells, or path obfuscation.
  for seg in norm.split({';', '&', '|', '(', ')'}):
    let toks = seg.strip().splitWhitespace()
    if toks.len < 3: continue
    let i = skipCommandWrappers(toks)
    if i >= toks.len or (toks[i] != "rm" and not toks[i].endsWith("/rm")):
      continue
    var hasRec = false
    var hasForce = false
    var hasDangerousTarget = false
    for j in i + 1 ..< toks.len:
      let t = toks[j]
      if t == "--recursive": hasRec = true
      elif t == "--force": hasForce = true
      elif t.startsWith("-") and not t.startsWith("--"):
        if 'r' in t: hasRec = true
        if 'f' in t: hasForce = true
      elif isDangerousRmTarget(t):
        hasDangerousTarget = true
    if hasRec and hasForce and hasDangerousTarget:
      return true
  false

proc hasDestructiveGit(norm: string): tuple[dangerous: bool, reason: string] =
  ## Detect destructive git subcommands even with global flags like `git -C repo reset --hard`.
  for seg in norm.split({';', '&', '|', '(', ')'}):
    let toks = seg.strip().splitWhitespace()
    let i = skipCommandWrappers(toks)
    if i >= toks.len or (toks[i] != "git" and not toks[i].endsWith("/git")):
      continue
    var j = i + 1
    while j < toks.len and toks[j].startsWith("-"):
      let flag = toks[j]
      inc j
      if flag in ["-c", "-C", "--git-dir", "--work-tree"] and j < toks.len:
        inc j
    if j >= toks.len: continue
    let sub = toks[j]
    let rest = toks[j + 1 .. ^1]
    if sub == "reset" and "--hard" in rest:
      return (true, "Destructive `git reset --hard` discards uncommitted changes")
    if sub == "clean":
      for r in rest:
        if r.startsWith("-") and not r.startsWith("--") and 'f' in r and 'd' in r:
          return (true, "Destructive `git clean -fd` deletes untracked files")
    if sub == "push" and ("--force" in rest or "-f" in rest):
      return (true, "Force-push rewrites remote repository history")
    if sub == "checkout" and "--" in rest and "." in rest:
      return (true, "Destructive `git checkout` discards working tree edits")
  (false, "")

const CredentialCommandPatterns = [
  ("auth.json", "Command accesses stored API credentials (`auth.json`)"),
  ("mcp-auth.json", "Command accesses stored MCP OAuth tokens (`mcp-auth.json`)"),
  ("mcp-credentials", "Command accesses stored MCP OAuth credentials (`mcp-credentials`)"),
  (".gnupg/", "Command accesses GPG credentials"),
  (".niya/agent/", "Command accesses agent configuration"),
  (".ssh/id_", "Command accesses private SSH keys"),
  ("id_rsa", "Command accesses private SSH key (`id_rsa`)"),
  ("id_ed25519", "Command accesses private SSH key (`id_ed25519`)"),
  (".aws/credentials", "Command accesses AWS credentials"),
  (".kube/config", "Command accesses Kubernetes credentials"),
  (".netrc", "Command accesses `.netrc` credentials")
]

proc classifyCredentialCommand(norm: string): tuple[sensitive: bool, reason: string] =
  for word in norm.split({' ', '=', '>', '<', ';', '|', '&'}):
    let base = extractFilename(word)
    if base == ".env" or (base.startsWith(".env.") and base notin [".env.example", ".env.sample", ".env.template"]):
      return (true, "Command accesses environment secrets")
  for (pat, why) in CredentialCommandPatterns:
    if pat in norm:
      return (true, why)
  (false, "")

proc classifyDangerousCommandDepth(cmd: string, depth: int): tuple[dangerous: bool, reason: string] =
  ## Identify destructive filesystem/git commands, protected path writes, or credential-store exfiltration (recursive up to depth 4).
  let norm = normalizeCommandForCheck(cmd)
  if hasDestructiveRm(norm):
    return (true, "Recursive root or home directory deletion (`rm`)")
  let gitRes = hasDestructiveGit(norm)
  if gitRes.dangerous:
    return gitRes
  let protWrite = classifyProtectedWriteCommand(cmd)
  if protWrite.protected:
    return (true, protWrite.reason)
  let patterns = [
    ("rm -rf /", "Recursive root/system deletion (`rm -rf /`)"),
    ("rm -fr /", "Recursive root/system deletion (`rm -fr /`)"),
    ("rm -rf ~", "Recursive home directory deletion (`rm -rf ~`)"),
    ("rm -fr ~", "Recursive home directory deletion (`rm -fr ~`)"),
    ("rm -rf $home", "Recursive home directory deletion"),
    ("git reset --hard", "Destructive `git reset --hard` discards uncommitted changes"),
    ("git clean -fd", "Destructive `git clean -fd` deletes untracked files"),
    ("git checkout -- .", "Destructive `git checkout` discards working tree edits"),
    ("git push --force", "Force-push rewrites remote repository history"),
    ("git push -f", "Force-push rewrites remote repository history"),
    ("mkfs.", "Filesystem formatting command (`mkfs`)"),
    ("dd if=", "Raw block device write (`dd`)"),
    ("format c:", "Disk formatting command"),
    ("remove-item -recurse -force c:", "Recursive root deletion in PowerShell"),
    ("remove-item -force -recurse c:", "Recursive root deletion in PowerShell")
  ]
  for (pat, why) in patterns:
    if pat in norm:
      return (true, why)
  let (isCred, credWhy) = classifyCredentialCommand(norm)
  if isCred:
    return (true, credWhy)
  if depth < 4:
    for sub in extractEmbeddedShellSubcommands(cmd):
      if sub.strip().len > 0 and sub != cmd:
        let subRes = classifyDangerousCommandDepth(sub, depth + 1)
        if subRes.dangerous:
          return subRes
  (false, "")

proc classifyDangerousCommand*(cmd: string): tuple[dangerous: bool, reason: string] =
  classifyDangerousCommandDepth(cmd, 0)

proc sensitiveShellReason(cmd: string, depth = 0): string =
  let cred = classifyCredentialCommand(normalizeCommandForCheck(cmd))
  if cred.sensitive: return cred.reason
  let write = classifyProtectedWriteCommand(cmd)
  if write.protected: return write.reason
  for sub in extractEmbeddedShellSubcommands(cmd):
    if depth >= 4: return "Nested shell exceeds inspection depth"
    result = sensitiveShellReason(sub, depth + 1)
    if result.len > 0: return

proc checkShellExecution*(policy: SecurityPolicy, command: string,
                          promptOverride: PermissionPromptCallback = nil): string =
  ## Return "" when executing shell command is allowed, or an error description when denied.
  if policy.isNil:
    return ""
  let (ruleDec, matchedRule) = policy.evaluatePermissionRules("bash", command)
  if ruleDec == prdDeny:
    return "Blocked by permission deny rule (" & matchedRule & ")"
  let sensitive = sensitiveShellReason(command)
  if sensitive.len > 0:
    return policy.askOrDeny(paSensitiveFile, command, sensitive, promptOverride)
  if policy.mode == smYolo and ruleDec != prdAsk:
    return ""
  let (isDang, why) = classifyDangerousCommand(command)
  let reason = if isDang: why
    elif ruleDec == prdAsk: "Matched permission ask rule: " & matchedRule
    else: ""
  if reason.len > 0:
    return policy.askOrDeny(paShellCommand, command, reason, promptOverride)
  ""
