# Unified offline curated model catalog (OpenAI, Claude, DeepSeek, Qwen, Gemini)
# and online models.dev refresh (Pi / OpenCode style), shared schema with Mote and Angus.

import std/[httpclient, json, options, os, strutils, tables, uri]
import ./[types, config]
when defined(ssl):
  import ./http_runtime

const
  DefaultModelsDevUrl* = "https://models.dev/api.json"
  EmbeddedModelCatalogJson* = staticRead("models_catalog.json")

proc canonicalCatalogProvider*(provider: string): string =
  case provider.strip().toLowerAscii()
  of "responses", "openai-responses", "openai-completions": "openai"
  of "gemini", "google-generative-ai": "google"
  of "dashscope", "alibaba", "alibaba-cn": "qwen"
  else: provider.strip().toLowerAscii()

proc normalizeModelLookupId*(model: string): string =
  var m = model.strip().toLowerAscii()
  let bracket = m.find('[')
  if bracket >= 0:
    m = m[0 ..< bracket].strip()
  let slash = m.find('/')
  if slash >= 0 and slash + 1 < m.len:
    m = m[slash + 1 .. ^1].strip()
  m

proc parseCatalogCompat(node: JsonNode): OpenAICompat =
  result = defaultCompat()
  if node.isNil or node.kind != JObject:
    return
  if node.hasKey("max_tokens_field") and node["max_tokens_field"].kind == JString:
    result.maxTokensField = node["max_tokens_field"].getStr()
  if node.hasKey("thinking_format") and node["thinking_format"].kind == JString:
    result.thinkingFormat = node["thinking_format"].getStr()
  if node.hasKey("requires_reasoning_content") and node["requires_reasoning_content"].kind == JBool:
    result.requiresReasoningContentOnAssistantMessages = some(node["requires_reasoning_content"].getBool())
  if node.hasKey("supports_store") and node["supports_store"].kind == JBool:
    result.supportsStore = some(node["supports_store"].getBool())
  if node.hasKey("supports_developer_role") and node["supports_developer_role"].kind == JBool:
    result.supportsDeveloperRole = some(node["supports_developer_role"].getBool())
  if node.hasKey("supports_reasoning_effort") and node["supports_reasoning_effort"].kind == JBool:
    result.supportsReasoningEffort = some(node["supports_reasoning_effort"].getBool())

proc buildThinkingLevelMap(effortsNode: JsonNode): Table[ThinkingLevel, Option[string]] =
  result = initTable[ThinkingLevel, Option[string]]()
  if effortsNode.isNil or effortsNode.kind != JArray or effortsNode.len == 0:
    return
  var allowed: seq[string] = @[]
  for item in effortsNode.items:
    if item.kind == JString:
      allowed.add(item.getStr().toLowerAscii())
  if allowed.len == 0:
    return
  for lv in [tlOff, tlMinimal, tlLow, tlMedium, tlHigh, tlXHigh, tlMax]:
    let name = $lv
    if name in allowed:
      result[lv] = some(name)
    else:
      result[lv] = none(string)

