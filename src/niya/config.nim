# Niya configuration, auth.json, models.json, settings.json, and context file loader.

import std/[json, options, os, strutils, tables, sets, tempfiles]
when not defined(windows):
  import std/posix
import ./[types, process_io]

const
  ProjectConfigDirName* = ".niya"
  DefaultBuiltInTools* = @[
    "read", "bash", "edit", "write", "apply_patch", "delete_file", "move_file",
    "grep", "find", "ls", "git_status", "git_diff", "git_log",
    "web_fetch", "web_search", "memory", "search_sessions", "ask_question"
  ]
  BrowserModes* = ["auto-connect", "profile", "cdp", "isolated"]

type
  ProjectTrustMode* = enum
    ptmAsk = "ask"
    ptmAlways = "always"
    ptmNever = "never"

  CompactionSettings* = object
    enabled*: bool
    reserveTokens*: int
    keepRecentTokens*: int
    compactMaxTokens*: int
    maxOutputTokensBoost*: int

  RetrySettings* = object
    enabled*: bool
    maxRetries*: int
    baseDelayMs*: int
    maxDelayMs*: int
    patient*: bool
    patientMaxRetries*: int
    patientMaxDelayMs*: int

  LoopDetectionSettings* = object
    enabled*: bool
    warnAfter*: int
    abortAfter*: int

  EmptyReplySettings* = object
    enabled*: bool
    maxRetries*: int

  CodemodeSettings* = object
    mode*: string
    inlineBudget*: int

  SafetySettings* = object
    taintData*: bool
    redactSecrets*: bool

  HookSpec* = object
    matcher*: string
    command*: string
    timeoutMs*: int

  HookSettings* = object
    enabled*: bool
    allowProject*: bool
    userPrompt*: seq[HookSpec]
    beforeTool*: seq[HookSpec]
    afterTool*: seq[HookSpec]
    stop*: seq[HookSpec]

  GoalSettings* = object
    enabled*: bool
    maxChecksPerRun*: int
    verifierModel*: string
    evidenceBytes*: int
    diffBytes*: int

  PermissionRules* = object
    allow*: seq[string]
    ask*: seq[string]
    deny*: seq[string]

  LspServerConfig* = object
    command*: string
    args*: seq[string]
    extensions*: seq[string]
    languageId*: string
    timeoutMs*: int

  LspSettings* = object
    enabled*: bool
    timeoutMs*: int
    servers*: OrderedTable[string, LspServerConfig]

  BrowserMode* = enum
    bmAutoConnect = "auto-connect"
    bmProfile = "profile"
    bmCdp = "cdp"
    bmIsolated = "isolated"

  BrowserSettings* = object
    mode*: BrowserMode
    headed*: bool
    cdp*: string
    profileDir*: string
    executablePath*: string

  NiyaSettings* = object
    defaultProvider*: string
    defaultModel*: string
    defaultThinkingLevel*: ThinkingLevel
    modelThinkingLevels*: Table[string, ThinkingLevel]
    hideThinkingBlock*: bool
    defaultProjectTrust*: ProjectTrustMode
    defaultTools*: seq[string]
    codemode*: CodemodeSettings
    safety*: SafetySettings
    hooks*: HookSettings
    goal*: GoalSettings
    permissions*: PermissionRules
    lsp*: LspSettings
    browser*: BrowserSettings
    sessionDir*: string
    compaction*: CompactionSettings
    httpProxy*: string
    httpIdleTimeoutMs*: int
    retry*: RetrySettings
    loopDetection*: LoopDetectionSettings
    emptyReply*: EmptyReplySettings
    shellPath*: string
    shellCommandPrefix*: string
    skills*: seq[string]
    prompts*: seq[string]
    additionalDirs*: seq[string]
    enableSkillCommands*: bool
    shellSnapshots*: bool
    securityMode*: SecurityMode

  CredentialKind* = enum
    ckApiKey
    ckOAuth

  StoredCredential* = object
    kind*: CredentialKind
    rawKeyOrToken*: string
    env*: Table[string, string]
    refreshToken*: string     ## OAuth only
    expiresMs*: int64         ## OAuth only: access token expiry (Unix ms), 0 when unknown

  ModelPricing* = object
    input*: float
    output*: float
    cacheRead*: float
    cacheWrite*: float

  OpenAICompat* = object
    supportsStore*: Option[bool]
    supportsDeveloperRole*: Option[bool]
    supportsReasoningEffort*: Option[bool]
    supportsUsageInStreaming*: bool
    maxTokensField*: string
    requiresToolResultName*: bool
    requiresNonNullAssistantContent*: bool
    requiresReasoningContentOnAssistantMessages*: Option[bool]
    thinkingFormat*: string
    supportsStrictMode*: bool

  ModelConfig* = object
    id*: string
    name*: string
    provider*: string
    api*: string
    baseUrl*: string
    reasoning*: bool
    inputs*: seq[string]
    contextWindow*: int
    maxTokens*: int
    cost*: ModelPricing
    headers*: Table[string, string]
    compat*: OpenAICompat
    samplingParams*: JsonNode
    ## `thinkingLevelMap`: a missing level uses its own name, `none` marks a level the model rejects (JSON null).
    thinkingLevelMap*: Table[ThinkingLevel, Option[string]]

  ProviderConfig* = object
    id*: string
    name*: string
    baseUrl*: string
    apiKeyRaw*: string
    api*: string
    authHeader*: bool
    headers*: Table[string, string]
    compat*: OpenAICompat
    envVars*: seq[string]
    models*: seq[ModelConfig]
    modelOverrides*: Table[string, JsonNode]

  ContextFile* = object
    path*: string
    content*: string

  ConfigBundle* = ref object
    cwd*: string
    agentDir*: string
    projectTrusted*: bool
    settings*: NiyaSettings
    auth*: Table[string, StoredCredential]
    storeProviders*: Table[string, ProviderConfig]
    customProviders*: Table[string, ProviderConfig]
    contextFiles*: seq[ContextFile]
    customSystemPrompt*: string
    appendSystemPrompt*: string
    commandCache*: Table[string, Option[string]]
    diagnostics*: seq[string]

proc stripUtf8Bom*(s: string): string =
  ## Strip leading UTF-8 BOM if present.
  if s.startsWith("\xEF\xBB\xBF"):
    s[3 .. ^1]
  else:
    s

proc resolvePathFrom*(p: string, baseDir: string): string =
  ## Resolve relative or ~ path against baseDir and normalize separators.
  let expanded = os.expandTilde(p.strip())
  if expanded.isAbsolute:
    normalizedPath(expanded)
  else:
    normalizedPath(baseDir / expanded)

