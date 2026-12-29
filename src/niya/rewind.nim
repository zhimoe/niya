# File-level rewind: move a session's branch and put tracked files back.

import std/[json, options, os, sets, strutils, tables]
import ./[types, config, session, file_snapshots, trust, sha256, utf8, storage_paths, tools]

type
  RewindJournalStatus* = enum
    rjsInProgress = "in_progress"
    rjsPartialFailure = "partial_failure"
    rjsBranchMoveFailed = "branch_move_failed"
    rjsRollbackPartialFailure = "rollback_partial_failure"
    rjsRollbackBranchFailed = "rollback_branch_failed"
    rjsUnreadable = "unreadable"

  RewindActionKind* = enum
    raRestore = "restore"
    raDelete = "delete"
    raSkip = "skip"

  RewindPreviewFile* = object
    path*: string
    displayPath*: string
    action*: RewindActionKind
    conflict*: bool
    reason*: string
    diff*: string

  RewindPreview* = object
    targetEntryId*: string
    canRewind*: bool
    conflicts*: int
    files*: seq[RewindPreviewFile]
    skipped*: seq[string]

  RewindAction* = object
    kind*: RewindActionKind
    path*: string
    displayPath*: string
    rel*: string
    targetHash*: string
    expectHash*: string
    targetExists*: bool
    expectExists*: bool
    mode*: int
    reason*: string

  RewindPlan* = object
    targetEntryId*: string
    actions*: seq[RewindAction]
    skipped*: seq[string]

  RewindFileStatus* = enum
    rfsPlanned = "planned"
    rfsRestored = "restored"
    rfsDeleted = "deleted"
    rfsSkipped = "skipped"
    rfsFailed = "failed"

  RewindRecoveryMode* = enum
    rrmResume = "resume"
    rrmRollback = "rollback"

  RewindFileResult* = object
    path*: string
    displayPath*: string
    reason*: string
    status*: RewindFileStatus

  RewindResult* = object
    targetEntryId*: string
    dryRun*: bool
    filesMoved*: bool
    branchMoved*: bool
    errorMessage*: string
    journalPath*: string
    files*: seq[RewindFileResult]

  Side = object
    exists: bool
    hash: string

  Fold = object
    path: string
    rel: string
    base: Side
    current: Side
    want: Side
    mode: int
    seen: bool

proc sameSide(a, b: Side): bool =
  a.exists == b.exists and (not a.exists or a.hash == b.hash)

proc sideOf(exists: bool, hash: string): Side =
  Side(exists: exists, hash: (if exists: hash else: ""))

proc foldKey(record: FileChangeRecord): string =
  if record.rel.len > 0: "rel:" & record.rel else: "abs:" & record.path

proc addRecord(folds: var OrderedTable[string, Fold], record: FileChangeRecord, undo: bool) =
  let key = foldKey(record)
  var fold = folds.mgetOrPut(key, Fold(path: record.path, rel: record.rel))
  if record.path.len > 0:
    fold.path = record.path
  if record.rel.len > 0:
    fold.rel = record.rel
  let before = sideOf(record.existedBefore, record.beforeHash)
  let after = sideOf(record.existedAfter, record.afterHash)
  if not fold.seen:
    fold.base = before
    fold.current = before
    fold.want = before
    fold.seen = true
  if undo:
    fold.current = after
  else:
    fold.want = after
  if record.mode > 0:
    fold.mode = record.mode
  folds[key] = fold

proc resolvePath(sm: SessionManager, fold: Fold): string =
  if fold.rel.len > 0:
    safeCanonicalPath(sm.cwd / fold.rel)
  elif fold.path.len > 0:
    safeCanonicalPath(fold.path)
  else:
    ""

proc isRewindPathAllowed(cwd, path: string): tuple[ok: bool, reason: string] =
  if path.len == 0 or not isPathWithinDir(cwd, path):
    return (false, "outside the session workspace")
  if isGitInternalPath(path):
    return (false, "inside .git")
  let sec = newSecurityPolicy(cwd, getAgentDir(), smAuto)
  let (sensitive, reason) = sec.isSensitivePath(path)
  if sensitive:
    return (false, reason)
  (true, "")

