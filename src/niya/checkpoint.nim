# Portable session + file-snapshot checkpoints (directory bundles).

import std/[json, options, os, sets, strutils, times]
import ./[types, config, trust, session, file_snapshots, sha256, release_info, utf8, redaction, storage_paths]

const
  CheckpointFormat* = "niya-checkpoint"
  CheckpointVersion* = 1

type
  CheckpointError* = object of CatchableError

  CheckpointExport* = object
    path*: string
    sessionId*: string
    sessionBytes*: int
    blobs*: int
    skippedSecrets*: seq[string]
    redactedSession*: bool

  CheckpointImport* = object
    sessionPath*: string
    sessionId*: string
    originalSessionId*: string
    renamed*: bool

proc looksLikeSecret*(text: string): bool =
  containsKnownSecret(text)

proc redactKnownSecrets*(text: string): tuple[text: string, changed: bool] =
  redactSecrets(text)

proc writeJsonAtomic(path: string, node: JsonNode) =
  let dir = parentDir(path)
  if dir.len > 0:
    createStorageDir(dir)
  writeFileAtomic(storagePath(path), encodeJsonUtf8(node))

proc readSessionHeader(path: string): JsonNode =
  let raw = stripUtf8Bom(readFile(storagePath(path)))
  let firstLine = raw.split('\n')[0].strip()
  if firstLine.len == 0:
    raise newException(CheckpointError, "Session file is empty: " & path)
  let node = try: parseJson(firstLine)
    except CatchableError:
      raise newException(CheckpointError, "Session file has no valid header: " & path)
  if node.kind != JObject or node{"type"}.getStr("") != "session":
    raise newException(CheckpointError, "Session file does not start with a session header: " & path)
  node

proc lastEntryId(raw: string): string =
  var lines = raw.split('\n')
  for i in countdown(lines.high, 0):
    let t = lines[i].strip()
    if t.len == 0:
      continue
    try:
      let node = parseJson(t)
      let id = node{"id"}.getStr("")
      if id.len > 0:
        return id
    except CatchableError:
      discard
  ""

proc exportCheckpoint*(sm: SessionManager, store: Option[FileSnapshotStore], outDir: string): CheckpointExport =
  ## Export the raw session tree, its leaf cursor, and all referenced snapshots.
  if sm.isNil or sm.filePath.len == 0 or not fileExists(storagePath(sm.filePath)):
    raise newException(CheckpointError, "Only a session with an on-disk JSONL can be exported.")
  result.sessionId = sm.id
  result.path = outDir
  createStorageDir(outDir)

  let rawSession = readFile(storagePath(sm.filePath))
  let rawOut = redactKnownSecrets(rawSession)
  writeFile(storagePath(outDir / "session.jsonl"), rawOut.text)
  result.sessionBytes = rawOut.text.len
  result.redactedSession = rawOut.changed

  var hasLeaf = false
  var leafNode: JsonNode = nil
  let leafPath = storagePath(sm.filePath & ".leaf")
  if fileExists(leafPath):
    try:
      leafNode = parseFile(leafPath)
      hasLeaf = true
    except CatchableError:
      hasLeaf = false
  if hasLeaf:
    # The JSONL may have been redacted; refresh the size so the cursor stays valid.
    leafNode["size"] = %rawOut.text.len
    writeJsonAtomic(outDir / "session.jsonl.leaf", leafNode)

  var blobs = newJArray()
  var skipped = newJArray()
  if store.isSome:
    let filesDir = outDir / "files"
    createStorageDir(filesDir / "blobs")
    let indexPath = storagePath(store.get.indexFile)
    if fileExists(indexPath):
      copyFile(indexPath, storagePath(filesDir / "index.jsonl"))
    var seen = initHashSet[string]()
    for record in store.get.loadIndex():
      for hash in [record.beforeHash, record.afterHash]:
        if hash.len == 0 or hash in seen:
          continue
        seen.incl(hash)
        if hash.len != 64:
          skipped.add(%hash)
          continue
        let data = store.get.loadBlob(hash)
        if data.isNone:
          skipped.add(%hash)
          continue
        if sha256Hex(data.get) != hash:
          skipped.add(%hash)
          continue
        if looksLikeSecret(data.get):
          skipped.add(%hash)
          result.skippedSecrets.add(hash)
          continue
        writeFile(storagePath(filesDir / "blobs" / hash), data.get)
        blobs.add(%*{"hash": hash, "size": data.get.len})
        inc result.blobs

  let manifest = %*{
    "format": CheckpointFormat,
    "version": CheckpointVersion,
    "niyaVersion": NiyaVersion,
    "createdAt": nowIsoUtc(),
    "sessionId": sm.id,
    "cwd": sm.cwd,
    "head": sm.leafId,
    "entries": sm.entries.len,
    "sessionBytes": result.sessionBytes,
    "redactedSession": result.redactedSession,
    "hasLeaf": hasLeaf,
    "blobs": blobs,
    "skippedBlobs": skipped
  }
  writeJsonAtomic(outDir / "manifest.json", manifest)

