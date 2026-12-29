# Content-addressed before/after snapshots stored beside a Pi JSONL session.
# The JSONL stays Pi-compatible; snapshots live under <session>.jsonl.files/.

import std/[json, options, os, strutils, tables, tempfiles]
import ./[types, session, trust, sha256, utf8, storage_paths]

const
  FileSnapshotFormatVersion* = 1
  SnapshotBlobDir = "blobs"
  SnapshotIndexName = "index.jsonl"
  ShellSnapshotMaxFiles* = 10_000
  ShellSnapshotMaxFileBytes* = 4 * 1024 * 1024
  ShellSnapshotMaxTotalBytes* = 32 * 1024 * 1024

type
  FileChangeRecord* = object
    entryId*: string
    toolCallId*: string
    tool*: string
    path*: string
    rel*: string
    beforeHash*: string
    afterHash*: string
    existedBefore*: bool
    existedAfter*: bool
    mode*: int
    bytes*: int
    outside*: bool
    timestamp*: string

  PreparedFileChange* = object
    path*: string
    rel*: string
    beforeHash*: string
    afterHash*: string
    existedBefore*: bool
    existedAfter*: bool
    mode*: int
    bytes*: int
    outside*: bool

  PreparedChanges* = ref object
    toolCallId*: string
    tool*: string
    cwd*: string
    changes*: seq[PreparedFileChange]
    skipped*: seq[string]

  FileSnapshotStore* = ref object
    sessionFile*: string
    root*: string
    indexFile*: string
    blobsDir*: string
    diagnostics*: seq[string]
    writable*: bool

proc permissionBits(perms: set[FilePermission]): int =
  ## Encode a portable POSIX-like permission mask.
  if fpUserRead in perms: result = result or 0o400
  if fpUserWrite in perms: result = result or 0o200
  if fpUserExec in perms: result = result or 0o100
  if fpGroupRead in perms: result = result or 0o040
  if fpGroupWrite in perms: result = result or 0o020
  if fpGroupExec in perms: result = result or 0o010
  if fpOthersRead in perms: result = result or 0o004
  if fpOthersWrite in perms: result = result or 0o002
  if fpOthersExec in perms: result = result or 0o001

proc bitsToPermissions(bits: int): set[FilePermission] =
  if (bits and 0o400) != 0: result.incl(fpUserRead)
  if (bits and 0o200) != 0: result.incl(fpUserWrite)
  if (bits and 0o100) != 0: result.incl(fpUserExec)
  if (bits and 0o040) != 0: result.incl(fpGroupRead)
  if (bits and 0o020) != 0: result.incl(fpGroupWrite)
  if (bits and 0o010) != 0: result.incl(fpGroupExec)
  if (bits and 0o004) != 0: result.incl(fpOthersRead)
  if (bits and 0o002) != 0: result.incl(fpOthersWrite)
  if (bits and 0o001) != 0: result.incl(fpOthersExec)

proc fileModeBits(path: string): int =
  try:
    permissionBits(getFilePermissions(path))
  except CatchableError:
    0

proc isValidBlobHash*(hash: string): bool =
  if hash.len != 64:
    return false
  for ch in hash:
    if ch notin {'0'..'9', 'a'..'f'}:
      return false
  true

proc isGitInternalPath*(path: string): bool =
  let p = path.replace('\\', '/').toLowerAscii()
  p == ".git" or p.startsWith(".git/") or "/.git/" in p or p.endsWith("/.git")

proc relToCwd(cwd, path: string): string =
  ## Relative POSIX path when `path` is inside `cwd`, otherwise "".
  if cwd.len == 0 or path.len == 0:
    return ""
  let base = safeCanonicalPath(cwd)
  let target = safeCanonicalPath(path)
  if base.len == 0 or target.len == 0 or target == base:
    return ""
  let prefix = base & (if base.endsWith($DirSep): "" else: $DirSep)
  if not target.startsWith(prefix):
    return ""
  target[prefix.len .. ^1].replace('\\', '/')