proc planRewind*(sm: SessionManager, store: FileSnapshotStore, targetEntryId: string): RewindPlan =
  ## Compute the undo/redo file changes for moving the branch to `targetEntryId`.
  if not sm.indexById.hasKey(targetEntryId):
    raise newException(ValueError, "Unknown session entry: " & targetEntryId)
  result.targetEntryId = targetEntryId

  let oldPath = sm.pathTo(sm.leafId)
  let targetPath = sm.pathTo(targetEntryId)
  var lca = 0
  while lca < oldPath.len and lca < targetPath.len and oldPath[lca].id == targetPath[lca].id:
    inc lca

  var undoIds = initHashSet[string]()
  for i in lca ..< oldPath.len:
    undoIds.incl(oldPath[i].id)
  var redoIds = initHashSet[string]()
  for i in lca ..< targetPath.len:
    redoIds.incl(targetPath[i].id)

  var undoRecords: seq[FileChangeRecord] = @[]
  var redoRecords: seq[FileChangeRecord] = @[]
  for record in store.loadIndex():
    if record.entryId in undoIds:
      undoRecords.add(record)
    elif record.entryId in redoIds:
      redoRecords.add(record)

  var folds = initOrderedTable[string, Fold]()
  for record in undoRecords:
    folds.addRecord(record, undo = true)
  for record in redoRecords:
    folds.addRecord(record, undo = false)

  for _, fold in folds:
    if not fold.seen or sameSide(fold.current, fold.want):
      continue
    let path = resolvePath(sm, fold)
    let pathCheck = isRewindPathAllowed(sm.cwd, path)
    if not pathCheck.ok:
      result.skipped.add((if fold.rel.len > 0: fold.rel else: fold.path) & ": " & pathCheck.reason)
      continue
    var action = RewindAction(
      path: path,
      displayPath: (if fold.rel.len > 0: fold.rel else: fold.path),
      rel: fold.rel,
      targetHash: fold.want.hash,
      expectHash: fold.current.hash,
      targetExists: fold.want.exists,
      expectExists: fold.current.exists,
      mode: fold.mode and 0o777
    )
    if fold.want.exists:
      if store.loadBlob(fold.want.hash).isNone:
        action.kind = raSkip
        action.reason = "missing snapshot blob"
        result.actions.add(action)
        result.skipped.add(action.displayPath & ": missing snapshot blob")
        continue
      action.kind = raRestore
    else:
      action.kind = raDelete
    result.actions.add(action)

proc hasBlockingFailure(res: RewindResult): bool =
  for file in res.files:
    if file.status == rfsFailed:
      return true

proc writeJournal(store: FileSnapshotStore, plan: RewindPlan,
                  outcomes: openArray[RewindFileResult] = [],
                  status = rjsInProgress, sourceLeafId = ""): bool =
  try:
    createStorageDir(store.root)
    var actions = newJArray()
    for action in plan.actions:
      actions.add(%*{
        "kind": $action.kind,
        "path": action.path,
        "displayPath": action.displayPath,
        "rel": action.rel,
        "targetHash": action.targetHash,
        "expectHash": action.expectHash,
        "targetExists": action.targetExists,
        "expectExists": action.expectExists,
        "mode": action.mode,
        "reason": action.reason
      })
    var completed = newJArray()
    for outcome in outcomes:
      completed.add(%*{
        "path": outcome.path,
        "displayPath": outcome.displayPath,
        "status": $outcome.status,
        "reason": outcome.reason
      })
    let node = %*{
      "version": 1,
      "status": $status,
      "sourceLeafId": sourceLeafId,
      "targetEntryId": plan.targetEntryId,
      "startedAt": nowIsoUtc(),
      "actions": actions,
      "results": completed
    }
    writeFileAtomic(storagePath(store.journalPath), encodeJsonUtf8(node))
    return true
  except CatchableError:
    false