proc readManifest(dir: string): JsonNode =
  let path = storagePath(dir / "manifest.json")
  if not fileExists(path):
    raise newException(CheckpointError, "Missing manifest.json in " & dir)
  let node = try: parseFile(path)
    except CatchableError:
      raise newException(CheckpointError, "Invalid manifest.json in " & dir)
  if node.kind != JObject or node{"format"}.getStr("") != CheckpointFormat:
    raise newException(CheckpointError, "Not a Niya checkpoint: " & dir)
  let version = node{"version"}.getInt(0)
  if version < 1 or version > CheckpointVersion:
    raise newException(CheckpointError, "Unsupported checkpoint version: " & $version)
  node

proc sessionIdsIn(path: string): HashSet[string] =
  result = initHashSet[string]()
  for line in lines(storagePath(path)):
    let t = line.strip()
    if t.len == 0:
      continue
    try:
      let node = parseJson(t)
      let id = node{"id"}.getStr("")
      if id.len > 0:
        result.incl(id)
    except CatchableError:
      discard

proc isSafeSessionId(id: string): bool =
  if id.len == 0 or id.len > 128:
    return false
  if id == "." or id == ".." or ".." in id:
    return false
  for ch in id:
    if ch in {'/', '\\', '\0', ':', '*', '?', '"', '<', '>', '|'}:
      return false
  true

proc validateAndRewriteIndex(sourceIndex, destIndex, targetCwd: string) =
  let sec = newSecurityPolicy(targetCwd, getAgentDir(), smAuto)
  var cleanedLines: seq[string] = @[]
  for rawLine in readFile(sourceIndex).splitLines():
    let line = rawLine.strip()
    if line.len == 0:
      continue
    let node = try: parseJson(line)
      except CatchableError:
        raise newException(CheckpointError, "Corrupt checkpoint snapshot index JSON.")
    if node.kind != JObject:
      raise newException(CheckpointError, "Invalid checkpoint snapshot index record.")
    let rel = node{"rel"}.getStr("").replace('\\', '/')
    if rel.len == 0 or rel.startsWith("/") or isAbsolute(rel) or
        rel == ".." or rel.startsWith("../") or "/../" in rel or rel.endsWith("/.."):
      raise newException(CheckpointError, "Invalid snapshot relative path in checkpoint: " & rel)
    let resolved = normalizedPath(targetCwd / rel)
    if not isPathWithinDir(targetCwd, resolved) or isGitInternalPath(resolved) or isGitInternalPath(rel):
      raise newException(CheckpointError, "Disallowed snapshot path in checkpoint: " & rel)
    let (sensitive, _) = sec.isSensitivePath(resolved)
    if sensitive:
      raise newException(CheckpointError, "Sensitive snapshot path in checkpoint: " & rel)
    let beforeHash = node{"before"}.getStr("")
    let afterHash = node{"after"}.getStr("")
    if beforeHash.len > 0 and not isValidBlobHash(beforeHash):
      raise newException(CheckpointError, "Invalid snapshot before hash in checkpoint.")
    if afterHash.len > 0 and not isValidBlobHash(afterHash):
      raise newException(CheckpointError, "Invalid snapshot after hash in checkpoint.")
    node["path"] = %resolved
    node["rel"] = %rel
    if node.hasKey("mode") and node["mode"].kind == JInt:
      node["mode"] = %(node["mode"].getInt(0) and 0o777)
    cleanedLines.add(encodeJsonUtf8(node))
  writeFile(destIndex, if cleanedLines.len > 0: cleanedLines.join("\n") & "\n" else: "")

