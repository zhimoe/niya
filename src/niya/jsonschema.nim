# Minimal JSON Schema validation for sub-agent structured reports.
# Supports the common subset used by agent profiles: type, const, enum,
# properties, required, items, anyOf/allOf, additionalProperties, and the
# length/range bounds below. Any other validation keyword is rejected before
# a model call instead of being silently ignored.

import std/[json, options, sets, strutils, unicode]

const
  MaxSchemaDepth = 32
  UnsupportedValidationKeywords = [
    "$ref", "$dynamicRef", "$recursiveRef", "$recursiveAnchor",
    "$dynamicAnchor", "$vocabulary", "oneOf", "not", "if", "then", "else",
    "pattern", "format", "patternProperties", "propertyNames",
    "multipleOf", "exclusiveMinimum", "exclusiveMaximum", "uniqueItems",
    "contains", "minContains", "maxContains", "dependentRequired",
    "dependentSchemas", "dependencies", "additionalItems",
    "unevaluatedProperties", "unevaluatedItems", "prefixItems",
    "minProperties", "maxProperties", "contentEncoding",
    "contentMediaType", "contentSchema"
  ]
  SupportedValidationKeywords = [
    "type", "const", "enum", "anyOf", "allOf", "required", "properties",
    "additionalProperties", "items", "minItems", "maxItems", "minLength",
    "maxLength", "minimum", "maximum"
  ]
  AnnotationKeywords = [
    "$schema", "$id", "$anchor", "$comment", "title", "description",
    "default", "examples", "example", "deprecated", "readOnly", "writeOnly"
  ]
  ContainerKeywords = ["definitions", "$defs"]
  AllowedTypeNames = ["object", "array", "string", "integer", "number",
                      "boolean", "null"]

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
      if items.kind in {JObject, JBool}:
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

proc isSchemaNode(node: JsonNode): bool =
  not node.isNil and node.kind in {JObject, JBool}

proc isNonNegativeInteger(node: JsonNode): bool =
  not node.isNil and node.kind == JInt and node.getInt() >= 0

proc isNumber(node: JsonNode): bool =
  not node.isNil and node.kind in {JInt, JFloat}

