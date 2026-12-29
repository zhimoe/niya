import std/[json, os, strutils]
import ./types

type
  AgentEventKind* = enum
    aekRunStart
    aekTurnStart
    aekStream
    aekMessage
    aekAssistantEnd
    aekToolStart
    aekToolUpdate
    aekToolEnd
    aekCompactionStart
    aekCompaction
    aekTurnEnd
    aekQueueUpdate
    aekNotice
    aekRunEnd

  RunMetrics* = object
    durationMs*: int64
    timeToFirstTokenMs*: int64
    timeToFirstToolMs*: int64
    timeToFirstUsefulResultMs*: int64
    modelDurationMs*: int64
    toolDurationMs*: int64
    approvalWaitMs*: int64
    modelRounds*: int
    toolCalls*: int
    cacheHitTokens*: int

  AgentEvent* = object
    case kind*: AgentEventKind
    of aekRunStart: discard
    of aekTurnStart:
      turnIndex*: int
      modelId*: string
    of aekStream:
      streamEvent*: StreamEvent
    of aekMessage:
      observedMessage*: AgentMessage
      observedEntryId*: string
    of aekToolStart:
      toolCallId*: string
      toolName*: string
      toolArgs*: JsonNode
    of aekToolUpdate:
      updateToolCallId*: string
      updateToolName*: string
      updateToolArgs*: JsonNode
      partialOutput*: string
    of aekToolEnd:
      endToolCallId*: string
      endToolName*: string
      toolOutput*: ToolOutput
      toolDurationMs*: int64
    of aekCompactionStart, aekCompaction:
      tokensBefore*: int
      summaryText*: string
      firstKeptId*: string
      compactionReason*: string
      compactionError*: string
      compactionAborted*: bool
      estimatedTokensAfter*: int
      compactionUsage*: Usage
    of aekAssistantEnd, aekTurnEnd:
      assistantMessage*: AgentMessage
      assistantEntryId*: string
      turnToolResults*: seq[AgentMessage]
    of aekQueueUpdate:
      queuedSteering*, queuedFollowUps*: seq[string]
    of aekNotice:
      text*: string
    of aekRunEnd:
      finalMessage*: AgentMessage
      totalTurns*: int
      runMessages*: seq[AgentMessage]
      metrics*: RunMetrics

  AgentEventCallback* = proc(ev: AgentEvent) {.closure.}

proc detectPromptImageMime*(path: string): string =
  case splitFile(path).ext.toLowerAscii()
  of ".png": "image/png"
  of ".jpg", ".jpeg": "image/jpeg"
  of ".gif": "image/gif"
  of ".webp": "image/webp"
  else: ""

proc goalKickoffPrompt*(goalText: string): string =
  "Work toward this goal. Treat the goal as the completion contract, verify your work, " &
  "and continue until it is satisfied.\n\n<goal>\n" & goalText.strip() & "\n</goal>"
