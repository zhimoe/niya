# Unit tests for sub-agent profiles and permission narrowing.

import std/[json, options, os, osproc, sequtils, sets, strutils, unittest]
import ../src/niya/[types, trust, subagent_profiles, jsonschema, worktree, sandbox, subagents]

proc profileMarkdown(body: string, extra = ""): string =
  "---\ndescription: Reviews code\ntools: [read, grep, bash]\nmode: read-only\n" &
  "model: deepseek/deepseek-reasoner\nthinking: low\nmax_turns: 12\n" &
  "context: fork\nisolation: worktree\nbackground: true\nnetwork: false\n" &
  extra & "---\n" & body & "\n"

suite "Sub-agent profiles":
  test "built-in profiles are always available":
    let found = discoverSubagentProfiles(getTempDir() / "missing-agent-dir", getTempDir(), false)
    check findProfile(found.profiles, "general").isSome
    let explore = findProfile(found.profiles, "explore").get()
    check explore.mode == pmReadOnly
    check explore.tools == @["read", "grep", "find", "ls"]

  test "built-in role profiles are available and read-only roles stay narrow":
    let found = discoverSubagentProfiles(getTempDir() / "missing-agent-dir", getTempDir(), false)
    let scout = findProfile(found.profiles, "scout").get()
    check scout.mode == pmReadOnly
    check scout.tools == @["read", "grep", "find", "ls"]
    check not scout.network
    let reviewer = findProfile(found.profiles, "reviewer").get()
    check reviewer.mode == pmReadOnly
    check reviewer.tools == @["read", "grep", "find", "ls"]
    check not reviewer.network
    let worker = findProfile(found.profiles, "worker").get()
    check worker.mode == pmInherit
    check worker.tools.len == 0
    check worker.network

  test "spawn context and isolation use profile defaults unless overridden":
    let profile = AgentProfile(name: "p", context: scFork, isolation: siWorktree)
    check resolveSpawnContext(profile, "").value == scFork
    check resolveSpawnContext(profile, "").error.len == 0
    check resolveSpawnContext(profile, "fresh").value == scFresh
    check resolveSpawnContext(profile, "bogus").error.len > 0
    check resolveSpawnIsolation(profile, "").value == siWorktree
    check resolveSpawnIsolation(profile, "").error.len == 0
    check resolveSpawnIsolation(profile, "none").value == siNone
    check resolveSpawnIsolation(profile, "bogus").error.len > 0

  test "subagent tools expose batch spawn, steer mode, get_agent, and answer_agent":
    let tools = subagentTools()
    let spawnTool = tools.filterIt(it.name == "spawn_agent")[0]
    check spawnTool.parameters["properties"].hasKey("tasks")
    check not spawnTool.parameters.hasKey("required")
    let sendTool = tools.filterIt(it.name == "send_agent")[0]
    var modes: seq[string] = @[]
    for item in sendTool.parameters["properties"]["mode"]["enum"].items:
      modes.add(item.getStr())
    check "steer" in modes
    check "followup" in modes
    let getToolMatches = tools.filterIt(it.name == "get_agent")
    require getToolMatches.len == 1
    check getToolMatches[0].parameters["required"] == %*["id"]
    let answerTool = tools.filterIt(it.name == "answer_agent")[0]
    check answerTool.parameters["required"] == %*["to", "text"]

  test "user profile fields parse and output schema loads":
    let root = getTempDir() / ("niya_profiles_" & $nowUnixMs())
    let agentDir = root / "agent"
    let profileDir = agentDir / "agents"
    createDir(profileDir)
    defer: removeDir(root)
    writeFile(profileDir / "schema.json", """{"type":"object","required":["findings"]}""")
    writeFile(profileDir / "reviewer.md", profileMarkdown("You review.",
      "output_schema: schema.json\n"))
    let found = discoverSubagentProfiles(agentDir, root / "ws", false)
    let profile = findProfile(found.profiles, "reviewer").get()
    check profile.description == "Reviews code"
    check profile.tools == @["read", "grep", "bash"]
    check profile.mode == pmReadOnly
    check profile.model == "deepseek/deepseek-reasoner"
    check profile.thinking == some(tlLow)
    check profile.maxTurns == 12
    check profile.context == scFork
    check profile.isolation == siWorktree
    check profile.background
    check not profile.network
    check profile.source == "user"
    check profile.outputSchema.isSome
    check profile.outputSchema.get()["required"].kind == JArray

  test "invalid profile schemas block the whole batch before preparation":
    let root = getTempDir() / ("niya_invalid_schema_" & $nowUnixMs())
    let profiles = root / "agents"
    createDir(profiles)
    defer: removeDir(root)
    writeFile(profiles / "array.json", "[]")
    for raw in ["", "missing.json", "array.json", "{bad", """{"not":{"type":"string"}}"""]:
      writeFile(profiles / "reviewer.md", profileMarkdown("Review", "output_schema: " & raw & "\n"))
      let found = discoverSubagentProfiles(root, root / "ws", false)
      let reviewer = findProfile(found.profiles, "reviewer").get()
      require reviewer.invalidOutputSchema
      check found.diagnostics.len > 0
      let manager: SubagentManager = nil
      let response = manager.spawnFromArgs(found.profiles, %*{"tasks":[
        {"task":"first"}, {"task":"second","agent":"reviewer","output_schema":{}}]},
        proc(profile: AgentProfile, contextMode: SubagentContext, schema: JsonNode): SubagentRequest =
          raise newException(ValueError, "unexpected preparation"))
      check response.isError
      check "output_schema" in collectText(response.content)

  test "spawn is opt-in per profile":
    check not findProfile(discoverSubagentProfiles("", getTempDir(), false).profiles,
      "general").get().spawn
    let root = getTempDir() / ("niya_profiles_spawn_" & $nowUnixMs())
    let profileDir = root / "agent" / "agents"
    createDir(profileDir)
    defer: removeDir(root)
    writeFile(profileDir / "orchestrator.md", profileMarkdown("Orchestrate.",
      "spawn: true\n"))
    let found = discoverSubagentProfiles(root / "agent", root / "ws", false)
    check findProfile(found.profiles, "orchestrator").get().spawn
    check not findProfile(found.profiles, "explore").get().spawn

  test "invalid profiles are reported instead of silently ignored":
    let root = getTempDir() / ("niya_profiles_bad_" & $nowUnixMs())
    let profileDir = root / "agent" / "agents"
    createDir(profileDir)
    defer: removeDir(root)
    writeFile(profileDir / "broken.md", "---\ntools: [read]\n---\nbody\n")
    let found = discoverSubagentProfiles(root / "agent", root / "ws", false)
    check findProfile(found.profiles, "broken").isNone
    check found.diagnostics.len == 1
    check "description" in found.diagnostics[0]

  test "project profiles require trust and override user profiles":
    let root = getTempDir() / ("niya_profiles_project_" & $nowUnixMs())
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir / "agents")
    createDir(ws / ".niya" / "agents")
    defer: removeDir(root)
    writeFile(agentDir / "agents" / "same.md", profileMarkdown("user body"))
    writeFile(ws / ".niya" / "agents" / "same.md", profileMarkdown("project body"))
    let untrusted = discoverSubagentProfiles(agentDir, ws, false)
    check findProfile(untrusted.profiles, "same").get().body == "user body"
    check hasProtectedProjectResources(ws)
    let trusted = discoverSubagentProfiles(agentDir, ws, true)
    check findProfile(trusted.profiles, "same").get().body == "project body"
    check findProfile(trusted.profiles, "same").get().source == "project"

  test "profile tools narrow the parent and support globs":
    let parent = toHashSet(["read", "grep", "find", "ls", "bash", "write",
      "mcp__github__list_issues", "spawn_agent"])
    var profile = AgentProfile(name: "review", tools: @["read", "mcp__github__*"])
    check effectiveTools(profile, parent) == @["read"]
    check toolAllowedByProfile(profile, "mcp__github__list_issues")
    profile.tools = @[]
    check "write" in effectiveTools(profile, parent)
    check "spawn_agent" notin effectiveTools(profile, parent)
    check toolAllowedByProfile(profile, "anything")

  test "effective mode only narrows and read-only profiles stay read-only":
    let yolo = AgentProfile(name: "y", mode: pmYolo)
    check effectiveSecurityMode(yolo, smAuto) == smAuto
    check not effectiveReadOnly(yolo, smAuto)
    let autoP = AgentProfile(name: "a", mode: pmAuto)
    check effectiveSecurityMode(autoP, smYolo) == smAuto
    let readOnly = AgentProfile(name: "r", mode: pmReadOnly)
    check effectiveSecurityMode(readOnly, smYolo) == smAuto
    check effectiveReadOnly(readOnly, smYolo)
    let inherit = AgentProfile(name: "i", mode: pmInherit)
    check effectiveSecurityMode(inherit, smAuto) == smAuto
    check not effectiveReadOnly(inherit, smAuto)
    # Nested spawns from a read-only parent must remain read-only and strip write/edit.
    let parentAll = toHashSet(["read", "grep", "find", "ls", "bash", "write", "edit"])
    check effectiveReadOnly(inherit, smYolo, parentReadOnly = true)
    check effectiveReadOnly(yolo, smYolo, parentReadOnly = true)
    check "write" notin effectiveTools(readOnly, parentAll)
    check "edit" notin effectiveTools(readOnly, parentAll)
    check "write" notin effectiveTools(inherit, parentAll, readOnly = true)
    check "edit" notin effectiveTools(inherit, parentAll, readOnly = true)

    # Legacy `mode: strict` and `mode: ask` profiles migrate to read-only rather than pmInherit.
    let legacyRoot = getTempDir() / ("niya_legacy_modes_" & $nowUnixMs())
    let legacyAgent = legacyRoot / "agent"
    let legacyWs = legacyRoot / "ws"
    createDir(legacyAgent / "agents")
    createDir(legacyWs)
    defer: removeDir(legacyRoot)
    writeFile(legacyAgent / "agents" / "strict-audit.md",
      "---\nname: strict-audit\ndescription: Legacy strict\nmode: strict\n---\nAudit only.")
    writeFile(legacyAgent / "agents" / "ask-audit.md",
      "---\nname: ask-audit\ndescription: Legacy ask\nmode: ask\n---\nAsk only.")
    let legacyDisc = discoverSubagentProfiles(legacyAgent, legacyWs, projectTrusted = false)
    let strictP = findProfile(legacyDisc.profiles, "strict-audit")
    let askP = findProfile(legacyDisc.profiles, "ask-audit")
    check strictP.isSome and strictP.get.mode == pmReadOnly
    check askP.isSome and askP.get.mode == pmReadOnly
    check effectiveReadOnly(strictP.get, smYolo)
    check effectiveReadOnly(askP.get, smYolo)

  test "max turns are bounded by the parent and the hard cap":
    let profile = AgentProfile(name: "p", maxTurns: 40)
    check effectiveMaxTurns(profile, 100) == 40
    check effectiveMaxTurns(profile, 3) == 3
    check effectiveMaxTurns(profile, 0) == 1
    var huge = AgentProfile(name: "h", maxTurns: 1000)
    check effectiveMaxTurns(huge, 1000) == SubagentHardMaxTurns
    huge.maxTurns = 0
    check effectiveMaxTurns(huge, 100) == SubagentDefaultMaxTurns

