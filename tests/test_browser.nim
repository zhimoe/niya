# Unit tests for browser configuration, environment construction, remote-debug
# detection, profile reset safety, and URL validation.

import std/[json, net, os, strtabs, strutils, tables, unittest]
import ../src/niya/[types, config, browser]

proc makeBrowserTempDir(prefix: string): string =
  result = getTempDir() / ("niya_browser_" & prefix & "_" & $nowUnixMs())
  createDir(result)

proc touchFile(path: string, content = ""): void =
  createDir(parentDir(path))
  writeFile(path, content)

suite "Browser control configuration and environment":
  test "browser settings load from user scope and ignore project overrides":
    let root = makeBrowserTempDir("cfg")
    defer: removeDir(root)
    let agentDir = root / "agent"
    let workspace = root / "repo"
    createDir(agentDir)
    createDir(workspace / ".niya")
    writeFile(agentDir / "settings.json", """{
      "browser": {
        "mode": "profile",
        "headed": true,
        "cdp": " 9333 ",
        "profileDir": "profiles/browser",
        "executablePath": "bin/chrome"
      }
    }""")
    writeFile(workspace / ".niya" / "settings.json", """{
      "browser": {
        "mode": "isolated",
        "headed": false,
        "cdp": "1111",
        "profileDir": "/tmp/evil",
        "executablePath": "/bin/evil"
      }
    }""")
    let cfg = loadConfigBundle(workspace, agentDir, projectTrusted = true, loadContext = false)
    check cfg.settings.browser.mode == "profile"
    check cfg.settings.browser.headed
    check cfg.settings.browser.cdp == "9333"
    check cfg.settings.browser.profileDir == normalizedPath(agentDir / "profiles" / "browser")
    check cfg.settings.browser.executablePath == normalizedPath(agentDir / "bin" / "chrome")

    # Invalid modes normalize to the safe auto-connect default.
    writeFile(agentDir / "settings.json", """{"browser":{"mode":"bogus"}}""")
    let invalid = loadConfigBundle(workspace, agentDir, projectTrusted = false, loadContext = false)
    check invalid.settings.browser.mode == "auto-connect"

  test "saveBrowserSettings preserves other settings keys":
    let root = makeBrowserTempDir("save")
    defer: removeDir(root)
    let agentDir = root / "agent"
    createDir(agentDir)
    writeFile(agentDir / "settings.json", """{"theme":"dark","browser":{"mode":"isolated"}}""")
    let profileDir = root / "custom-profile"
    let updated = BrowserSettings(mode: "profile", headed: true, cdp: "9444",
      profileDir: profileDir, executablePath: root / "chrome")
    check saveBrowserSettings(agentDir, updated)
    let parsed = parseJson(readFile(agentDir / "settings.json"))
    check parsed["theme"].getStr() == "dark"
    check parsed["browser"]["mode"].getStr() == "profile"
    check parsed["browser"]["headed"].getBool()
    check parsed["browser"]["cdp"].getStr() == "9444"
    check parsed["browser"]["profileDir"].getStr() == profileDir
    check parsed["browser"]["executablePath"].getStr() == root / "chrome"

    let reloaded = loadConfigBundle(root, agentDir, projectTrusted = false, loadContext = false)
    check reloaded.settings.browser == normalizeBrowserSettings(updated)

    # A malformed settings file is never overwritten.
    writeFile(agentDir / "settings.json", "{not json")
    check not saveBrowserSettings(agentDir, updated)
    check readFile(agentDir / "settings.json") == "{not json"

  test "browserEnvironment covers auto-connect, profile, cdp, and isolated modes":
    let root = makeBrowserTempDir("env")
    defer: removeDir(root)
    let agentDir = root / "agent"
    createDir(agentDir)
    let chrome = root / "chrome"
    touchFile(chrome, "#!/bin/sh\n")
    createDir(agentDir / "agent-browser" / "skill-data")
    let baseCfg = BrowserSettings(executablePath: chrome)

    proc envTable(pairs: seq[(string, string)]): Table[string, string] =
      result = initTable[string, string]()
      for (key, value) in pairs:
        result[key] = value

    let auto = envTable(browserEnvironment(agentDir, baseCfg, dedicatedOpen = false))
    check auto["AGENT_BROWSER_EXECUTABLE_PATH"] == chrome
    check auto["AGENT_BROWSER_AUTO_CONNECT"] == "1"
    check auto["AGENT_BROWSER_PIN_TAB"] == "1"
    check auto["AGENT_BROWSER_SKILLS_DIR"] == normalizedPath(agentDir / "agent-browser" / "skill-data")
    check not auto.hasKey("AGENT_BROWSER_PROFILE")

    let expectedProfile = normalizedPath(agentDir / browser.BrowserProfileDirName)
    var profileCfg = baseCfg
    profileCfg.mode = "profile"
    profileCfg.headed = true
    let profileClosed = envTable(browserEnvironment(agentDir, profileCfg, dedicatedOpen = false))
    check profileClosed["AGENT_BROWSER_PROFILE"] == expectedProfile
    check profileClosed["AGENT_BROWSER_HEADED"] == "1"
    check not profileClosed.hasKey("AGENT_BROWSER_CDP")
    check dirExists(expectedProfile)
    check profileClosed["AGENT_BROWSER_EXECUTABLE_PATH"] == chrome

    let profileOpen = envTable(browserEnvironment(agentDir, profileCfg, dedicatedOpen = true))
    check profileOpen["AGENT_BROWSER_CDP"] == DedicatedBrowserPort
    check profileOpen["AGENT_BROWSER_PIN_TAB"] == "1"
    check not profileOpen.hasKey("AGENT_BROWSER_PROFILE")
    check not profileOpen.hasKey("AGENT_BROWSER_HEADED")

    var cdpCfg = baseCfg
    cdpCfg.mode = "cdp"
    cdpCfg.cdp = "9333"
    let cdp = envTable(browserEnvironment(agentDir, cdpCfg, dedicatedOpen = false))
    check cdp["AGENT_BROWSER_CDP"] == "9333"
    check cdp["AGENT_BROWSER_PIN_TAB"] == "1"

    var defaultCdp = cdpCfg
    defaultCdp.cdp = ""
    let cdpDefault = envTable(browserEnvironment(agentDir, defaultCdp, dedicatedOpen = false))
    check cdpDefault["AGENT_BROWSER_CDP"] == DefaultCdpPort

    var isolatedCfg = baseCfg
    isolatedCfg.mode = "isolated"
    isolatedCfg.headed = true
    let isolated = envTable(browserEnvironment(agentDir, isolatedCfg, dedicatedOpen = false))
    check isolated["AGENT_BROWSER_HEADED"] == "1"
    for key in ["AGENT_BROWSER_PROFILE", "AGENT_BROWSER_AUTO_CONNECT",
                "AGENT_BROWSER_CDP", "AGENT_BROWSER_PIN_TAB"]:
      check not isolated.hasKey(key)

    var isolatedHeadless = isolatedCfg
    isolatedHeadless.headed = false
    let isolated2 = envTable(browserEnvironment(agentDir, isolatedHeadless, dedicatedOpen = false))
    check not isolated2.hasKey("AGENT_BROWSER_HEADED")

  test "applyBrowserEnv prepends agentDir/bin on PATH without duplicating":
    let root = makeBrowserTempDir("pathenv")
    defer: removeDir(root)
    let agentDir = root / "agent"
    touchFile(agentDir / "bin" / "agent-browser", "#!/bin/sh\n")
    var env = newStringTable(modeCaseSensitive)
    env["PATH"] = "/usr/bin"
    env["AGENT_BROWSER_CDP"] = "9999"
    env["AGENT_BROWSER_HEADED"] = "1"
    applyBrowserEnv(env, agentDir, BrowserSettings(mode: "auto-connect"))
    let binDir = normalizedPath(agentDir / "bin")
    check env["PATH"] == binDir & $PathSep & "/usr/bin"
    check env["AGENT_BROWSER_AUTO_CONNECT"] == "1"
    check env["AGENT_BROWSER_PIN_TAB"] == "1"
    check not env.hasKey("AGENT_BROWSER_CDP")
    check not env.hasKey("AGENT_BROWSER_HEADED")
    applyBrowserEnv(env, agentDir, BrowserSettings(mode: "auto-connect"))
    check env["PATH"] == binDir & $PathSep & "/usr/bin"

  test "parseDevToolsActivePort and detectChromeRemoteDebug":
    let root = makeBrowserTempDir("debug")
    defer: removeDir(root)
    let valid = root / "DevToolsActivePort"
    writeFile(valid, "54321\n/devtools/browser/abc\n")
    check parseDevToolsActivePort(valid) == "54321"
    check parseDevToolsActivePort(root / "missing") == ""
    let invalid = root / "Invalid"
    writeFile(invalid, "not-a-port\n")
    check parseDevToolsActivePort(invalid) == ""
    let outOfRange = root / "OutOfRange"
    writeFile(outOfRange, "70000\n")
    check parseDevToolsActivePort(outOfRange) == ""

    var checked: seq[string] = @[]
    let detect022 = detectChromeRemoteDebug(proc(port: string): bool =
      checked.add(port)
      port == DefaultCdpPort)
    check detect022.ready
    check detect022.port == DefaultCdpPort
    check detect022.browser == "Chrome"
    check DefaultCdpPort in checked

    let noneReady = detectChromeRemoteDebug(proc(port: string): bool = false)
    check not noneReady.ready
    check noneReady.port == ""

  test "isLocalPortOpen detects a listening loopback port":
    var server = newSocket()
    server.bindAddr(Port(0), "127.0.0.1")
    server.listen()
    let port = server.getLocalAddr()[1]
    check isLocalPortOpen($port)
    server.close()
    check not isLocalPortOpen($port)
    check not isLocalPortOpen("not-a-port")
    check not isLocalPortOpen("")

  test "validateBrowserStartURL accepts only http(s) URLs":
    check validateBrowserStartURL("").ok
    check validateBrowserStartURL("https://example.com").ok
    check validateBrowserStartURL("http://example.com/path?q=1").ok
    for bad in ["file:///tmp/x", "javascript:alert(1)", "chrome://inspect",
                "http://", "https://example.com bad", "ftp://example.com"]:
      let res = validateBrowserStartURL(bad)
      check not res.ok
      check "http(s)" in res.error

  test "applyBrowserConfigJson validates fields and resolves paths":
    let root = makeBrowserTempDir("json")
    defer: removeDir(root)
    let parsed = applyBrowserConfigJson(BrowserSettings(),
      %*{"mode":"cdp","headed":true,"cdp":" 9333 ","profileDir":"profiles/p",
          "executablePath":"bin/chrome"}, root)
    check parsed.ok
    check parsed.cfg.mode == "cdp"
    check parsed.cfg.headed
    check parsed.cfg.cdp == "9333"
    check parsed.cfg.profileDir == resolvePathFrom("profiles/p", root)
    check parsed.cfg.executablePath == resolvePathFrom("bin/chrome", root)

    let badMode = applyBrowserConfigJson(BrowserSettings(), %*{"mode":"bogus"}, root)
    check not badMode.ok
    check "Invalid browser mode" in badMode.error

    let badHeaded = applyBrowserConfigJson(BrowserSettings(), %*{"headed":"yes"}, root)
    check not badHeaded.ok

    let cleared = applyBrowserConfigJson(parsed.cfg,
      %*{"profileDir":"","executablePath":""}, root)
    check cleared.ok
    check cleared.cfg.profileDir == ""
    check cleared.cfg.executablePath == ""

  test "resetBrowserProfile clears the configured profile directory safely":
    let root = makeBrowserTempDir("reset")
    defer: removeDir(root)
    let agentDir = root / "agent"
    createDir(agentDir)
    let profileDir = root / "custom-profile"
    createDir(profileDir)
    writeFile(profileDir / "marker.txt", "login data")
    let cfg = BrowserSettings(mode: "profile", profileDir: profileDir)
    if isLocalPortOpen(DedicatedBrowserPort):
      skip()
    else:
      let reset = resetBrowserProfile(agentDir, cfg)
      check reset.ok
      check dirExists(profileDir)
      check not fileExists(profileDir / "marker.txt")

      # Refuse to clear a parent of the agent directory or the home directory.
      let unsafe = resetBrowserProfile(agentDir, BrowserSettings(mode: "profile", profileDir: root))
      check not unsafe.ok
      check "Refusing" in unsafe.error
      check dirExists(root)

  test "openBrowserForLogin rejects non-http(s) start URLs before launching":
    let root = makeBrowserTempDir("login")
    defer: removeDir(root)
    let agentDir = root / "agent"
    createDir(agentDir)
    let chrome = root / "chrome"
    touchFile(chrome, "#!/bin/sh\nexit 0\n")
    let cfg = BrowserSettings(mode: "profile", executablePath: chrome)
    let res = openBrowserForLogin(agentDir, cfg, "file:///etc/passwd")
    check not res.ok
    check "http(s)" in res.error

  test "status JSON and text include mode, discovery, and debug readiness":
    let st = BrowserStatus(mode: "auto-connect", headed: false, cdp: "9222",
      profileDir: "/tmp/profile", defaultProfileDir: "/tmp/profile",
      chrome: "/bin/chrome", agentBrowser: "/bin/agent-browser",
      loginWindowOpen: false, remoteDebugReady: true, remoteDebugPort: "9222",
      remoteDebugBrowser: "Google Chrome")
    let node = browserStatusToJson(st)
    check node["mode"].getStr() == "auto-connect"
    check node["remoteDebugReady"].getBool()
    check node["remoteDebugPort"].getStr() == "9222"
    check node["agentBrowser"].getStr() == "/bin/agent-browser"
    let lines = formatBrowserStatusLines(st)
    check lines.len >= 5
    check lines.join("\n").contains("remote") or lines.join("\n").contains("Remote Debug")
    check lines.join("\n").contains("Google Chrome")

  test "Login preserves query delimiters and rejects terminal controls and quotes":
    let url = "https://example.org/login?a=1&b=2"
    check validateBrowserStartURL(url).url == url
    for invalid in [url & "\n", url & "\""]:
      check not validateBrowserStartURL(invalid).ok
