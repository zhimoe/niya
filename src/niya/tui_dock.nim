# Interactive Docked TUI (persistent bottom input bar, live status border, searchable /model selector, streaming Markdown).

import std/[atomics, base64, json, monotimes, options, os, sets, strutils, tables, tempfiles, times]
when not defined(windows):
  from std/posix import SIGTERM, SIGHUP, exitnow, signal
from std/unicode import toLower
import ./[types, config, trust, provider, tools, skills, session, agent, brand, event_json, terminal_io, keybindings, editor, markdown, viewport, file_preview, utf8, program_status, workspace_diff, subagents, session_ops, shell_tasks]

type
  DraftImage* = object
    id*: int
    name*: string
    bytes: int
    image: ContentBlock
    preview*: seq[string]
    previewLoaded: bool

  DockViewport* = ref object
    rt*: AgentRuntime
    remoteStatus*: EditorStatusInfo
    ed*: InputEditor
    transcript*: Transcript
    followUpKeys*: set[KeyKind]
    gitBranch*: string
    workingPhase: string
    workingDetail: string
    delayedHint: string
    hintUntil, batchStarted: MonoTime
    commandLines: int
    batchActive: bool
    workingStarted*: MonoTime
    thoughtStarted: MonoTime
    drawnWorkingTick: int64
    contextPct*: int
    activeTailLines*: seq[string]
    queuedShellCommands*: seq[string]
    shellTasksOpen*, shellTaskLogOpen*: bool
    shellTaskIndex*, shellTaskSelectedId*, shellTaskLogScrollUp*, drawnShellTaskCount: int
    shellTaskNotice*: string
    nextShellTaskPaint: MonoTime
    draftImages*: seq[DraftImage]
    nextImageId: int
    attachmentIndex*: int
    mouseSelection*: Option[ScreenSelection]
    drawnFrame: seq[string]
    drawnCaret: EditorCaret
    drawnSize*: tuple[cols: int, rows: int]
    drawnHistory: HistoryView
    preview*: FilePreviewState
    drawnLayout: ScreenLayout
    mousePressPoint: ScreenPoint
    selectingHistory, dragging: bool
    dragPoint: ScreenPoint
    nextDragScroll: MonoTime
    paintPending*: bool
    nextPaint*: MonoTime
    pendingKey: Option[KeyEvent]
    programStatus*: ProgramStatusReporter
    bannerActive*: bool
    suspended*: bool
    fullScreen*: bool

var activeTurnRunning*: Atomic[bool]
var sigintAbortRequested*: Atomic[bool]
var sigintCount*: Atomic[int]
var sigintExitRequested*: Atomic[bool]

when not defined(windows):
  proc handleTermSignal(sig: cint) {.noconv.} =
    # Async-signal-safe: immediately restore terminal modes and request graceful exit;
    # a second termination signal exits immediately so stuck processes cannot hang.
    let first = not sigintExitRequested.exchange(true, moAcquireRelease)
    sigintAbortRequested.store(true, moRelease)
    if not first or sig == SIGHUP:
      resetTerminalEmergency()
      exitnow(128 + sig)

proc installCtrlCHandler*() =
  activeTurnRunning.store(false, moRelaxed)
  sigintAbortRequested.store(false, moRelaxed)
  sigintCount.store(0, moRelaxed)
  sigintExitRequested.store(false, moRelaxed)
  when not defined(windows):
    discard posix.signal(SIGTERM, handleTermSignal)
    discard posix.signal(SIGHUP, handleTermSignal)
  setControlCHook(proc() {.noconv.} =
    if activeTurnRunning.load(moAcquire) and not sigintAbortRequested.exchange(true, moAcquireRelease):
      sigintCount.store(0, moRelease)
    else:
      let count = sigintCount.fetchAdd(1, moAcquireRelease) + 1
      if count == 2:
        # Request graceful exit so defer blocks still release session locks, MCP, and sandbox scratch.
        sigintExitRequested.store(true, moRelease)
        sigintAbortRequested.store(true, moRelease)
      elif count >= 3:
        when not defined(windows):
          resetTerminalEmergency()
          exitnow(130)
        else:
          resetTerminalEmergency()
          quit(130)
  )

# Git branch & editor command / model autocomplete helpers

proc detectGitBranch*(cwd: string): string =
  ## Fast `.git/HEAD` check without spawning git subprocesses.
  var cur = normalizedPath(cwd)
  while cur.len > 0:
    let gitEntry = cur / ".git"
    if dirExists(gitEntry) and fileExists(gitEntry / "HEAD"):
      try:
        let headTxt = readFile(gitEntry / "HEAD").strip()
        if headTxt.startsWith("ref: refs/heads/"):
          return headTxt[16 .. ^1]
        if headTxt.len >= 7:
          return headTxt[0 ..< 7]
      except CatchableError:
        discard
      break
    elif fileExists(gitEntry):
      try:
        let first = readFile(gitEntry).strip()
        if first.startsWith("gitdir:"):
          let gdir = resolvePathFrom(first[7 .. ^1].strip(), cur)
          if fileExists(gdir / "HEAD"):
            let headTxt = readFile(gdir / "HEAD").strip()
            if headTxt.startsWith("ref: refs/heads/"):
              return headTxt[16 .. ^1]
            if headTxt.len >= 7:
              return headTxt[0 ..< 7]
      except CatchableError:
        discard
      break
    let p = parentDir(cur)
    if p == cur or p.len == 0:
      break
    cur = p
  ""

type
  SlashCommandGroup* = enum
    scgSession = "Session"
    scgWork = "Coding & Tasks"
    scgModel = "Model & Mode"
    scgTools = "Tools & Extensions"
    scgSystem = "View & System"

  BuiltinSlashSpec* = object
    name*: string
    aliases*: seq[string]
    argumentHint*: string
    group*: SlashCommandGroup
    summary*: string
    details*: seq[string]

const
  HelpGroupOrder* = [scgSession, scgWork, scgModel, scgTools, scgSystem]

  BuiltinSlashSpecs*: seq[BuiltinSlashSpec] = @[
    BuiltinSlashSpec(
      name: "model",
      argumentHint: "[default|provider/model]",
      group: scgModel,
      summary: "Search/switch model or save default (/model default [provider/model])",
      details: @[
        "/model                    Open interactive model picker (Ctrl+S saves default)",
        "/model <provider/id>      Switch directly; supports optional :thinking suffix",
        "/model default [prov/id]  Save active or specified model as default in settings.json"
      ]
    ),
    BuiltinSlashSpec(
      name: "mode",
      argumentHint: "[status|auto|yolo]",
      group: scgModel,
      summary: "View or switch permission mode (Shift+Tab toggles)",
      details: @[
        "/mode                     Open permission mode picker",
        "/mode status              Show active permission mode",
        "/mode auto|yolo           Switch mode (yolo still enforces deny rules, protected paths, and sandbox)"
      ]
    ),
    BuiltinSlashSpec(
      name: "thinking",
      aliases: @["effort"],
      argumentHint: "[level]",
      group: scgModel,
      summary: "Set reasoning effort (off, minimal, low, medium, high, xhigh, max)",
      details: @[
        "/thinking                 Pick a supported reasoning level for the current model",
        "/effort <level>           Alias for /thinking (off, minimal, low, medium, high, xhigh, max)"
      ]
    ),
    BuiltinSlashSpec(
      name: "plan",
      argumentHint: "[action|task]",
      group: scgWork,
      summary: "Read-only Plan Mode, approve, hand off, or view saved plan",
      details: @[
        "/plan                     Toggle read-only Plan Mode",
        "/plan <task>              Enter Plan Mode and draft an implementation plan",
        "/plan show                Display the current draft or approved plan",
        "/plan approve             Exit Plan Mode and execute the drafted plan here",
        "/plan handoff [notes]     Start a fresh session with the approved plan",
        "/plan off                 Exit Plan Mode and restore write tools"
      ]
    ),
    BuiltinSlashSpec(
      name: "changes",
      group: scgWork,
      summary: "Show modified/untracked workspace files and diff summary"
    ),
    BuiltinSlashSpec(
      name: "diff",
      group: scgWork,
      summary: "Show staged, unstaged, and untracked workspace changes"
    ),
    BuiltinSlashSpec(
      name: "review",
      argumentHint: "[base-ref]",
      group: scgWork,
      summary: "Run read-only code review on current diff or base ref",
      details: @[
        "/review                   Review current workspace diff in read-only mode",
        "/review <base-ref>        Review changes against a Git ref or branch"
      ]
    ),
    BuiltinSlashSpec(
      name: "btw",
      argumentHint: "<question>",
      group: scgWork,
      summary: "Ask a standalone side question without modifying session history"
    ),
    BuiltinSlashSpec(
      name: "new",
      group: scgSession,
      summary: "Start a brand-new session"
    ),
    BuiltinSlashSpec(
      name: "resume",
      argumentHint: "[--all|query]",
      group: scgSession,
      summary: "Pick and resume a saved session (--all or query across workspaces)",
      details: @[
        "/resume                   Browse saved sessions in the current workspace (Ctrl+A toggles all)",
        "/resume --all             Browse saved sessions across all workspaces (Ctrl+A toggles current)",
        "/resume <query>           Search and pick matching sessions across workspaces"
      ]
    ),
    BuiltinSlashSpec(
      name: "rewind",
      argumentHint: "[preview|entryId|recover]",
      group: scgSession,
      summary: "Rewind conversation branch and/or tracked files (with diff preview)",
      details: @[
        "/rewind [entryId]         Pick or target an entry to restore conversation and/or files",
        "/rewind preview [entryId] Non-mutating diff preview and conflict check",
        "/rewind recover           Reconcile an interrupted rewind journal interactively",
        "/rewind resume|rollback|clear [--force]  Resume, undo, or dismiss a pending rewind journal"
      ]
    ),
    BuiltinSlashSpec(
      name: "checkpoint",
      argumentHint: "<export|import> <dir>",
      group: scgSession,
      summary: "Export or import a portable redacted session checkpoint"
    ),
    BuiltinSlashSpec(
      name: "tree",
      group: scgSession,
      summary: "Navigate session tree and switch branches"
    ),
    BuiltinSlashSpec(
      name: "fork",
      argumentHint: "[entryId]",
      group: scgSession,
      summary: "Fork conversation into a new session"
    ),
    BuiltinSlashSpec(
      name: "compact",
      group: scgSession,
      summary: "Summarize older turns to free context tokens"
    ),
    BuiltinSlashSpec(
      name: "clear",
      group: scgSession,
      summary: "Reset to a clean root branch in the current session"
    ),
    BuiltinSlashSpec(
      name: "search",
      argumentHint: "[--all] [query]",
      group: scgSession,
      summary: "Search this conversation or all workspace sessions",
      details: @[
        "/search [query]           Search messages in the current conversation",
        "/search --all [query]     Search and resume across all workspace sessions"
      ]
    ),
    BuiltinSlashSpec(
      name: "name",
      aliases: @["rename"],
      argumentHint: "<title>",
      group: scgSession,
      summary: "Set display title for the current session"
    ),
    BuiltinSlashSpec(
      name: "export",
      argumentHint: "[path]",
      group: scgSession,
      summary: "Export session transcript as .html, .md, or .jsonl"
    ),
    BuiltinSlashSpec(
      name: "session",
      group: scgSession,
      summary: "Show session ID, file path, entry count, tokens, and cost"
    ),
    BuiltinSlashSpec(
      name: "tasks",
      argumentHint: "[run|list|log|stop]",
      group: scgWork,
      summary: "Run and inspect background shell tasks",
      details: @[
        "/tasks                    Open interactive background task browser (fullscreen)",
        "/tasks list               Print background shell tasks for this workspace",
        "/tasks run <command>      Start a detached background shell task",
        "/tasks log <id>           Show recent redacted log output for task <id>",
        "/tasks stop <id>          Stop running task <id>"
      ]
    ),
    BuiltinSlashSpec(
      name: "agents",
      argumentHint: "[action]",
      group: scgWork,
      summary: "Inspect, message, steer, answer, stop, or merge subagents",
      details: @[
        "/agents [list]            List subagents, statuses, worktrees, and pending questions",
        "/agents send <id> <task>  Send a follow-up task to an idle subagent",
        "/agents steer <id> <text> Steer a running subagent at its next step boundary",
        "/agents answer <id> <text> Answer a pending ask_parent question",
        "/agents report <id>       Show the latest status or report from a subagent",
        "/agents merge|discard <id> Merge (--no-ff) or discard an isolated worktree",
        "/agents stop <id>         Cancel a running subagent (requires --subagents to spawn)"
      ]
    ),
    BuiltinSlashSpec(
      name: "goal",
      argumentHint: "[--verify <cmd>] [--cycles N] [--budget $] <cond>|status|stop",
      group: scgWork,
      summary: "Arm or control a verified autonomous completion goal",
      details: @[
        "/goal [status]            Show current goal status, cycles, and last verifier check",
        "/goal [--verify \"<cmd>\"] [--cycles N] [--budget X] <condition>  Arm goal and run",
        "/goal stop|cancel|pause|resume  Control active goal"
      ]
    ),
    BuiltinSlashSpec(
      name: "memory",
      argumentHint: "[list|add <text>|delete <id>]",
      group: scgTools,
      summary: "Manage cross-session personal memories (secrets rejected automatically)"
    ),
    BuiltinSlashSpec(
      name: "shell",
      aliases: @["pty"],
      argumentHint: "[command]",
      group: scgWork,
      summary: "Temporarily hand the terminal to an interactive shell or TTY command"
    ),
    BuiltinSlashSpec(
      name: "login",
      argumentHint: "[provider]",
      group: scgModel,
      summary: "Save API key (!command or $ENV_VAR) into auth.json"
    ),
    BuiltinSlashSpec(
      name: "logout",
      argumentHint: "[provider]",
      group: scgModel,
      summary: "Remove stored provider credential from auth.json"
    ),
    BuiltinSlashSpec(
      name: "tools",
      argumentHint: "[+name|-name]",
      group: scgTools,
      summary: "List active tools or enable/disable tools"
    ),
    BuiltinSlashSpec(
      name: "mcp",
      argumentHint: "[action]",
      group: scgTools,
      summary: "Inspect, reconnect, sign in, or toggle MCP servers",
      details: @[
        "/mcp [list]               List configured MCP servers, transport, state, and tool counts",
        "/mcp reconnect            Reload config and reconnect MCP servers",
        "/mcp login|logout <srv>   Run or clear OAuth login for an HTTP MCP server",
        "/mcp enable|disable <srv> [tool]  Enable or disable an MCP server or specific tool"
      ]
    ),
    BuiltinSlashSpec(
      name: "skills",
      group: scgTools,
      summary: "List discovered Agent Skills (invoke via /skill:<name>)"
    ),
    BuiltinSlashSpec(
      name: "prompts",
      group: scgTools,
      summary: "List discovered Markdown prompt templates (invoke via /<name>)"
    ),
    BuiltinSlashSpec(
      name: "add-dir",
      argumentHint: "[path]",
      group: scgTools,
      summary: "List or authorize additional workspace root directories"
    ),
    BuiltinSlashSpec(
      name: "reload",
      group: scgTools,
      summary: "Reload settings, models, skills, prompts, and MCP"
    ),
    BuiltinSlashSpec(
      name: "status",
      group: scgSystem,
      summary: "Show workspace, context, token usage, memory, and runtime status"
    ),
    BuiltinSlashSpec(
      name: "usage",
      aliases: @["cost"],
      group: scgSystem,
      summary: "Show session token usage, cache hits, and cost breakdown"
    ),
    BuiltinSlashSpec(
      name: "doctor",
      group: scgSystem,
      summary: "Run environment, TLS, sandbox, git, and auth diagnostics"
    ),
    BuiltinSlashSpec(
      name: "copy",
      argumentHint: "[last|code|diff|<N>]",
      group: scgSystem,
      summary: "Copy last reply, fenced code block, or edit diff",
      details: @[
        "/copy [last]              Copy the last assistant reply",
        "/copy code                Pick and copy a fenced code block from the last reply",
        "/copy <N>                 Copy the Nth fenced code block (1-based)",
        "/copy diff                Copy the most recent edit diff"
      ]
    ),
    BuiltinSlashSpec(
      name: "paste",
      argumentHint: "[clear]",
      group: scgSystem,
      summary: "Attach clipboard PNG (Ctrl+V) or clear draft images"
    ),
    BuiltinSlashSpec(
      name: "expand",
      argumentHint: "[last|all|collapse]",
      group: scgSystem,
      summary: "Expand or collapse transcript details (Ctrl+O)"
    ),
    BuiltinSlashSpec(
      name: "trust",
      argumentHint: "[status|allow|deny]",
      group: scgSystem,
      summary: "Inspect or update project trust in trust.json"
    ),
    BuiltinSlashSpec(
      name: "hotkeys",
      aliases: @["keys"],
      group: scgSystem,
      summary: "Show all keyboard shortcuts for the TUI editor"
    ),
    BuiltinSlashSpec(
      name: "help",
      aliases: @["?"],
      argumentHint: "[group|command]",
      group: scgSystem,
      summary: "Show command overview, or details for a group or command",
      details: @[
        "/help                     Show all built-in commands and essential shortcuts",
        "/help <command>           Show full subcommands and aliases for a command",
        "/help <group>             Show detailed group help: sessions, coding, models, extensions, system, shortcuts"
      ]
    ),
    BuiltinSlashSpec(
      name: "quit",
      aliases: @["exit", "q"],
      group: scgSystem,
      summary: "Exit niya"
    )
  ]