proc getAgentDir*(overrideDir = ""): string =
  ## Locate agent configuration directory (~/.niya/agent by default).
  if overrideDir.strip().len > 0:
    return resolvePathFrom(overrideDir, getCurrentDir())
  let niyaEnv = getEnv("NIYA_AGENT_DIR").strip()
  if niyaEnv.len > 0:
    return resolvePathFrom(niyaEnv, getCurrentDir())
  normalizedPath(getHomeDir() / ".niya" / "agent")

# Config value resolution: literal, $ENV / ${ENV}, $$ / $!, and !command

proc isEnvIdentStart(c: char): bool =
  c in {'A'..'Z', 'a'..'z', '_'}

proc isEnvIdentChar(c: char): bool =
  c in {'A'..'Z', 'a'..'z', '0'..'9', '_'}

proc runSecretCommand(cmd: string): Option[string] =
  let actual = cmd.strip()
  if actual.len == 0:
    return none(string)
  try:
    let command = when defined(windows): ("cmd.exe", @["/d", "/c", actual])
                  else: ("/bin/sh", @["-c", actual])
    let reply = runProcessCapture(command[0], command[1], getCurrentDir(), nil, 10.0, nil, captureLimit = 65537)
    if reply.timedOut or reply.output.len > 65536: return none(string)
    let trimmed = reply.output.strip()
    if reply.exitCode == 0 and trimmed.len > 0:
      return some(trimmed)
  except CatchableError:
    discard
  none(string)

proc resolveConfigValue*(
  raw: string,
  commandCache: var Table[string, Option[string]],
  extraEnv: Table[string, string] = initTable[string, string](),
  cacheCommands = true,
  allowCommands = true,
  allowHostEnv = true
): Option[string] =
  ## Resolve a config value: !command, $VAR / ${VAR} template, or literal.
  if raw.len == 0:
    return none(string)
  if raw.startsWith("!"):
    if not allowCommands:
      return none(string)
    let cmd = raw[1 .. ^1]
    if cacheCommands and commandCache.hasKey(cmd):
      return commandCache[cmd]
    let res = runSecretCommand(cmd)
    if cacheCommands:
      commandCache[cmd] = res
    return res

  var outStr = ""
  var i = 0
  while i < raw.len:
    if raw[i] != '$':
      outStr.add(raw[i])
      inc i
      continue
    if i + 1 >= raw.len:
      outStr.add('$')
      inc i
      continue
    let nxt = raw[i + 1]
    if nxt == '$' or nxt == '!':
      outStr.add(nxt)
      i += 2
      continue
    if nxt == '{':
      let closeIdx = raw.find('}', i + 2)
      if closeIdx < 0:
        outStr.add('$')
        inc i
        continue
      let varName = raw[i + 2 ..< closeIdx]
      var valid = varName.len > 0 and isEnvIdentStart(varName[0])
      for ch in varName:
        if not isEnvIdentChar(ch):
          valid = false
          break
      if valid:
        let val = if extraEnv.hasKey(varName) and extraEnv[varName].len > 0:
          extraEnv[varName]
        elif allowHostEnv:
          getEnv(varName)
        else:
          ""
        if val.len == 0:
          return none(string)
        outStr.add(val)
      else:
        outStr.add(raw[i .. closeIdx])
      i = closeIdx + 1
      continue
    if isEnvIdentStart(nxt):
      var j = i + 1
      while j < raw.len and isEnvIdentChar(raw[j]):
        inc j
      let varName = raw[i + 1 ..< j]
      let val = if extraEnv.hasKey(varName) and extraEnv[varName].len > 0:
        extraEnv[varName]
      elif allowHostEnv:
        getEnv(varName)
      else:
        ""
      if val.len == 0:
        return none(string)
      outStr.add(val)
      i = j
      continue
    outStr.add('$')
    inc i

  some(outStr)

# Tool selection list merger (supports plain replacement or +tool / -tool delta syntax)

proc applyToolListSpec*(current: seq[string], entries: openArray[string]): seq[string] =
  ## Apply defaultTools / --tools selection semantics (+name, -name, or replacement).
  if entries.len == 0:
    return @[]
  var hasPlain = false
  for raw in entries:
    let item = raw.strip()
    if item.len == 0:
      continue
    if not item.startsWith("+") and not item.startsWith("-"):
      hasPlain = true
      break

  var active = if hasPlain: @[] else: current
  for raw in entries:
    let item = raw.strip()
    if item.len == 0:
      continue
    if item.startsWith("+"):
      let name = item[1 .. ^1].strip()
      if name.len > 0 and name notin active:
        active.add(name)
    elif item.startsWith("-"):
      let name = item[1 .. ^1].strip()
      var filtered: seq[string] = @[]
      for existing in active:
        if existing != name:
          filtered.add(existing)
      active = filtered
    else:
      if item notin active:
        active.add(item)
  active

proc defaultSettings*(): NiyaSettings =
  ## Built-in startup settings.
  NiyaSettings(
    defaultProvider: "",
    defaultModel: "",
    defaultThinkingLevel: tlMedium,
    modelThinkingLevels: initTable[string, ThinkingLevel](),
    hideThinkingBlock: false,
    defaultProjectTrust: ptmAsk,
    defaultTools: DefaultBuiltInTools,
    codemode: CodemodeSettings(mode: "on", inlineBudget: 3000),
    safety: SafetySettings(taintData: true, redactSecrets: true),
    hooks: HookSettings(enabled: true, allowProject: false),
    goal: GoalSettings(enabled: true, maxChecksPerRun: 4, verifierModel: "",
      evidenceBytes: 32 * 1024, diffBytes: 12 * 1024),
    permissions: PermissionRules(allow: @[], ask: @[], deny: @[]),
    lsp: LspSettings(enabled: false, timeoutMs: 2500, servers: initOrderedTable[string, LspServerConfig]()),
    browser: BrowserSettings(mode: bmAutoConnect, headed: false, cdp: "", profileDir: "", executablePath: ""),
    sessionDir: "",
    compaction: CompactionSettings(enabled: true, reserveTokens: 16384, keepRecentTokens: 20000,
      compactMaxTokens: 8192, maxOutputTokensBoost: 8192),
    httpProxy: "",
    httpIdleTimeoutMs: 300_000,
    retry: RetrySettings(enabled: true, maxRetries: 3, baseDelayMs: 2000, maxDelayMs: 60_000,
      patient: false, patientMaxRetries: 20, patientMaxDelayMs: 1_800_000),
    loopDetection: LoopDetectionSettings(enabled: true, warnAfter: 3, abortAfter: 6),
    emptyReply: EmptyReplySettings(enabled: true, maxRetries: 2),
    shellPath: "",
    shellCommandPrefix: "",
    skills: @[],
    prompts: @[],
    enableSkillCommands: true,
    shellSnapshots: false,
    securityMode: smAuto
  )