proc openFileSnapshotStore*(sm: SessionManager): Option[FileSnapshotStore] =
  ## Open the sidecar for a session with an on-disk JSONL. Read-only loads
  ## (persist=false) may export snapshots; only the writer records new ones.
  if sm.isNil or sm.filePath.len == 0:
    return none(FileSnapshotStore)
  if not sm.persist and not fileExists(storagePath(sm.filePath)):
    return none(FileSnapshotStore)
  let root = sm.filePath & ".files"
  some(FileSnapshotStore(
    sessionFile: sm.filePath,
    root: root,
    indexFile: root / SnapshotIndexName,
    blobsDir: root / SnapshotBlobDir,
    writable: sm.persist
  ))

proc putBlob*(store: FileSnapshotStore, data: string): string =
  ## Store bytes by SHA-256 and return the hex hash.
  result = sha256Hex(data)
  let path = storagePath(store.blobsDir / result)
  if fileExists(path):
    return
  createStorageDir(store.blobsDir)
  let (f, temporary) = createTempFile(".niya-blob-", "", storagePath(store.blobsDir))
  try:
    try:
      f.write(data)
      f.flushFile()
    finally:
      f.close()
    if fileExists(path):
      removeFile(temporary)
    else:
      moveFile(temporary, path)
  finally:
    if fileExists(temporary):
      removeFile(temporary)

proc loadBlob*(store: FileSnapshotStore, hash: string): Option[string] =
  if not isValidBlobHash(hash):
    return none(string)
  let path = storagePath(store.blobsDir / hash)
  if not fileExists(path):
    return none(string)
  try:
    let data = readFile(path)
    if sha256Hex(data) != hash:
      return none(string)
    some(data)
  except CatchableError:
    none(string)

proc prepare*(store: FileSnapshotStore, toolCallId, tool, cwd: string,
              security: SecurityPolicy, mutations: openArray[FileMutation]): PreparedChanges =
  ## Write before/after blobs for one tool call. The caller must append the
  ## session entry before calling `commit`.
  result = PreparedChanges(toolCallId: toolCallId, tool: tool, cwd: cwd)
  if not store.writable:
    for mutation in mutations:
      result.skipped.add(mutation.displayPath & ": session is not persisted")
    return
  for mutation in mutations:
    if mutation.skippedReason.len > 0:
      result.skipped.add(mutation.displayPath & ": " & mutation.skippedReason)
      continue
    let abs = safeCanonicalPath(mutation.path)
    if abs.len == 0:
      result.skipped.add(mutation.displayPath & ": invalid path")
      continue
    let rootCanon = safeCanonicalPath(store.root)
    if abs == store.root or abs.startsWith(store.root & $DirSep) or
        (rootCanon.len > 0 and (abs == rootCanon or abs.startsWith(rootCanon & $DirSep))):
      result.skipped.add(mutation.displayPath & ": snapshot metadata")
      continue
    if isGitInternalPath(abs):
      result.skipped.add(mutation.displayPath & ": inside .git")
      continue
    if not security.isNil:
      let (sensitive, reason) = security.isSensitivePath(abs)
      if sensitive:
        result.skipped.add(mutation.displayPath & ": " & reason)
        continue
    let rel = relToCwd(cwd, abs)
    if rel.len == 0:
      result.skipped.add(mutation.displayPath & ": outside the session workspace")
      continue
    if mutation.before.isSome and mutation.before.get.len > MaxFileSnapshotBytes:
      result.skipped.add(mutation.displayPath & ": previous contents exceed the snapshot limit")
      continue
    if mutation.after.isSome and mutation.after.get.len > MaxFileSnapshotBytes:
      result.skipped.add(mutation.displayPath & ": new contents exceed the snapshot limit")
      continue

    var change = PreparedFileChange(path: abs, rel: rel)
    if mutation.before.isSome:
      change.existedBefore = true
      change.beforeHash = store.putBlob(mutation.before.get)
    if mutation.after.isSome:
      change.existedAfter = true
      change.afterHash = store.putBlob(mutation.after.get)
    change.mode = if mutation.mode != 0: mutation.mode else: fileModeBits(abs)
    change.bytes = if mutation.after.isSome: mutation.after.get.len
                   elif mutation.before.isSome: mutation.before.get.len
                   else: 0
    if change.existedBefore == change.existedAfter and change.beforeHash == change.afterHash:
      continue
    result.changes.add(change)

