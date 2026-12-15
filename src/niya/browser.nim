# Browser automation access helpers for the agent-browser CLI:
# Chrome/Edge discovery, remote-debugging detection, persistent profile and
# CDP mode environment, connection handshake, and dedicated login window control.

import std/[json, net, os, osproc, strtabs, strutils, uri]
when not defined(windows):
  import std/posix
import ./[types, config, process_io, terminal_io, trust]

const
  DedicatedBrowserPort* = "19222"
  ChromeDebugURL* = "chrome://inspect/#remote-debugging"
  DefaultCdpPort* = "9222"
  BrowserProfileDirName* = "browser-profile"

type
  BrowserStatus* = object
    mode*: string
    headed*: bool
    cdp*: string
    profileDir*: string
    defaultProfileDir*: string
    chrome*: string
    agentBrowser*: string
    loginWindowOpen*: bool
    remoteDebugReady*: bool
    remoteDebugPort*: string
    remoteDebugBrowser*: string

  ChromeUserDataDir* = object
    name*: string
    dir*: string

  BrowserConnectResult* = object
    ok*: bool
    error*: string
    output*: string

  BrowserActionResult* = object
    ok*: bool
    error*: string

  BrowserDebugResult* = object
    ok*: bool
    error*: string
    copied*: bool
    clipboard*: string
    chrome*: string

proc ensurePrivateDir(path: string): bool =
  try:
    if not dirExists(path):
      createDir(path)
    when not defined(windows):
      discard chmod(path.cstring, 0o700)
    true
  except CatchableError:
    false

proc defaultBrowserProfileDir*(agentDir: string): string =
  let base = if agentDir.strip.len > 0: agentDir else: getAgentDir()
  normalizedPath(base / BrowserProfileDirName)

proc effectiveBrowserProfileDir*(agentDir: string, cfg: BrowserSettings): string =
  let norm = normalizeBrowserSettings(cfg)
  if norm.profileDir.len > 0:
    return normalizedPath(norm.profileDir)
  defaultBrowserProfileDir(agentDir)

proc chromeCandidates(): seq[string] =
  when defined(macosx):
    result = @[
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
      "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
      "/Applications/Chromium.app/Contents/MacOS/Chromium",
      "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
      "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"
    ]
    let home = getHomeDir()
    if home.len > 0:
      result.add(home / "Applications" / "Google Chrome.app" / "Contents" / "MacOS" / "Google Chrome")
      result.add(home / "Applications" / "Chromium.app" / "Contents" / "MacOS" / "Chromium")
  elif defined(windows):
    var bases: seq[string] = @[]
    for envName in ["PROGRAMFILES", "PROGRAMFILES(X86)", "LOCALAPPDATA"]:
      let base = getEnv(envName).strip()
      if base.len > 0 and base notin bases:
        bases.add(base)
    for base in bases:
      result.add(base / "Google" / "Chrome" / "Application" / "chrome.exe")
      result.add(base / "Chromium" / "Application" / "chrome.exe")
      result.add(base / "Microsoft" / "Edge" / "Application" / "msedge.exe")
      result.add(base / "BraveSoftware" / "Brave-Browser" / "Application" / "brave.exe")
  else:
    for root in ["/usr/bin", "/usr/local/bin", "/snap/bin"]:
      for name in ["google-chrome", "google-chrome-stable", "chromium", "chromium-browser",
                   "microsoft-edge", "microsoft-edge-stable", "brave-browser"]:
        result.add(root / name)

proc findChromeExecutable*(cfg: BrowserSettings): string =
  ## Resolve the configured or detected Chrome/Chromium/Edge executable.
  let norm = normalizeBrowserSettings(cfg)
  if norm.executablePath.len > 0:
    let candidate = expandTilde(norm.executablePath)
    if fileExists(candidate) and not dirExists(candidate):
      return candidate
  for envName in ["AGENT_BROWSER_EXECUTABLE_PATH", "CHROME_PATH"]:
    let raw = getEnv(envName).strip()
    if raw.len > 0:
      let candidate = expandTilde(raw)
      if fileExists(candidate) and not dirExists(candidate):
        return candidate
  for candidate in chromeCandidates():
    if fileExists(candidate) and not dirExists(candidate):
      return candidate
  ""

