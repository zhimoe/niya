# Minimal JSON Schema validation for sub-agent structured reports.
# Supports the common subset used by agent profiles: type, properties,
# required, items, enum, anyOf/allOf, and additionalProperties.

import std/[json, options, strutils, unicode]

const
  MaxSchemaDepth = 32
  UnsupportedValidationKeywords = [
    "$ref", "$dynamicRef", "oneOf", "not", "if", "then", "else",
    "pattern", "format", "patternProperties", "propertyNames",
    "multipleOf", "exclusiveMinimum", "exclusiveMaximum", "uniqueItems",
    "contains", "minContains", "maxContains", "dependentRequired",
    "dependentSchemas", "unevaluatedProperties", "unevaluatedItems",
    "prefixItems", "minProperties", "maxProperties", "contentEncoding",
    "contentMediaType", "contentSchema"
  ]

proc typeMatches(schemaType: string, value: JsonNode): bool =
  case schemaType
  of "object": value.kind == JObject
  of "array": value.kind == JArray
  of "string": value.kind == JString
  of "integer": value.kind == JInt
  of "number": value.kind == JInt or value.kind == JFloat
  of "boolean": value.kind == JBool
  of "null": value.kind == JNull
  else: false

proc jsonSchemaEqual(a, b: JsonNode): bool =
  if a.isNil or b.isNil:
    return a.isNil and b.isNil
  if a.kind == b.kind:
    case a.kind
    of JArray:
      if a.len != b.len: return false
      for i in 0 ..< a.len:
        if not jsonSchemaEqual(a[i], b[i]): return false
      return true
    of JObject:
      if a.len != b.len: return false
      for k, v in a.pairs:
        if not b.hasKey(k) or not jsonSchemaEqual(v, b[k]): return false
      return true
    else:
      return a == b
  if (a.kind == JInt and b.kind == JFloat) or (a.kind == JFloat and b.kind == JInt):
    return a.getFloat() == b.getFloat()
  false

proc errorAt(path: string, message: string): string =
  if path.len == 0: message else: path & ": " & message

proc validateNode(schema, value: JsonNode, path: string, depth: int, errors: var seq[string]) =
  if depth > MaxSchemaDepth:
    errors.add(errorAt(path, "schema nesting exceeds the limit"))
    return
  if schema.isNil:
    return
  if schema.kind == JBool:
    if not schema.getBool():
      errors.add(errorAt(path, "value rejected by false schema"))
    return
  if schema.kind != JObject:
    return
  if value.isNil:
    errors.add(errorAt(path, "value is null"))
    return

  if schema.hasKey("const") and not jsonSchemaEqual(schema["const"], value):
    errors.add(errorAt(path, "does not equal the allowed constant"))

  if schema.hasKey("anyOf") and schema["anyOf"].kind == JArray:
    var matched = false
    for candidate in schema["anyOf"].items:
      var trial: seq[string] = @[]
      validateNode(candidate, value, path, depth + 1, trial)
      if trial.len == 0:
        matched = true
        break
    if not matched:
      errors.add(errorAt(path, "does not match any allowed schema"))
      return

  if schema.hasKey("allOf") and schema["allOf"].kind == JArray:
    for candidate in schema["allOf"].items:
      validateNode(candidate, value, path, depth + 1, errors)

  if schema.hasKey("type"):
    let typeNode = schema["type"]
    if typeNode.kind == JString:
      if not typeMatches(typeNode.getStr(), value):
        errors.add(errorAt(path, "expected " & typeNode.getStr()))
        return
    elif typeNode.kind == JArray:
      var matched = false
      for item in typeNode.items:
        if item.kind == JString and typeMatches(item.getStr(), value):
          matched = true
          break
      if not matched:
        errors.add(errorAt(path, "does not match any declared type"))
        return

  if schema.hasKey("enum") and schema["enum"].kind == JArray:
    var matched = false
    for item in schema["enum"].items:
      if jsonSchemaEqual(item, value):
        matched = true
        break
    if not matched:
      errors.add(errorAt(path, "is not one of the allowed values"))

  case value.kind
  of JObject:
    if schema.hasKey("required") and schema["required"].kind == JArray:
      for item in schema["required"].items:
        if item.kind == JString and not value.hasKey(item.getStr()):
          errors.add(errorAt(path, "missing required property " & item.getStr()))
    if schema.hasKey("properties") and schema["properties"].kind == JObject:
      for key, childSchema in schema["properties"].pairs:
        if value.hasKey(key):
          validateNode(childSchema, value[key], (if path.len == 0: key else: path & "." & key),
            depth + 1, errors)
    if schema.hasKey("additionalProperties"):
      let additional = schema["additionalProperties"]
      if additional.kind == JBool and not additional.getBool():
        for key in value.keys:
          if not (schema.hasKey("properties") and schema["properties"].kind == JObject and
              schema["properties"].hasKey(key)):
            errors.add(errorAt(path, "unexpected property " & key))
      elif additional.kind == JObject:
        for key, child in value.pairs:
          if not (schema.hasKey("properties") and schema["properties"].kind == JObject and
              schema["properties"].hasKey(key)):
            validateNode(additional, child, (if path.len == 0: key else: path & "." & key),
              depth + 1, errors)
  of JArray:
    if schema.hasKey("minItems") and schema["minItems"].kind == JInt and
        value.len < schema["minItems"].getInt():
      errors.add(errorAt(path, "has fewer items than allowed"))
    if schema.hasKey("maxItems") and schema["maxItems"].kind == JInt and
        value.len > schema["maxItems"].getInt():
      errors.add(errorAt(path, "has more items than allowed"))
    if schema.hasKey("items"):
      let items = schema["items"]
      if items.kind == JObject:
        for index, child in value.elems:
          validateNode(items, child, path & "[" & $index & "]", depth + 1, errors)
      elif items.kind == JArray:
        for index, child in value.elems:
          if index < items.len:
            validateNode(items[index], child, path & "[" & $index & "]", depth + 1, errors)
  of JString:
    let text = value.getStr()
    let charLen = runeLen(text)
    if schema.hasKey("minLength") and schema["minLength"].kind == JInt and
        charLen < schema["minLength"].getInt():
      errors.add(errorAt(path, "is shorter than allowed"))
    if schema.hasKey("maxLength") and schema["maxLength"].kind == JInt and
        charLen > schema["maxLength"].getInt():
      errors.add(errorAt(path, "is longer than allowed"))
  of JInt, JFloat:
    if schema.hasKey("minimum") and schema["minimum"].kind in {JInt, JFloat}:
      let minNode = schema["minimum"]
      let below =
        if value.kind == JInt and minNode.kind == JInt:
          value.getBiggestInt() < minNode.getBiggestInt()
        else:
          value.getFloat() < minNode.getFloat()
      if below:
        errors.add(errorAt(path, "is below the minimum"))
    if schema.hasKey("maximum") and schema["maximum"].kind in {JInt, JFloat}:
      let maxNode = schema["maximum"]
      let above =
        if value.kind == JInt and maxNode.kind == JInt:
          value.getBiggestInt() > maxNode.getBiggestInt()
        else:
          value.getFloat() > maxNode.getFloat()
      if above:
        errors.add(errorAt(path, "is above the maximum"))
  else:
    discard

