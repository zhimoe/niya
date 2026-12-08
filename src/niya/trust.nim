# Project trust store (~/.pi/agent/trust.json) and core runtime security policies.

import std/[json, options, os, osproc, streams, strutils, strtabs, tables, algorithm, tempfiles, times]
when defined(windows):
  import std/winlean
import ./[types, config, sha256]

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
    sbSeatbelt = "seatbelt"       # Reserved: macOS sandbox-exec profile wrapper
    sbBubblewrap = "bubblewrap"   # Reserved: Linux bwrap namespace isolation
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

  FileVersion = object
    exists: bool
    id: tuple[device: DeviceId, file: FileId]
    size: BiggestInt
    modified, changed: Time
    permissions: set[FilePermission]
    links: BiggestInt
    digest: string

  GitFileState = object
    known, clean: bool
    head, index: string

  SessionFile = object
    version: FileVersion
    git: GitFileState

  FileWritePermit* = object
    error*: string
    path, original, directoryGrant, reason: string
    action: PermissionAction
    version: FileVersion
    git: GitFileState
    parentIdentity: tuple[device: DeviceId, file: FileId]
    track, rememberOutputDir: bool

  SecurityPolicy* = ref object
    cwd*: string
    agentDir*: string
    mode*: SecurityMode
    prompt*: PermissionPromptCallback
    sandboxKind*: SandboxKind
    sandboxMode*: SandboxMode
    sandboxTempDir*: string
    sandboxWrap*: CommandSandboxProc
    workspaceReadsOnly*: bool
    rules*: PermissionRules
    sessionFiles: Table[string, SessionFile]
    sessionOutputDirs: Table[string, tuple[device: DeviceId, file: FileId]]
    sessionShellAccess: bool
    scratchDir*: string
    scratchShell*: CommandSandboxProc

proc sessionPermissionLabel*(action: PermissionAction): string =
  case action
  of paEditExistingFile: "Allow editing this file for the session"
  of paCreateOutsideFile: "Allow new files in this directory for the session"
  of paShellAccess: "Allow non-destructive shell commands for the session"
  else: ""

proc resetSessionPermissions*(policy: SecurityPolicy) =
  if policy.isNil:
    return
  policy.sessionFiles.clear()
  policy.sessionOutputDirs.clear()
  policy.sessionShellAccess = false
  if policy.scratchDir.len > 0:
    try: removeDir(policy.scratchDir)
    except OSError: discard
    policy.scratchDir = ""
    policy.scratchShell = nil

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
proc askOrDeny(policy: SecurityPolicy, action: PermissionAction, target, reason: string): string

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

proc evaluatePermissionRules*(policy: SecurityPolicy, toolKind, target: string):
    tuple[decision: PermissionRuleDecision, matchedRule: string] =
  ## Evaluate user-scoped permission rules with precedence: deny > ask > allow.
  if policy.isNil:
    return (prdNone, "")
  for r in policy.rules.deny:
    if matchPermissionRule(r, toolKind, target, policy.cwd):
      return (prdDeny, r)
  for r in policy.rules.ask:
    if matchPermissionRule(r, toolKind, target, policy.cwd):
      return (prdAsk, r)
  for r in policy.rules.allow:
    if matchPermissionRule(r, toolKind, target, policy.cwd):
      return (prdAllow, r)
  (prdNone, "")

proc checkFileRead*(policy: SecurityPolicy, path: string): string =
  if policy.isNil:
    return ""
  if policy.sandboxMode != sandboxOff or policy.workspaceReadsOnly:
    let inScratch = policy.mode == smBalanced and not policy.workspaceReadsOnly and
      policy.scratchDir.len > 0 and isPathWithinDir(policy.scratchDir, path)
    if (not inScratch and not isPathWithinDir(policy.cwd, path)) or
        (policy.agentDir.len > 0 and isPathWithinDir(policy.agentDir, path)):
      return "Sandbox only allows file tools to access the workspace: " & path
    if policy.workspaceReadsOnly and policy.isSensitivePath(path).sensitive:
      return "Subagents cannot read sensitive workspace files: " & path
  let (ruleDec, matchedRule) = policy.evaluatePermissionRules("read", path)
  case ruleDec
  of prdDeny:
    return "Blocked by permission deny rule (" & matchedRule & "): " & path
  of prdAsk:
    return policy.askOrDeny(paSensitiveFile, path, "Matched permission ask rule: " & matchedRule)
  else:
    discard
  if policy.mode == smStrict:
    let (sens, sensReason) = policy.isSensitivePath(path)
    if sens:
      return policy.askOrDeny(paSensitiveFile, path, sensReason)
  ""

