# Fixed-layout transcript viewport: in-app scrollback, pinned message headers, and full-screen composition for the alternate-buffer TUI.

import std/[options, strutils]
import ./[editor, terminal_io, file_preview]

const
  DefaultMaxTranscriptLines* = 20_000
  MaxCollapsibleBlocks* = 64

type
  NestedActivity = object
    # Rows relative to the expanded turn header, independent of scrollback pruning.
    start, length: int
    collapsed, details: seq[string]
    expanded: bool
  CollapsibleBlock* = object
    children: seq[NestedActivity]
    id*: string
    startLine*: int
    currentLen*: int
    segIdx*: int
    collapsedLines*: seq[string]
    expandedLines*: seq[string]
    expanded*: bool
  SegmentKind* = enum
    segUser = "you"
    segAssistant = "assistant"
    segThinking = "thinking"
    segTool = "tool"
    segNotice = "notice"

  Segment* = object
    kind*: SegmentKind
    title*: string
    prompt*: string
    entryId*: string

  ScreenSelection* = object
    anchor*, head*: ScreenPoint

  HistoryView* = object
    rows*, endLine*: int
    firstBodyRow*, pastBodyRow*: int
    lineOffset*: int  # Add to a body row to get its absolute transcript row.

  ScreenLayout* = object
    previewOpen*: bool
    previewOverlay*: bool
    leftCols*: int
    separatorCol*: int
    previewCol*: int
    previewWidth*: int
    previewRows*: int

  Transcript* = ref object
    ## Committed transcript rows plus the live (re-rendered) tail, grouped into message segments.
    segments*: seq[Segment]
    segStart*: seq[int]
    lines*: seq[string]
    lineSeg*: seq[int]
    tail*: seq[string]
    tailSeg*: int
    scrollUp*: int
    visibleRows, headerRows: int
    maxLines*: int
    prunedLines*: int
    prunedSegments*: int
    collapsibleBlocks*: seq[CollapsibleBlock]

proc beginSegment*(t: Transcript, kind: SegmentKind, title = "", entryId = "", prompt = ""): int =
  ## Open a new logical message block; committed rows and the live tail attach to it.
  ## User segments also keep the full prompt text for the pinned echo row.
  result = t.segments.len
  t.segments.add(Segment(kind: kind, title: title, entryId: entryId, prompt: prompt))
  t.segStart.add(t.lines.len)
  t.tailSeg = result

proc newTranscript*(maxLines = DefaultMaxTranscriptLines): Transcript =
  ## Create an empty transcript with a placeholder segment for boot output.
  result = Transcript(tailSeg: 0, maxLines: maxLines)
  discard result.beginSegment(segNotice)

proc currentSegment*(t: Transcript): int =
  t.segments.high

proc pinnedUserSegment(t: Transcript, segIdx: int): int

proc maxScrollUp(t: Transcript): int

proc pruneOldLines(t: Transcript) =
  if t.maxLines <= 0 or t.lines.len <= t.maxLines:
    return
  let slack = t.maxLines div 10
  let keepTarget = max(1, t.maxLines - slack)
  let dropCount = t.lines.len - keepTarget
  if dropCount <= 0:
    return
  t.lines = t.lines[dropCount .. ^1]
  t.lineSeg = t.lineSeg[dropCount .. ^1]
  t.prunedLines += dropCount
  for i in 0 ..< t.segStart.len:
    t.segStart[i] = max(0, t.segStart[i] - dropCount)

  let firstUsedSeg = if t.lineSeg.len > 0: t.lineSeg[0] else: clamp(t.tailSeg, 0, t.segments.high)
  let ownerUser = t.pinnedUserSegment(firstUsedSeg)
  let keepFromSeg = if ownerUser >= 0: ownerUser else: firstUsedSeg
  if keepFromSeg > 0 and keepFromSeg < t.segments.len:
    t.segments = t.segments[keepFromSeg .. ^1]
    t.segStart = t.segStart[keepFromSeg .. ^1]
    t.prunedSegments += keepFromSeg
    for i in 0 ..< t.lineSeg.len:
      t.lineSeg[i] = max(0, t.lineSeg[i] - keepFromSeg)
    t.tailSeg = max(0, t.tailSeg - keepFromSeg)

  t.scrollUp = clamp(t.scrollUp, 0, t.maxScrollUp())
  var keptBlocks: seq[CollapsibleBlock] = @[]
  for blk in t.collapsibleBlocks:
    let shiftedStart = blk.startLine - dropCount
    let shiftedSeg = blk.segIdx - (if keepFromSeg > 0 and keepFromSeg < t.segments.len + keepFromSeg: keepFromSeg else: 0)
    if shiftedStart >= 0 and shiftedStart + blk.currentLen <= t.lines.len and shiftedSeg >= 0 and shiftedSeg < t.segments.len:
      var nb = blk
      nb.startLine = shiftedStart
      nb.segIdx = shiftedSeg
      keptBlocks.add(nb)
  t.collapsibleBlocks = keptBlocks

