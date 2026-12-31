# Comprehensive unit & E2E tests for TUI width/wrapping, InputEditor, Markdown/Syntax renderer, Gemini SSE, Prompt Templates, Fuzzy Edit, Session Tree/Export, and `--mode rpc`.

import std/[json, options, os, osproc, sequtils, streams, strutils, tables, unittest]
import ../src/niya/[amber_theme, types, config, catalog, trust, provider, tools, skills, mcp, session, agent, subagents, shell_tasks, terminal_io, keybindings, editor, markdown, viewport, file_preview, tui, session_ops, rewind, workspace_diff, prompt]

proc readRpcOutput(stream: Stream): string =
  ## Windows pipes can return a short read between two JSONL responses.
  var line = ""
  while stream.readLine(line):
    result.add(line & "\n")

suite "TUI Layout, Multi-line Input Editor, and Terminal Markdown Renderer":
  test "Usage receipts summarize one run's tokens, cache, cost, and elapsed time":
    let receipt = formatUsageReceipt(Usage(inputTokens: 400, outputTokens: 60,
      cacheReadTokens: 200, cacheWriteTokens: 10, totalTokens: 670, costTotal: 0.004), 1500)
    check "↑400" in receipt
    check "↓60" in receipt
    check "R200" in receipt
    check "W10" in receipt
    check "$0.004" in receipt
    check "1.5s" in receipt
    check formatUsageReceipt(Usage(), 1000) == ""

  test "Unicode/CJK visibleWidth, ANSI/OSC8 stripping, and ANSI-preserving word wrap":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)

    check visibleWidth("hello") == 5
    check visibleWidth("你好世界") == 8
    check visibleWidth("niya输入框") == 10
    check visibleWidth(styleBold(styleCyan("你好 niya"))) == 9
    check visibleWidth(styleHyperlink("https://example.com", "文档链接")) == 8
    let clippedLink = truncateVisible(styleHyperlink("https://example.com", "文档链接"), 5)
    check clippedLink.endsWith("\x1b]8;;\x07…")
    check visibleWidth(clippedLink) == 5

    let wrapped = wrapAnsiText(styleBold("中文测试加粗换行能力与English混合排版"), 12)
    check wrapped.len >= 3
    for wl in wrapped:
      check visibleWidth(wl) <= 12
      check "\x1b[1m" in wl

  test "InputEditor UTF-8/CJK editing, multi-line, bracketed paste collapse, undo, history, and autocomplete":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)

    let root = getTempDir() / ("niya_ed_" & $nowUnixMs())
    let ws = root / "ws"
    createDir(ws / "src")
    writeFile(ws / "src" / "main.nim", "echo 1\n")
    writeFile(ws / "README.md", "# Demo\n")
    defer: removeDir(root)

    let histFile = root / "niya_history.jsonl"
    let cmds = @[
      SlashCommandDef(name: "model", argumentHint: "[provider/model]", description: "Switch model", source: "builtin"),
      SlashCommandDef(name: "mcp", description: "Inspect MCP", source: "builtin"),
      SlashCommandDef(name: "review", argumentHint: "<target>", description: "Review code", source: "prompt")
    ]
    let ed = newInputEditor(workspaceRoot = ws, historyFile = histFile, commands = cmds)

    # 1. Slash command autocomplete (`/mo` + Tab -> `/model `)
    discard ed.handleKeyEvent(KeyEvent(kind: kkChar, ch: '/', text: "/"))
    discard ed.handleKeyEvent(KeyEvent(kind: kkChar, ch: 'm', text: "m"))
    discard ed.handleKeyEvent(KeyEvent(kind: kkChar, ch: 'o', text: "o"))
    check ed.acKind == ackSlash
    check ed.acItems.len >= 1
    check ed.acItems[0].display.startsWith("/model")
    discard ed.handleKeyEvent(KeyEvent(kind: kkTab))
    check ed.currentText() == "/model "

    # Clear with Ctrl+U and test CJK rune-safe movement + Backspace + Undo
    discard ed.handleKeyEvent(KeyEvent(kind: kkCtrlU))
    check ed.currentText() == ""
    ed.insertTextAtCursor("你好世界")
    discard ed.handleKeyEvent(KeyEvent(kind: kkLeft))
    discard ed.handleKeyEvent(KeyEvent(kind: kkBackspace))
    check ed.currentText() == "你好界"
    discard ed.handleKeyEvent(KeyEvent(kind: kkUndo))
    check ed.currentText() == "你好世界"

    # 2. `@file` workspace autocomplete (`@src/ma` + Tab -> `@src/main.nim `)
    discard ed.handleKeyEvent(KeyEvent(kind: kkEnd))
    ed.insertTextAtCursor(" @src/ma")
    check ed.acKind == ackFile
    check ed.acItems.len == 1
    check ed.acItems[0].display == "@src/main.nim"
    discard ed.handleKeyEvent(KeyEvent(kind: kkTab))
    check ed.currentText() == "你好世界 @src/main.nim "

    # 3. Multi-line newline + large bracketed paste collapsing into atomic `[paste #1 +5 lines]`
    discard ed.handleKeyEvent(KeyEvent(kind: kkNewline))
    let bigPaste = "lineA\nlineB\nlineC\nlineD\nlineE"
    discard ed.handleKeyEvent(KeyEvent(kind: kkPaste, text: bigPaste))
    check "[paste #1 +5 lines]" in ed.currentText()
    check ed.expandedText().endsWith(bigPaste)

    # Frame rendering includes both draft rows and the status footer
    let frame = renderEditorFrame(ed, EditorStatusInfo(
      cwd: ws,
      gitBranch: "main",
      modelLabel: "anthropic/claude-sonnet-4-6",
      thinkingLabel: "high",
      contextPct: 14,
      totalTokens: 1200,
      costUsd: 0.0125
    ), 80)
    check frame.len == 5
    let footer = stripAnsi(frame[^1])
    check "▪ auto" in footer
    check "claude-sonnet-4-6:high" in footer
    check "$" notin footer

    # Submit expands paste marker and persists history
    let subOpt = ed.handleKeyEvent(KeyEvent(kind: kkEnter))
    check subOpt.isSome
    check subOpt.get.kind == eokSubmit
    check "你好世界 @src/main.nim \nlineA\nlineB\nlineC\nlineD\nlineE" == subOpt.get.text
    check subOpt.get.displayText == subOpt.get.text
    check fileExists(histFile)

    # Reload history in a fresh editor and navigate Up
    let ed2 = newInputEditor(workspaceRoot = ws, historyFile = histFile, commands = cmds)
    discard ed2.handleKeyEvent(KeyEvent(kind: kkUp))
    check "lineE" in ed2.currentText()

  test "Submitting a folded multiline paste echoes the original prompt rows":
    let ed = newInputEditor()
    ed.setText("说明：")
    discard ed.handleKeyEvent(KeyEvent(kind: kkPaste, text: "第一行\r\n\r\n第三行\r\n末行"))
    check "[paste #" in ed.currentText()
    let submitted = ed.handleKeyEvent(KeyEvent(kind: kkEnter))
    require submitted.isSome and submitted.get.kind == eokSubmit
    check submitted.get.text == "说明：第一行\n\n第三行\n末行"
    check renderUserPromptBlock(submitted.get.displayText, 40) ==
      @["  说明：第一行", "  ", "  第三行", "  末行", ""]

  test "An initial ASCII bang switches the dock to Bash mode without moving the caret":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)
    let ed = newInputEditor(workspaceRoot = getTempDir())
    let status = EditorStatusInfo()
    discard ed.handleKeyEvent(KeyEvent(kind: kkChar, text: "!"))
    var caret: EditorCaret
    let single = renderEditorFrame(ed, status, 40, caret = addr caret)
    check "Bash" in stripAnsi(single[0])
    check single[0] == styleTool("  Bash")
    check styleTool("$ ") in single[2]
    check caret == (2, 3)
    check ed.handleKeyEvent(KeyEvent(kind: kkEnter)).isNone
    check ed.currentText() == "!"

    discard ed.handleKeyEvent(KeyEvent(kind: kkChar, text: "!"))
    check "Local only" in stripAnsi(renderEditorFrame(ed, status, 40)[0])
    discard ed.handleKeyEvent(KeyEvent(kind: kkBackspace))
    check "Local only" notin stripAnsi(renderEditorFrame(ed, status, 40)[0])
    discard ed.handleKeyEvent(KeyEvent(kind: kkEscape))
    check ed.currentText().len == 0
    check "Bash" notin stripAnsi(renderEditorFrame(ed, status, 40)[0])

    let pasted = "!!echo one\necho two\necho three\necho four"
    discard ed.handleKeyEvent(KeyEvent(kind: kkPaste, text: pasted))
    check "Local only" in stripAnsi(renderEditorFrame(ed, status, 40)[0])
    check ed.handleKeyEvent(KeyEvent(kind: kkEnter)).get.text == pasted
    ed.setText("中文！ Keep this punctuation!")
    check "Bash" notin stripAnsi(renderEditorFrame(ed, status, 40)[0])
    ed.setText("！echo literal")
    check "Bash" notin stripAnsi(renderEditorFrame(ed, status, 40)[0])

  test "Reverse history search recalls older Unicode matches and preserves the draft on cancel":
    let ed = newInputEditor(workspaceRoot = getTempDir())
    ed.appendEditorHistory("first 中文\nfollow-up")
    ed.appendEditorHistory("unrelated")
    ed.appendEditorHistory("latest 中文")
    ed.setText("unsent draft")
    discard ed.handleKeyEvent(KeyEvent(kind: kkLeft))
    let cursor = ed.cursorCol
    let query = KeyEvent(kind: kkPaste, text: "中文")
    let search = KeyEvent(kind: kkCtrlR)
    discard ed.handleKeyEvent(search)
    discard ed.handleKeyEvent(query)
    check "latest 中文" in stripAnsi(renderEditorFrame(ed, EditorStatusInfo(), 65)[0])
    discard ed.handleKeyEvent(search)
    check "first 中文 follow-up" in stripAnsi(renderEditorFrame(ed, EditorStatusInfo(), 65)[0])
    discard ed.handleKeyEvent(KeyEvent(kind: kkEscape))
    check not ed.searchingHistory()
    check ed.currentText() == "unsent draft" and ed.cursorCol == cursor

    discard ed.handleKeyEvent(search)
    discard ed.handleKeyEvent(query)
    discard ed.handleKeyEvent(search)
    check ed.handleKeyEvent(KeyEvent(kind: kkEnter)).isNone
    check ed.currentText() == "first 中文\nfollow-up"
    check ed.handleKeyEvent(KeyEvent(kind: kkEnter)).get.text == "first 中文\nfollow-up"

  test "Short terminals keep the active editor row and autocomplete within the dock":
    let ed = newInputEditor()
    let draft = "start\n" & "你好\n".repeat(10) & "finish"
    ed.setText(draft)
    let status = EditorStatusInfo(modelLabel: "local-model", queuedMessages: @["first", "second", "third"])

    let bottom = renderEditorFrame(ed, status, 22, maxRows = 6)
    check bottom.len == 6
    check "finish" in stripAnsi(bottom.join("\n"))
    check "local-model" in stripAnsi(bottom[^1])
    check "start" notin stripAnsi(bottom.join("\n"))

    ed.cursorLine = 0
    ed.cursorCol = 0
    let top = renderEditorFrame(ed, status, 22, maxRows = 6)
    check "start" in stripAnsi(top.join("\n"))
    check ed.currentText() == draft

    ed.setText("/model ")
    ed.acKind = ackModelArg
    ed.acItems = @[AutocompleteItem(display: "provider/very-long-model", description: "Very long model description")]
    let menu = renderEditorFrame(ed, status, 22, maxRows = 7)
    check menu.len <= 7
    check "queued messages" in stripAnsi(menu[0])
    check "provider/" in stripAnsi(menu[1])
    check stripAnsi(menu[^3]).startsWith("  /model")
    check "local-model" in stripAnsi(menu[^1])
    for line in menu:
      check visibleWidth(line) <= 22

  test "Follow-up reads the Pi shortcut and supports disabling it":
    let root = getTempDir() / ("niya_keys_" & $nowUnixMs())
    createDir(root)
    defer: removeDir(root)
    let path = root / "keybindings.json"
    let defaultKeys = when defined(windows): {kkCtrlQ} else: {kkAltEnter}
    check loadFollowUpKeys(root) == defaultKeys
    writeFile(path, """{"app.message.followUp": "ctrl+s"}""")
    check loadFollowUpKeys(root) == {kkCtrlS}
    writeFile(path, """{"app.message.followUp": ["alt+enter", "ctrl+q"]}""")
    check loadFollowUpKeys(root) == {kkCtrlQ, kkAltEnter}
    writeFile(path, """{"app.message.followUp": []}""")
    check loadFollowUpKeys(root) == {}
    writeFile(path, """{"app.message.followUp": "unknown"}""")
    check loadFollowUpKeys(root) == defaultKeys

  test "Streaming Markdown waits for a complete blank line before committing a paragraph":
    let renderer = newStreamMarkdownRenderer(48)
    let first = renderer.stepStreamMarkdown("Hello\n  ", 4)
    check first.committedLines.len == 0
    let second = renderer.stepStreamMarkdown("world\n\n", 4)
    check second.committedLines == @["Hello world", ""]
    check renderer.flushStreamMarkdown().len == 0

  test "Streaming Markdown commits oversized fences once and renders complete tables at their final width":
    let renderer = newStreamMarkdownRenderer(48)
    let code = "```text\n" & "line\n".repeat(12)
    let first = renderer.stepStreamMarkdown(code, 4)
    check first.committedLines.len > 0
    check first.activeTailLines.len == 4
    renderer.maxWidth = 32
    let second = renderer.stepStreamMarkdown("```\n", 4)
    check first.committedLines & second.committedLines == renderMarkdown(code & "```", 48) & @[""]
    check renderer.flushStreamMarkdown().len == 0

    let table = "| A | B |\n| --- | --- |\n" & "| one | two |\n".repeat(8)
    let partial = renderer.stepStreamMarkdown(table, 4)
    check partial.committedLines.len == 0
    check partial.activeTailLines.len == 4
    let lastRow = "| wider column | 三 |"
    let completed = renderer.stepStreamMarkdown(lastRow & "\n\n", 4)
    check completed.committedLines == renderMarkdown(table & lastRow, 32) & @[""]
    check renderer.flushStreamMarkdown().len == 0

  test "Markdown renderer: headings, CJK inline styles, snake_case safety, GFM tables, alerts, and code syntax":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)

    let mdDoc = """
<!-- hidden comment -->
# 架构概览

支持**中文加粗**、`inline_code`、~~删除线~~，且保留 snake_case_ident_name 不被斜体破坏。
详情见 [Pi Docs](https://example.com/docs)，或直接访问 https://example.com/test。

> [!WARNING]
> 请勿直接修改生成文件。

| 能力模块 | 状态 | 备注 |
| :--- | :---: | ---: |
| 输入框 Editor | 已完成 | UTF-8 + 补全 |
| Markdown 渲染 | 已完成 | 表格对齐 |

- [x] 支持任务列表勾选
- [ ] 待办事项演示

```nim
# Nim syntax highlight check
proc greet*(name: string): int =
  let count = 42
  echo "Hello " & name
  return count
```
"""
    let rendered = renderMarkdown(mdDoc, maxWidth = 76)
    let plainJoined = stripAnsi(rendered.join("\n"))

    check "hidden comment" notin plainJoined
    check "架构概览" in plainJoined
    check "snake_case_ident_name" in plainJoined
    check "☑ 支持任务列表勾选" in plainJoined
    check "☐ 待办事项演示" in plainJoined
    check "Warning" in plainJoined

    # Verify every row of the GFM box-drawn table has identical visible column width!
    var tableRowWidths: seq[int] = @[]
    for rline in rendered:
      let p = stripAnsi(rline)
      if p.startsWith("┌") or p.startsWith("├") or p.startsWith("└") or p.startsWith("│"):
        tableRowWidths.add(visibleWidth(rline))
    check tableRowWidths.len >= 5
    for w in tableRowWidths:
      check w == tableRowWidths[0]

    # Verify syntax highlighting emitted ANSI SGR escapes on `proc` and `"Hello "`
    var sawHighlightedProc = false
    for rline in rendered:
      if "greet" in rline and "\x1b[" in rline:
        sawHighlightedProc = true
    check sawHighlightedProc