proc previewRewind*(sm: SessionManager, store: FileSnapshotStore, targetEntryId: string): RewindPreview =
  ## Non-mutating rewind preview returning per-file action, conflict detection, and unified diff.
  let plan = planRewind(sm, store, targetEntryId)
  result.targetEntryId = plan.targetEntryId
  result.skipped = plan.skipped
  result.canRewind = true
  for action in plan.actions:
    var item = RewindPreviewFile(
      path: action.path,
      displayPath: action.displayPath,
      action: action.kind,
      reason: action.reason
    )
    if action.kind != raSkip:
      let nativePath = storagePath(action.path)
      let currentIsDir = dirExists(nativePath)
      let currentExists = fileExists(nativePath)
      var currentContent = ""
      var conflict = currentIsDir or (currentExists != action.expectExists)
      if currentExists and not currentIsDir:
        try:
          currentContent = readFile(nativePath)
          if not conflict:
            conflict = sha256Hex(currentContent) != action.expectHash
        except CatchableError:
          conflict = true
      item.conflict = conflict
      if conflict:
        inc result.conflicts
        item.reason = if currentIsDir: "target path is a directory"
          else: "file modified outside tracked history"
      let targetContent = if action.kind == raRestore:
          let b = store.loadBlob(action.targetHash)
          if b.isSome: b.get else: ""
        else: ""
      if currentContent.len + targetContent.len <= 256 * 1024 and '\0' notin currentContent and '\0' notin targetContent:
        item.diff = buildSimpleUnifiedDiff(action.displayPath, currentContent, targetContent)
    result.files.add(item)

proc applyRewind*(sm: SessionManager, store: FileSnapshotStore, plan: RewindPlan,
                  force = false, dryRun = false, moveFiles = true,
                  moveBranch = true): RewindResult =
  ## Apply a plan: restore/delete files, then move the session branch.
  result.targetEntryId = plan.targetEntryId
  result.dryRun = dryRun

  if dryRun:
    for action in plan.actions:
      result.files.add(RewindFileResult(
        path: action.path,
        displayPath: action.displayPath,
        reason: (if action.kind == raSkip: action.reason else: ""),
        status: (if action.kind == raSkip: rfsSkipped else: rfsPlanned)
      ))
    return

  if moveFiles and plan.actions.len > 0 and not writeJournal(store, plan, sourceLeafId = sm.leafId):
    result.errorMessage = "Cannot write the rewind journal; no files were changed."
    return

  if moveFiles:
    for action in plan.actions:
      var fileResult = RewindFileResult(path: action.path, displayPath: action.displayPath)
      if action.kind == raSkip:
        fileResult.status = rfsSkipped
        fileResult.reason = action.reason
        result.files.add(fileResult)
        continue

      let nativePath = storagePath(action.path)
      let currentIsDir = dirExists(nativePath)
      let currentExists = fileExists(nativePath)
      var conflict = currentIsDir or (currentExists != action.expectExists)
      if not conflict and currentExists:
        try:
          conflict = sha256Hex(readFile(nativePath)) != action.expectHash
        except CatchableError:
          conflict = true
      if conflict and not force:
        fileResult.status = rfsSkipped
        fileResult.reason = if currentIsDir:
            "target path is a directory (use --force to inspect)"
          else:
            "file changed since Niya last wrote it (use --force to overwrite)"
        result.files.add(fileResult)
        continue

      if action.kind == raRestore:
        let blob = store.loadBlob(action.targetHash)
        if blob.isNone:
          fileResult.status = rfsSkipped
          fileResult.reason = "missing snapshot blob"
        elif restoreFile(action.path, blob.get, action.mode):
          fileResult.status = rfsRestored
        else:
          fileResult.status = rfsFailed
          fileResult.reason = "could not restore file"
      else:
        try:
          if dirExists(nativePath):
            fileResult.status = rfsFailed
            fileResult.reason = "target path is a directory"
          else:
            if fileExists(nativePath):
              removeFile(nativePath)
            fileResult.status = rfsDeleted
        except CatchableError as e:
          fileResult.status = rfsFailed
          fileResult.reason = e.msg
      result.files.add(fileResult)

  if moveFiles and hasBlockingFailure(result):
    var failedPaths: seq[string] = @[]
    var movedAny = false
    for file in result.files:
      if file.status == rfsFailed:
        failedPaths.add(file.displayPath)
      elif file.status in {rfsRestored, rfsDeleted}:
        movedAny = true
    result.filesMoved = movedAny
    result.branchMoved = false
    result.journalPath = store.journalPath
    if not writeJournal(store, plan, result.files, status = rjsPartialFailure, sourceLeafId = sm.leafId):
      result.errorMessage = "Rewind failed and recovery journal could not be updated: " & store.journalPath
      return
    result.errorMessage = "Rewind failed for " & $failedPaths.len & " file(s) (" &
      failedPaths.join(", ") & "); session branch was not moved. Journal kept at " &
      store.journalPath
    return

  var movedAny = false
  for file in result.files:
    if file.status in {rfsRestored, rfsDeleted}:
      movedAny = true
      break

  if not moveBranch:
    result.branchMoved = false
    result.filesMoved = moveFiles and movedAny
  elif sm.branchTo(plan.targetEntryId):
    result.branchMoved = true
    result.filesMoved = moveFiles and movedAny
  else:
    if moveFiles and plan.actions.len > 0:
      result.journalPath = store.journalPath
      if not writeJournal(store, plan, result.files, status = rjsBranchMoveFailed, sourceLeafId = sm.leafId):
        result.errorMessage = "Rewind failed and recovery journal could not be updated: " & store.journalPath
        return
    result.errorMessage = "Could not move the session branch to " & plan.targetEntryId
    return

  if moveFiles:
    store.clearRewindJournal()

