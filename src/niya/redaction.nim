# Secret detection and redaction shared by tool output, checkpoints, hooks, and taint.

import std/[base64, json, strutils]

type
  SecretPattern = object
    prefix: string
    minSuffix: int
    kind: string

const SecretPatterns = [
  SecretPattern(prefix: "sk-ant-", minSuffix: 12, kind: "anthropic-key"),
  SecretPattern(prefix: "sk-proj-", minSuffix: 12, kind: "openai-key"),
  SecretPattern(prefix: "sk_live_", minSuffix: 12, kind: "stripe-key"),
  SecretPattern(prefix: "sk-", minSuffix: 16, kind: "api-key"),
  SecretPattern(prefix: "github_pat_", minSuffix: 20, kind: "github-token"),
  SecretPattern(prefix: "ghp_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "gho_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "ghs_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "ghu_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "glpat-", minSuffix: 12, kind: "gitlab-token"),
  SecretPattern(prefix: "xoxb-", minSuffix: 10, kind: "slack-token"),
  SecretPattern(prefix: "xoxp-", minSuffix: 10, kind: "slack-token"),
  SecretPattern(prefix: "AKIA", minSuffix: 16, kind: "aws-access-key"),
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

proc redactSecrets*(text: string): tuple[text: string, changed: bool] =
  ## Replace complete known secret tokens. The surrounding text is preserved.
  if text.len == 0:
    return ("", false)
  var output = ""
  var copyFrom = 0
  var i = 0
  var changed = false

  template emitReplacement(startIdx: int, replacement: string, nextIdx: int) =
    if not changed:
      output = newStringOfCap(text.len)
      changed = true
    if startIdx > copyFrom:
      output.add(text[copyFrom ..< startIdx])
    output.add(replacement)
    copyFrom = nextIdx
    i = nextIdx

  while i < text.len:
    case text[i]
    of '-':
      if startsWithAt(text, "-----BEGIN ", i):
        let keyBlock = redactPrivateKeyBlock(text, i)
        if keyBlock.found:
          emitReplacement(i, "[REDACTED:private-key]", keyBlock.stop)
          continue
    of 's', 'g', 'x', 'A':
      if isBoundaryBefore(text, i):
        var matched = false
        for pattern in SecretPatterns:
          if pattern.prefix[0] != text[i] or not startsWithAt(text, pattern.prefix, i):
            continue
          var stop = i + pattern.prefix.len
          while stop < text.len and isTokenChar(text[stop]):
            inc stop
          if stop - i >= pattern.prefix.len + pattern.minSuffix:
            emitReplacement(i, "[REDACTED:" & pattern.kind & "]", stop)
            matched = true
            break
        if matched:
          continue
      if text[i] == 'A':
        let awsMatch = matchAwsSecretAssignment(text, i)
        if awsMatch.found:
          emitReplacement(awsMatch.valStart, "[REDACTED:aws-secret-key]", awsMatch.valEnd)
          continue
    of 'a':
      let awsMatch = matchAwsSecretAssignment(text, i)
      if awsMatch.found:
        emitReplacement(awsMatch.valStart, "[REDACTED:aws-secret-key]", awsMatch.valEnd)
        continue
    of 'b', 'B':
      if isBoundaryBefore(text, i):
        if startsWithIgnoreAsciiCaseAt(text, "bearer", i) and
            i + 6 < text.len and text[i + 6] in {' ', '\t'}:
          var tokStart = i + 6
          while tokStart < text.len and text[tokStart] in {' ', '\t'}:
            inc tokStart
          var stop = tokStart
          while stop < text.len and isTokenChar(text[stop]):
            inc stop
          if stop - tokStart >= 8:
            emitReplacement(tokStart, "[REDACTED:bearer-token]", stop)
            continue
        if startsWithIgnoreAsciiCaseAt(text, "basic ", i):
          var stop = i + 6
          while stop < text.len and isBase64Char(text[stop]):
            inc stop
          if stop - (i + 6) >= 8 and looksLikeBasicCredential(text, i, text[i + 6 ..< stop]):
            emitReplacement(i + 6, "[REDACTED:basic-auth]", stop)
            continue
    of 'e':
      let jwtEnd = matchJwtAt(text, i)
      if jwtEnd > i:
        emitReplacement(i, "[REDACTED:jwt]", jwtEnd)
        continue
    else:
      discard
    inc i

  if not changed:
    return (text, false)
  if copyFrom < text.len:
    output.add(text[copyFrom ..< text.len])
  (output, true)

proc containsKnownSecret*(text: string): bool =
  redactSecrets(text).changed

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