suite "Fixed-layout transcript viewport (pinned dock, scrollback, sticky headers)":
  test "Conversation search includes pre-compaction text from the active branch":
    let sm = newSessionManager(getCurrentDir(), getTempDir(), persist = false)
    let text = "History line 000 " & repeat("背景 ", 60) & "历史 line 011 and more"
    let old = sm.appendMessage(newUserMessage(text))
    discard sm.appendMessage(newUserMessage("Inactive sibling"))
    check sm.branchTo(old)
    let kept = sm.appendMessage(newUserMessage("Current branch"))
    let tool = sm.appendMessage(newToolResultMessage("call-1", "edit",
      ToolOutput(content: @[textBlock("operation output")], diff: "+新内容")))
    let summary = sm.appendCompaction("Conversation summary", kept, 100)

    let items = conversationSearchItems(sm)
    require items.len == 4
    check items[0].entryId == summary
    check items[1].entryId == tool
    check "+新内容" in items[1].option.description
    check items[3].entryId == old
    check items[3].option.description == text
    let preview = searchExcerpt(text, searchTerms("历史 LINE 011"), 36)
    check "历史 line 011" in preview
    check visibleWidth(preview) <= 36
    check sm.leafId == summary

  test "Frame rows keep styling and links while discarding terminal operations":
    let noisy = "a\x1b[2Jb\x1b[?2026lc\x1b]0;title\x07d\x1bPpayload\x1b\\e\t\r\nf"
    check fitScreenRow(noisy, 20) == "abcde    f"
    check fitScreenRow("\x1b[31m中文", 20) == "\x1b[31m中文\x1b[0m"
    check fitScreenRow("\x1b]8;;https://example.com\x1b\\link", 20) ==
      "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x07"
    check fitScreenRow("\x1b]8;;bad\xC2\x9Ctitle\x07link", 20) == "link"
    check visibleWidth(fitScreenRow("\x1b[31m中文", 3)) == 2

  test "Tool completions use their own arguments and keep errors visible":
    let t = newTranscript()
    let vp = DockViewport(transcript: t, fullScreen: true, suspended: true)
    let emit = makeInteractiveEventPrinter(false, vp)
    emit(AgentEvent(kind: aekToolStart, toolCallId: "a", toolName: "edit", toolArgs: %*{"path": "a.nim"}))
    emit(AgentEvent(kind: aekToolStart, toolCallId: "b", toolName: "read", toolArgs: %*{"path": "b.nim"}))
    check t.lines.len == 0
    emit(AgentEvent(kind: aekToolEnd, endToolCallId: "b", endToolName: "read",
      toolOutput: ToolOutput(isError: true, content: @[textBlock("Missing file")])))
    emit(AgentEvent(kind: aekToolEnd, endToolCallId: "a", endToolName: "edit",
      toolOutput: ToolOutput(diff: "--- a/a.nim\n+++ b/a.nim\n@@ -1 +1,2 @@\n-old\n+new\n+line")))
    check stripAnsi(t.lines[0]) == "  ✗ Explored 1 file (b.nim) failed"
    check stripAnsi(t.lines[1]) == "  ✗ Read · b.nim"
    check stripAnsi(t.lines[2]).strip() == "Missing file"
    check "Edited 1 file (a.nim)" in stripAnsi(t.lines[3])
    check t.toggleCollapsibleBlock()
    check stripAnsi(t.lines[4]) == "  ✓ Edit · a.nim +2 −1"

  test "Batch progress uses declaration order and failures survive subsequent successes":
    let t = newTranscript()
    let vp = DockViewport(transcript: t, fullScreen: true, suspended: true)
    let emit = makeInteractiveEventPrinter(false, vp)
    for name in ["first", "missing", "last"]:
      emit(AgentEvent(kind: aekToolStart, toolCallId: name, toolName: "read", toolArgs: %*{"path":name}))
    check "0/3 done" in stripAnsi(vp.currentWorkingStatus())
    check "first" in stripAnsi(vp.currentWorkingStatus())
    emit(AgentEvent(kind: aekToolEnd, endToolCallId: "first", endToolName: "read"))
    check "1/3 done" in stripAnsi(vp.currentWorkingStatus())
    emit(AgentEvent(kind: aekToolEnd, endToolCallId: "missing", endToolName: "read",
      toolOutput: ToolOutput(isError: true, content: @[textBlock("Permission denied")])))
    check "2/3 done" in stripAnsi(vp.currentWorkingStatus())
    emit(AgentEvent(kind: aekToolEnd, endToolCallId: "last", endToolName: "read"))
    check "done" notin stripAnsi(vp.currentWorkingStatus())
    check "1 failed" in stripAnsi(t.lines[0])
    check "Permission denied" in stripAnsi(t.lines.join("\n"))

  test "Long tool errors wrap and retain their retry hint":
    let t = newTranscript()
    let vp = DockViewport(transcript: t, fullScreen: true, suspended: true)
    let emit = makeInteractiveEventPrinter(false, vp)
    let cols = terminalSize().cols
    let message = repeat("文件 contents differed. ", max(1, cols div 12)) & "Retry with a unique anchor."
    emit(AgentEvent(kind: aekToolStart, toolCallId: "edit", toolName: "edit", toolArgs: %*{"path": "demo.txt"}))
    emit(AgentEvent(kind: aekToolEnd, endToolCallId: "edit", endToolName: "edit",
      toolOutput: ToolOutput(isError: true, content: @[textBlock(message)])))
    discard t.toggleCollapsibleBlock()
    require t.lines.len > 3
    var details: seq[string]
    for row in t.lines[2 .. ^1]:
      check visibleWidth(row) < cols
      details.add(stripAnsi(row).strip())
    check "Retry with a unique anchor." in details.join(" ")

  test "Submitted user rows fill the current width and preserve literal prompt symbols":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)
    let t = newTranscript()
    discard t.beginSegment(segUser, "第一行")
    t.addLines(renderUserPromptBlock("第一行\n\n❯ 原文", 20))
    check t.totalLines() == 4
    for width in [12, 35]:
      let history = t.renderHistory(width, 4)
      for i, expected in ["第一行", "", "❯ 原文"]:
        check stripAnsi(history[i]).strip() == expected
        check history[i].startsWith("\x1b[" & fg(AmberToken.text) & ";" & bg(AmberToken.surface) & "m")
        check history[i].endsWith("\x1b[0m")
        check visibleWidth(history[i]) == width
      check history[^1] == ""

  test "A user prompt bar is separated from the previous turn's receipt":
    let t = newTranscript()
    discard t.beginSegment(segAssistant)
    t.addLines(@["  answer", ""])
    let noticeSeg = t.beginSegment(segNotice)
    t.addLines(@["  ↳ ↑1.2k · ↓898 · 6.1s"])
    # The separator joins the block that already ended, not the user segment,
    # so the pinned header still starts at the gray bar.
    t.separateUserBlock()
    check t.lines == @["  answer", "", "  ↳ ↑1.2k · ↓898 · 6.1s", ""]
    check t.lineSeg[^1] == noticeSeg
    let userSeg = t.beginSegment(segUser, "问题")
    t.addLines(renderUserPromptBlock("问题", 20))
    check t.segStart[userSeg] == 4
    check stripAnsi(t.lines[t.segStart[userSeg]]).strip() == "问题"
    # A block that already ends in a blank row gains no second blank.
    t.separateUserBlock()
    t.separateUserBlock()
    check t.lines.len == 6

  test "Transcript pins the owning message header while scrolled":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)

    let t = newTranscript()
    discard t.beginSegment(segNotice, "banner")
    t.addLines(["banner 1", "banner 2", "banner 3"])
    discard t.beginSegment(segUser, "first question")
    for i in 0 ..< 10:
      t.addLines(["q" & $i])
    discard t.beginSegment(segAssistant, "model-x")
    for i in 0 ..< 30:
      t.addLines(["a" & $i])
    check t.totalLines() == 43

    # Following the live tail pins the turn's user prompt above the clipped reply.
    check t.atBottom()
    let bottom = t.renderHistory(60, 10)
    check bottom.len == 10
    check "first question" in stripAnsi(bottom[0])
    check "assistant" notin stripAnsi(bottom[0])
    check "model-x" notin stripAnsi(bottom[0])
    check bottom[0].startsWith("\x1b[" & fg(AmberToken.text) & ";" & bg(AmberToken.surface) & "m")
    check "─" notin stripAnsi(bottom[0])
    check "End" notin stripAnsi(bottom[0])
    check "a29" in stripAnsi(bottom[^1])

    # Scrolled into the assistant message: the same prompt stays pinned, with
    # no border rules and no assistant/model label.
    t.scrollBy(13)
    check not t.atBottom()
    let scrolled = t.renderHistory(60, 10)
    check scrolled.len == 10
    check "first question" in stripAnsi(scrolled[0])
    check "assistant" notin stripAnsi(scrolled[0])
    check "model-x" notin stripAnsi(scrolled[0])
    check "lines above" in stripAnsi(scrolled[0])
    check "End ⇣" in stripAnsi(scrolled[0])
    check "─" notin stripAnsi(scrolled[0])
    check stripAnsi(scrolled[1]).strip().endsWith("a8")

    # Scrolled into the user message itself: the prompt echo remains pinned.
    t.scrollBy(12)
    let userView = t.renderHistory(60, 10)
    check stripAnsi(userView[0]).startsWith("  first question")
    check "assistant" notin stripAnsi(userView[0])
    check stripAnsi(userView[1]).strip().endsWith("q6")

    # Clamped at both ends and recoverable with End.
    t.scrollBy(10_000)
    check t.scrollUp == t.totalLines() - 10
    let top = t.renderHistory(60, 10)
    check top[0] == "banner 1"
    check stripAnsi(top[^1]).strip() == "q6"
    t.scrollBy(3)
    check t.renderHistory(60, 10) == top
    t.scrollBy(-3)
    check t.renderHistory(60, 10) != top
    t.scrollToBottom()
    check t.atBottom()
    check "a29" in stripAnsi(t.renderHistory(60, 10)[^1])

    for row in scrolled:
      check visibleWidth(row) <= 60

  test "Pinned echo shows the full prompt instead of the short segment title":
    let t = newTranscript()
    let prompt = "检查" & repeat("完整用户消息", 20)
    discard t.beginSegment(segUser, "short title", prompt = prompt)
    discard t.beginSegment(segAssistant, "model")
    for i in 0 ..< 30:
      t.addLines(["a" & $i])
    discard t.renderHistory(60, 10)
    t.scrollBy(5)
    let header = stripAnsi(t.renderHistory(60, 10)[0])
    check "short title" notin header
    check "检查" in header
    check "…" in header
    check visibleWidth(header) == 60

  test "History stays filled at the top when the viewport grows":
    let t = newTranscript()
    for i in 0 ..< 20:
      t.addLines(["line " & $i])
    discard t.renderHistory(60, 5)
    t.scrollToTop()
    check t.renderHistory(60, 5)[^1] == "line 4"

    let taller = t.renderHistory(60, 8)
    check taller[0] == "line 0"
    check taller[^1] == "line 7"
    check t.scrollUp == 12

    let allHistory = t.renderHistory(60, 24)
    t.scrollBy(3)
    check t.atBottom()
    check t.renderHistory(60, 24) == allHistory

  test "Sticky headers fit narrow terminals and leave room for transcript text":
    let t = newTranscript()
    discard t.beginSegment(segAssistant, "model")
    for i in 0 ..< 20:
      t.addLines(["line " & $i])
    discard t.renderHistory(19, 4)
    t.scrollBy(3)
    let frame = t.renderHistory(19, 4)
    check "assistant" in stripAnsi(frame[0])
    check visibleWidth(frame[0]) <= 19
    check frame[^1] == "line 16"
    check t.renderHistory(19, 1) == @["line 16"]

  test "New rows keep a scrolled-up view anchored instead of yanking it to the tail":
    let t = newTranscript()
    discard t.beginSegment(segAssistant, "model")
    for i in 0 ..< 40:
      t.addLines(["line" & $i])
    t.scrollBy(20)
    let before = t.renderHistory(80, 10)
    t.addLines(["fresh1", "fresh2"])
    let after = t.renderHistory(80, 10)
    check before == after
    t.setTail(["tail1", "tail2"])
    check t.renderHistory(80, 10) == after

  test "composeScreen pins the input box and status line to the bottom rows":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)

    let t = newTranscript()
    discard t.beginSegment(segUser, "hello")
    for i in 0 ..< 40:
      t.addLines(["transcript " & $i])
    let ed = newInputEditor()
    ed.setText("draft prompt")
    let status = EditorStatusInfo(modelLabel: "local-model", contextPct: 12, contextWindow: 200000)

    let frame = t.composeScreen(ed, status, 70, 16)
    check frame.len == 16
    let tail = stripAnsi(frame[^1])
    check "local-model" in tail
    check "▪ auto" in tail
    check "ctx 12%" in tail
    check stripAnsi(frame[^3]).strip() == "draft prompt"
    for row in frame[^4 .. ^2]:
      check row.startsWith("\x1b[" & fg(AmberToken.text) & ";" & bg(AmberToken.surface) & "m")
      check visibleWidth(row) == 69
    check stripAnsi(frame[^4]).strip().len == 0
    check frame[^4] == frame[^2]
    check "transcript 39" in stripAnsi(frame[^5])
    for row in frame:
      check visibleWidth(row) <= 69

    var active = status
    active.workingStatus = "• Thinking (15s · Esc to interrupt)"
    active.inputTokens = 1200
    active.outputTokens = 340
    let working = t.composeScreen(ed, active, 70, 16)
    check working.len == frame.len
    check stripAnsi(working[^5]).strip() == active.workingStatus
    check working[^4 .. ^2] == frame[^4 .. ^2]
    check "ctx 12%" in stripAnsi(working[^1])
    check "↑1.2k ↓340 tok" in stripAnsi(working[^1])
    check "transcript 39" in stripAnsi(working[^6])
    let short = t.composeScreen(ed, active, 22, 6)
    check short.len == 6
    check "draft prompt" in stripAnsi(short[^2])
    check "local-model" in stripAnsi(short[^1])
    for row in short:
      check visibleWidth(row) <= 21

  test "Unified status line mirrors mote/jig/ris and degrades by width":
    let ed = newInputEditor()
    let status = EditorStatusInfo(
      modeLabel: "auto",
      cwd: "/workspace/project",
      gitBranch: "main",
      modelLabel: "deepseek-flash",
      thinkingLabel: "high",
      contextPct: 12,
      contextWindow: 200000,
      inputTokens: 12000,
      outputTokens: 3400,
      costUsd: 0.1234,
      runningShellTasks: 2
    )
    let full = stripAnsi(renderEditorFrame(ed, status, 120)[^1])
    check "▪ auto" in full
    check "deepseek-flash:high" in full
    check "/workspace/project (main)" in full
    check "2 bg" in full
    check "ctx 12%" in full
    check "↑12k ↓3.4k tok" in full
    check "$" notin full

    var yolo = status
    yolo.modeLabel = "yolo"
    check "▪ yolo" in stripAnsi(renderEditorFrame(ed, yolo, 120)[^1])
    var plan = status
    plan.modeLabel = "plan"
    check "▪ plan" in stripAnsi(renderEditorFrame(ed, plan, 120)[^1])

    for width in [120, 80, 60, 50, 40, 30]:
      for row in renderEditorFrame(ed, status, width):
        check visibleWidth(row) <= width
      let footer = stripAnsi(renderEditorFrame(ed, status, width)[^1])
      check "▪ auto" in footer
      check "deepseek-flash:high" in footer
    let medium = stripAnsi(renderEditorFrame(ed, status, 50)[^1])
    check "ctx 12%" in medium
    check "↑" notin medium
    let minimal = stripAnsi(renderEditorFrame(ed, status, 30)[^1])
    check "▪ auto" in minimal

  test "Screen selection copies displayed Chinese, combining marks, and draft text without ANSI":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)
    let selection = ScreenSelection(anchor: (1, 4), head: (0, 3))
    var frame = @["  " & styleCyan("中e\u0301") & " ", "draft followed by other text"]
    check frame.selectedText(selection, (-1, -1)) == "中e\u0301\ndraft"
    frame.highlightSelection(selection)
    check frame[0].contains("\x1b[22;27;" & fg(AmberToken.text) & ";" & bg(AmberToken.selectedBg) & "m")
    check frame.selectedText(selection, (-1, -1)) == "中e\u0301\ndraft"

    setColorsEnabled(false)
    let draft = @["  in▏put"]
    let wholeDraft = ScreenSelection(anchor: (0, 2), head: (0, 7))
    check draft.selectedText(wholeDraft, (0, 4)) == "input"

  test "Holding either drag edge scrolls across pages and copies the same transcript range":
    let t = newTranscript()
    discard t.beginSegment(segAssistant, "model")
    t.addLines(["xx开始", "one", "", "three", "four", "\x1b[31mfive\x1b[0m",
                "six", "seven", "eight", "结束xx"])
    const expected = "开始\none\n\nthree\nfour\nfive\nsix\nseven\neight\n结束"
    for upwards in [true, false]:
      var frame = t.renderHistory(40, 4)
      var view = t.historyView()
      let anchor = if upwards: view.historyPoint((3, 3)) else: view.historyPoint((0, 2))
      let pointer: ScreenPoint = if upwards: (0, 2) else: (5, 3)
      let direction = if upwards: 1 else: -1
      for tick in 1 .. 6:
        let previous = t.scrollUp
        check not t.scrollForDrag(view, 2)
        check t.scrollForDrag(view, pointer.row)
        check t.scrollUp == previous + direction
        frame = t.renderHistory(40, 4)
        view = t.historyView()
      check not t.scrollForDrag(view, pointer.row)
      let selection = ScreenSelection(anchor: anchor, head: view.historyPoint(pointer))
      check t.selectedHistoryText(selection, 40, view, frame) == expected

  test "paintDiff only repaints changed rows":
    let prevColors = colorsActive()
    setColorsEnabled(false)
    defer: setColorsEnabled(prevColors)
    let frame = @["alpha", "beta", "gamma"]
    check paintDiff(frame, frame) == ""
    check paintDiff(@["alpha", "BETA", "gamma"], frame) == "\x1b[2;1Hbeta\x1b[K"
    check paintDiff(@["alpha"], frame) == "\x1b[1;1Halpha\x1b[K\x1b[2;1Hbeta\x1b[K\x1b[3;1Hgamma\x1b[K"
    check paintDiff(frame, frame, fullRepaint = true).count("\x1b[") == 6

  test "paintDiff performs intra-row single-span updates and respects wide chars and SGR":
    let prevColors = colorsActive()
    setColorsEnabled(false)
    defer: setColorsEnabled(prevColors)
    # Appending to the tail of a row only writes from the appended column onward.
    let appended = paintDiff(@["hello world"], @["hello world!!!"])
    check appended == "\x1b[1;12H!!!"
    # Editing a single character in the middle only rewrites that column without erasing the tail.
    let midEdit = paintDiff(@["hello world"], @["hello World"])
    check midEdit == "\x1b[1;7HW"
    # Shortening a row erases the old tail from the new end column.
    let shortened = paintDiff(@["hello world"], @["hello"])
    check shortened == "\x1b[1;6H\x1b[K"
    # Replacing a wide CJK character rewrites the full 2-column glyph cleanly.
    let cjk = paintDiff(@["ab汉cd"], @["ab中cd"])
    check cjk == "\x1b[1;3H中"
    # Rewriting a styled middle character re-declares SGR at span start and resets at span end.
    let styled = paintDiff(@["ab\x1b[31mcd\x1b[0mef"], @["ab\x1b[31mcD\x1b[0mef"])
    check styled == "\x1b[1;4H\x1b[31mD\x1b[0m"
    # OSC 8 hyperlink rows safely fall back to full-row repaint.
    let oscOld = "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\ a"
    let oscNew = "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\ b"
    check paintDiff(@[oscOld], @[oscNew]).startsWith("\x1b[1;1H")

    # Extended truecolor/256-color SGR payloads containing 0 or 49 must not be
    # misclassified as background resets (e.g., light-theme accent 38;2;130;86;0).
    check not sgrResetsBackground("38;2;130;86;0")
    check not sgrResetsBackground("38;5;0")
    check not sgrResetsBackground("48;5;49")
    check not sgrResetsBackground("38:2::130:86:0")
    check not sgrResetsBackground("4:0")
    check sgrResetsBackground("")
    check sgrResetsBackground("0")
    check sgrResetsBackground("49")
    check sgrResetsBackground("38;2;130;86;0;49")
    check sgrResetsBackground("38;5;49;0")

    setColorsEnabled(true)
    let accentSeq = "\x1b[38;2;130;86;0m"
    let painted = paintCanvasRow(accentSeq & "Niya\x1b[0m ok")
    # The accent sequence must stay directly before "Niya" (not overwritten by base text fg).
    check (accentSeq & "Niya") in painted
    # Intra-row diffing must remain active on rows carrying 38;2;130;86;0.
    let brandOld = accentSeq & "Niya\x1b[0m step 1"
    let brandNew = accentSeq & "Niya\x1b[0m step 2"
    let brandDiff = paintDiff(@[brandOld], @[brandNew])
    check "\x1b[1;11H" in brandDiff
    check not brandDiff.startsWith("\x1b[1;1H")

  test "The native caret follows the visible editor row and wide characters":
    let t = newTranscript()
    let ed = newInputEditor()
    let status = EditorStatusInfo(workingStatus: "Thinking (0s)")
    var caret: EditorCaret

    discard t.composeScreen(ed, status, 22, 16, addr caret)
    check caret == (13, 2)
    ed.setText("汉".repeat(12))
    let wrapped = t.composeScreen(ed, status, 22, 16, addr caret)
    check caret == (13, 8)
    check "汉汉汉" in stripAnsi(wrapped[caret.row])
    ed.cursorCol = "汉".len
    discard t.composeScreen(ed, status, 22, 16, addr caret)
    check caret == (12, 4)

  test "paintDiff shifts matching history rows while leaving the dock in place":
    let prevColors = colorsActive()
    setColorsEnabled(false)
    defer: setColorsEnabled(prevColors)
    let before = @["header", "one", "two", "three", "four", "five", "dock"]
    let after = @["header", "two", "three", "four", "five", "six", "dock"]
    check paintDiff(before, after, historyRows = 6, scrollRows = 1) ==
      "\x1b[0m\x1b[2;6r\x1b[1S\x1b[r\x1b[6;1Hsix\x1b[K"
    check paintDiff(after, before, historyRows = 6, scrollRows = -1) ==
      "\x1b[0m\x1b[2;6r\x1b[1T\x1b[r\x1b[2;1Hone\x1b[K"
    var edited = after
    edited[2] = "different"
    check paintDiff(before, edited, historyRows = 6, scrollRows = 1) ==
      paintDiff(before, edited)
    let repeated = @["header", "same", "same", "same", "same", "same", "dock"]
    check paintDiff(repeated, repeated, historyRows = 6, scrollRows = 1) == ""

  test "Unsafe hyperlink targets cannot emit terminal commands":
    let old = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(old)
    for url in ["https://example.org/\x07\x1b]52;c;bad\x07", "https://example.org/\xc2\x9c"]:
      check styleHyperlink(url, "link") == "link"

