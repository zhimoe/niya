# Pi-compatible JSON event encoding shared by JSONL, RPC, TUI, ACP, and HTTP.

import std/[json, tables]
import ./[types, agent_events, utf8]

proc runStopMessage*(msg: AgentMessage, turnLimit: int): string =
  case msg.stopReason
  of srStop: ""
  of srLength: "Model response reached its output limit"
  of srTurnLimit: "Agent reached the limit of " & $turnLimit & (if turnLimit == 1: " turn" else: " turns")
  of srBudgetLimit: (if msg.errorMessage.len > 0: msg.errorMessage else: "Agent reached the run cost budget limit")
  of srTimeout: (if msg.errorMessage.len > 0: msg.errorMessage else: "Agent run timed out")
  of srSchemaError: (if msg.errorMessage.len > 0: msg.errorMessage else: "Final output failed --output-schema validation")
  of srAborted: "Run cancelled"
  of srError: (if msg.errorMessage.len > 0: msg.errorMessage else: "Model request failed")
  of srToolUse: "Run ended before the model completed its response"

proc runExitCode*(reason: StopReason): int =
  case reason
  of srStop: 0
  of srError, srToolUse: 1
  of srLength: 2
  of srTurnLimit: 3
  of srBudgetLimit: 4
  of srTimeout: 5
  of srSchemaError: 6
  of srAborted: 130

proc writeAgentJson*(record: JsonNode) =
  stdout.writeLine(encodeJsonUtf8(record))
  stdout.flushFile()