proc normalizeBrowserSettings*(cfg: BrowserSettings): BrowserSettings =
  result = cfg
  result.cdp = cfg.cdp.strip()
  result.profileDir = cfg.profileDir.strip()
  result.executablePath = cfg.executablePath.strip()

proc readJsonFileSafe*(path: string, diagnostics: var seq[string]): Option[JsonNode] =
  ## Read and parse a JSON file safely, recording diagnostics on malformed JSON.
  if not fileExists(path):
    return none(JsonNode)
  try:
    let raw = stripUtf8Bom(readFile(path))
    if raw.strip().len == 0:
      return none(JsonNode)
    return some(parseJson(raw))
  except CatchableError as e:
    diagnostics.add("Failed to parse JSON file " & path & ": " & e.msg)
    return none(JsonNode)

proc parseHookSpecs(node: JsonNode): seq[HookSpec] =
  if node.isNil or node.kind != JArray:
    return @[]
  for item in node.items:
    if item.kind != JObject:
      continue
    let command = item{"command"}.getStr("").strip()
    if command.len == 0:
      continue
    let timeout = clamp(item{"timeout_ms"}.getInt(60_000), 100, 600_000)
    result.add(HookSpec(matcher: item{"matcher"}.getStr("*"), command: command,
      timeoutMs: timeout))

proc assignStr(node: JsonNode, key: string, dst: var string) {.inline.} =
  if node.hasKey(key) and node[key].kind == JString:
    dst = node[key].getStr()

proc assignBool(node: JsonNode, key: string, dst: var bool) {.inline.} =
  if node.hasKey(key) and node[key].kind == JBool:
    dst = node[key].getBool()

proc assignInt(node: JsonNode, key: string, dst: var int, minVal = low(int), maxVal = high(int)) {.inline.} =
  if node.hasKey(key) and node[key].kind == JInt:
    dst = clamp(node[key].getInt(), minVal, maxVal)

proc mergeResolvedPathList(node: JsonNode, key, baseDir: string, dst: var seq[string]) =
  if not (node.hasKey(key) and node[key].kind == JArray):
    return
  for item in node[key].items:
    if item.kind == JString:
      let raw = item.getStr().strip()
      if raw.len > 0 and not raw.startsWith("-") and not raw.startsWith("!"):
        let clean = if raw.startsWith("+"): raw[1 .. ^1] else: raw
        let resolved = resolvePathFrom(clean, baseDir)
        if resolved notin dst:
          dst.add(resolved)