proc parseCatalogModel(providerId, api, baseUrl: string, provCompat: OpenAICompat, mnode: JsonNode): Option[ModelConfig] =
  if mnode.isNil or mnode.kind != JObject:
    return none(ModelConfig)
  let id = mnode{"id"}.getStr("").strip()
  if id.len == 0:
    return none(ModelConfig)
  let limits = mnode{"limits"}
  let cost = mnode{"cost"}
  let caps = mnode{"capabilities"}
  var inputs: seq[string] = @[]
  if not caps.isNil and caps.kind == JObject and caps.hasKey("inputs") and caps["inputs"].kind == JArray:
    for item in caps["inputs"].items:
      if item.kind == JString:
        inputs.add(item.getStr())
  if inputs.len == 0:
    inputs = @["text"]
  let compat = if mnode.hasKey("compat") and mnode["compat"].kind == JObject:
      parseCatalogCompat(mnode["compat"])
    else:
      provCompat
  let ctx = if not limits.isNil and limits.kind == JObject: limits{"context"}.getInt(128_000) else: 128_000
  let maxOut = if not limits.isNil and limits.kind == JObject: limits{"output"}.getInt(16_384) else: 16_384
  let pricing = if not cost.isNil and cost.kind == JObject:
      ModelPricing(
        input: cost{"input"}.getFloat(0.0),
        output: cost{"output"}.getFloat(0.0),
        cacheRead: cost{"cache_read"}.getFloat(0.0),
        cacheWrite: cost{"cache_write"}.getFloat(0.0)
      )
    else:
      ModelPricing()
  let reasoning = if not caps.isNil and caps.kind == JObject: caps{"reasoning"}.getBool(false) else: false
  let tmap = if not caps.isNil and caps.kind == JObject: buildThinkingLevelMap(caps{"efforts"})
             else: initTable[ThinkingLevel, Option[string]]()
  some(ModelConfig(
    id: id,
    name: mnode{"name"}.getStr(id),
    provider: providerId,
    api: api,
    baseUrl: baseUrl,
    reasoning: reasoning,
    inputs: inputs,
    contextWindow: if ctx > 0: ctx else: 128_000,
    maxTokens: if maxOut > 0: maxOut else: 16_384,
    cost: pricing,
    headers: initTable[string, string](),
    compat: compat,
    samplingParams: nil,
    thinkingLevelMap: tmap
  ))

proc loadEmbeddedCatalogProviders*(): OrderedTable[string, ProviderConfig] =
  ## Parse the build-time embedded unified catalog (OpenAI, Claude, DeepSeek, Qwen, Gemini).
  result = initOrderedTable[string, ProviderConfig]()
  let root = try: parseJson(EmbeddedModelCatalogJson)
             except CatchableError: return
  if root.kind != JObject or not root.hasKey("providers") or root["providers"].kind != JObject:
    return
  for rawPid, pnode in root["providers"].pairs:
    if pnode.kind != JObject:
      continue
    let pid = canonicalCatalogProvider(rawPid)
    let api = pnode{"api"}.getStr("openai-completions")
    let baseUrl = pnode{"base_url"}.getStr("")
    let compat = parseCatalogCompat(pnode{"compat"})
    var envVars: seq[string] = @[]
    if pnode.hasKey("env_vars") and pnode["env_vars"].kind == JArray:
      for e in pnode["env_vars"].items:
        if e.kind == JString:
          envVars.add(e.getStr())
    var models: seq[ModelConfig] = @[]
    if pnode.hasKey("models") and pnode["models"].kind == JArray:
      for mnode in pnode["models"].items:
        let mOpt = parseCatalogModel(pid, api, baseUrl, compat, mnode)
        if mOpt.isSome:
          models.add(mOpt.get)
    result[pid] = ProviderConfig(
      id: pid,
      name: pnode{"name"}.getStr(pid),
      baseUrl: baseUrl,
      apiKeyRaw: "",
      api: api,
      authHeader: false,
      headers: initTable[string, string](),
      compat: compat,
      envVars: envVars,
      models: models,
      modelOverrides: initTable[string, JsonNode]()
    )

proc matchCatalogModelInProvider(prov: ProviderConfig, normModel: string): Option[ModelConfig] =
  for m in prov.models:
    if m.id.toLowerAscii() == normModel:
      return some(m)
  var bestIdx = -1
  var bestLen = 0
  for i, m in prov.models:
    let id = m.id.toLowerAscii()
    if id.len > bestLen and normModel.startsWith(id):
      let rest = normModel[id.len .. ^1]
      if rest.len == 0 or rest[0] in {'-', ':', '@'}:
        bestIdx = i
        bestLen = id.len
  if bestIdx >= 0:
    return some(prov.models[bestIdx])
  none(ModelConfig)

