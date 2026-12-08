# Unit and integration tests for content-addressed file snapshots, rewind, and checkpoints.

import std/[json, options, os, osproc, strutils, unittest]
import ../src/niya/[sha256, types, trust, session, file_snapshots, rewind, checkpoint, storage_paths]

proc workspace(prefix: string): tuple[root, cwd, sessions: string] =
  let root = getTempDir() / (prefix & "_" & $nowUnixMs())
  result.root = root
  result.cwd = root / "workspace"
  result.sessions = root / "sessions"
  createDir(result.cwd)
  createDir(result.sessions)

proc newTestSession(cwd, sessionsRoot: string): SessionManager =
  newSessionManager(cwd, sessionsRoot, persist = true)

proc recordChange(sm: SessionManager, store: FileSnapshotStore, policy: SecurityPolicy,
                  callId, relPath: string, before, after: Option[string]): string =
  let abs = sm.cwd / relPath
  let dir = parentDir(abs)
  if dir.len > 0:
    createDir(dir)
  if after.isSome:
    writeFile(abs, after.get)
  elif fileExists(abs):
    removeFile(abs)
  let prepared = store.prepare(callId, "write", sm.cwd, policy, @[FileMutation(
    path: abs,
    displayPath: relPath,
    before: before,
    after: after
  )])
  let entryId = sm.appendMessage(newToolResultMessage(callId, "write",
    ToolOutput(content: @[textBlock("ok")])))
  store.commit(entryId, prepared)
  entryId

proc firstUserId(sm: SessionManager): string =
  for entry in sm.entries:
    if entry.kind == sekMessage and entry.message.role == mrUser:
      return entry.id
  ""

proc fileStatuses(res: RewindResult): seq[string] =
  for file in res.files:
    result.add($file.status & ":" & file.displayPath)

suite "SHA-256":
  test "FIPS 180-4 test vectors":
    check sha256Hex("") ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check sha256Hex("abc") ==
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    check sha256Hex("The quick brown fox jumps over the lazy dog") ==
      "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
    check sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
      "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"