proc mergeSettingsNode*(s: var NiyaSettings, node: JsonNode, baseDir: string, isUserScope: bool) =
  ## Merge one settings.json object into s; security-sensitive global settings apply only in user scope.
  if node.isNil or node.kind != JObject:
    return
  assignStr(node, "defaultProvider", s.defaultProvider)
  assignStr(node, "defaultModel", s.defaultModel)
  if node.hasKey("defaultThinkingLevel") and node["defaultThinkingLevel"].kind == JString:
    s.defaultThinkingLevel = parseThinkingLevel(node["defaultThinkingLevel"].getStr(), s.defaultThinkingLevel)
  if node.hasKey("modelThinkingLevels") and node["modelThinkingLevels"].kind == JObject:
    for k, v in node["modelThinkingLevels"].pairs:
      if v.kind == JString:
        s.modelThinkingLevels[k] = parseThinkingLevel(v.getStr(), s.defaultThinkingLevel)
  assignBool(node, "hideThinkingBlock", s.hideThinkingBlock)

  # defaultProjectTrust and httpProxy can ONLY be set in agent-directory settings.
  if isUserScope:
    if node.hasKey("defaultProjectTrust") and node["defaultProjectTrust"].kind == JString:
      case node["defaultProjectTrust"].getStr().toLowerAscii()
      of "always": s.defaultProjectTrust = ptmAlways
      of "never": s.defaultProjectTrust = ptmNever
      else: s.defaultProjectTrust = ptmAsk
    assignStr(node, "httpProxy", s.httpProxy)

  if node.hasKey("defaultTools") and node["defaultTools"].kind == JArray:
    var specs: seq[string] = @[]
    for item in node["defaultTools"].items:
      if item.kind == JString:
        specs.add(item.getStr())
    s.defaultTools = applyToolListSpec(s.defaultTools, specs)

  if node.hasKey("codemode") and node["codemode"].kind == JObject:
    let cm = node["codemode"]
    assignStr(cm, "mode", s.codemode.mode)
    if cm.hasKey("inlineBudget") and cm["inlineBudget"].kind in {JInt, JFloat}:
      s.codemode.inlineBudget = cm["inlineBudget"].getInt(3000)

  if isUserScope and node.hasKey("safety") and node["safety"].kind == JObject:
    let safety = node["safety"]
    assignBool(safety, "taintData", s.safety.taintData)
    assignBool(safety, "redactSecrets", s.safety.redactSecrets)

  if node.hasKey("hooks") and node["hooks"].kind == JObject:
    let hooks = node["hooks"]
    if isUserScope or (s.hooks.enabled and s.hooks.allowProject):
      if isUserScope:
        assignBool(hooks, "enabled", s.hooks.enabled)
        assignBool(hooks, "allowProject", s.hooks.allowProject)
      if s.hooks.enabled:
        s.hooks.userPrompt.add(parseHookSpecs(hooks{"user_prompt"}))
        s.hooks.beforeTool.add(parseHookSpecs(hooks{"before_tool"}))
        s.hooks.afterTool.add(parseHookSpecs(hooks{"after_tool"}))
        s.hooks.stop.add(parseHookSpecs(hooks{"stop"}))

  if isUserScope and node.hasKey("goal") and node["goal"].kind == JObject:
    let goal = node["goal"]
    assignBool(goal, "enabled", s.goal.enabled)
    assignInt(goal, "maxChecksPerRun", s.goal.maxChecksPerRun, 1, 12)
    assignStr(goal, "verifierModel", s.goal.verifierModel)
    assignInt(goal, "evidenceBytes", s.goal.evidenceBytes, 4096, 256 * 1024)
    assignInt(goal, "diffBytes", s.goal.diffBytes, 0, 128 * 1024)

  if isUserScope and node.hasKey("permissions") and node["permissions"].kind == JObject:
    let perms = node["permissions"]
    proc parseRuleList(arr: JsonNode): seq[string] =
      if arr.isNil or arr.kind != JArray: return @[]
      for item in arr.items:
        if item.kind == JString:
          let r = item.getStr().strip()
          if r.len > 0: result.add(r)
    if perms.hasKey("allow"): s.permissions.allow = parseRuleList(perms["allow"])
    if perms.hasKey("ask"): s.permissions.ask = parseRuleList(perms["ask"])
    if perms.hasKey("deny"): s.permissions.deny = parseRuleList(perms["deny"])

  if isUserScope and node.hasKey("lsp") and node["lsp"].kind == JObject:
    let lspNode = node["lsp"]
    assignBool(lspNode, "enabled", s.lsp.enabled)
    assignInt(lspNode, "timeoutMs", s.lsp.timeoutMs, 200, 30_000)
    if lspNode.hasKey("servers") and lspNode["servers"].kind == JObject:
      for name, srv in lspNode["servers"].pairs:
        if srv.kind != JObject: continue
        let cmd = srv{"command"}.getStr("").strip()
        if cmd.len == 0: continue
        var cfgSrv = LspServerConfig(
          command: cmd,
          languageId: srv{"languageId"}.getStr(name),
          timeoutMs: clamp(srv{"timeoutMs"}.getInt(s.lsp.timeoutMs), 200, 30_000)
        )
        if srv.hasKey("args") and srv["args"].kind == JArray:
          for a in srv["args"].items:
            if a.kind == JString: cfgSrv.args.add(a.getStr())
        if srv.hasKey("extensions") and srv["extensions"].kind == JArray:
          for ext in srv["extensions"].items:
            if ext.kind == JString:
              let e = ext.getStr().strip().toLowerAscii()
              if e.len > 0: cfgSrv.extensions.add(if e.startsWith("."): e else: "." & e)
        s.lsp.servers[name] = cfgSrv

  # Browser control applies only to user-scoped configuration so untrusted
  # projects cannot choose an executable, profile directory, or CDP target.
  if isUserScope and node.hasKey("browser") and node["browser"].kind == JObject:
    let b = node["browser"]
    if b.hasKey("mode") and b["mode"].kind == JString:
      let rawMode = b["mode"].getStr().strip().toLowerAscii()
      s.browser.mode = parseEnum[BrowserMode](rawMode, bmAutoConnect)
    assignBool(b, "headed", s.browser.headed)
    if b.hasKey("cdp") and b["cdp"].kind == JString:
      s.browser.cdp = b["cdp"].getStr().strip()
    if b.hasKey("profileDir") and b["profileDir"].kind == JString:
      let rawDir = b["profileDir"].getStr().strip()
      s.browser.profileDir = if rawDir.len > 0: resolvePathFrom(rawDir, baseDir) else: ""
    if b.hasKey("executablePath") and b["executablePath"].kind == JString:
      let rawExe = b["executablePath"].getStr().strip()
      s.browser.executablePath = if rawExe.len > 0: resolvePathFrom(rawExe, baseDir) else: ""

  if node.hasKey("sessionDir") and node["sessionDir"].kind == JString:
    let rawDir = node["sessionDir"].getStr().strip()
    if rawDir.len > 0:
      if isUserScope:
        s.sessionDir = resolvePathFrom(rawDir, baseDir)
      else:
        let projectRoot = normalizedPath(parentDir(baseDir))
        let resolved = normalizedPath(resolvePathFrom(rawDir, projectRoot))
        let prefix = projectRoot & (if projectRoot.endsWith($DirSep): "" else: $DirSep)
        let lowerPosix = resolved.replace('\\', '/').toLowerAscii()
        if (resolved == projectRoot or resolved.startsWith(prefix)) and
            "/.git/" notin lowerPosix and not lowerPosix.endsWith("/.git"):
          s.sessionDir = resolved

  if node.hasKey("compaction") and node["compaction"].kind == JObject:
    let comp = node["compaction"]
    assignBool(comp, "enabled", s.compaction.enabled)
    assignInt(comp, "reserveTokens", s.compaction.reserveTokens, 0)
    assignInt(comp, "keepRecentTokens", s.compaction.keepRecentTokens, 0)
    assignInt(comp, "compactMaxTokens", s.compaction.compactMaxTokens, 512, 32768)
    assignInt(comp, "maxOutputTokensBoost", s.compaction.maxOutputTokensBoost, 0, 32768)

  if isUserScope:
    assignBool(node, "shellSnapshots", s.shellSnapshots)

  if node.hasKey("httpIdleTimeoutMs"):
    let t = node["httpIdleTimeoutMs"]
    if t.kind == JString and t.getStr() == "disabled":
      s.httpIdleTimeoutMs = 0
    elif t.kind == JInt:
      s.httpIdleTimeoutMs = max(0, t.getInt())

  if node.hasKey("retry") and node["retry"].kind == JObject:
    let r = node["retry"]
    assignBool(r, "enabled", s.retry.enabled)
    assignInt(r, "maxRetries", s.retry.maxRetries, 0)
    assignInt(r, "baseDelayMs", s.retry.baseDelayMs, 100)
    if r.hasKey("maxDelayMs"):
      assignInt(r, "maxDelayMs", s.retry.maxDelayMs, 100)
    else:
      assignInt(r, "maxAgentDelayMs", s.retry.maxDelayMs, 100)
    assignBool(r, "patient", s.retry.patient)
    assignInt(r, "patientMaxRetries", s.retry.patientMaxRetries, 1)
    assignInt(r, "patientMaxDelayMs", s.retry.patientMaxDelayMs, 100)

  if node.hasKey("loopDetection") and node["loopDetection"].kind == JObject:
    let l = node["loopDetection"]
    assignBool(l, "enabled", s.loopDetection.enabled)
    assignInt(l, "warnAfter", s.loopDetection.warnAfter, 2)
    assignInt(l, "abortAfter", s.loopDetection.abortAfter, 1)
    if s.loopDetection.abortAfter < s.loopDetection.warnAfter:
      s.loopDetection.abortAfter = s.loopDetection.warnAfter

  if node.hasKey("emptyReply") and node["emptyReply"].kind == JObject:
    let e = node["emptyReply"]
    assignBool(e, "enabled", s.emptyReply.enabled)
    assignInt(e, "maxRetries", s.emptyReply.maxRetries, 0)

  if isUserScope:
    if node.hasKey("shellPath") and node["shellPath"].kind == JString:
      s.shellPath = expandTilde(node["shellPath"].getStr())
    assignStr(node, "shellCommandPrefix", s.shellCommandPrefix)

  mergeResolvedPathList(node, "skills", baseDir, s.skills)
  mergeResolvedPathList(node, "prompts", baseDir, s.prompts)
  if isUserScope:
    mergeResolvedPathList(node, "additionalDirs", baseDir, s.additionalDirs)
  assignBool(node, "enableSkillCommands", s.enableSkillCommands)

  if isUserScope and node.hasKey("securityMode") and node["securityMode"].kind == JString:
    case node["securityMode"].getStr().toLowerAscii()
    of "yolo": s.securityMode = smYolo
    else: s.securityMode = smAuto