proc planSummary*(plan: RewindPlan): string =
  var restored = 0
  var deleted = 0
  var skipped = 0
  for action in plan.actions:
    case action.kind
    of raRestore: inc restored
    of raDelete: inc deleted
    of raSkip: inc skipped
  var parts: seq[string] = @[]
  if restored > 0: parts.add($restored & " restored")
  if deleted > 0: parts.add($deleted & " deleted")
  if skipped > 0: parts.add($skipped & " skipped")
  if plan.skipped.len > 0: parts.add($plan.skipped.len & " not tracked")
  if parts.len == 0: "no file changes" else: parts.join(", ")

proc resultToJson*(res: RewindResult): JsonNode =
  var files = newJArray()
  for file in res.files:
    files.add(%*{
      "path": file.path,
      "displayPath": file.displayPath,
      "status": $file.status,
      "reason": file.reason
    })
  result = %*{
    "entryId": res.targetEntryId,
    "dryRun": res.dryRun,
    "filesMoved": res.filesMoved,
    "branchMoved": res.branchMoved,
    "error": res.errorMessage,
    "files": files
  }
  if res.journalPath.len > 0:
    result["journalPath"] = %res.journalPath

proc planToJson*(plan: RewindPlan): JsonNode =
  var actions = newJArray()
  for action in plan.actions:
    actions.add(%*{
      "kind": $action.kind,
      "path": action.path,
      "displayPath": action.displayPath,
      "rel": action.rel,
      "targetExists": action.targetExists,
      "expectExists": action.expectExists,
      "reason": action.reason
    })
  result = %*{
    "entryId": plan.targetEntryId,
    "actions": actions,
    "skipped": plan.skipped
  }

type
  RewindJournalInfo* = object
    pending*: bool
    path*: string
    sourceLeafId*: string
    targetEntryId*: string
    status*: RewindJournalStatus
    startedAt*: string
    raw*: JsonNode