proc changeToJson*(entryId: string, toolCallId, tool: string,
                   change: PreparedFileChange, timestamp: string): JsonNode =
  result = %*{
    "version": FileSnapshotFormatVersion,
    "entryId": entryId,
    "toolCallId": toolCallId,
    "tool": tool,
    "path": change.path,
    "rel": change.rel,
    "before": (if change.existedBefore: %change.beforeHash else: newJNull()),
    "after": (if change.existedAfter: %change.afterHash else: newJNull()),
    "existedBefore": change.existedBefore,
    "existedAfter": change.existedAfter,
    "mode": change.mode,
    "bytes": change.bytes,
    "outside": change.outside,
    "ts": timestamp
  }

proc commit*(store: FileSnapshotStore, entryId: string, prepared: PreparedChanges) =
  ## Append the prepared changes to the sidecar index after the session entry exists.
  if prepared.isNil or prepared.changes.len == 0:
    return
  try:
    createStorageDir(store.root)
    let timestamp = nowIsoUtc()
    var f: File
    try:
      f = open(storagePath(store.indexFile), fmAppend)
    except CatchableError as e:
      store.diagnostics.add("Cannot open snapshot index: " & e.msg)
      return
    try:
      for change in prepared.changes:
        f.writeLine(encodeJsonUtf8(changeToJson(entryId, prepared.toolCallId, prepared.tool, change, timestamp)))
      f.flushFile()
    finally:
      f.close()
  except CatchableError as e:
    store.diagnostics.add("Cannot write snapshot index: " & e.msg)

proc parseRecord(node: JsonNode): Option[FileChangeRecord] =
  if node.kind != JObject:
    return none(FileChangeRecord)
  let entryId = node{"entryId"}.getStr("")
  let path = node{"path"}.getStr("")
  if entryId.len == 0 or path.len == 0:
    return none(FileChangeRecord)
  some(FileChangeRecord(
    entryId: entryId,
    toolCallId: node{"toolCallId"}.getStr(""),
    tool: node{"tool"}.getStr(""),
    path: path,
    rel: node{"rel"}.getStr(""),
    beforeHash: node{"before"}.getStr(""),
    afterHash: node{"after"}.getStr(""),
    existedBefore: node{"existedBefore"}.getBool(false),
    existedAfter: node{"existedAfter"}.getBool(false),
    mode: node{"mode"}.getInt(0),
    bytes: node{"bytes"}.getInt(0),
    outside: node{"outside"}.getBool(false),
    timestamp: node{"ts"}.getStr("")
  ))

proc loadIndex*(store: FileSnapshotStore): seq[FileChangeRecord] =
  let path = storagePath(store.indexFile)
  if not fileExists(path):
    return @[]
  try:
    for line in lines(path):
      let trimmed = line.strip()
      if trimmed.len == 0:
        continue
      let node = try: parseJson(trimmed) except CatchableError: continue
      let parsed = parseRecord(node)
      if parsed.isSome:
        result.add(parsed.get)
  except CatchableError as e:
    store.diagnostics.add("Cannot read snapshot index: " & e.msg)

proc restoreFile*(path, contents: string, mode: int): bool =
  ## Atomically replace a file, preserving the recorded mode when possible.
  var temporary = ""
  try:
    let dir = parentDir(path)
    if dir.len > 0:
      createStorageDir(dir)
    let (f, tempPath) = createTempFile(".niya-rewind-", "",
      storagePath(if dir.len > 0: dir else: getCurrentDir()))
    temporary = tempPath
    try:
      f.write(contents)
      f.flushFile()
    finally:
      f.close()
    if mode > 0:
      try:
        setFilePermissions(temporary, bitsToPermissions(mode))
      except CatchableError:
        discard
    moveFile(temporary, storagePath(path))
    result = true
  except CatchableError:
    result = false
  finally:
    if temporary.len > 0 and fileExists(temporary):
      try:
        removeFile(temporary)
      except CatchableError:
        discard

proc journalPath*(store: FileSnapshotStore): string =
  store.root / "rewind-journal.json"

proc hasRewindJournal*(store: FileSnapshotStore): bool =
  fileExists(storagePath(store.journalPath))

proc readRewindJournal*(store: FileSnapshotStore): Option[JsonNode] =
  if not store.hasRewindJournal:
    return none(JsonNode)
  try:
    some(parseFile(storagePath(store.journalPath)))
  except CatchableError:
    none(JsonNode)

