# Interactive login & custom provider wizard shared by `niya auth login` and TUI `/login`.

import std/[options, os, osproc, strutils, tables, uri]
import ./[config, catalog, provider, terminal_io]

type
  PrimaryProviderOption* = object
    id*: string
    label*: string
    defaultModel*: string

  WireApiOption* = object
    id*: string
    label*: string

  LoginWizardIO* = object
    readLine*: proc(prompt: string, outLine: var string): bool
    readSecret*: proc(prompt: string, outLine: var string): bool
    writeLine*: proc(msg: string)
    openEditor*: proc(path: string): int

  LoginWizardResult* = object
    completed*: bool
    cancelled*: bool
    providerId*: string
    modelId*: string
    thinking*: string
    isCustom*: bool
    editedModels*: bool
    error*: string

const
  PrimaryLoginProviders* = [
    PrimaryProviderOption(id: "deepseek", label: "DeepSeek", defaultModel: "deepseek-flash"),
    PrimaryProviderOption(id: "openai", label: "OpenAI", defaultModel: "gpt-6.3-astra"),
    PrimaryProviderOption(id: "google", label: "Gemini", defaultModel: "gemini-4-neon"),
    PrimaryProviderOption(id: "anthropic", label: "Anthropic", defaultModel: "claude-sonnet-4-5")
  ]

  WireApiChoices* = [
    WireApiOption(id: "openai-completions", label: "OpenAI Chat Completions"),
    WireApiOption(id: "openai-responses", label: "OpenAI Responses"),
    WireApiOption(id: "anthropic-messages", label: "Anthropic Messages"),
    WireApiOption(id: "google-generative-ai", label: "Google Gemini")
  ]

proc resolveExternalEditorCmd*(): string =
  result = getEnv("VISUAL").strip()
  if result.len == 0:
    result = getEnv("EDITOR").strip()
  if result.len == 0:
    result = when defined(windows): "notepad" else: "vi"

proc defaultOpenEditor*(path: string): int =
  let editorCmd = resolveExternalEditorCmd()
  if colorsActive():
    stdout.write("\x1b[?25h")
    stdout.flushFile()
  try:
    execCmd(editorCmd & " " & quoteShell(path))
  except CatchableError:
    -1

proc defaultLoginWizardIO*(): LoginWizardIO =
  LoginWizardIO(
    readLine: proc(prompt: string, outLine: var string): bool =
      if prompt.len > 0:
        stdout.write(prompt)
        stdout.flushFile()
      readTerminalLine(outLine),
    readSecret: proc(prompt: string, outLine: var string): bool =
      if prompt.len > 0:
        stdout.write(prompt)
        stdout.flushFile()
      readSecretTerminalLine(outLine),
    writeLine: proc(msg: string) =
      stdout.writeLine(msg),
    openEditor: defaultOpenEditor
  )

proc validateCustomProviderId*(raw: string): string =
  let id = raw.strip().toLowerAscii()
  if id.len == 0:
    return "Provider ID is required"
  if id[0] notin {'a'..'z', '0'..'9'}:
    return "Provider ID must start with a lowercase letter or digit"
  for ch in id:
    if ch notin {'a'..'z', '0'..'9', '-', '_', '.'}:
      return "Provider ID may only contain lowercase letters, digits, '-', '_', or '.'"
  if id in ["other", "custom"]:
    return "Choose a specific provider ID (not '" & id & "')"
  ""

proc validateCustomBaseUrl*(rawUrl: string): string =
  let clean = rawUrl.strip()
  if clean.len == 0:
    return "Base URL is required"
  let endpoint = try:
      parseUri(clean)
    except CatchableError:
      return "Use HTTPS or loopback HTTP without credentials, query or fragment"
  if endpoint.hostname.len == 0 or endpoint.username.len > 0 or endpoint.password.len > 0 or
      endpoint.query.len > 0 or endpoint.anchor.len > 0 or
      (endpoint.scheme != "https" and not (endpoint.scheme == "http" and
        endpoint.hostname.toLowerAscii() in ["localhost", "127.0.0.1", "::1"])):
    return "Use HTTPS or loopback HTTP without credentials, query or fragment"
  ""