proc buildSlashCommandDefs*(rt: AgentRuntime): seq[SlashCommandDef] =
  ## Assemble built-in slash commands, `/skill:<name>` skills, and `/<template>` prompt templates for autocomplete.
  result = @[]
  for spec in BuiltinSlashSpecs:
    result.add(SlashCommandDef(
      name: spec.name,
      argumentHint: spec.argumentHint,
      description: spec.summary,
      source: "builtin"
    ))
  if rt.cfg.settings.enableSkillCommands:
    for sk in rt.skills:
      result.add(SlashCommandDef(
        name: "skill:" & sk.name,
        argumentHint: "[args]",
        description: sk.description,
        source: "skill"
      ))
  for tpl in rt.promptTemplates:
    result.add(SlashCommandDef(
      name: tpl.name,
      argumentHint: tpl.argumentHint,
      description: "[prompt] " & tpl.description,
      source: "prompt"
    ))

proc buildModelAutocompleteItems*(rt: AgentRuntime): seq[AutocompleteItem] =
  ## Build inline `/model <Tab>` autocomplete items from configured providers (plus built-ins).
  let entries = rt.providerRegistry.listSelectableModels(rt.cfg, rt.cliApiKey, includeUnconfigured = true)
  for (m, isCfg) in entries:
    let full = m.provider & "/" & m.id
    let tag = if isCfg: "" else: " (no key)"
    result.add(AutocompleteItem(
      display: full,
      insertText: full,
      description: m.name & " · ctx " & formatCompactCount(m.contextWindow) & tag,
      isDirectory: false,
      score: (if isCfg: 100 else: 10)
    ))

proc buildEditorStatus*(rt: AgentRuntime, gitBranch: string, workingStatus = "", contextPct = -1,
                        pendingImageCount = 0): EditorStatusInfo =
  let snap = rt.statusSnapshot()
  let u = snap.totalUsage
  let isSub = snap.oauthBacked

  let (steering, followUp) = rt.queuedTexts()
  var queued = steering
  for item in followUp: queued.add(item)

  var badges: seq[string] = @[]
  if pendingImageCount > 0:
    badges.add("[+" & $pendingImageCount & " img]")
  if snap.sessionName.len > 0:
    badges.add(snap.sessionName)
  let displaySessionName = badges.join(" ")
  let modeName = if snap.planMode: "plan" else: $snap.securityMode

  let subMgr = rt.getSubagentManager()
  let (runningSubs, waitingSubs) = if subMgr.isNil: (0, 0) else: subMgr.statusCounts()

  EditorStatusInfo(
    cwd: rt.cfg.cwd,
    gitBranch: gitBranch,
    sessionName: displaySessionName,
    modelLabel: snap.model.id,
    modeLabel: modeName,
    thinkingLabel: (if snap.model.reasoning: $snap.thinkingLevel else: "off"),
    contextPct: (if contextPct >= 0: contextPct else: snap.contextPct),
    contextWindow: snap.model.contextWindow,
    inputTokens: u.inputTokens,
    outputTokens: u.outputTokens,
    cacheReadTokens: u.cacheReadTokens,
    totalTokens: u.totalTokens,
    costUsd: u.costTotal,
    isSubscription: isSub,
    workingStatus: workingStatus,
    queuedMessages: queued,
    hasFollowUpQueued: followUp.len > 0,
    runningShellTasks: rt.shellTasks.runningCount(),
    runningSubagents: runningSubs,
    waitingSubagents: waitingSubs,
    goalActive: snap.goalActive,
    goalCyclesDone: snap.goalCyclesDone,
    goalMaxCycles: snap.goalMaxCycles
  )

# Persistent Docked Viewport Manager (keeps input box + status footer anchored at bottom at all times)

proc newDockViewport*(rt: AgentRuntime, ed: InputEditor, noAltScreen = false): DockViewport =
  DockViewport(
    rt: rt,
    ed: ed,
    transcript: newTranscript(),
    attachmentIndex: -1,
    preview: newFilePreviewState(),
    followUpKeys: loadFollowUpKeys(rt.cfg.agentDir),
    gitBranch: detectGitBranch(rt.cfg.cwd),
    fullScreen: not noAltScreen and supportsFullScreen()
  )

proc isDockedActive*(vp: DockViewport): bool =
  not vp.isNil and vp.fullScreen and not vp.suspended

proc previewOpen*(vp: DockViewport): bool =
  not vp.isNil and not vp.preview.isNil and vp.preview.open

proc viewportCwd(vp: DockViewport): string =
  if not vp.isNil and not vp.rt.isNil: vp.rt.cfg.cwd else: ""

proc setWorkingStatus*(vp: DockViewport, phase = "", detail = "") =
  vp.workingPhase = phase
  vp.workingDetail = detail
  vp.batchActive = false
  vp.delayedHint = ""
  vp.commandLines = 0

const FrameIntervalMs = 17

const ThinkingFrameMs = 100

proc oneLine*(text: string): string =
  fitScreenRow(strutils.splitWhitespace(stripAnsi(text)).join(" "), high(int))

proc thoughtPreview(text: string): string =
  # Limit the text examined on every stream delta. The full text is kept for expansion.
  let start = utf8BoundaryBefore(text, max(0, text.len - 512))
  oneLine(text[start .. ^1])