proc processEnvironment*(policy: SecurityPolicy, scratchOnly = false): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  let sandboxed = scratchOnly or (not policy.isNil and policy.sandboxMode != sandboxOff)
  for key, value in envPairs():
    if not sandboxed or
        key in ["PATH", "HOME", "USER", "SHELL", "TERM", "LANG", "TZ"] or key.startsWith("LC_"):
      result[key] = value
  if not policy.isNil:
    let temp = if scratchOnly: policy.scratchDir else: policy.sandboxTempDir
    for key in ["TMPDIR", "TMP", "TEMP"]:
      if temp.len > 0:
        result[key] = temp
    if policy.scratchDir.len > 0:
      result["NIYA_SCRATCH_DIR"] = policy.scratchDir
    if sandboxed:
      if scratchOnly or policy.sandboxMode == sandboxReadOnly:
        result["GIT_OPTIONAL_LOCKS"] = "0"
      when defined(posix):
        result["GIT_CONFIG_GLOBAL"] = "/dev/null"
      if temp.len > 0:
        result["XDG_CONFIG_HOME"] = temp / ".config"
        result["XDG_CACHE_HOME"] = temp / ".cache"

proc wrapProcess*(policy: SecurityPolicy, exe: string, args: seq[string], cwd: string):
    tuple[exe: string, args: seq[string]] =
  if not policy.isNil and not policy.sandboxWrap.isNil:
    let resolved = if exe.isAbsolute: exe elif DirSep in exe: cwd / exe else: findExe(exe)
    if resolved.len == 0:
      raise newException(IOError, "Executable not found: " & exe)
    return policy.sandboxWrap(resolved, args, cwd)
  (exe, args)

# Project trust (~/.pi/agent/trust.json)

proc hasProtectedProjectResources*(cwd: string): bool =
  ## Return true when cwd contains trust-gated .pi/* resources or ancestor .agents/skills.
  let absCwd = normalizedPath(if cwd.isAbsolute: cwd else: getCurrentDir() / cwd)
  let piDir = absCwd / ProjectConfigDirName
  for entry in ProtectedProjectEntries:
    let candidate = piDir / entry
    if fileExists(candidate) or dirExists(candidate):
      return true

  let userAgentsSkills = safeCanonicalPath(getHomeDir() / ".agents" / "skills")
  var cur = absCwd
  while cur.len > 0:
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

proc readTrustStore*(agentDir: string): Table[string, Option[bool]] =
  ## Load ~/.pi/agent/trust.json mapping canonical paths to true, false, or null.
  result = initTable[string, Option[bool]]()
  let path = agentDir / "trust.json"
  if not fileExists(path):
    return
  try:
    let node = parseJson(stripUtf8Bom(readFile(path)))
    if node.kind != JObject:
      return
    for k, v in node.pairs:
      case v.kind
      of JBool:
        result[k] = some(v.getBool())
      of JNull:
        result[k] = none(bool)
      else:
        discard
  except CatchableError:
    discard

proc saveProjectTrust*(agentDir, dirPath: string, decision: Option[bool]) =
  ## Persist a project trust decision (true, false, or null to clear) into trust.json.
  createDir(agentDir)
  let path = agentDir / "trust.json"
  var store = readTrustStore(agentDir)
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
  ## Resolve project trust following Pi's precedence: CLI flag -> trust.json -> defaultProjectTrust / prompt.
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

# Runtime SecurityPolicy (file boundaries, sensitive credentials, destructive commands)

