# Embed Niya through the stable SDK facade.
#
# Build:
#   nim c -r examples/embed_niya.nim
#
# Configure a provider/model first (normally ~/.niya/agent or --agent-dir) or
# set an API key environment variable. This example uses the current directory
# and keeps the session in memory.

import std/os
import ../src/niya/sdk

proc main() =
  let prompt = if paramCount() > 0: paramStr(1) else: "Summarize this repository in one sentence."
  let agent = newNiyaAgent(NiyaAgentOptions(
    cwd: getCurrentDir(),
    noMcp: true,
    persist: false,
    subagents: false
  ))
  defer: agent.close()

  echo "session: ", agent.sessionId
  let reply = agent.prompt(prompt, onEvent = proc(ev: NiyaEvent) =
    case ev.kind
    of nieTextDelta:
      stdout.write(ev.text)
      stdout.flushFile()
    of nieToolStart:
      stderr.writeLine("[tool] " & ev.toolName)
    of nieNotice:
      stderr.writeLine("[notice] " & ev.text)
    else:
      discard)
  echo ""
  if reply.errorMessage.len > 0:
    stderr.writeLine("error: " & reply.errorMessage)
    quit(1)

when isMainModule:
  main()