proc findAgentBrowserExecutable*(agentDir: string): string =
  let base = if agentDir.strip.len > 0: agentDir else: getAgentDir()
  let localBin = base / "bin" / addFileExt("agent-browser", ExeExt)
  if fileExists(localBin) and not dirExists(localBin):
    return localBin
  let pathBin = findExe("agent-browser")
  if pathBin.len > 0:
    return pathBin
  ""

proc isLocalPortOpen*(port: string): bool =
  let cleaned = port.strip()
  if cleaned.len == 0:
    return false
  for ch in cleaned:
    if ch notin {'0'..'9'}:
      return false
  let num = try: parseInt(cleaned) except ValueError: return false
  if num <= 0 or num > 65535:
    return false
  var sock = newSocket()
  var opened = false
  try:
    sock.connect("127.0.0.1", Port(num), 150)
    opened = true
  except CatchableError:
    opened = false
  finally:
    try: sock.close() except CatchableError: discard
  opened

proc parseDevToolsActivePort*(path: string): string =
  if not fileExists(path):
    return ""
  try:
    let raw = readFile(path).replace("\r\n", "\n")
    let nl = raw.find('\n')
    let first = if nl >= 0: raw[0 ..< nl] else: raw
    let port = first.strip()
    if port.len == 0:
      return ""
    for ch in port:
      if ch notin {'0'..'9'}:
        return ""
    let num = try: parseInt(port) except ValueError: return ""
    if num <= 0 or num > 65535:
      return ""
    port
  except CatchableError:
    ""

proc chromeUserDataDirs*(): seq[ChromeUserDataDir] =
  let home = getHomeDir()
  if home.len == 0:
    return @[]
  when defined(macosx):
    let base = home / "Library" / "Application Support"
    result = @[
      ChromeUserDataDir(name: "Google Chrome", dir: base / "Google" / "Chrome"),
      ChromeUserDataDir(name: "Google Chrome Canary", dir: base / "Google" / "Chrome Canary"),
      ChromeUserDataDir(name: "Microsoft Edge", dir: base / "Microsoft Edge"),
      ChromeUserDataDir(name: "Chromium", dir: base / "Chromium"),
      ChromeUserDataDir(name: "Brave Browser", dir: base / "BraveSoftware" / "Brave-Browser")
    ]
  elif defined(windows):
    var localApp = getEnv("LOCALAPPDATA").strip()
    if localApp.len == 0:
      localApp = home / "AppData" / "Local"
    result = @[
      ChromeUserDataDir(name: "Google Chrome", dir: localApp / "Google" / "Chrome" / "User Data"),
      ChromeUserDataDir(name: "Microsoft Edge", dir: localApp / "Microsoft" / "Edge" / "User Data"),
      ChromeUserDataDir(name: "Chromium", dir: localApp / "Chromium" / "User Data"),
      ChromeUserDataDir(name: "Brave Browser", dir: localApp / "BraveSoftware" / "Brave-Browser" / "User Data")
    ]
  else:
    var cfgDir = getEnv("XDG_CONFIG_HOME").strip()
    if cfgDir.len == 0:
      cfgDir = home / ".config"
    result = @[
      ChromeUserDataDir(name: "Google Chrome", dir: cfgDir / "google-chrome"),
      ChromeUserDataDir(name: "Chromium", dir: cfgDir / "chromium"),
      ChromeUserDataDir(name: "Microsoft Edge", dir: cfgDir / "microsoft-edge"),
      ChromeUserDataDir(name: "Brave Browser", dir: cfgDir / "BraveSoftware" / "Brave-Browser")
    ]

proc detectChromeRemoteDebug*(checkPort: proc(port: string): bool): tuple[
    ready: bool, port, browser: string] =
  for candidate in chromeUserDataDirs():
    let detected = parseDevToolsActivePort(candidate.dir / "DevToolsActivePort")
    if detected.len > 0 and checkPort(detected):
      return (true, detected, candidate.name)
  if checkPort(DefaultCdpPort):
    return (true, DefaultCdpPort, "Chrome")
  (false, "", "")

