# OS process sandbox profiles.

import std/os
when defined(macosx) or defined(linux):
  import std/[strutils, tempfiles]
when defined(macosx):
  import std/json
import ./trust
when defined(macosx) or defined(linux):
  from ./config import ProjectConfigDirName

proc configureSandbox*(policy: SecurityPolicy, mode: SandboxMode, scratchDir = "") =
  if mode == sandboxOff:
    return
  when defined(macosx) or defined(linux):
    let workspace = expandFilename(policy.cwd)
    let agentDir = if policy.agentDir.len == 0: ""
      elif dirExists(policy.agentDir): expandFilename(policy.agentDir)
      else: absolutePath(policy.agentDir)
    if agentDir.len > 0 and isPathWithinDir(agentDir, workspace):
      raise newException(IOError, "The sandbox workspace cannot be inside the agent configuration directory")
    var allWorkspaces = @[workspace]
    for rawExtra in policy.additionalWorkspaces:
      if rawExtra.len == 0 or not dirExists(rawExtra): continue
      let extra = expandFilename(rawExtra)
      if agentDir.len > 0 and isPathWithinDir(agentDir, extra):
        raise newException(IOError, "Additional workspace cannot be inside the agent configuration directory: " & extra)
      if extra notin allWorkspaces:
        allWorkspaces.add(extra)
    when defined(macosx):
      let sandboxExe = "/usr/bin/sandbox-exec"
      if not fileExists(sandboxExe):
        raise newException(IOError, "macOS sandbox-exec is unavailable")
    else:
      let sandboxExe = findExe("bwrap")
      if sandboxExe.len == 0:
        raise newException(IOError, "The Linux sandbox requires bubblewrap (bwrap)")
    let scratch = if scratchDir.len > 0: scratchDir
      else: expandFilename(createTempDir("niya-sandbox-", ""))
    if scratchDir.len == 0: setFilePermissions(scratch, {fpUserRead, fpUserWrite, fpUserExec})
    policy.sandboxTempDir = scratch
    policy.sandboxMode = mode
    let rawHome = getHomeDir().strip(leading = false, chars = {'/', '\\'})
    let homeDir = if rawHome.len > 0 and dirExists(rawHome):
        try: expandFilename(rawHome) except OSError: rawHome
      else: rawHome
    var allowedHomeToolDirs: seq[string] = @[]
    var sensitiveReadDirs: seq[string] = @[]
    if homeDir.len > 0 and homeDir != "/":
      for rel in [".local", ".cargo", ".rustup", ".nimble", ".choosenim", ".nvm",
                  ".pyenv", ".rbenv", ".asdf", ".mise", ".bun", "go/bin", ".agents/skills"]:
        let p = homeDir / rel
        if dirExists(p):
          let canon = try: expandFilename(p) except OSError: p
          if agentDir.len == 0 or not isPathWithinDir(agentDir, canon):
            allowedHomeToolDirs.add(canon)
      for rel in [".ssh", ".aws", ".kube", ".gnupg"]:
        let p = homeDir / rel
        if dirExists(p):
          try: sensitiveReadDirs.add(expandFilename(p))
          except OSError: sensitiveReadDirs.add(p)
    let agentSkillsDir = if agentDir.len > 0: agentDir / "skills" else: ""
    let hasAgentSkills = agentSkillsDir.len > 0 and dirExists(agentSkillsDir)
    var spillReadDirs: seq[string] = @[]
    for rawSpill in niyaOutputTempDirs():
      if rawSpill.len > 0 and dirExists(rawSpill):
        let canonSpill = try: expandFilename(rawSpill) except OSError: rawSpill
        if canonSpill notin spillReadDirs:
          spillReadDirs.add(canonSpill)
    when defined(macosx):
      policy.sandboxKind = sbSeatbelt
      # Seatbelt uses last-match-wins: deny $HOME reads broadly first, then selectively
      # allow workspace, scratch, and read-only toolchain dirs, then explicitly deny secrets/agentDir.
      var profile = "(version 1) (allow default) (deny network*) (deny file-write*) "
      if homeDir.len > 0 and homeDir != "/":
        profile.add("(deny file-read* (subpath " & escapeJson(homeDir) & ")) ")
        var ancestorDirs: seq[string] = @[]
        proc addHomeAncestors(target: string) =
          if target.len == 0 or not isPathWithinDir(homeDir, target):
            return
          var cur = parentDir(target)
          while cur.len > 0 and isPathWithinDir(homeDir, cur):
            if cur notin ancestorDirs:
              ancestorDirs.add(cur)
            if cur == homeDir:
              break
            let parent = parentDir(cur)
            if parent == cur:
              break
            cur = parent
        for wsRoot in allWorkspaces:
          addHomeAncestors(wsRoot)
        addHomeAncestors(scratch)
        for tdir in allowedHomeToolDirs:
          addHomeAncestors(tdir)
        if hasAgentSkills:
          addHomeAncestors(agentSkillsDir)
        for sdir in spillReadDirs:
          addHomeAncestors(sdir)
        for adir in ancestorDirs:
          profile.add("(allow file-read-metadata (literal " & escapeJson(adir) & ")) ")
        for tdir in allowedHomeToolDirs:
          profile.add("(allow file-read* (subpath " & escapeJson(tdir) & ")) ")
      for wsRoot in allWorkspaces:
        profile.add("(allow file-read* (subpath " & escapeJson(wsRoot) & ")) ")
      for sdir in spillReadDirs:
        profile.add("(allow file-read* (subpath " & escapeJson(sdir) & ")) ")
      profile.add("(allow file-read* (subpath " & escapeJson(scratch) & ")) ")
      profile.add("(allow file-write-data (literal \"/dev/null\")) ")
      profile.add("(allow file-write* (subpath " & escapeJson(scratch) & ")) ")
      if mode == sandboxWorkspaceWrite:
        profile.add("(allow file-read* file-write* (literal \"/dev/ptmx\") (regex #\"^/dev/ttys[0-9]+$\")) ")
        for wsRoot in allWorkspaces:
          profile.add("(allow file-write* (subpath " & escapeJson(wsRoot) & ")) ")
        # Emit denials after all workspace grants, including overlapping --add-dir roots.
        for wsRoot in allWorkspaces:
          profile.add("(deny file-write* (subpath " & escapeJson(wsRoot / ProjectConfigDirName) & ")) ")
          profile.add("(deny file-write* (subpath " & escapeJson(wsRoot / ".git" / "hooks") & ")) ")
          profile.add("(deny file-write* (literal " & escapeJson(wsRoot / ".git" / "config") & ")) ")
          profile.add("(deny file-write* (literal " & escapeJson(wsRoot / ".git" / "config.worktree") & ")) ")
        if homeDir.len > 0:
          profile.add("(deny file-write* (literal " & escapeJson(homeDir / ".gitconfig") & ")) ")
          profile.add("(deny file-write* (subpath " & escapeJson(homeDir / ".config" / "git") & ")) ")
      if agentDir.len > 0:
        profile.add("(deny file-read* file-write* (subpath " & escapeJson(agentDir) & ")) ")
      if hasAgentSkills:
        profile.add("(allow file-read* (subpath " & escapeJson(agentSkillsDir) & ")) ")
      for sdir in sensitiveReadDirs:
        var insideAny = false
        for wsRoot in allWorkspaces:
          if isPathWithinDir(sdir, wsRoot): insideAny = true
        if not insideAny:
          profile.add("(deny file-read* file-write* (subpath " & escapeJson(sdir) & ")) ")
      if homeDir.len > 0 and fileExists(homeDir / ".netrc"):
        let netrc = try: expandFilename(homeDir / ".netrc") except OSError: homeDir / ".netrc"
        profile.add("(deny file-read* file-write* (literal " & escapeJson(netrc) & ")) ")
      policy.sandboxWrap = proc(exe: string, args: seq[string], cwd: string): tuple[exe: string, args: seq[string]] =
        (sandboxExe, @["-p", profile, exe] & args)
    else:
      policy.sandboxKind = sbBubblewrap
      policy.sandboxWrap = proc(exe: string, args: seq[string], cwd: string): tuple[exe: string, args: seq[string]] =
        # Use strict --unshare-user (fail closed rather than silently degrading user namespace isolation).
        var wrap = @["--die-with-parent", "--unshare-user", "--unshare-ipc", "--unshare-pid", "--unshare-net", "--ro-bind", "/", "/",
          "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--tmpfs", "/run"]
        let maskHome = homeDir.len > 0 and homeDir != "/" and dirExists(homeDir) and homeDir notin allWorkspaces
        if maskHome:
          # Mount an empty tmpfs over $HOME first (writable while bwrap creates nested mountpoints,
          # then remounted read-only below) so host dotfiles/secrets are hidden by default.
          wrap.add(["--tmpfs", homeDir])
          for tdir in allowedHomeToolDirs:
            if dirExists(tdir):
              wrap.add(["--ro-bind", tdir, tdir])
        for wsRoot in allWorkspaces:
          wrap.add([(if mode == sandboxReadOnly: "--ro-bind" else: "--bind"), wsRoot, wsRoot])
        if mode == sandboxWorkspaceWrite:
          for wsRoot in allWorkspaces:
            for protected in [wsRoot / ProjectConfigDirName, wsRoot / ".git" / "hooks",
                              wsRoot / ".git" / "config", wsRoot / ".git" / "config.worktree"]:
              if (dirExists(protected) or fileExists(protected)) and
                  not symlinkExists(protected) and isPathWithinDir(wsRoot, protected):
                wrap.add(["--ro-bind", protected, protected])
        wrap.add(["--bind", scratch, scratch])
        for sdir in spillReadDirs:
          if dirExists(sdir) and not isPathWithinDir(scratch, sdir):
            wrap.add(["--ro-bind", sdir, sdir])
        proc visibleInSandbox(path: string): bool =
          if not maskHome or not isPathWithinDir(homeDir, path): return true
          for root in allWorkspaces:
            if isPathWithinDir(root, path): return true
          for root in allowedHomeToolDirs:
            if isPathWithinDir(root, path): return true
        if agentDir.len > 0 and dirExists(agentDir) and visibleInSandbox(agentDir):
          wrap.add(["--tmpfs", agentDir, "--remount-ro", agentDir])
          if hasAgentSkills:
            wrap.add(["--ro-bind", agentSkillsDir, agentSkillsDir])
        for sdir in sensitiveReadDirs:
          if dirExists(sdir) and visibleInSandbox(sdir):
            wrap.add(["--tmpfs", sdir, "--remount-ro", sdir])
        let netrc = homeDir / ".netrc"
        if fileExists(netrc) and visibleInSandbox(netrc):
          wrap.add(["--ro-bind", "/dev/null", netrc])
        if maskHome:
          wrap.add(["--remount-ro", homeDir])
        wrap.add(["--chdir", cwd, "--", exe])
        (sandboxExe, wrap & args)
  else:
    raise newException(IOError, "Restricted subprocess execution is unavailable on this platform")

proc closeSandbox*(policy: SecurityPolicy) =
  if not policy.isNil and policy.sandboxTempDir.len > 0:
    try: removeDir(policy.sandboxTempDir)
    except OSError: discard
    policy.sandboxTempDir = ""