proc editFileWithValidation*(
  path: string,
  validator: proc(p: string): string,
  io: LoginWizardIO
): tuple[edited: bool, valid: bool, error: string] =
  ## Snapshot `path`, open it in `$VISUAL`/`$EDITOR`, validate on exit, and offer re-edit or rollback.
  let hadBefore = fileExists(path)
  let backup = if hadBefore: readFile(path) else: ""
  var edited = false
  while true:
    let rc = io.openEditor(path)
    edited = true
    if rc != 0:
      io.writeLine("Editor exited with status " & $rc & ".")
    let err = validator(path)
    if err.len == 0:
      return (edited, true, "")
    io.writeLine("Validation failed for " & path & ": " & err)
    var choice = ""
    if not io.readLine("Action: [r] Re-open editor / [d] Discard & restore snapshot [r]: ", choice):
      if hadBefore:
        writeFileAtomic(path, backup, mode0600 = true)
      return (edited, false, err)
    let norm = choice.strip().toLowerAscii()
    if norm in ["d", "discard", "restore", "n", "no"]:
      if hadBefore:
        writeFileAtomic(path, backup, mode0600 = true)
      io.writeLine("Restored previous " & path & ".")
      return (false, true, "")

proc defaultModelForProvider(reg: ProviderRegistry, providerId: string): string =
  for opt in PrimaryLoginProviders:
    if opt.id == providerId:
      return opt.defaultModel
  if reg.providers.hasKey(providerId) and reg.providers[providerId].models.len > 0:
    return reg.providers[providerId].models[0].id
  ""

proc promptWireApi(io: LoginWizardIO, defaultApi = "openai-completions"): Option[string] =
  io.writeLine("Wire API protocol:")
  var defaultIdx = 1
  for idx, opt in WireApiChoices:
    if opt.id == defaultApi:
      defaultIdx = idx + 1
    io.writeLine("  " & $(idx + 1) & ") " & opt.id & " (" & opt.label & ")")
  while true:
    var ans = ""
    if not io.readLine("Protocol [1-" & $WireApiChoices.len & "] (default " & $defaultIdx & "): ", ans):
      return none(string)
    let clean = ans.strip().toLowerAscii()
    if clean.len == 0:
      return some(WireApiChoices[defaultIdx - 1].id)
    for idx, opt in WireApiChoices:
      if clean == $(idx + 1) or clean == opt.id:
        return some(opt.id)
    case clean
    of "openai", "openai_chat", "chat":
      return some("openai-completions")
    of "responses", "openai_responses":
      return some("openai-responses")
    of "anthropic":
      return some("anthropic-messages")
    of "gemini", "google":
      return some("google-generative-ai")
    else:
      io.writeLine("Invalid protocol. Choose 1-" & $WireApiChoices.len & " or a valid wire API.")

