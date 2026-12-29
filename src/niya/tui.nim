# Interactive Docked TUI (persistent bottom input bar, live status border, searchable /model selector, streaming Markdown), print & JSONL modes.

import std/[algorithm, atomics, base64, json, monotimes, options, os, osproc, sequtils, sets, streams, strutils, tables, tempfiles, times]
when not defined(windows):
  from std/posix import STDOUT_FILENO, SIGTERM, SIGHUP, write, exitnow, signal
from std/unicode import toLower
import ./[types, config, trust, provider, tools, skills, mcp, session, agent, brand, event_json, terminal_io, keybindings, editor, markdown, viewport, file_preview, utf8, release_info, herdr, program_status, workspace_diff, subagents, subagent_profiles, rewind, file_snapshots, taint, goal, plan_state, session_ops, turn_runner, jsonschema, shell_tasks, doctor, memory, checkpoint]

type
  DraftImage = object
    name: string
    bytes: int
    image: ContentBlock
    preview: seq[string]
    previewLoaded: bool

  DockViewport* = ref object
    rt*: AgentRuntime
    remoteStatus*: EditorStatusInfo
    ed*: InputEditor
    transcript*: Transcript
    followUpKeys: set[KeyKind]
    gitBranch*: string
    workingPhase: string
    workingDetail: string
    delayedHint: string
    hintUntil, batchStarted: MonoTime
    commandLines: int
    batchActive: bool
    workingStarted: MonoTime
    thoughtStarted: MonoTime
    drawnWorkingTick: int64
    contextPct: int
    activeTailLines*: seq[string]
    queuedShellCommands: seq[string]
    shellTasksOpen*, shellTaskLogOpen*: bool
    shellTaskIndex*, shellTaskSelectedId*, shellTaskLogScrollUp*, drawnShellTaskCount: int
    shellTaskNotice*: string
    nextShellTaskPaint: MonoTime
    draftImages: seq[DraftImage]
    attachmentIndex: int
    mouseSelection: Option[ScreenSelection]
    drawnFrame: seq[string]
    drawnCaret: EditorCaret
    drawnSize: tuple[cols: int, rows: int]
    drawnHistory: HistoryView
    preview*: FilePreviewState
    drawnLayout: ScreenLayout
    mousePressPoint: ScreenPoint
    selectingHistory, dragging: bool
    dragPoint: ScreenPoint
    nextDragScroll: MonoTime
    paintPending: bool
    nextPaint: MonoTime
    pendingKey: Option[KeyEvent]
    programStatus*: ProgramStatusReporter
    bannerActive*: bool
    suspended*: bool
    fullScreen*: bool

  ModelPickResult = object
    cancelled: bool
    chosenModel: ModelConfig
    saveAsDefault: bool

var activeTurnRunning: Atomic[bool]
var sigintAbortRequested: Atomic[bool]
var sigintCount: Atomic[int]
var sigintExitRequested: Atomic[bool]

when not defined(windows):
  const TermResetSeq = "\x1b[?2026l\x1b[?2004l\x1b[?1006l\x1b[?1002l\x1b[r\x1b[?7h\x1b[0m\x1b[?25h\x1b[?1049l\n"

  proc handleTermSignal(sig: cint) {.noconv.} =
    # Async-signal-safe: immediately restore terminal modes and request graceful exit;
    # a second termination signal exits immediately so stuck processes cannot hang.
    let first = not sigintExitRequested.exchange(true, moAcquireRelease)
    sigintAbortRequested.store(true, moRelease)
    if not first or sig == SIGHUP:
      discard posix.write(STDOUT_FILENO, cstring(TermResetSeq), TermResetSeq.len)
      exitnow(128 + sig)

proc installCtrlCHandler() =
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
          discard posix.write(STDOUT_FILENO, cstring(TermResetSeq), TermResetSeq.len)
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
        "/resume                   Browse saved sessions in the current workspace",
        "/resume --all             Browse saved sessions across all workspaces",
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

proc isDockedActive(vp: DockViewport): bool =
  not vp.isNil and vp.fullScreen and not vp.suspended

proc previewOpen(vp: DockViewport): bool =
  not vp.isNil and not vp.preview.isNil and vp.preview.open

proc viewportCwd(vp: DockViewport): string =
  if not vp.isNil and not vp.rt.isNil: vp.rt.cfg.cwd else: ""

proc setWorkingStatus(vp: DockViewport, phase = "", detail = "") =
  vp.workingPhase = phase
  vp.workingDetail = detail
  vp.batchActive = false
  vp.delayedHint = ""
  vp.commandLines = 0

const FrameIntervalMs = 17

const ThinkingFrameMs = 100

proc oneLine(text: string): string =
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

proc isDroppedAbsolutePath(path: string): bool =
  when defined(windows):
    path.startsWith("\\\\") or path.startsWith("//") or
      (path.len >= 3 and path[0] in {'A'..'Z', 'a'..'z'} and path[1] == ':' and path[2] in {'/', '\\'})
  else:
    path.startsWith('/')

proc droppedImagePaths(paste: string): seq[string] =
  let input = paste.strip()
  if input.len == 0 or '\0' in input:
    return
  # Some terminals paste a single path with literal spaces.
  if isDroppedAbsolutePath(input) and detectPromptImageMime(input).len > 0 and fileExists(input):
    return @[input]
  when defined(windows):
    result = parseCmdLine(input)
  else:
    var word = ""
    var quote = '\0'
    var i = 0
    while i < input.len:
      let ch = input[i]
      if ch == '\\' and quote != '\'' and i + 1 < input.len:
        inc i
        word.add(input[i])
      elif quote != '\0':
        if ch == quote: quote = '\0'
        else: word.add(ch)
      elif ch in {'"', '\''}:
        quote = ch
      elif ch in Whitespace:
        if word.len > 0:
          result.add(word)
          word = ""
      else:
        word.add(ch)
      inc i
    if quote != '\0':
      return @[]
    if word.len > 0: result.add(word)
  for path in result:
    if not isDroppedAbsolutePath(path) or detectPromptImageMime(path).len == 0 or not fileExists(path):
      return @[]

proc clearDraftImages*(vp: DockViewport) =
  if vp.isNil:
    return
  vp.draftImages.setLen(0)
  vp.attachmentIndex = -1

proc takeDraftImages(vp: DockViewport): seq[ContentBlock] =
  for attachment in vp.draftImages:
    result.add(attachment.image)
  vp.clearDraftImages()

proc attachClipboardImage(vp: DockViewport): string =
  let clip = readClipboardImage()
  if not clip.ok: return clip.error
  let padding = if clip.dataBase64.endsWith("=="): 2
                elif clip.dataBase64.endsWith("="): 1 else: 0
  vp.draftImages.add(DraftImage(name: "Clipboard image", bytes: clip.dataBase64.len div 4 * 3 - padding,
    image: imageBlock(clip.dataBase64, clip.mimeType)))

proc attachDroppedImages(vp: DockViewport, paste: string, permission: PermissionPromptCallback): bool =
  let paths = droppedImagePaths(paste)
  for path in paths:
    let mime = detectPromptImageMime(path)
    try:
      let denial = vp.rt.security.checkFileRead(path, permission)
      if denial.len > 0:
        vp.printAboveDock(styleWarning(denial))
        continue
      let file = open(path)
      defer: file.close()
      let size = file.getFileSize()
      if size <= 0 or size > MaxAttachmentBytes:
        vp.printAboveDock(styleWarning("Cannot attach " & path.extractFilename() & " (expected 1 byte to 10 MB)"))
        continue
      var data = newString(size.int)
      if file.readChars(data) != data.len or not file.endOfFile():
        vp.printAboveDock(styleWarning("Image changed while reading " & path.extractFilename()))
        continue
      let valid = case mime
        of "image/png": data.startsWith("\x89PNG\r\n\x1a\n")
        of "image/jpeg": data.startsWith("\xff\xd8\xff")
        of "image/gif": data.startsWith("GIF87a") or data.startsWith("GIF89a")
        of "image/webp": data.len >= 12 and data.startsWith("RIFF") and data[8 .. 11] == "WEBP"
        else: false
      if not valid:
        vp.printAboveDock(styleWarning("Invalid image " & path.extractFilename()))
        continue
      vp.draftImages.add(DraftImage(name: path.extractFilename(), bytes: data.len,
        image: imageBlock(base64.encode(data), mime)))
    except CatchableError:
      vp.printAboveDock(styleWarning("Cannot read image " & path.extractFilename()))
  paths.len > 0

proc attachmentLabel(image: DraftImage): string =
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
    let decoder = startProcess(chafa, args = ["--format=symbols", "--size=22x4",
      "--colors=full", "--animate=off", "--probe=off", path], options = {poStdErrToStdOut})
    defer: decoder.close()
    decoder.inputStream().close()
    let output = decoder.outputStream().readAll()
    if decoder.waitForExit() == 0:
      for row in output.splitLines():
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
  let summary = if count == 1 and not expanded: attachmentLabel(vp.draftImages[0])
                else: $count & (if count == 1: " image attached" else: " images attached")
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

proc shellTaskRow(task: ShellTaskInfo): string =
  "#" & $task.id & "  " & task.stateLabel() & "   " & oneLine(task.command)

proc shellTaskLogLines(tail: ShellTaskLog): seq[string] =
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

proc flushPaint(vp: DockViewport, immediate = false) =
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

proc refreshWorkingPaint(vp: DockViewport) =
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

proc applyScrollKey*(vp: DockViewport, ev: KeyEvent): bool =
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

proc pollDockKey(vp: DockViewport, timeoutMs: int): Option[KeyEvent] =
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