proc detectChromeRemoteDebug*(): tuple[ready: bool, port, browser: string] =
  detectChromeRemoteDebug(isLocalPortOpen)

proc browserEnvironment*(agentDir: string, cfg: BrowserSettings, dedicatedOpen: bool):
    seq[(string, string)] =
  ## Build the AGENT_BROWSER_* variables for one configured browser mode.
  let baseAgentDir = if agentDir.strip.len > 0: agentDir else: getAgentDir()
  let norm = normalizeBrowserSettings(cfg)
  result = @[]
  let chrome = findChromeExecutable(norm)
  if chrome.len > 0:
    result.add(("AGENT_BROWSER_EXECUTABLE_PATH", chrome))
  case norm.mode
  of "profile":
    let profileDir = effectiveBrowserProfileDir(baseAgentDir, norm)
    if dedicatedOpen:
      # The dedicated login Chrome is already open on this profile; attach via
      # CDP with strict tab pinning instead of hitting Chrome's SingletonLock.
      result.add(("AGENT_BROWSER_CDP", DedicatedBrowserPort))
      result.add(("AGENT_BROWSER_PIN_TAB", "1"))
    else:
      discard ensurePrivateDir(profileDir)
      result.add(("AGENT_BROWSER_PROFILE", profileDir))
      if norm.headed:
        result.add(("AGENT_BROWSER_HEADED", "1"))
  of "auto-connect":
    result.add(("AGENT_BROWSER_AUTO_CONNECT", "1"))
    result.add(("AGENT_BROWSER_PIN_TAB", "1"))
  of "cdp":
    let target = if norm.cdp.len > 0: norm.cdp else: DefaultCdpPort
    result.add(("AGENT_BROWSER_CDP", target))
    result.add(("AGENT_BROWSER_PIN_TAB", "1"))
  of "isolated":
    if norm.headed:
      result.add(("AGENT_BROWSER_HEADED", "1"))
  else:
    discard
  let skillsDir = normalizedPath(baseAgentDir / "agent-browser" / "skill-data")
  if dirExists(skillsDir):
    result.add(("AGENT_BROWSER_SKILLS_DIR", skillsDir))

proc prependAgentBin(agentDir, currentPath: string): string =
  let binDir = normalizedPath(agentDir / "bin")
  if not dirExists(binDir):
    return currentPath
  for entry in currentPath.split(PathSep):
    if entry.len > 0 and cmpPaths(entry, binDir) == 0:
      return currentPath
  if currentPath.len > 0:
    binDir & $PathSep & currentPath
  else:
    binDir

proc applyBrowserEnv*(env: StringTableRef, agentDir: string, cfg: BrowserSettings) =
  ## Add agentDir/bin to PATH and inject browser mode variables into a child env.
  let baseAgentDir = if agentDir.strip.len > 0: agentDir else: getAgentDir()
  let norm = normalizeBrowserSettings(cfg)
  var pathKey = "PATH"
  for key in env.keys:
    if cmpIgnoreCase(key, "PATH") == 0:
      pathKey = key
      break
  let currentPath = env.getOrDefault(pathKey, "")
  let updatedPath = prependAgentBin(baseAgentDir, currentPath)
  if updatedPath != currentPath or (updatedPath.len > 0 and not env.hasKey(pathKey)):
    env[pathKey] = updatedPath
  # The configured mode is authoritative; drop inherited target/launch flags
  # that could otherwise conflict with it (for example CDP overriding auto-connect).
  var staleKeys: seq[string] = @[]
  for existing in env.keys:
    for managed in ["AGENT_BROWSER_CDP", "AGENT_BROWSER_AUTO_CONNECT",
                    "AGENT_BROWSER_PROFILE", "AGENT_BROWSER_PIN_TAB", "AGENT_BROWSER_HEADED"]:
      if cmpIgnoreCase(existing, managed) == 0:
        staleKeys.add(existing)
        break
  for stale in staleKeys:
    env.del(stale)
  let dedicatedOpen = norm.mode == "profile" and isLocalPortOpen(DedicatedBrowserPort)
  for (key, value) in browserEnvironment(baseAgentDir, norm, dedicatedOpen):
    env[key] = value

