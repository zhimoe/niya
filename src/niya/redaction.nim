# Secret detection and redaction shared by tool output, checkpoints, hooks, and taint.

import std/[algorithm, base64, json, locks, strutils]

const
  StreamRedactMaxBuffer* = 16 * 1024
  MinLiteralSecretLen* = 8

type
  SecretPattern = object
    prefix: string
    minSuffix: int
    kind: string

  StreamRedactor* = ref object
    pending: string
    suppressed: bool
    inPrivateKey: bool

var
  literalSecretsLock: Lock
  literalSecrets: seq[string] = @[]

initLock(literalSecretsLock)

proc registerLiteralSecret*(secret: string) =
  ## Register a literal credential value (>= 8 chars) for redaction across all outputs.
  let cleaned = secret.strip()
  if cleaned.len < MinLiteralSecretLen:
    return
  acquire(literalSecretsLock)
  defer: release(literalSecretsLock)
  if cleaned notin literalSecrets:
    literalSecrets.add(cleaned)
    literalSecrets.sort(proc(a, b: string): int = cmp(b.len, a.len))

proc clearLiteralSecrets*() =
  acquire(literalSecretsLock)
  defer: release(literalSecretsLock)
  literalSecrets.setLen(0)

proc snapshotLiteralSecrets(): seq[string] =
  acquire(literalSecretsLock)
  defer: release(literalSecretsLock)
  result = literalSecrets

const SecretPatterns = [
  SecretPattern(prefix: "sk-ant-", minSuffix: 12, kind: "anthropic-key"),
  SecretPattern(prefix: "sk-proj-", minSuffix: 12, kind: "openai-key"),
  SecretPattern(prefix: "sk_live_", minSuffix: 12, kind: "stripe-key"),
  SecretPattern(prefix: "rk_live_", minSuffix: 12, kind: "stripe-key"),
  SecretPattern(prefix: "sk-", minSuffix: 16, kind: "api-key"),
  SecretPattern(prefix: "github_pat_", minSuffix: 20, kind: "github-token"),
  SecretPattern(prefix: "ghp_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "gho_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "ghs_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "ghu_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "glpat-", minSuffix: 12, kind: "gitlab-token"),
  SecretPattern(prefix: "hf_", minSuffix: 16, kind: "hf-token"),
  SecretPattern(prefix: "xoxb-", minSuffix: 10, kind: "slack-token"),
  SecretPattern(prefix: "xoxp-", minSuffix: 10, kind: "slack-token"),
  SecretPattern(prefix: "xoxa-", minSuffix: 10, kind: "slack-token"),
  SecretPattern(prefix: "AKIA", minSuffix: 16, kind: "aws-access-key"),
  SecretPattern(prefix: "ASIA", minSuffix: 16, kind: "aws-session-key"),
  SecretPattern(prefix: "AIza", minSuffix: 30, kind: "google-api-key")
]

proc startsWithAt(text, prefix: string, index: int): bool {.inline.} =
  if index < 0 or index + prefix.len > text.len:
    return false
  for i in 0 ..< prefix.len:
    if text[index + i] != prefix[i]:
      return false
  true

proc startsWithIgnoreAsciiCaseAt(text, lowerPrefix: string, index: int): bool {.inline.} =
  if index < 0 or index + lowerPrefix.len > text.len:
    return false
  for i in 0 ..< lowerPrefix.len:
    let c = text[index + i]
    let lc = if c in {'A'..'Z'}: chr(ord(c) + 32) else: c
    if lc != lowerPrefix[i]:
      return false
  true

proc isTokenChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.', '+', '/', '='}

proc isBase64UrlChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-'}

proc isBase64Char(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '+', '/', '=', '-', '_'}

proc isAwsSecretChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '/', '+', '='}