proc collectUnsupportedKeywords(schema: JsonNode, path: string, depth: int,
                                found: var seq[string]) =
  if schema.isNil or depth > MaxSchemaDepth or schema.kind != JObject:
    return
  for keyword in UnsupportedValidationKeywords:
    if schema.hasKey(keyword):
      found.add(errorAt(path, "unsupported keyword '" & keyword & "'"))

  for key in ["anyOf", "allOf", "oneOf"]:
    if schema.hasKey(key) and schema[key].kind == JArray:
      for index, child in schema[key].elems:
        collectUnsupportedKeywords(child, path & "." & key & "[" & $index & "]",
          depth + 1, found)
  for key in ["not", "if", "then", "else", "additionalProperties"]:
    if schema.hasKey(key) and schema[key].kind == JObject:
      collectUnsupportedKeywords(schema[key], path & "." & key, depth + 1, found)
  if schema.hasKey("properties") and schema["properties"].kind == JObject:
    for name, child in schema["properties"].pairs:
      collectUnsupportedKeywords(child, path & ".properties." & name, depth + 1, found)
  if schema.hasKey("items"):
    let items = schema["items"]
    if items.kind == JObject:
      collectUnsupportedKeywords(items, path & ".items", depth + 1, found)
    elif items.kind == JArray:
      for index, child in items.elems:
        collectUnsupportedKeywords(child, path & ".items[" & $index & "]", depth + 1, found)
    elif items.kind == JBool:
      found.add(errorAt(path & ".items", "unsupported keyword 'items' (boolean form)"))

proc unsupportedKeywords*(schema: JsonNode): seq[string] =
  ## Return validation keywords this subset cannot enforce, with their paths.
  collectUnsupportedKeywords(schema, "$", 0, result)

proc validate*(schema, value: JsonNode): seq[string] =
  ## Return validation errors; an empty result means the value matches.
  validateNode(schema, value, "$", 0, result)

proc isValid*(schema, value: JsonNode): bool =
  validate(schema, value).len == 0

proc extractJson*(text: string): tuple[value: Option[JsonNode], error: string] =
  ## Parse a model report as JSON, tolerating a surrounding Markdown fence.
  var body = text.strip()
  if body.startsWith("```"):
    let firstNewline = body.find('\n')
    if firstNewline >= 0:
      body = body[firstNewline + 1 .. ^1]
    else:
      body = body[3 .. ^1].strip()
      if body.startsWith("json") and body.len > 4 and body[4] in {' ', '\t', '{', '['}:
        body = body[4 .. ^1].strip()
    if body.strip().endsWith("```"):
      body = body.strip()
      body = body[0 ..< body.len - 3].strip()
  if body.len == 0:
    return (none(JsonNode), "empty report")
  try:
    (some(parseJson(body)), "")
  except CatchableError as e:
    (none(JsonNode), e.msg)