proc browserEnvironmentForDisplay*(agentDir: string, cfg: BrowserSettings):
    seq[(string, string)] =
  let baseAgentDir = if agentDir.strip.len > 0: agentDir else: getAgentDir()
  let norm = normalizeBrowserSettings(cfg)
  let dedicatedOpen = norm.mode == "profile" and isLocalPortOpen(DedicatedBrowserPort)
  result = browserEnvironment(baseAgentDir, norm, dedicatedOpen)
  let binDir = normalizedPath(baseAgentDir / "bin")
  if dirExists(binDir):
    let oldPath = getEnv("PATH")
    let updated = prependAgentBin(baseAgentDir, oldPath)
    if updated != oldPath:
      result.add(("PATH", updated))

proc browserStatus*(agentDir: string, cfg: BrowserSettings): BrowserStatus =
  let baseAgentDir = if agentDir.strip.len > 0: agentDir else: getAgentDir()
  let norm = normalizeBrowserSettings(cfg)
  let debug = detectChromeRemoteDebug()
  let profileDir = effectiveBrowserProfileDir(baseAgentDir, norm)
  BrowserStatus(
    mode: norm.mode,
    headed: norm.headed,
    cdp: (if norm.cdp.len > 0: norm.cdp else: DefaultCdpPort),
    profileDir: profileDir,
    defaultProfileDir: defaultBrowserProfileDir(baseAgentDir),
    chrome: findChromeExecutable(norm),
    agentBrowser: findAgentBrowserExecutable(baseAgentDir),
    loginWindowOpen: isLocalPortOpen(DedicatedBrowserPort),
    remoteDebugReady: debug.ready,
    remoteDebugPort: debug.port,
    remoteDebugBrowser: debug.browser
  )

proc browserStatusToJson*(st: BrowserStatus): JsonNode =
  result = %*{
    "mode": st.mode,
    "headed": st.headed,
    "cdp": st.cdp,
    "profileDir": st.profileDir,
    "defaultProfileDir": st.defaultProfileDir,
    "chrome": st.chrome,
    "agentBrowser": st.agentBrowser,
    "loginWindowOpen": st.loginWindowOpen,
    "remoteDebugReady": st.remoteDebugReady
  }
  if st.remoteDebugPort.len > 0:
    result["remoteDebugPort"] = %st.remoteDebugPort
  if st.remoteDebugBrowser.len > 0:
    result["remoteDebugBrowser"] = %st.remoteDebugBrowser

proc browserConfigToJson*(cfg: BrowserSettings): JsonNode =
  let norm = normalizeBrowserSettings(cfg)
  %*{
    "mode": norm.mode,
    "headed": norm.headed,
    "cdp": norm.cdp,
    "profileDir": norm.profileDir,
    "executablePath": norm.executablePath
  }

proc formatBrowserStatusLines*(st: BrowserStatus): seq[string] =
  result.add("Mode           : " & st.mode & (if st.headed: " (headed)" else: " (headless)"))
  if st.mode == "cdp":
    result.add("CDP Target     : " & st.cdp)
  result.add("Agent Browser  : " & (if st.agentBrowser.len > 0: st.agentBrowser else: "not installed"))
  result.add("Chrome / Edge  : " & (if st.chrome.len > 0: st.chrome else: "not found"))
  if st.remoteDebugReady:
    result.add("Remote Debug   : ready on port " & st.remoteDebugPort &
      (if st.remoteDebugBrowser.len > 0: " (" & st.remoteDebugBrowser & ")" else: ""))
  else:
    result.add("Remote Debug   : not enabled (open " & ChromeDebugURL & ")")
  result.add("Dedicated Login: " &
    (if st.loginWindowOpen: "open on port " & DedicatedBrowserPort else: "closed"))
  result.add("Profile Dir    : " & st.profileDir &
    (if dirExists(st.profileDir): "" else: " (not created yet)"))