proc makeJsonEventPrinter*(emit: proc(record: JsonNode) {.closure.} = nil): AgentEventCallback =
  ## Emit Pi's message and tool lifecycle while retaining Niya's legacy delta records.
  var nextIndex = 0
  var textIndex = -1
  var thinkingIndex = -1
  var toolIndexes = initTable[int, int]()
  var usage = Usage()

  let sink = if emit.isNil: writeAgentJson else: emit

  proc update(event: JsonNode) =
    sink(%*{"type": "message_update", "usage": usage.toJson(), "assistantMessageEvent": event})

  return proc(ev: AgentEvent) =
    case ev.kind
    of aekRunStart:
      sink(%*{"type": "agent_start"})
    of aekTurnStart:
      nextIndex = 0
      textIndex = -1
      thinkingIndex = -1
      toolIndexes.clear()
      usage = Usage()
      sink(%*{"type": "turn_start", "turn": ev.turnIndex, "model": ev.modelId})
      sink(%*{"type": "message_start", "message": {"role": "assistant", "content": [],
        "model": ev.modelId, "stopReason": "pending", "timestamp": nowUnixMs()}})
    of aekMessage:
      let message = ev.observedMessage.toJson()
      sink(%*{"type": "message_start", "entryId": ev.observedEntryId, "message": message})
      sink(%*{"type": "message_end", "entryId": ev.observedEntryId, "message": message})
    of aekAssistantEnd:
      let message = ev.assistantMessage
      let text = collectText(message.assistantBlocks)
      let thinking = collectThinking(message.assistantBlocks)
      if textIndex >= 0: update(%*{"type": "text_end", "contentIndex": textIndex, "content": text})
      if thinkingIndex >= 0: update(%*{"type": "thinking_end", "contentIndex": thinkingIndex, "content": thinking})
      sink(%*{"type": "message_end", "entryId": ev.assistantEntryId, "message": message.toJson()})
    of aekStream:
      let sev = ev.streamEvent
      case sev.kind
      of sekTextDelta:
        if textIndex < 0:
          textIndex = nextIndex
          inc nextIndex
          update(%*{"type": "text_start", "contentIndex": textIndex})
        update(%*{"type": "text_delta", "contentIndex": textIndex, "delta": sev.textDelta})
        sink(%*{"type": "text_delta", "delta": sev.textDelta})
      of sekThinkingDelta:
        if thinkingIndex < 0:
          thinkingIndex = nextIndex
          inc nextIndex
          update(%*{"type": "thinking_start", "contentIndex": thinkingIndex})
        update(%*{"type": "thinking_delta", "contentIndex": thinkingIndex, "delta": sev.thinkingDelta})
        sink(%*{"type": "thinking_delta", "delta": sev.thinkingDelta})
      of sekToolCallStart:
        toolIndexes[sev.callIndex] = nextIndex
        update(%*{"type": "toolcall_start", "contentIndex": nextIndex, "id": sev.callId, "toolName": sev.callName})
        inc nextIndex
      of sekToolCallDelta:
        if toolIndexes.hasKey(sev.deltaIndex):
          update(%*{"type": "toolcall_delta", "contentIndex": toolIndexes[sev.deltaIndex], "delta": sev.argumentsDelta})
      of sekToolCallEnd:
        if toolIndexes.hasKey(sev.endIndex):
          update(%*{"type": "toolcall_end", "contentIndex": toolIndexes[sev.endIndex], "toolCall": sev.finishedCall.toJson()})
      of sekDone:
        usage = sev.usage
      of sekError:
        sink(%*{"type": "error", "message": sev.errorMsg})
      of sekRetryStart:
        sink(%*{"type": "auto_retry_start", "attempt": sev.retryAttempt, "maxAttempts": sev.retryLimit,
          "delayMs": sev.retryDelayMs, "errorMessage": sev.retryError})
      of sekRetryEnd:
        let event = %*{"type": "auto_retry_end", "success": sev.retryError.len == 0, "attempt": sev.retryAttempt}
        if sev.retryError.len > 0: event["finalError"] = %sev.retryError
        sink(event)
      of sekStart:
        discard
    of aekToolStart:
      sink(%*{"type": "tool_execution_start", "toolCallId": ev.toolCallId,
        "toolName": ev.toolName, "args": ev.toolArgs})
    of aekToolUpdate:
      sink(%*{"type": "tool_execution_update", "toolCallId": ev.updateToolCallId, "toolName": ev.updateToolName,
        "args": ev.updateToolArgs, "partialResult": {"content": [textBlock(ev.partialOutput).toJson()]}})
    of aekToolEnd:
      var content = newJArray()
      for blockItem in ev.toolOutput.content: content.add(blockItem.toJson())
      sink(%*{"type": "tool_execution_end", "toolCallId": ev.endToolCallId, "toolName": ev.endToolName,
        "isError": ev.toolOutput.isError, "output": collectText(ev.toolOutput.content), "durationMs": ev.toolDurationMs,
        "diff": ev.toolOutput.diff, "fullOutputPath": ev.toolOutput.fullOutputPath,
        "result": {"content": content}})
    of aekCompactionStart:
      sink(%*{"type": "compaction_start", "reason": ev.compactionReason})
    of aekCompaction:
      let event = %*{"type": "compaction_end", "reason": ev.compactionReason,
        "aborted": ev.compactionAborted, "willRetry": ev.summaryText.len > 0 and ev.compactionReason == "overflow"}
      if ev.summaryText.len > 0:
        event["result"] = %*{"summary": ev.summaryText, "firstKeptEntryId": ev.firstKeptId, "tokensBefore": ev.tokensBefore,
          "estimatedTokensAfter": ev.estimatedTokensAfter, "usage": ev.compactionUsage.toJson()}
      if ev.compactionError.len > 0: event["errorMessage"] = %ev.compactionError
      sink(event)
    of aekTurnEnd:
      var results = newJArray()
      for message in ev.turnToolResults: results.add(message.toJson())
      sink(%*{"type": "turn_end", "entryId": ev.assistantEntryId, "message": ev.assistantMessage.toJson(), "toolResults": results})
    of aekQueueUpdate:
      sink(%*{"type": "queue_update", "steering": ev.queuedSteering, "followUp": ev.queuedFollowUps})
    of aekNotice:
      sink(%*{"type": "notice", "text": ev.text})
    of aekRunEnd:
      var messages = newJArray()
      for message in ev.runMessages: messages.add(message.toJson())
      let reason = ev.finalMessage.stopReason
      let ended = %*{"type": "agent_end", "messages": messages, "willRetry": false,
        "turns": ev.totalTurns, "stopReason": $reason, "exitCode": runExitCode(reason),
        "metrics": {
          "duration_ms": ev.metrics.durationMs,
          "time_to_first_token_ms": ev.metrics.timeToFirstTokenMs,
          "time_to_first_tool_ms": ev.metrics.timeToFirstToolMs,
          "time_to_first_useful_result_ms": ev.metrics.timeToFirstUsefulResultMs,
          "model_duration_ms": ev.metrics.modelDurationMs,
          "tool_duration_ms": ev.metrics.toolDurationMs,
          "approval_wait_ms": ev.metrics.approvalWaitMs,
          "model_rounds": ev.metrics.modelRounds,
          "tool_calls": ev.metrics.toolCalls,
          "cache_hit_tokens": ev.metrics.cacheHitTokens
        }}
      if reason != srStop:
        ended["errorMessage"] = %runStopMessage(ev.finalMessage, ev.totalTurns)
      sink(ended)
      sink(%*{"type": "agent_settled", "aborted": ev.finalMessage.stopReason == srAborted})
