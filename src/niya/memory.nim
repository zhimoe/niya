# Cross-session personal memory store (<agentDir>/memories.json) with secret rejection and bounded prompt injection.

import std/[json, os, strutils]
when defined(posix):
  import std/posix
import ./[types, config, redaction, utf8]

const
  MemoryMaxEntryChars* = 500
  MemoryMaxEntries* = 100
  MemoryPromptMaxEntries* = 30
  MemoryPromptMaxBytes* = 4096

type
  MemoryItem* = object
    id*: string
    text*: string
    tags*: seq[string]
    createdAt*: int64

proc memoryStorePath*(agentDir: string): string =
  agentDir / "memories.json"

proc loadMemories*(agentDir: string): seq[MemoryItem] =
  let path = memoryStorePath(agentDir)
  if agentDir.len == 0 or not fileExists(path):
    return @[]
  try:
    let node = parseJson(stripUtf8Bom(readFile(path)))
    if node.kind != JArray:
      return @[]
    for item in node.items:
      if item.kind != JObject: continue
      let id = item{"id"}.getStr("").strip()
      let txt = item{"text"}.getStr("").strip()
      if id.len == 0 or txt.len == 0: continue
      var tags: seq[string] = @[]
      if item.hasKey("tags") and item["tags"].kind == JArray:
        for t in item["tags"].items:
          if t.kind == JString and t.getStr().strip().len > 0:
            tags.add(t.getStr().strip())
      result.add(MemoryItem(
        id: id,
        text: txt,
        tags: tags,
        createdAt: item{"createdAt"}.getBiggestInt(0)
      ))
  except CatchableError:
    return @[]

proc saveMemories(agentDir: string, items: openArray[MemoryItem]) =
  if agentDir.len == 0:
    return
  createDir(agentDir)
  let path = memoryStorePath(agentDir)
  var arr = newJArray()
  for it in items:
    var tagArr = newJArray()
    for t in it.tags:
      tagArr.add(%t)
    arr.add(%*{
      "id": it.id,
      "text": it.text,
      "tags": tagArr,
      "createdAt": it.createdAt
    })
  let payload = encodeJsonUtf8(arr)
  writeFileAtomic(path, payload)
  when defined(posix):
    try:
      discard chmod(path.cstring, 0o600)
    except CatchableError:
      discard

proc addMemory*(agentDir, rawText: string, tags: seq[string] = @[]): tuple[ok: bool, item: MemoryItem, error: string] =
  let text = rawText.strip()
  if text.len == 0:
    return (false, MemoryItem(), "Memory text cannot be empty")
  if text.len > MemoryMaxEntryChars:
    return (false, MemoryItem(), "Memory exceeds " & $MemoryMaxEntryChars & " character limit")
  if containsKnownSecret(text):
    return (false, MemoryItem(), "Refusing to save secret-like text into personal memory")
  var items = loadMemories(agentDir)
  for existing in items:
    if existing.text == text:
      return (true, existing, "")
  let nextNum = items.len + 1
  let newId = "mem-" & $nowUnixMs() & "-" & $nextNum
  let item = MemoryItem(
    id: newId,
    text: text,
    tags: tags,
    createdAt: nowUnixMs()
  )
  items.add(item)
  if items.len > MemoryMaxEntries:
    items = items[items.len - MemoryMaxEntries .. ^1]
  saveMemories(agentDir, items)
  (true, item, "")

proc deleteMemory*(agentDir, idOrIndex: string): tuple[ok: bool, error: string] =
  let key = idOrIndex.strip()
  if key.len == 0:
    return (false, "Memory id or 1-based index is required")
  var items = loadMemories(agentDir)
  var found = -1
  for i, it in items.pairs:
    if it.id == key:
      found = i
      break
  if found < 0:
    try:
      let idx = parseInt(key) - 1
      if idx >= 0 and idx < items.len:
        found = idx
    except ValueError:
      discard
  if found < 0:
    return (false, "Memory not found: " & key)
  items.delete(found)
  saveMemories(agentDir, items)
  (true, "")

proc formatMemoriesForPrompt*(agentDir: string): string =
  let items = loadMemories(agentDir)
  if items.len == 0:
    return ""
  var lines: seq[string] = @[]
  var totalBytes = 0
  let startIdx = max(0, items.len - MemoryPromptMaxEntries)
  for i in startIdx ..< items.len:
    let it = items[i]
    let line = "- [" & it.id & "] " & it.text
    if totalBytes + line.len + 1 > MemoryPromptMaxBytes:
      break
    lines.add(line)
    totalBytes += line.len + 1
  lines.join("\n")
