# Git worktree isolation for sub-agents.

import std/[os, strtabs, strutils]
import ./[tools]

type
  WorktreeInfo* = object
    ok*: bool
    path*: string
    branch*: string
    baseCommit*: string
    error*: string

  WorktreeSummary* = object
    changed*: bool
    commits*: seq[string]
    diffStat*: string
    removed*: bool
    error*: string

proc currentEnv(): StringTableRef =
  result = newStringTable(when defined(windows): modeCaseInsensitive else: modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value

proc sanitizeSegment(value: string): string =
  for ch in value:
    if ch in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}:
      result.add(ch)
    else:
      result.add('-')
  if result.len == 0:
    result = "x"

proc runGit(cwd: string, args: openArray[string]): tuple[output: string, code: int] =
  let res = runProcessCapture("git", args, cwd, currentEnv(), 30, nil)
  (res.output, res.exitCode)

proc worktreeRootDir*(agentDir: string): string =
  ## Keep worktrees outside `agentDir` so sandboxed subagents (which forbid
  ## workspaces nested inside `agentDir`) can run in isolated worktrees.
  let base = getTempDir() / "niya-worktrees"
  if agentDir.len > 0:
    let tag = sanitizeSegment(extractFilename(agentDir.strip(leading = false, chars = {'/', '\\'})))
    return base / tag
  base

proc createWorktree*(repoCwd, agentDir, sessionId, jobId: string): WorktreeInfo =
  ## Create a worktree outside `agentDir` on branch niya/<session>/<job>.
  if findExe("git").len == 0:
    return WorktreeInfo(ok: false, error: "git is not available")
  let inside = runGit(repoCwd, @["rev-parse", "--is-inside-work-tree"])
  if inside.code != 0 or inside.output.strip() != "true":
    return WorktreeInfo(ok: false, error: "isolation worktree requires a Git worktree")
  let base = runGit(repoCwd, @["rev-parse", "HEAD"])
  if base.code != 0:
    return WorktreeInfo(ok: false, error: "cannot resolve the current commit")
  let sessionPart = sanitizeSegment(sessionId)
  let baseJobPart = sanitizeSegment(jobId)
  let wtRoot = worktreeRootDir(agentDir)
  var jobPart = baseJobPart
  var path = wtRoot / sessionPart / jobPart
  var branch = "niya/" & sessionPart & "/" & jobPart
  var suffix = 2
  while dirExists(path) or fileExists(path) or
      runGit(repoCwd, @["show-ref", "--verify", "--quiet", "refs/heads/" & branch]).code == 0:
    jobPart = baseJobPart & "-" & $suffix
    path = wtRoot / sessionPart / jobPart
    branch = "niya/" & sessionPart & "/" & jobPart
    inc suffix
  createDir(parentDir(path))
  let added = runGit(repoCwd, @["worktree", "add", "-b", branch, path, base.output.strip()])
  if added.code != 0:
    return WorktreeInfo(ok: false, error: added.output.strip())
  WorktreeInfo(ok: true, path: path, branch: branch, baseCommit: base.output.strip())

proc summarizeWorktree*(path, baseCommit: string): WorktreeSummary =
  if path.len == 0 or not dirExists(path):
    return WorktreeSummary(error: "worktree is missing")
  let status = runGit(path, @["status", "--porcelain"])
  if status.code != 0:
    return WorktreeSummary(error: status.output.strip())
  result.changed = status.output.strip().len > 0
  if baseCommit.len > 0:
    let commits = runGit(path, @["log", "--oneline", baseCommit & "..HEAD"])
    if commits.code == 0:
      for line in commits.output.splitLines():
        if line.strip().len > 0:
          result.commits.add(line.strip())
    let diff = runGit(path, @["diff", "--stat", baseCommit])
    if diff.code == 0:
      result.diffStat = diff.output.strip()
  if result.commits.len > 0:
    result.changed = true

proc removeWorktree*(repoCwd, path, branch: string): bool =
  let removedWt = runGit(repoCwd, @["worktree", "remove", "--force", path])
  var branchOk = true
  if branch.len > 0:
    let delBranch = runGit(repoCwd, @["branch", "-D", branch])
    branchOk = delBranch.code == 0 or
      runGit(repoCwd, @["show-ref", "--verify", "--quiet", "refs/heads/" & branch]).code != 0
  (removedWt.code == 0 or not dirExists(path)) and branchOk

proc finalizeWorktree*(repoCwd: string, info: WorktreeInfo,
                       keepIfChanged = true): WorktreeSummary =
  ## Keep a changed worktree for review when `keepIfChanged` is true; remove otherwise.
  if not info.ok or info.path.len == 0:
    return WorktreeSummary(error: info.error)
  result = summarizeWorktree(info.path, info.baseCommit)
  if result.error.len > 0:
    return
  if not result.changed or not keepIfChanged:
    result.removed = removeWorktree(repoCwd, info.path, info.branch)
    if not result.removed:
      result.error = "failed to remove worktree " & info.path