proc lookupCatalogModel*(providerId, modelId: string): Option[ModelConfig] =
  ## Look up a model in the embedded offline catalog by provider+ID or cross-provider ID.
  let norm = normalizeModelLookupId(modelId)
  if norm.len == 0:
    return none(ModelConfig)
  let provs = loadEmbeddedCatalogProviders()
  let key = canonicalCatalogProvider(providerId)
  if key.len > 0 and provs.hasKey(key):
    let hit = matchCatalogModelInProvider(provs[key], norm)
    if hit.isSome:
      return hit
  for pid in ["deepseek", "openai", "anthropic", "qwen", "google"]:
    if provs.hasKey(pid):
      let hit = matchCatalogModelInProvider(provs[pid], norm)
      if hit.isSome:
        return hit
  for _, prov in provs.pairs:
    let hit = matchCatalogModelInProvider(prov, norm)
    if hit.isSome:
      return hit
  none(ModelConfig)

proc modelConfigToStoreNode(m: ModelConfig): JsonNode =
  var inputArr = newJArray()
  for inp in m.inputs:
    inputArr.add(%inp)
  %*{
    "id": m.id,
    "name": m.name,
    "type": "chat",
    "api": m.api,
    "baseUrl": m.baseUrl,
    "reasoning": m.reasoning,
    "input": inputArr,
    "contextWindow": m.contextWindow,
    "maxTokens": m.maxTokens,
    "cost": {
      "input": m.cost.input,
      "output": m.cost.output,
      "cacheRead": m.cost.cacheRead,
      "cacheWrite": m.cost.cacheWrite
    }
  }

proc parseModelsDevToStoreJson*(raw: string): tuple[store: JsonNode, count: int] =
  ## Translate an upstream models.dev /api.json payload into Niya's models-store.json format,
  ## overlaid on top of the embedded offline curated catalog so curated frontier models stay intact.
  let upstream = parseJson(raw)
  if upstream.kind != JObject:
    raise newException(ValueError, "models.dev payload root must be a JSON object")

  var merged = initOrderedTable[string, seq[ModelConfig]]()
  let embedded = loadEmbeddedCatalogProviders()
  for pid, prov in embedded.pairs:
    merged[pid] = prov.models

  var syncedCount = 0
  for rawPid, pnode in upstream.pairs:
    if pnode.kind != JObject or not pnode.hasKey("models") or pnode["models"].kind != JObject:
      continue
    let pid = canonicalCatalogProvider(rawPid)
    if pid.len == 0:
      continue
    let baseUrl = pnode{"api"}.getStr(if embedded.hasKey(pid): embedded[pid].baseUrl else: "")
    let api = if embedded.hasKey(pid): embedded[pid].api else: "openai-completions"
    let compat = if embedded.hasKey(pid): embedded[pid].compat else: defaultCompat()
    if not merged.hasKey(pid):
      merged[pid] = @[]
    for mid, mnode in pnode["models"].pairs:
      if mnode.kind != JObject:
        continue
      let id = mnode{"id"}.getStr(mid).strip()
      if id.len == 0:
        continue
      var inputs: seq[string] = @[]
      let mods = mnode{"modalities"}
      if not mods.isNil and mods.kind == JObject and mods.hasKey("input") and mods["input"].kind == JArray:
        for item in mods["input"].items:
          if item.kind == JString:
            inputs.add(item.getStr())
      if inputs.len == 0:
        inputs = @["text"]
      let limit = mnode{"limit"}
      let cost = mnode{"cost"}
      let ctx = if not limit.isNil and limit.kind == JObject: limit{"context"}.getInt(128_000) else: 128_000
      let maxOut = if not limit.isNil and limit.kind == JObject: limit{"output"}.getInt(16_384) else: 16_384
      let pricing = if not cost.isNil and cost.kind == JObject:
          ModelPricing(
            input: cost{"input"}.getFloat(0.0),
            output: cost{"output"}.getFloat(0.0),
            cacheRead: cost{"cache_read"}.getFloat(0.0),
            cacheWrite: cost{"cache_write"}.getFloat(0.0)
          )
        else:
          ModelPricing()
      let incoming = ModelConfig(
        id: id,
        name: mnode{"name"}.getStr(id),
        provider: pid,
        api: api,
        baseUrl: baseUrl,
        reasoning: mnode{"reasoning"}.getBool(false),
        inputs: inputs,
        contextWindow: if ctx > 0: ctx else: 128_000,
        maxTokens: if maxOut > 0: maxOut else: 16_384,
        cost: pricing,
        headers: initTable[string, string](),
        compat: compat
      )
      var replaced = false
      for i in 0 ..< merged[pid].len:
        if merged[pid][i].id.toLowerAscii() == id.toLowerAscii():
          if incoming.contextWindow > 0: merged[pid][i].contextWindow = incoming.contextWindow
          if incoming.maxTokens > 0: merged[pid][i].maxTokens = incoming.maxTokens
          if incoming.cost.input > 0.0 or incoming.cost.output > 0.0: merged[pid][i].cost = incoming.cost
          if incoming.inputs.len > 0: merged[pid][i].inputs = incoming.inputs
          replaced = true
          break
      if not replaced:
        merged[pid].add(incoming)
      inc syncedCount

  var storeObj = newJObject()
  for pid, models in merged.pairs:
    var arr = newJArray()
    for m in models:
      arr.add(modelConfigToStoreNode(m))
    storeObj[pid] = %*{"models": arr}
  (storeObj, syncedCount)

