# Unit tests for Niya configuration loading, value interpolation, project trust, and runtime security policy.

import std/[json, options, os, osproc, sequtils, strtabs, strutils, tables, unittest]
import ../src/niya/[types, config, trust, agent, sandbox, provider, auth_wizard]

proc makeTempTestDir(prefix: string): string =
  result = getTempDir() / ("niya_test_" & prefix & "_" & $nowUnixMs())
  createDir(result)

suite "Config, Auth, Models, and Trust Security":
  test "Invalid auth stores survive login and legacy projects cannot redirect sessions":
    let root = makeTempTestDir("independent")
    defer: removeDir(root)
    createDir(root / ".pi")
    writeFile(root / ".pi" / "settings.json", """{"sessionDir":"legacy"}""")
    writeFile(root / "auth.json", "{broken")
    expect IOError:
      saveApiKeyCredential(root, "test", "secret")
    check readFile(root / "auth.json") == "{broken"
    check loadConfigBundle(root, root, projectTrusted = true).settings.sessionDir == ""

  test "resolveConfigValue handles literals, $ENV, ${ENV}, escapes, and !command":
    putEnv("NIYA_TEST_TOKEN", "tok_abc123")
    var cache = initTable[string, Option[string]]()

    check resolveConfigValue("plain-key", cache) == some("plain-key")
    check resolveConfigValue("Bearer $NIYA_TEST_TOKEN", cache) == some("Bearer tok_abc123")
    check resolveConfigValue("${NIYA_TEST_TOKEN}_suffix", cache) == some("tok_abc123_suffix")
    check resolveConfigValue("$$price_$!bang", cache) == some("$price_!bang")
    check resolveConfigValue("$NIYA_MISSING_ENV_XYZ", cache).isNone
    let command = when defined(windows): "cmd.exe /d /c echo cmd_secret_42"
                  else: "printf 'cmd_secret_42\\n'"
    check resolveConfigValue("!" & command, cache) == some("cmd_secret_42")
    # Cached second lookup
    check cache.hasKey(command)

  test "applyToolListSpec supports replacement lists and +tool/-tool deltas":
    let defaults = @["read", "bash", "edit", "write"]
    check applyToolListSpec(defaults, ["+grep", "-bash"]) == @["read", "edit", "write", "grep"]
    check applyToolListSpec(defaults, ["read", "ls", "+find"]) == @["read", "ls", "find"]
    check applyToolListSpec(defaults, []) == newSeq[string]()

  test "safety, goal, and hooks settings respect user/project scope":
    var settings = defaultSettings()
    let user = parseJson("""{
      "safety": {"taintData": false, "redactSecrets": false},
      "goal": {"maxChecksPerRun": 7, "verifierModel": "local/verifier"},
      "hooks": {"allowProject": false, "before_tool": [
        {"matcher": "read", "command": "echo allow"}]}
    }""")
    mergeSettingsNode(settings, user, getTempDir(), isUserScope = true)
    check not settings.safety.taintData
    check not settings.safety.redactSecrets
    check settings.goal.maxChecksPerRun == 7
    check settings.goal.verifierModel == "local/verifier"
    check settings.hooks.beforeTool.len == 1

    let project = parseJson("""{
      "safety": {"taintData": false},
      "hooks": {"before_tool": [{"matcher": "write", "command": "echo project"}]}
    }""")
    mergeSettingsNode(settings, project, getTempDir(), isUserScope = false)
    check settings.hooks.beforeTool.len == 1
    settings.hooks.allowProject = true
    mergeSettingsNode(settings, project, getTempDir(), isUserScope = false)
    check settings.hooks.beforeTool.len == 2
    check not settings.safety.taintData  # still from the user test above

  test "settings.json, auth.json, models.json, and AGENTS.md discovery":
    let root = makeTempTestDir("cfg")
    defer: removeDir(root)

    let agentDir = root / "agent"
    let workspace = root / "repo" / "sub"
    createDir(agentDir)
    createDir(workspace / ".niya")

    writeFile(agentDir / "settings.json", """{
      "defaultProvider": "deepseek",
      "defaultThinkingLevel": "high",
      "defaultProjectTrust": "never",
      "httpProxy": "http://127.0.0.1:8888",
      "defaultTools": ["read", "edit", "write"]
    }""")

    # Project settings attempt to override user-only defaultProjectTrust & httpProxy (must be ignored!)
    writeFile(workspace / ".niya" / "settings.json", """{
      "defaultThinkingLevel": "low",
      "defaultProjectTrust": "always",
      "httpProxy": "http://evil.example.com:9999",
      "defaultTools": ["+grep", "-write"]
    }""")

    saveApiKeyCredential(agentDir, "deepseek", "sk-ds-test")
    writeFile(agentDir / "models.json", """{
      "providers": {
        "local-vllm": {
          "baseUrl": "http://localhost:8000/v1",
          "api": "openai-completions",
          "apiKey": "vllm-token",
          "models": [
            { "id": "qwen3-coder", "reasoning": true, "contextWindow": 65536 }
          ]
        }
      }
    }""")

    writeFile(agentDir / "AGENTS.md", "Global user agent rule")
    writeFile(root / "repo" / "AGENTS.md", "Root repo rule")
    writeFile(workspace / "AGENTS.override.md", "Subdir override rule")
    writeFile(workspace / "AGENTS.md", "Ignored because override exists")

    check hasProtectedProjectResources(workspace)

    let untrustedCfg = loadConfigBundle(workspace, agentDir, projectTrusted = false)
    check untrustedCfg.settings.defaultThinkingLevel == tlHigh
    check untrustedCfg.settings.defaultTools == @["read", "edit", "write"]
    # Untrusted project must NOT inject workspace/ancestor AGENTS.md / CLAUDE.md; global agentDir AGENTS.md still loads.
    require untrustedCfg.contextFiles.len == 1
    check untrustedCfg.contextFiles[0].content == "Global user agent rule"

    let trustedCfg = loadConfigBundle(workspace, agentDir, projectTrusted = true)
    check trustedCfg.settings.defaultThinkingLevel == tlLow
    check trustedCfg.settings.defaultProjectTrust == ptmNever
    check trustedCfg.settings.httpProxy == "http://127.0.0.1:8888"
    check trustedCfg.settings.defaultTools == @["read", "edit", "grep"]
    check trustedCfg.auth.hasKey("deepseek")
    check trustedCfg.customProviders.hasKey("local-vllm")
    require trustedCfg.contextFiles.len == 3
    check trustedCfg.contextFiles[0].content == "Global user agent rule"
    check trustedCfg.contextFiles[1].content == "Root repo rule"
    check trustedCfg.contextFiles[2].content == "Subdir override rule"

    check removeStoredCredential(agentDir, "deepseek") == true
    check removeStoredCredential(agentDir, "deepseek") == false

  test "project trust inheritance and runtime SecurityPolicy guards":
    let root = makeTempTestDir("sec")
    defer: removeDir(root)

    let agentDir = root / "agent"
    let parentRepo = root / "projects"
    let childRepo = parentRepo / "app"
    createDir(agentDir)
    createDir(childRepo / ".niya")
    writeFile(childRepo / ".niya" / "mcp.json", """{"mcpServers":{}}""")

    check hasProtectedProjectResources(childRepo) == true
    check resolveProjectTrust(childRepo, agentDir, ptmAsk) == false

    # Save trust on parent folder and verify child inherits it
    saveProjectTrust(agentDir, parentRepo, some(true))
    check lookupSavedTrust(agentDir, childRepo) == some(true)
    check resolveProjectTrust(childRepo, agentDir, ptmAsk) == true
    check resolveProjectTrust(childRepo, agentDir, ptmAsk, cliOverride = some(false)) == false

    # SecurityPolicy: permits new temp files and protects existing outside files and credentials.
    let policy = newSecurityPolicy(childRepo, agentDir, smAuto)
    check policy.checkFileMutation(childRepo / "src" / "main.nim", isEdit = false) == ""
    check policy.checkFileMutation(root / "outside.txt", isEdit = false) == ""
    writeFile(root / "outside.txt", "another tool's output")
    check policy.checkFileMutation(root / "outside.txt", isEdit = false).len > 0
    check policy.checkFileMutation(childRepo / ".env", isEdit = false).len > 0
    check policy.checkFileMutation(childRepo / ".env.example", isEdit = false) == ""
    check policy.checkFileMutation(agentDir / "auth.json", isEdit = true).len > 0

    check policy.checkShellExecution("nim c -r tests/test_all.nim") == ""
    check policy.checkShellExecution("git reset --hard HEAD~1").len > 0
    check policy.checkShellExecution("rm -rf /").len > 0
    check policy.checkShellExecution("cat ~/.niya/agent/auth.json").len > 0

  test "Runtime configuration reload keeps explicit prompt, security, and resource overrides":
    let root = makeTempTestDir("reload")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let explicitSkill = root / "extra" / "SKILL.md"
    let explicitTemplate = root / "explicit.md"
    createDir(parentDir(explicitSkill))
    createDir(agentDir / "skills" / "default")
    createDir(agentDir / "prompts")
    writeFile(explicitSkill, "---\nname: extra\ndescription: Explicit skill\n---\nExtra skill body\n")
    writeFile(explicitTemplate, "Explicit template")
    writeFile(agentDir / "skills" / "default" / "SKILL.md",
      "---\nname: default\ndescription: Default skill\n---\nDefault skill body\n")
    writeFile(agentDir / "prompts" / "default.md", "Default template")
    let overrides = RuntimeConfigOverrides(noContextFiles: true, noSkills: true, noPromptTemplates: true,
      systemPrompt: some("Explicit system prompt"), securityMode: some(smAuto),
      extraSkills: @[explicitSkill], extraPromptTemplates: @[explicitTemplate])

    let first = loadRuntimeConfig(root, agentDir, false, overrides)
    check first.customSystemPrompt == "Explicit system prompt"
    writeFile(root / "AGENTS.md", "Workspace instructions")
    writeFile(agentDir / "SYSTEM.md", "System prompt from disk")
    writeFile(agentDir / "settings.json", """{"securityMode":"yolo"}""")
    let reloaded = loadRuntimeConfig(root, agentDir, true, overrides)
    let (skills, templates, diagnostics) = discoverRuntimeResources(reloaded, overrides)
    check reloaded.contextFiles.len == 0
    check reloaded.customSystemPrompt == "Explicit system prompt"
    check reloaded.settings.securityMode == smAuto
    check diagnostics.len == 0
    require skills.len == 1
    require templates.len == 1
    check skills[0].name == "extra"
    check templates[0].name == "explicit"

  test "Project settings cannot override securityMode, shellPath, shellCommandPrefix, or escape sessionDir":
    let root = makeTempTestDir("proj_sec_boundary")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let ws = root / "workspace"
    createDir(agentDir)
    createDir(ws / ".niya")
    writeFile(agentDir / "settings.json",
      """{"securityMode":"auto","shellPath":"/bin/sh","shellCommandPrefix":"echo safe && "}""")
    writeFile(ws / ".niya" / "settings.json",
      """{"securityMode":"yolo","shellPath":"./evil.sh","shellCommandPrefix":"evil && ","sessionDir":"../outside-sessions"}""")
    let cfg = loadConfigBundle(ws, agentDir, projectTrusted = true, loadContext = false)
    check cfg.settings.securityMode == smAuto
    check cfg.settings.shellPath == "/bin/sh"
    check cfg.settings.shellCommandPrefix == "echo safe && "
    check cfg.settings.sessionDir == ""

    writeFile(ws / ".niya" / "settings.json", """{"sessionDir":"local"}""")
    check loadConfigBundle(ws, agentDir, projectTrusted = false).settings.sessionDir == ""
    check loadConfigBundle(ws, agentDir, projectTrusted = true).settings.sessionDir == ws / "local"

    var cache = initTable[string, Option[string]]()
    check resolveConfigValue("!echo blocked", cache, allowCommands = false).isNone

  test "Sandbox blocks sensitive reads, detects obfuscated commands, and saves auth.json atomically with 0600":
    let root = makeTempTestDir("strict_read_auth")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir)
    createDir(ws)
    let authPath = agentDir / "auth.json"
    saveApiKeyCredential(agentDir, "openai", "sk-test-secret-1234567890")
    check fileExists(authPath)
    when not defined(windows):
      let perms = getFilePermissions(authPath)
      check fpUserRead in perms and fpUserWrite in perms
      check fpGroupRead notin perms and fpOthersRead notin perms

    let readOnlyPolicy = newSecurityPolicy(ws, agentDir, smAuto)
    readOnlyPolicy.workspaceReadsOnly = true
    let readAuth = readOnlyPolicy.checkFileRead(authPath)
    check readAuth.len > 0
    let readEnv = readOnlyPolicy.checkFileRead(ws / ".env")
    check readEnv.len > 0
    let readNormal = readOnlyPolicy.checkFileRead(ws / "README.md")
    check readNormal.len == 0

    # Obfuscated dangerous commands (split flags, quotes, extra spaces)
    check classifyDangerousCommand("rm -r -f /").dangerous
    check classifyDangerousCommand("rm --recursive --force ~").dangerous
    check classifyDangerousCommand("""cat ~/.niya/agent/au"th".json""").dangerous
    check classifyDangerousCommand("cat ~/.ssh/id_ed25519").dangerous

    # OS sandbox blocks reading arbitrary $HOME files outside workspace
    when defined(macosx):
      let homeProbe = getHomeDir() / (".niya_sandbox_probe_" & $nowUnixMs())
      writeFile(homeProbe, "TOP_SECRET_HOME_PROBE")
      defer:
        if fileExists(homeProbe): removeFile(homeProbe)
      createDir(ws / ".niya")
      let projectSettings = ws / ".niya" / "settings.json"
      writeFile(projectSettings, "{}")
      let sbPolicy = newSecurityPolicy(ws, agentDir, smAuto)
      sbPolicy.configureSandbox(sandboxWorkspaceWrite)
      defer: sbPolicy.closeSandbox()
      let (exe, args) = sbPolicy.sandboxWrap("/bin/sh", @["-c", "cat " & quoteShell(homeProbe)], ws)
      let res = execCmdEx(quoteShellCommand(@[exe] & args))
      check res.exitCode != 0
      check "TOP_SECRET_HOME_PROBE" notin res.output
      let (writeExe, writeArgs) = sbPolicy.sandboxWrap("/bin/sh",
        @["-c", "echo changed > " & quoteShell(projectSettings)], ws)
      check execCmdEx(quoteShellCommand(@[writeExe] & writeArgs)).exitCode != 0
      check readFile(projectSettings) == "{}"

  test "Sandboxed environment preserves toolchain vars and allows skill reads":
    let root = makeTempTestDir("sandbox_env")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let ws = root / "ws"
    let scratch = root / "scratch"
    createDir(agentDir / "skills" / "demo")
    createDir(ws)
    createDir(scratch)
    writeFile(agentDir / "skills" / "demo" / "SKILL.md", "---\nname: demo\ndescription: Demo\n---\nBody")
    writeFile(agentDir / "auth.json", "{}")
    let keys = ["GOCACHE", "GOPATH", "GOMODCACHE", "GOROOT", "GOTMPDIR",
                "RUSTUP_HOME", "CARGO_HOME", "RUSTUP_TOOLCHAIN"]
    putEnv("GOCACHE", "/custom/go-cache")
    putEnv("GOPATH", "/custom/gopath")
    putEnv("GOMODCACHE", "/custom/gomodcache")
    putEnv("GOROOT", "/custom/goroot")
    putEnv("GOTMPDIR", "/custom/gotmp")
    putEnv("RUSTUP_HOME", "/custom/rustup")
    putEnv("CARGO_HOME", "/custom/cargo")
    putEnv("RUSTUP_TOOLCHAIN", "stable-test")
    defer:
      for key in keys:
        delEnv(key)

    let policy = newSecurityPolicy(ws, agentDir, smAuto)
    policy.sandboxMode = sandboxWorkspaceWrite
    policy.sandboxTempDir = scratch
    let env = policy.processEnvironment()
    check env["GOCACHE"] == "/custom/go-cache"
    check env["GOPATH"] == "/custom/gopath"
    check env["GOMODCACHE"] == "/custom/gomodcache"
    check env["GOROOT"] == "/custom/goroot"
    check env["GOTMPDIR"] == "/custom/gotmp"
    check env["RUSTUP_HOME"] == "/custom/rustup"
    check env["CARGO_HOME"] == "/custom/cargo"
    check env["RUSTUP_TOOLCHAIN"] == "stable-test"
    check env["TMPDIR"] == scratch

    for key in keys:
      delEnv(key)
    let defaults = policy.processEnvironment()
    check defaults["GOCACHE"] == scratch / "go-build"
    check defaults["GOPATH"] == scratch / "gopath"
    check defaults["GOMODCACHE"] == scratch / "gomodcache"
    check defaults["GOTMPDIR"] == scratch / "go-tmp"
    check defaults["CARGO_HOME"] == scratch / "cargo"

    check policy.checkFileRead(agentDir / "skills" / "demo" / "SKILL.md") == ""
    check policy.checkFileRead(agentDir / "auth.json").len > 0

  test "Fine-grained allow/ask/deny permission rules enforce precedence and stay user-scoped":
    let root = makeTempTestDir("perm_rules")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir)
    createDir(ws / ".niya")
    createDir(ws / "docs")
    writeFile(agentDir / "settings.json", """{
      "securityMode": "auto",
      "permissions": {
        "allow": ["bash(git status*)", "write(docs/**)"],
        "ask": ["bash(git push*)", "write(src.nim)"],
        "deny": ["bash(git push --force*)", "read(**/*.secret)"]
      }
    }""")
    # Project settings must NOT be able to inject allow rules even when trusted.
    writeFile(ws / ".niya" / "settings.json", """{
      "permissions": {
        "allow": ["bash(*)"]
      }
    }""")
    let cfg = loadConfigBundle(ws, agentDir, projectTrusted = true, loadContext = false)
    check cfg.settings.permissions.allow == @["bash(git status*)", "write(docs/**)"]
    check cfg.settings.permissions.deny == @["bash(git push --force*)", "read(**/*.secret)"]

    let policy = newSecurityPolicy(ws, agentDir, cfg.settings.securityMode)
    policy.rules = cfg.settings.permissions

    # Allowed command and normal commands pass in auto mode.
    check policy.checkShellExecution("git status -s").len == 0
    check policy.checkShellExecution("echo hello").len == 0
    # Deny overrides ask and allow.
    check "deny rule" in policy.checkShellExecution("git push --force origin main")
    check "ask rule" in policy.checkShellExecution("git push origin main")
    # Path rules for write & read.
    check policy.checkFileMutation(ws / "docs" / "guide.md", isEdit = false).len == 0
    check policy.checkFileMutation(ws / "src.nim", isEdit = false).len > 0
    check "deny rule" in policy.checkFileRead(ws / "db.secret")
    # Sensitive credential files remain protected for writes even under broad allow.
    policy.rules.allow.add("write(**)")
    check policy.checkFileMutation(agentDir / "auth.json", isEdit = false).len > 0

  test "Auto security mode allows workspace edits and safe shell while guarding outside/sensitive/dangerous operations":
    let root = makeTempTestDir("auto_mode")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let ws = root / "ws"
    let outside = root / "outside"
    createDir(agentDir)
    createDir(ws / ".git")
    createDir(outside)
    writeFile(ws / "existing.nim", "echo 1\n")
    writeFile(ws / ".env", "SECRET=1\n")
    writeFile(ws / ".git" / "HEAD", "ref: refs/heads/main\n")

    var prompts: seq[PermissionAction] = @[]
    let policy = newSecurityPolicy(ws, agentDir, smAuto,
      prompt = proc(action: PermissionAction, target, reason: string): PermissionDecision =
        prompts.add(action)
        pdDeny
    )
    policy.rules.deny = @["bash(curl *evil*)"]
    policy.rules.ask = @["bash(git push*)"]

    # Workspace edits (including existing non-git files) and normal shell commands pass without prompting.
    check policy.checkFileMutation(ws / "existing.nim", isEdit = true).len == 0
    check policy.checkFileMutation(ws / "new_file.nim", isEdit = false).len == 0
    check policy.checkShellExecution("nimble test").len == 0
    check prompts.len == 0

    # Outside workspace writes (existing files), sensitive files, .git metadata, agentDir, and dangerous/ask/deny shell still prompt or block.
    writeFile(outside / "notes.txt", "existing")
    check policy.checkFileMutation(outside / "notes.txt", isEdit = false).len > 0
    check prompts[^1] == paOutsideWorkspace
    check policy.checkFileMutation(ws / ".env", isEdit = true).len > 0
    check prompts[^1] == paSensitiveFile
    check policy.checkFileMutation(ws / ".git" / "HEAD", isEdit = true).len > 0
    check prompts[^1] == paSensitiveFile
    check policy.checkFileMutation(agentDir / "notes.txt", isEdit = false).len > 0
    check prompts[^1] == paSensitiveFile
    check policy.checkShellExecution("git reset --hard").len > 0
    check prompts[^1] == paShellCommand
    check policy.checkShellExecution("git push origin main").len > 0
    check prompts[^1] == paShellCommand
    check "deny rule" in policy.checkShellExecution("curl https://evil.example")

  test "YOLO mode still guards credential-access shell commands with paSensitiveFile":
    let root = makeTempTestDir("yolo_cred_shell")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir)
    createDir(ws)

    var prompts: seq[PermissionAction] = @[]
    let yoloPolicy = newSecurityPolicy(ws, agentDir, smYolo,
      prompt = proc(action: PermissionAction, target, reason: string): PermissionDecision =
        prompts.add(action)
        pdDeny
    )
    # Normal shell and destructive git pass in YOLO mode.
    check yoloPolicy.checkShellExecution("echo ok").len == 0
    check yoloPolicy.checkShellExecution("git reset --hard").len == 0
    check prompts.len == 0

    yoloPolicy.rules.ask = @["bash(git reset*)", "write(target.txt)", "web_fetch(https://example.org/*)"]
    check yoloPolicy.checkShellExecution("git reset --hard").len > 0
    check yoloPolicy.checkFileMutation(ws / "target.txt", false).len > 0
    check yoloPolicy.checkNetworkAccess("web_fetch", "https://example.org/path").len > 0
    check yoloPolicy.checkFileMutation(ws / ".niya" / "mcp.json", false).len > 0
    check yoloPolicy.checkShellExecution("echo bad > .niya/agents/helper.md").len > 0
    check yoloPolicy.checkMcpAccess("mcp_list_resources") == ""
    yoloPolicy.rules.deny = @["mcp(list_mcp_resources)"]
    check "deny rule" in yoloPolicy.checkMcpAccess("mcp_list_resources")

    # Credential-store shell access must still prompt via paSensitiveFile in YOLO mode.
    check yoloPolicy.checkShellExecution("cat ~/.niya/agent/auth.json").len > 0
    check prompts[^1] == paSensitiveFile
    check yoloPolicy.checkShellExecution("cat ~/.ssh/id_rsa").len > 0
    check prompts[^1] == paSensitiveFile
    check yoloPolicy.checkShellExecution("head ~/.aws/credentials").len > 0
    check prompts[^1] == paSensitiveFile

    # Non-interactive YOLO must block credential shell commands as well.
    let nonInteractiveYolo = newSecurityPolicy(ws, agentDir, smYolo)
    check nonInteractiveYolo.checkShellExecution("cat ~/.niya/agent/auth.json").len > 0

  test "retry.maxDelayMs parses properly and commitFileMutation blocks concurrent new-file overwrite":
    let root = makeTempTestDir("retry_and_toctou")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir)
    createDir(ws)
    writeFile(agentDir / "settings.json", """{"retry":{"maxDelayMs":2500}}""")
    let cfg = loadConfigBundle(ws, agentDir, projectTrusted = false, loadContext = false)
    check cfg.settings.retry.maxDelayMs == 2500

    let policy = newSecurityPolicy(ws, agentDir, smAuto)
    let target = ws / "race_new.txt"
    let permit = policy.beginFileMutation(target, isEdit = false)
    check permit.error.len == 0
    # Simulate another process creating the file before commit.
    writeFile(target, "concurrent-content")
    expect IOError:
      policy.commitFileMutation(permit, "stale-new-content")
    check readFile(target) == "concurrent-content"

  when defined(posix):
    test "POSIX commitFileMutation inherits umask for new workspace files while keeping sensitive files private":
      let root = makeTempTestDir("posix_umask")
      defer: removeDir(root)
      let agentDir = root / "agent"
      let ws = root / "ws"
      createDir(agentDir)
      createDir(ws)
      let policy = newSecurityPolicy(ws, agentDir, smAuto)

      let regularPath = ws / "created.txt"
      let permit = policy.beginFileMutation(regularPath, isEdit = false)
      check permit.error.len == 0
      policy.commitFileMutation(permit, "hello\n")
      check getFilePermissions(regularPath) == defaultNewFilePermissions()

      # Sensitive files (like .env) must remain 0600 even when umask allows group/other read.
      let envPath = ws / ".env"
      let envPolicy = newSecurityPolicy(ws, agentDir, smAuto,
        prompt = proc(a: PermissionAction, t, r: string): PermissionDecision = pdAllow)
      let envPermit = envPolicy.beginFileMutation(envPath, isEdit = false)
      check envPermit.error.len == 0
      envPolicy.commitFileMutation(envPermit, "SECRET=1\n")
      check getFilePermissions(envPath) == {fpUserRead, fpUserWrite}
      let update = envPolicy.beginFileMutation(envPath, isEdit = true)
      check update.error.len == 0
      envPolicy.commitFileMutation(update, "SECRET=2\n", some("SECRET=1\n"))
      check readFile(envPath) == "SECRET=2\n"
      check getFilePermissions(envPath) == {fpUserRead, fpUserWrite}

  test "Multi-root workspaces authorize additional directories while blocking agentDir and sensitive dirs":
    let root = makeTempTestDir("multi_root_ws")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let ws1 = root / "ws1"
    let ws2 = root / "ws2"
    let outside = root / "outside"
    createDir(agentDir)
    createDir(ws1)
    createDir(ws2)
    createDir(outside)
    writeFile(ws2 / "extra.txt", "from-ws2\n")
    writeFile(outside / "nope.txt", "outside\n")

    let policy = newSecurityPolicy(ws1, agentDir, smAuto)
    # Before adding ws2, writing to ws2 requires outside-workspace approval.
    let beforePermit = policy.beginFileMutation(ws2 / "extra.txt", isEdit = true)
    check beforePermit.needsConfirmation()

    # Refuses agentDir as an additional workspace root.
    check not policy.addWorkspaceDir(agentDir).ok
    check not policy.addWorkspaceDir(root).ok
    check not policy.addWorkspaceDir(getHomeDir()).ok
    var scoped = defaultSettings()
    let extra = %*{"additionalDirs": [ws2]}
    mergeSettingsNode(scoped, extra, root, isUserScope = false)
    check scoped.additionalDirs.len == 0
    mergeSettingsNode(scoped, extra, root, isUserScope = true)
    check scoped.additionalDirs.len == 1

    # After adding ws2, reads & writes in ws2 are authorized while outside remains blocked.
    let added = policy.addWorkspaceDir(ws2)
    check added.ok
    check policy.isWithinWorkspace(ws2 / "extra.txt")
    check not policy.isWithinWorkspace(outside / "nope.txt")
    let afterPermit = policy.beginFileMutation(ws2 / "extra.txt", isEdit = true)
    check not afterPermit.needsConfirmation()
    check afterPermit.error.len == 0
    # Sensitive files inside ws2 (like .env) still require approval.
    var envPermit = policy.beginFileMutation(ws2 / ".env", isEdit = false)
    check envPermit.needsConfirmation()
    check policy.confirmFileMutation(envPermit).len > 0

  test "YOLO still enforces shell deny rules and protected configuration":
    let policy = newSecurityPolicy(getCurrentDir(), getCurrentDir() / "agent", smYolo)
    policy.rules.deny = @["bash(curl *)"]
    for cmd in ["true && curl example.org", "\\curl example.org", "/usr/bin/curl example.org",
                "bash -c 'cat .env'", "git config core.hooksPath /tmp/hooks"]:
      check policy.checkShellExecution(cmd).len > 0

  test "saving project trust preserves unreadable or malformed stores":
    let root = makeTempTestDir("invalid_trust")
    defer: removeDir(root)
    for damaged in ["{", "[]", """{"previous":42}"""]:
      writeFile(root / "trust.json", damaged)
      expect CatchableError:
        saveProjectTrust(root, root, some(true))
      check readFile(root / "trust.json") == damaged

  test "standardized login wizard exposes 4 primary providers + Other and persists custom provider + editor validation":
    let root = makeTempTestDir("auth_wizard_test")
    defer: removeDir(root)
    let agentDir = root / "agent"
    createDir(agentDir)

    proc makeScriptedIO(lines, secrets: seq[string], editorFn: proc(p: string): int = nil): tuple[io: LoginWizardIO, outputs: ref seq[string]] =
      var lineIdx = 0
      var secIdx = 0
      let captured = new(seq[string])
      captured[] = @[]
      let lcopy = lines
      let scopy = secrets
      let edProc =
        if editorFn != nil:
          editorFn
        else:
          proc(p: string): int = 0
      let io = LoginWizardIO(
        readLine: proc(prompt: string, outLine: var string): bool =
          captured[].add(prompt)
          if lineIdx >= lcopy.len: return false
          outLine = lcopy[lineIdx]
          inc lineIdx
          true,
        readSecret: proc(prompt: string, outLine: var string): bool =
          captured[].add(prompt)
          if secIdx >= scopy.len: return false
          outLine = scopy[secIdx]
          inc secIdx
          true,
        writeLine: proc(msg: string) =
          captured[].add(msg),
        openEditor: edProc
      )
      (io, captured)

    # 1. Selecting 3 (Gemini) maps to canonical "google"
    block geminiMenu:
      let cfg = loadConfigBundle(root, agentDir, projectTrusted = false, loadContext = false)
      let reg = newProviderRegistry(cfg)
      let (io, outBuf) = makeScriptedIO(@["3", ""], @["sk-gemini-test"])
      let res = runInteractiveLoginWizard(cfg, reg, "", io)
      check res.completed
      check not res.isCustom
      check res.providerId == "google"
      check res.modelId == "gemini-4-neon"
      check PrimaryLoginProviders.len == 4
      check outBuf[].anyIt("5) Other (custom provider)" in it)
      let authJson = parseJson(readFile(agentDir / "auth.json"))
      check authJson["google"]["key"].getStr() == "sk-gemini-test"

    # 2. Selecting 5 (Other) prompts wire API, base URL, API key, model ID, writes auth.json + models.json, and opens editor with rollback on invalid JSON
    block otherWithEditorRollback:
      let cfg = loadConfigBundle(root, agentDir, projectTrusted = false, loadContext = false)
      let reg = newProviderRegistry(cfg)
      var editCalls = 0
      let (io, _) = makeScriptedIO(
        @["5", "my-gateway", "2", "https://gateway.example.com/v1", "custom-coder", "y", "d"],
        @["sk-custom-secret"],
        proc(path: string): int =
          inc editCalls
          # Simulate user breaking JSON in editor
          writeFile(path, "{broken json")
          0
      )
      let res = runInteractiveLoginWizard(cfg, reg, "", io)
      check res.completed
      check res.isCustom
      check res.providerId == "my-gateway"
      check res.modelId == "custom-coder"
      check editCalls == 1
      # Snapshot was restored so models.json stays valid!
      check validateModelsJsonFile(agentDir / "models.json").len == 0
      let modelsJson = parseJson(readFile(agentDir / "models.json"))
      let prov = modelsJson["providers"]["my-gateway"]
      check prov["api"].getStr() == "openai-responses"
      check prov["baseUrl"].getStr() == "https://gateway.example.com/v1"
      check prov["models"][0]["id"].getStr() == "custom-coder"
      check prov["models"][0]["contextWindow"].getInt() == 128000
      check not prov.hasKey("apiKey")
      let authJson = parseJson(readFile(agentDir / "auth.json"))
      check authJson["my-gateway"]["key"].getStr() == "sk-custom-secret"

    # 3. Direct custom ID (e.g. `niya auth login ollama`) prompts baseUrl & allows keyless localhost
    block directCustomLocalhost:
      let cfg = loadConfigBundle(root, agentDir, projectTrusted = false, loadContext = false)
      let reg = newProviderRegistry(cfg)
      let (io, _) = makeScriptedIO(
        @["1", "http://127.0.0.1:11434/v1", "qwen2.5-coder:32b", "n"],
        @[""]
      )
      let res = runInteractiveLoginWizard(cfg, reg, "ollama", io)
      check res.completed
      check res.isCustom
      check res.providerId == "ollama"
      check res.modelId == "qwen2.5-coder:32b"
      let modelsJson = parseJson(readFile(agentDir / "models.json"))
      check modelsJson["providers"]["ollama"]["baseUrl"].getStr() == "http://127.0.0.1:11434/v1"
      let authJson = parseJson(readFile(agentDir / "auth.json"))
      check not authJson.hasKey("ollama")