suite "File snapshots and rewind":
  test "write new file is deleted when rewinding to before it":
    let ws = workspace("niya_rewind_new")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let startId = sm.appendMessage(newUserMessage("start"))
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    discard recordChange(sm, store, policy, "call_1", "new.txt", none(string), some("hello"))

    let plan = planRewind(sm, store, startId)
    check plan.actions.len == 1
    check plan.actions[0].kind == raDelete
    let res = applyRewind(sm, store, plan)
    check res.branchMoved
    check not fileExists(ws.cwd / "new.txt")
    check sm.leafId == startId

  test "overwrite restores previous contents and preserves blobs":
    let ws = workspace("niya_rewind_overwrite")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let startId = sm.appendMessage(newUserMessage("start"))
    writeFile(ws.cwd / "a.txt", "old")
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    let toolId = recordChange(sm, store, policy, "call_1", "a.txt", some("old"), some("new"))
    check store.loadBlob(sha256Hex("old")) == some("old")
    check store.loadBlob(sha256Hex("new")) == some("new")

    let plan = planRewind(sm, store, startId)
    let res = applyRewind(sm, store, plan)
    check res.branchMoved
    check readFile(ws.cwd / "a.txt") == "old"
    check sm.leafId == startId
    check toolId.len > 0

  test "multiple changes on one path fold to the oldest before":
    let ws = workspace("niya_rewind_fold")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let startId = sm.appendMessage(newUserMessage("start"))
    writeFile(ws.cwd / "a.txt", "v1")
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    discard recordChange(sm, store, policy, "call_1", "a.txt", some("v1"), some("v2"))
    discard recordChange(sm, store, policy, "call_2", "a.txt", some("v2"), some("v3"))
    let plan = planRewind(sm, store, startId)
    check plan.actions.len == 1
    let res = applyRewind(sm, store, plan)
    check res.branchMoved
    check readFile(ws.cwd / "a.txt") == "v1"

  test "sibling branch redo restores the target branch state":
    let ws = workspace("niya_rewind_branch")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let startId = sm.appendMessage(newUserMessage("start"))
    writeFile(ws.cwd / "a.txt", "base")
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    let branchB = recordChange(sm, store, policy, "call_b", "a.txt", some("base"), some("branch-b"))

    check sm.branchTo(startId)
    writeFile(ws.cwd / "a.txt", "base")
    discard recordChange(sm, store, policy, "call_c", "a.txt", some("base"), some("branch-c"))

    let plan = planRewind(sm, store, branchB)
    check plan.actions.len == 1
    let res = applyRewind(sm, store, plan)
    check res.branchMoved
    check readFile(ws.cwd / "a.txt") == "branch-b"
    check sm.leafId == branchB

  test "user-modified files are skipped unless forced":
    let ws = workspace("niya_rewind_conflict")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let startId = sm.appendMessage(newUserMessage("start"))
    writeFile(ws.cwd / "a.txt", "base")
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    discard recordChange(sm, store, policy, "call_1", "a.txt", some("base"), some("niya"))
    writeFile(ws.cwd / "a.txt", "user")

    let plan = planRewind(sm, store, startId)
    let skipped = applyRewind(sm, store, plan)
    check skipped.branchMoved
    check readFile(ws.cwd / "a.txt") == "user"
    check "skipped:a.txt" in fileStatuses(skipped)

  test "force overwrites a user-modified file":
    let ws = workspace("niya_rewind_force")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let startId = sm.appendMessage(newUserMessage("start"))
    writeFile(ws.cwd / "a.txt", "base")
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    discard recordChange(sm, store, policy, "call_1", "a.txt", some("base"), some("niya"))
    writeFile(ws.cwd / "a.txt", "user")

    let plan = planRewind(sm, store, startId)
    let res = applyRewind(sm, store, plan, force = true)
    check res.branchMoved
    check readFile(ws.cwd / "a.txt") == "base"

  test "paths outside the session workspace are not tracked":
    let ws = workspace("niya_rewind_outside")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    discard sm.appendMessage(newUserMessage("start"))
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    let outside = ws.root / "outside.txt"
    writeFile(outside, "outside")
    let prepared = store.prepare("call_1", "write", sm.cwd, policy, @[FileMutation(
      path: outside, displayPath: "../outside.txt", before: none(string), after: some("outside"))])
    check prepared.changes.len == 0
    check prepared.skipped.len == 1

  test "in-memory sessions do not create a snapshot sidecar":
    let ws = workspace("niya_rewind_memory")
    defer: removeDir(storagePath(ws.root))
    let sm = newSessionManager(ws.cwd, ws.sessions, persist = false)
    defer: sm.close()
    discard sm.appendMessage(newUserMessage("start"))
    check openFileSnapshotStore(sm).isNone

  test "partial file failure keeps session leaf unchanged and preserves journal for recovery":
    let ws = workspace("niya_rewind_partial_fail")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let startId = sm.appendMessage(newUserMessage("start"))
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    let afterId = recordChange(sm, store, policy, "call_1", "blocked.txt", none(string), some("niya"))

    # Replace the tracked file with a non-empty directory so deleting it fails.
    removeFile(ws.cwd / "blocked.txt")
    createDir(ws.cwd / "blocked.txt")
    writeFile(ws.cwd / "blocked.txt" / "nested.txt", "keep")

    let plan = planRewind(sm, store, startId)
    let res = applyRewind(sm, store, plan, force = true)
    check not res.branchMoved
    check sm.leafId == afterId
    check res.errorMessage.len > 0
    check res.journalPath.len > 0
    check "failed:blocked.txt" in fileStatuses(res)

    let journal = inspectRewindJournal(sm)
    check journal.pending
    check journal.status == "partial_failure"
    check journal.targetEntryId == startId
    check clearPendingRewindJournal(sm)
    check not inspectRewindJournal(sm).pending

  test "recoverRewindJournal resumes an interrupted multi-file rewind and moves the branch":
    let ws = workspace("niya_rewind_recover_resume")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let startId = sm.appendMessage(newUserMessage("start"))
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    writeFile(ws.cwd / "a.txt", "v1")
    discard recordChange(sm, store, policy, "call_1", "a.txt", some("v1"), some("v2"))
    let afterId = recordChange(sm, store, policy, "call_2", "b.txt", none(string), some("created"))

    # Block b.txt with a directory so a.txt restores to v1 while b.txt fails.
    removeFile(ws.cwd / "b.txt")
    createDir(ws.cwd / "b.txt")
    writeFile(ws.cwd / "b.txt" / "nested.txt", "blocker")

    let plan = planRewind(sm, store, startId)
    let first = applyRewind(sm, store, plan, force = true)
    check not first.branchMoved
    check sm.leafId == afterId
    check readFile(ws.cwd / "a.txt") == "v1"
    check inspectRewindJournal(sm).pending

    # Remove the directory blocker and resume the journal.
    removeDir(ws.cwd / "b.txt")
    let resumed = recoverRewindJournal(sm, rrmResume)
    check resumed.branchMoved
    check resumed.errorMessage.len == 0
    check sm.leafId == startId
    check readFile(ws.cwd / "a.txt") == "v1"
    check not fileExists(ws.cwd / "b.txt")
    check not inspectRewindJournal(sm).pending

  test "recoverRewindJournal rolls back partially moved files and keeps original branch":
    let ws = workspace("niya_rewind_recover_rollback")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let startId = sm.appendMessage(newUserMessage("start"))
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    writeFile(ws.cwd / "a.txt", "v1")
    discard recordChange(sm, store, policy, "call_1", "a.txt", some("v1"), some("v2"))
    let afterId = recordChange(sm, store, policy, "call_2", "b.txt", none(string), some("created"))

    removeFile(ws.cwd / "b.txt")
    createDir(ws.cwd / "b.txt")
    writeFile(ws.cwd / "b.txt" / "nested.txt", "blocker")

    let first = applyRewind(sm, store, planRewind(sm, store, startId), force = true)
    check not first.branchMoved
    check readFile(ws.cwd / "a.txt") == "v1"

    # Rollback must restore a.txt to v2 while leaving the unrelated blocker untouched (or failing cleanly).
    removeDir(ws.cwd / "b.txt")
    let rolled = recoverRewindJournal(sm, rrmRollback, force = true)
    check not rolled.branchMoved
    check rolled.errorMessage.len == 0
    check sm.leafId == afterId
    check readFile(ws.cwd / "a.txt") == "v2"
    check readFile(ws.cwd / "b.txt") == "created"
    check not inspectRewindJournal(sm).pending

  test "CLI rewind recover status and resume work end to end":
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    if not fileExists(niyaBin):
      skip()
    else:
      let ws = workspace("niya_rewind_cli_recover")
      defer: removeDir(storagePath(ws.root))
      let agentDir = ws.root / "agent"
      createDir(agentDir)
      let sm = newTestSession(ws.cwd, ws.sessions)
      let startId = sm.appendMessage(newUserMessage("start"))
      let store = openFileSnapshotStore(sm).get()
      let policy = newSecurityPolicy(ws.cwd, agentDir, smPermissive)
      writeFile(ws.cwd / "a.txt", "base")
      discard recordChange(sm, store, policy, "call_1", "a.txt", some("base"), some("after"))
      discard recordChange(sm, store, policy, "call_2", "b.txt", none(string), some("new"))
      removeFile(ws.cwd / "b.txt")
      createDir(ws.cwd / "b.txt")
      writeFile(ws.cwd / "b.txt" / "lock", "1")
      discard applyRewind(sm, store, planRewind(sm, store, startId), force = true)
      let sessionPath = sm.filePath
      sm.close()

      let statusCmd = quoteShellCommand([niyaBin, "rewind", "recover", "status",
        "--session", sessionPath, "--agent-dir", agentDir, "--json"])
      let (statusOut, statusCode) = execCmdEx(statusCmd, workingDir = ws.cwd)
      check statusCode == 0
      check parseJson(statusOut.strip())["pending"].getBool()

      removeDir(ws.cwd / "b.txt")
      let resumeCmd = quoteShellCommand([niyaBin, "rewind", "recover", "resume",
        "--session", sessionPath, "--agent-dir", agentDir, "--json"])
      let (resumeOut, resumeCode) = execCmdEx(resumeCmd, workingDir = ws.cwd)
      check resumeCode == 0
      check parseJson(resumeOut.strip())["branchMoved"].getBool()
      check readFile(ws.cwd / "a.txt") == "base"
      check not fileExists(ws.cwd / "b.txt")