proc runCustomProviderFlow(
  cfg: ConfigBundle,
  reg: ProviderRegistry,
  initialProviderId: string,
  io: LoginWizardIO
): LoginWizardResult =
  var providerId = initialProviderId.strip().toLowerAscii()
  if providerId in ["other", "custom"]:
    providerId = ""

  while providerId.len == 0:
    var rawId = ""
    if not io.readLine("Provider ID (e.g. my-gateway, ollama): ", rawId):
      return LoginWizardResult(cancelled: true)
    let err = validateCustomProviderId(rawId)
    if err.len > 0:
      io.writeLine("Error: " & err)
      continue
    let cand = rawId.strip().toLowerAscii()
    if reg.providers.hasKey(cand) and not cfg.customProviders.hasKey(cand):
      io.writeLine("Error: '" & cand & "' is a built-in provider; choose a custom ID.")
      continue
    providerId = cand

  let existingCustom = cfg.customProviders.hasKey(providerId)
  let existingApi = if existingCustom and cfg.customProviders[providerId].api.len > 0:
      cfg.customProviders[providerId].api
    else:
      "openai-completions"
  let existingUrl = if existingCustom: cfg.customProviders[providerId].baseUrl else: ""
  let existingModel = if existingCustom and cfg.customProviders[providerId].models.len > 0:
      cfg.customProviders[providerId].models[0].id
    else:
      ""

  let wireOpt = promptWireApi(io, existingApi)
  if wireOpt.isNone:
    return LoginWizardResult(cancelled: true)
  let wireApi = wireOpt.get

  var baseUrl = ""
  while true:
    let urlPrompt = if existingUrl.len > 0:
        "Base URL [" & existingUrl & "]: "
      else:
        "Base URL (e.g. https://api.example.com/v1): "
    var rawUrl = ""
    if not io.readLine(urlPrompt, rawUrl):
      return LoginWizardResult(cancelled: true)
    let candidate = if rawUrl.strip().len > 0: rawUrl.strip() else: existingUrl
    let err = validateCustomBaseUrl(candidate)
    if err.len > 0:
      io.writeLine("Error: " & err)
      continue
    baseUrl = candidate
    break

  let localEndpoint = isLoopbackUrl(baseUrl)
  let hasExistingKey = cfg.auth.hasKey(providerId)
  var apiKey = ""
  while true:
    let keyPrompt = if localEndpoint:
        "API key for '" & providerId & "' (leave blank for keyless localhost): "
      elif hasExistingKey:
        "API key for '" & providerId & "' (leave blank to keep existing key): "
      else:
        "API key for '" & providerId & "' (or !command / $ENV_VAR): "
    var rawKey = ""
    if not io.readSecret(keyPrompt, rawKey):
      return LoginWizardResult(cancelled: true)
    let candidate = rawKey.strip()
    if candidate.len == 0 and not localEndpoint and not hasExistingKey:
      io.writeLine("Error: API key is required for remote endpoints (localhost may omit it).")
      continue
    apiKey = candidate
    break

  var modelId = ""
  while true:
    let modelPrompt = if existingModel.len > 0:
        "Default model ID [" & existingModel & "]: "
      else:
        "Default model ID (e.g. gpt-4o, qwen2.5-coder:32b): "
    var rawModel = ""
    if not io.readLine(modelPrompt, rawModel):
      return LoginWizardResult(cancelled: true)
    let candidate = if rawModel.strip().len > 0: rawModel.strip() else: existingModel
    if candidate.len == 0:
      io.writeLine("Error: Model ID is required.")
      continue
    modelId = candidate
    break

  let validErr = validateCustomProviderParams(
    providerId, wireApi, baseUrl, modelId, apiKey,
    allowKeyless = localEndpoint or hasExistingKey
  )
  if validErr.len > 0:
    return LoginWizardResult(error: validErr)

  try:
    upsertCustomEndpoint(cfg.agentDir, providerId, modelId, baseUrl, api = wireApi)
    if apiKey.len > 0:
      saveApiKeyCredential(cfg.agentDir, providerId, apiKey)
    discard saveDefaultModelInSettings(cfg.agentDir, providerId, modelId)
  except CatchableError as e:
    return LoginWizardResult(error: e.msg)

  let modelsPath = cfg.agentDir / "models.json"
  if apiKey.len > 0:
    io.writeLine("Saved API key for '" & providerId & "' in " & (cfg.agentDir / "auth.json"))
  io.writeLine("Saved custom provider '" & providerId & "' (" & wireApi & " · " & modelId & ") in " & modelsPath)

  var editedModels = false
  var openAns = ""
  if io.readLine("Open " & modelsPath & " in editor to customize model fields (contextWindow, maxTokens, reasoning, cost, compat)? [y/N]: ", openAns):
    let norm = openAns.strip().toLowerAscii()
    if norm in ["y", "yes"]:
      let editRes = editFileWithValidation(modelsPath, validateModelsJsonFile, io)
      editedModels = editRes.edited
      if not editRes.valid:
        io.writeLine("Warning: " & editRes.error)

  LoginWizardResult(
    completed: true,
    providerId: providerId,
    modelId: modelId,
    isCustom: true,
    editedModels: editedModels
  )