proc applyBrowserConfigJson*(base: BrowserSettings, node: JsonNode,
    pathBase: string): tuple[ok: bool, cfg: BrowserSettings, error: string] =
  result.cfg = normalizeBrowserSettings(base)
  if node.isNil or node.kind != JObject:
    return (false, result.cfg, "Browser configuration must be a JSON object")
  if node.hasKey("mode") and node["mode"].kind != JNull:
    if node["mode"].kind != JString:
      return (false, result.cfg, "browser.mode must be a string")
    let mode = node["mode"].getStr().strip().toLowerAscii()
    if mode notin BrowserModes:
      return (false, result.cfg,
        "Invalid browser mode: " & node["mode"].getStr() &
        " (expected auto-connect, profile, cdp, or isolated)")
    result.cfg.mode = mode
  if node.hasKey("headed") and node["headed"].kind != JNull:
    if node["headed"].kind != JBool:
      return (false, result.cfg, "browser.headed must be a boolean")
    result.cfg.headed = node["headed"].getBool()
  if node.hasKey("cdp") and node["cdp"].kind != JNull:
    if node["cdp"].kind != JString:
      return (false, result.cfg, "browser.cdp must be a string")
    result.cfg.cdp = node["cdp"].getStr().strip()
  if node.hasKey("profileDir") and node["profileDir"].kind != JNull:
    if node["profileDir"].kind != JString:
      return (false, result.cfg, "browser.profileDir must be a string")
    let rawDir = node["profileDir"].getStr().strip()
    result.cfg.profileDir = if rawDir.len > 0: resolvePathFrom(rawDir, pathBase) else: ""
  if node.hasKey("executablePath") and node["executablePath"].kind != JNull:
    if node["executablePath"].kind != JString:
      return (false, result.cfg, "browser.executablePath must be a string")
    let rawExe = node["executablePath"].getStr().strip()
    result.cfg.executablePath = if rawExe.len > 0: resolvePathFrom(rawExe, pathBase) else: ""
  result.ok = true

proc validateBrowserStartURL*(raw: string): tuple[ok: bool, url, error: string] =
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return (true, "", "")
  for ch in trimmed:
    if ord(ch) < 32 or ch in {' ', '\t'}:
      return (false, "", "Enter a valid http(s) URL")
  try:
    let parsed = parseUri(trimmed)
    if parsed.scheme.toLowerAscii() notin ["http", "https"] or parsed.hostname.len == 0:
      return (false, "", "Enter a valid http(s) URL")
    (true, trimmed, "")
  except ValueError:
    (false, "", "Enter a valid http(s) URL")

proc launchDetached(exe: string, args: seq[string]): tuple[ok: bool, error: string] =
  try:
    when defined(windows):
      var cmdArgs = @["/d", "/c", "start", "", "/b", quoteShell(exe)]
      for arg in args:
        cmdArgs.add(quoteShell(arg))
      let p = startProcess("cmd.exe", args = cmdArgs, options = {poUsePath, poDaemon})
      defer:
        try: p.close() except CatchableError: discard
      let code = p.waitForExit(timeout = 5000)
      if code == -1 and p.peekExitCode() == -1:
        try: p.terminate() except CatchableError: discard
        return (false, "Timed out starting browser")
      if code != 0:
        return (false, "Failed to launch browser (exit " & $code & ")")
      (true, "")
    else:
      let p = startProcess("/bin/sh",
        args = @["-c", "nohup \"$@\" </dev/null >/dev/null 2>&1 &", "sh", exe] & args,
        options = {poUsePath})
      defer:
        try: p.close() except CatchableError: discard
      let code = p.waitForExit(timeout = 3000)
      if code == -1 and p.peekExitCode() == -1:
        try: p.terminate() except CatchableError: discard
        return (false, "Timed out launching browser")
      if code != 0:
        return (false, "Failed to launch browser (exit " & $code & ")")
      (true, "")
  except CatchableError as e:
    (false, e.msg)