# auth.json loading and saving

proc loadAuthFile*(path: string, diagnostics: var seq[string]): Table[string, StoredCredential] =
  ## Load credentials from ~/.niya/agent/auth.json (both api_key and oauth bearer tokens).
  result = initTable[string, StoredCredential]()
  let parsed = readJsonFileSafe(path, diagnostics)
  if parsed.isNone or parsed.get.kind != JObject:
    return
  for providerId, entry in parsed.get.pairs:
    if entry.kind == JString:
      result[providerId] = StoredCredential(kind: ckApiKey, rawKeyOrToken: entry.getStr(), env: initTable[string, string]())
      continue
    if entry.kind != JObject:
      continue
    var envMap = initTable[string, string]()
    if entry.hasKey("env") and entry["env"].kind == JObject:
      for ek, ev in entry["env"].pairs:
        if ev.kind == JString:
          envMap[ek] = ev.getStr()
    let ctype = entry{"type"}.getStr("api_key")
    case ctype
    of "api_key":
      let k = entry{"key"}.getStr(entry{"apiKey"}.getStr(""))
      if k.len > 0:
        result[providerId] = StoredCredential(kind: ckApiKey, rawKeyOrToken: k, env: envMap)
    of "oauth":
      # Providers store OAuth tokens under access / accessToken / token depending on provider flow.
      var tok = entry{"access"}.getStr("")
      if tok.len == 0: tok = entry{"accessToken"}.getStr("")
      if tok.len == 0: tok = entry{"token"}.getStr("")
      if tok.len > 0:
        result[providerId] = StoredCredential(
          kind: ckOAuth,
          rawKeyOrToken: tok,
          env: envMap,
          refreshToken: entry{"refresh"}.getStr(""),
          expiresMs: entry{"expires"}.getBiggestInt(0).int64
        )
    else:
      discard

proc writeFileAtomic*(path, content: string, mode0600 = false) =
  ## Atomically write content via a temporary file in the same directory; enforces 0600 before writing when requested.
  let dir = parentDir(path)
  if dir.len > 0:
    createDir(dir)
  let (tmpFile, tmpPath) = createTempFile(".niya-atomic-", ".tmp", dir)
  var moved = false
  try:
    when not defined(windows):
      if mode0600:
        discard chmod(tmpPath.cstring, 0o600)
    try:
      tmpFile.write(content)
      tmpFile.flushFile()
    finally:
      tmpFile.close()
    when not defined(windows):
      if mode0600:
        discard chmod(tmpPath.cstring, 0o600)
    moveFile(tmpPath, path)
    moved = true
  finally:
    if not moved and fileExists(tmpPath):
      try: removeFile(tmpPath) except CatchableError: discard

proc loadJsonObjectStrict(path: string): Option[JsonNode] =
  if not fileExists(path):
    return some(newJObject())
  try:
    let existing = parseJson(stripUtf8Bom(readFile(path)))
    if existing.kind == JObject:
      return some(existing)
    return none(JsonNode)
  except CatchableError:
    return none(JsonNode)

proc saveApiKeyCredential*(agentDir, providerId, apiKey: string) =
  ## Save or update a provider's api_key entry in auth.json with owner-only permissions (0600 on POSIX).
  let authPath = agentDir / "auth.json"
  let parsed = loadJsonObjectStrict(authPath)
  if parsed.isNone:
    raise newException(IOError, "Cannot update unreadable or invalid auth.json")
  let root = parsed.get
  root[providerId] = %*{"type": "api_key", "key": apiKey}
  writeFileAtomic(authPath, root.pretty() & "\n", mode0600 = true)

proc removeStoredCredential*(agentDir, providerId: string): bool =
  ## Delete a provider's credential from auth.json if present.
  let authPath = agentDir / "auth.json"
  if not fileExists(authPath): return false
  let parsed = loadJsonObjectStrict(authPath)
  if parsed.isNone:
    raise newException(IOError, "Cannot update unreadable or invalid auth.json")
  if not parsed.get.hasKey(providerId): return false
  parsed.get.delete(providerId)
  writeFileAtomic(authPath, parsed.get.pretty() & "\n", mode0600 = true)
  true

proc buildCustomModelNode(modelId: string, contextWindow, maxTokens: int,
                          vision, reasoning: bool): JsonNode =
  let ctx = if contextWindow > 0: contextWindow else: 128_000
  let maxOut = if maxTokens > 0: maxTokens else: 16_384
  %*{
    "id": modelId,
    "name": modelId,
    "reasoning": reasoning,
    "input": (if vision: %*["text", "image"] else: %*["text"]),
    "contextWindow": ctx,
    "maxTokens": maxOut,
    "cost": {
      "input": 0.0,
      "output": 0.0,
      "cacheRead": 0.0,
      "cacheWrite": 0.0
    }
  }

proc addCustomEndpoint*(agentDir, providerId, modelId, baseUrl: string,
                        api = "openai-completions", contextWindow = 0, maxTokens = 0,
                        vision = true, reasoning = false) =
  if providerId.strip().len == 0 or modelId.strip().len == 0 or baseUrl.strip().len == 0:
    raise newException(ValueError, "Custom provider requires providerId, baseUrl, and modelId")
  let path = agentDir / "models.json"
  let parsed = loadJsonObjectStrict(path)
  if parsed.isNone:
    raise newException(IOError, "Cannot update invalid models.json")
  let root = parsed.get
  if not root.hasKey("providers"): root["providers"] = newJObject()
  if root["providers"].kind != JObject or root["providers"].hasKey(providerId):
    raise newException(IOError, "Cannot add provider to models.json")
  let modelNode = buildCustomModelNode(modelId, contextWindow, maxTokens, vision, reasoning)
  root["providers"][providerId] = %*{
    "name": providerId,
    "api": api,
    "baseUrl": baseUrl,
    "models": [modelNode]
  }
  writeFileAtomic(path, root.pretty() & "\n", mode0600 = true)