proc collectUnsupportedKeywords(schema: JsonNode, path: string, depth: int,
                                found: var seq[string]) =
  if schema.isNil:
    found.add(errorAt(path, "schema must not be null"))
    return
  if depth > MaxSchemaDepth:
    found.add(errorAt(path, "schema nesting exceeds the limit"))
    return
  if schema.kind == JBool:
    return
  if schema.kind != JObject:
    found.add(errorAt(path, "schema must be an object or boolean"))
    return

  for key, _ in schema.pairs:
    if key in UnsupportedValidationKeywords:
      found.add(errorAt(path, "unsupported keyword '" & key & "'"))
    elif key notin SupportedValidationKeywords and key notin AnnotationKeywords and
        key notin ContainerKeywords and not key.startsWith("x-") and
        not key.startsWith("X-"):
      found.add(errorAt(path, "unknown keyword '" & key & "'"))

  if schema.hasKey("type"):
    let typeNode = schema["type"]
    if typeNode.kind == JString:
      if typeNode.getStr() notin AllowedTypeNames:
        found.add(errorAt(path & ".type", "unknown type '" & typeNode.getStr() & "'"))
    elif typeNode.kind == JArray:
      if typeNode.len == 0:
        found.add(errorAt(path & ".type", "must contain at least one type"))
      else:
        var seenTypes = initHashSet[string]()
        for index, item in typeNode.elems:
          if item.kind != JString or item.getStr() notin AllowedTypeNames:
            found.add(errorAt(path & ".type[" & $index & "]", "must be a supported type name"))
          elif item.getStr() in seenTypes:
            found.add(errorAt(path & ".type[" & $index & "]", "duplicate type '" & item.getStr() & "'"))
          else:
            seenTypes.incl(item.getStr())
    else:
      found.add(errorAt(path & ".type", "must be a string or an array of strings"))

  if schema.hasKey("enum"):
    if schema["enum"].kind != JArray:
      found.add(errorAt(path & ".enum", "must be an array"))
    elif schema["enum"].len == 0:
      found.add(errorAt(path & ".enum", "must contain at least one value"))

  for key in ["anyOf", "allOf"]:
    if schema.hasKey(key):
      let value = schema[key]
      if value.kind != JArray:
        found.add(errorAt(path & "." & key, "must be an array of schemas"))
      elif value.len == 0:
        found.add(errorAt(path & "." & key, "must contain at least one schema"))
      else:
        for index, child in value.elems:
          if not isSchemaNode(child):
            found.add(errorAt(path & "." & key & "[" & $index & "]",
              "must be an object or boolean schema"))
          else:
            collectUnsupportedKeywords(child, path & "." & key & "[" & $index & "]",
              depth + 1, found)

  if schema.hasKey("required"):
    let required = schema["required"]
    if required.kind != JArray:
      found.add(errorAt(path & ".required", "must be an array of property names"))
    else:
      var seen = initHashSet[string]()
      for index, item in required.elems:
        if item.kind != JString:
          found.add(errorAt(path & ".required[" & $index & "]", "must be a string"))
        elif item.getStr() in seen:
          found.add(errorAt(path & ".required[" & $index & "]",
            "duplicate property name '" & item.getStr() & "'"))
        else:
          seen.incl(item.getStr())

  if schema.hasKey("properties"):
    let properties = schema["properties"]
    if properties.kind != JObject:
      found.add(errorAt(path & ".properties", "must be an object of schemas"))
    else:
      for name, child in properties.pairs:
        if not isSchemaNode(child):
          found.add(errorAt(path & ".properties." & name,
            "must be an object or boolean schema"))
        else:
          collectUnsupportedKeywords(child, path & ".properties." & name, depth + 1, found)

  if schema.hasKey("additionalProperties"):
    let additional = schema["additionalProperties"]
    if additional.kind == JObject:
      collectUnsupportedKeywords(additional, path & ".additionalProperties", depth + 1, found)
    elif additional.kind != JBool:
      found.add(errorAt(path & ".additionalProperties",
        "must be a boolean or a schema object"))

  if schema.hasKey("items"):
    let items = schema["items"]
    if items.kind == JObject:
      collectUnsupportedKeywords(items, path & ".items", depth + 1, found)
    elif items.kind == JBool:
      discard
    elif items.kind == JArray:
      if items.len == 0:
        found.add(errorAt(path & ".items", "must contain at least one schema"))
      else:
        for index, child in items.elems:
          if not isSchemaNode(child):
            found.add(errorAt(path & ".items[" & $index & "]",
              "must be an object or boolean schema"))
          else:
            collectUnsupportedKeywords(child, path & ".items[" & $index & "]", depth + 1, found)
    else:
      found.add(errorAt(path & ".items", "must be a schema object, boolean, or array of schemas"))

  for key in ["minItems", "maxItems", "minLength", "maxLength"]:
    if schema.hasKey(key) and not isNonNegativeInteger(schema[key]):
      found.add(errorAt(path & "." & key, "must be a non-negative integer"))

  for key in ["minimum", "maximum"]:
    if schema.hasKey(key) and not isNumber(schema[key]):
      found.add(errorAt(path & "." & key, "must be a number"))

  for key in ContainerKeywords:
    if schema.hasKey(key):
      let container = schema[key]
      if container.kind != JObject:
        found.add(errorAt(path & "." & key, "must be an object of schemas"))
      else:
        for name, child in container.pairs:
          if not isSchemaNode(child):
            found.add(errorAt(path & "." & key & "." & name,
              "must be an object or boolean schema"))
          else:
            collectUnsupportedKeywords(child, path & "." & key & "." & name,
              depth + 1, found)

proc unsupportedKeywords*(schema: JsonNode): seq[string] =
  ## Return validation keywords or malformed constraints this subset cannot enforce.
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