proc inspectRewindJournal*(sm: SessionManager): RewindJournalInfo =
  ## Inspect any unfinished rewind journal for `sm`.
  let storeOpt = openFileSnapshotStore(sm)
  if storeOpt.isNone or not storeOpt.get.hasRewindJournal:
    return RewindJournalInfo(pending: false)
  result.pending = true
  result.path = storeOpt.get.journalPath
  let rawOpt = storeOpt.get.readRewindJournal()
  if rawOpt.isSome:
    result.raw = rawOpt.get
    result.sourceLeafId = result.raw{"sourceLeafId"}.getStr("")
    result.targetEntryId = result.raw{"targetEntryId"}.getStr("")
    result.status = parseEnum[RewindJournalStatus](result.raw{"status"}.getStr("in_progress"), rjsUnreadable)
    result.startedAt = result.raw{"startedAt"}.getStr("")
  else:
    result.status = rjsUnreadable

proc journalInfoToJson*(info: RewindJournalInfo): JsonNode =
  result = %*{
    "pending": info.pending,
    "path": info.path,
    "sourceLeafId": info.sourceLeafId,
    "targetEntryId": info.targetEntryId,
    "status": $info.status,
    "startedAt": info.startedAt
  }
  if not info.raw.isNil:
    result["journal"] = info.raw

proc clearPendingRewindJournal*(sm: SessionManager): bool =
  ## Remove a pending rewind journal after the user reconciles workspace state.
  let storeOpt = openFileSnapshotStore(sm)
  if storeOpt.isNone or not storeOpt.get.hasRewindJournal:
    return false
  storeOpt.get.clearRewindJournal()
  not storeOpt.get.hasRewindJournal

proc fileMatchesState(nativePath: string, expectedExists: bool, expectedHash: string): bool =
  if dirExists(nativePath):
    return false
  let exists = fileExists(nativePath)
  if exists != expectedExists:
    return false
  if not expectedExists:
    return true
  try:
    sha256Hex(readFile(nativePath)) == expectedHash
  except CatchableError:
    false

proc parseJournalPlan(raw: JsonNode): RewindPlan =
  result.targetEntryId = raw{"targetEntryId"}.getStr("")
  let actionsNode = raw{"actions"}
  if not actionsNode.isNil and actionsNode.kind == JArray:
    for item in actionsNode.items:
      let kind = case item{"kind"}.getStr("")
        of "restore": raRestore
        of "delete": raDelete
        else: raSkip
      result.actions.add(RewindAction(
        kind: kind,
        path: item{"path"}.getStr(""),
        displayPath: item{"displayPath"}.getStr(""),
        rel: item{"rel"}.getStr(""),
        targetHash: item{"targetHash"}.getStr(""),
        expectHash: item{"expectHash"}.getStr(""),
        targetExists: item{"targetExists"}.getBool(false),
        expectExists: item{"expectExists"}.getBool(false),
        mode: item{"mode"}.getInt(0),
        reason: item{"reason"}.getStr("")
      ))

