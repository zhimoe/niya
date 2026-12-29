# Sub-agent profiles: Markdown frontmatter under agentDir/agents and trusted project .niya/agents.

import std/[algorithm, json, options, os, sets, strutils, tables]
import ./[types, config, skills, jsonschema]

const
  SubagentHardMaxTurns* = 50
  SubagentDefaultMaxTurns* = 8
  SubagentControlTools* = ["spawn_agent", "send_agent", "list_agents", "get_agent", "wait_agent", "cancel_agent", "answer_agent"]
  SubagentBuiltinTools* = ["read", "write", "edit", "bash", "powershell", "grep", "find", "ls"]

type
  ProfileMode* = enum
    pmInherit = "inherit"
    pmReadOnly = "read-only"
    pmAuto = "auto"
    pmYolo = "yolo"

  SubagentContext* = enum
    scFresh = "fresh"
    scFork = "fork"

  SubagentIsolation* = enum
    siNone = "none"
    siWorktree = "worktree"

  AgentProfile* = object
    name*: string
    description*: string
    body*: string
    tools*: seq[string]
    mode*: ProfileMode
    model*: string
    thinking*: Option[ThinkingLevel]
    maxTurns*: int
    spawn*: bool
    context*: SubagentContext
    isolation*: SubagentIsolation
    background*: bool
    network*: bool
    outputSchema*: Option[JsonNode]
    outputSchemaPath*: string
    source*: string
    filePath*: string

proc parseBoolValue(raw: string, fallback: bool): bool =
  case raw.strip().toLowerAscii()
  of "true", "yes", "1", "on": true
  of "false", "no", "0", "off": false
  else: fallback

proc parseToolList(raw: string): seq[string] =
  var text = raw.strip()
  if text.startsWith("["):
    text = text[1 .. ^1]
  if text.endsWith("]"):
    text = text[0 .. ^2]
  for item in text.split({',', ' '}):
    let clean = unquoteYamlScalar(item)
    if clean.len > 0 and clean notin result:
      result.add(clean)

proc parseProfileMode(raw: string): Option[ProfileMode] =
  case raw.strip().toLowerAscii()
  of "", "inherit": some(pmInherit)
  of "read-only", "readonly", "read_only", "strict", "ask": some(pmReadOnly)
  of "auto", "balanced": some(pmAuto)
  of "yolo", "permissive": some(pmYolo)
  else: none(ProfileMode)

proc parseContextMode*(raw: string): Option[SubagentContext] =
  case raw.strip().toLowerAscii()
  of "", "fresh": some(scFresh)
  of "fork": some(scFork)
  else: none(SubagentContext)

proc parseIsolation*(raw: string): Option[SubagentIsolation] =
  case raw.strip().toLowerAscii()
  of "", "none": some(siNone)
  of "worktree": some(siWorktree)
  else: none(SubagentIsolation)

proc resolveSpawnContext*(profile: AgentProfile, raw: string):
    tuple[value: SubagentContext, error: string] =
  ## An omitted/empty tool argument keeps the profile default; explicit values
  ## override it, and malformed values are reported instead of silently ignored.
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return (profile.context, "")
  let parsed = parseContextMode(trimmed)
  if parsed.isNone:
    return (profile.context, "Invalid context '" & trimmed & "'. Use fresh or fork.")
  (parsed.get, "")

proc resolveSpawnIsolation*(profile: AgentProfile, raw: string):
    tuple[value: SubagentIsolation, error: string] =
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return (profile.isolation, "")
  let parsed = parseIsolation(trimmed)
  if parsed.isNone:
    return (profile.isolation, "Invalid isolation '" & trimmed & "'. Use none or worktree.")
  (parsed.get, "")

proc field(fields: Table[string, string], keys: openArray[string]): string =
  for key in keys:
    if fields.hasKey(key):
      return fields[key].strip()
  ""