proc handleDockKey(vp: DockViewport, ev: KeyEvent,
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
        vp.draftImages.delete(vp.attachmentIndex)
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
    if not vp.rt.isNil and shellPrefixLen(vp.ed.currentText()) == 0:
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

proc renderColoredDiff*(diff: string) =
  for l in formatColoredDiffLines(diff):
    stdout.writeLine(l)

proc handleWorkspaceDiff(vp: DockViewport, abort: AbortFlag = nil,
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

proc visibleSearchLine(t: Transcript, entryId: string, terms: openArray[string]): int =
  let phrase = terms.join(" ")
  result = -1
  for i, line in t.lines:
    let segment = t.segments[t.segmentAt(i)]
    if segment.entryId != entryId or segment.kind == segThinking: continue
    let score = searchLineScore(line, phrase, terms)
    if score > terms.len: return i
    if score == terms.len and result < 0: result = i

proc showConversationMatch(vp: DockViewport, item: ConversationSearchItem, query: string) =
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

proc pickSavedSession*(sessions: openArray[SessionSummaryInfo],
                       showWorkspace = false,
                       title = "Resume session",
                       initialQuery = ""): int =
  var options: seq[QuestionOption]
  for info in sessions:
    let wsTag = if showWorkspace and info.cwd.len > 0:
        "[" & lastPathPart(info.cwd) & "] "
      else: ""
    options.add(QuestionOption(label: info.displayName,
      description: wsTag & info.id & " · " & $info.messageCount & " messages · " & info.timestamp))
  selectSearchableOption(title, options, initialQuery)

proc usageDelta(after, before: Usage): Usage =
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

# Interactive Searchable `/model` Selector (aligned with Pi's ModelSelectorComponent)

proc promptModelSelector*(rt: AgentRuntime, initialQuery = ""): ModelPickResult =
  ## Open an interactive searchable `/model` picker showing configured providers by default (with Ctrl+A all-models toggle & Ctrl+S save default).
  if not isInteractiveTerminal():
    return ModelPickResult(cancelled: true)

  var showAll = false
  var query = initialQuery.strip()
  var selectedIdx = 0
  var renderedLines = 0

  proc computeFiltered(): seq[tuple[model: ModelConfig, configured: bool, score: int]] =
    # When user types a search query that matches unconfigured built-ins (e.g. `6.2` or `openai`), include them automatically
    let pool = rt.providerRegistry.listSelectableModels(rt.cfg, rt.cliApiKey, includeUnconfigured = showAll or query.len > 0)
    for (m, isCfg) in pool:
      let searchTarget = m.provider & " " & m.provider & "/" & m.id & " " & m.id & " " & m.name
      let sc = if query.len == 0: 100 else: fuzzyScore(query, searchTarget)
      if sc > 0:
        let isCur = (m.provider == rt.currentModel.provider and m.id == rt.currentModel.id)
        let isDef = (m.provider == rt.cfg.settings.defaultProvider and m.id == rt.cfg.settings.defaultModel)
        let rankBonus = (if isCur and query.len == 0: 2000 elif isDef and query.len == 0: 1000 elif isCfg: 200 else: 0)
        result.add((m, isCfg, sc + rankBonus))
    result.sort(proc(a, b: tuple[model: ModelConfig, configured: bool, score: int]): int =
      let c = cmp(b.score, a.score)
      if c != 0: return c
      let p = cmp(a.model.provider, b.model.provider)
      if p != 0: return p
      cmp(a.model.id, b.model.id)
    )

  enterRawTerminalMode()
  defer:
    exitRawTerminalMode()

  var firstFrame = true
  while true:
    let (cols, _) = terminalSize()
    let items = computeFiltered()
    if firstFrame:
      firstFrame = false
      for idx, item in items.pairs:
        if item.model.provider == rt.currentModel.provider and item.model.id == rt.currentModel.id:
          selectedIdx = idx
          break
    if items.len == 0:
      selectedIdx = 0
    else:
      selectedIdx = clamp(selectedIdx, 0, items.high)

    var frame: seq[string] = @[]
    let rule = styleBorder("─".repeat(cols))
    frame.add(rule)
    let scopeNote = if showAll:
      styleBrand("Showing all built-in & configured models") & styleMuted(" (Ctrl+A configured only)")
    else:
      styleBrand("Only showing models from configured providers.") & styleMuted(" Use /login or Ctrl+A for all.")
    frame.add("  " & truncateVisible(scopeNote, max(20, cols - 4)))

    let cursorBlk = if colorsActive(): "\x1b[7m \x1b[27m" else: "▏"
    let filterDisp = if query.len > 0: query & cursorBlk else: cursorBlk & styleMuted(" Filter by provider or model name…")
    frame.add("  " & styleBold(styleBrand("▸ ")) & truncateVisible(filterDisp, max(16, cols - 6)))
    frame.add("")

    if items.len == 0:
      frame.add("    " & styleMuted("No matching models. Press Backspace or Ctrl+A to show unconfigured providers."))
    else:
      let maxShown = min(10, items.len)
      var startIdx = 0
      if selectedIdx >= maxShown:
        startIdx = selectedIdx - maxShown + 1
      for idx in startIdx ..< min(items.len, startIdx + maxShown):
        let (m, isCfg, _) = items[idx]
        let isSel = (idx == selectedIdx)
        let isCur = (m.provider == rt.currentModel.provider and m.id == rt.currentModel.id)
        let isDef = (m.provider == rt.cfg.settings.defaultProvider and m.id == rt.cfg.settings.defaultModel)
        let ptrStr = if isSel: styleBrand("  ❯ ") else: "    "
        let fullId = m.provider & "/" & m.id
        let distinctName = if m.name.toLowerAscii() != m.id.toLowerAscii(): " · " & m.name else: ""
        var badges = ""
        if isCur: badges.add(styleSuccess(" [current]"))
        if isDef: badges.add(styleBrand(" [default]"))
        if not isCfg: badges.add(styleWarning(" [no key]"))

        var caps: seq[string] = @[formatCompactCount(m.contextWindow) & " ctx"]
        if "image" in m.inputs: caps.add("vision")
        if m.reasoning: caps.add("thinking")
        let metaRight = styleMuted(" (" & caps.join(", ") & ")")

        let primary = (if isSel: styleBold(styleBrand(fullId)) else: fullId) &
                      (if distinctName.len > 0: styleMuted(distinctName) else: "") & badges & metaRight
        let row = ptrStr & truncateVisible(primary, max(20, cols - 6))
        frame.add(if isSel: selectedRow(row, cols - 1) else: row)

      if items.len > maxShown:
        frame.add(styleMuted("    (" & $(selectedIdx + 1) & "/" & $items.len & ")"))

    frame.add("")
    frame.add(styleMuted(truncateVisible("  Enter select · Ctrl+S set as default · Ctrl+A toggle all · Esc cancel", cols)))
    frame.add(rule)

    beginSyncOutput()
    clearRenderedLines(renderedLines)
    for l in frame:
      stdout.write(l & "\n")
    renderedLines = frame.len
    endSyncOutput()

    let ev = readRawKey()
    case ev.kind
    of kkUp, kkCtrlP, kkShiftTab:
      if items.len > 0:
        selectedIdx = if selectedIdx == 0: items.high else: selectedIdx - 1
    of kkDown, kkTab, kkCtrlN:
      if items.len > 0:
        selectedIdx = (selectedIdx + 1) mod items.len
    of kkCtrlA:
      showAll = not showAll
      selectedIdx = 0
    of kkBackspace:
      if query.len > 0:
        let cut = prevUtf8Index(query, query.len)
        query = query[0 ..< cut]
        selectedIdx = 0
    of kkCtrlU, kkCtrlW:
      query = ""
      selectedIdx = 0
    of kkEnter, kkNewline, kkAltEnter:
      clearRenderedLines(renderedLines)
      if items.len > 0:
        return ModelPickResult(cancelled: false, chosenModel: items[selectedIdx].model, saveAsDefault: false)
      elif query.strip().len > 0:
        let (adhoc, _) = rt.providerRegistry.resolveModel(rt.cfg, query.strip(), cliApiKey = rt.cliApiKey)
        return ModelPickResult(cancelled: false, chosenModel: adhoc, saveAsDefault: false)
      return ModelPickResult(cancelled: true)
    of kkCtrlS:
      clearRenderedLines(renderedLines)
      if items.len > 0:
        return ModelPickResult(cancelled: false, chosenModel: items[selectedIdx].model, saveAsDefault: true)
      return ModelPickResult(cancelled: true)
    of kkEscape, kkCtrlC, kkCtrlD, kkEof:
      clearRenderedLines(renderedLines)
      return ModelPickResult(cancelled: true)
    of kkSpace, kkChar:
      let s = if ev.text.len > 0: ev.text elif ev.ch != '\0': $ev.ch else: ""
      if s.len > 0:
        query.add(s)
        selectedIdx = 0
    else:
      discard

# Interactive trust & runtime security prompts (suspend dock cleanly while prompting)

proc interactiveProjectTrustPrompt*(projectPath: string): Option[tuple[trusted: bool, persist: bool]] =
  if not isInteractiveTerminal():
    return none(tuple[trusted: bool, persist: bool])
  let ans = promptQuestionWidget(AskQuestionItem(
    id: "project_trust",
    header: "Security",
    question: "Trust project configuration (.niya / .agents/skills) in " & projectPath & "?",
    options: @[
      QuestionOption(label: "Trust and remember", description: "Save trust decision in ~/.niya/agent/trust.json"),
      QuestionOption(label: "Trust for this session only", description: "Load project resources once without saving"),
      QuestionOption(label: "Do not trust (Recommended for unknown repos)", description: "Skip project settings, MCP servers, prompts, and skills")
    ],
    multiSelect: false,
    allowOther: false
  ))
  if ans.cancelled or ans.selected.len == 0:
    return some((trusted: false, persist: false))
  case ans.selected[0]
  of "Trust and remember":
    some((trusted: true, persist: true))
  of "Trust for this session only":
    some((trusted: true, persist: false))
  else:
    some((trusted: false, persist: false))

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

# Print (-p) and JSONL (--mode json) non-interactive runners

type
  HeadlessOptions* = object
    outputSchemaRaw*: string
    outputFile*: string
    maxCostUsd*: float
    timeoutSeconds*: int

proc parseOutputSchemaSpec(raw, cwd: string): JsonNode =
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return nil
  let candidate = resolvePathFrom(trimmed, cwd)
  let text = if fileExists(candidate): stripUtf8Bom(readFile(candidate)) else: trimmed
  let parsed = parseJson(text)
  if parsed.kind != JObject:
    raise newException(IOError, "--output-schema must be a JSON Schema object")
  let unsupported = jsonschema.unsupportedKeywords(parsed)
  if unsupported.len > 0:
    raise newException(IOError,
      "--output-schema cannot enforce " & unsupported.join("; "))
  parsed

proc prepareHeadlessRun(rt: AgentRuntime, headless: HeadlessOptions):
    tuple[schema: JsonNode, prevCost: float, prevTimeout: int, prevAppends: seq[string]] =
  result.prevCost = rt.maxCostUsd
  result.prevTimeout = rt.timeoutSeconds
  result.prevAppends = rt.cliAppendPrompts
  if headless.maxCostUsd > 0.0:
    rt.maxCostUsd = headless.maxCostUsd
  if headless.timeoutSeconds > 0:
    rt.timeoutSeconds = headless.timeoutSeconds
  if headless.outputSchemaRaw.strip().len > 0:
    result.schema = parseOutputSchemaSpec(headless.outputSchemaRaw, rt.cfg.cwd)
    rt.cliAppendPrompts.add(
      "Return ONLY a valid JSON value matching this JSON Schema (no markdown fences or extra prose):\n" &
      encodeJsonUtf8(result.schema)
    )

proc validateAndWriteHeadlessOutput(
  finalMsg: var AgentMessage,
  schema: JsonNode,
  outputFile, cwd: string
): tuple[exitCode: int, outText: string, schemaErr: string] =
  result.exitCode = runExitCode(finalMsg.stopReason)
  result.outText = if finalMsg.stopReason == srError: "" else: collectText(finalMsg.assistantBlocks)
  if not schema.isNil and result.exitCode == 0:
    let extracted = jsonschema.extractJson(result.outText)
    if extracted.value.isNone:
      finalMsg.stopReason = srSchemaError
      finalMsg.errorMessage = if extracted.error.len > 0: extracted.error
        else: "Output did not contain a valid JSON value matching --output-schema"
      return (runExitCode(srSchemaError), result.outText, finalMsg.errorMessage)
    let errs = jsonschema.validate(schema, extracted.value.get)
    if errs.len > 0:
      finalMsg.stopReason = srSchemaError
      finalMsg.errorMessage = "Output failed --output-schema validation: " & errs.join("; ")
      return (runExitCode(srSchemaError), result.outText, finalMsg.errorMessage)
    result.outText = encodeJsonUtf8(extracted.value.get)
  if outputFile.strip().len > 0 and result.exitCode == 0:
    let dest = resolvePathFrom(outputFile.strip(), cwd)
    writeFileAtomic(dest, result.outText & (if result.outText.endsWith("\n"): "" else: "\n"))

proc runPrintMode*(rt: AgentRuntime, prompt: string, explicitFiles: seq[string],
                   headless = HeadlessOptions()): int =
  ## Run one prompt to completion, printing the final assistant text (Markdown-rendered when TTY, raw when piped).
  let createdShellTasks = rt.shellTasks.isNil
  if createdShellTasks:
    let storeDir = if not rt.session.isNil and rt.session.persist:
        shellTaskStoreDir(rt.cfg.agentDir, rt.cfg.cwd)
      else: ""
    rt.shellTasks = newShellTaskManager(storeDir)
  if not rt.noTools and not rt.toolRegistry.isNil:
    rt.toolRegistry.enableShellTaskParameters()
  defer:
    if createdShellTasks and not rt.shellTasks.isNil:
      rt.shellTasks.close()
      rt.shellTasks = nil
  let prep = prepareHeadlessRun(rt, headless)
  defer:
    rt.maxCostUsd = prep.prevCost
    rt.timeoutSeconds = prep.prevTimeout
    rt.cliAppendPrompts = prep.prevAppends
  var finalMsg = rt.runPrompt(prompt, explicitFiles)
  let (exitCode, txt, schemaErr) = validateAndWriteHeadlessOutput(finalMsg, prep.schema, headless.outputFile, rt.cfg.cwd)
  if txt.len > 0 and schemaErr.len == 0:
    if prep.schema.isNil and colorsActive() and isStdoutTty():
      let (cols, _) = terminalSize()
      stdout.writeLine(renderMarkdownText(txt, max(40, cols - 2), rt.cfg.cwd))
    else:
      stdout.writeLine(txt)
  if exitCode != 0:
    stderr.writeLine("Error: " & runStopMessage(finalMsg, rt.maxTurnsPerRun))
  exitCode

proc runJsonMode*(rt: AgentRuntime, prompt: string, explicitFiles: seq[string],
                  headless = HeadlessOptions()): int =
  ## Run one prompt to completion, emitting structured JSONL agent events on stdout.
  let createdShellTasks = rt.shellTasks.isNil
  if createdShellTasks:
    let storeDir = if not rt.session.isNil and rt.session.persist:
        shellTaskStoreDir(rt.cfg.agentDir, rt.cfg.cwd)
      else: ""
    rt.shellTasks = newShellTaskManager(storeDir)
  if not rt.noTools and not rt.toolRegistry.isNil:
    rt.toolRegistry.enableShellTaskParameters()
  defer:
    if createdShellTasks and not rt.shellTasks.isNil:
      rt.shellTasks.close()
      rt.shellTasks = nil
  let prep = prepareHeadlessRun(rt, headless)
  defer:
    rt.maxCostUsd = prep.prevCost
    rt.timeoutSeconds = prep.prevTimeout
    rt.cliAppendPrompts = prep.prevAppends
  writeAgentJson(rt.session.sessionHeaderToJson())
  var finalMsg = rt.runPrompt(prompt, explicitFiles, onEvent = makeJsonEventPrinter())
  let (exitCode, _, schemaErr) = validateAndWriteHeadlessOutput(finalMsg, prep.schema, headless.outputFile, rt.cfg.cwd)
  if schemaErr.len > 0:
    writeAgentJson(%*{"type": "schema_error", "error": schemaErr, "exitCode": exitCode})
  exitCode

# Slash command handlers

type HelpSection = tuple[title: string, rows: seq[(string, string)]]

const
  inputShortcutRows: seq[(string, string)] = @[
    ("Tab · Shift+Tab", "Complete /commands, models, @files; Shift+Tab toggles permission mode"),
    ("Enter · Alt+Enter", "Send or steer during a reply; Alt+Enter (Ctrl+Q on Windows) queues follow-up"),
    ("Esc · Ctrl+C", "Stop the reply or clear the input"),
    ("Ctrl+O · Ctrl+V", "Expand details or draft images; Ctrl+V attaches a clipboard PNG"),
    ("@<path>", "Mention a workspace file (Tab completes paths)"),
    ("!<cmd> · !!<cmd>", "Run shell command (! adds output to context, !! stays local)"),
  ]

  hotkeySections: seq[HelpSection] = @[
    ("Submit", @[
      ("Enter", "Send, or queue a steering message during a reply"),
      ("Alt+Enter", "Queue a follow-up after the reply (Ctrl+Q on Windows)"),
      ("Ctrl+J · Shift+Enter", "Insert a newline (or end the line with \\)"),
      ("Esc · Ctrl+C", "Stop the reply or clear the input"),
      ("Ctrl+D", "Exit on an empty prompt"),
    ]),
    ("Edit", @[
      ("Tab · Shift+Tab", "Complete /commands, models, and @files; Shift+Tab cycles permission mode"),
      ("Ctrl+A · Ctrl+E", "Jump to the start or end of the line"),
      ("Alt+B · Alt+F", "Jump by word"),
      ("Ctrl+U · Ctrl+K · Ctrl+W", "Kill line or word into the kill ring"),
      ("Ctrl+Y", "Yank from the kill ring"),
      ("Ctrl+_ · Ctrl+Z", "Undo"),
      ("Ctrl+G", "Open $VISUAL or $EDITOR"),
    ]),
    ("History & Scroll", @[
      ("↑ · ↓ · Ctrl+P · Ctrl+N", "Move lines, autocomplete, or input history"),
      ("Ctrl+R", "Search input history. Repeat for older entries"),
      ("PgUp · PgDn · wheel", "Scroll the transcript"),
      ("Shift+↑ · Shift+↓", "Scroll one line"),
      ("Home · End", "Jump to the oldest line or the live tail"),
    ]),
    ("Input & Output", @[
      ("Ctrl+O", "Expand draft images or the latest transcript details"),
      ("Ctrl+V", "Attach a clipboard PNG to the next prompt"),
      ("Click file link", "Open read-only file preview pane (Esc closes)"),
      ("@<path>", "Mention a workspace file (Tab completes paths)"),
      ("!<cmd> · !!<cmd>", "Run shell command (! adds output to context, !! stays local)"),
    ]),
  ]

proc dotJoin(parts: openArray[string]): string =
  ## Join values in text color with structural `·` separators in the dim color.
  for i, part in parts:
    if i > 0: result.add(styleHint(" · "))
    result.add(styleText(part))

proc styleHelpKey*(key: string): string =
  ## Show command and key names in text color; separators and argument placeholders stay dim.
  var bracketDepth = 0
  let tokens = key.split(' ')
  for i, token in tokens:
    if i > 0: result.add(" ")
    let opens = token.count('[')
    let closes = token.count(']')
    if bracketDepth > 0 or token == "·" or token.startsWith("[") or token.startsWith("<"):
      result.add(styleHint(token))
    else:
      let argAt = token.find('<')
      if argAt > 0:
        result.add(styleText(token[0 ..< argAt]) & styleHint(token[argAt .. ^1]))
      else:
        result.add(styleText(token))
    bracketDepth = max(0, bracketDepth + opens - closes)

proc slashSpecKey(spec: BuiltinSlashSpec): string =
  "/" & spec.name & (if spec.argumentHint.len > 0: " " & spec.argumentHint else: "")

proc findBuiltinSlashSpec*(query: string): Option[BuiltinSlashSpec] =
  let norm = query.strip().toLowerAscii().strip(leading = true, trailing = false, chars = {'/'})
  if norm.len == 0:
    return none(BuiltinSlashSpec)
  for spec in BuiltinSlashSpecs:
    if spec.name == norm or norm in spec.aliases:
      return some(spec)
  none(BuiltinSlashSpec)

proc findHelpGroup*(query: string): Option[SlashCommandGroup] =
  case query.strip().toLowerAscii()
  of "sessions": some(scgSession)
  of "coding", "work": some(scgWork)
  of "models", "auth": some(scgModel)
  of "extensions", "resources": some(scgTools)
  of "system", "view": some(scgSystem)
  else: none(SlashCommandGroup)

proc renderHelpSections(heading: string, sections: openArray[HelpSection], cols: int,
                        footerLines: openArray[string] = @[]): seq[string] =
  ## Render help as aligned key/description rows using theme colors only.
  let width = clamp(cols - 1, 24, 96)
  var keyWidth = 0
  for section in sections:
    for (key, _) in section.rows:
      keyWidth = max(keyWidth, visibleWidth(key))
  keyWidth = min(keyWidth, 28)
  let descIndent = 4 + keyWidth + 2
  let stacked = width - descIndent < 28
  result.add("  " & styleBold(styleText(heading)))
  for section in sections:
    result.add("")
    result.add("  " & styleHint(section.title))
    for (key, desc) in section.rows:
      let keyW = visibleWidth(key)
      if stacked or keyW > keyWidth:
        result.add(wrapAnsiText(styleHelpKey(key), width, firstIndent = "    ", contIndent = "    "))
        let pad = if stacked: "      " else: " ".repeat(descIndent)
        result.add(wrapAnsiText(styleMuted(desc), width, firstIndent = pad, contIndent = pad))
      else:
        let lead = "    " & styleHelpKey(key) & " ".repeat(keyWidth - keyW + 2)
        result.add(wrapAnsiText(styleMuted(desc), width, firstIndent = lead,
          contIndent = " ".repeat(descIndent)))
  if footerLines.len > 0:
    result.add("")
    for line in footerLines:
      result.add(wrapAnsiText(styleMuted(line), width, firstIndent = "  ", contIndent = "  "))
  result.add("")

proc renderHotkeyHelp*(cols = 80): seq[string] =
  renderHelpSections("Editor shortcuts", hotkeySections, cols)

proc renderCommandDetailHelp(spec: BuiltinSlashSpec, cols: int): seq[string] =
  let width = clamp(cols - 1, 24, 96)
  result.add("  " & styleBold(styleHelpKey(slashSpecKey(spec))) &
    styleHint("  ·  " & $spec.group))
  result.add(wrapAnsiText(styleMuted(spec.summary), width, firstIndent = "    ", contIndent = "    "))
  if spec.aliases.len > 0:
    var aliasList: seq[string] = @[]
    for a in spec.aliases:
      aliasList.add("/" & a)
    result.add(wrapAnsiText(styleHint("Aliases: ") & styleText(aliasList.join(", ")),
      width, firstIndent = "    ", contIndent = "    "))
  if spec.details.len > 0:
    result.add("")
    result.add("  " & styleHint("Usage"))
    for detail in spec.details:
      let splitAt = detail.find("  ")
      if splitAt > 0:
        let usagePart = detail[0 ..< splitAt].strip()
        let descPart = detail[splitAt .. ^1].strip()
        let keyW = visibleWidth(usagePart)
        if width - 34 < 24 or keyW > 28:
          result.add(wrapAnsiText(styleHelpKey(usagePart), width, firstIndent = "    ", contIndent = "    "))
          result.add(wrapAnsiText(styleMuted(descPart), width, firstIndent = "      ", contIndent = "      "))
        else:
          let lead = "    " & styleHelpKey(usagePart) & " ".repeat(28 - keyW + 2)
          result.add(wrapAnsiText(styleMuted(descPart), width, firstIndent = lead,
            contIndent = " ".repeat(34)))
      else:
        result.add(wrapAnsiText(styleMuted(detail), width, firstIndent = "    ", contIndent = "    "))
  result.add("")

proc renderHelpOutput*(rt: AgentRuntime = nil, topic = "", cols = 80): seq[string] =
  ## Render unified `/help` overview, group help, or command detail help from `BuiltinSlashSpecs`.
  let q = topic.strip()
  if q.len > 0:
    let lower = q.toLowerAscii()
    if lower in ["shortcuts", "input"]:
      return renderHotkeyHelp(cols)
    let cmdSpec = findBuiltinSlashSpec(lower)
    if cmdSpec.isSome:
      return renderCommandDetailHelp(cmdSpec.get, cols)
    let grpOpt = findHelpGroup(lower)
    if grpOpt.isSome:
      let grp = grpOpt.get
      var rows: seq[(string, string)] = @[]
      var detailLines: seq[string] = @[]
      for spec in BuiltinSlashSpecs:
        if spec.group == grp:
          rows.add((slashSpecKey(spec), spec.summary))
          if spec.details.len > 0:
            detailLines.add("/" & spec.name)
      var footer: seq[string] = @[]
      if detailLines.len > 0:
        footer.add("Details: /help <command> for " & detailLines.join(", ") & ".")
      return renderHelpSections($grp, @[($grp, rows)], cols, footer)
    return @[
      "  " & styleWarning("Unknown help topic '" & q & "'."),
      "  " & styleMuted("Try /help <command> or /help <group> (sessions, coding, models, extensions, system, shortcuts)."),
      ""
    ]

  var sections: seq[HelpSection] = @[]
  for grp in HelpGroupOrder:
    var rows: seq[(string, string)] = @[]
    for spec in BuiltinSlashSpecs:
      if spec.group == grp:
        rows.add((slashSpecKey(spec), spec.summary))
    if rows.len > 0:
      sections.add(($grp, rows))

  if not rt.isNil:
    var extRows: seq[(string, string)] = @[]
    if rt.cfg.settings.enableSkillCommands and rt.skills.len > 0:
      extRows.add(("/skill:<name> [args]", $rt.skills.len & " loaded skill(s) (see /skills)"))
    if rt.promptTemplates.len > 0:
      extRows.add(("/<template> [args]", $rt.promptTemplates.len & " loaded prompt template(s) (see /prompts)"))
    if extRows.len > 0:
      sections.add(("Loaded Extensions", extRows))

  sections.add(("Input & Shortcuts", inputShortcutRows))
  renderHelpSections(
    "Commands",
    sections,
    cols,
    @[
      "Details: /help <command> (e.g. /help agents, /help rewind) or /help <group> (sessions, coding, models, extensions, system, shortcuts).",
      "Shortcuts: /hotkeys shows all editor and navigation bindings."
    ]
  )

when defined(macosx):
  type MachTaskBasicInfo {.importc: "struct mach_task_basic_info", header: "<mach/mach.h>".} = object
    virtual_size: uint64
    resident_size: uint64
    resident_size_max: uint64
  var machTaskSelf {.importc: "mach_task_self_", header: "<mach/mach.h>".}: cuint
  proc machTaskInfo(targetTask: cuint, flavor: cint, taskInfoOut: pointer,
                    taskInfoOutCnt: ptr cuint): cint
    {.importc: "task_info", header: "<mach/mach.h>".}
  const MachTaskBasicInfoFlavor = 20'i32
elif defined(windows):
  type ProcessMemoryCounters {.bycopy.} = object
    cb: uint32
    pageFaultCount: uint32
    peakWorkingSetSize: uint
    workingSetSize: uint
    quotaPeakPagedPoolUsage: uint
    quotaPagedPoolUsage: uint
    quotaPeakNonPagedPoolUsage: uint
    quotaNonPagedPoolUsage: uint
    pagefileUsage: uint
    peakPagefileUsage: uint
  proc getCurrentProcessWin(): pointer {.stdcall, dynlib: "kernel32", importc: "GetCurrentProcess".}
  proc getProcessMemoryInfoWin(hProcess: pointer, ppsmemCounters: ptr ProcessMemoryCounters, cb: uint32): int32
    {.stdcall, dynlib: "psapi", importc: "GetProcessMemoryInfo".}

proc processRssBytes*(): int64 =
  ## Return current resident set size (RSS) of the Niya process in bytes, or 0 if unavailable.
  when defined(macosx):
    var info: MachTaskBasicInfo
    var count = cuint(sizeof(MachTaskBasicInfo) div sizeof(cint))
    if machTaskInfo(machTaskSelf, MachTaskBasicInfoFlavor, addr info, addr count) == 0:
      return int64(info.resident_size)
    0'i64
  elif defined(linux):
    try:
      for line in readFile("/proc/self/status").splitLines():
        if line.startsWith("VmRSS:"):
          let parts = line[6 .. ^1].strip().splitWhitespace()
          if parts.len > 0:
            return parseBiggestInt(parts[0]) * 1024'i64
    except CatchableError:
      discard
    0'i64
  elif defined(windows):
    var pmc: ProcessMemoryCounters
    pmc.cb = uint32(sizeof(ProcessMemoryCounters))
    if getProcessMemoryInfoWin(getCurrentProcessWin(), addr pmc, pmc.cb) != 0:
      return int64(pmc.workingSetSize)
    0'i64
  else:
    0'i64

proc formatMemBytes(bytes: int64): string =
  if bytes <= 0:
    return "n/a"
  if bytes >= 1024'i64 * 1024 * 1024:
    formatFloat(bytes.float / (1024.0 * 1024.0 * 1024.0), ffDecimal, 2) & " GiB"
  elif bytes >= 1024'i64 * 1024:
    formatFloat(bytes.float / (1024.0 * 1024.0), ffDecimal, 1) & " MiB"
  else:
    formatFloat(bytes.float / 1024.0, ffDecimal, 0) & " KiB"

proc formatCompactTokens(n: int): string =
  if n >= 1_000_000:
    formatFloat(n.float / 1_000_000.0, ffDecimal, 2) & "M"
  elif n >= 1_000:
    formatFloat(n.float / 1_000.0, ffDecimal, 1) & "k"
  else:
    $n

proc renderStatusPanel*(rt: AgentRuntime, vp: DockViewport = nil, cols = 80): seq[string] =
  ## Render `/status` with banner-style top and bottom dashed rules (no box borders) for clean display in any font.
  let width = clamp(cols - 1, 24, 76)
  let rule = styleBorder("─".repeat(width))
  proc row(label, value: string): seq[string] =
    if width - 16 >= 24:
      wrapAnsiText(value, width, firstIndent = "    " & styleHint(alignLeft(label, 12)),
        contIndent = " ".repeat(16))
    else:
      @["    " & styleHint(label)] &
        wrapAnsiText(value, width, firstIndent = "      ", contIndent = "      ")

  let snap = rt.statusSnapshot()
  let u = snap.totalUsage
  let (msgs, _, _) = rt.session.buildActiveContext()
  let estTokens = estimateContextTokens(rt.runtimeSystemPrompt(), msgs)
  let keyReady = rt.providerRegistry.resolveProviderApiKey(rt.cfg, rt.currentModel.provider, rt.cliApiKey).isSome
  let gitBranch = if not vp.isNil and vp.gitBranch.len > 0: vp.gitBranch else: detectGitBranch(rt.cfg.cwd)

  var workspaceVal = styleText(rt.cfg.cwd)
  if gitBranch.len > 0:
    workspaceVal.add(styleMuted(" (" & gitBranch & ")"))

  var sessionParts = @[snap.sessionId]
  if snap.sessionName.len > 0:
    sessionParts.add(snap.sessionName)
  sessionParts.add($rt.session.entries.len & " entries")
  if snap.leafId.len > 0:
    sessionParts.add("leaf " & snap.leafId)

  let sessionDirVal =
    if snap.sessionFile.len > 0:
      styleText(parentDir(snap.sessionFile)) & styleMuted("  (" & extractFilename(snap.sessionFile) & ")")
    else:
      styleMuted("(in-memory · not persisted)")

  var modelVal = styleText(snap.model.provider & "/" & snap.model.id) &
    styleHint(" · ") & styleMuted("thinking " & $snap.thinkingLevel)
  if snap.oauthBacked:
    modelVal.add(styleHint(" · ") & styleMuted("OAuth"))
  modelVal.add(if keyReady: styleSuccess(" ✓") else: styleWarning(" (no key)"))

  var ctxParts = @["~" & formatCompactTokens(estTokens) & " / " & formatCompactTokens(snap.model.contextWindow) &
                   " (" & $snap.contextPct & "%)"]
  ctxParts.add($snap.activeMessageCount & " msgs")
  ctxParts.add(if snap.autoCompactionEnabled: "auto-compact on" else: "auto-compact off")
  if not vp.isNil:
    ctxParts.add("transcript " & $vp.transcript.lines.len & "/" & $vp.transcript.maxLines & " lines")

  var tokParts = @[
    "in " & formatCompactTokens(u.inputTokens),
    "out " & formatCompactTokens(u.outputTokens)
  ]
  if u.cacheReadTokens > 0 or u.cacheWriteTokens > 0:
    tokParts.add("cache " & formatCompactTokens(u.cacheReadTokens) & "/" & formatCompactTokens(u.cacheWriteTokens))
  tokParts.add("total " & formatCompactTokens(u.totalTokens))
  tokParts.add("$" & formatFloat(u.costTotal, ffDecimal, 4))

  let rss = processRssBytes()
  var memParts: seq[string] = @[]
  if rss > 0:
    memParts.add("RSS " & formatMemBytes(rss))
  let nimHeap = int64(getOccupiedMem())
  if nimHeap > 0:
    memParts.add("Nim heap " & formatMemBytes(nimHeap))
  if memParts.len == 0:
    memParts.add("n/a")
  let subMgr = rt.getSubagentManager()
  if not subMgr.isNil:
    try:
      let reply = subMgr.manage("list_agents", newJObject(), newAbortFlag())
      if not reply.isError:
        let agents = parseJson(collectText(reply.content)){"agents"}
        if not agents.isNil and agents.kind == JArray and agents.len > 0:
          var running = 0
          var pendingQuestions = 0
          for a in agents.items:
            if a{"status"}.getStr("") == "running":
              inc running
            pendingQuestions += a{"pendingQuestions"}.getInt(0)
          memParts.add($running & "/" & $agents.len & " subagents active")
          if pendingQuestions > 0:
            memParts.add($pendingQuestions & " subagent question(s)")
    except CatchableError:
      discard

  let sbLabel = case rt.security.sandboxKind
    of sbSeatbelt: "seatbelt (" & $rt.security.sandboxMode & ")"
    of sbBubblewrap: "bwrap (" & $rt.security.sandboxMode & ")"
    of sbWindowsJob: "windows-job (" & $rt.security.sandboxMode & ")"
    of sbNone: "off"
  var secParts = @[
    $rt.security.mode,
    (if rt.cfg.projectTrusted: "trusted" else: "untrusted"),
    "sandbox " & sbLabel
  ]
  if snap.planMode:
    secParts.add("Plan Mode")

  var resParts = @[$rt.toolRegistry.activeNames.len & " tools"]
  if rt.mcpManager.servers.len > 0:
    var connected = 0
    for _, srv in rt.mcpManager.servers.pairs:
      if srv.state == mcsConnected: inc connected
    resParts.add($connected & "/" & $rt.mcpManager.servers.len & " MCP")
  if rt.skills.len > 0:
    resParts.add($rt.skills.len & " skills")
  if rt.promptTemplates.len > 0:
    resParts.add($rt.promptTemplates.len & " prompts")
  if not rt.lspManager.isNil and rt.cfg.settings.lsp.enabled:
    resParts.add("LSP on")
  if not rt.goalStore.isNil and rt.goalStore.isArmed():
    resParts.add("Goal armed")

  result.add(rule)
  result.add(row("Version", styleText(NiyaVersion)))
  result.add(row("Workspace", workspaceVal))
  result.add(row("Session", dotJoin(sessionParts)))
  result.add(row("Session Dir", sessionDirVal))
  result.add(row("Model", modelVal))
  result.add(row("Context", dotJoin(ctxParts)))
  result.add(row("Tokens", dotJoin(tokParts)))
  result.add(row("Memory", dotJoin(memParts)))
  result.add(row("Security", dotJoin(secParts)))
  result.add(row("Resources", dotJoin(resParts)))
  result.add(rule)
  result.add("")

proc handleCopyCommand*(rt: AgentRuntime, argStr: string, vp: DockViewport = nil) =
  proc say(s: string) =
    if not vp.isNil: vp.printAboveDock(s) else: stdout.writeLine(s)

  let sub = argStr.strip().toLowerAscii()
  if sub == "diff":
    if rt.lastDiff.len == 0:
      say("  " & styleBrand("No edit diff available to copy yet."))
      return
    let (ok, meth) = copyToClipboard(rt.lastDiff)
    if ok:
      say("  " & styleSuccess("✓ Copied last diff (" & $rt.lastDiff.len & " chars via " & meth & ")"))
    else:
      say("  " & styleError("Clipboard unavailable."))
    return

  if rt.lastAssistantText.len == 0:
    say("  " & styleBrand("No assistant reply available to copy yet."))
    return

  if sub == "code" or (sub.len > 0 and sub.allCharsInSet({'0'..'9'})):
    let blocks = extractCodeBlocks(rt.lastAssistantText)
    if blocks.len == 0:
      say("  " & styleBrand("No fenced code blocks found in the last assistant reply."))
      return
    var targetIdx = blocks.high
    if sub != "code":
      let parsedIdx = (try: parseInt(sub) except ValueError: 1) - 1
      if parsedIdx < 0 or parsedIdx >= blocks.len:
        say("  " & styleWarning("Code block index out of range (1.." & $blocks.len & ")."))
        return
      targetIdx = parsedIdx
    elif blocks.len > 1 and isInteractiveTerminal():
      if not vp.isNil: vp.suspendDock()
      var opts: seq[QuestionOption] = @[]
      for i, cb in blocks.pairs:
        let preview = cb.strip().splitLines()[0]
        opts.add(QuestionOption(
          label: "Block #" & $(i + 1) & " (" & $cb.splitLines().len & " lines)",
          description: (if preview.len > 60: preview[0 ..< utf8BoundaryBefore(preview, 57)] & "..." else: preview)
        ))
      let pick = try:
          promptQuestionWidget(AskQuestionItem(
            id: "copy_code",
            header: "Clipboard",
            question: "Which code block do you want to copy?",
            options: opts,
            multiSelect: false,
            allowOther: false
          ))
        finally:
          if not vp.isNil: vp.resumeDock()
      if pick.cancelled or pick.selected.len == 0:
        return
      for i, opt in opts.pairs:
        if opt.label == pick.selected[0]:
          targetIdx = i
          break

    let (ok, meth) = copyToClipboard(blocks[targetIdx])
    if ok:
      say("  " & styleSuccess("✓ Copied code block #" & $(targetIdx + 1) & " (" & $blocks[targetIdx].len & " chars via " & meth & ")"))
    else:
      say("  " & styleError("Clipboard unavailable."))
    return

  let (ok, meth) = copyToClipboard(rt.lastAssistantText)
  if ok:
    say("  " & styleSuccess("✓ Copied last assistant message (" & $rt.lastAssistantText.len & " chars via " & meth & ")"))
  else:
    say("  " & styleError("Clipboard unavailable."))

proc applyChosenModel(rt: AgentRuntime, m: ModelConfig, thinkOpt = none(ThinkingLevel), saveDefault = false, vp: DockViewport = nil) =
  rt.switchModel(m)
  let targetThink = if thinkOpt.isSome:
    clampThinkingLevel(m, thinkOpt.get)
  else:
    clampThinkingLevel(m, rt.thinkingLevel)
  if targetThink != rt.thinkingLevel:
    rt.switchThinkingLevel(targetThink)

  var savedNote = ""
  if saveDefault:
    if saveDefaultModelInSettings(rt.cfg.agentDir, m.provider, m.id):
      rt.cfg.settings.defaultProvider = m.provider
      rt.cfg.settings.defaultModel = m.id
      savedNote = " [saved as default]"

  let msg = "  " & styleSuccess("✓ Model: ") & styleBold(m.provider & "/" & m.id) &
            styleMuted(" (" & m.name & ", thinking=" & $rt.thinkingLevel & ")") & styleBrand(savedNote)
  if not vp.isNil:
    vp.ed.modelItems = buildModelAutocompleteItems(rt)
    vp.printAboveDock(msg)
  else:
    stdout.writeLine(msg)

proc handleModelSlash(rt: AgentRuntime, arg: string, vp: DockViewport) =
  let pat = arg.strip()
  let lowPat = pat.toLowerAscii()
  if lowPat == "default" or lowPat.startsWith("default "):
    let targetSpec = if pat.len > 7: pat[7 .. ^1].strip() else: ""
    if targetSpec.len == 0:
      applyChosenModel(rt, rt.currentModel, saveDefault = true, vp = vp)
    else:
      let (m, thinkOpt) = rt.providerRegistry.resolveModel(rt.cfg, targetSpec, cliApiKey = rt.cliApiKey)
      applyChosenModel(rt, m, thinkOpt, saveDefault = true, vp = vp)
    return
  if pat.len > 0:
    let (m, thinkOpt) = rt.providerRegistry.resolveModel(rt.cfg, pat, cliApiKey = rt.cliApiKey)
    applyChosenModel(rt, m, thinkOpt, saveDefault = false, vp = vp)
    return

  vp.suspendDock()
  let pick = promptModelSelector(rt)
  vp.resumeDock()
  if not pick.cancelled:
    applyChosenModel(rt, pick.chosenModel, saveDefault = pick.saveAsDefault, vp = vp)

proc reloadRuntimeResources(rt: AgentRuntime, vp: DockViewport) =
  let newCfg = loadRuntimeConfig(rt.cfg.cwd, rt.cfg.agentDir, rt.cfg.projectTrusted, rt.configOverrides)
  rt.cfg = newCfg
  rt.security.mode = newCfg.settings.securityMode
  rt.providerRegistry = newProviderRegistry(newCfg, rt.providerRegistry.transport)
  if not rt.mcpManager.isNil:
    rt.mcpManager.closeAll()
  let discoveredProfiles = discoverSubagentProfiles(newCfg.agentDir, newCfg.cwd, newCfg.projectTrusted)
  rt.subagentProfiles = discoveredProfiles.profiles
  rt.subagentProfileDiagnostics = discoveredProfiles.diagnostics
  let extraTools = if rt.subagentsEnabled: subagentTools(rt.subagentProfiles) else: @[]
  let (newToolReg, newMcp) = configureRuntimeTools(newCfg, rt.toolOverrides, rt.noTools, rt.noMcp, rt.security, extraTools)
  let (newSkills, newTpls, resourceDiags) = discoverRuntimeResources(newCfg, rt.configOverrides)
  if not rt.shellTasks.isNil: newToolReg.enableShellTaskParameters()
  newToolReg.syncInitialToolOrder()
  rt.toolRegistry = newToolReg
  rt.reapplyPlanMode()
  rt.mcpManager = newMcp
  rt.skills = newSkills
  rt.promptTemplates = newTpls
  vp.ed.commands = buildSlashCommandDefs(rt)
  vp.ed.modelItems = buildModelAutocompleteItems(rt)
  vp.followUpKeys = loadFollowUpKeys(newCfg.agentDir)
  vp.ed.invalidateFileCache()
  var lines = @["  " & styleSuccess("✓ Reloaded config: ") &
                $newSkills.len & " skill(s), " & $newTpls.len & " prompt template(s), " &
                $newMcp.servers.len & " MCP server(s)."]
  for d in newCfg.diagnostics & resourceDiags & newMcp.diagnostics & discoveredProfiles.diagnostics:
    lines.add("    " & styleWarning("! " & d))
  vp.printAboveDock(lines)

proc handleAgentsCommand*(rt: AgentRuntime, vp: DockViewport, arg: string,
                          turnActive = false): bool =
  ## Handle `/agents` while idle or from an active turn's input loop.
  let mgr = rt.getSubagentManager()
  if mgr.isNil:
    vp.printAboveDock("  " & styleMuted("No subagents have been started in this session."))
    return true
  let parts = arg.strip().splitWhitespace()
  let action = if parts.len > 0: parts[0].toLowerAscii() else: "list"
  case action
  of "list":
    let reply = mgr.manage("list_agents", newJObject(), newAbortFlag())
    if reply.isError:
      vp.printAboveDock("  " & styleError(collectText(reply.content)))
      return true
    try:
      let agents = parseJson(collectText(reply.content)){"agents"}
      if agents.isNil or agents.kind != JArray or agents.len == 0:
        vp.printAboveDock("  " & styleMuted("No subagents in this session."))
        return true
      vp.printAboveDock("  " & styleBold("Subagents"))
      for job in agents.items:
        let id = job{"id"}.getStr()
        let profile = job{"profile"}.getStr()
        let status = job{"status"}.getStr()
        let background = if job{"background"}.getBool(false): " · background" else: ""
        let tokens = job{"usage", "totalTokens"}.getInt()
        let branch = job{"worktree", "branch"}.getStr()
        let pending = job{"pendingQuestions"}.getInt(0)
        let steers = job{"steersApplied"}.getInt(0)
        var line = id & (if profile.len > 0: " · " & profile else: "") &
          " · " & status & background
        if pending > 0: line.add(" · ?" & $pending)
        if steers > 0: line.add(" · steer×" & $steers)
        if tokens > 0: line.add(" · " & $tokens & " tok")
        if branch.len > 0: line.add(" · " & branch)
        vp.printAboveDock("  " & line)
        if pending > 0:
          let detail = mgr.manage("get_agent", %*{"id": id}, newAbortFlag())
          if not detail.isError:
            try:
              let questions = parseJson(collectText(detail.content)){"questions"}
              if questions != nil and questions.kind == JArray and questions.len > 0:
                let question = questions[questions.len - 1]{"question"}.getStr()
                if question.len > 0:
                  vp.printAboveDock("    " & styleMuted("? " &
                    truncateVisible(oneLine(question), min(80, max(16, vp.drawnSize.cols div 2)))))
            except CatchableError:
              discard
    except CatchableError as e:
      vp.printAboveDock("  " & styleError(e.msg))
  of "send":
    if parts.len < 3:
      vp.printAboveDock("  " & styleBrand("Usage: /agents send <id> <task>"))
    else:
      let reply = mgr.sendFollowup(parts[1], parts[2 .. ^1].join(" "))
      if reply.isError:
        vp.printAboveDock("  " & styleError(collectText(reply.content)))
      else:
        vp.printAboveDock("  " & styleSuccess("✓ Follow-up queued for `" & parts[1] & "`."))
  of "steer":
    if parts.len < 3:
      vp.printAboveDock("  " & styleBrand("Usage: /agents steer <id> <task>"))
    else:
      let reply = mgr.manage("send_agent",
        %*{"to": parts[1], "task": parts[2 .. ^1].join(" "), "mode": "steer"},
        newAbortFlag())
      if reply.isError:
        vp.printAboveDock("  " & styleError(collectText(reply.content)))
      else:
        vp.printAboveDock("  " & styleSuccess("✓ Steering delivered to `" & parts[1] & "`."))
  of "answer":
    if parts.len < 3:
      vp.printAboveDock("  " & styleBrand("Usage: /agents answer <id> <text>"))
    else:
      let reply = mgr.manage("answer_agent",
        %*{"to": parts[1], "text": parts[2 .. ^1].join(" ")}, newAbortFlag())
      if reply.isError:
        vp.printAboveDock("  " & styleError(collectText(reply.content)))
      else:
        vp.printAboveDock("  " & styleSuccess("✓ Answer sent to `" & parts[1] & "`."))
  of "stop", "cancel":
    if parts.len < 2:
      vp.printAboveDock("  " & styleBrand("Usage: /agents stop <id>"))
    else:
      let reply = mgr.manage("cancel_agent", %*{"id": parts[1]}, newAbortFlag())
      vp.printAboveDock("  " & (if reply.isError: styleError(collectText(reply.content))
                               else: styleSuccess("✓ `" & parts[1] & "` cancelled.")))
  of "merge", "discard":
    if turnActive:
      vp.printAboveDock("  " & styleError(
        "Wait for the current turn to finish before running /agents " & action & "."))
    elif rt.planMode:
      vp.printAboveDock("  " & styleError(
        "/agents " & action & " is unavailable in read-only Plan Mode."))
    elif parts.len < 2:
      vp.printAboveDock("  " & styleBrand("Usage: /agents " & action & " <id>"))
    else:
      let reply = if action == "merge":
          mgr.mergeAgentWorktree(parts[1])
        else:
          mgr.discardAgentWorktree(parts[1])
      if reply.isError:
        vp.printAboveDock("  " & styleError(collectText(reply.content)))
      else:
        let verb = if action == "merge": "Merged" else: "Discarded"
        vp.printAboveDock("  " & styleSuccess("✓ " & verb & " worktree for `" & parts[1] & "`."))
        let warning = try:
            parseJson(collectText(reply.content)){"error"}.getStr()
          except CatchableError:
            ""
        if warning.len > 0:
          vp.printAboveDock("  " & styleWarning(warning))
  of "report", "log":
    if parts.len < 2:
      vp.printAboveDock("  " & styleBrand("Usage: /agents report <id>"))
    else:
      let reply = mgr.manage("get_agent", %*{"id": parts[1]}, newAbortFlag())
      if reply.isError:
        vp.printAboveDock("  " & styleError(collectText(reply.content)))
      else:
        try:
          let job = parseJson(collectText(reply.content))
          let questions = job{"questions"}
          if questions != nil and questions.kind == JArray:
            for item in questions.items:
              vp.printAboveDock("  " & styleBold("Question " & $item{"id"}.getInt()) &
                " " & oneLine(item{"question"}.getStr()))
          let output = job{"output"}.getStr()
          let error = job{"error"}.getStr()
          if output.len > 0:
            for line in output.splitLines():
              vp.printAboveDock("  " & line)
          if error.len > 0:
            vp.printAboveDock("  " & styleError(error))
          if output.len == 0 and error.len == 0 and
              (questions.isNil or questions.kind != JArray or questions.len == 0):
            vp.printAboveDock("  " & styleMuted("No report yet."))
        except CatchableError as e:
          vp.printAboveDock("  " & styleError(e.msg))
  else:
    vp.printAboveDock("  " & styleBrand(
      "Usage: /agents [list|send <id> <task>|steer <id> <task>|answer <id> <text>|stop <id>|merge <id>|discard <id>|report <id>]"))
  true

proc runAgentTurnDocked(vp: DockViewport, prompt: string, explicitFiles: openArray[string] = [],
                        extraImages: openArray[ContentBlock] = [],
                        literalPrompt = false): ProgramStatus =
  ## Run an agent prompt on a background worker thread while the main thread drives
  ## live keyboard/mouse input, rendering, status animation, and modal dialogs.
  let rt = vp.rt
  let runAbort = newAbortFlag()
  sigintAbortRequested.store(false, moRelease)
  activeTurnRunning.store(true, moRelease)
  defer:
    activeTurnRunning.store(false, moRelease)
    sigintAbortRequested.store(false, moRelease)
    vp.setWorkingStatus()
    vp.activeTailLines.setLen(0)
  vp.workingStarted = getMonoTime()

  let interactive = isInteractiveTerminal()
  let origAsk = rt.askQuestion
  let origSecPrompt = rt.security.prompt
  let inputPermission: PermissionPromptCallback =
    if origSecPrompt.isNil: PermissionPromptCallback(interactiveSecurityPrompt) else: origSecPrompt
  let eventPrinter = makeInteractiveEventPrinter(rt.cfg.settings.hideThinkingBlock, vp)
  let runner = startTurn(
    rt,
    prompt,
    explicitFiles = explicitFiles,
    extraImages = extraImages,
    literalPrompt = literalPrompt,
    abort = runAbort,
    bridgeAsk = interactive,
    bridgePermission = interactive
  )

  defer:
    if not runner.isFinished():
      runAbort.aborted = true
    discard runner.waitAndClose()

  proc handleModal(req: TurnInteraction) =
    if req.isNil:
      return
    vp.suspendDock()
    exitRawTerminalMode()
    defer:
      enterRawTerminalMode()
      vp.resumeDock()
    case req.kind
    of tikAskQuestion:
      let ans = if origAsk.isNil: promptAskQuestionsInteractive(req.questions)
        else: origAsk(req.questions)
      runner.replyAsk(req, ans)
    of tikPermission:
      let dec = if origSecPrompt.isNil: interactiveSecurityPrompt(req.action, req.target, req.reason)
        else: origSecPrompt(req.action, req.target, req.reason)
      runner.replyPermission(req, dec)

  while true:
    for ev in runner.drainEvents():
      eventPrinter(ev)

    let modal = runner.takeInteraction()
    if not modal.isNil:
      handleModal(modal)

    if sigintAbortRequested.load(moAcquire) or sigintExitRequested.load(moAcquire):
      runAbort.aborted = true

    if runner.isFinished():
      for ev in runner.drainEvents():
        eventPrinter(ev)
      break

    let waitMs = if vp.isDockedActive() and vp.paintPending:
      max(1, min(16, (vp.nextPaint - getMonoTime()).inMilliseconds.int + 1)) else: 16
    var kevOpt = vp.pollDockKey(waitMs)
    while kevOpt.isSome:
      let kev = kevOpt.get
      if kev.kind == kkEof:
        runAbort.aborted = true
        break
      if not vp.ed.searchingHistory() and ((kev.kind == kkEscape and vp.ed.acKind == ackNone and
          vp.attachmentIndex < 0 and not vp.previewOpen()) or
          (kev.kind == kkCtrlC and vp.ed.currentText().len == 0)):
        runAbort.aborted = true
        vp.setWorkingStatus("Interrupting")
      elif kev.kind == kkAltM:
        let promoted = rt.promoteFollowUpToSteering()
        if promoted.isSome:
          vp.printAboveDock("  " & styleBrand("▸ Promoted queued prompt to immediate steer: ") &
            styleMuted(truncateVisible(oneLine(promoted.get), 60)))
        else:
          vp.printAboveDock("  " & styleMuted("No queued follow-up prompts to promote."))
      else:
        let followUp = kev.kind in vp.followUpKeys
        let inputKey = if followUp: KeyEvent(kind: kkEnter) else: kev
        # The worker's permission bridge blocks until this input loop answers it.
        # Draft input already runs on this thread, so use the original prompt.
        let outOpt = vp.handleDockKey(inputKey, inputPermission)
        if outOpt.isSome and outOpt.get.kind == eokSubmit:
          let text = outOpt.get.text
          let trimmed = text.strip()
          let lowerTrimmed = trimmed.toLowerAscii()
          let spIdx = trimmed.find({' ', '\t', '\n'})
          let busyCmd = (if spIdx < 0: lowerTrimmed else: lowerTrimmed[0 ..< spIdx])
          let busyArg = if spIdx < 0: "" else: trimmed[spIdx + 1 .. ^1].strip()
          if busyCmd == "/agents":
            discard handleAgentsCommand(rt, vp, busyArg, turnActive = true)
          elif busyCmd == "/mode":
            if busyArg.len == 0 or busyArg.toLowerAscii() == "status":
              let snap = rt.statusSnapshot()
              vp.printAboveDock("  " & styleBrand("Permission mode: ") & styleBold($snap.securityMode))
            else:
              let res = opSetSecurityMode(rt, busyArg)
              if res.ok: vp.printAboveDock("  " & styleSuccess("✓ Permission mode: ") & styleBold($res.value))
              else: vp.printAboveDock("  " & styleError(res.error))
          elif busyCmd == "/status":
            let (curCols, _) = terminalSize()
            vp.printAboveDock(renderStatusPanel(rt, vp, curCols))
          elif busyCmd in ["/usage", "/cost"]:
            let snap = rt.statusSnapshot()
            let u = snap.totalUsage
            vp.printAboveDock("  " & styleBrand("Usage: ") & "in=" & $u.inputTokens &
              " out=" & $u.outputTokens & " cacheRead=" & $u.cacheReadTokens &
              " total=" & $u.totalTokens & " ($" & formatFloat(u.costTotal, ffDecimal, 4) & ")")
          elif busyCmd == "/goal":
            let lowGoalArg = busyArg.toLowerAscii()
            if lowGoalArg in ["stop", "cancel", "pause", "resume"]:
              let act = if lowGoalArg == "stop": "cancel" else: lowGoalArg
              let res = opUpdateGoal(rt, act)
              if res.ok: vp.printAboveDock("  " & styleSuccess("✓ Goal " & act & " requested."))
              else: vp.printAboveDock("  " & styleWarning(res.error))
            else:
              if rt.goalStore.isNil or not rt.goalStore.hasGoal():
                vp.printAboveDock("  " & styleMuted("No active goal."))
              else:
                let gs = rt.goalStore.state
                vp.printAboveDock("  " & styleBold("Goal") & " · " & $gs.status &
                  " (cycle " & $gs.cyclesDone & "/" & $(if gs.maxCycles > 0: gs.maxCycles else: GoalDefaultMaxCycles) & "): " & gs.goal)
          elif busyCmd in ["/help", "/?"]:
            let (curCols, _) = terminalSize()
            vp.printAboveDock(renderHelpOutput(rt, busyArg, curCols))
          elif busyCmd == "/expand":
            let m = busyArg.toLowerAscii()
            if m == "all": discard vp.transcript.toggleAllCollapsibleBlocks(true)
            elif m in ["collapse", "hide", "none"]: discard vp.transcript.toggleAllCollapsibleBlocks(false)
            else: discard vp.transcript.toggleCollapsibleBlock()
          elif busyCmd == "/copy":
            handleCopyCommand(rt, busyArg, vp)
          elif shellPrefixLen(text) > 0:
            vp.queuedShellCommands.add(text)
          elif trimmed.len > 0 or vp.draftImages.len > 0:
            let queued = QueuedPrompt(text: text, images: vp.takeDraftImages())
            if followUp: rt.enqueueFollowUp(queued)
            else: rt.enqueueSteering(queued)
      vp.redrawDock()
      kevOpt = vp.pollDockKey(0)

    vp.refreshWorkingPaint()
    vp.flushPaint()

  vp.ed.invalidateFileCache()
  let (reply, error) = runner.waitAndClose()
  if error.len == 0 and reply.role == mrAssistant:
    completedProgramStatus(reply.stopReason)
  elif runAbort.aborted:
    psIdle
  else:
    psError

proc pollKeysDuringCommand(vp: DockViewport, deferredText: var string): bool =
  ## Keep the editor and Esc alive while a slow slash command is on the main
  ## thread. A submitted prompt is held aside and run after the command.
  while true:
    let kevOpt = vp.pollDockKey(0)
    if kevOpt.isNone:
      break
    let kev = kevOpt.get
    if kev.kind == kkEof:
      return true
    if (kev.kind == kkEscape and vp.ed.acKind == ackNone and vp.attachmentIndex < 0 and
        not vp.previewOpen()) or
        (kev.kind == kkCtrlC and vp.ed.currentText().len == 0):
      result = true
    else:
      let outcome = vp.handleDockKey(kev)
      if outcome.isSome and outcome.get.kind == eokSubmit and
          outcome.get.text.strip().len > 0:
        deferredText = outcome.get.text
    vp.redrawDock()

template withBlockedStatus(reporter: HerdrReporter, status: ProgramStatusReporter,
                           waiting: ProgramStatus, body: untyped): untyped =
  block:
    let previousHerdr = if reporter.isNil: hsUnreported else: reporter.state
    let previousStatus = status.state
    reporter.report(hsBlocked)
    status.report(waiting)
    defer:
      status.report(previousStatus)
      reporter.report(previousHerdr)
    body

proc wrapInteractiveAsk(reporter: HerdrReporter, status: ProgramStatusReporter,
                        ask: AskQuestionCallback): AskQuestionCallback =
  proc(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
    withBlockedStatus(reporter, status, psWaitQuestion):
      ask(questions)

proc wrapInteractivePermission(reporter: HerdrReporter, status: ProgramStatusReporter,
                               permission: PermissionPromptCallback): PermissionPromptCallback =
  proc(action: PermissionAction, target, reason: string): PermissionDecision =
    withBlockedStatus(reporter, status, psWaitPermission):
      permission(action, target, reason)

proc runInteractiveRepl*(rt: AgentRuntime, initialPrompt = "", initialFiles: seq[string] = @[],
                         noAltScreen = false): int =
  ## Run the interactive editor in a fixed viewport or the terminal's regular scrollback.
  installCtrlCHandler()
  let createdShellTasks = rt.shellTasks.isNil
  if createdShellTasks:
    rt.shellTasks = newShellTaskManager(shellTaskStoreDir(rt.cfg.agentDir, rt.cfg.cwd))
  if not rt.noTools and not rt.toolRegistry.isNil:
    rt.toolRegistry.enableShellTaskParameters()
  defer:
    if createdShellTasks and not rt.shellTasks.isNil:
      rt.shellTasks.close()
      rt.shellTasks = nil
  let reporter = newHerdrReporter()
  let programStatus = newProgramStatusReporter()
  let ask = rt.askQuestion
  let permission = rt.security.prompt
  defer:
    if programStatus.state in {psWorking, psWaitPermission, psWaitQuestion, psWaitAuth}:
      programStatus.report(psIdle)
    rt.askQuestion = ask
    rt.security.prompt = permission
    reporter.close()

  let keyReady = rt.providerRegistry.resolveProviderApiKey(rt.cfg, rt.currentModel.provider, rt.cliApiKey).isSome

  let (bannerCols, _) = terminalSize()
  let bannerWidth = clamp(bannerCols - 1, 16, 76)
  let bannerRule = styleBorder("─".repeat(bannerWidth))
  proc bannerRow(label, value: string): seq[string] =
    ## Keep values aligned in their own column; stack them under the label when too narrow.
    if bannerWidth - 15 >= 24:
      wrapAnsiText(value, bannerWidth, firstIndent = "    " & styleHint(alignLeft(label, 11)),
        contIndent = " ".repeat(15))
    else:
      @["    " & styleHint(label)] &
        wrapAnsiText(value, bannerWidth, firstIndent = "      ", contIndent = "      ")
  var resources = @[$rt.toolRegistry.activeNames.len & " tools"]
  if rt.skills.len > 0:
    resources.add($rt.skills.len & " skills")
  if rt.promptTemplates.len > 0:
    resources.add($rt.promptTemplates.len & " prompts")
  if rt.mcpManager.servers.len > 0:
    resources.add($rt.mcpManager.servers.len & " MCP")
  if rt.cfg.contextFiles.len > 0:
    resources.add($rt.cfg.contextFiles.len & " AGENTS.md")
  let modelText = styleText(rt.currentModel.provider & "/" & rt.currentModel.id & " (" & rt.currentModel.name & ")") &
                   (if keyReady: styleSuccess(" ✓")
                    else: styleWarning(" (no key — run /login " & rt.currentModel.provider & ")"))

  var banner: seq[string] = @[]
  banner.add(bannerRule)
  const bannerSlogan = "Native intelligence, built with Nim."
  let bannerTitle = styleBold(styleBrand(NiyaMark & " niya")) & styleText(" · v" & NiyaVersion)
  if 2 + visibleWidth(bannerTitle) + 5 + bannerSlogan.len <= bannerWidth:
    banner.add("  " & bannerTitle & styleText("  —  " & bannerSlogan))
  else:
    banner.add("  " & bannerTitle)
    banner.add(wrapAnsiText(styleText(bannerSlogan), bannerWidth, firstIndent = "    ", contIndent = "    "))
  banner.add(wrapAnsiText(styleMuted("Use /login to configure a provider · /help for commands."),
                   bannerWidth, firstIndent = "    ", contIndent = "    "))
  banner.add("")
  banner.add(bannerRow("Model", modelText))
  banner.add(bannerRow("Resources", dotJoin(resources)))
  banner.add(bannerRow("Shortcuts", dotJoin(["/model", "/help", "Tab complete", "Ctrl+J newline", "Esc stop"])))
  banner.add(bannerRule)
  banner.add("")
  for d in rt.cfg.diagnostics & rt.mcpManager.diagnostics:
    banner.add(wrapAnsiText(styleWarning("! " & d), bannerWidth, firstIndent = "  ", contIndent = "    "))

  let ed = newInputEditor(
    workspaceRoot = rt.cfg.cwd,
    historyFile = rt.cfg.agentDir / "niya_history.jsonl",
    commands = buildSlashCommandDefs(rt),
    modelItems = buildModelAutocompleteItems(rt)
  )
  let vp = newDockViewport(rt, ed, noAltScreen)
  vp.programStatus = programStatus
  if not reporter.isNil or not programStatus.isNil:
    # Docked turns invoke these callbacks on the terminal thread through TurnRunner.
    if not ask.isNil or vp.fullScreen:
      var promptAsk = ask
      if promptAsk.isNil:
        promptAsk = promptAskQuestionsInteractive
      rt.askQuestion = wrapInteractiveAsk(reporter, programStatus, promptAsk)
    if not permission.isNil or vp.fullScreen:
      var promptPermission = permission
      if promptPermission.isNil:
        promptPermission = interactiveSecurityPrompt
      rt.security.prompt = wrapInteractivePermission(reporter, programStatus, promptPermission)
  if vp.fullScreen:
    enterFullScreen()
    enterRawTerminalMode()
  defer:
    if vp.fullScreen:
      vp.suspendDock()
      exitFullScreen()
      exitRawTerminalMode()

  proc tryRunShell(input: string): bool =
    let trimmed = input.strip()
    let prefix = shellPrefixLen(trimmed)
    if prefix == 0: return false
    let command = trimmed[prefix .. ^1].strip()
    if command.len == 0:
      vp.redrawDock()
      return true

    reporter.report(hsWorking)
    programStatus.report(psWorking)
    var shellStatus = psError
    let runAbort = newAbortFlag()
    sigintAbortRequested.store(false, moRelease)
    activeTurnRunning.store(true, moRelease)
    defer:
      runAbort.onIdle = nil
      activeTurnRunning.store(false, moRelease)
      sigintAbortRequested.store(false, moRelease)
      vp.setWorkingStatus()
      vp.activeTailLines.setLen(0)
      vp.redrawDock()
      if not programStatus.isNil:
        vp.flushPaint(immediate = true)
      programStatus.report(shellStatus)
      reporter.report(hsIdle)
    runAbort.onIdle = proc(): bool =
      var shouldAbort = sigintAbortRequested.load(moAcquire) or sigintExitRequested.load(moAcquire)
      if vp.fullScreen:
        for _ in 0 ..< 16:
          let key = vp.pollDockKey(0)
          if key.isNone: break
          if key.get.kind in {kkEscape, kkCtrlC, kkEof}:
            if key.get.kind == kkEscape and vp.previewOpen():
              discard vp.handleDockKey(key.get)
              vp.redrawDock()
            else:
              shouldAbort = true
              break
          elif key.get.kind notin {kkEnter, kkAltEnter}:
            discard vp.handleDockKey(key.get)
            vp.redrawDock()
        vp.refreshWorkingPaint()
      shouldAbort

    let commandLines = stripAnsi(command).split('\n')
    var header = @["  " & styleTool("$ " & commandLines[0])]
    for i in 1 ..< commandLines.len:
      header.add("    " & commandLines[i])
    vp.workingStarted = getMonoTime()
    vp.setWorkingStatus("Running shell", commandLines[0])
    let shellSegment = if vp.fullScreen: vp.transcript.prunedSegments + vp.transcript.beginSegment(segNotice, "$ " & commandLines[0])
      else: -1
    vp.redrawDock(header)

    var pendingLine = ""
    proc shellOutputLine(line: string): string =
      let content = line.strip(leading = false, chars = {'\r'})
      "  " & (if vp.fullScreen: content else: fitScreenRow(stripAnsi(content), high(int)))

    proc streamShellOutput(chunk: string) =
      let parts = chunk.split('\n')
      pendingLine.add(parts[0])
      var committed: seq[string]
      if parts.len > 1:
        committed.add(shellOutputLine(pendingLine))
        for line in parts[1 ..< parts.high]:
          committed.add(shellOutputLine(line))
        pendingLine = parts[^1]
      if vp.fullScreen:
        vp.activeTailLines.setLen(0)
        if pendingLine.len > 0:
          let preview = utf8BoundaryBefore(pendingLine, min(pendingLine.len, 4096))
          vp.activeTailLines.add(shellOutputLine(pendingLine[0 ..< preview]))
      vp.redrawDock(committed)

    let res = try:
      runInteractiveUserShell(command, rt.cfg.cwd, rt.cfg.settings, rt.security, runAbort,
        onOutput = streamShellOutput)
    except CatchableError as e:
      vp.printAboveDock("  " & styleError(e.msg))
      return true

    vp.activeTailLines.setLen(0)
    var lines: seq[string]
    if pendingLine.len > 0:
      lines.add(shellOutputLine(pendingLine))
    if res.aborted:
      lines.add("  " & styleWarning("[cancelled]"))
    elif res.exitCode != 0:
      lines.add("  " & styleError("[exit code " & $res.exitCode & "]"))
    lines.add("")
    if prefix == 1:
      let trunc = truncateHead(res.output.replace("\r\n", "\n"))
      let shellText = "<user_shell command=\"" & command & "\" exit_code=\"" & $res.exitCode & "\">\n" &
        redactToolText(trunc.content, rt.cfg.settings.safety) & "\n</user_shell>"
      let entryId = rt.session.appendMessage(newUserMessage(
        if rt.cfg.settings.safety.taintData: taintUntrusted("shell:user", shellText)
        else: shellText
      ))
      if shellSegment >= 0:
        let idx = shellSegment - vp.transcript.prunedSegments
        if idx >= 0 and idx < vp.transcript.segments.len:
          vp.transcript.segments[idx].entryId = entryId
    vp.redrawDock(lines)
    ed.invalidateFileCache()
    shellStatus = if res.aborted: psIdle elif res.exitCode == 0: psDone else: psError
    true

  proc runTurn(prompt: string, explicitFiles: seq[string] = @[], literalPrompt = false,
               consumeDraftImages = true) =
    reporter.report(hsWorking)
    defer: reporter.report(hsIdle)
    let turnImages = if consumeDraftImages: vp.takeDraftImages() else: @[]
    let usageBefore = rt.session.totalUsage
    let startedAt = getMonoTime()
    block:
      programStatus.report(psWorking)
      var finalStatus = psError
      defer:
        if not programStatus.isNil:
          vp.flushPaint(immediate = true)
        programStatus.report(finalStatus)
      if vp.fullScreen:
        finalStatus = runAgentTurnDocked(vp, prompt, explicitFiles, turnImages,
          literalPrompt = literalPrompt)
      else:
        let runAbort = newAbortFlag()
        sigintAbortRequested.store(false, moRelease)
        activeTurnRunning.store(true, moRelease)
        runAbort.onIdle = proc(): bool =
          sigintAbortRequested.load(moAcquire) or sigintExitRequested.load(moAcquire)
        defer:
          runAbort.onIdle = nil
          activeTurnRunning.store(false, moRelease)
          sigintAbortRequested.store(false, moRelease)
        let reply = rt.runPrompt(prompt, explicitFiles,
          onEvent = makeInteractiveEventPrinter(rt.cfg.settings.hideThinkingBlock), abort = runAbort,
          extraImages = turnImages, literalPrompt = literalPrompt)
        finalStatus = completedProgramStatus(reply.stopReason)
    while vp.queuedShellCommands.len > 0:
      let command = move(vp.queuedShellCommands[0])
      vp.queuedShellCommands.delete(0)
      discard tryRunShell(command)
    let receipt = formatUsageReceipt(usageDelta(rt.session.totalUsage, usageBefore),
      (getMonoTime() - startedAt).inMilliseconds)
    if receipt.len > 0:
      vp.printAboveDock(styleMuted(receipt))

  proc runDeferredInput(text: string, cols: int) =
    ## Input submitted while a slow command owned the main thread. Slash and
    ## shell commands go back to the editor so their dispatch rules still run.
    if text.startsWith("/") or text.startsWith("!"):
      vp.ed.setText(text)
      vp.printAboveDock("  " & styleMuted("Input restored; press Enter to run it."))
      vp.redrawDock()
    else:
      vp.beginUserTurn(text, cols)
      runTurn(text)

  vp.restoreTranscript(banner)
  programStatus.report(psIdle)
  if initialPrompt.strip().len > 0 or initialFiles.len > 0:
    let (cols, _) = terminalSize()
    if initialPrompt.strip().len > 0:
      vp.beginUserTurn(initialPrompt, cols)
    else:
      vp.redrawDock()
    runTurn(initialPrompt, initialFiles)
  else:
    reporter.report(hsIdle)

  proc suspendEditor() =
    vp.suspendDock()
    if vp.fullScreen: exitRawTerminalMode()

  proc resumeEditor() =
    if vp.fullScreen: enterRawTerminalMode()
    vp.resumeDock()

  proc shellTaskPermission(action: PermissionAction, target, reason: string): PermissionDecision =
    suspendEditor()
    defer: resumeEditor()
    if rt.security.prompt.isNil: interactiveSecurityPrompt(action, target, reason)
    else: rt.security.prompt(action, target, reason)

  proc readDockedInput(): EditorOutcome =
    while true:
      if sigintExitRequested.load(moAcquire):
        return EditorOutcome(kind: eokEof)
      vp.flushPaint()
      let waitMs = if vp.isDockedActive() and vp.paintPending:
        max(1, (vp.nextPaint - getMonoTime()).inMilliseconds + 1).int else: 100
      let event = vp.pollDockKey(waitMs)
      if event.isNone:
        if sigintExitRequested.load(moAcquire):
          return EditorOutcome(kind: eokEof)
        vp.refreshWorkingPaint()
        continue
      let ev = event.get
      if vp.shellTasksOpen and ev.kind != kkEof:
        vp.handleShellTaskKey(ev)
        vp.redrawDock()
        continue
      if ev.kind == kkCtrlG and not ed.searchingHistory():
        suspendEditor()
        if vp.fullScreen: exitFullScreen()
        try: discard ed.handleKeyEvent(ev, allowExternalEditor = true)
        finally:
          if vp.fullScreen: enterFullScreen()
          resumeEditor()
        continue
      let outcome = vp.handleDockKey(ev)
      if outcome.isSome: return outcome.get
      sigintCount.store(0, moRelease)
      vp.redrawDock()

  while true:
    if sigintExitRequested.load(moAcquire):
      vp.suspendDock()
      programStatus.report(psIdle)
      return 130
    let outcome = if vp.fullScreen: readDockedInput()
      else: ed.readPromptInteractive(buildEditorStatus(rt, vp.gitBranch, pendingImageCount = vp.draftImages.len))
    if sigintExitRequested.load(moAcquire):
      vp.suspendDock()
      programStatus.report(psIdle)
      return 130
    case outcome.kind
    of eokEof:
      vp.suspendDock()
      break
    of eokCancel:
      let count = sigintCount.fetchAdd(1, moAcquireRelease) + 1
      if count >= 2:
        vp.suspendDock()
        programStatus.report(psIdle)
        return 130
      vp.printAboveDock(styleMuted("  (Press Ctrl+C again or Ctrl+D to exit)"))
      continue
    of eokSubmit:
      sigintCount.store(0, moRelease)

    let rawInput = outcome.text
    let trimmed = rawInput.strip()
    if trimmed.len == 0 and vp.draftImages.len == 0:
      vp.redrawDock()
      continue

    let (cols, _) = terminalSize()

    if tryRunShell(trimmed): continue

    # 2. Slash commands (except `/skill:<name>` and matching `/<prompt-template>`, which run as agent prompts)
    if trimmed.startsWith("/") and not trimmed.startsWith("/skill:"):
      if expandPromptTemplateCommand(trimmed, rt.promptTemplates).isSome:
        if vp.fullScreen: vp.beginUserTurn(outcome.displayText, cols)
        runTurn(rawInput)
        continue

      let spIdx = trimmed.find({' ', '\t', '\n'})
      let cmd = (if spIdx < 0: trimmed else: trimmed[0 ..< spIdx]).toLowerAscii()
      let arg = if spIdx < 0: "" else: trimmed[spIdx + 1 .. ^1].strip()

      case cmd
      of "/quit", "/exit", "/q":
        vp.suspendDock()
        break
      of "/help", "/?":
        vp.printAboveDock(renderHelpOutput(rt, arg, cols))
      of "/hotkeys", "/keys":
        vp.printAboveDock(renderHotkeyHelp(cols))
      of "/copy":
        handleCopyCommand(rt, arg, vp)
      of "/changes":
        handleWorkspaceDiff(vp)
      of "/diff":
        if arg.len > 0:
          vp.printAboveDock("  " & styleBrand("Usage: /diff"))
        elif vp.fullScreen:
          let diffAbort = newAbortFlag()
          var deferredDiff = ""
          vp.setWorkingStatus("Reading diff")
          vp.redrawDock()
          vp.flushPaint(immediate = true)
          handleWorkspaceDiff(vp, diffAbort, proc(): bool =
            result = pollKeysDuringCommand(vp, deferredDiff)
            vp.refreshWorkingPaint())
          vp.setWorkingStatus()
          if diffAbort.aborted:
            vp.redrawDock()
          elif deferredDiff.strip().len > 0:
            runDeferredInput(deferredDiff, cols)
          else:
            vp.redrawDock()
        else:
          handleWorkspaceDiff(vp)
      of "/plan":
        let lowArg = arg.toLowerAscii()
        if lowArg.len == 0:
          if rt.planMode:
            rt.exitPlanMode()
            vp.printAboveDock("  " & styleSuccess("✓ Exited Plan Mode (write tools restored)."))
          else:
            rt.enterPlanMode()
            vp.printAboveDock("  " & styleBrand("✓ Entered read-only Plan Mode. ") &
              styleMuted("Explore & draft a plan, then run `/plan approve` or `/plan off`."))
          vp.redrawDock()
        elif lowArg in ["off", "exit", "cancel"]:
          rt.exitPlanMode()
          vp.printAboveDock("  " & styleSuccess("✓ Exited Plan Mode (write tools restored)."))
          vp.redrawDock()
        elif lowArg == "show":
          let planText = if rt.lastPlanText.strip().len > 0: rt.lastPlanText.strip()
            elif not rt.planStore.isNil: rt.planStore.currentPlanText()
            else: ""
          if planText.len == 0:
            vp.printAboveDock("  " & styleMuted("No drafted or approved plan saved for this session."))
          else:
            let label = if rt.lastPlanText.strip().len > 0:
                "Draft plan (v" & $rt.planDraftVersion & ")"
              else:
                "Approved plan (v" & $(if not rt.planStore.isNil: rt.planStore.state.approvedVersion else: 1) & ")"
            vp.printAboveDock("  " & styleBrand(label))
            for line in renderMarkdownText(planText, max(40, cols - 4), rt.cfg.cwd).split('\n'):
              vp.printAboveDock("  " & line)
        elif lowArg == "handoff" or lowArg.startsWith("handoff "):
          let notes = if arg.len > 7: arg[7 .. ^1].strip() else: ""
          let handoffRes = opHandoffPlan(rt, notes)
          if not handoffRes.ok:
            vp.printAboveDock("  " & styleWarning(handoffRes.error))
          else:
            vp.restoreTranscript()
            vp.redrawDock()
            vp.printAboveDock("  " & styleSuccess("✓ Handed off plan into fresh session ") &
              styleBold(handoffRes.value.sessionId))
            if vp.fullScreen: vp.beginUserTurn("/plan handoff", cols)
            runTurn(handoffRes.value.handoffPrompt, literalPrompt = true, consumeDraftImages = false)
        elif lowArg == "approve":
          let wasPlanMode = rt.planMode
          let (planText, planVersion) = rt.approvePlanDraft()
          vp.redrawDock()
          if not wasPlanMode or planText.len == 0 or planVersion == 0:
            vp.printAboveDock("  " & styleWarning("No drafted plan found; write tools are now restored."))
          else:
            if vp.fullScreen: vp.beginUserTurn("/plan approve", cols)
            runTurn(planExecutionPrompt(planText), literalPrompt = true, consumeDraftImages = false)
        else:
          rt.enterPlanMode()
          vp.redrawDock()
          if vp.fullScreen: vp.beginUserTurn("/plan " & arg, cols)
          runTurn("Create a concise, structured implementation plan for the following task (read-only exploration only):\n\n" & arg,
            consumeDraftImages = false)
          let planText = rt.lastPlanText.strip()
          if planText.len > 0 and rt.planDraftVersion > 0 and isInteractiveTerminal():
            suspendEditor()
            let choice = try:
              promptQuestionWidget(AskQuestionItem(
                id: "plan_handoff",
                header: "Plan Approval",
                question: "How would you like to proceed with this plan?",
                options: @[
                  QuestionOption(label: "Approve & Execute", description: "Exit read-only Plan Mode and implement in this session"),
                  QuestionOption(label: "Approve & Handoff", description: "Start a fresh session with the approved plan and clean context"),
                  QuestionOption(label: "Keep Planning", description: "Stay in read-only Plan Mode to refine the plan"),
                  QuestionOption(label: "Exit Plan Mode", description: "Restore write tools without starting execution")
                ],
                multiSelect: false,
                allowOther: false
              ))
            finally:
              resumeEditor()
            if not choice.cancelled and choice.selected.len > 0:
              case choice.selected[0]
              of "Approve & Execute":
                let (approvedText, _) = rt.approvePlanDraft()
                vp.redrawDock()
                if vp.fullScreen: vp.beginUserTurn("/plan approve", cols)
                runTurn(planExecutionPrompt(approvedText), literalPrompt = true, consumeDraftImages = false)
              of "Approve & Handoff":
                let handoffRes = opHandoffPlan(rt)
                if handoffRes.ok:
                  vp.restoreTranscript()
                  vp.redrawDock()
                  vp.printAboveDock("  " & styleSuccess("✓ Handed off plan into fresh session ") &
                    styleBold(handoffRes.value.sessionId))
                  if vp.fullScreen: vp.beginUserTurn("/plan handoff", cols)
                  runTurn(handoffRes.value.handoffPrompt, literalPrompt = true, consumeDraftImages = false)
                else:
                  vp.printAboveDock("  " & styleError(handoffRes.error))
              of "Exit Plan Mode":
                rt.exitPlanMode()
                vp.printAboveDock("  " & styleSuccess("✓ Exited Plan Mode."))
                vp.redrawDock()
              else:
                vp.printAboveDock("  " & styleMuted("Staying in read-only Plan Mode. Run `/plan approve` or `/plan handoff` when ready."))
      of "/btw":
        if arg.len == 0:
          vp.printAboveDock("  " & styleBrand("Usage: /btw <question>"))
        else:
          reporter.report(hsWorking)
          defer: reporter.report(hsIdle)
          vp.workingStarted = getMonoTime()
          vp.setWorkingStatus("Side question", "answering without modifying session")
          vp.redrawDock()
          vp.flushPaint(immediate = true)
          let btwAbort = newAbortFlag()
          var deferredBtw = ""
          btwAbort.onIdle = proc(): bool =
            var shouldAbort = sigintAbortRequested.load(moAcquire) or sigintExitRequested.load(moAcquire)
            if vp.fullScreen:
              if pollKeysDuringCommand(vp, deferredBtw):
                shouldAbort = true
            vp.refreshWorkingPaint()
            shouldAbort
          defer: btwAbort.onIdle = nil
          let reply = rt.askSideQuestion(arg, abort = btwAbort)
          vp.setWorkingStatus()
          if btwAbort.aborted or reply.stopReason == srAborted:
            vp.printAboveDock("  " & styleWarning("Side question cancelled."))
          elif reply.stopReason == srError:
            vp.printAboveDock("  " & styleError("Side question failed: " & reply.errorMessage))
          else:
            let answer = collectText(reply.assistantBlocks).strip()
            vp.printAboveDock("  " & styleMuted("[btw] ") & styleBold(oneLine(arg)))
            if answer.len == 0:
              vp.printAboveDock("  " & styleMuted("(empty reply)"))
            else:
              for line in renderMarkdownText(answer, max(40, cols - 4), rt.cfg.cwd).split('\n'):
                vp.printAboveDock("  " & line)
          if deferredBtw.strip().len > 0:
            runDeferredInput(deferredBtw, cols)
      of "/review":
        let baseRef = arg.strip()
        var sections: seq[WorkspaceDiffSection] = @[]
        var diffErr = ""
        try:
          sections = readReviewDiff(rt.cfg.cwd, rt.security, baseRef)
        except CatchableError as e:
          diffErr = e.msg
        if diffErr.len > 0:
          vp.printAboveDock("  " & styleError(diffErr))
        elif sections.len == 0:
          vp.printAboveDock("  " & styleMuted("No workspace changes found to review."))
        else:
          var diffBuf = ""
          for sec in sections:
            diffBuf.add("### " & sec.title & "\n```diff\n" & sec.patch & "\n```\n\n")
          let wasPlan = rt.planMode
          let wasSuppressed = rt.suppressPlanCapture
          rt.suppressPlanCapture = true
          if not wasPlan:
            rt.enterPlanMode()
          defer:
            rt.suppressPlanCapture = wasSuppressed
            if not wasPlan:
              rt.exitPlanMode()
              vp.redrawDock()
          let reviewPrompt = "Perform a strict read-only code review of the following Git diff. " &
            "Report concrete bugs, security issues, concurrency/resource leaks, and missing edge cases grouped by severity (P0/P1/P2) " &
            "with exact `path:line` anchors and concise fixes. If no issues are found, explicitly state that.\n\n" & diffBuf
          if vp.fullScreen: vp.beginUserTurn("/review" & (if baseRef.len > 0: " " & baseRef else: ""), cols)
          runTurn(reviewPrompt, consumeDraftImages = false)
      of "/expand":
        let modeArg = arg.toLowerAscii()
        if modeArg == "all":
          let n = vp.transcript.toggleAllCollapsibleBlocks(expandAll = true)
          if n > 0: vp.redrawDock()
          else: vp.printAboveDock("  " & styleMuted("No collapsed details to expand."))
        elif modeArg in ["collapse", "hide", "none"]:
          let n = vp.transcript.toggleAllCollapsibleBlocks(expandAll = false)
          if n > 0: vp.redrawDock()
          else: vp.printAboveDock("  " & styleMuted("No expanded details to collapse."))
        else:
          if vp.transcript.toggleCollapsibleBlock():
            vp.redrawDock()
          else:
            vp.printAboveDock("  " & styleMuted("No collapsible tool outputs available."))
      of "/paste":
        if arg.toLowerAscii() == "clear":
          discard vp.takeDraftImages()
          vp.printAboveDock("  " & styleMuted("Cleared draft images."))
        else:
          let error = vp.attachClipboardImage()
          if error.len > 0:
            vp.printAboveDock("  " & styleWarning(error))
          elif not vp.fullScreen:
            vp.printAboveDock("  " & styleSuccess("Attached clipboard image"))
        vp.redrawDock()
      of "/search":
        let trimmedSearch = arg.strip()
        let lowSearch = trimmedSearch.toLowerAscii()
        if lowSearch == "--all" or lowSearch.startsWith("--all ") or
            lowSearch == "--sessions" or lowSearch.startsWith("--sessions "):
          let crossQuery = if lowSearch.startsWith("--sessions"):
              (if trimmedSearch.len > 10: trimmedSearch[10 .. ^1].strip() else: "")
            else:
              (if trimmedSearch.len > 5: trimmedSearch[5 .. ^1].strip() else: "")
          let hits = opSearchSessions(rt, crossQuery, allWorkspaces = true, limit = 50)
          if hits.len == 0:
            vp.printAboveDock("  " & styleMuted("No matching sessions found across workspaces."))
          elif not supportsAnsiOutput():
            for hit in hits:
              let wsTag = if hit.summary.cwd.len > 0: "[" & lastPathPart(hit.summary.cwd) & "] " else: ""
              vp.printAboveDock("  • " & styleBold(hit.summary.id) & " " & styleMuted(wsTag) & hit.snippet)
          else:
            var options: seq[QuestionOption] = @[]
            for hit in hits:
              let wsTag = if hit.summary.cwd.len > 0: "[" & lastPathPart(hit.summary.cwd) & "] " else: ""
              options.add(QuestionOption(
                label: hit.summary.displayName,
                description: wsTag & hit.summary.id & " · " & hit.snippet
              ))
            suspendEditor()
            let chosen = try:
              selectSearchableOption("Search all workspace sessions", options)
            finally:
              resumeEditor()
            if chosen >= 0:
              let swRes = opSwitchSession(rt, hits[chosen].summary.filePath)
              if swRes.ok:
                vp.restoreTranscript()
                vp.printAboveDock("  " & styleSuccess("✓ Resumed session ") & rt.session.id &
                  (if hits[chosen].summary.cwd.len > 0: styleMuted(" (" & hits[chosen].summary.cwd & ")") else: ""))
                for diagnostic in swRes.value:
                  vp.printAboveDock("  " & styleWarning(diagnostic))
              else:
                vp.printAboveDock("  " & styleError(swRes.error))
          continue
        let items = conversationSearchItems(rt.session)
        if items.len == 0:
          vp.printAboveDock("  " & styleMuted("No searchable conversation messages yet."))
          continue
        var query = stripAnsi(arg)
        if not supportsAnsiOutput():
          let terms = searchTerms(query)
          if terms.len == 0:
            vp.printAboveDock("  " & styleBrand("Use /search <text> to search in this terminal."))
            continue
          var hit = -1
          for i, item in items:
            let searchable = toLower(item.option.label & " " & item.option.description)
            if terms.allIt(it in searchable):
              hit = i
              break
          if hit >= 0: showConversationMatch(vp, items[hit], query)
          else: vp.printAboveDock("  " & styleMuted("No matching conversation messages."))
          continue

        var picks: seq[QuestionOption]
        for item in items: picks.add(item.option)
        suspendEditor()
        var selected, row = -1
        try:
          selected = selectSearchableOption("Search conversation", picks, query, addr query)
          if selected >= 0 and vp.fullScreen:
            row = vp.transcript.visibleSearchLine(items[selected].entryId, searchTerms(query))
            if row >= 0: vp.transcript.revealLine(row)
        finally:
          resumeEditor()
        if selected >= 0 and row < 0:
          showConversationMatch(vp, items[selected], query)
      of "/model":
        if vp.fullScreen: exitRawTerminalMode()
        try: handleModelSlash(rt, arg, vp)
        finally:
          if vp.fullScreen: enterRawTerminalMode()
        vp.redrawDock()
      of "/mode":
        let lowArg = arg.toLowerAscii()
        if lowArg == "status":
          let curMode = if not rt.security.isNil: rt.security.mode else: smAuto
          vp.printAboveDock("  " & styleBrand("Permission mode: ") & styleBold($curMode) &
            styleMuted(" — " & securityModeDescription(curMode)))
        elif lowArg.len > 0:
          let res = opSetSecurityMode(rt, lowArg)
          if res.ok:
            vp.printAboveDock("  " & styleSuccess("✓ Permission mode: ") & styleBold($res.value) &
              styleMuted(" — " & securityModeDescription(res.value)))
            vp.redrawDock()
          else:
            vp.printAboveDock("  " & styleError(res.error))
        else:
          suspendEditor()
          let curMode = if not rt.security.isNil: rt.security.mode else: smAuto
          var opts: seq[QuestionOption] = @[]
          for m in SecurityModeOrder:
            let curTag = if m == curMode: " [current]" else: ""
            opts.add(QuestionOption(label: $m & curTag, description: securityModeDescription(m)))
          let ans = try:
              promptQuestionWidget(AskQuestionItem(
                id: "security_mode",
                header: "Permission Mode",
                question: "Choose permission mode for this conversation (Shift+Tab toggles):",
                options: opts,
                multiSelect: false,
                allowOther: false
              ))
            finally:
              resumeEditor()
          if not ans.cancelled and ans.selected.len > 0:
            let rawMode = ans.selected[0].split(' ')[0]
            let res = opSetSecurityMode(rt, rawMode)
            if res.ok:
              vp.printAboveDock("  " & styleSuccess("✓ Permission mode: ") & styleBold($res.value) &
                styleMuted(" — " & securityModeDescription(res.value)))
              vp.redrawDock()
      of "/thinking", "/effort":
        let availLevels = opAvailableThinkingLevels(rt)
        if arg.len > 0:
          let res = opSetThinkingLevel(rt, arg)
          vp.printAboveDock("  " & styleSuccess("✓ Thinking level: ") & styleBold($res.value))
        else:
          suspendEditor()
          var opts: seq[QuestionOption] = @[]
          for lv in availLevels:
            let curTag = if lv == rt.thinkingLevel: " [current]" else: ""
            opts.add(QuestionOption(label: $lv & curTag, description: "Set reasoning effort to " & $lv))
          let ans = try:
              promptQuestionWidget(AskQuestionItem(
                id: "thinking",
                header: "Thinking",
                question: "Choose reasoning effort level for " & rt.currentModel.id & ":",
                options: opts,
                multiSelect: false,
                allowOther: false
              ))
            finally:
              resumeEditor()
          if not ans.cancelled and ans.selected.len > 0:
            let rawLv = ans.selected[0].split(' ')[0]
            let res = opSetThinkingLevel(rt, rawLv)
            vp.printAboveDock("  " & styleSuccess("✓ Thinking level: ") & styleBold($res.value))
      of "/login":
        let loginParts = arg.splitWhitespace()
        let prov = if loginParts.len > 0: loginParts[0] else: rt.currentModel.provider
        suspendEditor()
        var savedMsg = ""
        var loginStatus = psError
        try:
          programStatus.report(psWaitAuth)
          stdout.write("  " & styleBrand("Enter API key for '" & prov & "' (or !command / $ENV_VAR): "))
          stdout.flushFile()
          var k = ""
          if readSecretTerminalLine(k) and k.strip().len > 0:
            saveApiKeyCredential(rt.cfg.agentDir, prov, k.strip())
            rt.cfg.auth = loadAuthFile(rt.cfg.agentDir / "auth.json", rt.cfg.diagnostics)
            rt.refreshStatusSnapshot()
            ed.modelItems = buildModelAutocompleteItems(rt)
            savedMsg = "  " & styleSuccess("✓ Saved credential for '" & prov & "' in " & (rt.cfg.agentDir / "auth.json"))
            loginStatus = psDone
          else:
            loginStatus = psIdle
        except CatchableError as e:
          savedMsg = "  " & styleWarning("Login failed: " & oneLine(e.msg))
        finally:
          programStatus.report(loginStatus)
          resumeEditor()
        if savedMsg.len > 0:
          vp.printAboveDock(savedMsg)
      of "/logout":
        let prov = if arg.len > 0: arg else: rt.currentModel.provider
        try:
          if removeStoredCredential(rt.cfg.agentDir, prov):
            rt.cfg.auth.del(prov)
            rt.refreshStatusSnapshot()
            ed.modelItems = buildModelAutocompleteItems(rt)
            vp.printAboveDock("  " & styleSuccess("✓ Removed stored credential for '" & prov & "'"))
          else:
            vp.printAboveDock("  " & styleBrand("No stored credential in auth.json for '" & prov & "'"))
        except CatchableError as e:
          vp.printAboveDock("  " & styleWarning("Logout failed: " & oneLine(e.msg)))
      of "/skills":
        if rt.skills.len == 0:
          vp.printAboveDock("  " & styleMuted("No skills discovered (~/.niya/agent/skills, ~/.agents/skills, .niya/skills)."))
        else:
          var lines: seq[string] = @[]
          for sk in rt.skills:
            let modeTag = if sk.disableModelInvocation: " [manual /skill:" & sk.name & " only]" else: ""
            lines.add("  • " & styleBold(sk.name) & styleMuted(" (" & sk.source & ")" & modeTag) & " — " & sk.description)
          lines.add("")
          vp.printAboveDock(lines)
      of "/prompts":
        if rt.promptTemplates.len == 0:
          vp.printAboveDock("  " & styleMuted("No prompt templates discovered (~/.niya/agent/prompts, .niya/prompts)."))
        else:
          var lines: seq[string] = @[]
          for tpl in rt.promptTemplates:
            let hintStr = if tpl.argumentHint.len > 0: " " & tpl.argumentHint else: ""
            lines.add("  • " & styleBold("/" & tpl.name) & styleBrand(hintStr) & styleMuted(" (" & tpl.source & ") — ") & tpl.description)
          lines.add("")
          vp.printAboveDock(lines)
      of "/mcp":
        let words = arg.splitWhitespace()
        let mcpAction = if words.len > 0: words[0].toLowerAscii() else: "list"
        if mcpAction == "reconnect":
          reloadRuntimeResources(rt, vp)
        elif mcpAction in ["login", "logout", "enable", "disable"]:
          if words.len < 2 or words.len > 3:
            vp.printAboveDock("  " & styleBrand("Usage: /mcp " & mcpAction & " <server> [tool]"))
            continue
          try:
            let server = findMcpConfig(rt.cfg, words[1])
            case mcpAction
            of "login":
              suspendEditor()
              try:
                signInMcp(rt.cfg, server, announce = proc(url: string) =
                  stdout.writeLine("Authorize in a browser: " & url)
                  stdout.flushFile())
              finally:
                resumeEditor()
            of "logout":
              signOutMcp(rt.cfg, server)
            else:
              let tool = if words.len == 3: words[2] else: ""
              setMcpEnabled(rt.cfg, server, mcpAction == "enable", tool)
            reloadRuntimeResources(rt, vp)
          except CatchableError as e:
            vp.printAboveDock("  " & styleError(e.msg))
        elif rt.mcpManager.servers.len == 0:
          vp.printAboveDock("  " & styleMuted("No MCP servers configured (~/.niya/agent/mcp.json or .niya/mcp.json)."))
        else:
          var lines: seq[string] = @[]
          for sname, sess in rt.mcpManager.servers.pairs:
            let stLabel = if sess.state == mcsConnecting: "connecting…" else: $sess.state
            let stColor = case sess.state
              of mcsConnected: styleSuccess(stLabel)
              of mcsConnecting: styleWarning(stLabel)
              of mcsFailed: styleError(stLabel)
              else: styleMuted(stLabel)
            lines.add("  - " & styleBold(sname) & " [" & stColor & ", " & $sess.config.transportKind &
                      ", exposure=" & $sess.config.exposure &
                      (if sess.config.lazy: ", lazy" else: "") &
                      ", tools=" & $sess.remoteTools.len & "]")
            if sess.lastError.len > 0:
              lines.add("    " & styleError($sess.failureKind & ": " & sess.lastError))
          if rt.mcpManager.diagnostics.len > 0:
            lines.add("  " & styleWarning("Warnings:"))
            for d in rt.mcpManager.diagnostics:
              lines.add("    ! " & d)
          lines.add("")
          vp.printAboveDock(lines)
      of "/memory":
        let memParts = arg.strip().splitWhitespace(maxsplit = 1)
        let memAct = if memParts.len > 0: memParts[0].toLowerAscii() else: "list"
        let memRest = if memParts.len > 1: memParts[1].strip() else: ""
        case memAct
        of "list", "":
          let items = loadMemories(rt.cfg.agentDir)
          if items.len == 0:
            vp.printAboveDock("  " & styleMuted("No personal memories saved. Use /memory add <text>."))
          else:
            var lines: seq[string] = @[]
            for idx, it in items.pairs:
              lines.add("  " & $(idx + 1) & ". " & styleMuted("[" & it.id & "] ") & it.text)
            lines.add("")
            vp.printAboveDock(lines)
        of "add":
          let res = addMemory(rt.cfg.agentDir, memRest)
          if res.ok:
            vp.printAboveDock("  " & styleSuccess("✓ Saved memory [" & res.item.id & "]: ") & res.item.text)
          else:
            vp.printAboveDock("  " & styleError(res.error))
        of "delete", "remove", "rm":
          let res = deleteMemory(rt.cfg.agentDir, memRest)
          if res.ok:
            vp.printAboveDock("  " & styleSuccess("✓ Deleted memory: ") & memRest)
          else:
            vp.printAboveDock("  " & styleError(res.error))
        else:
          vp.printAboveDock("  " & styleBrand("Usage: /memory [list | add <text> | delete <id|index>]"))
      of "/doctor":
        let checks = runDoctorChecks(rt.cfg.cwd, rt.cfg.agentDir, rt.cfg.projectTrusted, checkMcp = false)
        var lines: seq[string] = @["  " & styleBold("Niya Doctor Diagnostics")]
        for c in checks:
          let badge = case c.status
            of "ok": styleSuccess("✓")
            of "warn": styleWarning("!")
            else: styleError("✗")
          lines.add("  " & badge & " " & styleBold(c.name) & ": " & c.detail)
          if c.hint.len > 0:
            lines.add("      " & styleMuted(c.hint))
        lines.add("")
        vp.printAboveDock(lines)
      of "/usage", "/cost":
        let u = rt.session.totalUsage
        vp.printAboveDock(@[
          "  " & styleBold("Session Usage"),
          "  Input tokens     : " & $u.inputTokens,
          "  Output tokens    : " & $u.outputTokens,
          "  Cache read       : " & $u.cacheReadTokens,
          "  Cache write      : " & $u.cacheWriteTokens,
          "  Total tokens     : " & $u.totalTokens,
          "  Estimated cost   : $" & formatFloat(u.costTotal, ffDecimal, 4),
          ""
        ])
      of "/checkpoint":
        let cpParts = arg.strip().splitWhitespace(maxsplit = 1)
        let cpAct = if cpParts.len > 0: cpParts[0].toLowerAscii() else: ""
        let cpDir = if cpParts.len > 1: cpParts[1].strip() else: ""
        if cpAct == "export" and cpDir.len > 0:
          try:
            let dest = resolvePathFrom(cpDir, rt.cfg.cwd)
            let expRes = exportCheckpoint(rt.session, openFileSnapshotStore(rt.session), dest)
            vp.printAboveDock("  " & styleSuccess("✓ Exported checkpoint to ") & dest &
              styleMuted(" (" & $expRes.blobs & " snapshot blobs)"))
          except CatchableError as e:
            vp.printAboveDock("  " & styleError("Checkpoint export failed: " & e.msg))
        elif cpAct == "import" and cpDir.len > 0:
          try:
            let src = resolvePathFrom(cpDir, rt.cfg.cwd)
            let impRes = importCheckpoint(src, rt.sessionsRoot, rt.cfg.cwd)
            let swRes = opSwitchSession(rt, impRes.sessionPath)
            if swRes.ok:
              vp.restoreTranscript()
              vp.printAboveDock("  " & styleSuccess("✓ Imported and switched to checkpoint session ") & rt.session.id)
            else:
              vp.printAboveDock("  " & styleError(swRes.error))
          except CatchableError as e:
            vp.printAboveDock("  " & styleError("Checkpoint import failed: " & e.msg))
        else:
          vp.printAboveDock("  " & styleBrand("Usage: /checkpoint <export|import> <dir>"))
      of "/tools":
        if arg.len > 0 and not rt.noTools:
          let parts = arg.split({',', ' '})
          rt.toolOverrides.add(parts)
          rt.toolRegistry.applyToolOverrides(parts)
        var lines: seq[string] = @[]
        for tname, t in rt.toolRegistry.tools.pairs:
          let mark = if tname in rt.toolRegistry.activeNames: styleSuccess("✓") else: styleMuted("-")
          lines.add("  " & mark & " " & styleBold(tname) & styleMuted(" (" & $t.exposure & ") — " & t.snippet))
        lines.add("")
        vp.printAboveDock(lines)
      of "/trust":
        case arg.toLowerAscii()
        of "allow", "true", "yes":
          saveProjectTrust(rt.cfg.agentDir, rt.cfg.cwd, some(true))
          rt.cfg.projectTrusted = true
          reloadRuntimeResources(rt, vp)
          vp.printAboveDock("  " & styleSuccess("✓ Project trusted and saved to trust.json."))
        of "deny", "false", "no":
          saveProjectTrust(rt.cfg.agentDir, rt.cfg.cwd, some(false))
          rt.cfg.projectTrusted = false
          reloadRuntimeResources(rt, vp)
          vp.printAboveDock("  " & styleWarning("Project marked untrusted in trust.json."))
        else:
          vp.printAboveDock("  Project trusted: " & (if rt.cfg.projectTrusted: styleSuccess("yes") else: styleBrand("no")) &
                            " (security mode: " & $rt.security.mode & ")")
      of "/status":
        vp.printAboveDock(renderStatusPanel(rt, vp, cols))
      of "/session":
        let u = rt.session.totalUsage
        vp.printAboveDock(@[
          "  Session ID : " & rt.session.id,
          (if rt.session.displayName.len > 0: "  Name       : " & rt.session.displayName else: "  Name       : (untitled)"),
          "  File       : " & (if rt.session.filePath.len > 0: rt.session.filePath else: "(in-memory)"),
          "  Entries    : " & $rt.session.entries.len & " (leaf: " & rt.session.leafId & ")",
          "  Tokens     : in=" & $u.inputTokens & " out=" & $u.outputTokens &
            " cacheRead=" & $u.cacheReadTokens & " total=" & $u.totalTokens &
            " ($" & formatFloat(u.costTotal, ffDecimal, 4) & ")",
          ""
        ])
      of "/name", "/rename":
        if arg.len == 0:
          vp.printAboveDock("  " & styleBrand("Usage: /name <session title>"))
        else:
          let res = opSetSessionName(rt, arg)
          if res.ok:
            vp.printAboveDock("  " & styleSuccess("✓ Session named: ") & res.value)
          else:
            vp.printAboveDock("  " & styleError(res.error))
      of "/new":
        let res = opNewSession(rt)
        if res.ok:
          vp.restoreTranscript()
          vp.printAboveDock("  " & styleSuccess("✓ Started new session ") & styleBold(res.value))
        else:
          vp.printAboveDock("  " & styleError(res.error))
      of "/tree":
        let items = rt.session.buildSessionTreeItems()
        if items.len == 0:
          vp.printAboveDock("  " & styleMuted("Session tree is empty."))
        else:
          suspendEditor()
          let chosen = try:
            var opts: seq[QuestionOption] = @[]
            for item in items:
              let indent = "  ".repeat(min(6, item.depth))
              let leafTag = if item.isCurrentLeaf: " ← current" elif item.isActivePath: " ✓" else: ""
              opts.add(QuestionOption(label: indent & "[" & item.entryId & "] " & item.roleLabel & leafTag, description: item.preview))
            selectSearchableOption("Session tree", opts)
          finally:
            resumeEditor()
          if chosen >= 0:
            let res = opBranchTo(rt, items[chosen].entryId)
            if not res.ok:
              vp.printAboveDock("  " & styleError(res.error))
            elif res.value:
              vp.restoreTranscript()
              vp.printAboveDock("  " & styleSuccess("✓ Switched branch leaf to ") & styleBold(items[chosen].entryId))
      of "/rewind":
        let rewindParts = arg.strip().splitWhitespace()
        let firstWord = if rewindParts.len > 0: rewindParts[0].toLowerAscii() else: ""
        let forceRecover = "--force" in rewindParts
        proc runJournalRecovery(action: string): bool =
          case action
          of "clear":
            if opClearRewindJournal(rt):
              vp.printAboveDock("  " & styleSuccess("✓ Cleared pending rewind journal."))
            else:
              vp.printAboveDock("  " & styleMuted("No pending rewind journal."))
            true
          of "resume", "retry", "rollback", "abort":
            let mode = if action in ["resume", "retry"]: rrmResume else: rrmRollback
            let recRes = opRecoverRewindJournal(rt, mode, force = forceRecover)
            if not recRes.ok:
              vp.printAboveDock("  " & styleError("✗ " & recRes.error))
            else:
              let res = recRes.value
              for file in res.files:
                vp.printAboveDock("  " & $file.status & "  " & file.displayPath &
                  (if file.reason.len > 0: " — " & file.reason else: ""))
              if res.errorMessage.len > 0:
                vp.printAboveDock("  " & styleError("✗ " & res.errorMessage))
              elif mode == rrmResume and res.branchMoved:
                vp.restoreTranscript()
                vp.printAboveDock("  " & styleSuccess("✓ Resumed rewind to ") & styleBold(res.targetEntryId))
              elif mode == rrmRollback:
                vp.printAboveDock("  " & styleSuccess("✓ Rolled back partial rewind and cleared journal."))
            true
          else:
            false

        if firstWord in ["resume", "retry", "rollback", "abort", "clear"]:
          discard runJournalRecovery(firstWord)
          continue
        if firstWord == "recover":
          let sub = if rewindParts.len >= 2: rewindParts[1].toLowerAscii() else: ""
          if sub.len > 0 and runJournalRecovery(sub):
            continue
          let journal = opGetRewindJournal(rt)
          if not journal.pending:
            vp.printAboveDock("  " & styleMuted("No pending rewind journal."))
            continue
          suspendEditor()
          let choice = try:
            promptQuestionWidget(AskQuestionItem(
              id: "rewind_recover",
              header: "Rewind Recovery",
              question: "Pending rewind journal (" & journal.status & ", target " & journal.targetEntryId & "). How would you like to reconcile?",
              options: @[
                QuestionOption(label: "Resume", description: "Retry remaining files and move branch to " & journal.targetEntryId),
                QuestionOption(label: "Rollback", description: "Restore partially moved files back to pre-rewind state"),
                QuestionOption(label: "Clear", description: "Dismiss journal without changing files"),
                QuestionOption(label: "Cancel", description: "Do nothing")
              ],
              multiSelect: false,
              allowOther: false
            ))
          finally:
            resumeEditor()
          if not choice.cancelled and choice.selected.len > 0:
            discard runJournalRecovery(choice.selected[0].toLowerAscii())
          continue

        if firstWord == "preview":
          var previewTarget = if rewindParts.len >= 2: rewindParts[1] else: ""
          if previewTarget.len == 0:
            let treeItems = rt.session.buildSessionTreeItems()
            if treeItems.len == 0:
              vp.printAboveDock("  " & styleMuted("Session tree is empty."))
              continue
            suspendEditor()
            let chosen = try:
              var opts: seq[QuestionOption] = @[]
              for item in treeItems:
                let indent = "  ".repeat(min(6, item.depth))
                let leafTag = if item.isCurrentLeaf: " ← current" elif item.isActivePath: " ✓" else: ""
                opts.add(QuestionOption(
                  label: indent & "[" & item.entryId & "] " & item.roleLabel & leafTag,
                  description: item.preview))
              selectSearchableOption("Preview rewind target", opts)
            finally:
              resumeEditor()
            if chosen < 0: continue
            previewTarget = treeItems[chosen].entryId
          let prevRes = opPreviewRewind(rt, previewTarget)
          if not prevRes.ok:
            vp.printAboveDock("  " & styleError(prevRes.error))
            continue
          let pv = prevRes.value
          vp.printAboveDock("  " & styleBold("Rewind preview for [" & pv.targetEntryId & "]") &
            " (" & $pv.files.len & " file(s), " & $pv.conflicts & " conflict(s))")
          for f in pv.files:
            let cTag = if f.conflict: styleWarning(" [CONFLICT]") else: ""
            vp.printAboveDock("  " & $f.action & "  " & f.displayPath & cTag &
              (if f.reason.len > 0: " — " & f.reason else: ""))
            if f.diff.len > 0:
              vp.printAboveDock(formatColoredDiffLines(f.diff, max(20, cols - 2)))
          for sk in pv.skipped:
            vp.printAboveDock("  " & styleWarning("skip  " & sk))
          continue

        var targetId = arg.strip()
        var moveFilesFlag = true
        var moveBranchFlag = true
        var explicitMode = false
        if targetId.len > 0:
          var cleanedParts: seq[string] = @[]
          for part in rewindParts:
            if part == "--conversation-only":
              moveFilesFlag = false
              moveBranchFlag = true
              explicitMode = true
            elif part == "--files-only":
              moveFilesFlag = true
              moveBranchFlag = false
              explicitMode = true
            elif part != "--force":
              cleanedParts.add(part)
          targetId = cleanedParts.join(" ").strip()
        if targetId.len == 0:
          let pending = opGetRewindJournal(rt)
          if pending.pending:
            suspendEditor()
            let choice = try:
              promptQuestionWidget(AskQuestionItem(
                id: "rewind_pending",
                header: "Pending Rewind",
                question: "A previous rewind did not finish (" & pending.status & ", target " & pending.targetEntryId & ").",
                options: @[
                  QuestionOption(label: "Resume", description: "Finish the interrupted rewind"),
                  QuestionOption(label: "Rollback", description: "Undo partially moved files"),
                  QuestionOption(label: "Clear", description: "Clear journal and pick a new rewind target"),
                  QuestionOption(label: "Cancel", description: "Do nothing")
                ],
                multiSelect: false,
                allowOther: false
              ))
            finally:
              resumeEditor()
            if choice.cancelled or choice.selected.len == 0 or choice.selected[0] == "Cancel":
              continue
            let chosenAction = choice.selected[0].toLowerAscii()
            if chosenAction in ["resume", "rollback"]:
              discard runJournalRecovery(chosenAction)
              continue
            elif chosenAction == "clear":
              discard runJournalRecovery("clear")
          let treeItems = rt.session.buildSessionTreeItems()
          if treeItems.len == 0:
            vp.printAboveDock("  " & styleMuted("Session tree is empty."))
            continue
          suspendEditor()
          let chosen = try:
            var opts: seq[QuestionOption] = @[]
            for item in treeItems:
              let indent = "  ".repeat(min(6, item.depth))
              let leafTag = if item.isCurrentLeaf: " ← current" elif item.isActivePath: " ✓" else: ""
              opts.add(QuestionOption(
                label: indent & "[" & item.entryId & "] " & item.roleLabel & leafTag,
                description: item.preview))
            selectSearchableOption("Rewind conversation and files", opts)
          finally:
            resumeEditor()
          if chosen < 0:
            continue
          targetId = treeItems[chosen].entryId
        let planRes = opGetRewindPlan(rt, targetId)
        if not planRes.ok:
          vp.printAboveDock("  " & styleError(planRes.error))
          continue
        let journal = opGetRewindJournal(rt)
        if journal.pending:
          vp.printAboveDock("  " & styleWarning(
            "! A previous rewind did not finish (" & journal.status & "): " & journal.path))
        let plan = planRes.value
        let pvRes = opPreviewRewind(rt, targetId)
        vp.printAboveDock("  " & styleBold("Rewind to [" & targetId & "]") &
          " — " & planSummary(plan))
        for action in plan.actions:
          vp.printAboveDock("  " & $action.kind & "  " & action.displayPath &
            (if action.reason.len > 0: " — " & action.reason else: ""))
        if pvRes.ok and pvRes.value.conflicts > 0:
          vp.printAboveDock("  " & styleWarning("! " & $pvRes.value.conflicts & " file conflict(s) detected."))
        for skipped in plan.skipped:
          vp.printAboveDock("  " & styleWarning("skip  " & skipped))
        if not explicitMode:
          suspendEditor()
          let confirm = try:
            promptQuestionWidget(AskQuestionItem(
              id: "rewind_confirm",
              header: "Rewind",
              question: "Move the conversation branch and/or restore tracked files? " &
                "Files changed outside Niya are left alone unless --force.",
              options: @[
                QuestionOption(label: "Rewind", description: "Restore conversation branch and tracked files"),
                QuestionOption(label: "Conversation only", description: "Move conversation branch without touching files"),
                QuestionOption(label: "Files only", description: "Restore tracked files while keeping conversation branch"),
                QuestionOption(label: "Preview diffs", description: "Show unified diffs for affected files without applying"),
                QuestionOption(label: "Cancel", description: "Do nothing")
              ],
              multiSelect: false,
              allowOther: false
            ))
          finally:
            resumeEditor()
          if confirm.cancelled or confirm.selected.len == 0 or confirm.selected[0] == "Cancel":
            continue
          case confirm.selected[0]
          of "Preview diffs":
            if pvRes.ok:
              for f in pvRes.value.files:
                if f.diff.len > 0:
                  vp.printAboveDock(formatColoredDiffLines(f.diff, max(20, cols - 2)))
            continue
          of "Conversation only":
            moveFilesFlag = false
            moveBranchFlag = true
          of "Files only":
            moveFilesFlag = true
            moveBranchFlag = false
          else:
            moveFilesFlag = true
            moveBranchFlag = true
        let rwRes = opRewindSession(rt, targetId, moveFiles = moveFilesFlag, force = forceRecover,
          moveBranch = moveBranchFlag)
        if not rwRes.ok:
          vp.printAboveDock("  " & styleError("✗ " & rwRes.error))
          continue
        let res = rwRes.value
        for file in res.files:
          vp.printAboveDock("  " & $file.status & "  " & file.displayPath &
            (if file.reason.len > 0: " — " & file.reason else: ""))
        if res.errorMessage.len > 0:
          vp.printAboveDock("  " & styleError("✗ " & res.errorMessage))
        elif res.branchMoved:
          vp.restoreTranscript()
          vp.printAboveDock("  " & styleSuccess("✓ Rewound to ") & styleBold(targetId))
        elif res.filesMoved:
          vp.printAboveDock("  " & styleSuccess("✓ Restored tracked files to ") & styleBold(targetId))
      of "/goal":
        if rt.goalStore.isNil or not rt.cfg.settings.goal.enabled:
          vp.printAboveDock("  " & styleWarning("Goal mode is disabled in settings."))
          continue
        let goalAction = arg.strip()
        let lowGoal = goalAction.toLowerAscii()
        if lowGoal in ["stop", "cancel", "pause", "resume"]:
          let act = if lowGoal == "stop": "cancel" else: lowGoal
          let res = opUpdateGoal(rt, act)
          if not res.ok:
            vp.printAboveDock("  " & styleWarning(res.error))
          else:
            let past = case act
              of "cancel": "cancelled"
              of "pause": "paused"
              else: "resumed"
            vp.printAboveDock("  " & styleSuccess("✓ Goal " & past & "."))
        elif goalAction.len == 0 or lowGoal == "status":
          if not rt.goalStore.hasGoal():
            vp.printAboveDock("  " & styleMuted("No active goal. Use /goal [--verify \"<cmd>\"] [--cycles N] [--budget X] <condition>."))
          else:
            let state = rt.goalStore.state
            let maxC = if state.maxCycles > 0: state.maxCycles else: GoalDefaultMaxCycles
            vp.printAboveDock("  " & styleBold("Goal") & " · " & $state.status &
              " (cycle " & $state.cyclesDone & "/" & $maxC & ")")
            for line in state.goal.splitLines():
              vp.printAboveDock("  " & line)
            if state.verifyCommand.len > 0:
              vp.printAboveDock("  " & styleMuted("verify: " & state.verifyCommand))
            if state.maxCostUsd > 0.0:
              vp.printAboveDock("  " & styleMuted("budget: $" & formatFloat(state.maxCostUsd, ffDecimal, 2)))
            if state.checks.len > 0:
              let last = state.checks[^1]
              vp.printAboveDock("  " & styleMuted("last check: " &
                (if last.satisfied: "satisfied" else: "not satisfied") &
                (if last.feedback.len > 0: " — " & last.feedback else: "")))
        else:
          let parsed = parseGoalArgs(goalAction)
          if parsed.error.len > 0:
            vp.printAboveDock("  " & styleError(parsed.error))
            continue
          if parsed.goal.len == 0:
            vp.printAboveDock("  " & styleError("Goal description is required."))
            continue
          if not rt.setGoal(parsed.goal, verifyCommand = parsed.verifyCommand,
              maxCycles = parsed.maxCycles, maxCostUsd = parsed.maxCostUsd):
            vp.printAboveDock("  " & styleError("Could not arm goal."))
          else:
            if vp.fullScreen:
              vp.beginUserTurn("⚑ " & parsed.goal, cols)
            runTurn(goalKickoffPrompt(parsed.goal), consumeDraftImages = false)
      of "/tasks":
        let args = arg.splitWhitespace(maxsplit = 1)
        let action = if args.len == 0: "" else: args[0].toLowerAscii()
        let value = if args.len > 1: args[1].strip() else: ""
        case action
        of "", "list":
          if action.len == 0 and vp.fullScreen:
            if not vp.preview.isNil:
              vp.preview.closePreview()
            vp.shellTasksOpen = true
            vp.shellTaskLogOpen = false
            vp.shellTaskIndex = 0
            vp.shellTaskSelectedId = 0
            vp.shellTaskLogScrollUp = 0
            vp.shellTaskNotice = ""
            vp.mouseSelection = none(ScreenSelection)
            vp.redrawDock()
          else:
            let tasks = rt.shellTasks.list()
            if tasks.len == 0:
              vp.printAboveDock("  No shell tasks in this session.")
            for task in tasks:
              vp.printAboveDock("  " & shellTaskRow(task))
        of "run":
          if value.len == 0:
            vp.printAboveDock("  Usage: /tasks run <command>")
          elif rt.planMode:
            vp.printAboveDock("  " & styleError("Background shell commands are disabled in Plan Mode."))
          else:
            try:
              let id = rt.shellTasks.startUserShellTask(value, rt.cfg.cwd, rt.cfg.settings,
                rt.security, shellTaskPermission)
              vp.printAboveDock("  Started shell task #" & $id & " · /tasks")
            except CatchableError as e:
              vp.printAboveDock("  " & styleError(oneLine(e.msg)))
        of "log", "stop":
          let id = try: parseInt(value)
                   except ValueError: 0
          if id <= 0:
            vp.printAboveDock("  Usage: /tasks " & action & " <id>")
          elif action == "stop":
            let error = rt.shellTasks.stop(id)
            vp.printAboveDock("  " & (if error.len > 0: styleError(error) else: "Stop requested for #" & $id))
          else:
            let tail = rt.shellTasks.readTail(id)
            if tail.error.len == 0:
              vp.printAboveDock("  " & shellTaskRow(tail.task))
              vp.printAboveDock(wrapAnsiText(oneLine(tail.task.logPath), cols - 1,
                firstIndent = "  Log file ", contIndent = "    "))
              if tail.truncated: vp.printAboveDock("  Showing the last " & $ShellTaskTailBytes & " bytes.")
            var lines = shellTaskLogLines(tail)
            for line in lines.mitems:
              line = "  " & fitScreenRow(line, max(1, cols - 3))
            vp.printAboveDock(lines)
        else:
          vp.printAboveDock("  Usage: /tasks [run <command>|list|log <id>|stop <id>]")
      of "/agents":
        discard handleAgentsCommand(rt, vp, arg)
      of "/shell", "/pty":
        if rt.planMode:
          vp.printAboveDock("  " & styleError("Interactive shell is disabled in read-only Plan Mode."))
        elif not isInteractiveTerminal():
          vp.printAboveDock("  " & styleError("/shell requires an interactive terminal."))
        else:
          suspendEditor()
          var exitCode = -1
          var shellErr = ""
          try:
            exitCode = runPassthroughUserShell(arg, rt.cfg.cwd, rt.cfg.settings,
              rt.security, shellTaskPermission)
          except CatchableError as e:
            shellErr = e.msg
          finally:
            resumeEditor()
          if shellErr.len > 0:
            vp.printAboveDock("  " & styleError(oneLine(shellErr)))
          else:
            let label = if arg.strip().len > 0: oneLine(arg) else: "interactive shell"
            vp.printAboveDock("  " & (if exitCode == 0: styleSuccess("✓ " & label & " exited (code 0)")
              else: styleWarning("✗ " & label & " exited (code " & $exitCode & ")")))
      of "/add-dir":
        let dirArg = arg.strip()
        if dirArg.len == 0 or dirArg.toLowerAscii() == "list":
          vp.printAboveDock("  " & styleBold("Workspace roots:"))
          vp.printAboveDock("    • " & rt.cfg.cwd & styleMuted(" (primary)"))
          if not rt.security.isNil:
            for extra in rt.security.additionalWorkspaces:
              vp.printAboveDock("    • " & extra)
        elif rt.planMode:
          vp.printAboveDock("  " & styleError("/add-dir is unavailable in read-only Plan Mode."))
        elif not rt.security.isNil and rt.security.sandboxMode != sandboxOff:
          vp.printAboveDock("  " & styleError("Additional workspace roots must be passed with --add-dir before starting a sandboxed session."))
        else:
          let added = rt.security.addWorkspaceDir(dirArg)
          if added.ok:
            vp.printAboveDock("  " & styleSuccess("✓ Authorized additional workspace root: ") & styleBold(added.path))
          else:
            vp.printAboveDock("  " & styleError(added.error))
      of "/fork":
        var targetId = arg.strip()
        if targetId.len == 0:
          let items = rt.session.buildSessionTreeItems()
          if items.len > 0:
            suspendEditor()
            var opts = @[QuestionOption(label: "Current leaf (" & rt.session.leafId & ")", description: "Duplicate active branch")]
            var entryIds = @[rt.session.leafId]
            for item in items:
              if item.roleLabel in ["user", "assistant"]:
                opts.add(QuestionOption(label: "[" & item.entryId & "] " & item.roleLabel, description: item.preview))
                entryIds.add(item.entryId)
            let ans = try:
              promptQuestionWidget(AskQuestionItem(
                id: "fork_entry",
                header: "Fork Session",
                question: "Fork into a new session from which point?",
                options: opts,
                multiSelect: false,
                allowOther: false
              ))
            finally:
              resumeEditor()
            if ans.cancelled or ans.selected.len == 0:
              continue
            for i, opt in opts.pairs:
              if opt.label == ans.selected[0]:
                targetId = entryIds[i]
                break
        let forkRes = opForkSession(rt, targetId)
        if forkRes.ok:
          vp.restoreTranscript()
          vp.printAboveDock("  " & styleSuccess("✓ Forked into new session ") & styleBold(forkRes.value.sessionId))
        else:
          vp.printAboveDock("  " & styleError(forkRes.error))
      of "/export":
        let expRes = opExportSession(rt, arg)
        if expRes.ok:
          vp.printAboveDock("  " & styleSuccess("✓ Exported session transcript to ") & styleBold(expRes.value))
        else:
          vp.printAboveDock("  " & styleError("Failed to export session: " & expRes.error))
      of "/resume":
        let resumeArg = arg.strip()
        let lowResume = resumeArg.toLowerAscii()
        let crossWs = lowResume == "all" or lowResume == "--all" or resumeArg.len > 0
        var sessions: seq[SessionSummaryInfo] = @[]
        if lowResume == "all" or lowResume == "--all":
          sessions = opListSessions(rt, allWorkspaces = true)
        elif resumeArg.len > 0:
          for hit in opSearchSessions(rt, resumeArg, allWorkspaces = true, limit = 50):
            sessions.add(hit.summary)
        else:
          sessions = opListSessions(rt)
        if sessions.len == 0:
          vp.printAboveDock("  " & styleBrand(
            if crossWs: "No saved sessions matched across workspaces."
            else: "No saved sessions found for this workspace."))
        else:
          suspendEditor()
          let chosen = try:
            pickSavedSession(sessions, showWorkspace = crossWs,
              title = (if crossWs: "Resume session (all workspaces)" else: "Resume session"))
          finally:
            resumeEditor()
          if chosen >= 0:
            let swRes = opSwitchSession(rt, sessions[chosen].filePath)
            if swRes.ok:
              vp.restoreTranscript()
              vp.printAboveDock("  " & styleSuccess("✓ Resumed session ") & rt.session.id)
              for diagnostic in swRes.value:
                vp.printAboveDock("  " & styleWarning(diagnostic))
            else:
              vp.printAboveDock("  " & styleError(swRes.error))
      of "/compact":
        reporter.report(hsWorking)
        defer: reporter.report(hsIdle)
        vp.workingStarted = getMonoTime()
        vp.setWorkingStatus("Compacting", "summarizing older context")
        vp.redrawDock()
        vp.flushPaint(immediate = true)
        let compactAbort = newAbortFlag()
        var deferredCompact = ""
        compactAbort.onIdle = proc(): bool =
          var shouldAbort = sigintAbortRequested.load(moAcquire) or sigintExitRequested.load(moAcquire)
          if vp.fullScreen:
            if pollKeysDuringCommand(vp, deferredCompact):
              shouldAbort = true
          vp.refreshWorkingPaint()
          shouldAbort
        defer: compactAbort.onIdle = nil
        let res = opCompactSession(rt, abort = compactAbort)
        vp.setWorkingStatus()
        if compactAbort.aborted:
          vp.printAboveDock("  " & styleWarning("Compaction cancelled."))
        elif res.ok:
          vp.printAboveDock("  " & styleSuccess("✓ Compacted session history."))
        else:
          vp.printAboveDock("  " & styleBrand("Nothing to compact (conversation is short or compaction failed)."))
        if deferredCompact.strip().len > 0:
          runDeferredInput(deferredCompact, cols)
      of "/clear":
        discard opBranchTo(rt, "")
        vp.restoreTranscript()
        vp.printAboveDock("  " & styleSuccess("✓ Started a clean conversation branch."))
      of "/reload":
        reloadRuntimeResources(rt, vp)
      else:
        vp.printAboveDock("  " & styleWarning("Unknown command '" & cmd & "'. Type /help for available commands."))
      continue

    # 3. Normal user message or `/skill:<name>` -> render user block in the transcript + run docked agent turn
    if vp.fullScreen:
      var display = outcome.displayText
      for attachment in vp.draftImages:
        if display.len > 0: display.add("\n")
        display.add("[Image: " & attachmentLabel(attachment) & "]")
      vp.beginUserTurn(display, cols)
    runTurn(rawInput)

  0
