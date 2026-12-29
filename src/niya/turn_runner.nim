# Background turn execution runner: decouples TUI, RPC, and ACP event loops from
# blocking provider I/O and tool execution without monkey-patching provider.onIdleTick.

import std/[atomics, deques, locks, os]
import ./[types, provider, agent]

type
  TurnInteractionKind* = enum
    tikAskQuestion
    tikPermission

  TurnInteraction* = ref object
    kind*: TurnInteractionKind
    questions*: seq[AskQuestionItem]
    answers*: seq[AskQuestionAnswer]
    action*: PermissionAction
    target*, reason*: string
    decision*: PermissionDecision
    done: Atomic[bool]

  TurnRunner* = ref object
    rt: AgentRuntime
    prompt: string
    explicitFiles: seq[string]
    extraImages: seq[ContentBlock]
    literalPrompt: bool
    abort*: AbortFlag
    eventsLock: Lock
    events: Deque[AgentEvent]
    interactionLock: Lock
    interactions: Deque[TurnInteraction]
    finished: Atomic[bool]
    closed: bool
    errorMsg: string
    finalReply: AgentMessage
    origAsk: AskQuestionCallback
    origSecPrompt: PermissionPromptCallback
    bridgeAsk: bool
    bridgePermission: bool
    thread: Thread[TurnRunner]

proc pushEvent(runner: TurnRunner, ev: AgentEvent) =
  acquire(runner.eventsLock)
  runner.events.addLast(ev)
  release(runner.eventsLock)

proc requestAsk(runner: TurnRunner, questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
  let req = TurnInteraction(kind: tikAskQuestion, questions: questions)
  req.done.store(false, moRelaxed)
  acquire(runner.interactionLock)
  runner.interactions.addLast(req)
  release(runner.interactionLock)
  while not req.done.load(moAcquire):
    if runner.abort.aborted:
      acquire(runner.interactionLock)
      runner.interactions.clear()
      release(runner.interactionLock)
      return @[]
    sleep(10)
  acquire(runner.interactionLock)
  result = req.answers
  release(runner.interactionLock)

proc requestPermission(runner: TurnRunner, action: PermissionAction,
                       target, reason: string): PermissionDecision =
  let req = TurnInteraction(
    kind: tikPermission,
    action: action,
    target: target,
    reason: reason,
    decision: pdDeny
  )
  req.done.store(false, moRelaxed)
  acquire(runner.interactionLock)
  runner.interactions.addLast(req)
  release(runner.interactionLock)
  while not req.done.load(moAcquire):
    if runner.abort.aborted:
      acquire(runner.interactionLock)
      runner.interactions.clear()
      release(runner.interactionLock)
      return pdDeny
    sleep(10)
  acquire(runner.interactionLock)
  result = req.decision
  release(runner.interactionLock)

proc turnWorkerProc(runner: TurnRunner) {.thread, gcsafe.} =
  try:
    {.cast(gcsafe).}:
      runner.finalReply = runner.rt.runPrompt(
        runner.prompt,
        explicitFiles = runner.explicitFiles,
        onEvent = proc(ev: AgentEvent) =
          runner.pushEvent(ev),
        abort = runner.abort,
        extraImages = runner.extraImages,
        literalPrompt = runner.literalPrompt
      )
  except CatchableError as e:
    runner.errorMsg = e.msg
  finally:
    {.cast(gcsafe).}: cleanupThreadAsyncDispatcher()
    runner.finished.store(true, moRelease)

proc startTurn*(
  rt: AgentRuntime,
  prompt: string,
  explicitFiles: openArray[string] = [],
  extraImages: openArray[ContentBlock] = [],
  literalPrompt = false,
  abort: AbortFlag = nil,
  bridgeAsk = false,
  bridgePermission = false
): TurnRunner =
  ## Run one agent prompt on a dedicated worker thread while streaming events
  ## and interactive dialog requests back to the caller's event loop.
  let runAbort = if abort.isNil: newAbortFlag() else: abort
  result = TurnRunner(
    rt: rt,
    prompt: prompt,
    explicitFiles: @explicitFiles,
    extraImages: @extraImages,
    literalPrompt: literalPrompt,
    abort: runAbort,
    events: initDeque[AgentEvent](),
    origAsk: rt.askQuestion,
    origSecPrompt: (if not rt.security.isNil: rt.security.prompt else: nil),
    bridgeAsk: bridgeAsk,
    bridgePermission: bridgePermission and not rt.security.isNil
  )
  result.finished.store(false, moRelaxed)
  initLock(result.eventsLock)
  initLock(result.interactionLock)
  rt.refreshStatusSnapshot()

  let runner = result
  if runner.bridgeAsk:
    rt.askQuestion = proc(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
      runner.requestAsk(questions)
  if runner.bridgePermission:
    rt.security.prompt = proc(action: PermissionAction, target, reason: string): PermissionDecision =
      runner.requestPermission(action, target, reason)

  try:
    createThread(result.thread, turnWorkerProc, result)
  except:
    if runner.bridgeAsk: rt.askQuestion = runner.origAsk
    if runner.bridgePermission: rt.security.prompt = runner.origSecPrompt
    deinitLock(runner.eventsLock)
    deinitLock(runner.interactionLock)
    raise

proc drainEvents*(runner: TurnRunner): seq[AgentEvent] =
  acquire(runner.eventsLock)
  while runner.events.len > 0:
    result.add(runner.events.popFirst())
  release(runner.eventsLock)

proc takeInteraction*(runner: TurnRunner): TurnInteraction =
  acquire(runner.interactionLock)
  if runner.interactions.len > 0:
    result = runner.interactions.popFirst()
  release(runner.interactionLock)

proc replyAsk*(runner: TurnRunner, req: TurnInteraction, answers: seq[AskQuestionAnswer]) =
  if not req.isNil:
    acquire(runner.interactionLock)
    req.answers = answers
    req.done.store(true, moRelease)
    release(runner.interactionLock)

proc replyPermission*(runner: TurnRunner, req: TurnInteraction, decision: PermissionDecision) =
  if not req.isNil:
    acquire(runner.interactionLock)
    req.decision = decision
    req.done.store(true, moRelease)
    release(runner.interactionLock)

proc isFinished*(runner: TurnRunner): bool {.inline.} =
  runner.finished.load(moAcquire)

proc waitAndClose*(runner: TurnRunner): tuple[reply: AgentMessage, error: string] =
  if runner.isNil or runner.closed:
    return
  runner.closed = true
  joinThread(runner.thread)
  reset(runner.thread)
  if runner.bridgeAsk and not runner.rt.isNil:
    runner.rt.askQuestion = runner.origAsk
  if runner.bridgePermission and not runner.rt.isNil and not runner.rt.security.isNil:
    runner.rt.security.prompt = runner.origSecPrompt
  result = (runner.finalReply, runner.errorMsg)
  runner.interactions.clear()
  runner.events.clear()
  runner.origAsk = nil
  runner.origSecPrompt = nil
  runner.rt = nil
  deinitLock(runner.eventsLock)
  deinitLock(runner.interactionLock)