proc addLines*(t: Transcript, newLines: openArray[string]) =
  ## Commit permanent transcript rows into the current segment, keeping a scrolled-up view anchored.
  if newLines.len == 0:
    return
  if t.scrollUp > 0:
    t.scrollUp += newLines.len
  let seg = t.segments.high
  for line in newLines:
    t.lines.add(line)
    t.lineSeg.add(seg)
  t.pruneOldLines()

proc addCollapsibleBlock*(t: Transcript, id: string, collapsedLines, expandedLines: seq[string]) =
  ## Append a collapsible block (starting collapsed) into the current segment.
  if collapsedLines.len == 0 or expandedLines.len == 0:
    return
  let start = t.prunedLines + t.lines.len
  t.addLines(collapsedLines)
  let startAt = start - t.prunedLines
  if startAt >= 0:
    t.collapsibleBlocks.add(CollapsibleBlock(
      id: id,
      startLine: startAt,
      currentLen: collapsedLines.len,
      segIdx: t.currentSegment(),
      collapsedLines: collapsedLines,
      expandedLines: expandedLines,
      expanded: false
    ))
    if t.collapsibleBlocks.len > MaxCollapsibleBlocks:
      t.collapsibleBlocks.delete(0)

proc updateLastCollapsibleBlock*(t: Transcript, id: string, collapsedLines, expandedLines: seq[string]): bool =
  ## Update an activity at the transcript tail without copying preceding history.
  if t.collapsibleBlocks.len == 0:
    return false
  let index = t.collapsibleBlocks.high
  let blk = t.collapsibleBlocks[index]
  if blk.id != id or blk.startLine + blk.currentLen != t.lines.len or
      blk.segIdx != t.currentSegment():
    return false
  let replacement = if blk.expanded: expandedLines else: collapsedLines
  let delta = replacement.len - blk.currentLen
  t.lines.setLen(blk.startLine)
  t.lineSeg.setLen(blk.startLine)
  for line in replacement:
    t.lines.add(line)
    t.lineSeg.add(blk.segIdx)
  t.collapsibleBlocks[index].currentLen = replacement.len
  t.collapsibleBlocks[index].collapsedLines = collapsedLines
  t.collapsibleBlocks[index].expandedLines = expandedLines
  if t.scrollUp > 0:
    t.scrollUp = max(0, t.scrollUp + delta)
  t.pruneOldLines()
  true