proc refreshModelsStoreFromModelsDev*(agentDir: string, sourceUrl = DefaultModelsDevUrl,
                                      proxyUrl = ""): tuple[ok: bool, count: int, error: string] =
  ## Fetch models.dev/api.json online, merge with embedded curated models, and write models-store.json atomically.
  let target = if sourceUrl.strip().len > 0: sourceUrl.strip() else: DefaultModelsDevUrl
  let proxyText = proxyUrl.strip()
  var client = when defined(ssl):
      if proxyText.len > 0:
        newHttpClient(timeout = 20_000, proxy = newProxy(proxyText),
          sslContext = acquireThreadSslContext(target, proxyText))
      else:
        newHttpClient(timeout = 20_000,
          sslContext = acquireThreadSslContext(target, ""))
    else:
      if proxyText.len > 0:
        newHttpClient(timeout = 20_000, proxy = newProxy(proxyText))
      else:
        newHttpClient(timeout = 20_000)
  defer: client.close()
  try:
    client.headers = newHttpHeaders({"Accept": "application/json"})
    let resp = client.get(target)
    if resp.code != Http200:
      return (false, 0, "HTTP " & $resp.code & " from " & target)
    let (storeObj, count) = parseModelsDevToStoreJson(resp.body)
    writeFileAtomic(agentDir / "models-store.json", storeObj.pretty() & "\n")
    (true, count, "")
  except CatchableError as e:
    (false, 0, "Failed to refresh model catalog: " & e.msg)

proc isLoopbackUrl*(rawUrl: string): bool =
  try:
    let u = parseUri(rawUrl.strip())
    u.hostname.toLowerAscii() in ["localhost", "127.0.0.1", "::1"]
  except CatchableError:
    false

proc validateCustomProviderParams*(providerId, api, baseUrl, modelId, apiKey: string,
                                   allowKeyless = false): string =
  ## Validate required fields when a user adds a custom provider endpoint.
  if providerId.strip().len == 0:
    return "Provider ID is required"
  if api.strip().len == 0 or api.strip() notin ["openai-completions", "openai-responses", "anthropic-messages", "google-generative-ai"]:
    return "Wire API must be one of: openai-completions, openai-responses, anthropic-messages, google-generative-ai"
  if baseUrl.strip().len == 0:
    return "Base URL is required"
  let parsed = try: parseUri(baseUrl.strip())
               except CatchableError: return "Base URL must be a valid http(s) URL"
  if parsed.scheme notin ["http", "https"] or parsed.hostname.len == 0:
    return "Base URL must be a valid http(s) URL"
  if modelId.strip().len == 0:
    return "Model ID is required"
  if apiKey.strip().len == 0 and not allowKeyless and not isLoopbackUrl(baseUrl):
    return "API key is required for remote custom provider '" & providerId & "' (localhost may omit API key)"
  ""