suite "Native Gemini Streaming Provider, Prompt Templates, Fuzzy Edit, and RPC":
  test "Google Gemini (:streamGenerateContent?alt=sse) SSE streaming and thoughtSignature replay":
    let tmp = getTempDir() / ("niya_gem_" & $nowUnixMs())
    createDir(tmp / "ws")
    defer: removeDir(tmp)

    var gemBodies: seq[JsonNode] = @[]
    var gemTurn = 0
    let validB64Sig = "R2VtaW5pVGhvdWdodFNpZzEyMzQ=" # 28 chars (multiple of 4, valid base64)

    let mockGemTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc gemTurn
      check ":streamGenerateContent?alt=sse" in url
      check headers["x-goog-api-key"] == "AIzaSyTestKey"
      gemBodies.add(parseJson(body))
      if gemTurn == 1:
        onLine("""data: {"candidates":[{"content":{"role":"model","parts":[{"thought":true,"text":"Planning ls call.","thoughtSignature":"""" & validB64Sig & """"},{"functionCall":{"id":"gcall_1","name":"ls","args":{"path":"."}},"thoughtSignature":"""" & validB64Sig & """"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":60,"candidatesTokenCount":15,"thoughtsTokenCount":10,"totalTokenCount":85}}""")
        return HttpStreamResponse(statusCode: 200)
      else:
        onLine("""data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Gemini 3 works!"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":95,"candidatesTokenCount":8,"totalTokenCount":103}}""")
        return HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp / "ws", tmp / "agent")
    let provReg = newProviderRegistry(cfg, mockGemTransport)
    let toolReg = newToolRegistry(DefaultBuiltInTools)
    let mcpMgr = McpManager(servers: initOrderedTable[string, McpServerSession](), diagnostics: @[], workspaceRoot: tmp / "ws")
    let sess = newSessionManager(tmp / "ws", tmp / "sessions", persist = false)
    let (gemModel, _) = provReg.resolveModel(cfg, "google/gemini-3-flash-preview", cliApiKey = "AIzaSyTestKey")

    let rt = newAgentRuntime(
      cfg = cfg,
      providerRegistry = provReg,
      toolRegistry = toolReg,
      mcpManager = mcpMgr,
      skills = @[],
      security = newSecurityPolicy(tmp / "ws", tmp / "agent"),
      session = sess,
      initialModel = gemModel,
      thinkingLevel = tlHigh,
      cliApiKey = "AIzaSyTestKey"
    )

    let reply = rt.runPrompt("Run ls")
    check reply.stopReason == srStop
    check collectText(reply.assistantBlocks) == "Gemini 3 works!"
    check gemBodies.len == 2
    check gemBodies[0]["generationConfig"]["thinkingConfig"]["thinkingLevel"].getStr() == "HIGH"
    let replayedModelParts = gemBodies[1]["contents"][1]["parts"]
    check replayedModelParts[0]["thought"].getBool() == true
    check replayedModelParts[0]["thoughtSignature"].getStr() == validB64Sig
    check replayedModelParts[1]["functionCall"]["id"].getStr() == "gcall_1"
    check replayedModelParts[1]["thoughtSignature"].getStr() == validB64Sig

  test "Prompt templates ($1, $@, ${2:-default}, ${@:2}), fuzzy edit fallback, and session tree + HTML/MD export":
    let root = getTempDir() / ("niya_tpl_" & $nowUnixMs())
    let ws = root / "ws"
    let agentDir = root / "agent"
    createDir(ws / ".niya" / "prompts")
    createDir(agentDir)
    defer: removeDir(root)

    writeFile(ws / ".niya" / "prompts" / "audit.md", """---
description: Security and style audit template
argument-hint: <file> [severity]
---
Audit target: $1 (severity=${2:-high})
Extra flags: ${@:3}
All args: $@""")

    let (tpls, diags) = discoverPromptTemplates(ws, agentDir, projectTrusted = true)
    check diags.len == 0
    check tpls.len == 1
    check tpls[0].name == "audit"
    check tpls[0].argumentHint == "<file> [severity]"

    let expandedDefault = expandPromptTemplateCommand("/audit \"src/main.nim\"", tpls)
    check expandedDefault.isSome
    check "Audit target: src/main.nim (severity=high)" in expandedDefault.get

    let expandedFull = expandPromptTemplateCommand("/audit src/a.nim critical --fast --strict", tpls)
    check expandedFull.isSome
    check "severity=critical" in expandedFull.get
    check "Extra flags: --fast --strict" in expandedFull.get

    # Fuzzy `edit` test: file has trailing spaces, smart quotes, em-dash, UTF-8 BOM, and CRLF
    let fuzzyPath = ws / "fuzzy.txt"
    writeFile(fuzzyPath, "\xEF\xBB\xBFkeep_top = 1\r\nmsg = “hello — world”   \r\nkeep_bottom = 2\r\n")
    let reg = newToolRegistry(DefaultBuiltInTools)
    let ctx = ToolContext(cwd: ws, settings: defaultSettings(),
      security: newSecurityPolicy(ws, agentDir, smYolo), abort: newAbortFlag())
    let editRes = reg.invokeTool("edit", %*{
      "path": "fuzzy.txt",
      "edits": [{ "oldText": "msg = \"hello - world\"", "newText": "msg = \"updated cleanly\"" }]
    }, ctx)
    check not editRes.isError
    let afterBytes = readFile(fuzzyPath)
    check afterBytes == "\xEF\xBB\xBFkeep_top = 1\r\nmsg = \"updated cleanly\"\r\nkeep_bottom = 2\r\n"

    # Session tree items, fork, and HTML/Markdown export
    let sm = newSessionManager(ws, root / "sessions", persist = true, sessionName = "Export Demo")
    defer: sm.close()
    let u1 = sm.appendMessage(newUserMessage("First question"))
    discard sm.appendMessage(AgentMessage(role: mrAssistant, timestampMs: nowUnixMs(), provider: "deepseek", model: "deepseek-v4-pro", assistantBlocks: @[textBlock("First answer")]))
    check sm.branchTo(u1)
    discard sm.appendMessage(AgentMessage(role: mrAssistant, timestampMs: nowUnixMs(), provider: "anthropic", model: "claude-sonnet-4-6", assistantBlocks: @[textBlock("Branched second answer")]))

    let treeItems = sm.buildSessionTreeItems()
    check treeItems.len >= 4
    let forked = sm.forkSessionAtEntry(sm.leafId, root / "sessions")
    check forked.id != sm.id
    let htmlPath = sm.exportSessionToFile(ws / "out.html")
    let mdPath = sm.exportSessionToFile(ws / "out.md")
    check fileExists(htmlPath)
    check fileExists(mdPath)
    check "Branched second answer" in readFile(htmlPath)
    check "Branched second answer" in readFile(mdPath)

  test "Headless `niya --mode rpc` E2E over stdin/stdout JSONL":
    let pythonExe = findExe("python3")
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    if defined(unitOnly) or pythonExe.len == 0 or not fileExists(niyaBin):
      skip()
    else:
      let root = getTempDir() / ("niya_rpc_" & $nowUnixMs())
      let agentDir = root / "agent"
      let ws = root / "ws"
      createDir(agentDir / "prompts")
      createDir(ws)
      defer: removeDir(root)

      writeFile(agentDir / "prompts" / "pingtpl.md", "Say pong to $1")
      let portFile = root / "rpc_port.txt"
      let srvPy = root / "rpc_mock_llm.py"
      writeFile(srvPy, """
import http.server, json, socketserver, sys, time
from pathlib import Path

port_file = sys.argv[1]

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}
        user_txt = ""
        for m in body.get("messages", []):
            if m.get("role") == "user":
                user_txt = str(m.get("content", ""))
        if user_txt == "hold-for-abort":
            Path(port_file + ".active").touch()
            time.sleep(3)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        chunk = {"choices": [{"delta": {"content": "RPC_REPLY:" + user_txt}, "finish_reason": "stop"}], "usage": {"prompt_tokens": 12, "completion_tokens": 5, "total_tokens": 17}}
        self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode("utf-8"))
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()

with socketserver.TCPServer(("127.0.0.1", 0), Handler) as httpd:
    with open(port_file, "w") as f:
        f.write(str(httpd.server_address[1]))
    httpd.serve_forever()
""")
      let srvProc = startProcess(pythonExe, args = @["-u", srvPy, portFile], options = {poUsePath})
      defer:
        try:
          srvProc.terminate()
          discard srvProc.waitForExit(1000)
          srvProc.close()
        except CatchableError:
          discard

      var port = ""
      for _ in 0 ..< 50:
        if fileExists(portFile):
          port = readFile(portFile).strip()
          if port.len > 0: break
        sleep(40)
      check port.len > 0

      writeFile(agentDir / "models.json", """{
        "providers": {
          "rpcmock": {
            "baseUrl": "http://127.0.0.1:""" & port & """/v1",
            "api": "openai-completions",
            "apiKey": "rpc-key",
            "models": [{ "id": "rpc-model" }]
          }
        }
      }""")

      let rpcProc = startProcess(
        niyaBin,
        workingDir = ws,
        args = @["--mode", "rpc", "--no-mcp", "--model", "rpcmock/rpc-model", "--agent-dir", agentDir],
        options = {poUsePath}
      )
      defer:
        try: rpcProc.close() except CatchableError: discard

      let rpcInput = [
        """{"id":"1","type":"get_state"}""",
        """{"id":"2","type":"get_commands"}""",
        """{"id":"empty","type":"get_entries"}""",
        """{"id":"3","type":"prompt","message":"/pingtpl Alice"}""",
        """{"id":"4","type":"get_last_assistant_text"}""",
        """{"id":"5","type":"get_tree"}""",
        """{"id":"6","type":"get_browser_status"}""",
        """{"id":"7","type":"set_browser_config","mode":"profile","headed":true,"cdp":"9333"}""",
        """{"id":"8","type":"get_browser_status"}"""
      ].join("\n") & "\n"

      rpcProc.inputStream.write(rpcInput)
      rpcProc.inputStream.flush()
      rpcProc.inputStream.close()

      let rpcOut = readRpcOutput(rpcProc.outputStream)
      check rpcProc.waitForExit() == 0

      var sawState = false
      var sawPromptCmd = false
      var sawEmpty = false
      var sawAgentEnd = false
      var sawLastText = false
      var sawTree = false
      var sawBrowserStatus = false
      var sawBrowserConfig, sawFinalStatus = false
      for line in rpcOut.splitLines():
        let t = line.strip()
        if t.len == 0: continue
        let j = parseJson(t)
        if j{"id"}.getStr("") == "1" and j{"success"}.getBool():
          check j["data"]["model"]["id"].getStr() == "rpc-model"
          sawState = true
        elif j{"id"}.getStr("") == "2" and j{"success"}.getBool():
          if "pingtpl" in $j["data"]["commands"]:
            sawPromptCmd = true
        elif j{"id"}.getStr("") == "empty" and j{"success"}.getBool():
          check j["data"] == %*{"entries": [], "leafId": nil}
          sawEmpty = true
        elif j{"type"}.getStr("") == "agent_end":
          sawAgentEnd = true
        elif j{"id"}.getStr("") == "4" and j{"success"}.getBool():
          check j["data"]["text"].getStr() == "RPC_REPLY:Say pong to Alice"
          sawLastText = true
        elif j{"id"}.getStr("") == "5" and j{"success"}.getBool():
          let tree = j["data"]["tree"]
          check tree.len == 1
          check tree[0]["entry"]["message"]["role"].getStr() == "user"
          check tree[0]["children"][0]["entry"]["id"] == j["data"]["leafId"]
          sawTree = true
        elif j{"id"}.getStr("") == "6" and j{"success"}.getBool():
          check j["data"]["mode"].getStr() == "auto-connect"
          sawBrowserStatus = true
        elif j{"id"}.getStr("") == "7" and j{"success"}.getBool():
          check j["data"]["mode"].getStr() == "profile"
          check j["data"]["headed"].getBool()
          check j["data"]["cdp"].getStr() == "9333"
          sawBrowserConfig = true
        elif j{"id"}.getStr("") == "8" and j{"success"}.getBool():
          sawFinalStatus = true
          check j["data"]["mode"].getStr() == "profile"

      check sawState
      check sawPromptCmd
      check sawEmpty
      check sawAgentEnd
      check sawLastText
      check sawTree
      check sawBrowserStatus
      check sawBrowserConfig
      check sawFinalStatus
      check parseJson(readFile(agentDir / "settings.json"))["browser"]["mode"].getStr() == "profile"
      check "\"type\":\"message_start\"" in rpcOut
      check "\"type\":\"message_update\"" in rpcOut
      check "\"type\":\"message_end\"" in rpcOut
      check "\"type\":\"agent_settled\"" in rpcOut

      let liveRpc = startProcess(
        niyaBin,
        workingDir = ws,
        args = @["--mode", "rpc", "--no-session", "--no-mcp", "--model", "rpcmock/rpc-model", "--agent-dir", agentDir],
        options = {poUsePath}
      )
      defer:
        try: liveRpc.close() except CatchableError: discard

      liveRpc.inputStream.writeLine("""{"id":"start","type":"prompt","message":"hold-for-abort"}""")
      liveRpc.inputStream.flush()
      for _ in 0 ..< 100:
        if fileExists(portFile & ".active"): break
        sleep(20)
      check fileExists(portFile & ".active")

      liveRpc.inputStream.write([
        """{"id":"mode","type":"set_steering_mode","mode":"all"}""",
        """{"id":"steer","type":"steer","message":"change direction"}""",
        """{"id":"follow","type":"prompt","streamingBehavior":"followUp","message":"next question"}""",
        """{"id":"active","type":"get_state"}""",
        """{"id":"clear","type":"clear_queue"}""",
        """{"id":"abort","type":"abort"}"""
      ].join("\n") & "\n")
      liveRpc.inputStream.close()
      let events = readRpcOutput(liveRpc.outputStream).strip().splitLines()
      check liveRpc.waitForExit() == 0

      var responses = initTable[string, JsonNode]()
      var endedAt = -1
      var abortAt = -1
      for i, line in events:
        let event = parseJson(line)
        if event{"type"}.getStr() == "agent_end":
          endedAt = i
          check event["stopReason"].getStr() == "aborted"
          check event["exitCode"].getInt() == 130
        let id = event{"id"}.getStr()
        if id.len > 0:
          responses[id] = event
          if id == "abort": abortAt = i

      require responses.hasKey("active") and responses.hasKey("clear") and responses.hasKey("abort")
      check responses["active"]["data"]["isStreaming"].getBool()
      check responses["active"]["data"]["pendingMessageCount"].getInt() == 2
      check responses["active"]["data"]["steeringMode"].getStr() == "all"
      check responses["clear"]["data"]["steering"] == %*["change direction"]
      check responses["clear"]["data"]["followUp"] == %*["next question"]
      check responses["abort"]["success"].getBool()
      check endedAt >= 0 and abortAt > endedAt

      let bashRpc = startProcess(niyaBin, workingDir = ws, args = @["--mode", "rpc", "--no-session",
        "--no-mcp", "--agent-dir", agentDir], options = {poUsePath})
      defer: bashRpc.close()
      bashRpc.inputStream.writeLine($(%*{"id": "shell", "type": "bash", "command": "printf '\\360'; touch .rpc-ready; sleep 15"}))
      bashRpc.inputStream.flush()
      for attempt in 0..<300:
        if fileExists(ws / ".rpc-ready"): break
        sleep(10)
      check fileExists(ws / ".rpc-ready")
      bashRpc.inputStream.writeLine("""{"id":"stop-shell","type":"abort_bash"}""")
      bashRpc.inputStream.close()
      let bashRecords = readRpcOutput(bashRpc.outputStream).strip().splitLines()
      check bashRpc.waitForExit(2000) == 0
      var sawValidDelta, sawCancelled = false
      for line in bashRecords:
        let event = parseJson(line)
        if event{"type"}.getStr() == "bash_execution_update":
          check event["delta"].getStr() == "�"
          sawValidDelta = true
        if event{"command"}.getStr() == "bash":
          check event["data"]["output"].getStr() == "�"
          sawCancelled = event["data"]["cancelled"].getBool()
      check sawValidDelta and sawCancelled

  test "RPC reads Pi session branches, labels, and append-order cursors":
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    require fileExists(niyaBin)
    let root = getTempDir() / ("niya_rpc_history_" & $nowUnixMs())
    createDir(root / "agent")
    defer: removeDir(root)

    let sessionFile = root / "history.jsonl"
    writeFile(sessionFile, """
{"type":"session","version":3,"id":"history","timestamp":"2026-01-01T00:00:00.000Z"}
{"type":"message","id":"first","parentId":null,"timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"First question","timestamp":0}}
{"type":"message","id":"image","parentId":"first","timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"user","content":[{"type":"image","data":"AA==","mimeType":"image/png"}],"timestamp":0}}
{"type":"message","id":"older","parentId":"first","timestamp":"2026-01-01T00:00:01.000Z","message":{"role":"user","content":[{"type":"text","text":"Second "},{"type":"text","text":"question"}],"timestamp":0}}
{"type":"label","id":"marked","parentId":"older","timestamp":"2026-01-01T00:00:03.000Z","targetId":"older","label":"Start here"}
{"type":"label","id":"temporary","parentId":"marked","timestamp":"2026-01-01T00:00:04.000Z","targetId":"first","label":"Temporary"}
{"type":"label","id":"cleared","parentId":"temporary","timestamp":"2026-01-01T00:00:05.000Z","targetId":"first"}
{"type":"session_info","id":"orphan","parentId":"missing","timestamp":"2026-01-01T00:00:06.000Z","name":"Imported"}
""")
    let rpc = startProcess(niyaBin, workingDir = root, args = @[
      "--mode", "rpc", "--no-mcp", "--session", sessionFile, "--agent-dir", root / "agent"
    ], options = {poUsePath})
    defer: rpc.close()
    rpc.inputStream.writeLine("""{"id":"all","type":"get_entries"}""")
    rpc.inputStream.writeLine("""{"id":"next","type":"get_entries","since":"older"}""")
    rpc.inputStream.writeLine("""{"id":"end","type":"get_entries","since":"orphan"}""")
    rpc.inputStream.writeLine("""{"id":"missing","type":"get_entries","since":"missing"}""")
    rpc.inputStream.writeLine("""{"id":"fork","type":"get_fork_messages"}""")
    rpc.inputStream.writeLine("""{"id":"tree","type":"get_tree"}""")
    rpc.inputStream.close()

    var responses = initTable[string, JsonNode]()
    for line in readRpcOutput(rpc.outputStream).strip().splitLines():
      let response = parseJson(line)
      responses[response["id"].getStr()] = response
    check rpc.waitForExit() == 0
    require responses.len == 6

    let all = responses["all"]["data"]
    check all["leafId"] == %"orphan"
    var entryIds: seq[string]
    for e in all["entries"]:
      entryIds.add(e["id"].getStr())
    check entryIds == @["first", "image", "older", "marked", "temporary", "cleared", "orphan"]
    check all["entries"][0]["parentId"].kind == JNull
    check responses["next"]["data"]["entries"].elems == all["entries"].elems[3 .. ^1]
    check responses["end"]["data"] == %*{"entries": [], "leafId": "orphan"}
    check not responses["missing"]["success"].getBool()
    check responses["missing"]["error"] == %"Entry not found: missing"
    check responses["fork"]["data"]["messages"] == %*[
      {"entryId": "first", "text": "First question"},
      {"entryId": "older", "text": "Second question"}
    ]

    let tree = responses["tree"]["data"]["tree"]
    require tree.len == 2
    check responses["tree"]["data"]["leafId"] == %"orphan"
    check tree[1]["entry"] == all["entries"][6]
    check tree[0]["entry"] == all["entries"][0]
    check not tree[0].hasKey("label")
    check not tree[0].hasKey("labelTimestamp")
    let children = tree[0]["children"]
    require children.len == 2
    check children[0]["entry"] == all["entries"][2]
    check children[0]["label"] == %"Start here"
    check children[0]["labelTimestamp"] == %"2026-01-01T00:00:03.000Z"
    check children[1]["entry"] == all["entries"][1]

  test "RPC session stats count saved branches and report post-compaction context availability":
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    require fileExists(niyaBin)
    let root = getTempDir() / ("niya_rpc_stats_" & $nowUnixMs())
    createDir(root)
    defer: removeDir(root)
    let sess = newSessionManager(root, root / "sessions")
    defer: sess.close()
    let kept = sess.appendMessage(newUserMessage("Read note"))
    discard sess.appendMessage(AgentMessage(role: mrAssistant, stopReason: srToolUse,
      assistantBlocks: @[toolCallBlock("call_1", "read", %*{"path": "note.txt"})],
      usage: Usage(inputTokens: 12, outputTokens: 3, totalTokens: 15)))
    discard sess.appendMessage(newToolResultMessage("call_1", "read",
      ToolOutput(content: @[textBlock("Note text")])))
    let compacted = sess.appendCompaction("Earlier context", kept, 100)
    discard sess.appendMessage(AgentMessage(role: mrAssistant,
      assistantBlocks: @[textBlock("Finished")],
      usage: Usage(inputTokens: 8, outputTokens: 2, totalTokens: 10)))

    proc getStats(): JsonNode =
      let rpc = startProcess(niyaBin, workingDir = root, args = @[
        "--mode", "rpc", "--no-mcp", "--no-session", "--session", sess.filePath, "--agent-dir", root / "agent"
      ], options = {poUsePath})
      defer: rpc.close()
      rpc.inputStream.writeLine("""{"id":"stats","type":"get_session_stats"}""")
      rpc.inputStream.close()
      let response = parseJson(readRpcOutput(rpc.outputStream).strip())
      check rpc.waitForExit() == 0
      check response["success"].getBool()
      response["data"]

    let current = getStats()
    check current["userMessages"] == %1
    check current["assistantMessages"] == %2
    check current["toolCalls"] == %1
    check current["toolResults"] == %1
    check current["totalMessages"] == %4
    check current["tokens"]["total"] == %25
    let usage = current["contextUsage"]
    check usage["tokens"].getInt() > 0
    check usage["percent"].getFloat() == usage["tokens"].getInt().float * 100 / usage["contextWindow"].getInt().float

    require sess.branchTo(compacted)
    let afterCompaction = getStats()
    check afterCompaction["totalMessages"] == %4
    check afterCompaction["contextUsage"]["tokens"].kind == JNull
    check afterCompaction["contextUsage"]["percent"].kind == JNull

  test "Transcript enforces maxLines bound while preserving sticky headers and scroll anchor":
    let t = newTranscript(maxLines = 20)
    discard t.beginSegment(segUser, "first", prompt = "First prompt")
    t.addLines(["first-1", "first-2"])
    discard t.beginSegment(segAssistant, "m1")
    for i in 1 .. 15:
      t.addLines(["a1-" & $i])
    discard t.beginSegment(segUser, "second", prompt = "Second prompt")
    t.addLines(["second-1"])
    discard t.beginSegment(segAssistant, "m2")
    for i in 1 .. 15:
      t.addLines(["a2-" & $i])

    check t.lines.len <= 20
    check t.prunedLines > 0
    check t.prunedSegments > 0
    # Scroll up inside the retained history and verify sticky header renders cleanly.
    discard t.renderHistory(60, 6)
    t.scrollBy(5)
    let page = t.renderHistory(60, 6)
    check page.len == 6
    check "Second prompt" in stripAnsi(page[0]) or "First prompt" in stripAnsi(page[0])

  test "SessionManager caches buildActiveContext and invalidates on append or branchTo":
    let root = getTempDir() / ("niya_ctx_cache_" & $nowUnixMs())
    createDir(root)
    defer: removeDir(root)
    let sm = newSessionManager(root, root / "sessions", persist = true)
    defer: sm.close()
    let u1 = sm.appendMessage(newUserMessage("hello"))
    let c1 = sm.buildActiveContext()
    let c2 = sm.buildActiveContext()
    check c1.messages.len == 1
    check c2.messages.len == 1
    discard sm.appendMessage(newUserMessage("world"))
    let c3 = sm.buildActiveContext()
    check c3.messages.len == 2
    check sm.branchTo(u1)
    let c4 = sm.buildActiveContext()
    check c4.messages.len == 1

  test "summarizeSessionFile streams large logs and refreshes cache on append":
    let root = getTempDir() / ("niya_sum_stream_" & $nowUnixMs())
    createDir(root)
    defer: removeDir(root)
    let sm = newSessionManager(root, root / "sessions", persist = true)
    defer: sm.close()
    discard sm.appendMessage(newUserMessage("Initial summary question"))
    discard sm.appendMessage(newToolResultMessage("call_big", "read",
      ToolOutput(content: @[textBlock(repeat("x", 100_000))])))
    let s1 = summarizeSessionFile(sm.filePath)
    require s1.isSome
    check s1.get.displayName == "Initial summary question"
    check s1.get.messageCount == 2

    sm.appendSessionName("Renamed session")
    let s2 = summarizeSessionFile(sm.filePath)
    require s2.isSome
    check s2.get.displayName == "Renamed session"
    check s2.get.messageCount == 2

  test "SessionOps unifies model, thinking, session, goal, and rewind operations":
    let root = getTempDir() / ("niya_sess_ops_" & $nowUnixMs())
    createDir(root)
    defer: removeDir(root)
    let agentDir = root / "agent"
    createDir(agentDir)
    writeFile(agentDir / "models.json", $(%*{
      "providers": {
        "p1": {
          "baseUrl": "http://127.0.0.1:9/v1",
          "api": "openai-completions",
          "apiKey": "k1",
          "models": [
            {"id": "m1", "reasoning": true, "maxTokens": 4096},
            {"id": "m2", "reasoning": false, "maxTokens": 4096}
          ]
        }
      }
    }))
    let cfg = loadConfigBundle(root, agentDir, projectTrusted = true, loadContext = false)
    let reg = newProviderRegistry(cfg)
    let sec = newSecurityPolicy(root, agentDir, smYolo)
    let sm = newSessionManager(root, root / "sessions", persist = true)
    defer: sm.close()
    let (model, _) = reg.resolveModel(cfg, "p1/m1", "", "")
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(["read"]), nil, @[], sec, sm, model, tlMedium)
    rt.sessionsRoot = root / "sessions"
    defer: rt.session.close()

    check opListModelsJson(rt).len >= 2
    let setRes = opSetModel(rt, "p1", "m2")
    check setRes.ok
    check rt.currentModel.id == "m2"
    check rt.thinkingLevel == tlOff

    let backRes = opSetModel(rt, "", "p1/m1", allowPatternFallback = true)
    check backRes.ok
    let thRes = opSetThinkingLevel(rt, "high", strict = true)
    check thRes.ok and thRes.value == tlHigh
    check not opSetThinkingLevel(rt, "bogus", strict = true).ok

    let modeYolo = opSetSecurityMode(rt, "yolo")
    check modeYolo.ok and modeYolo.value == smYolo
    check rt.security.mode == smYolo
    check rt.statusSnapshot().securityMode == smYolo
    check buildEditorStatus(rt, "main").modeLabel == "yolo"
    check "[YOLO]" notin buildEditorStatus(rt, "main").sessionName
    check not opSetSecurityMode(rt, "bogus").ok

    check opCycleSecurityMode(rt).value == smAuto
    check buildEditorStatus(rt, "main").modeLabel == "auto"
    check opCycleSecurityMode(rt).value == smYolo
    check buildEditorStatus(rt, "main").modeLabel == "yolo"
    check opSetSecurityMode(rt, "auto").ok

    let u1 = rt.session.appendMessage(newUserMessage("first"))
    discard rt.session.appendMessage(newUserMessage("second"))
    check opGetMessages(rt).len == 2
    check opGetTree(rt)["leafId"].getStr() != u1
    let entriesSince = opGetEntries(rt, some(u1))
    check entriesSince.ok and entriesSince.value["entries"].len == 1

    let goalSet = opSetGoal(rt, "ship tests")
    check goalSet.ok and opGetGoal(rt)["status"].getStr() == "armed"
    check opUpdateGoal(rt, "pause").ok and opGetGoal(rt)["status"].getStr() == "paused"
    check opUpdateGoal(rt, "resume").ok and opGetGoal(rt)["status"].getStr() == "armed"
    check opUpdateGoal(rt, "cancel").ok and opGetGoal(rt)["status"].getStr() == "cancelled"

    let rwRes = opRewindSession(rt, u1, moveFiles = false)
    check rwRes.ok and rwRes.value.branchMoved
    check rt.session.leafId == u1

    let forkRes = opForkSession(rt, u1)
    check forkRes.ok and forkRes.value.sessionId != sm.id
    let stats = opGetSessionStats(rt)
    check stats["sessionId"].getStr() == forkRes.value.sessionId

  test "File references render as OSC 8 links and hit-test by display column":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)
    let root = getTempDir() / ("niya_filelink_" & $nowUnixMs())
    createDir(root / "src")
    writeFile(root / "src" / "demo.nim", "one\ntwo\nthree\n")
    defer: removeDir(root)

    let baseRef = parseFileReference("src/demo.nim:3", root)
    check baseRef.isSome
    check baseRef.get.pathText == "src/demo.nim"
    check baseRef.get.line == 3 and baseRef.get.col == 0
    let withCol = parseFileReference("src/demo.nim:3:7", root)
    check withCol.isSome and withCol.get.line == 3 and withCol.get.col == 7
    check parseFileReference("https://example.com/a.nim", root).isNone
    check parseFileReference("viewport.nim", root).isNone
    check parseFileReference("src/missing.nim", root).isSome

    let url = fileUrlFor(baseRef.get)
    check url.startsWith("file://") and url.endsWith("#L3")
    let parsedUrl = parseFileUrl(url)
    check parsedUrl.isSome
    check parsedUrl.get.absPath == normalizedPath(root / "src" / "demo.nim")
    check parsedUrl.get.line == 3
    when not defined(windows):
      let localUrl = parseFileUrl("file://localhost/tmp/demo.nim#L2,4")
      check localUrl.isSome
      check localUrl.get.absPath == "/tmp/demo.nim"
      check localUrl.get.line == 2 and localUrl.get.col == 4

    let md = renderMarkdown("See `src/demo.nim:3` and `src/missing.nim` and `viewport.nim` and `src/demo.nim`.", 80, root)
    let joined = md.join("\n")
    check joined.count("\x1b]8;;file://") == 3
    check "#L3" in joined
    check "viewport.nim" in stripAnsi(joined)
    check joined.count("\x1b]8;;file://") == 3
    let fenced = renderMarkdown("```\n`src/demo.nim:3`\n```", 80, root).join("\n")
    check "file://" notin fenced

    let onlyLink = renderMarkdown("`src/demo.nim:3`", 80, root)
    check onlyLink.len == 1
    let hit = hyperlinkAtColumn(onlyLink[0], 0)
    check hit.isSome and hit.get == url
    check hyperlinkAtColumn(onlyLink[0], visibleWidth(onlyLink[0])).isNone
    let wideRow = "前" & styleFileLink("file:///tmp/x", "文件") & "后"
    check hyperlinkAtColumn(wideRow, 1).isNone
    check hyperlinkAtColumn(wideRow, 2).get == "file:///tmp/x"
    check hyperlinkAtColumn(wideRow, 3).get == "file:///tmp/x"
    check hyperlinkAtColumn(wideRow, 4).get == "file:///tmp/x"
    check hyperlinkAtColumn(wideRow, 5).get == "file:///tmp/x"
    check hyperlinkAtColumn(wideRow, 6).isNone

  test "File preview loads, sanitizes, scrolls, and reports missing or binary files":
    let root = getTempDir() / ("niya_preview_" & $nowUnixMs())
    createDir(root / "src")
    writeFile(root / "src" / "demo.nim", "\x1b[31mred\x1b[0m\r\nline two\r\nline three target\r\n")
    let many = (0 ..< 30).mapIt("line " & $(it + 1)).join("\n")
    writeFile(root / "big.txt", many)
    writeFile(root / "bin.dat", "abc\0def")
    defer: removeDir(root)

    let state = newFilePreviewState()
    check state.openPreviewReference("src/demo.nim:3", root)
    check state.open and state.error.len == 0 and state.lines.len == 3
    check state.lines[0] == "red" and "\x1b" notin state.lines.join("")
    let pane = renderPreviewPane(state, 60, 12)
    check pane.len == 12
    check "← back" in stripAnsi(pane[0])
    check "src/demo.nim:3" in stripAnsi(pane[0])
    check "line three target" in stripAnsi(pane.join("\n"))
    check "▎" in stripAnsi(pane.join("\n"))
    check "line number" notin stripAnsi(pane.join("\n"))

    check state.openPreviewReference("big.txt:25", root)
    discard renderPreviewPane(state, 50, 10)
    check "line 25" in stripAnsi(renderPreviewPane(state, 50, 10).join("\n"))
    let beforeScroll = state.scroll
    check state.scrollPreview(-3)
    check state.scroll == beforeScroll - 3
    let scrolledPane = renderPreviewPane(state, 50, 10)
    check "line 20" in stripAnsi(scrolledPane.join("\n"))
    check state.scrollPreviewToTop()
    check "line 1" in stripAnsi(renderPreviewPane(state, 50, 10).join("\n"))
    check state.scrollPreviewToBottom()
    check not state.scrollPreviewToBottom()

    let missing = newFilePreviewState()
    check missing.openPreviewReference("src/nope.nim", root)
    check missing.open and missing.error == "File not found"
    check "File not found" in stripAnsi(renderPreviewPane(missing, 50, 8).join("\n"))
    let binary = newFilePreviewState()
    check binary.openPreviewReference("bin.dat", root)
    check binary.error == "Binary file not shown"
    let directory = newFilePreviewState()
    check directory.openPreviewReference("src", root) == false

  test "Preview layout splits wide frames and overlays narrow frames":
    let root = getTempDir() / ("niya_pane_" & $nowUnixMs())
    createDir(root / "src")
    writeFile(root / "src" / "demo.nim", "line one\nline two\nline three target\nline four\n")
    defer: removeDir(root)
    let state = newFilePreviewState()
    check state.openPreviewReference("src/demo.nim:3", root)
    let tr = newTranscript()
    discard tr.beginSegment(segAssistant, "reply")
    tr.addLines(@[renderMarkdown("See `src/demo.nim:3`", 100, root)[0]])
    let ed = newInputEditor(workspaceRoot = root)
    let status = EditorStatusInfo(cwd: root)

    let wide = composeScreenWithPreview(tr, ed, status, 120, 24, state)
    check wide.frame.len == 24
    check wide.layout.previewOpen and not wide.layout.previewOverlay
    check wide.layout.leftCols > 0 and wide.layout.previewWidth > 0
    for row in wide.frame:
      check visibleWidth(row) <= 119
    let widePlain = stripAnsi(wide.frame.join("\n"))
    check "← back" in widePlain and "src/demo.nim:3" in widePlain
    check "line three target" in widePlain
    let headerPlain = stripAnsi(wide.frame[0])
    check headerPlain.find("│") == wide.layout.separatorCol

    let narrow = composeScreenWithPreview(tr, ed, status, 80, 24, state)
    check narrow.frame.len == 24
    check narrow.layout.previewOpen and narrow.layout.previewOverlay
    check narrow.layout.previewRows > 0 and narrow.layout.previewRows < 24
    for row in narrow.frame:
      check visibleWidth(row) <= 79
    let narrowPlain = stripAnsi(narrow.frame.join("\n"))
    check "← back" in narrowPlain and "line three target" in narrowPlain

    state.closePreview()
    let closed = composeScreenWithPreview(tr, ed, status, 120, 24, state)
    check not closed.layout.previewOpen
    check closed.frame == composeScreen(tr, ed, status, 120, 24)

  test "Unicode ZWJ/FE0F widths, Markdown comment preservation in code, Transcript setTail clamp, and cyclic session trees":
    check visibleWidth("👩‍💻") == 2
    check visibleWidth("👍🏽") == 2
    check visibleWidth("✅") == 2
    check visibleWidth("⚠️") == 2

    # truncateVisible, wrapAnsiText, and selectScreenCells must stay cluster-consistent with visibleWidth
    let emojiStr = "A👩‍💻👍🏽⚠️B"
    check visibleWidth(emojiStr) == 8
    let trunc4 = truncateVisible(emojiStr, 4, ellipsis = "…")
    check visibleWidth(trunc4) <= 4
    check "👩‍💻" in trunc4
    check "👍" notin trunc4
    let wrappedEmoji = wrapAnsiText(emojiStr, 4)
    for wl in wrappedEmoji:
      check visibleWidth(wl) <= 4
    check wrappedEmoji.join("") == emojiStr
    check selectScreenCells("A👩‍💻B", 1, 3) == "👩‍💻"

    # Fullscreen streaming markdown (maxErasableLines = 0) must keep all lines of oversized non-code blocks visible
    let fsStream = newStreamMarkdownRenderer(48)
    let bigTable = "| A | B |\n| --- | --- |\n" & "| one | two |\n".repeat(25)
    let fsStep = fsStream.stepStreamMarkdown(bigTable, maxErasableLines = 0)
    check fsStep.committedLines.len == 0
    check fsStep.activeTailLines.len == renderMarkdown(bigTable, 48).len

    # Editor @file indexing must survive circular directory symlinks
    when not defined(windows):
      let symRoot = getTempDir() / ("niya_sym_loop_" & $nowUnixMs())
      createDir(symRoot / "sub")
      writeFile(symRoot / "sub" / "hello.txt", "hi")
      createSymlink(symRoot, symRoot / "sub" / "loop")
      defer: removeDir(symRoot)
      let ed = newInputEditor(symRoot, "")
      ed.setText("@hello")
      ed.refreshAutocomplete()
      check ed.acItems.len >= 1
      check ed.acItems.anyIt("hello.txt" in it.display)

    let md = "before <!-- hidden --> after\n```html\n<!-- kept in fence -->\n```\ninline `<!-- kept inline -->` end"
    let stripped = stripMarkdownHtmlComments(md)
    check "hidden" notin stripped
    check "<!-- kept in fence -->" in stripped
    check "<!-- kept inline -->" in stripped

    let tr = newTranscript()
    discard tr.beginSegment(segAssistant, "Reply")
    tr.addLines(["a", "b", "c", "d"])
    tr.setTail(["t1", "t2", "t3", "t4"])
    tr.scrollUp = 1
    tr.setTail([])
    check tr.scrollUp >= 0

    let sm = newSessionManager(getTempDir(), "", persist = false)
    defer: sm.close()
    sm.entries = @[
      SessionEntry(id: "a", parentId: "b", kind: sekMessage, message: newUserMessage("one")),
      SessionEntry(id: "b", parentId: "a", kind: sekMessage, message: newUserMessage("two"))
    ]
    sm.indexById["a"] = 0
    sm.indexById["b"] = 1
    let items = sm.buildSessionTreeItems()
    check items.len == 2
    let treeJson = sm.sessionTreeToJson()
    check treeJson.kind == JArray
    check ($treeJson).len > 0

    # Collapsible tool blocks toggle cleanly and preserve transcript segments
    let ctr = newTranscript()
    discard ctr.beginSegment(segTool, "bash")
    ctr.addLines(["  ▸ bash"])
    let fullOut = @["    line 1", "    line 2", "    line 3", "    line 4", "    line 5", "    line 6", "    line 7"]
    let collapsedOut = @["    line 1", "    line 2", "    … +5 hidden lines"]
    ctr.addCollapsibleBlock("tc_1", collapsedOut, fullOut)
    discard ctr.beginSegment(segAssistant, "Reply")
    ctr.addLines(["  Done."])
    check ctr.lines.len == 1 + 3 + 1
    check ctr.toggleCollapsibleBlock()
    check ctr.lines.len == 1 + 7 + 1
    check ctr.lines[ctr.segStart[ctr.segments.high]] == "  Done."
    check ctr.toggleAllCollapsibleBlocks(expandAll = false) == 1
    check ctr.lines.len == 1 + 3 + 1

    # readReviewDiff rejects option-injection base refs starting with '-'
    let revPolicy = newSecurityPolicy(getTempDir(), getTempDir(), smAuto)
    expect ValueError:
      discard readReviewDiff(getTempDir(), revPolicy, "--output=/tmp/evil")

  test "Prompt guidance and display of redundant cd prefixes":
    let reg = newToolRegistry(@["read", "write", "edit", "bash", "grep", "find", "ls"], includePowerShell = false)
    let sysPrompt = buildSystemPrompt(PromptBuildInput(
      cwd: "/tmp/demo-repo",
      toolRegistry: reg
    ))
    check "Batch independent read-only tool calls" in sysPrompt
    check "omit redundant 'cd <cwd> && ' prefixes" in sysPrompt
    check "Use grep instead of shell grep/rg" in sysPrompt
    check "for JSON use select to extract only requested fields" in sysPrompt

    let cwd = "/Users/zhimoe/code/niya-agent"
    check stripLeadingCwdCd("cd /Users/zhimoe/code/niya-agent && git status", cwd) == "git status"
    check stripLeadingCwdCd("cd \"/Users/zhimoe/code/niya-agent/\" && git log -5", cwd) == "git log -5"
    check stripLeadingCwdCd("cd '/Users/zhimoe/code/niya-agent'; ls -la", cwd) == "ls -la"
    check stripLeadingCwdCd("cd /Users/zhimoe/other && ls", cwd) == "cd /Users/zhimoe/other && ls"
    check summarizeToolArgs("web_fetch", %*{"urls": ["a", "b"], "select": "data[0:5]"}) == "2 candidate URLs → data[0:5]"
    check summarizeToolArgs("web_fetch", %*{"url": "https://example.com/path?q=1"}) == "https://example.com/path"
    check summarizeToolArgs("bash", %*{"command": "cd /Users/zhimoe/code/niya-agent && git log --oneline -5"}, cwd) ==
      "git log --oneline -5"

    check summarizeToolArgs("bash", %*{"command": "printf 'one\ntwo'"}, cwd) == "printf 'one\ntwo'"

  test "handleAgentsCommand refuses worktree merge/discard during active turns and Plan Mode":
    let tmp = getTempDir() / ("niya_agents_guard_" & $nowUnixMs())
    let agentDir = tmp / "agent"
    createDir(agentDir)
    defer: removeDir(tmp)
    let cfg = loadConfigBundle(tmp, agentDir, projectTrusted = false, loadContext = false)
    let reg = newProviderRegistry(cfg)
    let (model, _) = reg.resolveModel(cfg, "openai/gpt-4o", "", "")
    let sess = newSessionManager(tmp, tmp / "sessions", persist = false)
    defer: sess.close()
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil, @[],
      newSecurityPolicy(tmp, agentDir, smAuto), sess, model, tlOff)
    defer: rt.close()
    rt.subagentsEnabled = true
    discard rt.ensureSubagentManager()
    defer:
      let mgr = rt.getSubagentManager()
      if not mgr.isNil: mgr.close()

    let vp = DockViewport(rt: rt, ed: newInputEditor(), transcript: newTranscript(),
      fullScreen: true, suspended: true)
    check handleAgentsCommand(rt, vp, "merge agent-1", turnActive = true)
    check vp.transcript.lines.anyIt("Wait for the current turn to finish" in stripAnsi(it))
    check handleAgentsCommand(rt, vp, "discard agent-1", turnActive = true)
    check vp.transcript.lines[^1].stripAnsi().contains("Wait for the current turn to finish")

    rt.enterPlanMode()
    check handleAgentsCommand(rt, vp, "merge agent-1", turnActive = false)
    check vp.transcript.lines[^1].stripAnsi().contains("unavailable in read-only Plan Mode")
    check handleAgentsCommand(rt, vp, "discard agent-1", turnActive = false)
    check vp.transcript.lines[^1].stripAnsi().contains("unavailable in read-only Plan Mode")
    rt.exitPlanMode()

    # restoreTranscript clears pending draft images so they never leak across session switches.
    vp.clearDraftImages()
    vp.restoreTranscript()
    check vp.transcript.lines.len == 0

  test "shell tasks overlay tracks selection by task ID and scrolls log output":
    let py = findExe("python3")
    if py.len == 0:
      skip()
    else:
      let tmp = getTempDir() / ("niya_tasks_ui_" & $nowUnixMs())
      let agentDir = tmp / "agent"
      createDir(agentDir)
      defer: removeDir(tmp)
      let cfg = loadConfigBundle(tmp, agentDir, projectTrusted = false, loadContext = false)
      let reg = newProviderRegistry(cfg)
      let (model, _) = reg.resolveModel(cfg, "openai/gpt-4o", "", "")
      let sess = newSessionManager(tmp, tmp / "sessions", persist = false)
      defer: sess.close()
      let rt = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil, @[],
        newSecurityPolicy(tmp, agentDir, smAuto), sess, model, tlOff)
      defer: rt.close()
      rt.shellTasks = newShellTaskManager()

      let id1 = rt.shellTasks.start("task-one", py, tmp,
        @["-c", "for i in range(1, 31): print(f'row-{i:02d}')"], env = nil, timeout = 10.0)
      for _ in 0 ..< 60:
        let items = rt.shellTasks.list()
        if items.len > 0 and items[0].state != stsRunning: break
        sleep(50)

      let vp = DockViewport(rt: rt, ed: newInputEditor(), transcript: newTranscript(),
        fullScreen: true, suspended: true, shellTasksOpen: true)
      discard vp.renderShellTasks(80, 10)
      check vp.shellTaskSelectedId == id1

      # Starting a second task shifts list indices, but selection must stay locked to id1.
      let id2 = rt.shellTasks.start("task-two", py, tmp,
        @["-c", "print('second')"], env = nil, timeout = 10.0)
      check id2 != id1
      discard vp.renderShellTasks(80, 10)
      check vp.shellTaskSelectedId == id1
      check vp.shellTaskIndex == 1

      # Open log view for id1 and scroll up/down/home/end.
      vp.handleShellTaskKey(KeyEvent(kind: kkEnter))
      check vp.shellTaskLogOpen
      let tailFrame = vp.renderShellTasks(80, 10).mapIt(stripAnsi(it)).join("\n")
      check "row-30" in tailFrame
      check "row-01" notin tailFrame

      vp.handleShellTaskKey(KeyEvent(kind: kkHome))
      let topFrame = vp.renderShellTasks(80, 10).mapIt(stripAnsi(it)).join("\n")
      check "row-01" in topFrame
      check "row-30" notin topFrame

      vp.handleShellTaskKey(KeyEvent(kind: kkEnd))
      let backToTail = vp.renderShellTasks(80, 10).mapIt(stripAnsi(it)).join("\n")
      check "row-30" in backToTail

  test "Unified /help and slash autocomplete stay in sync across commands, topics, and narrow widths":
    let prevColors = colorsActive()
    setColorsEnabled(true)
    defer: setColorsEnabled(prevColors)

    let tmp = getTempDir() / ("niya_help_test_" & $nowUnixMs())
    let agentDir = tmp / "agent"
    createDir(agentDir)
    defer: removeDir(tmp)

    let cfg = loadConfigBundle(tmp, agentDir, projectTrusted = false, loadContext = false)
    let reg = newProviderRegistry(cfg)
    let (model, _) = reg.resolveModel(cfg, "openai/gpt-4o", "", "")
    let sess = newSessionManager(tmp, tmp / "sessions", persist = false)
    defer: sess.close()
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil,
      @[Skill(name: "demo-skill", description: "Demo skill", filePath: tmp / "SKILL.md", baseDir: tmp, source: "project")],
      newSecurityPolicy(tmp, agentDir, smAuto), sess, model, tlOff,
      promptTemplates = @[PromptTemplate(name: "demo-tpl", description: "Demo template", content: "hi", filePath: tmp / "demo.md", source: "project")])
    defer: rt.close()

    # 1. No duplicate built-in command names or aliases, and autocomplete matches BuiltinSlashSpecs.
    var seenNames = initTable[string, bool]()
    for spec in BuiltinSlashSpecs:
      check not seenNames.hasKey(spec.name)
      seenNames[spec.name] = true
      for alias in spec.aliases:
        check not seenNames.hasKey(alias)
        seenNames[alias] = true

    let defs = buildSlashCommandDefs(rt)
    let builtinDefs = defs.filterIt(it.source == "builtin")
    check builtinDefs.len == BuiltinSlashSpecs.len
    for i, spec in BuiltinSlashSpecs:
      check builtinDefs[i].name == spec.name
      check builtinDefs[i].argumentHint == spec.argumentHint
      check builtinDefs[i].description == spec.summary

    # Typing `/` exposes every registered command (not truncated at 24).
    let ed = newInputEditor(workspaceRoot = tmp, commands = defs)
    discard ed.handleKeyEvent(KeyEvent(kind: kkChar, ch: '/', text: "/"))
    check ed.acKind == ackSlash
    check ed.acItems.len == defs.len
    check ed.acItems.anyIt(it.display.startsWith("/quit"))
    check ed.acItems.anyIt(it.display.startsWith("/trust"))
    check ed.acItems.anyIt(it.display.startsWith("/skill:demo-skill"))

    # 2. Default /help shows every built-in command, loaded extensions, and essential shortcuts.
    let overviewLines = renderHelpOutput(rt, "", cols = 80)
    let overviewText = overviewLines.mapIt(stripAnsi(it)).join("\n")
    for spec in BuiltinSlashSpecs:
      check ("/" & spec.name) in overviewText
    check "Session" in overviewText
    check "Coding & Tasks" in overviewText
    check "Model & Mode" in overviewText
    check "Tools & Extensions" in overviewText
    check "View & System" in overviewText
    check "Input & Shortcuts" in overviewText
    check "Loaded Extensions" in overviewText
    check "Tab · Shift+Tab" in overviewText
    check "Enter · Alt+Enter" in overviewText
    check "@<path>" in overviewText
    check "!<cmd>" in overviewText

    # 3. /help <command>, /help <alias>, /help <group>, and /help <unknown>.
    let agentsHelp = renderHelpOutput(rt, "agents", cols = 80).mapIt(stripAnsi(it)).join("\n")
    check "/agents merge|discard <id>" in agentsHelp
    check "/agents steer <id> <text>" in agentsHelp

    let mcpHelp = renderHelpOutput(rt, "/mcp", cols = 80).mapIt(stripAnsi(it)).join("\n")
    check "/mcp reconnect" in mcpHelp
    check "/mcp enable|disable" in mcpHelp

    let aliasHelp = renderHelpOutput(rt, "pty", cols = 80).mapIt(stripAnsi(it)).join("\n")
    check "/shell" in aliasHelp
    check "Aliases: /pty" in aliasHelp

    let groupHelp = renderHelpOutput(rt, "coding", cols = 80).mapIt(stripAnsi(it)).join("\n")
    check "Coding & Tasks" in groupHelp
    check "/plan" in groupHelp
    check "/tasks" in groupHelp
    check "/browser" notin overviewText

    let shortcutsHelp = renderHelpOutput(rt, "shortcuts", cols = 80).mapIt(stripAnsi(it)).join("\n")
    check "Editor shortcuts" in shortcutsHelp
    check "Ctrl+R" in shortcutsHelp

    let unknownHelp = renderHelpOutput(rt, "nonexistent", cols = 80).mapIt(stripAnsi(it)).join("\n")
    check "Unknown help topic" in unknownHelp

    # 4. styleHelpKey dims angle-bracket placeholders and multi-word bracketed hints.
    let styledBtw = styleHelpKey("/btw <question>")
    check styleHint("<question>") in styledBtw
    let styledTasks = styleHelpKey("/tasks [run <cmd>]")
    check styleHint("<cmd>]") in styledTasks

    # 5. Narrow terminal stays within width and still shows command names and descriptions.
    let narrowLines = renderHelpOutput(rt, "", cols = 42)
    for line in narrowLines:
      check visibleWidth(line) <= 41
    let narrowText = narrowLines.mapIt(stripAnsi(it)).join("\n")
    check "/rewind" in narrowText
    check "Rewind conversation branch" in narrowText

  test "fast-reject paste, attachment bar, Rex temp paths, and slash command disambiguation":
    check isSlashCommandInput("/help")
    check isSlashCommandInput("/paste clear")
    check not isSlashCommandInput("/var/folders/42/tmp/rex-clipboard-abc.png")
    check not isSlashCommandInput("/Users/demo/screen.png")
    check not isSlashCommandInput("/help\nsecond line")
    check not isSlashCommandInput("/")

    # Ordinary CJK, emoji, backslash, multiline, and oversized pastes fast-reject cleanly.
    for sample in [
      "你好世界",
      "测试一下中文粘贴",
      "😀🎉🚀✨",
      r"路径\中文\测试",
      "\"带引号\\中文测试\"",
      "第一行\n/tmp/not-scanned.png",
      "a".repeat(MaxImagePasteInspectBytes + 16) & ".png",
    ]:
      check not mightContainImagePath(sample)
      check droppedImagePaths(sample).len == 0

    check formatImageChip(1) == "[Image #1]"

    let tmpDir = getTempDir() / ("niya_img_paste_" & $nowUnixMs())
    createDir(tmpDir)
    defer: removeDir(tmpDir)
    let imgPath = tmpDir / "rex-clipboard-demo.png"
    writeFile(imgPath, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR")
    check droppedImagePaths(imgPath) == @[imgPath]
    check droppedImagePaths("file://" & imgPath) == @[imgPath]

    # file:// URI with percent-encoded Chinese filename resolves cleanly via std/uri.
    let cjkImg = tmpDir / "截图.png"
    writeFile(cjkImg, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR")
    check droppedImagePaths("file://" & tmpDir & "/%E6%88%AA%E5%9B%BE.png") == @[cjkImg]

    # Attachment bar keeps editor text pure and Backspace on empty input pops last attachment.
    let wsDir = getTempDir() / ("niya_img_ws_" & $nowUnixMs())
    createDir(wsDir)
    defer: removeDir(wsDir)
    let agentDir = wsDir / ".niya-agent"
    createDir(agentDir)
    let cfg = loadConfigBundle(wsDir, agentDir, projectTrusted = false, loadContext = false)
    let reg = newProviderRegistry(cfg)
    let (model, _) = reg.resolveModel(cfg, "openai/gpt-4o", "", "")
    let sess = newSessionManager(wsDir, wsDir / "sessions", persist = false)
    defer: sess.close()
    let policy = newSecurityPolicy(wsDir, agentDir, smAuto)
    policy.sandboxMode = sandboxWorkspaceWrite
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil, @[], policy, sess, model, tlOff)
    defer: rt.close()

    # User-pasted screenshot outside workspace is permitted, while sensitive paths remain blocked.
    check policy.checkUserAttachedImageRead(imgPath) == ""
    let envFile = tmpDir / ".env.png"
    writeFile(envFile, "\x89PNG\r\n\x1a\n")
    check policy.checkUserAttachedImageRead(envFile).len > 0

    let ed = newInputEditor(workspaceRoot = wsDir)
    let vp = DockViewport(rt: rt, ed: ed, transcript: newTranscript(), fullScreen: true, suspended: false, attachmentIndex: -1)
    ed.setText("请分析这张截图")
    discard vp.handleDockKey(KeyEvent(kind: kkPaste, text: imgPath), nil)
    check vp.draftImages.len == 1
    check ed.currentText() == "请分析这张截图"

    # Non-empty Backspace edits text without dropping the attachment.
    discard vp.handleDockKey(KeyEvent(kind: kkBackspace), nil)
    check vp.draftImages.len == 1

    # Empty-input Backspace pops the last attached image cleanly.
    ed.setText("")
    discard vp.handleDockKey(KeyEvent(kind: kkBackspace), nil)
    check vp.draftImages.len == 0

  test "unified offline catalog (OpenAI, Claude, DeepSeek, Qwen) and models.dev sync":
    let catProvs = loadEmbeddedCatalogProviders()
    check catProvs.hasKey("deepseek")
    check catProvs.hasKey("openai")
    check catProvs.hasKey("anthropic")
    check catProvs.hasKey("qwen")
    check catProvs.hasKey("google")

    let dsFlash = lookupCatalogModel("deepseek", "deepseek-flash")
    require dsFlash.isSome
    check "image" in dsFlash.get.inputs
    check dsFlash.get.reasoning
    check dsFlash.get.contextWindow == 1_000_000

    let qwenCoder = lookupCatalogModel("qwen", "qwen3-coder-plus")
    require qwenCoder.isSome
    check qwenCoder.get.reasoning
    check qwenCoder.get.contextWindow == 1_000_000

    let qwenVl = lookupCatalogModel("qwen", "qwen-vl-max")
    require qwenVl.isSome
    check "image" in qwenVl.get.inputs

    let claude = lookupCatalogModel("anthropic", "claude-opus-5-5")
    require claude.isSome
    check "image" in claude.get.inputs

    # Online models.dev payload merges while keeping curated offline entries intact.
    let (storeObj, count) = parseModelsDevToStoreJson("""
      {
        "qwen": {
          "name": "Qwen",
          "api": "https://dashscope.aliyuncs.com/compatible-mode/v1",
          "models": {
            "qwen3-next-online": {
              "id": "qwen3-next-online",
              "name": "Qwen3 Next Online",
              "reasoning": true,
              "modalities": {"input": ["text", "image"]},
              "limit": {"context": 524288, "output": 32768},
              "cost": {"input": 0.4, "output": 1.2, "cache_read": 0.08}
            }
          }
        }
      }
    """)
    check count == 1
    check storeObj.hasKey("qwen")
    check storeObj.hasKey("deepseek")

    # Custom provider required parameters validation.
    check validateCustomProviderParams("proxy", "openai-completions", "https://api.example.com/v1", "qwen3-coder-plus", "").len > 0
    check validateCustomProviderParams("local", "openai-completions", "http://127.0.0.1:8000/v1", "qwen3-coder-plus", "") == ""
    check validateCustomProviderParams("proxy", "openai-completions", "https://api.example.com/v1", "qwen3-coder-plus", "sk-test") == ""
    check validateCustomProviderParams("proxy", "invalid-api", "https://api.example.com/v1", "m", "sk-test").len > 0

  test "Startup banner uses Niya ◈ mark, unified slogan, full width, and key-aware shortcuts":
    let tmp = getTempDir() / ("niya_banner_test_" & $nowUnixMs())
    let agentDir = tmp / "agent"
    createDir(agentDir)
    defer: removeDir(tmp)

    let cfg = loadConfigBundle(tmp, agentDir, projectTrusted = false, loadContext = false)
    let reg = newProviderRegistry(cfg)
    let (model, _) = reg.resolveModel(cfg, "openai/gpt-4o", "", "")
    let sess = newSessionManager(tmp, tmp / "sessions", persist = false)
    defer: sess.close()
    let rt = newAgentRuntime(cfg, reg, newToolRegistry(DefaultBuiltInTools), nil, @[],
      newSecurityPolicy(tmp, agentDir, smAuto), sess, model, tlOff)
    rt.thinkingLevel = tlMedium
    defer: rt.close()

    # Without API key: shows warning and puts /login first in Shortcuts.
    let noKeyLines = buildStartupBanner(rt, 100)
    check visibleWidth(stripAnsi(noKeyLines[0])) == 99
    let noKeyPlain = noKeyLines.mapIt(stripAnsi(it)).join("\n")
    check "◈ Niya" in noKeyPlain
    check "Coding agent written in Nim" in noKeyPlain
    check "Use /login to configure" notin noKeyPlain
    check "Workspace" in noKeyPlain
    check "Model" in noKeyPlain
    check "openai/gpt-4o:medium" in noKeyPlain
    check "no key — run /login" in noKeyPlain
    check "Runtime" in noKeyPlain
    check "mode:auto" in noKeyPlain
    check "Shortcuts" in noKeyPlain
    check "/login · /resume · /model" in noKeyPlain

    # With API key: shows ✓ and puts /resume first in Shortcuts.
    rt.cliApiKey = "sk-fixture-test"
    let readyPlain = buildStartupBanner(rt, 100).mapIt(stripAnsi(it)).join("\n")
    check "openai/gpt-4o:medium ✓" in readyPlain
    check "/resume · /model · /help" in readyPlain
    check "sk-fixture-test" notin readyPlain