proc replaceBlock(t: Transcript, idx: int, setExpanded: Option[bool], refresh = false): bool =
  ## Toggle or set expansion state of a stored collapsible block (-1 = latest).
  if t.collapsibleBlocks.len == 0:
    return false
  let targetIdx = if idx < 0: t.collapsibleBlocks.high else: idx
  if targetIdx < 0 or targetIdx >= t.collapsibleBlocks.len:
    return false
  let blk = t.collapsibleBlocks[targetIdx]
  let wantExpanded = if setExpanded.isSome: setExpanded.get else: not blk.expanded
  if not refresh and wantExpanded == blk.expanded:
    return false
  if blk.startLine < 0 or blk.startLine + blk.currentLen > t.lines.len:
    return false
  let replacement = if wantExpanded: blk.expandedLines else: blk.collapsedLines
  let delta = replacement.len - blk.currentLen
  let afterIdx = blk.startLine + blk.currentLen

  var newLines = newSeqOfCap[string](t.lines.len + delta)
  var newLineSeg = newSeqOfCap[int](t.lineSeg.len + delta)
  for i in 0 ..< blk.startLine:
    newLines.add(t.lines[i])
    newLineSeg.add(t.lineSeg[i])
  for line in replacement:
    newLines.add(line)
    newLineSeg.add(blk.segIdx)
  for i in afterIdx ..< t.lines.len:
    newLines.add(t.lines[i])
    newLineSeg.add(t.lineSeg[i])
  t.lines = newLines
  t.lineSeg = newLineSeg

  for sIdx in 0 ..< t.segStart.len:
    if t.segStart[sIdx] >= afterIdx:
      t.segStart[sIdx] = max(0, t.segStart[sIdx] + delta)

  t.collapsibleBlocks[targetIdx].expanded = wantExpanded
  t.collapsibleBlocks[targetIdx].currentLen = replacement.len
  for bIdx in targetIdx + 1 ..< t.collapsibleBlocks.len:
    t.collapsibleBlocks[bIdx].startLine += delta

  if t.scrollUp > 0:
    t.scrollUp = clamp(t.scrollUp + delta, 0, t.maxScrollUp())
  else:
    t.scrollUp = clamp(t.scrollUp, 0, t.maxScrollUp())
  t.pruneOldLines()
  true

proc toggleCollapsibleBlock*(t: Transcript, idx = -1, setExpanded = none(bool)): bool =
  t.replaceBlock(idx, setExpanded)

proc toggleNested(t: Transcript, index, childIndex: int): bool =
  let child = t.collapsibleBlocks[index].children[childIndex]
  let rows = if child.expanded: child.collapsed else: child.details
  let old = t.collapsibleBlocks[index].expandedLines
  let past = child.start + child.length
  var updated = old[0 ..< child.start]
  for row in rows: updated.add("  │ " & row)
  updated.add(old[past ..< old.len])
  t.collapsibleBlocks[index].expandedLines = move(updated)
  t.collapsibleBlocks[index].children[childIndex].expanded = not child.expanded
  t.collapsibleBlocks[index].children[childIndex].length = rows.len
  for j in childIndex + 1 ..< t.collapsibleBlocks[index].children.len:
    t.collapsibleBlocks[index].children[j].start += rows.len - child.length
  t.replaceBlock(index, some(true), refresh = true)

proc toggleCollapsibleAtLine*(t: Transcript, absLine: int): bool =
  ## Toggle the collapsible block covering `absLine` (for mouse click-to-expand).
  if t.isNil or absLine < 0 or absLine >= t.lines.len:
    return false
  for i in countdown(t.collapsibleBlocks.high, 0):
    let blk = t.collapsibleBlocks[i]
    if absLine >= blk.startLine and absLine < blk.startLine + blk.currentLen:
      if blk.expanded:
        let offset = absLine - blk.startLine
        for j, child in blk.children:
          if offset >= child.start and offset < child.start + child.length:
            return t.toggleNested(i, j)
      return t.toggleCollapsibleBlock(i)
  false

