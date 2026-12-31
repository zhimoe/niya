# Interactive Docked TUI (persistent bottom input bar, live status border, searchable /model selector, streaming Markdown), print & JSONL modes.

import std/[algorithm, atomics, json, monotimes, options, os, sequtils, sets, strutils, tables, times]
from std/unicode import toLower
import ./[types, config, catalog, trust, provider, auth_wizard, tools, skills, mcp, session, agent, brand, terminal_io, keybindings, editor, markdown, viewport, file_preview, utf8, release_info, herdr, program_status, workspace_diff, subagents, subagent_profiles, rewind, file_snapshots, taint, goal, plan_state, session_ops, turn_runner, headless, shell_tasks, doctor, memory, checkpoint]

import ./tui_dock
export headless, tui_dock

type
  ModelPickResult = object
    cancelled: bool
    chosenModel: ModelConfig
    saveAsDefault: bool

# Interactive Searchable `/model` Selector

proc promptModelSelector(rt: AgentRuntime, initialQuery = ""): ModelPickResult =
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

proc findBuiltinSlashSpec(query: string): Option[BuiltinSlashSpec] =
  let norm = query.strip().toLowerAscii().strip(leading = true, trailing = false, chars = {'/'})
  if norm.len == 0:
    return none(BuiltinSlashSpec)
  for spec in BuiltinSlashSpecs:
    if spec.name == norm or norm in spec.aliases:
      return some(spec)
  none(BuiltinSlashSpec)

proc findHelpGroup(query: string): Option[SlashCommandGroup] =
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

proc renderHotkeyHelp(cols = 80): seq[string] =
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

proc handleCopyCommand(rt: AgentRuntime, argStr: string, vp: DockViewport = nil) =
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
  if lowPat == "refresh":
    let res = refreshModelsStoreFromModelsDev(rt.cfg.agentDir, proxyUrl = rt.cfg.settings.httpProxy)
    if not res.ok:
      vp.printAboveDock("  " & styleWarning(res.error))
      return
    rt.cfg = loadRuntimeConfig(rt.cfg.cwd, rt.cfg.agentDir, rt.cfg.projectTrusted, rt.configOverrides)
    rt.providerRegistry = newProviderRegistry(rt.cfg, rt.providerRegistry.transport)
    if not vp.ed.isNil:
      vp.ed.modelItems = buildModelAutocompleteItems(rt)
    vp.printAboveDock("  " & styleSuccess("✓ Refreshed model catalog from models.dev (" & $res.count & " models synced)."))
    return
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

proc shortenBannerWorkspace(p: string, maxCols: int): string =
  let home = normalizedPath(getHomeDir())
  let norm = normalizedPath(p)
  var disp =
    if home.len > 0 and norm.startsWith(home):
      "~" & norm[home.len .. ^1]
    else:
      norm
  disp = disp.replace('\\', '/')
  if visibleWidth(disp) <= maxCols:
    return disp
  let parts = disp.split('/')
  if parts.len >= 2:
    let tail2 = "…/" & parts[^2] & "/" & parts[^1]
    if visibleWidth(tail2) <= maxCols:
      return tail2
  truncateVisible("…/" & extractFilename(norm), maxCols)