suite "Rewind CLI":
  test "log, rewind, export, and import work end to end":
    let niyaBin = getCurrentDir() / addFileExt("niya", ExeExt)
    if not fileExists(niyaBin):
      skip()
    else:
      let ws = workspace("niya_rewind_cli")
      defer: removeDir(storagePath(ws.root))
      let agentDir = ws.root / "agent"
      createDir(agentDir)
      let sm = newTestSession(ws.cwd, ws.sessions)
      let startId = sm.appendMessage(newUserMessage("start"))
      writeFile(ws.cwd / "a.txt", "base")
      let store = openFileSnapshotStore(sm).get()
      let policy = newSecurityPolicy(ws.cwd, agentDir, smPermissive)
      discard recordChange(sm, store, policy, "call_1", "a.txt", some("base"), some("after"))
      let sessionPath = sm.filePath
      sm.close()

      let logCmd = quoteShellCommand([niyaBin, "log", "--session", sessionPath,
        "--agent-dir", agentDir, "--json"])
      let (logOut, logCode) = execCmdEx(logCmd, workingDir = ws.cwd)
      check logCode == 0
      check parseJson(logOut.strip()).kind == JArray

      let dryCmd = quoteShellCommand([niyaBin, "rewind", startId, "--session", sessionPath,
        "--agent-dir", agentDir, "--dry-run"])
      let (dryOut, dryCode) = execCmdEx(dryCmd, workingDir = ws.cwd)
      check dryCode == 0
      check "Rewind plan" in dryOut
      check "restore" in dryOut

      let bundle = ws.root / "bundle"
      let exportCmd = quoteShellCommand([niyaBin, "checkpoint", "export", sessionPath,
        bundle, "--agent-dir", agentDir])
      let (exportOut, exportCode) = execCmdEx(exportCmd, workingDir = ws.cwd)
      check exportCode == 0
      check "Exported session" in exportOut
      check fileExists(bundle / "manifest.json")

      let rewindCmd = quoteShellCommand([niyaBin, "rewind", startId, "--session", sessionPath,
        "--agent-dir", agentDir])
      let (rewindOut, rewindCode) = execCmdEx(rewindCmd, workingDir = ws.cwd)
      check rewindCode == 0
      check "restored" in rewindOut
      check readFile(ws.cwd / "a.txt") == "base"

      let importRoot = ws.root / "imported-sessions"
      let importCmd = quoteShellCommand([niyaBin, "checkpoint", "import", bundle,
        "--cwd", ws.cwd, "--session-dir", importRoot, "--agent-dir", agentDir])
      let (importOut, importCode) = execCmdEx(importCmd, workingDir = ws.cwd)
      check importCode == 0
      check "Imported session" in importOut