proc rollupLinesRange*(t: Transcript, id: string, startLine, endLine: int,
                       collapsedHeader, expandedHeader: string,
                       minLines = 8): bool =
  ## Roll up a heavy completed turn's process rows (`[startLine ..< endLine)`) into one collapsible turn block.
  if t.isNil or startLine < 0 or endLine > t.lines.len or endLine - startLine < minLines:
    return false
  var children: seq[NestedActivity]
  for blk in t.collapsibleBlocks:
    if blk.startLine >= endLine or blk.startLine + blk.currentLen <= startLine: continue
    # Never swallow a manual expansion, a partially overlapping group, or another turn.
    if blk.expanded or blk.children.len > 0 or blk.startLine < startLine or
        blk.startLine + blk.currentLen > endLine: return false
    children.add(NestedActivity(start: 1 + blk.startLine - startLine, length: blk.currentLen,
      collapsed: blk.collapsedLines, details: blk.expandedLines))
  var innerExpanded: seq[string] = @[expandedHeader]
  for i in startLine ..< endLine:
    innerExpanded.add("  │ " & t.lines[i])
  let seg = if startLine < t.lineSeg.len: t.lineSeg[startLine] else: t.currentSegment()
  let delta = 1 - (endLine - startLine)

  var newLines = newSeqOfCap[string](t.lines.len + delta)
  var newLineSeg = newSeqOfCap[int](t.lineSeg.len + delta)
  for i in 0 ..< startLine:
    newLines.add(t.lines[i])
    newLineSeg.add(t.lineSeg[i])
  newLines.add(collapsedHeader)
  newLineSeg.add(seg)
  for i in endLine ..< t.lines.len:
    newLines.add(t.lines[i])
    newLineSeg.add(t.lineSeg[i])
  t.lines = newLines
  t.lineSeg = newLineSeg

  for sIdx in 0 ..< t.segStart.len:
    if t.segStart[sIdx] >= endLine:
      t.segStart[sIdx] = max(0, t.segStart[sIdx] + delta)
    elif t.segStart[sIdx] > startLine:
      t.segStart[sIdx] = startLine

  # Replace the inner blocks with one parent and shift later blocks.
  var keptBlocks: seq[CollapsibleBlock] = @[]
  var inserted = false
  let turnBlock = CollapsibleBlock(
    children: children, id: id,
    startLine: startLine,
    currentLen: 1,
    segIdx: seg,
    collapsedLines: @[collapsedHeader],
    expandedLines: innerExpanded,
    expanded: false
  )
  for blk in t.collapsibleBlocks:
    if blk.startLine >= startLine and blk.startLine < endLine:
      continue
    if not inserted and blk.startLine >= endLine:
      keptBlocks.add(turnBlock)
      inserted = true
    var nb = blk
    if nb.startLine >= endLine:
      nb.startLine += delta
    keptBlocks.add(nb)
  if not inserted:
    keptBlocks.add(turnBlock)
  if keptBlocks.len > MaxCollapsibleBlocks:
    keptBlocks = keptBlocks[keptBlocks.len - MaxCollapsibleBlocks .. ^1]
  t.collapsibleBlocks = keptBlocks
  if t.scrollUp > 0:
    t.scrollUp = clamp(t.scrollUp + delta, 0, t.maxScrollUp())
  true

proc toggleAllCollapsibleBlocks*(t: Transcript, expandAll: bool): int =
  ## Expand or collapse all stored collapsible blocks in a single O(N) pass; returns count changed.
  if t.collapsibleBlocks.len == 0:
    return 0
  var totalDelta = 0
  var changedIdx: seq[int] = @[]
  for i, blk in t.collapsibleBlocks:
    if blk.expanded != expandAll and blk.startLine >= 0 and blk.startLine + blk.currentLen <= t.lines.len:
      changedIdx.add(i)
      let replLen = if expandAll: blk.expandedLines.len else: blk.collapsedLines.len
      totalDelta += replLen - blk.currentLen
  if changedIdx.len == 0:
    return 0

  var newLines = newSeqOfCap[string](max(0, t.lines.len + totalDelta))
  var newLineSeg = newSeqOfCap[int](max(0, t.lineSeg.len + totalDelta))
  var pos = 0
  var cumDelta = 0
  var cPtr = 0
  var segPtr = 0

  for bIdx in 0 ..< t.collapsibleBlocks.len:
    let origStart = t.collapsibleBlocks[bIdx].startLine
    let origLen = t.collapsibleBlocks[bIdx].currentLen
    if cPtr < changedIdx.len and changedIdx[cPtr] == bIdx:
      inc cPtr
      while segPtr < t.segStart.len and t.segStart[segPtr] < origStart + origLen:
        t.segStart[segPtr] = max(0, t.segStart[segPtr] + cumDelta)
        inc segPtr
      for i in pos ..< origStart:
        newLines.add(t.lines[i])
        newLineSeg.add(t.lineSeg[i])
      let blk = t.collapsibleBlocks[bIdx]
      let replacement = if expandAll: blk.expandedLines else: blk.collapsedLines
      for line in replacement:
        newLines.add(line)
        newLineSeg.add(blk.segIdx)
      t.collapsibleBlocks[bIdx].startLine = origStart + cumDelta
      t.collapsibleBlocks[bIdx].expanded = expandAll
      t.collapsibleBlocks[bIdx].currentLen = replacement.len
      cumDelta += replacement.len - origLen
      pos = origStart + origLen
    else:
      t.collapsibleBlocks[bIdx].startLine = origStart + cumDelta

  while segPtr < t.segStart.len:
    t.segStart[segPtr] = max(0, t.segStart[segPtr] + cumDelta)
    inc segPtr
  for i in pos ..< t.lines.len:
    newLines.add(t.lines[i])
    newLineSeg.add(t.lineSeg[i])

  t.lines = newLines
  t.lineSeg = newLineSeg
  if t.scrollUp > 0:
    t.scrollUp = clamp(t.scrollUp + cumDelta, 0, t.maxScrollUp())
  else:
    t.scrollUp = clamp(t.scrollUp, 0, t.maxScrollUp())
  t.pruneOldLines()
  changedIdx.len