proc isBoundaryBefore(text: string, idx: int): bool =
  idx == 0 or text[idx - 1] notin {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc matchJwtAt(text: string, start: int): int =
  ## Return end index of a 3-part JWT (eyJ<hdr>.<payload>.<sig>) at start, or -1.
  if not isBoundaryBefore(text, start) or not startsWithAt(text, "eyJ", start):
    return -1
  var stop = start
  var dot1 = -1
  var dot2 = -1
  var dots = 0
  while stop < text.len:
    let ch = text[stop]
    if ch == '.':
      inc dots
      if dots == 1: dot1 = stop
      elif dots == 2: dot2 = stop
      else: return -1
      inc stop
    elif isBase64UrlChar(ch):
      inc stop
    else:
      break
  if dots != 2:
    return -1
  if dot1 - start < 10 or (dot2 - dot1 - 1) < 10 or (stop - dot2 - 1) < 10:
    return -1
  stop

proc looksLikeBasicCredential(text: string, prefixStart: int, token: string): bool =
  if token.len < 8:
    return false
  let lookbackStart = max(0, prefixStart - 24)
  let before = text[lookbackStart ..< prefixStart].toLowerAscii()
  if "authorization:" in before or "authorization=" in before or "proxy-authorization:" in before:
    return true
  if token.endsWith("="):
    return true
  try:
    let decoded = base64.decode(token)
    if ':' notin decoded or decoded.len < 3:
      return false
    for ch in decoded:
      if ord(ch) < 32 or ord(ch) == 127:
        return false
    true
  except CatchableError:
    false

proc matchAwsSecretAssignment(text: string, start: int): tuple[valStart, valEnd: int, found: bool] =
  ## Match aws_secret_access_key / AWS_SECRET_ACCESS_KEY / awsSecretAccessKey = <40-char secret>.
  if not isBoundaryBefore(text, start):
    return (0, 0, false)
  const keys = [
    "aws_secret_access_key",
    "aws-secret-access-key",
    "awssecretaccesskey"
  ]
  var keyEnd = -1
  for k in keys:
    if startsWithIgnoreAsciiCaseAt(text, k, start):
      keyEnd = start + k.len
      break
  if keyEnd < 0:
    return (0, 0, false)
  var p = keyEnd
  while p < text.len and text[p] in {' ', '\t', '"', '\''}:
    inc p
  if p >= text.len or text[p] notin {'=', ':'}:
    return (0, 0, false)
  inc p
  while p < text.len and text[p] in {' ', '\t', '"', '\''}:
    inc p
  let valStart = p
  while p < text.len and isAwsSecretChar(text[p]):
    inc p
  if p - valStart >= 32:
    return (valStart, p, true)
  (0, 0, false)

proc redactPrivateKeyBlock(text: string, start: int): tuple[stop: int, found: bool] =
  ## Return the first byte after a PEM or PGP private-key block, or the end of text.
  ## Works on both multiline PEM/PGP and single-line JSON-escaped PEM strings.
  const markers = ["PRIVATE KEY-----", "PRIVATE KEY BLOCK-----"]
  let limit = min(text.len, start + 96)
  var matchedMarker = ""
  var headerPos = -1
  for m in markers:
    let pos = text.find(m, start, limit - 1)
    if pos >= 0:
      headerPos = pos
      matchedMarker = m
      break
  if headerPos < 0:
    return (start, false)
  let endMarker = "-----END "
  var search = headerPos + matchedMarker.len
  while search < text.len:
    let endAt = text.find(endMarker, search)
    if endAt < 0:
      return (text.len, true)
    let after = text.find("-----", endAt + endMarker.len)
    if after >= 0 and text.find(matchedMarker, endAt, after + 4) >= 0:
      var stop = after + 5
      if stop < text.len and text[stop] == '\r': inc stop
      if stop < text.len and text[stop] == '\n': inc stop
      return (stop, true)
    search = endAt + endMarker.len
  (text.len, true)

proc matchUrlCredentials(text: string, start: int): tuple[passStart, passEnd: int, found: bool] =
  ## Match `scheme://user:pass@host` at `start` (pointing to `:` in `://`), returning password range.
  if not startsWithAt(text, "://", start):
    return (0, 0, false)
  var p = start + 3
  var colonPos = -1
  var atPos = -1
  while p < text.len:
    let ch = text[p]
    if ch in {'/', ' ', '\t', '\r', '\n', '"', '\'', '<', '>', ')'}:
      break
    if ch == ':' and colonPos < 0:
      colonPos = p
    elif ch == '@':
      atPos = p
      break
    inc p
  if colonPos > start + 3 and atPos > colonPos + 1:
    return (colonPos + 1, atPos, true)
  (0, 0, false)

proc redactSecrets*(text: string): tuple[text: string, changed: bool] =
  ## Replace complete known secret tokens and registered literal secrets. Surrounding text is preserved.
  if text.len == 0:
    return ("", false)
  var work = text
  var changed = false
  let literals = snapshotLiteralSecrets()
  for lit in literals:
    if lit.len >= MinLiteralSecretLen and lit in work:
      work = work.replace(lit, "[REDACTED:secret]")
      changed = true

  var output = ""
  var copyFrom = 0
  var i = 0
  var patternChanged = false

  template emitReplacement(startIdx: int, replacement: string, nextIdx: int) =
    if not patternChanged:
      output = newStringOfCap(work.len)
      patternChanged = true
      changed = true
    if startIdx > copyFrom:
      output.add(work[copyFrom ..< startIdx])
    output.add(replacement)
    copyFrom = nextIdx
    i = nextIdx

  while i < work.len:
    case work[i]
    of ':':
      if startsWithAt(work, "://", i):
        let urlCred = matchUrlCredentials(work, i)
        if urlCred.found:
          emitReplacement(urlCred.passStart, "[REDACTED:url-secret]", urlCred.passEnd)
          continue
    of '-':
      if startsWithAt(work, "-----BEGIN ", i):
        let keyBlock = redactPrivateKeyBlock(work, i)
        if keyBlock.found:
          emitReplacement(i, "[REDACTED:private-key]", keyBlock.stop)
          continue
    of 's', 'r', 'g', 'h', 'x', 'A':
      if isBoundaryBefore(work, i):
        var matched = false
        for pattern in SecretPatterns:
          if pattern.prefix[0] != work[i] or not startsWithAt(work, pattern.prefix, i):
            continue
          var stop = i + pattern.prefix.len
          while stop < work.len and isTokenChar(work[stop]):
            inc stop
          if stop - i >= pattern.prefix.len + pattern.minSuffix:
            emitReplacement(i, "[REDACTED:" & pattern.kind & "]", stop)
            matched = true
            break
        if matched:
          continue
      if work[i] == 'A':
        let awsMatch = matchAwsSecretAssignment(work, i)
        if awsMatch.found:
          emitReplacement(awsMatch.valStart, "[REDACTED:aws-secret-key]", awsMatch.valEnd)
          continue
    of 'a':
      let awsMatch = matchAwsSecretAssignment(work, i)
      if awsMatch.found:
        emitReplacement(awsMatch.valStart, "[REDACTED:aws-secret-key]", awsMatch.valEnd)
        continue
    of 'b', 'B':
      if isBoundaryBefore(work, i):
        if startsWithIgnoreAsciiCaseAt(work, "bearer", i) and
            i + 6 < work.len and work[i + 6] in {' ', '\t'}:
          var tokStart = i + 6
          while tokStart < work.len and work[tokStart] in {' ', '\t'}:
            inc tokStart
          var stop = tokStart
          while stop < work.len and isTokenChar(work[stop]):
            inc stop
          if stop - tokStart >= 8:
            emitReplacement(tokStart, "[REDACTED:bearer-token]", stop)
            continue
        if startsWithIgnoreAsciiCaseAt(work, "basic", i) and i + 5 < work.len and work[i+5] in {' ', '\t'}:
          var token = i + 5
          while token < work.len and work[token] in {' ', '\t'}: inc token
          var stop = token
          while stop < work.len and isBase64Char(work[stop]):
            inc stop
          if stop - token >= 8 and looksLikeBasicCredential(work, i, work[token ..< stop]):
            emitReplacement(token, "[REDACTED:basic-auth]", stop)
            continue
    of 'e':
      let jwtEnd = matchJwtAt(work, i)
      if jwtEnd > i:
        emitReplacement(i, "[REDACTED:jwt]", jwtEnd)
        continue
    else:
      discard
    inc i

  if not patternChanged:
    return (work, changed)
  if copyFrom < work.len:
    output.add(work[copyFrom ..< work.len])
  (output, true)

proc containsKnownSecret*(text: string): bool =
  redactSecrets(text).changed

proc newStreamRedactor*(): StreamRedactor =
  StreamRedactor(pending: "", suppressed: false, inPrivateKey: false)

proc potentialSecretTailStart*(text: string): int =
  ## Keep a bounded trailing suffix when a partial secret prefix or active token could straddle a chunk boundary.
  if text.len == 0:
    return 0
  let beginPos = text.rfind("-----BEGIN ")
  if beginPos >= 0 and text.find("-----END ", beginPos) < 0:
    return beginPos
  let lookback = max(0, text.len - 256)
  var i = text.len
  while i > lookback:
    let ch = text[i - 1]
    if ch in {'\n', '\r', ' ', '\t', '"', '\'', ',', ';', ')', ']', '}'}:
      break
    dec i
  # Also retain a few chars before whitespace for `Bearer <tok>` / `Basic <tok>` / `aws_secret_access_key = <tok>`.
  if i > lookback:
    let prevSpace = max(lookback, i - 32)
    let window = text[prevSpace ..< text.len].toLowerAscii()
    if "bearer" in window or "basic" in window or "aws_secret" in window or "-----" in window or "://" in window:
      return prevSpace
  i

proc feed*(sr: StreamRedactor, chunk: string): string =
  ## Feed a streaming chunk and emit the safe redacted prefix while buffering boundary-spanning tails.
  if sr.isNil or chunk.len == 0:
    return ""
  if sr.inPrivateKey:
    let data = sr.pending & chunk
    let marker = data.find("-----END ")
    let finish = if marker >= 0: data.find("PRIVATE KEY-----", marker) else: -1
    if finish < 0:
      sr.pending = data[max(0, data.len - 128)..^1]
      return ""
    sr.inPrivateKey = false
    sr.pending = ""
    return sr.feed(data[finish + "PRIVATE KEY-----".len..^1])
  if sr.suppressed:
    if '\n' in chunk:
      let nl = chunk.find('\n')
      sr.suppressed = false
      sr.pending = ""
      if nl + 1 < chunk.len:
        return sr.feed(chunk[nl + 1 .. ^1])
    return ""
  sr.pending.add(chunk)
  if sr.pending.len > StreamRedactMaxBuffer:
    let start = sr.pending.rfind("-----BEGIN ")
    if start >= 0 and sr.pending.find("-----END ", start) < 0:
      sr.inPrivateKey = true
      sr.pending = sr.pending[max(start, sr.pending.len - 128)..^1]
      return "[REDACTED:private-key]"
    let redacted = redactSecrets(sr.pending).text
    sr.pending = ""
    sr.suppressed = true
    if redacted.len <= StreamRedactMaxBuffer:
      return redacted & "[REDACTED:stream-overflow]"
    return "[REDACTED]"
  let splitAt = potentialSecretTailStart(sr.pending)
  if splitAt <= 0:
    return ""
  let ready = sr.pending[0 ..< splitAt]
  sr.pending = sr.pending[splitAt .. ^1]
  redactSecrets(ready).text

proc flush*(sr: StreamRedactor): string =
  ## Flush any remaining buffered bytes at end-of-stream.
  if sr.isNil or sr.inPrivateKey or sr.pending.len == 0:
    return ""
  result = redactSecrets(sr.pending).text
  sr.pending = ""
  sr.suppressed = false

proc redactJsonStrings*(node: JsonNode): JsonNode =
  ## Redact string values recursively; useful for structured sub-agent reports.
  if node.isNil:
    return node
  case node.kind
  of JString:
    result = %redactSecrets(node.getStr()).text
  of JArray:
    result = newJArray()
    for item in node.items:
      result.add(redactJsonStrings(item))
  of JObject:
    result = newJObject()
    for key, value in node.pairs:
      result[key] = redactJsonStrings(value)
  else:
    result = node