proc validateProfileName(name: string): string =
  if name.len == 0:
    return "name is empty"
  if name.len > 64:
    return "name exceeds 64 characters"
  for ch in name:
    if ch notin {'a'..'z', '0'..'9', '-'}:
      return "name must use lowercase letters, digits, and hyphens only"
  if name.startsWith("-") or name.endsWith("-"):
    return "name must not start or end with a hyphen"
  ""

proc schemaSupportError(schema: JsonNode): string =
  let unsupported = unsupportedKeywords(schema)
  if unsupported.len > 0:
    "uses unsupported keyword(s): " & unsupported.join("; ")
  else:
    ""

proc loadOutputSchema(profilePath, raw: string,
                      diagnostics: var seq[string]): tuple[schema: Option[JsonNode], path: string] =
  let value = unquoteYamlScalar(raw).strip()
  if value.len == 0:
    return (none(JsonNode), "")
  if value.startsWith("{"):
    try:
      let schema = parseJson(value)
      let error = schemaSupportError(schema)
      if error.len > 0:
        diagnostics.add("Unsupported inline output_schema in " & profilePath & ": " & error)
        return (none(JsonNode), "")
      return (some(schema), "<inline>")
    except CatchableError as e:
      diagnostics.add("Invalid inline output_schema in " & profilePath & ": " & e.msg)
      return (none(JsonNode), "")
  let resolved = resolvePathFrom(value, parentDir(profilePath))
  if not fileExists(resolved):
    diagnostics.add("output_schema not found for " & profilePath & ": " & value)
    return (none(JsonNode), resolved)
  try:
    let schema = parseFile(resolved)
    let error = schemaSupportError(schema)
    if error.len > 0:
      diagnostics.add("Unsupported output_schema in " & profilePath & ": " & error)
      return (none(JsonNode), resolved)
    (some(schema), resolved)
  except CatchableError as e:
    diagnostics.add("Invalid output_schema in " & profilePath & ": " & e.msg)
    (none(JsonNode), resolved)

proc parseProfileFile(filePath, source: string,
                      diagnostics: var seq[string]): Option[AgentProfile] =
  let raw = try: readFile(filePath)
    except CatchableError as e:
      diagnostics.add("Failed to read agent profile " & filePath & ": " & e.msg)
      return none(AgentProfile)
  let (hasFrontmatter, fields, body) = parseSkillFrontmatter(raw)
  if not hasFrontmatter:
    diagnostics.add("Skipping agent profile without frontmatter: " & filePath)
    return none(AgentProfile)

  let name = extractFilename(filePath).changeFileExt("").toLowerAscii()
  let nameError = validateProfileName(name)
  if nameError.len > 0:
    diagnostics.add("Skipping agent profile " & filePath & ": " & nameError)
    return none(AgentProfile)
  let description = field(fields, ["description"]).strip()
  if description.len == 0:
    diagnostics.add("Skipping agent profile without description: " & filePath)
    return none(AgentProfile)

  let mode = parseProfileMode(field(fields, ["mode", "permission_mode"]))
  if mode.isNone:
    diagnostics.add("Invalid mode in " & filePath & "; using inherit")
  let context = parseContextMode(field(fields, ["context"]))
  if context.isNone:
    diagnostics.add("Invalid context in " & filePath & "; using fresh")
  let isolation = parseIsolation(field(fields, ["isolation"]))
  if isolation.isNone:
    diagnostics.add("Invalid isolation in " & filePath & "; using none")

  let maxTurnsRaw = field(fields, ["max_turns", "maxturns", "max_steps"])
  var maxTurns = SubagentDefaultMaxTurns
  if maxTurnsRaw.len > 0:
    let parsed = try: parseInt(maxTurnsRaw)
      except ValueError: 0
    if parsed > 0:
      maxTurns = min(parsed, SubagentHardMaxTurns)
    else:
      diagnostics.add("Invalid max_turns in " & filePath & "; using " & $SubagentDefaultMaxTurns)

  let thinkingRaw = field(fields, ["thinking", "effort"])
  var thinking = none(ThinkingLevel)
  if thinkingRaw.len > 0:
    case thinkingRaw.toLowerAscii()
    of "off", "none", "minimal", "low", "medium", "high", "xhigh", "max":
      thinking = some(parseThinkingLevel(thinkingRaw))
    else:
      diagnostics.add("Invalid thinking level in " & filePath & "; inheriting")

  let schema = loadOutputSchema(filePath, field(fields, ["output_schema", "outputschema"]), diagnostics)
  some(AgentProfile(
    name: name,
    description: description,
    body: body,
    tools: parseToolList(field(fields, ["tools"])),
    mode: mode.get(pmInherit),
    model: field(fields, ["model"]),
    thinking: thinking,
    maxTurns: maxTurns,
    spawn: parseBoolValue(field(fields, ["spawn"]), false),
    context: context.get(scFresh),
    isolation: isolation.get(siNone),
    background: parseBoolValue(field(fields, ["background"]), false),
    network: parseBoolValue(field(fields, ["network"]), true),
    outputSchema: schema.schema,
    outputSchemaPath: schema.path,
    source: source,
    filePath: normalizedPath(absolutePath(filePath))
  ))