proc setTail*(t: Transcript, tailLines: openArray[string]) =
  ## Replace the live tail rows of the current segment without moving a scrolled-up view.
  if t.scrollUp > 0:
    t.scrollUp = max(0, t.scrollUp + tailLines.len - t.tail.len)
  t.tail = @tailLines
  t.tailSeg = t.segments.high

proc totalLines*(t: Transcript): int =
  t.lines.len + t.tail.len

proc atBottom*(t: Transcript): bool =
  t.scrollUp <= 0

proc lineAt*(t: Transcript, idx: int): string =
  if idx < 0:
    return ""
  if idx < t.lines.len:
    t.lines[idx]
  elif idx - t.lines.len < t.tail.len:
    t.tail[idx - t.lines.len]
  else:
    ""

proc segmentAt*(t: Transcript, idx: int): int =
  if idx < 0:
    return 0
  if idx < t.lineSeg.len:
    t.lineSeg[idx]
  elif idx >= t.lines.len:
    t.tailSeg
  else:
    t.segments.high

proc maxScrollUp(t: Transcript): int =
  max(0, t.totalLines() - max(1, t.visibleRows))

proc scrollBy*(t: Transcript, delta: int) =
  ## Positive delta scrolls up into history; negative returns toward the live tail.
  if delta == 0:
    return
  t.scrollUp = clamp(t.scrollUp + delta, 0, t.maxScrollUp())

proc scrollToBottom*(t: Transcript) =
  t.scrollUp = 0

proc scrollToTop*(t: Transcript) =
  t.scrollUp = t.maxScrollUp()

proc revealLine*(t: Transcript, row: int) =
  ## Place a transcript row near the center of the viewport.
  let targetEnd = row + max(1, t.visibleRows div 2) + 1
  t.scrollUp = clamp(t.totalLines() - targetEnd, 0, t.maxScrollUp())

proc pinnedUserSegment(t: Transcript, segIdx: int): int =
  ## Index of the user message that owns the turn containing segIdx, or -1 above the first prompt.
  result = -1
  var i = clamp(segIdx, 0, t.segments.high)
  while i >= 0:
    if t.segments[i].kind == segUser:
      return i
    dec i

proc renderPinnedEcho(t: Transcript, prompt: string, above, width: int): string =
  ## Borderless gray input-box row echoing the current turn's user message.
  let hint = $above & " lines above" & (if t.atBottom(): "" else: " · End ⇣")
  let prefix = "  "
  let hintW = visibleWidth(hint)
  var promptW = max(0, width - visibleWidth(prefix))
  let showHint = width >= 40 and promptW >= hintW + 16
  if showHint:
    promptW -= hintW + 1
  var row = prefix & truncateVisible(prompt, promptW, ellipsis = "…")
  if showHint:
    row.add(spaces(max(1, width - visibleWidth(row) - hintW)))
    row.add(hint)
  userBarRow(row, width)