proc upsertCustomEndpoint*(agentDir, providerId, modelId, baseUrl: string,
                           api = "openai-completions", contextWindow = 0, maxTokens = 0,
                           vision = true, reasoning = false) =
  ## Create or update a custom provider entry in ~/.niya/agent/models.json, preserving other models.
  let pid = providerId.strip()
  let mid = modelId.strip()
  let urlStr = baseUrl.strip()
  if pid.len == 0 or mid.len == 0 or urlStr.len == 0:
    raise newException(ValueError, "Custom provider requires providerId, baseUrl, and modelId")
  let path = agentDir / "models.json"
  let parsed = loadJsonObjectStrict(path)
  if parsed.isNone:
    raise newException(IOError, "Cannot update invalid models.json")
  let root = parsed.get
  if not root.hasKey("providers") or root["providers"].kind != JObject:
    root["providers"] = newJObject()
  let provs = root["providers"]
  let modelNode = buildCustomModelNode(mid, contextWindow, maxTokens, vision, reasoning)
  if provs.hasKey(pid) and provs[pid].kind == JObject:
    let entry = provs[pid]
    entry["api"] = %api
    entry["baseUrl"] = %urlStr
    if not entry.hasKey("name") or entry["name"].kind != JString or entry["name"].getStr().len == 0:
      entry["name"] = %pid
    if not entry.hasKey("models") or entry["models"].kind != JArray:
      entry["models"] = newJArray()
    var found = false
    for existing in entry["models"].items:
      if existing.kind == JObject and existing{"id"}.getStr("") == mid:
        found = true
        break
    if not found:
      entry["models"].add(modelNode)
  else:
    provs[pid] = %*{
      "name": pid,
      "api": api,
      "baseUrl": urlStr,
      "models": [modelNode]
    }
  writeFileAtomic(path, root.pretty() & "\n", mode0600 = true)

proc validateModelsJsonFile*(path: string): string =
  ## Validate models.json syntax and basic provider/model schema. Returns "" when valid.
  if not fileExists(path):
    return "models.json does not exist"
  let root = try:
      parseJson(stripUtf8Bom(readFile(path)))
    except CatchableError as e:
      return "Invalid JSON: " & e.msg
  if root.kind != JObject:
    return "Root of models.json must be a JSON object"
  if not root.hasKey("providers") or root["providers"].kind != JObject:
    return "models.json must contain a 'providers' object"
  const ValidApis = ["openai-completions", "openai-responses", "azure-openai-responses",
                     "anthropic-messages", "google-generative-ai"]
  for pid, pnode in root["providers"].pairs:
    if pnode.kind != JObject:
      return "Provider '" & pid & "' must be a JSON object"
    if pnode.hasKey("api"):
      if pnode["api"].kind != JString or pnode["api"].getStr().strip() notin ValidApis:
        return "Provider '" & pid & "' has invalid api (expected one of: " & ValidApis.join(", ") & ")"
    if pnode.hasKey("baseUrl") and pnode["baseUrl"].kind != JString:
      return "Provider '" & pid & "' baseUrl must be a string"
    if pnode.hasKey("models"):
      if pnode["models"].kind != JArray:
        return "Provider '" & pid & "' models must be an array"
      for i, mnode in pnode["models"].elems:
        if mnode.kind != JObject or mnode{"id"}.getStr("").strip().len == 0:
          return "Provider '" & pid & "' models[" & $i & "] must be an object with a non-empty 'id'"
  ""

proc saveDefaultModelInSettings*(agentDir, providerId, modelId: string, thinking = ""): bool =
  ## Persist `defaultProvider` and `defaultModel` into ~/.niya/agent/settings.json while preserving existing keys.
  let settingsPath = agentDir / "settings.json"
  let parsed = loadJsonObjectStrict(settingsPath)
  if parsed.isNone: return false
  let root = parsed.get
  root["defaultProvider"] = %providerId
  root["defaultModel"] = %modelId
  if thinking.len > 0: root["defaultThinkingLevel"] = %thinking
  try:
    writeFileAtomic(settingsPath, root.pretty() & "\n")
    true
  except CatchableError:
    false

proc saveBrowserSettings*(agentDir: string, cfg: BrowserSettings): bool =
  ## Persist the user-scoped `browser` object into ~/.niya/agent/settings.json while preserving other keys.
  let settingsPath = agentDir / "settings.json"
  let parsed = loadJsonObjectStrict(settingsPath)
  if parsed.isNone: return false
  let norm = normalizeBrowserSettings(cfg)
  var obj = newJObject()
  obj["mode"] = %($norm.mode)
  if norm.headed:
    obj["headed"] = %true
  if norm.cdp.len > 0:
    obj["cdp"] = %norm.cdp
  if norm.profileDir.len > 0:
    obj["profileDir"] = %norm.profileDir
  if norm.executablePath.len > 0:
    obj["executablePath"] = %norm.executablePath
  let root = parsed.get
  root["browser"] = obj
  try:
    writeFileAtomic(settingsPath, root.pretty() & "\n")
    true
  except CatchableError:
    false

# models.json parsing

proc defaultCompat*(): OpenAICompat =
  OpenAICompat(
    supportsStore: none(bool),
    supportsDeveloperRole: none(bool),
    supportsReasoningEffort: none(bool),
    supportsUsageInStreaming: true,
    maxTokensField: "",
    requiresToolResultName: false,
    requiresNonNullAssistantContent: false,
    requiresReasoningContentOnAssistantMessages: none(bool),
    thinkingFormat: "",
    supportsStrictMode: false
  )