proc macAppBundlePath(executable: string): string =
  var dir = normalizedPath(executable)
  while dir.len > 0:
    if dir.endsWith(".app"):
      return dir
    let parent = parentDir(dir)
    if parent == dir or parent.len == 0:
      return ""
    dir = parent
  ""

proc buildProcessEnv(agentDir: string, cfg: BrowserSettings): StringTableRef =
  when defined(windows):
    result = newStringTable(modeCaseInsensitive)
  else:
    result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  applyBrowserEnv(result, agentDir, cfg)

proc stopAgentBrowserDaemons*(agentDir: string, cfg: BrowserSettings) =
  let bin = findAgentBrowserExecutable(agentDir)
  if bin.len == 0:
    return
  try:
    let env = buildProcessEnv(agentDir, cfg)
    discard runProcessCapture(bin, @["close", "--all"], getCurrentDir(), env, 2.0,
      newAbortFlag(), captureOutput = true)
  except CatchableError:
    discard

proc connectChrome*(agentDir: string, cfg: BrowserSettings, timeoutSec = 30.0):
    BrowserConnectResult =
  ## Authorize an auto-connect agent-browser daemon against running Chrome.
  let baseAgentDir = if agentDir.strip.len > 0: agentDir else: getAgentDir()
  let norm = normalizeBrowserSettings(cfg)
  let debug = detectChromeRemoteDebug()
  if not debug.ready:
    return BrowserConnectResult(ok: false,
      error: "Chrome remote debugging is not enabled yet. Open " & ChromeDebugURL &
        " in Chrome, enable remote debugging, then run connect again.")
  let bin = findAgentBrowserExecutable(baseAgentDir)
  if bin.len == 0:
    return BrowserConnectResult(ok: false,
      error: "agent-browser CLI is not installed. Expected it in " &
        normalizedPath(baseAgentDir / "bin" / addFileExt("agent-browser", ExeExt)) &
        " or on PATH.")
  var connectCfg = norm
  connectCfg.mode = "auto-connect"
  let env = buildProcessEnv(baseAgentDir, connectCfg)
  try:
    let res = runProcessCapture(bin, @["--auto-connect", "--pin-tab", "tab", "list"],
      getCurrentDir(), env, max(1.0, timeoutSec), newAbortFlag(), captureOutput = true)
    let trimmed = res.output.strip()
    if res.timedOut:
      return BrowserConnectResult(ok: false, output: trimmed,
        error: "Timed out waiting for Chrome authorization; click Allow in Chrome and try again.")
    if res.aborted:
      return BrowserConnectResult(ok: false, error: "Connect cancelled.", output: trimmed)
    if res.exitCode != 0:
      let detail = if trimmed.len > 0: trimmed
        else: "agent-browser exited with code " & $res.exitCode
      return BrowserConnectResult(ok: false, error: "connect Chrome: " & detail, output: trimmed)
    BrowserConnectResult(ok: true, output: trimmed)
  except CatchableError as e:
    BrowserConnectResult(ok: false, error: "connect Chrome: " & e.msg)

proc openBrowserForLogin*(agentDir: string, cfg: BrowserSettings, startURL = ""):
    BrowserActionResult =
  ## Launch Chrome/Edge on the dedicated persistent profile so the user can sign
  ## in once without touching their regular browser profile.
  let baseAgentDir = if agentDir.strip.len > 0: agentDir else: getAgentDir()
  let norm = normalizeBrowserSettings(cfg)
  let urlCheck = validateBrowserStartURL(startURL)
  if not urlCheck.ok:
    return BrowserActionResult(ok: false, error: urlCheck.error)
  let chrome = findChromeExecutable(norm)
  if chrome.len == 0:
    return BrowserActionResult(ok: false,
      error: "Chrome or Edge was not found on this machine. Set browser.executablePath or AGENT_BROWSER_EXECUTABLE_PATH.")
  let profileDir = effectiveBrowserProfileDir(baseAgentDir, norm)
  if not ensurePrivateDir(profileDir):
    return BrowserActionResult(ok: false,
      error: "Failed to create browser profile directory: " & profileDir)
  if not isLocalPortOpen(DedicatedBrowserPort):
    stopAgentBrowserDaemons(baseAgentDir, BrowserSettings(mode: "auto-connect"))
  var args = @[
    "--user-data-dir=" & profileDir,
    "--remote-debugging-port=" & DedicatedBrowserPort,
    "--no-first-run",
    "--no-default-browser-check"
  ]
  if urlCheck.url.len > 0:
    args.add(urlCheck.url)
  let launched = launchDetached(chrome, args)
  BrowserActionResult(ok: launched.ok, error: launched.error)