proc renderStickyHeader*(t: Transcript, segIdx, above, width: int): string =
  ## Pin the turn's user message above the topmost visible row, in a gray bar.
  ## Fall back to the owning segment's label
  ## when the viewport starts above the first user message (boot banner, notes).
  let userIdx = t.pinnedUserSegment(segIdx)
  if userIdx >= 0:
    let prompt = (if t.segments[userIdx].prompt.len > 0: t.segments[userIdx].prompt
                  else: t.segments[userIdx].title).replace("\r", " ").replace("\n", " ").strip()
    if prompt.len > 0:
      return t.renderPinnedEcho(prompt, above, width)
  let seg = t.segments[clamp(segIdx, 0, t.segments.high)]
  let label = case seg.kind
    of segUser: styleBrand("you")
    of segAssistant: styleBrand("assistant")
    of segThinking: styleMuted("thinking")
    of segTool: styleTool("· tool")
    of segNotice: styleBrand("• note")
  let rightText = styleMuted($above & " lines above" & (if t.atBottom(): "" else: " · End ⇣"))
  let prefix = styleBorder("── ")
  let fixedW = visibleWidth(prefix) + visibleWidth(rightText) + 2
  var leftText = label
  let title = seg.title.replace("\r", " ").replace("\n", " ").strip()
  let titleAvail = width - fixedW - 10
  if title.len > 0 and titleAvail > 4:
    leftText.add(styleMuted(" · " & truncateVisible(title, titleAvail)))
  let fill = max(1, width - fixedW - visibleWidth(leftText))
  let header = prefix & leftText & styleBorder(" " & "─".repeat(fill) & " ") & rightText
  fitScreenRow(header, width)

proc renderHistory*(t: Transcript, width, rows: int): seq[string] =
  ## Show up to one page of history while following the live tail or a scrolled position.
  result = newSeq[string](max(0, rows))
  t.visibleRows = rows
  t.headerRows = 0
  if rows <= 0:
    return
  t.scrollUp = clamp(t.scrollUp, 0, t.maxScrollUp())
  let total = t.totalLines()
  if total == 0:
    return
  let inner = max(1, width)
  let endIdx = total - t.scrollUp
  var startIdx = max(0, endIdx - rows)
  if startIdx > 0 and rows > 1:
    let seg = t.segmentAt(startIdx + 1)
    if t.segStart[seg] < startIdx:
      inc startIdx
      result[0] = t.renderStickyHeader(seg, startIdx, inner)
      t.headerRows = 1
  var row = t.headerRows
  var idx = startIdx
  while idx < endIdx and row < rows:
    let line = t.lineAt(idx)
    if idx < t.lines.len and line.len > 0 and t.segments[t.lineSeg[idx]].kind == segUser:
      result[row] = userBarRow(line, inner)
    else:
      result[row] = fitScreenRow(line, inner)
    inc idx
    inc row

proc composeMainScreen(t: Transcript, ed: InputEditor, status: EditorStatusInfo, cols, rows: int,
                       caret: ptr EditorCaret = nil): seq[string] =
  ## Build the ordinary full-width transcript + docked input frame.
  let width = max(1, cols - 1)
  var dockLines = renderEditorFrame(ed, status, width, max(2, rows - 2), caret)
  if dockLines.len > rows - 2:
    dockLines.setLen(max(1, rows - 2))
  let historyRows = max(0, rows - dockLines.len)
  if not caret.isNil:
    caret[].row = clamp(caret[].row + historyRows, 0, max(0, rows - 1))
  result = t.renderHistory(width, historyRows)
  for line in dockLines:
    result.add(fitScreenRow(line, width))
  if result.len > rows:
    result.setLen(rows)
  elif result.len < rows:
    result.add(newSeq[string](rows - result.len))