suite "Structured reports":
  test "JSON Schema subset validates required fields, types, enums, and additional properties":
    let schema = parseJson("""
      {"type":"object","required":["findings","risk"],
       "properties":{
         "findings":{"type":"array","items":{"type":"string"}},
         "risk":{"type":"string","enum":["low","medium","high"]},
         "count":{"type":"integer","minimum":0}},
       "additionalProperties":false}
    """)
    let good = parseJson("""{"findings":["a","b"],"risk":"low","count":2}""")
    check validate(schema, good).len == 0 and isValid(schema, good)
    let missing = parseJson("""{"findings":["a"]}""")
    check validate(schema, missing).len == 1
    let badType = parseJson("""{"findings":"a","risk":"urgent","extra":true}""")
    let errors = validate(schema, badType)
    check errors.len >= 3
    check errors.anyIt("findings" in it)
    check errors.anyIt("risk" in it)
    check errors.anyIt("extra" in it)

  test "const is enforced and unsupported keywords are reported":
    let constSchema = parseJson("""{"type":"string","const":"ok"}""")
    check isValid(constSchema, %"ok")
    check not isValid(constSchema, %"wrong")
    check unsupportedKeywords(constSchema).len == 0
    let unsupported = parseJson("""
      {"type":"object","properties":{"name":{"type":"string","pattern":"^[a-z]+$"}}}
    """)
    let issues = unsupportedKeywords(unsupported)
    check issues.len == 1
    check "unsupported keyword 'pattern'" in issues[0]
    check "$.properties.name" in issues[0]

    # Unknown keywords, draft-07 leftovers, and malformed constraints must not
    # silently weaken validation.
    let typo = parseJson("""{"type":"object","requird":["name"]}""")
    check unsupportedKeywords(typo).anyIt("unknown keyword 'requird'" in it)
    let dependencies = parseJson("""{"type":"object","dependencies":{"a":["b"]}}""")
    check unsupportedKeywords(dependencies).anyIt("unsupported keyword 'dependencies'" in it)
    let malformed = parseJson("""
      {"type":"array","minItems":-1,"items":{"type":"string","required":"name"}}
    """)
    let malformedIssues = unsupportedKeywords(malformed)
    check malformedIssues.anyIt("minItems" in it and "non-negative integer" in it)
    check malformedIssues.anyIt("required" in it and "array of property names" in it)
    let nestedDefs = parseJson("""
      {"$defs":{"item":{"type":"string","format":"email"}},"type":"string"}
    """)
    check unsupportedKeywords(nestedDefs).anyIt("format" in it and ".$defs.item" in it)
    let emptyAllOf = parseJson("""{"allOf":[]}""")
    check unsupportedKeywords(emptyAllOf).anyIt("at least one schema" in it)
    check unsupportedKeywords(parseJson("""{"type":[]}""")).anyIt("at least one type" in it)
    check unsupportedKeywords(parseJson("""{"type":["string","string"]}""")).anyIt("duplicate type" in it)
    check unsupportedKeywords(parseJson("""{"enum":[]}""")).anyIt("at least one value" in it)
    check unsupportedKeywords(parseJson("""{"type":"array","items":[]}""")).anyIt("at least one schema" in it)
    let boolItems = parseJson("""{"type":"array","items":false}""")
    check unsupportedKeywords(boolItems).len == 0
    check isValid(boolItems, parseJson("[]"))
    check not isValid(boolItems, parseJson("[1]"))
    let annotated = parseJson("""
      {"$schema":"https://json-schema.org/draft/2020-12/schema","title":"Result",
       "description":"report","default":{},"examples":[{}],"x-owner":"team",
       "type":"object","properties":{"name":{"type":"string","minLength":1}},
       "required":["name"],"additionalProperties":false}
    """)
    check unsupportedKeywords(annotated).len == 0

  test "anyOf and fenced JSON extraction":
    let schema = parseJson("""{"anyOf":[{"type":"string"},{"type":"integer"}]}""")
    check isValid(schema, %"ok")
    check isValid(schema, %3)
    check not isValid(schema, %true)
    let fenced = extractJson("```json\n{\"findings\":[]}\n```")
    check fenced.value.isSome
    check fenced.value.get()["findings"].kind == JArray
    check extractJson("not json").value.isNone