proc scanProfileDir(rootDir, source: string,
                    profiles: var OrderedTable[string, AgentProfile],
                    diagnostics: var seq[string]) =
  if rootDir.len == 0 or not dirExists(rootDir):
    return
  var files: seq[string] = @[]
  try:
    for kind, path in walkDir(rootDir):
      if kind == pcFile and path.toLowerAscii().endsWith(".md"):
        files.add(path)
  except CatchableError as e:
    diagnostics.add("Cannot scan agent profiles in " & rootDir & ": " & e.msg)
    return
  files.sort()
  for path in files:
    let parsed = parseProfileFile(path, source, diagnostics)
    if parsed.isSome:
      profiles[parsed.get.name] = parsed.get

proc generalProfile(): AgentProfile =
  AgentProfile(
    name: "general",
    description: "General-purpose sub-agent with the parent's tools and permissions.",
    body: "Complete the assigned task. Return a concise report with file references and anything you could not verify.",
    mode: pmInherit,
    maxTurns: SubagentDefaultMaxTurns,
    context: scFresh,
    isolation: siNone,
    network: true,
    source: "builtin"
  )

proc exploreProfile(): AgentProfile =
  AgentProfile(
    name: "explore",
    description: "Read-only codebase explorer.",
    body: "You are a read-only explorer. Search the workspace and report findings with file references. Never edit files.",
    tools: @["read", "grep", "find", "ls"],
    mode: pmReadOnly,
    maxTurns: SubagentDefaultMaxTurns,
    context: scFresh,
    isolation: siNone,
    network: false,
    source: "builtin"
  )

proc scoutProfile(): AgentProfile =
  AgentProfile(
    name: "scout",
    description: "Read-only codebase reconnaissance and targeted searches.",
    body: "You are a read-only scout. Locate the relevant files, symbols, and call paths, then report concise findings with file references. Never edit files. If a decision blocks you, use ask_parent.",
    tools: @["read", "grep", "find", "ls"],
    mode: pmReadOnly,
    maxTurns: SubagentDefaultMaxTurns,
    context: scFresh,
    isolation: siNone,
    network: false,
    source: "builtin"
  )

proc reviewerProfile(): AgentProfile =
  AgentProfile(
    name: "reviewer",
    description: "Read-only correctness review of a diff or change.",
    body: "You are a read-only reviewer. Inspect the supplied diff and surrounding code, look for correctness bugs, and quote the lines you rely on. Do not edit files. If a decision blocks you, use ask_parent.",
    tools: @["read", "grep", "find", "ls"],
    mode: pmReadOnly,
    maxTurns: SubagentDefaultMaxTurns,
    context: scFresh,
    isolation: siNone,
    network: false,
    source: "builtin"
  )