proc newSecurityPolicy*(
  cwd, agentDir: string,
  mode = smBalanced,
  prompt: PermissionPromptCallback = nil
): SecurityPolicy =
  SecurityPolicy(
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

proc askOrDeny(policy: SecurityPolicy, action: PermissionAction, target, reason: string): string =
  if policy.mode == smPermissive and action != paSensitiveFile:
    return ""
  if not policy.prompt.isNil:
    let dec = policy.prompt(action, target, reason)
    if dec == pdAllow:
      return ""
    return "Blocked by user security prompt: " & reason
  "Blocked by security policy (" & $policy.mode & " mode, non-interactive): " & reason

proc legacyFileMutation(policy: SecurityPolicy, targetPath: string, isEdit: bool): string =
  ## Return "" when writing/editing targetPath is allowed, or an error description when denied.
  if policy.isNil:
    return ""
  if policy.sandboxMode == sandboxReadOnly or policy.workspaceReadsOnly:
    return "Read-only sandbox prohibits editing workspace files"
  let sandboxDenial = policy.checkFileRead(targetPath)
  if sandboxDenial.len > 0:
    return sandboxDenial
  let toolKind = if isEdit: "edit" else: "write"
  let (ruleDec, matchedRule) = policy.evaluatePermissionRules(toolKind, targetPath)
  if ruleDec == prdDeny:
    return "Blocked by permission deny rule (" & matchedRule & "): " & targetPath

  let (sens, sensReason) = policy.isSensitivePath(targetPath)
  if sens:
    return policy.askOrDeny(paSensitiveFile, targetPath, sensReason)

  if not isPathWithinDir(policy.cwd, targetPath):
    return policy.askOrDeny(
      paOutsideWorkspace,
      targetPath,
      "Target path is outside workspace root (" & policy.cwd & ")"
    )

  if ruleDec == prdAsk:
    let act = if isEdit: paFileEdit else: paFileWrite
    return policy.askOrDeny(act, targetPath, "Matched permission ask rule: " & matchedRule)

  if policy.mode == smStrict and ruleDec != prdAllow:
    let act = if isEdit: paFileEdit else: paFileWrite
    return policy.askOrDeny(act, targetPath, "Strict mode requires confirmation for file modifications")

  ""

proc fileVersion(path: string): FileVersion =
  let info = try: getFileInfo(path, followSymlink = false)
    except OSError as e:
      if not fileExists(path) and not dirExists(path) and not symlinkExists(path):
        return
      raise e
  if info.kind != pcFile or info.isSpecial:
    raise newException(IOError, "Expected a regular file: " & path)
  result = FileVersion(exists: true, id: info.id, size: info.size,
    modified: info.lastWriteTime, changed: info.creationTime,
    permissions: info.permissions, links: info.linkCount)
  if info.size <= MaxFileSnapshotBytes:
    let file = open(path)
    defer: file.close()
    var data = newString(int(info.size) + 1)
    let count = file.readChars(data)
    if count != info.size:
      raise newException(IOError, "File changed while checking permissions: " & path)
    data.setLen(count)
    result.digest = sha256Hex(data)

proc gitRoot(path: string): string =
  var dir = path
  while dir.len > 0:
    let marker = dir / ".git"
    if dirExists(marker) or fileExists(marker) or symlinkExists(marker):
      return dir
    let parent = parentDir(dir)
    if parent == dir:
      break
    dir = parent

proc gitFileState(root, path: string, version: FileVersion, checkClean = true): GitFileState =
  let git = findExe("git")
  if git.len == 0:
    return
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    if not key.toUpperAscii().startsWith("GIT_"):
      env[key] = value
  env["GIT_OPTIONAL_LOCKS"] = "0"
  let rel = relativePath(path, root).replace(DirSep, '/')

  proc run(args: seq[string], input = ""): tuple[output: string, code: int] =
    let child = startProcess(git, workingDir = root, env = env,
      args = @["--no-pager", "--literal-pathspecs", "-c", "core.fsmonitor=false"] & args,
      options = {poStdErrToStdOut})
    defer: child.close()
    if input.len > 0:
      child.inputStream.write(input)
      child.inputStream.close()
    let output = child.outputStream.readAll()
    (output, child.waitForExit())

  try:
    # Compare raw objects. This also detects edits to assume-unchanged files and
    # avoids invoking project-defined Git filters or external diff helpers.
    let index = run(@["ls-files", "--stage", "-z", "--", rel])
    let headRef = run(@["rev-parse", "--verify", "--quiet", "HEAD"])
    if index.code != 0 or headRef.code notin [0, 1]:
      return
    let head = if headRef.code == 0: run(@["ls-tree", "-z", headRef.output.strip(), "--", rel])
      else: ("", 0)
    if head.code != 0:
      return
    result.known = true
    result.head = head.output
    result.index = index.output
    if not checkClean:
      return
    if not version.exists:
      result.clean = head.output.len == 0 and index.output.len == 0
      return
    if version.digest.len == 0 or version.links != 1 or
        head.output.count('\0') != 1 or index.output.count('\0') != 1:
      return
    let headFields = head.output.split('\t', 1)[0].splitWhitespace()
    let indexFields = index.output.split('\t', 1)[0].splitWhitespace()
    if headFields.len != 3 or indexFields.len != 3 or headFields[1] != "blob" or indexFields[2] != "0" or
        headFields[0] notin ["100644", "100755"] or headFields[0] != indexFields[0] or headFields[2] != indexFields[1]:
      return
    when not defined(windows):
      if (fpUserExec in version.permissions) != (indexFields[0] == "100755"):
        return
    let hash = run(@["hash-object", "--no-filters", "--", rel])
    result.clean = hash.code == 0 and hash.output.strip() == indexFields[1]
    if result.clean or hash.code != 0:
      return
    let contents = readFile(path)
    if "\r\n" notin contents or '\0' in contents:
      return
    let normalized = contents.replace("\r\n", "\n")
    if '\r' in normalized:
      return
    # Account for standard Git line endings without executing filter drivers.
    let attrs = run(@["check-attr", "-z", "text", "eol", "filter", "working-tree-encoding", "ident", "--", rel])
    let parts = attrs.output.split('\0')
    if attrs.code != 0 or parts.len != 16 or parts[2] notin ["set", "auto", "unspecified"] or
        parts[8] notin ["unset", "unspecified"] or parts[11] notin ["unset", "unspecified"] or
        parts[14] notin ["unset", "unspecified"]:
      return
    if parts[2] == "unspecified" and parts[5] notin ["lf", "crlf"]:
      let autocrlf = run(@["config", "--type=bool", "--get", "core.autocrlf"])
      if autocrlf.code != 0 or autocrlf.output.strip() != "true":
        let setting = run(@["config", "--get", "core.autocrlf"])
        if setting.code != 0 or setting.output.strip().toLowerAscii() != "input":
          return
    let cleanHash = run(@["hash-object", "--no-filters", "--stdin"], normalized)
    result.clean = cleanHash.code == 0 and cleanHash.output.strip() == indexFields[1]
  except CatchableError:
    result = GitFileState()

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
  if policy.isNil or policy.mode != smBalanced:
    result.error = policy.legacyFileMutation(targetPath, isEdit)
    return
  if policy.sandboxMode == sandboxReadOnly or policy.workspaceReadsOnly:
    result.error = "Read-only sandbox prohibits editing workspace files"
    return
  try:
    result.original = targetPath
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
    let segments = path.replace('\\', '/').toLowerAscii().split('/')
    let originalSegments = normalizedPath(targetPath).replace('\\', '/').toLowerAscii().split('/')
    let (sensitive, why) = policy.isSensitivePath(path)
    if sensitive or ".git" in segments or ".git" in originalSegments or
        (policy.agentDir.len > 0 and isPathWithinDir(policy.agentDir, path)):
      result.error = policy.askOrDeny(paSensitiveFile, path,
        if sensitive: why else: "Modifies protected Git or agent metadata")
      if result.error.len == 0:
        result.version = fileVersion(path)
      return
    if rule == prdAsk:
      let action = if isEdit: paFileEdit else: paFileWrite
      result.error = policy.askOrDeny(action, path, "Matched permission ask rule: " & matched)
      if result.error.len == 0:
        result.version = fileVersion(path)
      return

    result.version = fileVersion(path)
    if rule == prdAllow:
      result.track = true
      return
    let inside = isPathWithinDir(policy.cwd, path)
    let scratch = policy.scratchDir.len > 0 and isPathWithinDir(policy.scratchDir, path)
    let root = gitRoot(parentDir(path))
    let projectGit = inside and root.len > 0 and root == gitRoot(safeCanonicalPath(policy.cwd))
    if projectGit:
      result.git = gitFileState(root, path, result.version)
    let previous = policy.sessionFiles.getOrDefault(path)
    if previous.version.exists:
      if previous.version == result.version and previous.git.known == result.git.known and
          previous.git.head == result.git.head and previous.git.index == result.git.index:
        result.track = true
        return
      result.action = paEditExistingFile
      result.reason = "File changed outside this Niya session"
    elif scratch or (inside and root.len == 0 and not result.version.exists) or
        (projectGit and result.git.clean) or
        (not inside and root.len == 0 and not result.version.exists and systemTempPath(path)):
      result.track = true
      return
    elif result.version.exists:
      result.action = paEditExistingFile
      result.reason = if projectGit: "File has changes Niya cannot attribute to this session"
        elif inside: "Existing file in a non-Git or nested workspace"
        else: "Existing file outside the workspace"
    elif root.len == 0 or not inside:
      let parent = parentDir(path)
      if dirExists(parent):
        let identity = getFileInfo(parent).id
        if policy.sessionOutputDirs.hasKey(parent) and policy.sessionOutputDirs[parent] == identity:
          result.directoryGrant = parent
          result.parentIdentity = identity
          result.track = true
          return
        result.action = paCreateOutsideFile
        result.directoryGrant = parent
        result.parentIdentity = identity
      else:
        result.action = paOutsideWorkspace
      result.reason = if result.directoryGrant.len > 0: "Create file in " & result.directoryGrant
        else: "Create file outside the workspace"
    else:
      result.action = if projectGit: paEditExistingFile else: paOutsideWorkspace
      result.reason = "The target has a Git entry or its Git state could not be verified"
  except CatchableError as e:
    result.error = "Cannot check write permissions: " & e.msg

proc confirmFileMutation*(policy: SecurityPolicy, permit: var FileWritePermit, diff = ""): string =
  if permit.error.len > 0 or permit.reason.len == 0:
    return permit.error
  let reason = if diff.len > 0: permit.reason & "\n" & diff else: permit.reason
  if policy.prompt.isNil:
    return "Blocked by security policy (balanced mode, non-interactive): " & permit.reason
  case policy.prompt(permit.action, permit.path, reason)
  of pdAllow: discard
  of pdAllowSession:
    permit.track = permit.action.sessionPermissionLabel().len > 0
    if not permit.track:
      return "This operation requires one-time approval"
    permit.rememberOutputDir = permit.action == paCreateOutsideFile
  of pdDeny: return "Blocked by user security prompt: " & permit.reason
  ""

proc needsConfirmation*(permit: FileWritePermit): bool =
  permit.reason.len > 0

proc checkFileMutation*(policy: SecurityPolicy, targetPath: string, isEdit: bool): string =
  var permit = policy.beginFileMutation(targetPath, isEdit)
  policy.confirmFileMutation(permit)

proc commitFileMutation*(policy: SecurityPolicy, permit: FileWritePermit, content: string) =
  if policy.isNil or policy.mode != smBalanced:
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
  if permit.version.exists:
    setFilePermissions(temp, permit.version.permissions)
  if permit.git.known:
    let now = gitFileState(gitRoot(parent), path, permit.version, checkClean = false)
    if not now.known or now.head != permit.git.head or now.index != permit.git.index:
      raise newException(IOError, "Git state changed before write. Review its current version: " & path)
  if symlinkExists(permit.original) or safeCanonicalPath(permit.original) != path or
      fileVersion(path) != permit.version or
      (permit.directoryGrant.len > 0 and getFileInfo(parent).id != permit.parentIdentity):
    raise newException(IOError, "Target changed before write. Review its current version: " & path)
  if permit.version.exists:
    moveFile(temp, path)
  else:
    # Publish the complete file without overwriting a concurrent creation.
    when defined(windows):
      if moveFileW(newWideCString(temp), newWideCString(path)) == 0:
        raiseOSError(osLastError(), path)
    else:
      createHardlink(temp, path)
      removeFile(temp)
  policy.sessionFiles.del(path)
  if permit.rememberOutputDir:
    policy.sessionOutputDirs[parent] = permit.parentIdentity
  if permit.track:
    try:
      let saved = fileVersion(path)
      if saved.digest.len > 0 and saved.digest == sha256Hex(content):
        policy.sessionFiles[path] = SessionFile(version: saved, git: permit.git)
    except CatchableError:
      discard # The write succeeded. An unverified version will need approval next time.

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
    if t in ["sudo", "env", "command", "nohup", "exec"]:
      inc i
      # Skip wrapper flags (e.g., `sudo -u root`, `env -i`) and KEY=VAL assignments.
      while i < toks.len:
        if toks[i].startsWith("-"):
          let flag = toks[i]
          inc i
          if flag in ["-u", "-g", "-C", "-h", "-p", "-U"] and i < toks.len:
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

proc classifyDangerousCommand*(cmd: string): tuple[dangerous: bool, reason: string] =
  ## Identify destructive filesystem/git commands or credential-store exfiltration.
  let norm = normalizeCommandForCheck(cmd)
  if hasDestructiveRm(norm):
    return (true, "Recursive root or home directory deletion (`rm`)")
  let gitRes = hasDestructiveGit(norm)
  if gitRes.dangerous:
    return gitRes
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
    ("remove-item -force -recurse c:", "Recursive root deletion in PowerShell"),
    ("auth.json", "Command accesses stored API credentials (`auth.json`)"),
    ("mcp-auth.json", "Command accesses stored MCP OAuth tokens (`mcp-auth.json`)"),
    ("mcp-credentials", "Command accesses stored MCP OAuth credentials (`mcp-credentials`)"),
    ("/.ssh/id_", "Command accesses private SSH keys"),
    ("id_rsa", "Command accesses private SSH key (`id_rsa`)"),
    ("id_ed25519", "Command accesses private SSH key (`id_ed25519`)"),
    (".aws/credentials", "Command accesses AWS credentials"),
    (".kube/config", "Command accesses Kubernetes credentials"),
    (".netrc", "Command accesses `.netrc` credentials")
  ]
  for (pat, why) in patterns:
    if pat in norm:
      return (true, why)
  (false, "")

