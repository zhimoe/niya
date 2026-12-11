## OSC 7501 Program Status Protocol reports for the interactive terminal.

import std/[base64, os, strutils]
import ./[terminal_io, types]

type
  ProgramStatus* = enum
    psUnreported, psIdle, psWorking, psWaitPermission, psWaitQuestion, psWaitAuth,
    psDone, psError, psTimeout, psBudgetLimit, psTurnLimit, psOutputLimit, psSchemaError

  ProgramStatusReporter* = ref object
    latest: ProgramStatus

# Keep all messages local to Niya. The terminal may surface them outside the pane.
const fields: array[ProgramStatus, tuple[state, kind, message: string]] = [
  psUnreported: ("", "", ""),
  psIdle: ("idle", "", ""),
  psWorking: ("working", "", ""),
  psWaitPermission: ("blocked", "permission", "Waiting for tool approval"),
  psWaitQuestion: ("blocked", "question", "Waiting for an answer"),
  psWaitAuth: ("blocked", "auth", "Waiting for a credential"),
  psDone: ("done", "", ""),
  psError: ("error", "", "Work failed"),
  psTimeout: ("error", "", "Run timed out"),
  psBudgetLimit: ("error", "", "Run reached its cost budget"),
  psTurnLimit: ("error", "", "Run reached its turn limit"),
  psOutputLimit: ("error", "", "Model reached its output limit"),
  psSchemaError: ("error", "", "Output did not match the schema"),
]

proc newProgramStatusReporter*(): ProgramStatusReporter =
  if not isInteractiveTerminal() or not supportsAnsiOutput():
    return nil
  let setting = getEnv("NIYA_PROGRAM_STATUS")
  let directTerminal = getEnv("TMUX").len == 0 and getEnv("STY").len == 0
  let autoDetected = directTerminal and getEnv("REX_BLOCK").startsWith("block:")
  if setting == "1" or (setting.len == 0 and autoDetected):
    result = ProgramStatusReporter()

proc state*(reporter: ProgramStatusReporter): ProgramStatus =
  if reporter.isNil: psUnreported else: reporter.latest

proc invalidate*(reporter: ProgramStatusReporter) =
  ## Forget the last reported status so the next report re-emits even if unchanged.
  if not reporter.isNil:
    reporter.latest = psUnreported

proc report*(reporter: ProgramStatusReporter, status: ProgramStatus) =
  if reporter.isNil or status == psUnreported or status == reporter.latest:
    return
  let (state, kind, message) = fields[status]
  var report = "\x1b]7501;state=" & state & ":app=niya"
  if kind.len > 0:
    report.add(":kind=" & kind)
  if message.len > 0:
    report.add(":msg=" & base64.encode(message))
  report.add("\x1b\\")
  try:
    stdout.write(report)
    stdout.flushFile()
    reporter.latest = status
  except IOError:
    discard # Status reporting is best-effort if the terminal disconnects.

proc resend*(reporter: ProgramStatusReporter) =
  ## Re-emit the last reported status after a modal, external editor, or terminal resume.
  if reporter.isNil or reporter.latest == psUnreported:
    return
  let status = reporter.latest
  reporter.latest = psUnreported
  reporter.report(status)

func completedProgramStatus*(reason: StopReason): ProgramStatus =
  case reason
  of srStop: psDone
  of srAborted: psIdle
  of srError, srToolUse: psError
  of srTimeout: psTimeout
  of srBudgetLimit: psBudgetLimit
  of srTurnLimit: psTurnLimit
  of srLength: psOutputLimit
  of srSchemaError: psSchemaError
