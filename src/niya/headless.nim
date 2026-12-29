import std/[json, options, os, strutils]
import ./[types, agent, config, event_json, jsonschema, shell_tasks, session, tools, terminal_io, markdown, utf8]

# Print (-p) and JSONL (--mode json) non-interactive runners

type
  HeadlessOptions* = object
    outputSchemaRaw*: string
    outputFile*: string
    maxCostUsd*: float
    timeoutSeconds*: int

proc parseOutputSchemaSpec(raw, cwd: string): JsonNode =
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return nil
  let candidate = resolvePathFrom(trimmed, cwd)
  let text = if fileExists(candidate): stripUtf8Bom(readFile(candidate)) else: trimmed
  let parsed = parseJson(text)
  if parsed.kind != JObject:
    raise newException(IOError, "--output-schema must be a JSON Schema object")
  let unsupported = jsonschema.unsupportedKeywords(parsed)
  if unsupported.len > 0:
    raise newException(IOError,
      "--output-schema cannot enforce " & unsupported.join("; "))
  parsed

proc prepareHeadlessRun(rt: AgentRuntime, headless: HeadlessOptions):
    tuple[schema: JsonNode, prevCost: float, prevTimeout: int, prevAppends: seq[string]] =
  result.prevCost = rt.maxCostUsd
  result.prevTimeout = rt.timeoutSeconds
  result.prevAppends = rt.cliAppendPrompts
  if headless.maxCostUsd > 0.0:
    rt.maxCostUsd = headless.maxCostUsd
  if headless.timeoutSeconds > 0:
    rt.timeoutSeconds = headless.timeoutSeconds
  if headless.outputSchemaRaw.strip().len > 0:
    result.schema = parseOutputSchemaSpec(headless.outputSchemaRaw, rt.cfg.cwd)
    rt.cliAppendPrompts.add(
      "Return ONLY a valid JSON value matching this JSON Schema (no markdown fences or extra prose):\n" &
      encodeJsonUtf8(result.schema)
    )

proc validateAndWriteHeadlessOutput(
  finalMsg: var AgentMessage,
  schema: JsonNode,
  outputFile, cwd: string
): tuple[exitCode: int, outText: string, schemaErr: string] =
  result.exitCode = runExitCode(finalMsg.stopReason)
  result.outText = if finalMsg.stopReason == srError: "" else: collectText(finalMsg.assistantBlocks)
  if not schema.isNil and result.exitCode == 0:
    let extracted = jsonschema.extractJson(result.outText)
    if extracted.value.isNone:
      finalMsg.stopReason = srSchemaError
      finalMsg.errorMessage = if extracted.error.len > 0: extracted.error
        else: "Output did not contain a valid JSON value matching --output-schema"
      return (runExitCode(srSchemaError), result.outText, finalMsg.errorMessage)
    let errs = jsonschema.validate(schema, extracted.value.get)
    if errs.len > 0:
      finalMsg.stopReason = srSchemaError
      finalMsg.errorMessage = "Output failed --output-schema validation: " & errs.join("; ")
      return (runExitCode(srSchemaError), result.outText, finalMsg.errorMessage)
    result.outText = encodeJsonUtf8(extracted.value.get)
  if outputFile.strip().len > 0 and result.exitCode == 0:
    let dest = resolvePathFrom(outputFile.strip(), cwd)
    writeFileAtomic(dest, result.outText & (if result.outText.endsWith("\n"): "" else: "\n"))

proc runPrintMode*(rt: AgentRuntime, prompt: string, explicitFiles: seq[string],
                   headless = HeadlessOptions()): int =
  ## Run one prompt to completion, printing the final assistant text (Markdown-rendered when TTY, raw when piped).
  let createdShellTasks = rt.shellTasks.isNil
  if createdShellTasks:
    let storeDir = if not rt.session.isNil and rt.session.persist:
        shellTaskStoreDir(rt.cfg.agentDir, rt.cfg.cwd)
      else: ""
    rt.shellTasks = newShellTaskManager(storeDir)
  if not rt.noTools and not rt.toolRegistry.isNil:
    rt.toolRegistry.enableShellTaskParameters()
  defer:
    if createdShellTasks and not rt.shellTasks.isNil:
      rt.shellTasks.close()
      rt.shellTasks = nil
  let prep = prepareHeadlessRun(rt, headless)
  defer:
    rt.maxCostUsd = prep.prevCost
    rt.timeoutSeconds = prep.prevTimeout
    rt.cliAppendPrompts = prep.prevAppends
  var finalMsg = rt.runPrompt(prompt, explicitFiles)
  let (exitCode, txt, schemaErr) = validateAndWriteHeadlessOutput(finalMsg, prep.schema, headless.outputFile, rt.cfg.cwd)
  if txt.len > 0 and schemaErr.len == 0:
    if prep.schema.isNil and colorsActive() and isStdoutTty():
      let (cols, _) = terminalSize()
      stdout.writeLine(renderMarkdownText(txt, max(40, cols - 2), rt.cfg.cwd))
    else:
      stdout.writeLine(txt)
  if exitCode != 0:
    stderr.writeLine("Error: " & runStopMessage(finalMsg, rt.maxTurnsPerRun))
  exitCode

proc runJsonMode*(rt: AgentRuntime, prompt: string, explicitFiles: seq[string],
                  headless = HeadlessOptions()): int =
  ## Run one prompt to completion, emitting structured JSONL agent events on stdout.
  let createdShellTasks = rt.shellTasks.isNil
  if createdShellTasks:
    let storeDir = if not rt.session.isNil and rt.session.persist:
        shellTaskStoreDir(rt.cfg.agentDir, rt.cfg.cwd)
      else: ""
    rt.shellTasks = newShellTaskManager(storeDir)
  if not rt.noTools and not rt.toolRegistry.isNil:
    rt.toolRegistry.enableShellTaskParameters()
  defer:
    if createdShellTasks and not rt.shellTasks.isNil:
      rt.shellTasks.close()
      rt.shellTasks = nil
  let prep = prepareHeadlessRun(rt, headless)
  defer:
    rt.maxCostUsd = prep.prevCost
    rt.timeoutSeconds = prep.prevTimeout
    rt.cliAppendPrompts = prep.prevAppends
  writeAgentJson(rt.session.sessionHeaderToJson())
  var finalMsg = rt.runPrompt(prompt, explicitFiles, onEvent = makeJsonEventPrinter())
  let (exitCode, _, schemaErr) = validateAndWriteHeadlessOutput(finalMsg, prep.schema, headless.outputFile, rt.cfg.cwd)
  if schemaErr.len > 0:
    writeAgentJson(%*{"type": "schema_error", "error": schemaErr, "exitCode": exitCode})
  exitCode