proc checkShellExecution*(policy: SecurityPolicy, command: string, extraReason = ""): string =
  ## Return "" when executing shell command is allowed, or an error description when denied.
  if policy.isNil:
    return ""
  let (ruleDec, matchedRule) = policy.evaluatePermissionRules("bash", command)
  if ruleDec == prdDeny:
    return "Blocked by permission deny rule (" & matchedRule & ")"
  let (isDang, why) = classifyDangerousCommand(command)
  let reason = if isDang: why
    elif ruleDec == prdAsk: "Matched permission ask rule: " & matchedRule
    else: ""
  if reason.len > 0:
    let fullReason = if extraReason.len > 0: reason & "\n" & extraReason else: reason
    return policy.askOrDeny(paShellCommand, command, fullReason)
  if ruleDec == prdAllow:
    return ""
  if extraReason.len > 0:
    if policy.sessionShellAccess or policy.mode == smPermissive:
      return ""
    if not policy.prompt.isNil:
      case policy.prompt(paShellAccess, command, extraReason)
      of pdAllow:
        return ""
      of pdAllowSession:
        policy.sessionShellAccess = true
        return ""
      of pdDeny:
        return "Blocked by user security prompt: " & extraReason
    return "Blocked by security policy (" & $policy.mode & " mode, non-interactive): " & extraReason
  if policy.mode == smStrict:
    return policy.askOrDeny(paShellCommand, command, "Strict mode requires confirmation for shell execution")
  ""