proc clearRewindJournal*(store: FileSnapshotStore) =
  try:
    if store.hasRewindJournal:
      removeFile(storagePath(store.journalPath))
  except CatchableError:
    discard

type
  ShellSnapshotEntry* = object
    path*: string
    rel*: string
    content*: string
    mode*: int

  ShellWorkspaceSnapshot* = object
    cwd*: string
    files*: Table[string, ShellSnapshotEntry]
    truncated*: bool
    reason*: string

const ShellSnapshotSkipDirs = [
  ".git", ".niya", "node_modules", "target", ".venv", "venv",
  "dist", "build", ".cache", "vendor", "__pycache__", "zig-out", ".zig-cache"
]

proc isLikelyReadOnlyShellCommand*(cmd: string): bool =
  let trimmed = cmd.strip().toLowerAscii()
  if trimmed.len == 0:
    return true
  if ">" in trimmed or "tee " in trimmed or "rm " in trimmed or "mv " in trimmed or "cp " in trimmed:
    return false
  let first = trimmed.splitWhitespace()[0]
  first in ["ls", "cat", "head", "tail", "pwd", "echo", "printf", "wc", "stat", "file", "which", "type", "env", "uname"]

proc captureShellSnapshotBefore*(cwd: string, security: SecurityPolicy = nil): ShellWorkspaceSnapshot =
  ## Scan workspace files within bounded limits before running a mutating shell command.
  result.cwd = cwd
  result.files = initTable[string, ShellSnapshotEntry]()
  if cwd.len == 0 or not dirExists(cwd):
    return
  let rootCanon = safeCanonicalPath(cwd)
  var fileCount = 0
  var totalBytes = 0
  var dirStack: seq[string] = @[rootCanon]

  while dirStack.len > 0 and not result.truncated:
    let dir = dirStack.pop()
    for kind, path in walkDir(dir):
      if result.truncated: break
      let name = extractFilename(path)
      let nameLow = name.toLowerAscii()
      if kind in {pcLinkToFile, pcLinkToDir}:
        continue
      if kind == pcDir:
        if nameLow in ShellSnapshotSkipDirs:
          continue
        dirStack.add(path)
      elif kind == pcFile:
        if nameLow == ".env" or nameLow.startsWith(".env."):
          continue
        if not security.isNil and security.isSensitivePath(path).sensitive:
          continue
        inc fileCount
        if fileCount > ShellSnapshotMaxFiles:
          result.truncated = true
          result.reason = "workspace exceeds " & $ShellSnapshotMaxFiles & " files"
          break
        try:
          let sz = getFileSize(path)
          if sz > ShellSnapshotMaxFileBytes:
            continue
          if totalBytes + int(sz) > ShellSnapshotMaxTotalBytes:
            result.truncated = true
            result.reason = "workspace exceeds 32 MiB snapshot budget"
            break
          let data = readFile(path)
          totalBytes += data.len
          let canon = safeCanonicalPath(path)
          let rel = relToCwd(rootCanon, canon)
          if rel.len > 0:
            result.files[rel] = ShellSnapshotEntry(
              path: canon, rel: rel, content: data, mode: fileModeBits(canon)
            )
        except CatchableError:
          discard

proc diffShellSnapshotAfter*(before: ShellWorkspaceSnapshot, security: SecurityPolicy = nil):
    tuple[mutations: seq[FileMutation], unavailableReason: string] =
  if before.truncated:
    return (@[], before.reason)
  let after = captureShellSnapshotBefore(before.cwd, security)
  if after.truncated:
    return (@[], after.reason)
  for rel, bEntry in before.files.pairs:
    if not after.files.hasKey(rel):
      result.mutations.add(FileMutation(
        path: bEntry.path, displayPath: rel,
        before: some(bEntry.content), after: none(string), mode: bEntry.mode
      ))
    else:
      let aEntry = after.files[rel]
      if aEntry.content != bEntry.content:
        result.mutations.add(FileMutation(
          path: aEntry.path, displayPath: rel,
          before: some(bEntry.content), after: some(aEntry.content), mode: aEntry.mode
        ))
  for rel, aEntry in after.files.pairs:
    if not before.files.hasKey(rel):
      result.mutations.add(FileMutation(
        path: aEntry.path, displayPath: rel,
        before: none(string), after: some(aEntry.content), mode: aEntry.mode
      ))