suite "Worktree isolation":
  test "create, summarize, keep changed, and remove unchanged worktrees":
    if findExe("git").len == 0:
      skip()
    else:
      let root = getTempDir() / ("niya_worktree_" & $nowUnixMs())
      let repo = root / "repo"
      let agentDir = root / "agent"
      createDir(repo)
      createDir(agentDir)
      defer: removeDir(root)
      let init = execCmdEx(quoteShellCommand([findExe("git"), "-C", repo, "init", "-q"]))
      check init.exitCode == 0
      writeFile(repo / "file.txt", "base\n")
      discard execCmdEx(quoteShellCommand([findExe("git"), "-C", repo, "add", "file.txt"]))
      let nullDevice = when defined(windows): "NUL" else: "/dev/null"
      let commit = execCmdEx(quoteShellCommand([findExe("git"), "-C", repo,
        "-c", "user.name=Niya Test", "-c", "user.email=niya@example.invalid",
        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=" & nullDevice,
        "commit", "-qm", "base"]))
      check commit.exitCode == 0

      let changed = createWorktree(repo, agentDir, "session-1", "agent-1")
      check changed.ok
      check dirExists(changed.path)
      writeFile(changed.path / "file.txt", "changed\n")
      let summary = summarizeWorktree(changed.path, changed.baseCommit)
      check summary.changed
      check summary.diffStat.len > 0
      let kept = finalizeWorktree(repo, changed)
      check kept.changed
      check not kept.removed
      check dirExists(changed.path)

      let unchanged = createWorktree(repo, agentDir, "session-1", "agent-2")
      check unchanged.ok
      let removed = finalizeWorktree(repo, unchanged)
      check not removed.changed
      check removed.removed
      check not dirExists(unchanged.path)

      # Committed-only changes (clean working tree) must be treated as changed and preserved.
      let committed = createWorktree(repo, agentDir, "session-1", "agent-3")
      check committed.ok
      writeFile(committed.path / "committed.txt", "done\n")
      discard execCmdEx(quoteShellCommand([findExe("git"), "-C", committed.path, "add", "committed.txt"]))
      let subCommit = execCmdEx(quoteShellCommand([findExe("git"), "-C", committed.path,
        "-c", "user.name=Niya Test", "-c", "user.email=niya@example.invalid",
        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=" & nullDevice,
        "commit", "-qm", "subagent work"]))
      check subCommit.exitCode == 0
      let keptCommit = finalizeWorktree(repo, committed, keepIfChanged = true)
      check keptCommit.changed
      check keptCommit.commits.len == 1
      check not keptCommit.removed
      check dirExists(committed.path)

      # keepIfChanged = false must remove even changed worktrees.
      let forcedRemove = finalizeWorktree(repo, committed, keepIfChanged = false)
      check forcedRemove.removed
      check not dirExists(committed.path)

      # Worktree path must live outside agentDir so sandboxed worktree subagents do not collide with agentDir protection.
      let sandboxedWt = createWorktree(repo, agentDir, "session-sb", "agent-sb")
      check sandboxedWt.ok
      defer: discard finalizeWorktree(repo, sandboxedWt, keepIfChanged = false)
      check not isPathWithinDir(agentDir, sandboxedWt.path)
      when defined(macosx):
        let sbPolicy = newSecurityPolicy(sandboxedWt.path, agentDir, smAuto)
        sbPolicy.configureSandbox(sandboxWorkspaceWrite)
        defer: sbPolicy.closeSandbox()
        check sbPolicy.sandboxMode == sandboxWorkspaceWrite

  test "merge and discard close the worktree review loop":
    if findExe("git").len == 0:
      skip()
    else:
      let root = getTempDir() / ("niya_worktree_merge_" & $nowUnixMs())
      let repo = root / "repo"
      let agentDir = root / "agent"
      let nullDevice = when defined(windows): "NUL" else: "/dev/null"
      createDir(repo)
      createDir(agentDir)
      defer: removeDir(root)
      template git(args: varargs[string]): tuple[output: string, exitCode: int] =
        execCmdEx(quoteShellCommand(@[findExe("git"), "-C", repo] & @args))
      check git("init", "-q").exitCode == 0
      check git("config", "user.name", "Niya Test").exitCode == 0
      check git("config", "user.email", "niya@example.invalid").exitCode == 0
      check git("config", "commit.gpgsign", "false").exitCode == 0
      check git("config", "core.hooksPath", nullDevice).exitCode == 0
      writeFile(repo / "file.txt", "base\n")
      check git("add", "file.txt").exitCode == 0
      check git("commit", "-qm", "base").exitCode == 0

      # Make checkout bytes deterministic regardless of the runner’s Git defaults.
      check git("config", "core.autocrlf", "false").exitCode == 0
      # A clean, committed worktree merges into the parent and is removed.
      let mergedWt = createWorktree(repo, agentDir, "session-m", "agent-m")
      check mergedWt.ok
      writeFile(mergedWt.path / "merged.txt", "from subagent\n")
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", mergedWt.path,
        "add", "merged.txt"])).exitCode == 0
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", mergedWt.path,
        "commit", "-qm", "subagent work"])).exitCode == 0
      let merged = mergeWorktree(repo, mergedWt)
      check merged.merged
      check merged.removed
      check merged.error.len == 0
      check fileExists(repo / "merged.txt")
      check readFile(repo / "merged.txt") == "from subagent\n"
      check not dirExists(mergedWt.path)
      check git("show-ref", "--verify", "--quiet", "refs/heads/" & mergedWt.branch).exitCode != 0

      # A dirty parent must block the merge without touching the worktree.
      let dirtyWt = createWorktree(repo, agentDir, "session-m", "agent-dirty")
      check dirtyWt.ok
      writeFile(dirtyWt.path / "dirty.txt", "work\n")
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", dirtyWt.path,
        "add", "dirty.txt"])).exitCode == 0
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", dirtyWt.path,
        "commit", "-qm", "dirty work"])).exitCode == 0
      writeFile(repo / "uncommitted.txt", "parent edit\n")
      let dirty = mergeWorktree(repo, dirtyWt)
      check not dirty.merged
      check "parent working tree has uncommitted changes" in dirty.error
      check dirExists(dirtyWt.path)
      check not fileExists(repo / "dirty.txt")
      removeFile(repo / "uncommitted.txt")

      # Uncommitted worktree changes are not part of the branch and must be refused.
      writeFile(dirtyWt.path / "dirty.txt", "uncommitted\n")
      let uncommitted = mergeWorktree(repo, dirtyWt)
      check not uncommitted.merged
      check "worktree has uncommitted changes" in uncommitted.error
      check dirExists(dirtyWt.path)
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", dirtyWt.path,
        "checkout", "--", "dirty.txt"])).exitCode == 0

      # Discard removes the worktree and branch without merging.
      let discardWt = createWorktree(repo, agentDir, "session-m", "agent-discard")
      check discardWt.ok
      writeFile(discardWt.path / "discard.txt", "throw away\n")
      let discarded = discardWorktree(repo, discardWt)
      check discarded.removed
      check discarded.error.len == 0
      check not dirExists(discardWt.path)
      check not fileExists(repo / "discard.txt")
      check git("show-ref", "--verify", "--quiet", "refs/heads/" & discardWt.branch).exitCode != 0

      # Clean up the remaining dirty worktree.
      defer: discard discardWorktree(repo, dirtyWt)

      # Switching branches or detaching HEAD inside a worktree must be refused without data loss.
      let switchedWt = createWorktree(repo, agentDir, "session-m", "agent-switched")
      check switchedWt.ok
      defer: discard discardWorktree(repo, switchedWt)
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", switchedWt.path,
        "checkout", "--detach", "-q"])).exitCode == 0
      writeFile(switchedWt.path / "detached.txt", "do not lose\n")
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", switchedWt.path,
        "add", "detached.txt"])).exitCode == 0
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", switchedWt.path,
        "commit", "-qm", "detached commit"])).exitCode == 0
      let detachedMerge = mergeWorktree(repo, switchedWt)
      check not detachedMerge.merged
      check not detachedMerge.removed
      check "no longer on branch" in detachedMerge.error
      check dirExists(switchedWt.path)
      check fileExists(switchedWt.path / "detached.txt")

      # Merging into a parent repo on detached HEAD must be refused.
      let parentDetachedWt = createWorktree(repo, agentDir, "session-m", "agent-parent-det")
      check parentDetachedWt.ok
      defer: discard discardWorktree(repo, parentDetachedWt)
      writeFile(parentDetachedWt.path / "pd.txt", "ok\n")
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", parentDetachedWt.path,
        "add", "pd.txt"])).exitCode == 0
      check execCmdEx(quoteShellCommand([findExe("git"), "-C", parentDetachedWt.path,
        "commit", "-qm", "pd work"])).exitCode == 0
      let origBranch = git("symbolic-ref", "--short", "HEAD").output.strip()
      check git("checkout", "--detach", "-q").exitCode == 0
      let pdMerge = mergeWorktree(repo, parentDetachedWt)
      check not pdMerge.merged
      check "detached HEAD" in pdMerge.error
      check dirExists(parentDetachedWt.path)
      check git("checkout", "-q", origBranch).exitCode == 0

      # beforeRemove callback runs after merge succeeds and before directory deletion.
      var beforeRemoveCalled = false
      var existedInCallback = false
      let cbMerged = mergeWorktree(repo, parentDetachedWt, beforeRemove = proc() =
        beforeRemoveCalled = true
        existedInCallback = dirExists(parentDetachedWt.path))
      check cbMerged.merged
      check cbMerged.removed
      check beforeRemoveCalled
      check existedInCallback
      check not dirExists(parentDetachedWt.path)

      # Discarding a worktree whose directory was already deleted succeeds cleanly with no stale error.
      let missingWt = createWorktree(repo, agentDir, "session-m", "agent-missing")
      check missingWt.ok
      removeDir(missingWt.path)
      let discardedMissing = discardWorktree(repo, missingWt)
      check discardedMissing.removed
      check discardedMissing.error.len == 0
      check git("show-ref", "--verify", "--quiet", "refs/heads/" & missingWt.branch).exitCode != 0