proc mergeCompatNode*(base: OpenAICompat, node: JsonNode): OpenAICompat =
  ## Merge an OpenAI-completions compat JSON object onto base.
  result = base
  if node.isNil or node.kind != JObject:
    return
  if node.hasKey("supportsStore") and node["supportsStore"].kind == JBool:
    result.supportsStore = some(node["supportsStore"].getBool())
  if node.hasKey("supportsDeveloperRole") and node["supportsDeveloperRole"].kind == JBool:
    result.supportsDeveloperRole = some(node["supportsDeveloperRole"].getBool())
  if node.hasKey("supportsReasoningEffort") and node["supportsReasoningEffort"].kind == JBool:
    result.supportsReasoningEffort = some(node["supportsReasoningEffort"].getBool())
  if node.hasKey("supportsUsageInStreaming") and node["supportsUsageInStreaming"].kind == JBool:
    result.supportsUsageInStreaming = node["supportsUsageInStreaming"].getBool()
  if node.hasKey("maxTokensField") and node["maxTokensField"].kind == JString:
    result.maxTokensField = node["maxTokensField"].getStr()
  if node.hasKey("requiresToolResultName") and node["requiresToolResultName"].kind == JBool:
    result.requiresToolResultName = node["requiresToolResultName"].getBool()
  if node.hasKey("requiresNonNullAssistantContent") and node["requiresNonNullAssistantContent"].kind == JBool:
    result.requiresNonNullAssistantContent = node["requiresNonNullAssistantContent"].getBool()
  if node.hasKey("requiresReasoningContentOnAssistantMessages") and node["requiresReasoningContentOnAssistantMessages"].kind == JBool:
    result.requiresReasoningContentOnAssistantMessages = some(node["requiresReasoningContentOnAssistantMessages"].getBool())
  if node.hasKey("thinkingFormat") and node["thinkingFormat"].kind == JString:
    result.thinkingFormat = node["thinkingFormat"].getStr()
  if node.hasKey("supportsStrictMode") and node["supportsStrictMode"].kind == JBool:
    result.supportsStrictMode = node["supportsStrictMode"].getBool()

proc mergeCompatObjects*(base, over: OpenAICompat): OpenAICompat =
  ## Overlay explicit compat fields from over onto base.
  result = base
  if over.supportsStore.isSome: result.supportsStore = over.supportsStore
  if over.supportsDeveloperRole.isSome: result.supportsDeveloperRole = over.supportsDeveloperRole
  if over.supportsReasoningEffort.isSome: result.supportsReasoningEffort = over.supportsReasoningEffort
  result.supportsUsageInStreaming = over.supportsUsageInStreaming
  if over.maxTokensField.len > 0: result.maxTokensField = over.maxTokensField
  if over.requiresToolResultName: result.requiresToolResultName = true
  if over.requiresNonNullAssistantContent: result.requiresNonNullAssistantContent = true
  if over.requiresReasoningContentOnAssistantMessages.isSome:
    result.requiresReasoningContentOnAssistantMessages = over.requiresReasoningContentOnAssistantMessages
  if over.thinkingFormat.len > 0: result.thinkingFormat = over.thinkingFormat
  if over.supportsStrictMode: result.supportsStrictMode = true

proc parseHeadersTable(node: JsonNode): Table[string, string] =
  result = initTable[string, string]()
  if not node.isNil and node.kind == JObject:
    for k, v in node.pairs:
      if v.kind == JString:
        result[k] = v.getStr()

proc parsePricing(node: JsonNode): ModelPricing =
  if node.isNil or node.kind != JObject:
    return ModelPricing()
  ModelPricing(
    input: node{"input"}.getFloat(0.0),
    output: node{"output"}.getFloat(0.0),
    cacheRead: node{"cacheRead"}.getFloat(0.0),
    cacheWrite: node{"cacheWrite"}.getFloat(0.0)
  )

proc parseThinkingLevelMap*(node: JsonNode): Table[ThinkingLevel, Option[string]] =
  ## Parse `thinkingLevelMap` object (`"medium": null` marks an unsupported level).
  result = initTable[ThinkingLevel, Option[string]]()
  if node.isNil or node.kind != JObject:
    return
  for k, v in node.pairs:
    if tryParseThinkingLevel(k).isNone:
      continue
    let lv = parseThinkingLevel(k)
    case v.kind
    of JNull: result[lv] = none(string)
    of JString: result[lv] = some(v.getStr())
    else: discard

proc parseModelEntry(providerId, providerApi, providerBaseUrl: string, providerCompat: OpenAICompat, node: JsonNode): Option[ModelConfig] =
  ## Parse a single model definition under models.json providers.<id>.models[].
  if node.isNil or node.kind != JObject:
    return none(ModelConfig)
  let id = node{"id"}.getStr("").strip()
  if id.len == 0:
    return none(ModelConfig)
  var inputs: seq[string] = @[]
  if node.hasKey("input") and node["input"].kind == JArray:
    for item in node["input"].items:
      if item.kind == JString:
        inputs.add(item.getStr())
  if inputs.len == 0:
    inputs = @["text"]

  let api = node{"api"}.getStr(if providerApi.len > 0: providerApi else: "openai-completions")
  let baseUrl = node{"baseUrl"}.getStr(providerBaseUrl)
  let sampling = if node.hasKey("samplingParams") and node["samplingParams"].kind == JObject:
    node["samplingParams"]
  else:
    nil

  some(ModelConfig(
    id: id,
    name: node{"name"}.getStr(id),
    provider: providerId,
    api: api,
    baseUrl: baseUrl,
    reasoning: node{"reasoning"}.getBool(false),
    inputs: inputs,
    contextWindow: node{"contextWindow"}.getInt(128_000),
    maxTokens: node{"maxTokens"}.getInt(16_384),
    cost: parsePricing(node{"cost"}),
    headers: parseHeadersTable(node{"headers"}),
    compat: mergeCompatNode(providerCompat, node{"compat"}),
    samplingParams: sampling,
    thinkingLevelMap: parseThinkingLevelMap(node{"thinkingLevelMap"})
  ))

proc loadModelsJson*(path: string, diagnostics: var seq[string]): Table[string, ProviderConfig] =
  ## Load custom and overridden providers from ~/.niya/agent/models.json.
  result = initTable[string, ProviderConfig]()
  let parsed = readJsonFileSafe(path, diagnostics)
  if parsed.isNone or parsed.get.kind != JObject:
    return
  let root = parsed.get
  let provObj = if root.hasKey("providers") and root["providers"].kind == JObject:
    root["providers"]
  else:
    return
  for pid, pnode in provObj.pairs:
    if pnode.kind != JObject:
      continue
    let pCompat = mergeCompatNode(defaultCompat(), pnode{"compat"})
    let pApi = pnode{"api"}.getStr("")
    let pBaseUrl = pnode{"baseUrl"}.getStr("")
    var models: seq[ModelConfig] = @[]
    if pnode.hasKey("models") and pnode["models"].kind == JArray:
      for mnode in pnode["models"].items:
        let m = parseModelEntry(pid, pApi, pBaseUrl, pCompat, mnode)
        if m.isSome:
          models.add(m.get)
    var overrides = initTable[string, JsonNode]()
    if pnode.hasKey("modelOverrides") and pnode["modelOverrides"].kind == JObject:
      for mid, onode in pnode["modelOverrides"].pairs:
        if onode.kind == JObject:
          overrides[mid] = onode
    result[pid] = ProviderConfig(
      id: pid,
      name: pnode{"name"}.getStr(pid),
      baseUrl: pBaseUrl,
      apiKeyRaw: pnode{"apiKey"}.getStr(""),
      api: pApi,
      authHeader: pnode{"authHeader"}.getBool(false),
      headers: parseHeadersTable(pnode{"headers"}),
      compat: pCompat,
      envVars: @[],
      models: models,
      modelOverrides: overrides
    )