proc recoverRewindJournal*(sm: SessionManager, mode: RewindRecoveryMode,
                           force = false): RewindResult =
  ## Reconcile a pending rewind journal by resuming the interrupted rewind or
  ## rolling back partially moved files to their pre-rewind state.
  let storeOpt = openFileSnapshotStore(sm)
  if storeOpt.isNone or not storeOpt.get.hasRewindJournal:
    return RewindResult(errorMessage: "No pending rewind journal found.")
  let store = storeOpt.get
  let rawOpt = store.readRewindJournal()
  if rawOpt.isNone:
    return RewindResult(journalPath: store.journalPath,
      errorMessage: "Rewind journal is unreadable: " & store.journalPath)
  let raw = rawOpt.get
  let plan = parseJournalPlan(raw)
  let sourceLeafId = raw{"sourceLeafId"}.getStr(sm.leafId)
  result.targetEntryId = plan.targetEntryId

  if mode == rrmResume:
    if plan.targetEntryId.len == 0 or not sm.indexById.hasKey(plan.targetEntryId):
      result.journalPath = store.journalPath
      result.errorMessage = "Journal target entry is missing from session: " & plan.targetEntryId
      return
    for action in plan.actions:
      var fileResult = RewindFileResult(path: action.path, displayPath: action.displayPath)
      if action.kind == raSkip:
        fileResult.status = rfsSkipped
        fileResult.reason = action.reason
        result.files.add(fileResult)
        continue
      let pathCheck = isRewindPathAllowed(sm.cwd, action.path)
      if not pathCheck.ok:
        fileResult.status = rfsFailed
        fileResult.reason = pathCheck.reason
        result.files.add(fileResult)
        continue
      let nativePath = storagePath(action.path)
      if fileMatchesState(nativePath, action.targetExists, action.targetHash):
        fileResult.status = if action.kind == raRestore: rfsRestored else: rfsDeleted
        fileResult.reason = "already at target state"
        result.files.add(fileResult)
        continue
      if not force and not fileMatchesState(nativePath, action.expectExists, action.expectHash):
        fileResult.status = rfsSkipped
        fileResult.reason = "file changed since rewind started (use --force to overwrite)"
        result.files.add(fileResult)
        continue
      if action.kind == raRestore:
        let blob = store.loadBlob(action.targetHash)
        if blob.isNone:
          fileResult.status = rfsFailed
          fileResult.reason = "missing target snapshot blob"
        elif restoreFile(action.path, blob.get, action.mode):
          fileResult.status = rfsRestored
        else:
          fileResult.status = rfsFailed
          fileResult.reason = "could not restore file"
      else:
        try:
          if dirExists(nativePath):
            fileResult.status = rfsFailed
            fileResult.reason = "target path is a directory"
          else:
            if fileExists(nativePath):
              removeFile(nativePath)
            fileResult.status = rfsDeleted
        except CatchableError as e:
          fileResult.status = rfsFailed
          fileResult.reason = e.msg
      result.files.add(fileResult)

    if hasBlockingFailure(result):
      var failedPaths: seq[string] = @[]
      for file in result.files:
        if file.status == rfsFailed: failedPaths.add(file.displayPath)
        elif file.status in {rfsRestored, rfsDeleted}: result.filesMoved = true
      result.journalPath = store.journalPath
      if not writeJournal(store, plan, result.files, status = rjsPartialFailure, sourceLeafId = sourceLeafId):
        result.errorMessage = "Rewind failed and recovery journal could not be updated: " & store.journalPath
        return
      result.errorMessage = "Resume failed for " & $failedPaths.len & " file(s) (" &
        failedPaths.join(", ") & "); session branch was not moved."
      return

    if sm.leafId == plan.targetEntryId or sm.branchTo(plan.targetEntryId):
      result.branchMoved = true
      for file in result.files:
        if file.status in {rfsRestored, rfsDeleted}:
          result.filesMoved = true
          break
      store.clearRewindJournal()
    else:
      result.journalPath = store.journalPath
      if not writeJournal(store, plan, result.files, status = rjsBranchMoveFailed, sourceLeafId = sourceLeafId):
        result.errorMessage = "Rewind failed and recovery journal could not be updated: " & store.journalPath
        return
      result.errorMessage = "Could not move the session branch to " & plan.targetEntryId
  else:
    # Rollback partially moved files back to their pre-rewind state and restore the original branch leaf.
    for action in plan.actions:
      var fileResult = RewindFileResult(path: action.path, displayPath: action.displayPath)
      if action.kind == raSkip:
        fileResult.status = rfsSkipped
        fileResult.reason = action.reason
        result.files.add(fileResult)
        continue
      let pathCheck = isRewindPathAllowed(sm.cwd, action.path)
      if not pathCheck.ok:
        fileResult.status = rfsFailed
        fileResult.reason = pathCheck.reason
        result.files.add(fileResult)
        continue
      let nativePath = storagePath(action.path)
      if fileMatchesState(nativePath, action.expectExists, action.expectHash):
        fileResult.status = rfsSkipped
        fileResult.reason = "already at pre-rewind state"
        result.files.add(fileResult)
        continue
      if not force and not fileMatchesState(nativePath, action.targetExists, action.targetHash):
        fileResult.status = rfsSkipped
        fileResult.reason = "file changed outside rewind (use --force to overwrite)"
        result.files.add(fileResult)
        continue
      if action.expectExists:
        let blob = store.loadBlob(action.expectHash)
        if blob.isNone:
          fileResult.status = rfsFailed
          fileResult.reason = "missing pre-rewind snapshot blob"
        elif restoreFile(action.path, blob.get, action.mode):
          fileResult.status = rfsRestored
          result.filesMoved = true
        else:
          fileResult.status = rfsFailed
          fileResult.reason = "could not restore pre-rewind file"
      else:
        try:
          if dirExists(nativePath):
            fileResult.status = rfsFailed
            fileResult.reason = "target path is a directory"
          else:
            if fileExists(nativePath):
              removeFile(nativePath)
            fileResult.status = rfsDeleted
            result.filesMoved = true
        except CatchableError as e:
          fileResult.status = rfsFailed
          fileResult.reason = e.msg
      result.files.add(fileResult)

    if hasBlockingFailure(result):
      var failedPaths: seq[string] = @[]
      for file in result.files:
        if file.status == rfsFailed: failedPaths.add(file.displayPath)
      result.journalPath = store.journalPath
      if not writeJournal(store, plan, result.files, status = rjsRollbackPartialFailure, sourceLeafId = sourceLeafId):
        result.errorMessage = "Rewind failed and recovery journal could not be updated: " & store.journalPath
        return
      result.errorMessage = "Rollback failed for " & $failedPaths.len & " file(s) (" &
        failedPaths.join(", ") & "); journal retained."
      return

    if sourceLeafId.len > 0 and sm.leafId != sourceLeafId:
      if not sm.indexById.hasKey(sourceLeafId) or not sm.branchTo(sourceLeafId):
        result.journalPath = store.journalPath
        if not writeJournal(store, plan, result.files, status = rjsRollbackBranchFailed, sourceLeafId = sourceLeafId):
          result.errorMessage = "Rewind failed and recovery journal could not be updated: " & store.journalPath
          return
        result.errorMessage = "Files were rolled back, but the session branch could not return to " & sourceLeafId
        return
      result.branchMoved = true

    store.clearRewindJournal()