proc thoughtCaption(preview: string, width: int, elapsedMs = -1'i64, mark = "✧"): string =
  var label = mark & " Thought"
  if elapsedMs >= 60_000:
    label.add(" for " & $(elapsedMs div 60_000) & "m " & $(elapsedMs div 1000 mod 60) & "s")
  elif elapsedMs >= 0:
    label.add(" for " & $(elapsedMs div 1000) & "." & $(elapsedMs div 100 mod 10) & "s")
  result = styleBrand(label)
  let room = width - visibleWidth(label) - 3
  if room > 0 and preview.len > 0:
    let cols = visibleWidth(preview)
    let detail = if cols > room:
      truncateVisible("…" & selectScreenCells(preview, cols - room + 1, cols), room, ellipsis = "")
    else: preview
    result.add(styleMuted(" (" & detail & ")"))

proc workingTick(vp: DockViewport): int64 =
  if vp.workingPhase.len == 0: return 0
  if vp.workingPhase == "Thought":
    return (getMonoTime() - vp.thoughtStarted).inMilliseconds div ThinkingFrameMs
  let elapsed = getMonoTime() - vp.workingStarted
  elapsed.inMilliseconds div ThinkingFrameMs

proc formatWorkingStatus(vp: DockViewport, tick: int64, width: int): string =
  if vp.workingPhase.len == 0:
    return ""
  if vp.workingPhase == "Interrupting":
    return styleWarning("Interrupting…")
  if vp.workingPhase == "Thought":
    return thoughtCaption(vp.workingDetail, width, tick * ThinkingFrameMs,
      ThinkingFrames[tick mod ThinkingFrames.len])
  let now = getMonoTime()
  let seconds = if vp.batchActive: (now - vp.batchStarted).inSeconds
    else: tick * ThinkingFrameMs div 1000
  if vp.delayedHint.len > 0 and now >= vp.hintUntil:
    vp.workingDetail = move(vp.delayedHint)
    vp.hintUntil = now + initDuration(milliseconds = 550)
  let heartbeat = if seconds >= 2 and vp.commandLines > 0:
      " · " & $vp.commandLines & (if vp.commandLines == 1: " line" else: " lines")
    else: ""
  let mark = ThinkingFrames[tick mod ThinkingFrames.len]
  let interruptHint = if not activeTurnRunning.load(moAcquire): "" else: " · Esc to interrupt"
  styleBrand(mark & " " & vp.workingPhase) & styleMuted(" (" & $seconds & "s" & heartbeat & interruptHint & ")" &
    (if vp.workingDetail.len > 0: " · " & vp.workingDetail else: ""))

proc currentWorkingStatus*(vp: DockViewport, width = 100): string =
  vp.formatWorkingStatus(vp.workingTick(), width)

proc printAboveDock*(vp: DockViewport, text: string)

proc isSlashCommandInput*(line: string): bool =
  ## Return true only for single-line `/command` inputs, never for filesystem paths like `/var/folders/...`.
  let trimmed = line.strip()
  if trimmed.len == 0 or '\n' in trimmed or not trimmed.startsWith("/"):
    return false
  let spIdx = trimmed.find({' ', '\t'})
  let cmd = if spIdx < 0: trimmed else: trimmed[0 ..< spIdx]
  if cmd.len < 2:
    return false
  let rest = cmd[1 .. ^1]
  if '/' in rest or '\\' in rest:
    return false
  rest != "." and rest != ".."

proc formatImageChip*(id: int): string =
  "[Image #" & $id & "]"

proc formatImageBadges*(images: openArray[DraftImage]): string =
  var parts: seq[string] = @[]
  for idx, img in images:
    let id = if img.id > 0: img.id else: idx + 1
    parts.add(formatImageChip(id))
  parts.join(" ")

proc parseImageChipAt*(text: string, pos: int): tuple[tokLen: int, id: int] =
  if pos < 0 or pos + 9 >= text.len or not text.continuesWith("[Image #", pos):
    return (0, 0)
  let closePos = text.find(']', start = pos + 8)
  if closePos <= pos + 8:
    return (0, 0)
  let digits = text[pos + 8 ..< closePos]
  for ch in digits:
    if ch notin {'0'..'9'}:
      return (0, 0)
  try:
    let id = parseInt(digits)
    if id <= 0: return (0, 0)
    return (closePos - pos + 1, id)
  except ValueError:
    return (0, 0)

proc findImageChipIds*(text: string): seq[int] =
  var i = 0
  while i < text.len:
    let (tokLen, id) = parseImageChipAt(text, i)
    if tokLen > 0:
      result.add(id)
      i += tokLen
    else:
      inc i

proc stripImageChips*(text: string, targetId = 0): string =
  var i = 0
  while i < text.len:
    let (tokLen, id) = parseImageChipAt(text, i)
    if tokLen > 0 and (targetId == 0 or id == targetId):
      i += tokLen
      if i < text.len and text[i] == ' ':
        inc i
    else:
      result.add(text[i])
      inc i
  result = result.strip()

proc hexDigitValue(c: char): int =
  case c
  of '0'..'9': ord(c) - ord('0')
  of 'a'..'f': ord(c) - ord('a') + 10
  of 'A'..'F': ord(c) - ord('A') + 10
  else: -1

proc percentDecodePath(s: string): string =
  var i = 0
  while i < s.len:
    if s[i] == '%' and i + 2 < s.len:
      let hi = hexDigitValue(s[i + 1])
      let lo = hexDigitValue(s[i + 2])
      if hi >= 0 and lo >= 0:
        result.add(chr((hi shl 4) or lo))
        i += 3
        continue
    result.add(s[i])
    inc i

proc unescapeShellPath(s: string): string =
  if '\\' notin s:
    return s
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len and s[i + 1] in {' ', '(', ')', '\'', '"', '\\', '&', ';'}:
      inc i
    result.add(s[i])
    inc i

proc isDroppedAbsolutePath(path: string): bool =
  when defined(windows):
    path.startsWith("\\\\") or path.startsWith("//") or
      (path.len >= 3 and path[0] in {'A'..'Z', 'a'..'z'} and path[1] == ':' and path[2] in {'/', '\\'})
  else:
    path.startsWith('/')

proc normalizeDroppedImageCandidate(raw: string): string =
  var s = raw.strip()
  if s.len == 0 or '\0' in s:
    return ""
  if s.len >= 2 and ((s[0] == '\'' and s[^1] == '\'') or (s[0] == '"' and s[^1] == '"')):
    s = s[1 .. ^2]
  else:
    s = unescapeShellPath(s)
  if s.toLowerAscii().startsWith("file://"):
    var rest = s[7 .. ^1]
    if rest.toLowerAscii().startsWith("localhost/"):
      rest = rest[9 .. ^1]
    s = percentDecodePath(rest)
  if not isDroppedAbsolutePath(s) or detectPromptImageMime(s).len == 0:
    return ""
  s

proc tokenizePasteSegments(s: string): seq[tuple[raw: string, isWs: bool]] =
  var i = 0
  while i < s.len:
    if s[i] in {' ', '\t', '\n', '\r'}:
      let start = i
      while i < s.len and s[i] in {' ', '\t', '\n', '\r'}:
        inc i
      result.add((s[start ..< i], true))
      continue
    let start = i
    var quote = '\0'
    while i < s.len:
      let ch = s[i]
      if quote != '\0':
        if ch == quote: quote = '\0'
        elif ch == '\\' and quote == '"' and i + 1 < s.len: inc i
        inc i
        continue
      if ch == '\\' and i + 1 < s.len:
        i += 2
        continue
      if ch in {'\'', '"'}:
        quote = ch
        inc i
        continue
      if ch in {' ', '\t', '\n', '\r'}:
        break
      inc i
    result.add((s[start ..< i], false))

proc droppedImagePaths*(paste: string): seq[string] =
  let input = paste.strip()
  if input.len == 0 or '\0' in input:
    return
  let single = normalizeDroppedImageCandidate(input)
  if single.len > 0 and fileExists(single):
    return @[single]
  for seg in tokenizePasteSegments(paste):
    if seg.isWs: continue
    let cand = normalizeDroppedImageCandidate(seg.raw)
    if cand.len > 0 and fileExists(cand):
      result.add(cand)

proc clearDraftImages*(vp: DockViewport) =
  if vp.isNil:
    return
  vp.draftImages.setLen(0)
  vp.nextImageId = 0
  vp.attachmentIndex = -1

proc insertImageChip(vp: DockViewport, id: int) =
  if vp.isNil or vp.ed.isNil:
    return
  let chip = formatImageChip(id)
  let curLine = vp.ed.lines[vp.ed.cursorLine]
  let before = if vp.ed.cursorCol > 0: curLine[0 ..< min(vp.ed.cursorCol, curLine.len)] else: ""
  let prefix = if before.len == 0 or before.endsWith(" "): "" else: " "
  vp.ed.insertTextAtCursor(prefix & chip & " ")

proc tryDeleteImageChipAtCursor(vp: DockViewport, backward: bool): bool =
  if vp.isNil or vp.ed.isNil or vp.draftImages.len == 0:
    return false
  let curLine = vp.ed.lines[vp.ed.cursorLine]
  let col = clamp(vp.ed.cursorCol, 0, curLine.len)
  var startPos = -1
  var endPos = -1
  var targetId = 0
  if backward:
    var trimCol = col
    if trimCol > 0 and curLine[trimCol - 1] == ' ':
      dec trimCol
    if trimCol > 0 and curLine[trimCol - 1] == ']':
      let openPos = curLine.rfind("[Image #", last = trimCol - 1)
      if openPos >= 0:
        let (tokLen, id) = parseImageChipAt(curLine, openPos)
        if tokLen > 0 and openPos + tokLen == trimCol:
          startPos = openPos
          endPos = col
          targetId = id
  else:
    let (tokLen, id) = parseImageChipAt(curLine, col)
    if tokLen > 0:
      startPos = col
      endPos = col + tokLen
      if endPos < curLine.len and curLine[endPos] == ' ':
        inc endPos
      targetId = id
  if startPos < 0 or targetId <= 0:
    return false
  vp.ed.lines[vp.ed.cursorLine] = curLine[0 ..< startPos] & curLine[endPos .. ^1]
  vp.ed.cursorCol = startPos
  vp.ed.refreshAutocomplete()
  var idx = -1
  for i, img in vp.draftImages:
    if img.id == targetId:
      idx = i
      break
  if idx >= 0:
    vp.draftImages.delete(idx)
    if vp.draftImages.len == 0:
      vp.nextImageId = 0
      vp.attachmentIndex = -1
    elif vp.attachmentIndex >= 0:
      vp.attachmentIndex = min(vp.attachmentIndex, vp.draftImages.high)
  true

proc takeDraftImages*(vp: DockViewport, promptText = ""): seq[ContentBlock] =
  let present = if promptText.strip().len > 0: findImageChipIds(promptText) else: @[]
  if present.len > 0:
    for attachment in vp.draftImages:
      if attachment.id in present:
        result.add(attachment.image)
  else:
    for attachment in vp.draftImages:
      result.add(attachment.image)
  vp.clearDraftImages()

proc attachClipboardImage*(vp: DockViewport): string =
  let clip = readClipboardImage()
  if not clip.ok: return clip.error
  let padding = if clip.dataBase64.endsWith("=="): 2
                elif clip.dataBase64.endsWith("="): 1 else: 0
  inc vp.nextImageId
  let id = vp.nextImageId
  vp.draftImages.add(DraftImage(id: id, name: "Clipboard image", bytes: clip.dataBase64.len div 4 * 3 - padding,
    image: imageBlock(clip.dataBase64, clip.mimeType)))
  vp.insertImageChip(id)

proc readValidatedDroppedImage(vp: DockViewport, path: string, permission: PermissionPromptCallback): Option[DraftImage] =
  let mime = detectPromptImageMime(path)
  if mime.len == 0:
    return none(DraftImage)
  try:
    let denial = vp.rt.security.checkUserAttachedImageRead(path, permission)
    if denial.len > 0:
      vp.printAboveDock(styleWarning(denial))
      return none(DraftImage)
    let file = open(path)
    defer: file.close()
    let size = file.getFileSize()
    if size <= 0 or size > MaxAttachmentBytes:
      vp.printAboveDock(styleWarning("Cannot attach " & path.extractFilename() & " (expected 1 byte to 10 MB)"))
      return none(DraftImage)
    var data = newString(size.int)
    if file.readChars(data) != data.len or not file.endOfFile():
      vp.printAboveDock(styleWarning("Image changed while reading " & path.extractFilename()))
      return none(DraftImage)
    let valid = case mime
      of "image/png": data.startsWith("\x89PNG\r\n\x1a\n")
      of "image/jpeg": data.startsWith("\xff\xd8\xff")
      of "image/gif": data.startsWith("GIF87a") or data.startsWith("GIF89a")
      of "image/webp": data.len >= 12 and data.startsWith("RIFF") and data[8 .. 11] == "WEBP"
      else: false
    if not valid:
      vp.printAboveDock(styleWarning("Invalid image " & path.extractFilename()))
      return none(DraftImage)
    inc vp.nextImageId
    return some(DraftImage(id: vp.nextImageId, name: path.extractFilename(), bytes: data.len,
      image: imageBlock(base64.encode(data), mime)))
  except CatchableError:
    vp.printAboveDock(styleWarning("Cannot read image " & path.extractFilename()))
    return none(DraftImage)

proc attachDroppedImages(vp: DockViewport, paste: string, permission: PermissionPromptCallback): bool =
  let trimmed = paste.strip()
  let single = normalizeDroppedImageCandidate(trimmed)
  if single.len > 0 and fileExists(single):
    let imgOpt = vp.readValidatedDroppedImage(single, permission)
    if imgOpt.isSome:
      let img = imgOpt.get
      vp.draftImages.add(img)
      vp.insertImageChip(img.id)
    return true

  let segs = tokenizePasteSegments(paste)
  var rewritten = ""
  var attachedCount = 0
  var sawCandidate = false
  for seg in segs:
    if seg.isWs:
      rewritten.add(seg.raw)
      continue
    let cand = normalizeDroppedImageCandidate(seg.raw)
    if cand.len > 0 and fileExists(cand):
      sawCandidate = true
      let imgOpt = vp.readValidatedDroppedImage(cand, permission)
      if imgOpt.isSome:
        let img = imgOpt.get
        vp.draftImages.add(img)
        inc attachedCount
        rewritten.add(formatImageChip(img.id))
      continue
    rewritten.add(seg.raw)

  if not sawCandidate:
    return false
  if attachedCount > 0 and rewritten.len > 0 and not rewritten.endsWith(" ") and not rewritten.endsWith("\n"):
    rewritten.add(" ")
  if rewritten.len > 0 and not vp.ed.isNil:
    vp.ed.insertTextAtCursor(rewritten)
  true

proc attachmentLabel*(image: DraftImage): string =
  let name = stripAnsi(image.name).splitWhitespace().join(" ")
  let size = if image.bytes < 1024: $image.bytes & " B"
             else: $(image.bytes div 1024) & " KB"
  name & " (" & size & ")"

proc loadAttachmentPreview(vp: DockViewport) =
  if vp.attachmentIndex < 0 or not colorsActive(): return
  template attachment: untyped = vp.draftImages[vp.attachmentIndex]
  if attachment.previewLoaded: return
  attachment.previewLoaded = true
  let chafa = findExe("chafa")
  if chafa.len == 0: return
  try:
    let (file, path) = createTempFile("niya-image-", "")
    defer: removeFile(path)
    when not defined(windows):
      try: setFilePermissions(path, {fpUserRead, fpUserWrite})
      except OSError: discard
    try: file.write(base64.decode(attachment.image.data))
    finally: file.close()
    let preview = runProcessCapture(chafa, ["--format=symbols", "--size=22x4",
      "--colors=full", "--animate=off", "--probe=off", path], getCurrentDir(), nil, 3.0, nil)
    if preview.exitCode == 0:
      for row in preview.output.splitLines():
        if row.len > 0 and attachment.preview.len < 4:
          attachment.preview.add("  " & fitScreenRow(row, 22))
  except CatchableError:
    discard

proc draftAttachmentRows(vp: DockViewport, width, rows: int): seq[string] =
  let count = vp.draftImages.len
  if count == 0: return
  let expanded = vp.attachmentIndex >= 0
  let hint = if expanded: " · ↑/↓ select · Del remove · Esc close"
             else: " · Ctrl+O"
  let summary = if count == 1 and not expanded:
                  formatImageChip(if vp.draftImages[0].id > 0: vp.draftImages[0].id else: 1) & " · " & attachmentLabel(vp.draftImages[0])
                else:
                  formatImageBadges(vp.draftImages[0 ..< min(count, 3)]) &
                    (if count > 3: " +" & $(count - 3) else: "") & " · " &
                    $count & (if count == 1: " image attached" else: " images attached")
  result.add(styleHint("  " & truncateVisible(summary, max(1, width - visibleWidth(hint) - 2)) & hint))
  if expanded:
    let shown = min(count, max(1, min(3, rows)))
    let first = clamp(vp.attachmentIndex - shown + 1, 0, count - shown)
    for i in first ..< first + shown:
      let label = attachmentLabel(vp.draftImages[i])
      result.add(if i == vp.attachmentIndex: styleBrand("  ▸ " & label) else: styleMuted("    " & label))
    if width >= 24:
      let preview = vp.draftImages[vp.attachmentIndex].preview
      if rows - shown >= preview.len:
        result.add(preview)

proc shellTaskRow*(task: ShellTaskInfo): string =
  "#" & $task.id & "  " & task.stateLabel() & "   " & oneLine(task.command)

proc shellTaskLogLines*(tail: ShellTaskLog): seq[string] =
  if tail.error.len > 0:
    return @[styleError(oneLine(tail.error))]
  if tail.task.error.len > 0:
    result.add(styleError(oneLine(tail.task.error)))
  if tail.text.len == 0:
    result.add(styleMuted("(no output yet)"))
  else:
    result.add(stripAnsi(tail.text).strip(leading = false, chars = {'\n'}).split('\n'))

proc resolveSelectedShellTaskIndex(vp: DockViewport, tasks: seq[ShellTaskInfo]): int =
  if tasks.len == 0:
    vp.shellTaskIndex = 0
    vp.shellTaskSelectedId = 0
    return -1
  if vp.shellTaskSelectedId > 0:
    for i, task in tasks:
      if task.id == vp.shellTaskSelectedId:
        vp.shellTaskIndex = i
        return i
  let idx = clamp(vp.shellTaskIndex, 0, tasks.high)
  vp.shellTaskIndex = idx
  vp.shellTaskSelectedId = tasks[idx].id
  idx

proc renderShellTasks*(vp: DockViewport, width, rows: int): seq[string] =
  let manager = vp.rt.shellTasks
  let tasks = manager.list()
  let index = vp.resolveSelectedShellTaskIndex(tasks)
  let viewingLog = vp.shellTaskLogOpen and index >= 0
  var footer = if viewingLog: "↑/↓/PgUp/PgDn scroll · End tail · Esc back · X stop · P copy log path"
               else: "↑/↓ select · Enter output · X stop · Esc close"
  result = @[styleBold("  Shell tasks")]
  let bodyRows = max(0, rows - 2 - ord(vp.shellTaskNotice.len > 0))
  if index < 0:
    if bodyRows > 0: result.add(styleMuted("  /tasks run <command> starts a background task"))
  else:
    if viewingLog:
      let task = tasks[index]
      let tail = manager.readTail(task.id)
      if bodyRows > 0:
        result.add("  " & shellTaskRow(task))
      if bodyRows > 1:
        var meta = tail.task.logPath
        if tail.diskCapped: meta.add("  [capped]")
        elif tail.truncated: meta.add("  [tail]")
        result.add(styleMuted("  " & meta))
      let lines = shellTaskLogLines(tail)
      let shown = max(0, bodyRows - 2)
      let maxScroll = max(0, lines.len - shown)
      vp.shellTaskLogScrollUp = clamp(vp.shellTaskLogScrollUp, 0, maxScroll)
      let endIdx = lines.len - vp.shellTaskLogScrollUp
      let startIdx = max(0, endIdx - shown)
      for i in startIdx ..< endIdx:
        result.add("  " & lines[i])
      if vp.shellTaskLogScrollUp > 0:
        footer = "lines " & $(startIdx + 1) & "-" & $endIdx & "/" & $lines.len & " · " & footer
    else:
      let start = max(0, index - bodyRows + 1)
      for i in start ..< min(tasks.len, start + bodyRows):
        let line = "  " & shellTaskRow(tasks[i])
        result.add(if i == index: selectedRow(line, width) else: line)
  if vp.shellTaskNotice.len > 0 and result.len < rows - 1:
    result.add(styleMuted("  " & vp.shellTaskNotice))
  if result.len < rows:
    result.setLen(rows)
    result[^1] = styleHint("  " & footer)
  for line in result.mitems:
    line = fitScreenRow(line, width)

proc handleShellTaskKey*(vp: DockViewport, ev: KeyEvent) =
  let tasks = vp.rt.shellTasks.list()
  let index = vp.resolveSelectedShellTaskIndex(tasks)
  vp.shellTaskNotice = ""
  case ev.kind
  of kkEscape, kkCtrlC:
    if vp.shellTaskLogOpen:
      vp.shellTaskLogOpen = false
      vp.shellTaskLogScrollUp = 0
    else:
      vp.shellTasksOpen = false
  of kkUp, kkDown, kkScrollUp, kkScrollDown, kkPageUp, kkPageDown, kkHome, kkEnd:
    if index < 0: return
    if vp.shellTaskLogOpen:
      case ev.kind
      of kkUp: vp.shellTaskLogScrollUp += 1
      of kkDown: vp.shellTaskLogScrollUp = max(0, vp.shellTaskLogScrollUp - 1)
      of kkScrollUp: vp.shellTaskLogScrollUp += 3
      of kkScrollDown: vp.shellTaskLogScrollUp = max(0, vp.shellTaskLogScrollUp - 3)
      of kkPageUp: vp.shellTaskLogScrollUp += 10
      of kkPageDown: vp.shellTaskLogScrollUp = max(0, vp.shellTaskLogScrollUp - 10)
      of kkHome: vp.shellTaskLogScrollUp = high(int) div 4
      of kkEnd: vp.shellTaskLogScrollUp = 0
      else: discard
    else:
      let step = case ev.kind
        of kkUp, kkScrollUp: -1
        of kkDown, kkScrollDown: 1
        of kkPageUp: -5
        of kkPageDown: 5
        of kkHome: -tasks.len
        of kkEnd: tasks.len
        else: 0
      let nextIdx = clamp(index + step, 0, tasks.high)
      vp.shellTaskIndex = nextIdx
      vp.shellTaskSelectedId = tasks[nextIdx].id
  of kkEnter:
    if index >= 0:
      vp.shellTaskLogOpen = true
      vp.shellTaskLogScrollUp = 0
  of kkChar:
    if index < 0: return
    let task = tasks[index]
    case ev.text.toLowerAscii()
    of "x":
      let error = vp.rt.shellTasks.stop(task.id)
      vp.shellTaskNotice = if error.len > 0: error else: "Stop requested for #" & $task.id
    of "p":
      if vp.shellTaskLogOpen:
        let copied = copyToClipboard(task.logPath)
        vp.shellTaskNotice = if copied.ok: "Log path copied" else: "Could not copy the log path"
    else: discard
  else: discard

proc paintScreen(vp: DockViewport) =
  ## Compose and paint one full frame: scrollable transcript above, input box + status line pinned to the bottom.
  if vp.isNil or not vp.isDockedActive():
    return
  let (cols, rows) = terminalSize()
  let full = cols != vp.drawnSize.cols or rows != vp.drawnSize.rows
  if full:
    vp.drawnFrame.setLen(0)
    vp.mouseSelection = none(ScreenSelection)
  let rt = vp.rt
  let tick = vp.workingTick()
  var frame: seq[string]
  var layout: ScreenLayout
  var caret: EditorCaret
  var history: HistoryView
  if vp.shellTasksOpen:
    caret = (max(0, rows - 1), 0)
    frame = vp.renderShellTasks(max(1, cols - 1), rows)
    layout = ScreenLayout(previewOpen: false, previewOverlay: false,
      leftCols: max(1, cols - 1), separatorCol: -1, previewCol: 0, previewWidth: 0, previewRows: 0)
    vp.drawnShellTaskCount = rt.shellTasks.runningCount()
    vp.nextShellTaskPaint = getMonoTime() + initDuration(milliseconds = 150)
  else:
    let working = vp.formatWorkingStatus(tick, min(cols - 1, 300) - 2)
    var status = vp.remoteStatus
    if rt.isNil:
      status.workingStatus = working
    else:
      let snap = rt.statusSnapshot()
      vp.contextPct = snap.contextPct
      status = buildEditorStatus(rt, vp.gitBranch, working, snap.contextPct)
    vp.drawnShellTaskCount = status.runningShellTasks
    status.attachmentRows = vp.draftAttachmentRows(min(cols - 1, 300), min(7, rows div 3))
    status.queuedMessages.add(vp.queuedShellCommands)
    let composed = vp.transcript.composeScreenWithPreview(vp.ed, status, cols, rows, vp.preview, addr caret)
    frame = composed.frame
    layout = composed.layout
    history = vp.transcript.historyView()
  if vp.mouseSelection.isSome:
    if vp.selectingHistory:
      if history.pastBodyRow <= history.firstBodyRow:
        vp.mouseSelection = none(ScreenSelection)
      else:
        if vp.dragging:
          vp.mouseSelection.get.head = history.historyPoint(vp.dragPoint)
        frame.highlightSelection(vp.mouseSelection.get, history.lineOffset,
          history.firstBodyRow, history.pastBodyRow)
    else:
      frame.highlightSelection(vp.mouseSelection.get)
  let scrollRows = if layout.previewOpen: 0
    elif history.rows == vp.drawnHistory.rows: history.endLine - vp.drawnHistory.endLine
    else: 0
  var output = ""
  if full and vp.drawnSize.cols > 0:
    output.add("\x1b[2J")
  output.add(paintDiff(vp.drawnFrame, frame, fullRepaint = full,
    historyRows = history.rows, scrollRows = scrollRows))
  when defined(windows):
    # Keep the console's own caret at the editor position for IME composition.
    if output.len > 0 or caret != vp.drawnCaret:
      output.add("\x1b[" & $(caret.row + 1) & ";" & $(caret.col + 1) & "H")
  vp.drawnCaret = caret
  if output.len > 0:
    # Keep wide glyphs from wrapping into adjacent rows during a diff repaint.
    writeSyncOutput("\x1b[?7l" & output & "\x1b[?7h")
  vp.drawnFrame = frame
  vp.drawnSize = (cols, rows)
  vp.drawnHistory = history
  vp.drawnLayout = layout
  vp.drawnWorkingTick = tick

proc flushPaint*(vp: DockViewport, immediate = false) =
  if vp.mouseSelection.isSome and vp.selectingHistory and vp.dragging and getMonoTime() >= vp.nextDragScroll:
    if vp.transcript.scrollForDrag(vp.drawnHistory, vp.dragPoint.row):
      vp.paintPending = true
    vp.nextDragScroll = getMonoTime() + initDuration(milliseconds = 60)
  if vp.isDockedActive() and vp.paintPending and (immediate or getMonoTime() >= vp.nextPaint):
    vp.paintPending = false
    vp.paintScreen()
    vp.nextPaint = getMonoTime() + initDuration(milliseconds = FrameIntervalMs)

proc redrawDock*(vp: DockViewport, commitLinesFirst: openArray[string] = []) =
  ## Update transcript state and request one repaint at the next frame boundary.
  if vp.isNil:
    return
  if not vp.fullScreen:
    for cl in commitLinesFirst:
      stdout.writeLine(cl)
    if commitLinesFirst.len > 0:
      stdout.flushFile()
    return
  vp.transcript.addLines(commitLinesFirst)
  vp.transcript.setTail(vp.activeTailLines)
  vp.paintPending = true
  vp.flushPaint()

proc refreshWorkingPaint*(vp: DockViewport) =
  if terminalSize() != vp.drawnSize or
      (vp.workingPhase.len > 0 and vp.workingTick() != vp.drawnWorkingTick) or
      (not vp.rt.isNil and vp.rt.shellTasks.runningCount() != vp.drawnShellTaskCount) or
      (vp.shellTasksOpen and getMonoTime() >= vp.nextShellTaskPaint):
    vp.redrawDock()
  vp.flushPaint()

proc suspendDock*(vp: DockViewport) =
  ## Clear the fixed layout so a modal selector (`/model`, `ask_question`, `/login`) can render from the top.
  if vp.isNil or vp.suspended:
    return
  if vp.isDockedActive():
    clearFullScreen()
  vp.drawnFrame.setLen(0)
  vp.mouseSelection = none(ScreenSelection)
  vp.suspended = true

proc resumeDock*(vp: DockViewport) =
  ## Re-anchor the transcript viewport and the docked input box after a modal closes.
  if vp.isNil:
    return
  ensureWindowsVtOutput()
  vp.suspended = false
  if not vp.rt.isNil: vp.gitBranch = detectGitBranch(vp.rt.cfg.cwd)
  vp.drawnFrame.setLen(0)
  vp.redrawDock()
  vp.flushPaint(immediate = true)
  vp.programStatus.resend()

proc applyScrollKey(vp: DockViewport, ev: KeyEvent): bool =
  ## Handle transcript scrolling keys; returns true when the key was consumed.
  if vp.isNil or not vp.fullScreen or vp.suspended:
    return false
  if vp.previewOpen():
    case ev.kind
    of kkPageUp:
      discard vp.preview.scrollPreview(-max(1, vp.preview.visibleRows - 1))
      return true
    of kkPageDown:
      discard vp.preview.scrollPreview(max(1, vp.preview.visibleRows - 1))
      return true
    of kkHome:
      discard vp.preview.scrollPreviewToTop()
      return true
    of kkEnd:
      discard vp.preview.scrollPreviewToBottom()
      return true
    else:
      discard
  case ev.kind
  of kkPageUp, kkPageDown:
    let page = max(1, terminalSize().rows - 8)
    vp.transcript.scrollBy(if ev.kind == kkPageUp: page else: -page)
  of kkScrollUp:
    vp.transcript.scrollBy(3)
  of kkScrollDown:
    vp.transcript.scrollBy(-3)
  of kkHome:
    if vp.transcript.atBottom(): return false
    vp.transcript.scrollToTop()
  of kkEnd:
    if vp.transcript.atBottom(): return false
    vp.transcript.scrollToBottom()
  else:
    return false
  true

proc pollDockKey*(vp: DockViewport, timeoutMs: int): Option[KeyEvent] =
  if vp.pendingKey.isSome:
    result = vp.pendingKey
    vp.pendingKey = none(KeyEvent)
  else:
    result = pollRawKeyNonBlocking(timeoutMs)

proc collectDroppedPathKeys(vp: DockViewport, first: KeyEvent): seq[KeyEvent] =
  ## Console hosts can inject dropped paths as a run of ordinary character keys.
  if first.kind != kkChar or first.text.len != 1:
    return
  let initial = first.text[0]
  when defined(windows):
    if initial notin {'/', '\\', '"', 'A'..'Z', 'a'..'z'}:
      return
  else:
    if initial notin {'/', '"', '\''}:
      return

  let deadline = getMonoTime() + initDuration(milliseconds = 12)
  result.add(first)
  while result.len < 32768 and getMonoTime() < deadline:
    let next = vp.pollDockKey(0)
    if next.isNone:
      break
    let key = next.get
    if key.kind notin {kkChar, kkSpace}:
      vp.pendingKey = next
      break
    result.add(key)
    when defined(windows):
      # A drive-letter path must start with a colon after the letter.
      if result.len == 2 and initial in {'A'..'Z', 'a'..'z'} and key.text != ":":
        break

proc interactiveSecurityPrompt*(action: PermissionAction, target: string, reason: string): PermissionDecision

proc handleDockKey*(vp: DockViewport, ev: KeyEvent,
                   permission: PermissionPromptCallback = nil): Option[EditorOutcome] =
  if ev.kind == kkShiftTab and vp.isDockedActive() and not vp.ed.searchingHistory() and vp.ed.acKind == ackNone:
    if not vp.rt.isNil:
      discard opCycleSecurityMode(vp.rt)
    return none(EditorOutcome)
  if vp.isDockedActive() and not vp.ed.searchingHistory():
    if ev.kind == kkCtrlO:
      if vp.draftImages.len > 0:
        vp.attachmentIndex = if vp.attachmentIndex >= 0: -1 else: 0
        vp.loadAttachmentPreview()
      else:
        discard vp.transcript.toggleCollapsibleBlock()
      return none(EditorOutcome)
    if vp.attachmentIndex >= 0:
      case ev.kind
      of kkUp:
        vp.attachmentIndex = max(0, vp.attachmentIndex - 1)
        vp.loadAttachmentPreview()
        return none(EditorOutcome)
      of kkDown:
        vp.attachmentIndex = min(vp.draftImages.high, vp.attachmentIndex + 1)
        vp.loadAttachmentPreview()
        return none(EditorOutcome)
      of kkDelete, kkBackspace:
        let removedId = vp.draftImages[vp.attachmentIndex].id
        vp.draftImages.delete(vp.attachmentIndex)
        if removedId > 0 and not vp.ed.isNil:
          vp.ed.setText(stripImageChips(vp.ed.currentText(), removedId))
        if vp.draftImages.len == 0:
          vp.nextImageId = 0
        vp.attachmentIndex = min(vp.attachmentIndex, vp.draftImages.high)
        vp.loadAttachmentPreview()
        return none(EditorOutcome)
      of kkEscape:
        vp.attachmentIndex = -1
        return none(EditorOutcome)
      else:
        discard
    if ev.kind == kkEscape and vp.previewOpen():
      vp.preview.closePreview()
      vp.mouseSelection = none(ScreenSelection)
      return none(EditorOutcome)
    if ev.kind == kkBackspace and vp.tryDeleteImageChipAtCursor(backward = true):
      return none(EditorOutcome)
    if ev.kind == kkDelete and vp.tryDeleteImageChipAtCursor(backward = false):
      return none(EditorOutcome)
    if not vp.rt.isNil and shellPrefixLen(vp.ed.currentText()) == 0:
      when defined(macosx):
        if ev.kind == kkPaste and ev.text.len == 0:
          let error = vp.attachClipboardImage()
          if error.len > 0: vp.printAboveDock(styleMuted(error))
          return none(EditorOutcome)
      let pathKeys = vp.collectDroppedPathKeys(ev)
      if ev.kind == kkPaste or pathKeys.len > 1:
        var pasted = ev.text
        if pathKeys.len > 1:
          for i in 1 ..< pathKeys.len:
            pasted.add(pathKeys[i].text)
        let ask = if permission.isNil: vp.rt.security.prompt else: permission
        let confirm = proc(action: PermissionAction, target, reason: string): PermissionDecision =
          vp.suspendDock()
          exitRawTerminalMode()
          defer:
            enterRawTerminalMode()
            vp.resumeDock()
          if ask.isNil: interactiveSecurityPrompt(action, target, reason)
          else: ask(action, target, reason)
        if vp.attachDroppedImages(pasted, confirm):
          return none(EditorOutcome)
        if pathKeys.len > 1:
          for key in pathKeys:
            discard vp.ed.handleKeyEvent(key)
          return none(EditorOutcome)
      if ev.kind == kkCtrlV:
        let error = vp.attachClipboardImage()
        if error.len > 0: vp.printAboveDock(styleMuted(error))
        return none(EditorOutcome)
  if ev.kind in {kkMousePress, kkMouseDrag, kkMouseRelease, kkMouseOther}:
    if vp.isDockedActive() and vp.drawnFrame.len > 0:
      let pointRaw: ScreenPoint = (clamp(ev.mouse.row, 0, vp.drawnFrame.high),
                                   clamp(ev.mouse.col, 0, vp.drawnSize.cols - 1))
      let layout = vp.drawnLayout
      let inPreviewPane = layout.previewOpen and (
        if layout.previewOverlay: pointRaw.row < layout.previewRows
        else: pointRaw.col >= layout.previewCol)
      if inPreviewPane:
        if ev.kind == kkMousePress and pointRaw.row == 0:
          vp.preview.closePreview()
          vp.mouseSelection = none(ScreenSelection)
          vp.dragging = false
          vp.paintPending = true
          return none(EditorOutcome)
        if vp.mouseSelection.isNone:
          return none(EditorOutcome)
      let maxCol = max(0, layout.leftCols - 1)
      let point: ScreenPoint = (pointRaw.row, min(pointRaw.col, maxCol))
      case ev.kind
      of kkMousePress:
        let view = vp.drawnHistory
        vp.selectingHistory = not layout.previewOverlay and
          point.row in view.firstBodyRow ..< view.pastBodyRow and pointRaw.col < layout.leftCols
        vp.dragging = false
        vp.mousePressPoint = pointRaw
        let anchor = if vp.selectingHistory: view.historyPoint(point) else: point
        vp.mouseSelection = some(ScreenSelection(anchor: anchor, head: anchor))
      of kkMouseDrag, kkMouseRelease:
        if vp.mouseSelection.isSome:
          var selection = vp.mouseSelection.get
          let moved = selection.anchor != selection.head
          vp.dragPoint = point
          selection.head = if vp.selectingHistory: vp.drawnHistory.historyPoint(point) else: point
          if ev.kind == kkMouseDrag:
            vp.dragging = true
            vp.mouseSelection = some(selection)
          else:
            let clickCandidate = not vp.dragging and moved == false and
              selection.anchor == selection.head and pointRaw == vp.mousePressPoint
            vp.mouseSelection = none(ScreenSelection)
            vp.dragging = false
            if clickCandidate:
              if vp.selectingHistory and pointRaw.row < vp.drawnFrame.len:
                let urlOpt = hyperlinkAtColumn(vp.drawnFrame[pointRaw.row], pointRaw.col)
                if not vp.rt.isNil and urlOpt.isSome and urlOpt.get.startsWith("file://"):
                  let cwd = viewportCwd(vp)
                  if vp.preview.openPreviewUrl(urlOpt.get, cwd):
                    vp.paintPending = true
                    return none(EditorOutcome)
                let histPt = vp.drawnHistory.historyPoint(point)
                if vp.transcript.toggleCollapsibleAtLine(histPt.row):
                  vp.paintPending = true
                  return none(EditorOutcome)
            elif moved or selection.anchor != selection.head:
              let text = if vp.selectingHistory:
                vp.transcript.selectedHistoryText(selection, max(1, layout.leftCols),
                  vp.drawnHistory, vp.drawnFrame)
              else:
                vp.drawnFrame.selectedText(selection, vp.drawnCaret)
              discard copyToClipboard(text)
      else: discard
    return none(EditorOutcome)
  if vp.isDockedActive() and vp.previewOpen() and ev.kind in {kkScrollUp, kkScrollDown} and
      vp.drawnFrame.len > 0 and vp.drawnLayout.previewOpen:
    let point: ScreenPoint = (clamp(ev.mouse.row, 0, vp.drawnFrame.high),
                              clamp(ev.mouse.col, 0, vp.drawnSize.cols - 1))
    let inPreview = if vp.drawnLayout.previewOverlay:
      point.row < vp.drawnLayout.previewRows
    else:
      point.col >= vp.drawnLayout.previewCol
    if inPreview:
      let delta = if ev.kind == kkScrollUp: -3 else: 3
      discard vp.preview.scrollPreview(delta)
      return none(EditorOutcome)
  if vp.applyScrollKey(ev):
    vp.mouseSelection = none(ScreenSelection)
    if ev.kind in {kkScrollUp, kkScrollDown}:
      # Trackpads can send many wheel reports per frame. Keep the first
      # non-wheel key for the normal input loop.
      let deadline = getMonoTime() + initDuration(milliseconds = 12)
      for _ in 1 ..< 64:
        let remaining = max(0, (deadline - getMonoTime()).inMilliseconds).int
        let next = pollRawKeyNonBlocking(remaining)
        if next.isNone:
          break
        if next.get.kind notin {kkScrollUp, kkScrollDown}:
          vp.pendingKey = next
          break
        discard vp.applyScrollKey(next.get)
    return none(EditorOutcome)
  if ev.kind == kkCtrlL and vp.isDockedActive():
    vp.drawnFrame.setLen(0)
    return none(EditorOutcome)
  vp.ed.handleKeyEvent(ev)

proc startRemoteDock*(ed: InputEditor, status: EditorStatusInfo, fullScreen: bool): DockViewport =
  ## A remote client has no local AgentRuntime, file picker, or shell.
  installCtrlCHandler()
  result = DockViewport(ed: ed, remoteStatus: status, transcript: newTranscript(),
    preview: newFilePreviewState(), attachmentIndex: -1, fullScreen: fullScreen)
  if fullScreen:
    enterFullScreen()
    enterRawTerminalMode()

proc endRemoteDock*(vp: DockViewport) =
  if vp.fullScreen:
    vp.suspendDock()
    exitFullScreen()
    exitRawTerminalMode()

proc remoteWorking*(vp: DockViewport, busy: bool) =
  activeTurnRunning.store(busy, moRelease)
  if busy:
    vp.workingStarted = getMonoTime()
    vp.setWorkingStatus("Thinking")
  else:
    vp.setWorkingStatus()
  vp.redrawDock()

proc remoteExitRequested*(): bool = sigintExitRequested.load(moAcquire)
proc remoteAbortRequested*(): bool = sigintAbortRequested.exchange(false, moAcquireRelease)

proc pollRemoteInput*(vp: DockViewport, timeoutMs: int, busy: bool): Option[EditorOutcome] =
  vp.refreshWorkingPaint()
  let key = vp.pollDockKey(timeoutMs)
  if key.isNone: return
  if busy and key.get.kind in {kkEscape, kkCtrlC}:
    return some(EditorOutcome(kind: eokCancel))
  result = vp.handleDockKey(key.get)
  vp.redrawDock()

proc printAboveDock*(vp: DockViewport, lines: openArray[string]) =
  ## Commit one or more rendered rows into the transcript as a notice block.
  if vp.isNil:
    return
  if vp.fullScreen:
    discard vp.transcript.beginSegment(segNotice)
    vp.redrawDock(lines)
    return
  for line in lines:
    stdout.writeLine(line)
  stdout.flushFile()

proc printAboveDock*(vp: DockViewport, text: string) =
  ## Commit a multi-line message permanently into the transcript above the docked input bar.
  if vp.isNil:
    return
  vp.printAboveDock(text.replace("\r\n", "\n").split('\n'))

proc renderUserPromptBlock*(displayText: string, cols: int): seq[string] =
  ## Store wrapped text so the viewport can fill the background at its current width.
  result = wrapUserPrompt(displayText, cols - 1)
  result.add("")

proc separateUserBlock*(t: Transcript) =
  ## Keep a gray prompt bar from butting against the previous turn's rows. The blank
  ## row lands in the segment that is already open, so a user segment still starts
  ## at its own bar and the pinned header keeps pointing at the same message.
  if t.isNil:
    return
  if t.lines.len > 0 and stripAnsi(t.lines[^1]).strip().len > 0:
    t.addLines(@[""])

proc promptTitle(displayText: string): string =
  ## First meaningful prompt line, used for the pinned transcript header.
  for line in displayText.replace("\r\n", "\n").split('\n'):
    let trimmed = line.strip()
    if trimmed.len > 0:
      return truncateVisible(trimmed, 64, ellipsis = "…")
  ""

proc promptEchoText(displayText: string): string =
  ## Whole prompt collapsed onto one line for the pinned gray echo row.
  let flat = displayText.replace("\r\n", "\n").replace("\t", "  ")
    .replace('\n', ' ').strip()
  truncateVisible(stripAnsi(flat), 4096, ellipsis = "")

proc planExecutionPrompt*(planText: string): string =
  ## Execute the approved draft explicitly so a later review reply cannot replace it.
  "The following plan has been approved. Execute it step by step and verify all changes.\n\n" &
    "<approved-plan>\n" & planText.strip() & "\n</approved-plan>"

proc beginUserTurn*(vp: DockViewport, displayText: string, cols: int) =
  ## Start a new user message block in the transcript and render its prompt rows.
  if vp.isNil:
    return
  if not vp.fullScreen:
    stdout.writeLine("")
    for line in wrapUserPrompt(displayText, cols - 1):
      stdout.writeLine(userBarRow(line, cols - 1))
    stdout.writeLine("")
    stdout.flushFile()
    return
  if vp.bannerActive:
    vp.bannerActive = false
    vp.transcript = newTranscript()
    vp.activeTailLines.setLen(0)
  vp.transcript.separateUserBlock()
  discard vp.transcript.beginSegment(segUser, promptTitle(displayText),
    prompt = promptEchoText(displayText))
  vp.redrawDock(renderUserPromptBlock(displayText, cols))

# Diff & tool call formatting

proc normalizeSlashPath(p: string): string =
  result = p.replace('\\', '/').strip()
  while result.len > 1 and result.endsWith('/'):
    result.setLen(result.len - 1)

proc stripLeadingCwdCd*(cmd, cwd: string): string =
  ## Strip redundant leading `cd <cwd> && ` or `cd <cwd>; ` prefixes from shell commands.
  let trimmed = cmd.strip()
  if trimmed.len == 0 or cwd.len == 0:
    return trimmed
  if not trimmed.startsWith("cd "):
    return trimmed
  var i = 3
  while i < trimmed.len and trimmed[i] in {' ', '\t'}:
    inc i
  if i >= trimmed.len:
    return trimmed
  var target = ""
  if trimmed[i] in {'"', '\''}:
    let q = trimmed[i]
    inc i
    let start = i
    while i < trimmed.len and trimmed[i] != q:
      inc i
    if i >= trimmed.len:
      return trimmed
    target = trimmed[start ..< i]
    inc i
  else:
    let start = i
    while i < trimmed.len and trimmed[i] notin {' ', '\t', ';', '&'}:
      inc i
    target = trimmed[start ..< i]
  let normTarget = normalizeSlashPath(target)
  let normCwd = normalizeSlashPath(cwd)
  if normTarget != normCwd and normTarget != ".":
    return trimmed
  while i < trimmed.len and trimmed[i] in {' ', '\t'}:
    inc i
  if i + 1 < trimmed.len and trimmed[i] == '&' and trimmed[i + 1] == '&':
    i += 2
  elif i < trimmed.len and trimmed[i] == ';':
    inc i
  else:
    return trimmed
  while i < trimmed.len and trimmed[i] in {' ', '\t'}:
    inc i
  if i < trimmed.len: trimmed[i .. ^1] else: trimmed

proc summarizeToolArgs*(name: string, args: JsonNode, cwd = ""): string =
  if args.isNil or args.kind != JObject:
    return ""
  case name
  of "read", "write", "edit":
    args{"path"}.getStr("")
  of "bash", "powershell":
    stripLeadingCwdCd(args{"command"}.getStr(""), cwd)
  of "grep", "find":
    args{"pattern"}.getStr("") & (if args.hasKey("path"): " in " & args{"path"}.getStr("") else: "")
  of "ls":
    args{"path"}.getStr(".")
  of "web_fetch":
    let urls = args{"urls"}
    let count = if not urls.isNil and urls.kind == JArray: urls.len else: 0
    let source = if count > 0: $count & " candidate URLs" else: args{"url"}.getStr("").split({'?', '#'}, 1)[0]
    let selector = args{"select"}.getStr("")
    source & (if selector.len > 0: " → " & selector else: "")
  of "tool_search", "web_search":
    args{"query"}.getStr("")
  of "ask_question":
    let qs = args{"questions"}
    if not qs.isNil and qs.kind == JArray and qs.len > 0:
      $qs.len & " question(s)"
    else:
      "question"
  else:
    let s = $args
    if s.len > 72: s[0 ..< utf8BoundaryBefore(s, 69)] & "..." else: s

proc toolCaption(name, args: string): string =
  let title = if name in ["read", "write", "edit", "bash", "powershell"]: name.capitalizeAscii() else: name
  result = styleTool(stripAnsi(title))
  if args.len > 0:
    let detail = stripAnsi(args)
    result.add(styleHint(" · "))
    result.add(if name in ["read", "edit", "write", "ls"]: styleLink(detail) else: styleMuted(detail))

proc toolResultCaption(caption: string, isError: bool, diff: string): string =
  result = (if isError: styleError("✗") else: styleSuccess("✓")) & " " & caption
  if diff.len == 0 or isError: return
  var added, removed = 0
  var inHunk = false
  for line in diff.splitLines():
    if line.startsWith("diff --git "): inHunk = false
    elif line.startsWith("@@ "): inHunk = true
    elif inHunk and line.startsWith("+"): inc added
    elif inHunk and line.startsWith("-"): inc removed
  if added > 0: result.add(" " & styleSuccess("+" & $added))
  if removed > 0: result.add(" " & styleError("−" & $removed))

proc formatColoredDiffLines*(diff: string, width = 0): seq[string] =
  ## Format unified diff lines with colored +/- styling.
  for raw in diff.splitLines():
    let line = if width > 0: fitScreenRow(stripAnsi(raw), high(int)) else: raw
    let styled =
      if line.startsWith("+++") or line.startsWith("---"): styleBold(line)
      elif line.startsWith("@@"): styleBrand(line)
      elif line.startsWith("+"): styleDiffAdded(line)
      elif line.startsWith("-"): styleDiffRemoved(line)
      else: styleMuted(line)
    if width > 0:
      result.add(wrapAnsiText(styled, width, firstIndent = "  ", contIndent = "    "))
    else:
      result.add("  " & styled)

proc renderColoredDiff(diff: string) =
  for l in formatColoredDiffLines(diff):
    stdout.writeLine(l)

proc handleWorkspaceDiff*(vp: DockViewport, abort: AbortFlag = nil,
                         onIdle: AbortIdleCallback = nil) =
  try:
    let sections = readWorkspaceDiff(vp.rt.cfg.cwd, vp.rt.security, abort, onIdle)
    let width = max(8, terminalSize().cols - 1)
    var lines = @[styleBold("  Workspace diff")]
    if sections.len == 0:
      lines.add("  No workspace changes.")
    for section in sections:
      lines.add("")
      lines.add("  " & styleBold(section.title))
      lines.add(formatColoredDiffLines(section.patch, width))
    lines.add("")
    if vp.fullScreen:
      let first = vp.transcript.totalLines()
      discard vp.transcript.beginSegment(segNotice, "Workspace diff")
      vp.transcript.addLines(lines)
      vp.transcript.revealLine(first)
      vp.redrawDock()
    else:
      vp.printAboveDock(lines)
  except CatchableError as error:
    if not abort.isNil and abort.aborted:
      vp.printAboveDock("  " & styleWarning("Workspace diff cancelled."))
    else:
      let message = fitScreenRow(stripAnsi(error.msg), high(int))
      vp.printAboveDock("  " & styleError("Could not read workspace diff: " & message))

proc indentLines(lines: openArray[string], pad = "  "): seq[string] =
  for l in lines:
    if l.len == 0: result.add("")
    else: result.add(pad & l)

proc renderThinkingLines(text: string, cols: int): seq[string] =
  for line in text.strip().splitLines():
    result.add(wrapAnsiText(styleMuted(line), max(28, cols - 6), firstIndent = "  │ ", contIndent = "  │ "))

proc addThought(t: Transcript, text: string, cols: int, elapsedMs = -1'i64, entryId = "") =
  let segment = t.beginSegment(segThinking, entryId = entryId)
  let collapsed = "  " & thoughtCaption(thoughtPreview(text), cols - 3, elapsedMs, mark = "✧")
  let expanded = "  " & thoughtCaption(thoughtPreview(text), cols - 3, elapsedMs, mark = "✦")
  t.addCollapsibleBlock("thought:" & $(t.prunedSegments + segment), @[collapsed],
    @[expanded] & renderThinkingLines(text, cols))

type
  ToolActivityKind = enum
    activityOther, activityExplore, activityCommand, activityEdit,
    activityWeb, activityGit, activityMcp, activityAgent, activitySilentMeta
  ToolDisplay = object
    name, args: string
  ToolActivityGroup = object
    kind: ToolActivityKind
    id: string
    calls: seq[ToolDisplay]
    details, failures: seq[string]
    failedCount: int

proc activityKind(name: string): ToolActivityKind =
  if name.startsWith("mcp__") or name in ["mcp_list_resources", "mcp_read_resource",
      "mcp_list_prompts", "mcp_get_prompt", "list_mcp_resources",
      "list_mcp_resource_templates", "read_mcp_resource"]:
    return activityMcp
  case name
  of "read", "grep", "find", "ls": activityExplore
  of "bash", "powershell": activityCommand
  of "edit", "write", "apply_patch", "delete_file", "move_file": activityEdit
  of "web_fetch", "web_search", "browser": activityWeb
  of "git_status", "git_diff", "git_log": activityGit
  of "spawn_agent": activityAgent
  of "tool_search": activitySilentMeta
  else: activityOther

proc runningToolLabel(name: string): string =
  case activityKind(name)
  of activityCommand: "Running command…"
  of activityExplore: "Exploring…"
  of activityEdit: "Editing files…"
  of activityWeb:
    if name == "web_search": "Searching web…"
    elif name == "browser": "Browsing web…"
    else: "Fetching page…"
  of activityGit: "Inspecting git…"
  of activityMcp: "Querying MCP…"
  of activityAgent: "Running subagent…"
  of activitySilentMeta: "Searching tools…"
  of activityOther: "Running " & oneLine(name)

proc counted(count: int, singular, plural: string): string =
  $count & " " & (if count == 1: singular else: plural)

proc mcpServerFromTool(name: string): string =
  if name.startsWith("mcp__"):
    let rest = name[5 .. ^1]
    let sep = rest.find("__")
    if sep > 0: return rest[0 ..< sep]
  "mcp"

proc activitySummary(kind: ToolActivityKind, calls: openArray[ToolDisplay], isError = false,
                     failedCount = 0): string =
  var parts, previews: seq[string]
  var files = initHashSet[string]()
  var mcpServers: seq[string] = @[]
  var searches, listings, unknownFiles = 0
  for call in calls:
    case call.name
    of "grep", "find": inc searches
    of "ls": inc listings
    of "read", "edit", "write", "apply_patch", "delete_file", "move_file":
      if call.args.len == 0:
        inc unknownFiles
      elif not files.containsOrIncl(call.args) and previews.len < 2:
        previews.add(oneLine(lastPathPart(call.args.replace('\\', '/'))))
    of "bash", "powershell":
      if call.args.len > 0 and previews.len < 2:
        previews.add(truncateVisible(oneLine(call.args), if calls.len == 1: 44 else: 24))
    else:
      if kind == activityMcp:
        let srv = mcpServerFromTool(call.name)
        if srv notin mcpServers:
          mcpServers.add(srv)
      elif call.args.len > 0 and previews.len < 2:
        previews.add(truncateVisible(oneLine(call.args), 28))

  let errFlag = isError or failedCount > 0
  let icon = if errFlag: styleError("✗") else: styleSuccess("✓")

  if kind == activityMcp:
    let srvSummary =
      if mcpServers.len == 1:
        "Queried " & mcpServers[0] & (if calls.len > 1: " " & $calls.len & " times" else: "")
      elif mcpServers.len > 1:
        "Queried " & mcpServers[0 ..< min(2, mcpServers.len)].join(", ") & " (" & counted(calls.len, "call", "calls") & ")"
      else:
        "Queried MCP (" & counted(calls.len, "call", "calls") & ")"
    result = "  " & icon & " " & styleTool(srvSummary)
    if failedCount > 0: result.add(" " & styleError("· " & $failedCount & " failed"))
    elif isError: result.add(" " & styleError("failed"))
    return

  if kind == activityAgent:
    let lbl = if calls.len == 1: "Subagent" else: counted(calls.len, "subagent", "subagents") & " finished"
    result = "  " & icon & " " & styleTool(lbl)
    if previews.len > 0: result.add(styleMuted(" (" & previews.join(", ") & ")"))
    if failedCount > 0: result.add(" " & styleError("· " & $failedCount & " failed"))
    elif isError: result.add(" " & styleError("failed"))
    return

  let label = case kind
    of activityExplore: "Explored"
    of activityCommand: "Ran"
    of activityEdit: "Edited"
    of activityWeb: "Fetched"
    of activityGit: "Checked git"
    else: ""
  let fileCount = files.len + unknownFiles
  if fileCount > 0: parts.add(counted(fileCount, "file", "files"))
  if searches > 0: parts.add(counted(searches, "search", "searches"))
  if listings > 0: parts.add(counted(listings, "listing", "listings"))
  if kind == activityCommand and (calls.len > 1 or previews.len == 0):
    parts.add(counted(calls.len, "command", "commands"))
  elif kind == activityWeb:
    parts.add(counted(calls.len, "page", "pages"))
  elif kind == activityGit and calls.len > 1:
    parts.add(counted(calls.len, "check", "checks"))
  result = "  " & icon & " " & styleTool(label)
  if parts.len > 0: result.add(" " & parts.join(", "))
  if previews.len > 0: result.add(styleMuted(" (" & previews.join(", ") & ")"))
  if failedCount > 0: result.add(" " & styleError("· " & $failedCount & " failed"))
  elif isError: result.add(" " & styleError("failed"))

proc appendOutputLines(lines: var seq[string], output: string, cols: int, isError: bool) =
  const MaxOutputLines = 40
  let text = stripAnsi(output).strip(leading = false, chars = {'\r', '\n'})
  if text.len == 0: return
  let rows = text.splitLines()
  if isError:
    var remaining = MaxOutputLines
    for i, row in rows.pairs:
      let wrapped = wrapAnsiText(styleError(fitScreenRow(row, high(int))), max(5, cols - 1),
        firstIndent = "    ", contIndent = "    ")
      let count = min(remaining, wrapped.len)
      lines.add(wrapped[0 ..< count])
      remaining -= count
      if remaining == 0:
        if count < wrapped.len or i < rows.high:
          lines.add("    " & styleMuted("… (more output)"))
        break
    return
  for i in 0 ..< min(rows.len, MaxOutputLines):
    let line = fitScreenRow(rows[i], max(2, cols - 5))
    lines.add("    " & styleMuted(line))
  if rows.len > MaxOutputLines:
    lines.add("    " & styleMuted("… (" & $(rows.len - MaxOutputLines) & " more lines)"))

proc addToolActivity(t: Transcript, group: var ToolActivityGroup, id, entryId: string,
                     call: ToolDisplay, output: ToolOutput, cols: int, expandable: bool) =
  let kind = activityKind(call.name)
  if expandable and kind == activitySilentMeta and not output.isError and output.activatedTools.len == 0:
    return
  let blockId = "tool:" & id
  let detail = oneLine(call.args)
  let caption = "  " & toolResultCaption(toolCaption(oneLine(call.name), detail), output.isError, output.diff)
  var details: seq[string]
  if output.isError or (expandable and kind == activityCommand):
    details.appendOutputLines(collectText(output.content), cols, output.isError)
  if not output.isError:
    details.add(formatColoredDiffLines(output.diff, max(8, cols - 1)))
    let subLines = subagentResultSummary(call.name, output)
    for idx, line in subLines.pairs:
      let branchPfx = if idx == subLines.high: "  └─ " else: "  ├─ "
      details.add(styleMuted(branchPfx & oneLine(line)))
    if output.activatedTools.len > 0:
      details.add("    " & styleSuccess("+ Activated tools: ") & oneLine(output.activatedTools.join(", ")))

  if not expandable or kind == activityOther or (output.isError and group.kind != kind):
    group = ToolActivityGroup()
    discard t.beginSegment(segTool, call.name, entryId)
    let heading = if kind == activityOther: caption else: activitySummary(kind, [call], output.isError)
    let body = if kind == activityOther: details else: @[caption] & details
    if expandable and body.len > 4:
      t.addCollapsibleBlock(blockId, @[heading] & body[0 ..< 4] &
        @["    " & styleMuted("… (click / Ctrl+O to expand)")], @[heading] & body)
    else:
      t.addLines(@[if expandable: heading else: caption])
      t.addLines(if expandable: body else: details)
    return

  var itemLines = @[caption]
  if kind == activityCommand and (call.args.contains('\n') or visibleWidth(detail) > cols - 14):
    itemLines = @[]
    for line in stripAnsi(call.args).splitLines():
      itemLines.add(wrapAnsiText(styleMuted(fitScreenRow(line, high(int))), max(8, cols - 1),
        firstIndent = "    ", contIndent = "    "))
  itemLines.add(details)

  if group.kind == kind:
    group.calls.add(call)
    group.details.add(itemLines)
    if output.isError:
      inc group.failedCount
    let heading = activitySummary(kind, group.calls, isError = group.failedCount > 0, failedCount = group.failedCount)
    var collapsedRows = @[heading & styleHint(" (click / Ctrl+O to expand)")]
    if output.isError:
      let firstErr = oneLine(collectText(output.content))
      if firstErr.len > 0:
        if group.failures.len >= 2: group.failures.delete(0)
        group.failures.add("    " & styleError("⎿ " & oneLine(call.name) & ": " &
          truncateVisible(firstErr, max(20, cols - 20))))
    collapsedRows.add(group.failures)
    if t.updateLastCollapsibleBlock(group.id, collapsedRows,
        @[heading & styleHint(" (click / Ctrl+O to collapse)")] & group.details):
      return

  group = ToolActivityGroup(kind: kind, id: blockId, calls: @[call], details: itemLines,
    failedCount: (if output.isError: 1 else: 0))
  discard t.beginSegment(segTool, call.name, entryId)
  let heading = activitySummary(kind, group.calls, isError = output.isError, failedCount = group.failedCount)
  t.addCollapsibleBlock(blockId, @[heading & styleHint(" (click / Ctrl+O to expand)")],
    @[heading & styleHint(" (click / Ctrl+O to collapse)")] & itemLines)

type TurnActivity = object
  start, finalStart, failures: int
  names: seq[string]

proc rollupActivity(t: Transcript, activity: TurnActivity, elapsedMs = -1'i64) =
  if activity.failures > 0 or activity.names.len == 0: return
  let first = activity.start - t.prunedLines
  let past = activity.finalStart - t.prunedLines
  if first < 0 or past > t.lines.len or past - first < 8: return
  var reads, searches, edits, commands, other = 0
  for name in activity.names:
    case name
    of "read": inc reads
    of "grep", "find", "ls": inc searches
    of "edit", "write", "apply_patch", "delete_file", "move_file": inc edits
    of "bash", "powershell": inc commands
    else: inc other
  var parts: seq[string]
  if reads > 0: parts.add("read " & counted(reads, "file", "files"))
  if searches > 0: parts.add(counted(searches, "search", "searches"))
  if edits > 0: parts.add(counted(edits, "edit", "edits"))
  if commands > 0: parts.add("ran " & counted(commands, "command", "commands"))
  if other > 0: parts.add(counted(other, "tool call", "tool calls"))
  var label = "Worked"
  if elapsedMs >= 0:
    let duration = if elapsedMs >= 60_000:
        $(elapsedMs div 60_000) & "m " & $(elapsedMs div 1000 mod 60) & "s"
      else: $(elapsedMs div 1000) & "." & $(elapsedMs div 100 mod 10) & "s"
    label.add(" for " & duration)
  label.add(" · " & parts.join(", "))
  discard t.rollupLinesRange("turn:" & $activity.start, first, past,
    "  " & styleMuted("✧ " & label) & styleHint(" (click / Ctrl+O)"),
    "  " & styleBrand("✦ " & label) & styleHint(" (click to collapse)"))

proc restoreEntries(vp: DockViewport, branchEntries: openArray[SessionEntry],
                    banner: openArray[string], hideThinking: bool) =
  let (cols, _) = terminalSize()
  if not vp.preview.isNil:
    vp.preview.closePreview()
  vp.transcript = newTranscript()
  vp.activeTailLines.setLen(0)
  vp.clearDraftImages()
  var activity: TurnActivity
  vp.bannerActive = banner.len > 0 and branchEntries.len == 0
  if vp.bannerActive:
    vp.transcript.addLines(banner)
  var pending: OrderedTable[string, ToolDisplay]
  var group: ToolActivityGroup
  let cwd = viewportCwd(vp)
  for entry in branchEntries:
    if entry.kind == sekCompaction:
      discard vp.transcript.beginSegment(segNotice, "Context compacted", entry.id)
      vp.transcript.addLines(@[styleBrand("  ⟳ Conversation compacted"), ""])
    if entry.kind != sekMessage: continue
    let msg = entry.message
    case msg.role
    of mrUser:
      var text = stripAnsi(collectText(msg.userBlocks))
      var imgCount = 0
      for b in msg.userBlocks:
        if b.kind == ckImage: inc imgCount
      if imgCount > 0:
        let tag = "[" & $imgCount & (if imgCount == 1: " image]" else: " images]")
        text = if text.len > 0: text & "\n" & tag else: tag
      vp.transcript.separateUserBlock()
      discard vp.transcript.beginSegment(segUser, promptTitle(text), entry.id,
        prompt = promptEchoText(text))
      vp.transcript.addLines(renderUserPromptBlock(text, cols))
      activity = TurnActivity(start: vp.transcript.prunedLines + vp.transcript.lines.len)
      group = ToolActivityGroup()
    of mrAssistant:
      let thinking = stripAnsi(collectThinking(msg.assistantBlocks))
      if thinking.strip().len > 0 and not hideThinking:
        if vp.fullScreen:
          vp.transcript.addThought(thinking, cols, entryId = entry.id)
        else:
          discard vp.transcript.beginSegment(segThinking, entryId = entry.id)
          vp.transcript.addLines(renderThinkingLines(thinking, cols) & @[""])
      let text = stripAnsi(collectText(msg.assistantBlocks))
      if text.len > 0:
        if vp.fullScreen and msg.stopReason == srStop and collectToolCalls(msg.assistantBlocks).len == 0:
          activity.finalStart = vp.transcript.prunedLines + vp.transcript.lines.len
          vp.transcript.rollupActivity(activity)
          activity = TurnActivity(start: vp.transcript.prunedLines + vp.transcript.lines.len)
        discard vp.transcript.beginSegment(segAssistant, msg.model, entry.id)
        vp.transcript.addLines(indentLines(renderMarkdown(text, max(20, cols - 4), cwd)) & @[""])
      for call in collectToolCalls(msg.assistantBlocks):
        pending[call.id] = ToolDisplay(name: call.name, args: summarizeToolArgs(call.name, call.arguments, cwd))
      if msg.errorMessage.len > 0:
        discard vp.transcript.beginSegment(segNotice, entryId = entry.id)
        vp.transcript.addLines(@[styleError("  ✗ " & stripAnsi(msg.errorMessage))])
    of mrToolResult:
      let call = pending.getOrDefault(msg.toolCallId, ToolDisplay(name: msg.toolName))
      pending.del(msg.toolCallId)
      activity.names.add(call.name)
      if msg.isError: inc activity.failures
      vp.transcript.addToolActivity(group, msg.toolCallId, entry.id, call,
        ToolOutput(content: msg.resultBlocks, isError: msg.isError, diff: msg.diff), cols, vp.fullScreen)
    of mrSystem:
      discard
  for call in pending.values:
    discard vp.transcript.beginSegment(segTool, call.name)
    vp.transcript.addLines(["  " & styleMuted("· ") & toolCaption(oneLine(call.name), oneLine(call.args))])
  if vp.fullScreen: vp.redrawDock()
  else: vp.redrawDock(vp.transcript.lines)

proc restoreTranscript*(vp: DockViewport, banner: openArray[string] = []) =
  vp.restoreEntries(vp.rt.session.activeBranchEntries(), banner, vp.rt.cfg.settings.hideThinkingBlock)

proc restoreRemoteMessages*(vp: DockViewport, messages: JsonNode) =
  var entries: seq[SessionEntry]
  for node in messages:
    let msg = parseAgentMessage(node)
    if msg.isSome: entries.add(SessionEntry(kind: sekMessage, message: msg.get))
  vp.restoreEntries(entries, [], false)

type ConversationSearchItem* = object
  entryId*: string
  option*: QuestionOption

proc conversationSearchItems*(session: SessionManager): seq[ConversationSearchItem] =
  let branch = session.activeBranchEntries()
  for i in countdown(branch.high, 0):
    let entry = branch[i]
    var label, body: string
    case entry.kind
    of sekCompaction:
      label = "Summary"
      body = entry.summary
    of sekMessage:
      let message = entry.message
      case message.role
      of mrUser:
        label = "User"
        body = collectText(message.userBlocks)
      of mrAssistant:
        label = "Assistant"
        body = collectText(message.assistantBlocks)
        for call in collectToolCalls(message.assistantBlocks):
          body.add("\n" & call.name & " " & $call.arguments)
        if message.errorMessage.len > 0: body.add("\n" & message.errorMessage)
      of mrToolResult:
        label = "Tool · " & message.toolName
        body = collectText(message.resultBlocks)
        if message.diff.len > 0: body.add("\n" & message.diff)
      of mrSystem: continue
    else: continue
    body = stripAnsi(replaceInvalidUtf8(body)).strip()
    if body.len > 0:
      result.add(ConversationSearchItem(entryId: entry.id,
        option: QuestionOption(label: label & " · #" & $(i + 1), description: body)))

proc searchLineScore(line, phrase: string, terms: openArray[string]): int =
  let folded = strutils.splitWhitespace(toLower(stripAnsi(line))).join(" ")
  if phrase in folded: return terms.len + 1
  for term in terms:
    if term in folded: inc result

proc visibleSearchLine*(t: Transcript, entryId: string, terms: openArray[string]): int =
  let phrase = terms.join(" ")
  result = -1
  for i, line in t.lines:
    let segment = t.segments[t.segmentAt(i)]
    if segment.entryId != entryId or segment.kind == segThinking: continue
    let score = searchLineScore(line, phrase, terms)
    if score > terms.len: return i
    if score == terms.len and result < 0: result = i

proc showConversationMatch*(vp: DockViewport, item: ConversationSearchItem, query: string) =
  let terms = searchTerms(query)
  let phrase = terms.join(" ")
  let (cols, _) = terminalSize()
  let width = max(1, cols - 5)
  let body = item.option.description.splitLines()
  var matched = 0
  var best = 0
  for i, line in body:
    let score = searchLineScore(line, phrase, terms)
    if score > best:
      matched = i
      best = score
    if score > terms.len: break
  var lines = @[styleBold("  Conversation match · " & item.option.label)]
  for i in max(0, matched - 2) .. min(body.high, matched + 3):
    let preview = if i == matched: searchExcerpt(body[i], terms, width)
      else: truncateVisible(body[i], width)
    let content = fitScreenRow(preview, width)
    lines.add(if i == matched: "  " & styleBrand("› " & content) else: "    " & content)
  lines.add("")
  vp.transcript.scrollToBottom()
  vp.printAboveDock(lines)

proc formatSessionTimestamp(info: SessionSummaryInfo): string =
  if info.modifiedTime != Time():
    try:
      return info.modifiedTime.local().format("yyyy-MM-dd HH:mm")
    except CatchableError:
      discard
  let raw = info.timestamp.strip()
  if raw.len >= 16 and raw[10] in {'T', ' '}:
    return raw[0 ..< 10] & " " & raw[11 ..< 16]
  raw

proc formatSessionMsgCount(n: int): string =
  if n == 1: "1 msg" else: $n & " msgs"

proc shortenResumePath(path: string, maxCols = 24): string =
  let home = getHomeDir().strip(leading = false, chars = {'/', '\\'})
  var s = path.strip()
  if home.len > 0 and s.startsWith(home):
    s = "~" & s[home.len .. ^1]
  truncateVisible(s, maxCols)

proc shortResumeId(id: string): string =
  let s = id.strip()
  if s.len > 8: s[0 ..< 8] else: s

proc pickSavedSession*(sessions: openArray[SessionSummaryInfo],
                       showWorkspace = false,
                       title = "Resume session",
                       initialQuery = "",
                       selectedQuery: ptr string = nil,
                       allowToggleAll = false,
                       currentSessionId = ""): int =
  ## Unified 2-line resume display across Mote / Angus / Niya:
  ## Line 1: `<title>  ✓ current`
  ## Line 2: `<YYYY-MM-DD HH:MM> · <N msgs> · <workspace> · <short-id>`
  var options: seq[QuestionOption]
  for info in sessions:
    var label = info.displayName
    if currentSessionId.len > 0 and info.id == currentSessionId:
      label.add("  ✓ current")
    var meta: seq[string] = @[
      formatSessionTimestamp(info),
      formatSessionMsgCount(info.messageCount)
    ]
    if info.cwd.len > 0:
      meta.add(shortenResumePath(info.cwd, 24))
    meta.add(shortResumeId(info.id))
    options.add(QuestionOption(label: label, description: meta.join(" · ")))
  let toggleHint = if showWorkspace: "Ctrl+A current workspace" else: "Ctrl+A all workspaces"
  selectSearchableOption(title, options, initialQuery, selectedQuery = selectedQuery,
    allowToggleAll = allowToggleAll, toggleAllHint = toggleHint)

proc usageDelta*(after, before: Usage): Usage =
  Usage(
    inputTokens: max(0, after.inputTokens - before.inputTokens),
    outputTokens: max(0, after.outputTokens - before.outputTokens),
    cacheReadTokens: max(0, after.cacheReadTokens - before.cacheReadTokens),
    cacheWriteTokens: max(0, after.cacheWriteTokens - before.cacheWriteTokens),
    totalTokens: max(0, after.totalTokens - before.totalTokens),
    costTotal: max(0.0, after.costTotal - before.costTotal))

proc formatUsageReceipt*(usage: Usage, elapsedMs: int64): string =
  ## One dim line after a run: this run's tokens, cache use, and cost.
  var parts: seq[string] = @[]
  if usage.inputTokens > 0:
    parts.add("↑" & formatCompactCount(usage.inputTokens))
  if usage.outputTokens > 0:
    parts.add("↓" & formatCompactCount(usage.outputTokens))
  if usage.cacheReadTokens > 0:
    parts.add("R" & formatCompactCount(usage.cacheReadTokens))
  if usage.cacheWriteTokens > 0:
    parts.add("W" & formatCompactCount(usage.cacheWriteTokens))
  if usage.costTotal > 0.0:
    parts.add("$" & formatFloat(usage.costTotal, ffDecimal, 3))
  if parts.len == 0:
    return ""
  if elapsedMs > 0:
    parts.add(formatFloat(elapsedMs.float / 1000.0, ffDecimal, 1) & "s")
  "  ↳ " & parts.join(" · ")

proc makeInteractiveEventPrinter*(hideThinking: bool, vp: DockViewport = nil): AgentEventCallback =
  ## Build a streaming terminal renderer (dock-aware when vp != nil; standalone fallback otherwise).
  if vp.isNil:
    var inThinking = false
    var inText = false
    var mdStream = newStreamMarkdownRenderer()
    return proc(ev: AgentEvent) =
      case ev.kind
      of aekTurnStart:
        inThinking = false
        inText = false
        mdStream = newStreamMarkdownRenderer()
      of aekStream:
        case ev.streamEvent.kind
        of sekThinkingDelta:
          if not hideThinking:
            inThinking = true
            stdout.write(styleMuted(ev.streamEvent.thinkingDelta))
            stdout.flushFile()
        of sekTextDelta:
          if inThinking:
            stdout.write("\n\n")
            inThinking = false
          inText = true
          mdStream.feedDelta(ev.streamEvent.textDelta)
        of sekError:
          if inText: mdStream.finishStream(); inText = false
          stdout.writeLine(styleError("✗ " & ev.streamEvent.errorMsg))
        of sekRetryStart:
          stdout.writeLine(styleWarning("  ⟳ Retry " & $ev.streamEvent.retryAttempt & "/" &
            $ev.streamEvent.retryLimit & " in " &
            formatFloat(ev.streamEvent.retryDelayMs.float / 1000.0, ffDecimal, 1) & "s"))
        else: discard
      of aekToolStart:
        if inText: mdStream.finishStream(); inText = false
        let argSummary = oneLine(summarizeToolArgs(ev.toolName, ev.toolArgs))
        if inThinking:
          stdout.writeLine("")
          inThinking = false
        stdout.writeLine(styleMuted("· ") & toolCaption(ev.toolName, argSummary))
      of aekToolEnd:
        stdout.writeLine(toolResultCaption(toolCaption(ev.endToolName, ""), ev.toolOutput.isError, ev.toolOutput.diff))
        if ev.toolOutput.isError:
          let lines = collectText(ev.toolOutput.content).splitLines()
          if lines.len > 0: stdout.writeLine("  " & styleError(lines[0]))
        elif ev.toolOutput.diff.len > 0:
          renderColoredDiff(ev.toolOutput.diff)
        for line in subagentResultSummary(ev.endToolName, ev.toolOutput):
          stdout.writeLine(styleMuted("    " & line))
      of aekTurnEnd:
        if inText: mdStream.finishStream(); inText = false
      of aekNotice:
        stdout.writeLine(styleBrand("  " & ev.text))
      of aekRunEnd:
        if ev.finalMessage.stopReason in {srLength, srTurnLimit, srToolUse, srBudgetLimit, srTimeout, srSchemaError}:
          stdout.writeLine(styleWarning(runStopMessage(ev.finalMessage, ev.totalTurns)))
      else: discard

  # Docked TUI streaming printer: streams rendered Markdown & tool calls above the fixed bottom input bar
  var thinkingBuf = ""
  var inText = false
  var pending: OrderedTable[string, ToolDisplay]
  var group: ToolActivityGroup
  var firstTurnSegment = 0
  var activity: TurnActivity
  var batchTotal = 0
  var runWallStarted = getMonoTime()
  let streamCwd = viewportCwd(vp)
  var mdStream = newStreamMarkdownRenderer(0, streamCwd)

  proc showBatch() =
    if pending.len == 0:
      vp.setWorkingStatus("Thinking")
      return
    var label, hint: string
    for _, tool in pending.pairs:
      label = runningToolLabel(tool.name)
      hint = truncateVisible(oneLine(tool.args), 72)
      break
    if batchTotal > 1:
      label.add(" (" & $(batchTotal - pending.len) & "/" & $batchTotal & " done)")
    let now = getMonoTime()
    if not vp.batchActive:
      vp.batchActive = true
      vp.batchStarted = now
      vp.hintUntil = now
      vp.commandLines = 0
    vp.workingPhase = label
    if now >= vp.hintUntil or vp.workingDetail.len == 0:
      vp.workingDetail = hint
      vp.delayedHint = ""
      vp.hintUntil = now + initDuration(milliseconds = 550)
    else:
      vp.delayedHint = hint

  proc flushThinkingAboveDock(cols: int) =
    if thinkingBuf.len == 0: return
    let text = stripAnsi(thinkingBuf)
    thinkingBuf.setLen(0)
    if text.strip().len == 0: return
    let elapsedMs = (getMonoTime() - vp.thoughtStarted).inMilliseconds
    vp.transcript.addThought(text, cols, elapsedMs)

  proc flushTextAboveDock() =
    if inText:
      let rem = indentLines(mdStream.flushStreamMarkdown(), "  ")
      vp.activeTailLines.setLen(0)
      if rem.len > 0:
        vp.redrawDock(rem & @[""])
      else:
        vp.redrawDock()
      inText = false

  result = proc(ev: AgentEvent) =
    let (cols, rows) = terminalSize()
    mdStream.maxWidth = max(28, cols - 4)
    mdStream.cwd = streamCwd
    let maxErasable = rows - 1

    case ev.kind
    of aekRunStart:
      activity = TurnActivity(start: vp.transcript.prunedLines + vp.transcript.lines.len)
      runWallStarted = getMonoTime()
      vp.setWorkingStatus("Thinking")

    of aekMessage:
      let current = vp.transcript.currentSegment()
      if ev.observedMessage.role == mrUser:
        activity = TurnActivity(start: vp.transcript.prunedLines + vp.transcript.lines.len)
        if vp.transcript.segments[current].kind == segUser and vp.transcript.segments[current].entryId.len == 0:
          vp.transcript.segments[current].entryId = ev.observedEntryId
        vp.redrawDock()
      elif ev.observedMessage.role == mrToolResult and vp.transcript.segments[current].kind == segTool and
          vp.transcript.segments[current].entryId.len == 0:
        vp.transcript.segments[current].entryId = ev.observedEntryId

    of aekTurnStart:
      firstTurnSegment = vp.transcript.prunedSegments + vp.transcript.segments.len
      thinkingBuf = ""
      vp.thoughtStarted = getMonoTime()
      inText = false
      mdStream = newStreamMarkdownRenderer(max(28, cols - 4), streamCwd)
      vp.setWorkingStatus("Thinking")
      vp.redrawDock()

    of aekStream:
      let sev = ev.streamEvent
      case sev.kind
      of sekThinkingDelta:
        if not hideThinking:
          if inText:
            flushTextAboveDock()
            vp.thoughtStarted = getMonoTime()
          thinkingBuf.add(sev.thinkingDelta)
          let preview = thoughtPreview(thinkingBuf)
          if preview.len > 0:
            vp.setWorkingStatus("Thought", preview)
          vp.redrawDock()

      of sekTextDelta:
        flushThinkingAboveDock(cols)
        if not inText:
          activity.finalStart = vp.transcript.prunedLines + vp.transcript.lines.len
          discard vp.transcript.beginSegment(segAssistant,
            if vp.rt.isNil: vp.remoteStatus.modelLabel else: vp.rt.currentModel.id)
        inText = true
        vp.setWorkingStatus("Generating")
        let (committed, activeTail) = mdStream.stepStreamMarkdown(sev.textDelta,
          if vp.fullScreen: 0 else: maxErasable)
        vp.activeTailLines = indentLines(activeTail, "  ")
        vp.redrawDock(indentLines(committed, "  "))

      of sekToolCallStart:
        flushThinkingAboveDock(cols)
        if inText:
          flushTextAboveDock()
        vp.setWorkingStatus("Preparing tool", sev.callName)
        vp.redrawDock()

      of sekError:
        flushThinkingAboveDock(cols)
        if inText:
          flushTextAboveDock()
        vp.setWorkingStatus()
        vp.activeTailLines.setLen(0)
        discard vp.transcript.beginSegment(segNotice)
        vp.redrawDock(@["  " & styleError("✗ " & sev.errorMsg), ""])

      of sekRetryStart:
        flushThinkingAboveDock(cols)
        if inText:
          flushTextAboveDock()
        vp.activeTailLines.setLen(0)
        vp.setWorkingStatus("Retrying", "attempt " & $sev.retryAttempt & " of " & $sev.retryLimit)
        vp.redrawDock(@["  " & styleWarning("⟳ Retry " & $sev.retryAttempt & "/" & $sev.retryLimit &
          " in " & formatFloat(sev.retryDelayMs.float / 1000.0, ffDecimal, 1) & "s")])

      of sekRetryEnd:
        vp.thoughtStarted = getMonoTime()
        vp.setWorkingStatus("Thinking")
        vp.redrawDock()

      else:
        discard

    of aekToolStart:
      flushThinkingAboveDock(cols)
      if inText:
        flushTextAboveDock()
      let cwd = if vp.rt.isNil: "" else: vp.rt.cfg.cwd
      let args = summarizeToolArgs(ev.toolName, ev.toolArgs, cwd)
      if pending.len == 0: batchTotal = 0
      if ev.toolCallId notin pending: inc batchTotal
      pending[ev.toolCallId] = ToolDisplay(name: ev.toolName, args: args)
      showBatch()
      vp.redrawDock()

    of aekToolUpdate:
      if ev.updateToolCallId in pending and activityKind(ev.updateToolName) == activityCommand:
        # Updates contain cumulative, bounded output. Never count the same line twice.
        let lines = ev.partialOutput.count('\n') +
          int(ev.partialOutput.len > 0 and not ev.partialOutput.endsWith("\n"))
        vp.commandLines = max(vp.commandLines, lines)

    of aekToolEnd:
      activity.names.add(ev.endToolName)
      if ev.toolOutput.isError: inc activity.failures
      activity.finalStart = -1
      let call = pending.getOrDefault(ev.endToolCallId, ToolDisplay(name: ev.endToolName))
      pending.del(ev.endToolCallId)
      vp.transcript.addToolActivity(group, ev.endToolCallId, "", call, ev.toolOutput, cols, expandable = true)
      showBatch()
      vp.redrawDock()

    of aekCompaction:
      if ev.summaryText.len == 0: return
      discard vp.transcript.beginSegment(segNotice)
      vp.redrawDock(@["  " & styleBrand("⟳ Auto-compacted conversation (" & $ev.tokensBefore & " est. tokens summarized)")])

    of aekTurnEnd:
      pending.clear()
      flushThinkingAboveDock(cols)
      if inText:
        flushTextAboveDock()

    of aekAssistantEnd:
      flushThinkingAboveDock(cols)
      if vp.workingPhase == "Thought":
        vp.setWorkingStatus("Generating")
      let startSeg = max(0, firstTurnSegment - vp.transcript.prunedSegments)
      for i in startSeg ..< vp.transcript.segments.len:
        vp.transcript.segments[i].entryId = ev.assistantEntryId
      vp.redrawDock()

    of aekNotice:
      vp.printAboveDock("  " & styleBrand(ev.text))

    of aekRunEnd:
      flushThinkingAboveDock(cols)
      vp.setWorkingStatus()
      vp.activeTailLines.setLen(0)
      if vp.fullScreen and ev.finalMessage.stopReason == srStop:
        vp.transcript.rollupActivity(activity, (getMonoTime() - runWallStarted).inMilliseconds)
      if ev.finalMessage.stopReason in {srLength, srTurnLimit, srToolUse, srBudgetLimit, srTimeout, srSchemaError}:
        discard vp.transcript.beginSegment(segNotice)
        vp.redrawDock(@["  " & styleWarning(runStopMessage(ev.finalMessage, ev.totalTurns))])
      else:
        vp.redrawDock()
      vp.flushPaint(immediate = true)
    else: discard

proc interactiveSecurityPrompt*(action: PermissionAction, target: string, reason: string): PermissionDecision =
  if not isInteractiveTerminal():
    return pdDeny
  let safeTarget = fitScreenRow(stripAnsi(target).replace("\n", "\\n").replace("\r", "\\r"), high(int))
  var reasonLines: seq[string] = @[]
  for line in reason.splitLines():
    reasonLines.add(fitScreenRow(stripAnsi(line), high(int)))
  var options = @[QuestionOption(label: "Allow once", description: "Permit this operation")]
  let sessionLabel = action.sessionPermissionLabel()
  if sessionLabel.len > 0:
    options.add(QuestionOption(label: sessionLabel,
      description: "Expires when the session changes or closes"))
  options.add(QuestionOption(label: "Deny", description: "Block this operation and inform the agent"))
  let ans = promptQuestionWidget(AskQuestionItem(
    id: "sec_prompt",
    header: "Security Guard",
    question: reasonLines.join("\n") & "\n  Target: " & safeTarget,
    options: options,
    multiSelect: false,
    allowOther: false
  ))
  if ans.cancelled or ans.selected.len == 0:
    return pdDeny
  if ans.selected[0] == "Allow once":
    return pdAllow
  if sessionLabel.len > 0 and ans.selected[0] == sessionLabel:
    return pdAllowSession
  pdDeny