# Context file discovery (AGENTS.override.md / AGENTS.md / CLAUDE.md)

const ContextCandidateGroups* = [
  @["AGENTS.override.md"],
  @["AGENTS.md", "AGENTS.MD"],
  @["CLAUDE.md", "CLAUDE.MD"]
]

proc findContextFileInDir(dir: string): Option[ContextFile] =
  for group in ContextCandidateGroups:
    for name in group:
      let candidate = dir / name
      if fileExists(candidate):
        try:
          let text = stripUtf8Bom(readFile(candidate)).strip()
          if text.len > 0:
            return some(ContextFile(path: candidate, content: text))
        except CatchableError:
          discard
  none(ContextFile)

proc discoverContextFiles(cwd, agentDir: string, projectTrusted = false): seq[ContextFile] =
  ## Load context files from user agentDir and, when projectTrusted is true,
  ## the ancestor chain down to cwd.
  var seenPaths = initHashSet[string]()

  let userCtx = findContextFileInDir(agentDir)
  if userCtx.isSome:
    seenPaths.incl(normalizedPath(userCtx.get.path))
    result.add(userCtx.get)

  if not projectTrusted:
    return

  var dirs: seq[string] = @[]
  var cur = normalizedPath(cwd)
  while cur.len > 0:
    dirs.add(cur)
    let parent = parentDir(cur)
    if parent == cur or parent.len == 0:
      break
    cur = parent

  for i in countdown(dirs.high, 0):
    let d = dirs[i]
    if normalizedPath(d) == normalizedPath(agentDir):
      continue
    let found = findContextFileInDir(d)
    if found.isSome:
      let key = normalizedPath(found.get.path)
      if key notin seenPaths:
        seenPaths.incl(key)
        result.add(found.get)

proc readPromptOverrideFile(projectDir, agentDir, fileName: string, projectTrusted: bool): string =
  if projectTrusted:
    let projFile = projectDir / fileName
    if fileExists(projFile):
      try:
        return stripUtf8Bom(readFile(projFile)).strip()
      except CatchableError:
        discard
  let userFile = agentDir / fileName
  if fileExists(userFile):
    try:
      return stripUtf8Bom(readFile(userFile)).strip()
    except CatchableError:
      discard
  ""

proc loadConfigBundle*(
  cwd: string,
  agentDirOverride = "",
  projectTrusted = false,
  loadContext = true
): ConfigBundle =
  ## Load user and (if trusted) project configuration into a unified ConfigBundle.
  let resolvedCwd = normalizedPath(if cwd.len > 0: cwd else: getCurrentDir())
  let agentDir = getAgentDir(agentDirOverride)
  let projectDir = resolvedCwd / ProjectConfigDirName

  var diagnostics: seq[string] = @[]
  var settings = defaultSettings()

  let userSettingsOpt = readJsonFileSafe(agentDir / "settings.json", diagnostics)
  if userSettingsOpt.isSome:
    mergeSettingsNode(settings, userSettingsOpt.get, agentDir, isUserScope = true)

  if projectTrusted:
    let projSettingsOpt = readJsonFileSafe(projectDir / "settings.json", diagnostics)
    if projSettingsOpt.isSome:
      mergeSettingsNode(settings, projSettingsOpt.get, projectDir, isUserScope = false)

  let auth = loadAuthFile(agentDir / "auth.json", diagnostics)
  let customProviders = loadModelsJson(agentDir / "models.json", diagnostics)
  # Load cached models-store.json separately so refreshed catalog entries replace built-in static lists cleanly
  var storeProviders = initTable[string, ProviderConfig]()
  let storeOpt = readJsonFileSafe(agentDir / "models-store.json", diagnostics)
  if storeOpt.isSome and storeOpt.get.kind == JObject:
    for pid, entry in storeOpt.get.pairs:
      if entry.kind != JObject or not entry.hasKey("models") or entry["models"].kind != JArray:
        continue
      var cached: seq[ModelConfig] = @[]
      var firstUrl = ""
      var firstApi = ""
      for mnode in entry["models"].items:
        if mnode.kind == JObject and mnode{"type"}.getStr("chat") == "chat":
          let mOpt = parseModelEntry(pid, "", "", defaultCompat(), mnode)
          if mOpt.isSome:
            if firstUrl.len == 0 and mOpt.get.baseUrl.len > 0: firstUrl = mOpt.get.baseUrl
            if firstApi.len == 0 and mOpt.get.api.len > 0: firstApi = mOpt.get.api
            cached.add(mOpt.get)
      if cached.len > 0:
        storeProviders[pid] = ProviderConfig(
          id: pid,
          name: pid,
          baseUrl: firstUrl,
          api: (if firstApi.len > 0: firstApi else: "openai-completions"),
          compat: defaultCompat(),
          models: cached,
          modelOverrides: initTable[string, JsonNode]()
        )
  let ctxFiles = if loadContext:
      discoverContextFiles(resolvedCwd, agentDir, projectTrusted = projectTrusted)
    else:
      @[]
  let customSystem = readPromptOverrideFile(projectDir, agentDir, "SYSTEM.md", projectTrusted)
  let appendSystem = readPromptOverrideFile(projectDir, agentDir, "APPEND_SYSTEM.md", projectTrusted)

  ConfigBundle(
    cwd: resolvedCwd,
    agentDir: agentDir,
    projectTrusted: projectTrusted,
    settings: settings,
    auth: auth,
    storeProviders: storeProviders,
    customProviders: customProviders,
    contextFiles: ctxFiles,
    customSystemPrompt: customSystem,
    appendSystemPrompt: appendSystem,
    commandCache: initTable[string, Option[string]](),
    diagnostics: diagnostics
  )
