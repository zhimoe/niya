# Non-TUI runtime construction shared by the CLI, SDK, ACP, and HTTP.

import std/[options, sets, tables]
import ./[types, config, trust, provider, tools, mcp, session, agent, skills, sandbox,
          shell_tasks, subagents, subagent_profiles]

type
  RuntimeBuildOptions* = object
    cwd*, agentDir*: string
    additionalDirs*: seq[string]
    projectTrusted*: bool
    overrides*: RuntimeConfigOverrides
    securityPrompt*: PermissionPromptCallback
    askQuestion*: AskQuestionCallback
    sandboxMode*: SandboxMode
    modelPattern*, providerOverride*, cliApiKey*: string
    thinking*: Option[ThinkingLevel]
    appendPrompts*: seq[string]
    toolOverrides*: seq[seq[string]]
    noTools*, noMcp*, backgroundMcp*, bridgeQuestions*: bool
    sessionsRoot*: string
    subagentsEnabled*: bool
    maxTurns*: int
    transport*: HttpStreamTransport
    shellTaskStoreDir*: string

  RuntimeBundle* = ref object
    rt*: AgentRuntime
    cfg*: ConfigBundle
    providerRegistry*: ProviderRegistry
    toolRegistry*: ToolRegistry
    mcpManager*: McpManager
    security*: SecurityPolicy
    skills*: seq[Skill]
    promptTemplates*: seq[PromptTemplate]
    subagentProfiles*: seq[AgentProfile]
    diagnostics*: seq[string]
    sandboxConfigured*: bool
    closed*: bool

proc applyConfigOverrides(cfg: ConfigBundle, opts: RuntimeBuildOptions) =
  if opts.overrides.systemPrompt.isSome:
    cfg.customSystemPrompt = opts.overrides.systemPrompt.get
  if opts.overrides.securityMode.isSome:
    cfg.settings.securityMode = opts.overrides.securityMode.get

proc prepareConfig*(opts: RuntimeBuildOptions): ConfigBundle =
  result = loadConfigBundle(opts.cwd, opts.agentDir, opts.projectTrusted,
    loadContext = not opts.overrides.noContextFiles)
  applyConfigOverrides(result, opts)