proc buildStartupBanner*(rt: AgentRuntime, cols: int): seq[string] =
  const
    bannerLabelWidth = 11
    bannerSlogan = "Coding agent written in Nim"
    bannerShortcutsReady = "/resume · /model · /help · Shift+Tab mode · Ctrl+V image"
    bannerShortcutsNoKey = "/login · /resume · /model · /help · Ctrl+V image"

  let keyReady = rt.providerRegistry.resolveProviderApiKey(rt.cfg, rt.currentModel.provider, rt.cliApiKey).isSome
  let bannerWidth = max(16, cols - 1)
  let bannerRule = styleBorder("─".repeat(bannerWidth))

  proc bannerRow(label, value: string): seq[string] =
    ## Keep values aligned in their own column; stack them under the label when too narrow.
    if bannerWidth - bannerLabelWidth - 4 >= 20:
      wrapAnsiText(value, bannerWidth, firstIndent = "    " & styleHint(alignLeft(label, bannerLabelWidth)),
        contIndent = " ".repeat(bannerLabelWidth + 4))
    else:
      @["    " & styleHint(label)] &
        wrapAnsiText(value, bannerWidth, firstIndent = "      ", contIndent = "      ")

  proc bannerRowNoWrap(label, value: string): string =
    if bannerWidth - bannerLabelWidth - 4 >= 20:
      let room = bannerWidth - bannerLabelWidth - 4
      "    " & styleHint(alignLeft(label, bannerLabelWidth)) & truncateVisible(value, room)
    else:
      let room = max(6, bannerWidth - label.len - 6)
      "    " & styleHint(label) & " " & truncateVisible(value, room)

  var runtimeItems = @[$rt.toolRegistry.activeNames.len & " tools"]
  if rt.skills.len > 0:
    runtimeItems.add($rt.skills.len & " skills")
  if rt.promptTemplates.len > 0:
    runtimeItems.add($rt.promptTemplates.len & " prompts")
  if not rt.mcpManager.isNil and rt.mcpManager.servers.len > 0:
    runtimeItems.add($rt.mcpManager.servers.len & " MCP")
  if rt.cfg.contextFiles.len > 0:
    runtimeItems.add($rt.cfg.contextFiles.len & " AGENTS.md")
  if not rt.security.isNil:
    runtimeItems.add("mode:" & $rt.security.mode)

  var modelRef = rt.currentModel.provider & "/" & rt.currentModel.id
  let thinkStr = $rt.thinkingLevel
  if thinkStr.len > 0 and thinkStr != "off":
    modelRef.add(":" & thinkStr)
  let modelText =
    if keyReady:
      styleText(modelRef) & styleSuccess(" ✓")
    else:
      styleWarning(modelRef & " (no key — run /login " & rt.currentModel.provider & ")")

  result = @[]
  result.add(bannerRule)
  let bannerTitle = styleBold(styleBrand(NiyaMark & " Niya")) & styleMuted(" · v" & NiyaVersion)
  if 2 + visibleWidth(bannerTitle) + 5 + bannerSlogan.len <= bannerWidth:
    result.add("  " & bannerTitle & styleMuted("  —  " & bannerSlogan))
  else:
    result.add("  " & bannerTitle)
    result.add(wrapAnsiText(styleMuted(bannerSlogan), bannerWidth, firstIndent = "    ", contIndent = "    "))
  result.add("")

  if rt.cfg.cwd.len > 0:
    let wsRoom = max(20, bannerWidth - bannerLabelWidth - 4)
    let branch = detectGitBranch(rt.cfg.cwd)
    let pathRoom =
      if branch.len > 0: max(12, wsRoom - branch.len - 3)
      else: wsRoom
    var wsVal = styleText(shortenBannerWorkspace(rt.cfg.cwd, pathRoom))
    if branch.len > 0:
      wsVal.add(styleMuted(" (" & branch & ")"))
    result.add(bannerRowNoWrap("Workspace", wsVal))

  result.add(bannerRow("Model", modelText))
  result.add(bannerRow("Runtime", styleMuted(dotJoin(runtimeItems))))
  let shortcuts = if keyReady: bannerShortcutsReady else: bannerShortcutsNoKey
  result.add(bannerRowNoWrap("Shortcuts", styleMuted(shortcuts)))
  result.add(bannerRule)
  result.add("")
  let mcpDiags = if not rt.mcpManager.isNil: rt.mcpManager.diagnostics else: @[]
  for d in rt.cfg.diagnostics & mcpDiags:
    result.add(wrapAnsiText(styleWarning("! " & d), bannerWidth, firstIndent = "  ", contIndent = "    "))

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

  let (bannerCols, _) = terminalSize()
  let banner = buildStartupBanner(rt, bannerCols)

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
    let turnImages = if consumeDraftImages: vp.takeDraftImages(prompt) else: @[]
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
    if vp.suspended: return
    vp.suspendDock()
    if vp.fullScreen: exitRawTerminalMode()

  proc resumeEditor() =
    if not vp.suspended: return
    if vp.fullScreen: enterRawTerminalMode()
    vp.resumeDock()

  proc shellTaskPermission(action: PermissionAction, target, reason: string): PermissionDecision =
    let wasSuspended = vp.suspended
    suspendEditor()
    defer:
      if not wasSuspended: resumeEditor()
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

    # 2. Slash commands (except `/skill:<name>`, matching `/<prompt-template>`, or filesystem paths like `/var/...`)
    if isSlashCommandInput(trimmed) and not trimmed.startsWith("/skill:"):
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
        if arg.toLowerAscii() in ["clear", "off"]:
          vp.clearDraftImages()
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
        let initialProv = if loginParts.len > 0: loginParts[0] else: ""
        suspendEditor()
        var savedMsg = ""
        var loginStatus = psError
        try:
          programStatus.report(psWaitAuth)
          let wizRes = runInteractiveLoginWizard(rt.cfg, rt.providerRegistry, initialProv)
          if wizRes.error.len > 0:
            savedMsg = "  " & styleWarning("Login failed: " & oneLine(wizRes.error))
          elif wizRes.completed:
            rt.cfg.auth = loadAuthFile(rt.cfg.agentDir / "auth.json", rt.cfg.diagnostics)
            rt.cfg.customProviders = loadModelsJson(rt.cfg.agentDir / "models.json", rt.cfg.diagnostics)
            rt.providerRegistry = newProviderRegistry(rt.cfg, rt.providerRegistry.transport)
            if wizRes.providerId.len > 0 and wizRes.modelId.len > 0:
              discard opSetModel(rt, wizRes.providerId, wizRes.modelId, allowPatternFallback = true)
            rt.refreshStatusSnapshot()
            ed.modelItems = buildModelAutocompleteItems(rt)
            let targetLabel = if wizRes.modelId.len > 0: wizRes.providerId & "/" & wizRes.modelId else: wizRes.providerId
            let extra = if wizRes.isCustom: " (models.json + auth.json)" else: " (auth.json)"
            savedMsg = "  " & styleSuccess("✓ Configured '" & targetLabel & "'" & extra)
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
              question: "Pending rewind journal (" & $journal.status & ", target " & journal.targetEntryId & "). How would you like to reconcile?",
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
                question: "A previous rewind did not finish (" & $pending.status & ", target " & pending.targetEntryId & ").",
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
            "! A previous rewind did not finish (" & $journal.status & "): " & journal.path))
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
          if vp.fullScreen: exitFullScreen()
          var exitCode = -1
          var shellErr = ""
          try:
            exitCode = runPassthroughUserShell(arg, rt.cfg.cwd, rt.cfg.settings,
              rt.security, shellTaskPermission)
          except CatchableError as e:
            shellErr = e.msg
          finally:
            if vp.fullScreen: enterFullScreen()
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
        var showAll = lowResume == "all" or lowResume == "--all" or resumeArg.len > 0
        var filterQuery = if lowResume in ["all", "--all"]: "" else: resumeArg
        proc loadResumeSessions(allWs: bool, q: string): seq[SessionSummaryInfo] =
          if q.len > 0:
            for hit in opSearchSessions(rt, q, allWorkspaces = allWs, limit = 50):
              result.add(hit.summary)
          else:
            result = opListSessions(rt, allWorkspaces = allWs)
        var sessions = loadResumeSessions(showAll, filterQuery)
        if sessions.len == 0 and not showAll:
          let allSessions = loadResumeSessions(true, "")
          if allSessions.len > 0:
            vp.printAboveDock("  " & styleBrand("No saved sessions in this workspace (" &
              $allSessions.len & " in other workspaces · run /resume --all)"))
            continue
        if sessions.len == 0:
          vp.printAboveDock("  " & styleBrand(
            if showAll: "No saved sessions matched across workspaces."
            else: "No saved sessions found for this workspace."))
        else:
          var chosen = -1
          suspendEditor()
          try:
            while true:
              var nextQuery = filterQuery
              chosen = pickSavedSession(sessions, showWorkspace = showAll,
                title = (if showAll: "Resume session (all workspaces)" else: "Resume session"),
                initialQuery = filterQuery, selectedQuery = addr nextQuery, allowToggleAll = true,
                currentSessionId = rt.session.id)
              if chosen == -2:
                showAll = not showAll
                filterQuery = nextQuery
                sessions = loadResumeSessions(showAll, "")
                continue
              break
          finally:
            resumeEditor()
          if chosen >= 0 and chosen < sessions.len:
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
      if vp.draftImages.len > 0:
        let badges = formatImageBadges(vp.draftImages)
        if display.len > 0: display.add(" ")
        display.add(badges)
      vp.beginUserTurn(display, cols)
    runTurn(rawInput)

  0