proc workerProfile(): AgentProfile =
  AgentProfile(
    name: "worker",
    description: "General-purpose implementation worker with the parent's tools.",
    body: "Implement the assigned change end to end. Run focused checks when available, keep edits scoped, and report changed files, verification, and anything you could not verify. If a decision blocks you, use ask_parent.",
    mode: pmInherit,
    maxTurns: SubagentDefaultMaxTurns,
    context: scFresh,
    isolation: siNone,
    network: true,
    source: "builtin"
  )

proc discoverSubagentProfiles*(agentDir, cwd: string, projectTrusted: bool):
    tuple[profiles: seq[AgentProfile], diagnostics: seq[string]] =
  ## Built-ins, then user profiles, then trusted project profiles (later wins).
  var found = initOrderedTable[string, AgentProfile]()
  found["general"] = generalProfile()
  found["explore"] = exploreProfile()
  found["scout"] = scoutProfile()
  found["reviewer"] = reviewerProfile()
  found["worker"] = workerProfile()
  var diagnostics: seq[string] = @[]
  if agentDir.len > 0:
    scanProfileDir(agentDir / "agents", "user", found, diagnostics)
  if projectTrusted:
    scanProfileDir(cwd / ProjectConfigDirName / "agents", "project", found, diagnostics)
  for profile in found.values:
    result.profiles.add(profile)
  result.diagnostics = diagnostics

proc findProfile*(profiles: seq[AgentProfile], name: string): Option[AgentProfile] =
  let wanted = name.strip().toLowerAscii()
  for profile in profiles:
    if profile.name == wanted:
      return some(profile)
  none(AgentProfile)

proc toolAllowedByProfile*(profile: AgentProfile, tool: string): bool =
  if profile.tools.len == 0:
    return true
  for pattern in profile.tools:
    let p = pattern.strip()
    if p.len == 0:
      continue
    if p == "*" or p == tool:
      return true
    if p.endsWith("*") and tool.startsWith(p[0 ..< p.len - 1]):
      return true

proc effectiveTools*(profile: AgentProfile, parentTools: HashSet[string],
                     readOnly = false): seq[string] =
  ## Parent's active built-ins narrowed by the profile; control/MCP tools are excluded.
  ## Read-only profiles and inherited read-only contexts never receive `write` or `edit`.
  let enforceReadOnly = readOnly or profile.mode == pmReadOnly
  for tool in parentTools:
    if tool notin SubagentBuiltinTools:
      continue
    if enforceReadOnly and tool in ["write", "edit"]:
      continue
    if profile.toolAllowedByProfile(tool):
      result.add(tool)
  result.sort()

proc modeRank(mode: SecurityMode): int =
  case mode
  of smAuto: 2
  of smYolo: 1

proc stricterMode*(a, b: SecurityMode): SecurityMode =
  if modeRank(a) >= modeRank(b): a else: b

proc effectiveSecurityMode*(profile: AgentProfile, parent: SecurityMode): SecurityMode =
  case profile.mode
  of pmInherit: parent
  of pmReadOnly, pmAuto: stricterMode(parent, smAuto)
  of pmYolo: stricterMode(parent, smYolo)

proc effectiveReadOnly*(profile: AgentProfile, parent: SecurityMode,
                        parentReadOnly = false): bool =
  ## Read-only profiles and read-only parent contexts restrict the worker to
  ## read-only workspace tools and sandbox.
  profile.mode == pmReadOnly or parentReadOnly

proc effectiveMaxTurns*(profile: AgentProfile, parentRemaining: int): int =
  let wanted = if profile.maxTurns > 0: profile.maxTurns else: SubagentDefaultMaxTurns
  let bounded = min(wanted, SubagentHardMaxTurns)
  max(1, min(parentRemaining, bounded))

proc profileToJson*(profile: AgentProfile): JsonNode =
  %*{
    "name": profile.name,
    "description": profile.description,
    "tools": profile.tools,
    "mode": $profile.mode,
    "model": profile.model,
    "maxTurns": profile.maxTurns,
    "spawn": profile.spawn,
    "context": $profile.context,
    "isolation": $profile.isolation,
    "background": profile.background,
    "network": profile.network,
    "source": profile.source,
    "filePath": profile.filePath
  }