proc buildRuntimeBundle*(opts: RuntimeBuildOptions, session: SessionManager,
                         cfg: ConfigBundle = nil): RuntimeBundle =
  ## Build one runtime around an existing session. The bundle owns the session,
  ## MCP manager, and sandbox scratch directory; call `close`.
  if session.isNil:
    raise newException(ValueError, "buildRuntimeBundle requires a session")
  let effectiveCfg = if cfg.isNil: prepareConfig(opts) else: cfg
  if not cfg.isNil:
    applyConfigOverrides(effectiveCfg, opts)
  let security = newSecurityPolicy(effectiveCfg.cwd, effectiveCfg.agentDir,
    effectiveCfg.settings.securityMode, opts.securityPrompt)
  security.rules = effectiveCfg.settings.permissions
  for rawDir in effectiveCfg.settings.additionalDirs & opts.additionalDirs:
    let added = security.addWorkspaceDir(rawDir)
    if not added.ok and rawDir in opts.additionalDirs: raise newException(ValueError, added.error)
  var sandboxConfigured = false
  var mcpManager: McpManager = nil
  var rt: AgentRuntime = nil
  try:
    if opts.sandboxMode != sandboxOff:
      security.configureSandbox(opts.sandboxMode)
      sandboxConfigured = true

    let providerRegistry = newProviderRegistry(effectiveCfg, opts.transport)
    let discoveredProfiles = discoverSubagentProfiles(effectiveCfg.agentDir,
      effectiveCfg.cwd, effectiveCfg.projectTrusted)
    let extraTools = if opts.subagentsEnabled: subagentTools(discoveredProfiles.profiles) else: @[]
    var toolRegistry: ToolRegistry
    (toolRegistry, mcpManager) = configureRuntimeTools(effectiveCfg, opts.toolOverrides,
      opts.noTools, opts.noMcp, security, extraTools, backgroundMcp = opts.backgroundMcp)
    if opts.askQuestion.isNil and not opts.bridgeQuestions:
      toolRegistry.activeNames.excl("ask_question")
    if not opts.noTools:
      toolRegistry.enableShellTaskParameters()
    toolRegistry.syncInitialToolOrder()
    let (skillList, promptTemplates, resourceDiagnostics) =
      discoverRuntimeResources(effectiveCfg, opts.overrides)

    let (resolvedModel, suffixThinking) = providerRegistry.resolveModel(effectiveCfg,
      opts.modelPattern, opts.providerOverride, opts.cliApiKey)
    var thinking = effectiveCfg.settings.defaultThinkingLevel
    let fullModelKey = resolvedModel.provider & "/" & resolvedModel.id
    if effectiveCfg.settings.modelThinkingLevels.hasKey(fullModelKey):
      thinking = effectiveCfg.settings.modelThinkingLevels[fullModelKey]
    if suffixThinking.isSome:
      thinking = suffixThinking.get
    if opts.thinking.isSome:
      thinking = opts.thinking.get

    let maxTurns = if opts.maxTurns > 0: opts.maxTurns else: MaxAgentTurnsPerRun
    rt = newAgentRuntime(
      cfg = effectiveCfg,
      providerRegistry = providerRegistry,
      toolRegistry = toolRegistry,
      mcpManager = mcpManager,
      skills = skillList,
      security = security,
      session = session,
      initialModel = resolvedModel,
      thinkingLevel = thinking,
      cliApiKey = opts.cliApiKey,
      cliAppendPrompts = opts.appendPrompts,
      askQuestion = opts.askQuestion,
      promptTemplates = promptTemplates,
      keepModel = opts.modelPattern.len > 0 or opts.providerOverride.len > 0,
      keepThinking = opts.thinking.isSome or suffixThinking.isSome,
      discoverProfiles = false,
      maxTurnsPerRun = maxTurns
    )
    if opts.sessionsRoot.len > 0: rt.sessionsRoot = opts.sessionsRoot
    rt.configOverrides = opts.overrides
    rt.toolOverrides = opts.toolOverrides
    rt.noTools = opts.noTools
    rt.noMcp = opts.noMcp
    rt.shellTasks = newShellTaskManager(opts.shellTaskStoreDir)
    rt.subagentsEnabled = opts.subagentsEnabled and not opts.noTools
    rt.subagentProfiles = discoveredProfiles.profiles
    rt.subagentProfileDiagnostics = discoveredProfiles.diagnostics

    result = RuntimeBundle(
      rt: rt,
      cfg: effectiveCfg,
      providerRegistry: providerRegistry,
      toolRegistry: toolRegistry,
      mcpManager: mcpManager,
      security: security,
      skills: skillList,
      promptTemplates: promptTemplates,
      subagentProfiles: discoveredProfiles.profiles,
      sandboxConfigured: sandboxConfigured
    )
    result.diagnostics = effectiveCfg.diagnostics & discoveredProfiles.diagnostics &
      resourceDiagnostics & mcpManager.diagnostics
  except CatchableError:
    if not rt.isNil:
      rt.close()
    if not mcpManager.isNil:
      mcpManager.closeAll()
    if sandboxConfigured:
      security.closeSandbox()
    raise

proc close*(bundle: RuntimeBundle) =
  if bundle.isNil or bundle.closed:
    return
  bundle.closed = true
  if not bundle.rt.isNil and not bundle.rt.subagentManager.isNil:
    bundle.rt.subagentManager.close()
  if not bundle.rt.isNil and not bundle.rt.mcpManager.isNil and bundle.rt.mcpManager != bundle.mcpManager:
    bundle.rt.mcpManager.closeAll()
  if not bundle.mcpManager.isNil:
    bundle.mcpManager.closeAll()
  if not bundle.rt.isNil and not bundle.rt.session.isNil:
    bundle.rt.session.close()
  if not bundle.security.isNil:
    bundle.security.prompt = nil
  if bundle.sandboxConfigured and not bundle.security.isNil:
    bundle.security.closeSandbox()
  if not bundle.rt.isNil:
    bundle.rt.askQuestion = nil
    bundle.rt.close()