proc composeScreen*(t: Transcript, ed: InputEditor, status: EditorStatusInfo, cols, rows: int,
                    caret: ptr EditorCaret = nil): seq[string] =
  ## Build one full-screen frame: scrollable transcript on top, docked input box + status line pinned to the bottom rows.
  ## The rightmost column is left free so painting a row can never trigger terminal auto-wrap.
  composeMainScreen(t, ed, status, cols, rows, caret)

proc composeScreenWithPreview*(t: Transcript, ed: InputEditor, status: EditorStatusInfo,
                               cols, rows: int, preview: FilePreviewState,
                               caret: ptr EditorCaret = nil): tuple[frame: seq[string], layout: ScreenLayout] =
  ## Compose the full frame with a read-only file preview pane when one is open.
  ## Wide terminals split the screen; narrow terminals show the preview above the dock.
  let usable = max(1, cols - 1)
  let previewActive = not preview.isNil and preview.open
  if not previewActive:
    result.frame = composeMainScreen(t, ed, status, cols, rows, caret)
    result.layout = ScreenLayout(previewOpen: false, previewOverlay: false,
      leftCols: usable, separatorCol: -1, previewCol: 0, previewWidth: 0, previewRows: 0)
    return
  if usable >= MinSplitPreviewCols:
    let rightCols = clamp(usable div 2, 36, 84)
    let leftCols = usable - rightCols - 1
    let leftFrame = composeMainScreen(t, ed, status, leftCols + 1, rows, caret)
    let previewLines = renderPreviewPane(preview, rightCols, rows)
    let separator = styleBorder("│")
    for row in 0 ..< rows:
      let left = if row < leftFrame.len: leftFrame[row] else: ""
      let right = if row < previewLines.len: previewLines[row] else: ""
      let leftPadded = padRightVisible(fitScreenRow(left, leftCols), leftCols)
      let rightPadded = padRightVisible(fitScreenRow(right, rightCols), rightCols)
      result.frame.add(fitScreenRow(leftPadded & separator & rightPadded, usable))
    result.layout = ScreenLayout(previewOpen: true, previewOverlay: false,
      leftCols: leftCols, separatorCol: leftCols, previewCol: leftCols + 1,
      previewWidth: rightCols, previewRows: rows)
    return
  var dockLines = renderEditorFrame(ed, status, usable, max(2, rows - 2), caret)
  if dockLines.len > rows - 2:
    dockLines.setLen(max(1, rows - 2))
  let historyRows = max(0, rows - dockLines.len)
  if not caret.isNil:
    caret[].row = clamp(caret[].row + historyRows, 0, max(0, rows - 1))
  let previewLines = renderPreviewPane(preview, usable, historyRows)
  for row in 0 ..< historyRows:
    let line = if row < previewLines.len: previewLines[row] else: ""
    result.frame.add(fitScreenRow(line, usable))
  for line in dockLines:
    result.frame.add(fitScreenRow(line, usable))
  while result.frame.len < rows:
    result.frame.add("")
  if result.frame.len > rows:
    result.frame.setLen(rows)
  result.layout = ScreenLayout(previewOpen: true, previewOverlay: true,
    leftCols: usable, separatorCol: -1, previewCol: 0,
    previewWidth: usable, previewRows: historyRows)

proc historyView*(t: Transcript): HistoryView =
  let past = t.totalLines() - t.scrollUp
  HistoryView(rows: t.visibleRows, endLine: t.prunedLines + past,
    firstBodyRow: t.headerRows, pastBodyRow: min(t.visibleRows, past),
    lineOffset: t.prunedLines + max(0, past - t.visibleRows))

proc historyPoint*(view: HistoryView, point: ScreenPoint): ScreenPoint =
  if view.pastBodyRow <= view.firstBodyRow: return (view.lineOffset, point.col)
  (view.lineOffset + clamp(point.row, view.firstBodyRow, view.pastBodyRow - 1), point.col)

proc scrollForDrag*(t: Transcript, view: HistoryView, pointerRow: int): bool =
  ## Advance one edge-scroll tick and report whether the viewport moved.
  let previous = t.scrollUp
  if pointerRow <= view.firstBodyRow:
    t.scrollBy(1)
  elif pointerRow >= view.pastBodyRow - 1:
    t.scrollBy(-1)
  t.scrollUp != previous