proc runBuiltInProviderFlow(
  cfg: ConfigBundle,
  reg: ProviderRegistry,
  providerId: string,
  io: LoginWizardIO
): LoginWizardResult =
  let prov = reg.providers[providerId]
  let envHint = if prov.envVars.len > 0: " (or Enter to use $" & prov.envVars[0] & "/existing)" else: ""
  let existingResolved = reg.resolveProviderApiKey(cfg, providerId)

  var apiKey = ""
  while true:
    var rawKey = ""
    if not io.readSecret("API key for '" & providerId & "'" & envHint & ": ", rawKey):
      return LoginWizardResult(cancelled: true)
    let candidate = rawKey.strip()
    if candidate.len == 0:
      if existingResolved.isSome:
        break
      io.writeLine("Error: API key is required for '" & providerId & "'.")
      continue
    apiKey = candidate
    break

  let defModel = defaultModelForProvider(reg, providerId)
  var modelHints: seq[string] = @[]
  for m in prov.models:
    if modelHints.len >= 5: break
    modelHints.add(m.id)
  let modelPrompt = if defModel.len > 0 and modelHints.len > 0:
      "Default model [" & defModel & "] (" & modelHints.join(", ") & "): "
    elif defModel.len > 0:
      "Default model [" & defModel & "]: "
    else:
      "Default model (optional, Enter to skip): "
  var rawModel = ""
  if not io.readLine(modelPrompt, rawModel):
    return LoginWizardResult(cancelled: true)
  let modelId = if rawModel.strip().len > 0: rawModel.strip() else: defModel

  try:
    if apiKey.len > 0:
      saveApiKeyCredential(cfg.agentDir, providerId, apiKey)
    if modelId.len > 0:
      discard saveDefaultModelInSettings(cfg.agentDir, providerId, modelId)
  except CatchableError as e:
    return LoginWizardResult(error: e.msg)

  if apiKey.len > 0:
    io.writeLine("Saved API key for '" & providerId & "' in " & (cfg.agentDir / "auth.json"))
  if modelId.len > 0:
    io.writeLine("Active default: " & providerId & "/" & modelId)

  LoginWizardResult(
    completed: true,
    providerId: providerId,
    modelId: modelId,
    isCustom: false
  )

proc runInteractiveLoginWizard*(
  cfg: ConfigBundle,
  reg: ProviderRegistry,
  initialProvider = "",
  io: LoginWizardIO = defaultLoginWizardIO()
): LoginWizardResult =
  ## Standardized login wizard: 4 primary providers (DeepSeek, OpenAI, Gemini, Anthropic) + Other.
  var chosen = initialProvider.strip()
  if chosen.len == 0:
    io.writeLine("Select LLM provider:")
    for idx, opt in PrimaryLoginProviders:
      io.writeLine("  " & $(idx + 1) & ") " & opt.label & " (" & opt.id & ")")
    io.writeLine("  " & $(PrimaryLoginProviders.len + 1) & ") Other (custom provider)")
    var pick = ""
    if not io.readLine("Provider [1-" & $(PrimaryLoginProviders.len + 1) & " or ID] (default 1): ", pick):
      return LoginWizardResult(cancelled: true)
    let clean = pick.strip()
    if clean.len == 0:
      chosen = PrimaryLoginProviders[0].id
    elif clean == $(PrimaryLoginProviders.len + 1):
      chosen = "other"
    else:
      var matchedIdx = false
      for idx, opt in PrimaryLoginProviders:
        if clean == $(idx + 1):
          chosen = opt.id
          matchedIdx = true
          break
      if not matchedIdx:
        chosen = clean

  let lower = chosen.toLowerAscii()
  if lower in ["other", "custom"]:
    return runCustomProviderFlow(cfg, reg, "", io)

  let canonical = canonicalCatalogProvider(lower)
  if reg.providers.hasKey(canonical) and not cfg.customProviders.hasKey(canonical):
    return runBuiltInProviderFlow(cfg, reg, canonical, io)

  let idErr = validateCustomProviderId(lower)
  if idErr.len > 0:
    return LoginWizardResult(error: idErr)
  runCustomProviderFlow(cfg, reg, lower, io)