suite "Checkpoints":
  when defined(windows):
    test "long paths work through save, checkpoint import, and rewind":
      let ws = workspace("niya_checkpoint_long_path")
      defer: removeDir(storagePath(ws.root))
      let sessionsRoot = ws.sessions / repeat('a', 100) / repeat('b', 100)
      let sm = newTestSession(ws.cwd, sessionsRoot)
      defer: sm.close()
      let startId = sm.appendMessage(newUserMessage("start"))
      let store = openFileSnapshotStore(sm).get()
      let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
      discard recordChange(sm, store, policy, "call_1", "a.txt", none(string), some("after"))
      require sm.filePath.len > 260
      check findSessionByExactId(sessionsRoot, ws.cwd, sm.id) == some(sm.filePath)
      let bundle = ws.root / "bundle"
      discard exportCheckpoint(sm, some(store), bundle)
      sm.close()

      let imported = importCheckpoint(bundle, sessionsRoot / "import", ws.cwd)
      let restored = loadSessionFile(imported.sessionPath)
      defer: restored.close()
      let importedStore = openFileSnapshotStore(restored).get()
      let res = applyRewind(restored, importedStore, planRewind(restored, importedStore, startId))
      check res.branchMoved
      check not fileExists(ws.cwd / "a.txt")

  test "export and import preserve the session tree and snapshots":
    let ws = workspace("niya_checkpoint_roundtrip")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    let startId = sm.appendMessage(newUserMessage("start"))
    writeFile(ws.cwd / "a.txt", "base")
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    discard recordChange(sm, store, policy, "call_1", "a.txt", some("base"), some("after"))
    discard sm.appendMessage(newUserMessage("next"))
    let bundle = ws.root / "bundle"
    let exported = exportCheckpoint(sm, some(store), bundle)
    sm.close()

    check exported.sessionId.len > 0
    check fileExists(bundle / "manifest.json")
    check fileExists(bundle / "session.jsonl")
    check fileExists(bundle / "files" / "index.jsonl")

    let targetCwd = ws.root / "restored"
    createDir(targetCwd)
    let imported = importCheckpoint(bundle, ws.root / "imported-sessions", targetCwd)
    check imported.originalSessionId == exported.sessionId
    check fileExists(imported.sessionPath)

    let restored = loadSessionFile(imported.sessionPath, persist = true)
    defer: restored.close()
    check restored.cwd == targetCwd
    check restored.id == imported.sessionId
    let restoredStore = openFileSnapshotStore(restored).get()
    check restoredStore.loadIndex().len == 1

    writeFile(targetCwd / "a.txt", "after")
    let plan = planRewind(restored, restoredStore, startId)
    check plan.actions.len == 1
    let res = applyRewind(restored, restoredStore, plan)
    check res.branchMoved
    check readFile(targetCwd / "a.txt") == "base"

  test "snapshots containing known secrets are left out":
    let ws = workspace("niya_checkpoint_secret")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    discard sm.appendMessage(newUserMessage("start"))
    let store = openFileSnapshotStore(sm).get()
    let policy = newSecurityPolicy(ws.cwd, ws.root / "agent", smPermissive)
    discard recordChange(sm, store, policy, "call_1", "a.txt", none(string),
      some("token sk-ant-verysecretvalue"))
    let bundle = ws.root / "bundle"
    let exported = exportCheckpoint(sm, some(store), bundle)
    check exported.skippedSecrets.len == 1
    let manifest = checkpointEntries(bundle)
    check manifest{"skippedBlobs"}.elems.len == 1
    check not fileExists(bundle / "files" / "blobs" / exported.skippedSecrets[0])

  test "duplicate imports are refused unless forced and renamed":
    let ws = workspace("niya_checkpoint_duplicate")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    discard sm.appendMessage(newUserMessage("start"))
    let bundle = ws.root / "bundle"
    discard exportCheckpoint(sm, openFileSnapshotStore(sm), bundle)
    let sessionsRoot = ws.root / "imported-sessions"
    let first = importCheckpoint(bundle, sessionsRoot, ws.cwd)
    expect CheckpointError:
      discard importCheckpoint(bundle, sessionsRoot, ws.cwd)
    let second = importCheckpoint(bundle, sessionsRoot, ws.cwd, force = true)
    check second.renamed
    check second.sessionId != first.sessionId

  test "known secret patterns are redacted from exported session text":
    let redacted = redactKnownSecrets("a ghp_abcdefghijklmnopqrstuvwxyz b")
    check redacted.changed
    check "ghp_" notin redacted.text
    check "[REDACTED:" in redacted.text

  test "loadBlob rejects traversal hashes and importCheckpoint rejects unsafe index paths":
    let ws = workspace("niya_checkpoint_traversal")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    discard sm.appendMessage(newUserMessage("start"))
    let store = openFileSnapshotStore(sm).get()
    writeFile(ws.root / "secret.txt", "host-secret")
    check store.loadBlob("../../../../secret.txt").isNone
    check store.loadBlob("not-a-sha256").isNone

    let bundle = ws.root / "bad-bundle"
    discard exportCheckpoint(sm, some(store), bundle)
    createDir(bundle / "files" / "blobs")
    writeFile(bundle / "files" / "index.jsonl",
      """{"version":1,"entryId":"e1","toolCallId":"c1","tool":"write","path":"/tmp/x","rel":".git/hooks/pre-commit","existedBefore":true,"existedAfter":false,"before":"../../../../secret.txt","after":"","mode":493,"bytes":10,"timestamp":"2026-01-01T00:00:00Z"}""" & "\n")
    expect CheckpointError:
      discard importCheckpoint(bundle, ws.root / "imported-sessions", ws.cwd, force = true)

  test "executeRewind refuses to clobber a pending rewind journal":
    let ws = workspace("niya_rewind_no_clobber")
    defer: removeDir(storagePath(ws.root))
    let sm = newTestSession(ws.cwd, ws.sessions)
    defer: sm.close()
    let e1 = sm.appendMessage(newUserMessage("first"))
    let e2 = sm.appendMessage(newUserMessage("second"))
    let store = openFileSnapshotStore(sm).get()
    createDir(store.root)
    writeFile(store.journalPath, """{"version":1,"status":"partial_failure","sourceLeafId":"x","targetEntryId":"y","actions":[],"results":[]}""")
    let outcome = executeRewind(sm, e1, moveFiles = true)
    check outcome.pendingJournal.pending
    check outcome.result.errorMessage.len > 0
    check not outcome.result.branchMoved
    check sm.leafId == e2
    check fileExists(store.journalPath)