proc selectionBounds(selection: ScreenSelection): tuple[first, last: ScreenPoint] =
  if selection.anchor <= selection.head: (selection.anchor, selection.head)
  else: (selection.head, selection.anchor)

proc selectionColumns(first, last: ScreenPoint, row: int): tuple[start, past: int] =
  let start = if row == first.row: first.col else: 0
  let past = if row == last.row: last.col + 1 else: high(int)
  (start, past)

proc highlightSelection*(frame: var seq[string], selection: ScreenSelection,
                         lineOffset = 0, firstRow = 0, pastRow = high(int)) =
  if selection.anchor == selection.head: return
  let (first, last) = selection.selectionBounds()
  let top = max(firstRow, first.row - lineOffset)
  let bottom = min(min(pastRow - 1, frame.high), last.row - lineOffset)
  for row in top .. bottom:
    let (start, past) = selectionColumns(first, last, row + lineOffset)
    frame[row] = selectScreenCells(frame[row], start, past, paint = true)

proc selectedText*(frame: openArray[string], selection: ScreenSelection, caret: ScreenPoint): string =
  let (first, last) = selection.selectionBounds()
  for row in first.row .. min(last.row, frame.high):
    if row > first.row: result.add('\n')
    let (start, past) = selectionColumns(first, last, row)
    let marker = if not colorsActive() and caret.row == row: caret.col else: -1
    result.add(selectScreenCells(frame[row], start, past, cursorMarker = marker).strip(leading = false, chars = {' '}))

proc selectedHistoryText*(t: Transcript, selection: ScreenSelection, width: int,
                          view: HistoryView, frame: openArray[string]): string =
  let (first, last) = selection.selectionBounds()
  let startLine = max(first.row, min(t.prunedLines, view.lineOffset + view.firstBodyRow))
  for row in startLine .. min(last.row, max(view.endLine, t.prunedLines + t.totalLines()) - 1):
    if row > startLine: result.add('\n')
    let (start, past) = selectionColumns(first, last, row)
    let screenRow = row - view.lineOffset
    let line = if screenRow in view.firstBodyRow ..< view.pastBodyRow: frame[screenRow]
               else: fitScreenRow(t.lineAt(row - t.prunedLines), width)
    result.add(selectScreenCells(line, start, past).strip(leading = false, chars = {' '}))

proc paintDiff*(previous, frame: seq[string], fullRepaint = false,
                historyRows = 0, scrollRows = 0): string =
  ## Repaint changed rows. For a matching history shift, let the terminal move
  ## the existing body rows while keeping the header and dock in place.
  let full = fullRepaint or previous.len != frame.len
  var scroll = false
  if not full and historyRows in 3 .. frame.len and
      scrollRows != 0 and abs(scrollRows) < historyRows - 2:
    let first = max(1, 1 - scrollRows)
    let past = min(historyRows, historyRows - scrollRows)
    var reused = 0
    for row in first ..< past:
      if previous[row + scrollRows] != frame[row]:
        reused = 0
        break
      if previous[row] != frame[row]:
        inc reused
    scroll = reused > abs(scrollRows)
  if scroll:
    result.add("\x1b[0m\x1b[2;" & $historyRows & "r\x1b[" & $abs(scrollRows) &
      (if scrollRows > 0: "S" else: "T") & "\x1b[r")
  for i in 0 ..< frame.len:
    let moves = scroll and i in 1 ..< historyRows
    let oldRow = if moves: i + scrollRows else: i
    let exposed = moves and oldRow notin 1 ..< historyRows
    let oldText = if full or exposed: "" else: previous[oldRow]
    if full or oldText != frame[i] or (exposed and colorsActive()):
      if full or exposed or oldText.len == 0:
        result.add("\x1b[" & $(i + 1) & ";1H" & paintCanvasRow(frame[i]))
      else:
        result.add(paintRowDiff(oldText, frame[i], i + 1))