proc isFilesystemRoot(path: string): bool =
  when defined(windows):
    path == "/" or path == "\\" or
      (path.len == 3 and path[1] == ':' and path[2] in {'/', '\\'})
  else:
    path == "/"

proc resetBrowserProfile*(agentDir: string, cfg: BrowserSettings): BrowserActionResult =
  ## Clear the dedicated persistent browser profile directory.
  let baseAgentDir = if agentDir.strip.len > 0: agentDir else: getAgentDir()
  let norm = normalizeBrowserSettings(cfg)
  if isLocalPortOpen(DedicatedBrowserPort):
    return BrowserActionResult(ok: false,
      error: "Close the Niya browser window before clearing login data.")
  let target = effectiveBrowserProfileDir(baseAgentDir, norm)
  let canon = try: safeCanonicalPath(target) except CatchableError: normalizedPath(target)
  let homeCanon = try: safeCanonicalPath(getHomeDir()) except CatchableError: normalizedPath(getHomeDir())
  let agentCanon = try: safeCanonicalPath(baseAgentDir) except CatchableError: normalizedPath(baseAgentDir)
  if canon.len == 0 or isFilesystemRoot(canon) or
      pathsEqualPlatform(canon, homeCanon) or pathsEqualPlatform(canon, agentCanon):
    return BrowserActionResult(ok: false,
      error: "Refusing to clear an unsafe browser profile directory: " & target)
  if isPathWithinDir(canon, homeCanon) or isPathWithinDir(canon, agentCanon):
    return BrowserActionResult(ok: false,
      error: "Refusing to clear a parent of the home or agent directory: " & target)
  stopAgentBrowserDaemons(baseAgentDir, norm)
  try:
    if dirExists(target):
      removeDir(target)
    elif fileExists(target):
      removeFile(target)
    if not ensurePrivateDir(target):
      return BrowserActionResult(ok: false,
        error: "Failed to recreate browser profile directory: " & target)
    BrowserActionResult(ok: true)
  except CatchableError as e:
    BrowserActionResult(ok: false, error: "Failed to reset browser profile: " & e.msg)

proc openChromeDebugPage*(cfg: BrowserSettings, allowOsc52 = true):
    BrowserDebugResult =
  ## Copy chrome://inspect/#remote-debugging to the clipboard and foreground Chrome.
  let norm = normalizeBrowserSettings(cfg)
  let copyRes = copyToClipboard(ChromeDebugURL, allowOsc52)
  let chrome = findChromeExecutable(norm)
  if chrome.len == 0:
    return BrowserDebugResult(ok: false,
      error: "Chrome or Edge was not found on this machine.",
      copied: copyRes.ok, clipboard: copyRes.methodUsed)
  var launched: tuple[ok: bool, error: string] = (true, "")
  when defined(macosx):
    let bundle = macAppBundlePath(chrome)
    if bundle.len > 0:
      try:
        let p = startProcess("open", args = @["-a", bundle], options = {poUsePath})
        defer:
          try: p.close() except CatchableError: discard
        let code = p.waitForExit(timeout = 5000)
        if code != 0:
          launched = (false, "open exited with code " & $code)
      except CatchableError as e:
        launched = (false, e.msg)
    else:
      launched = launchDetached(chrome, @[])
  else:
    launched = launchDetached(chrome, @[])
  if not launched.ok:
    return BrowserDebugResult(ok: false, error: launched.error,
      copied: copyRes.ok, clipboard: copyRes.methodUsed, chrome: chrome)
  BrowserDebugResult(ok: true, copied: copyRes.ok, clipboard: copyRes.methodUsed, chrome: chrome)