proc executeRewind*(sm: SessionManager, entryId: string,
                    moveFiles = true, force = false, dryRun = false,
                    moveBranch = true): tuple[
                      plan: RewindPlan, hasPlan: bool, result: RewindResult,
                      pendingJournal: RewindJournalInfo] =
  ## Canonical rewind execution shared by CLI, TUI, RPC, HTTP, and SDK.
  if entryId.len == 0:
    raise newException(ValueError, "entryId is required")
  if not sm.indexById.hasKey(entryId):
    raise newException(ValueError, "Unknown session entry: " & entryId)
  result.pendingJournal = inspectRewindJournal(sm)
  if not dryRun and moveFiles and result.pendingJournal.pending:
    result.result = RewindResult(
      targetEntryId: entryId,
      journalPath: result.pendingJournal.path,
      errorMessage: "An unfinished rewind journal is pending (" & result.pendingJournal.path &
        "). Recover it with resume, rollback, or clear before starting a new rewind."
    )
    return
  let storeOpt = if moveFiles: openFileSnapshotStore(sm) else: none(FileSnapshotStore)
  if not moveFiles or storeOpt.isNone:
    result.plan = RewindPlan(targetEntryId: entryId)
    result.result = RewindResult(targetEntryId: entryId, dryRun: dryRun)
    if not dryRun and moveBranch:
      result.result.branchMoved = sm.branchTo(entryId)
      if not result.result.branchMoved:
        result.result.errorMessage = "Could not move the session branch."
  else:
    result.plan = planRewind(sm, storeOpt.get, entryId)
    result.hasPlan = true
    result.result = applyRewind(sm, storeOpt.get, result.plan,
      force = force, dryRun = dryRun, moveFiles = true, moveBranch = moveBranch)