proc uniqueSessionPath(sessionsRoot, cwd, id: string): string =
  let bucket = sessionsRoot / sanitizeCwdBucket(cwd)
  createStorageDir(bucket)
  let stamp = now().utc.format("yyyyMMdd'T'HHmmss")
  var path = bucket / (stamp & "_" & id & ".jsonl")
  var suffix = 1
  while fileExists(storagePath(path)) or fileExists(storagePath(path & ".lock")):
    path = bucket / (stamp & "_" & id & "_" & $suffix & ".jsonl")
    inc suffix
  path

proc importCheckpoint*(dir, sessionsRoot, targetCwd: string, force = false): CheckpointImport =
  ## Import a checkpoint bundle into the sessions root for `targetCwd`.
  discard readManifest(dir)
  let sourceSession = dir / "session.jsonl"
  if not fileExists(storagePath(sourceSession)):
    raise newException(CheckpointError, "Missing session.jsonl in " & dir)
  let header = readSessionHeader(sourceSession)
  result.originalSessionId = header{"id"}.getStr("")
  if not isSafeSessionId(result.originalSessionId):
    raise newException(CheckpointError, "Checkpoint session header has an invalid id.")
  result.sessionId = result.originalSessionId
  let existing = findSessionByExactId(sessionsRoot, targetCwd, result.sessionId)
  if existing.isSome:
    if not force:
      raise newException(CheckpointError,
        "A session with id " & result.sessionId & " already exists; use --force to import a renamed copy.")
    result.sessionId = genSessionUuid()
    result.renamed = true

  let raw = stripUtf8Bom(readFile(storagePath(sourceSession)))
  let firstNewline = raw.find('\n')
  let headerLine = if firstNewline >= 0: raw[0 ..< firstNewline] else: raw
  let rest = if firstNewline >= 0: raw[firstNewline + 1 .. ^1] else: ""
  var newHeader = try: parseJson(headerLine)
    except CatchableError:
      raise newException(CheckpointError, "Invalid session header.")
  newHeader["id"] = %result.sessionId
  newHeader["cwd"] = %targetCwd
  let newRaw = encodeJsonUtf8(newHeader) & "\n" & rest
  let dest = uniqueSessionPath(sessionsRoot, targetCwd, result.sessionId)
  result.sessionPath = dest

  try:
    writeFile(storagePath(dest), newRaw)
    let filesDir = dir / "files"
    if dirExists(storagePath(filesDir)):
      let destFiles = dest & ".files"
      createStorageDir(destFiles / "blobs")
      let sourceIndex = storagePath(filesDir / "index.jsonl")
      if fileExists(sourceIndex):
        validateAndRewriteIndex(sourceIndex, storagePath(destFiles / "index.jsonl"), targetCwd)
      let blobsDir = storagePath(filesDir / "blobs")
      if dirExists(blobsDir):
        for kind, path in walkDir(blobsDir):
          if kind != pcFile:
            continue
          let name = extractFilename(path)
          let data = readFile(path)
          if not isValidBlobHash(name) or sha256Hex(data) != name:
            raise newException(CheckpointError, "Corrupt checkpoint blob: " & name)
          writeFile(storagePath(destFiles / "blobs" / name), data)

    let leafPath = storagePath(dir / "session.jsonl.leaf")
    if fileExists(leafPath):
      try:
        var leaf = parseFile(leafPath)
        let leafId = leaf{"leafId"}.getStr("")
        let ids = sessionIdsIn(dest)
        if leafId.len == 0 or leafId in ids:
          leaf["lastEntryId"] = %lastEntryId(newRaw)
          leaf["size"] = %newRaw.len
          writeJsonAtomic(dest & ".leaf", leaf)
      except CatchableError:
        discard
  except CatchableError:
    try:
      if fileExists(storagePath(dest)): removeFile(storagePath(dest))
      if fileExists(storagePath(dest & ".leaf")): removeFile(storagePath(dest & ".leaf"))
      if dirExists(storagePath(dest & ".files")): removeDir(storagePath(dest & ".files"))
    except CatchableError:
      discard
    raise

proc checkpointEntries*(dir: string): JsonNode =
  ## Read a checkpoint manifest for diagnostics/CLI output.
  result = readManifest(dir)
