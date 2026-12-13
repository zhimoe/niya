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
    merged*: bool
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
  let status = runGit(path, @["status", "--porcelain", "--untracked-files=normal"])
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
  let existed = path.len > 0 and dirExists(path)
  let removedWt = if existed: runGit(repoCwd, @["worktree", "remove", "--force", path])
    else: (output: "", code: 0)
  if not existed or removedWt.code != 0:
    discard runGit(repoCwd, @["worktree", "prune"])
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

proc mergeWorktree*(repoCwd: string, info: WorktreeInfo,
                    beforeRemove: proc() {.closure.} = nil): WorktreeSummary =
  ## Merge a completed worktree branch into the parent repository.
  ## Both the parent checkout and the worktree must be clean first, the parent
  ## must be on a branch (not detached HEAD), and the worktree HEAD must still
  ## point to `info.branch`. The branch is merged with --no-ff so the
  ## integration remains visible in history.
  if not info.ok or info.path.len == 0:
    return WorktreeSummary(error: info.error)
  result = summarizeWorktree(info.path, info.baseCommit)
  if result.error.len > 0:
    return
  if not result.changed:
    result.error = "worktree has no changes to merge"
    return
  if dirExists(info.path):
    let worktreeStatus = runGit(info.path, @["status", "--porcelain", "--untracked-files=normal"])
    if worktreeStatus.code != 0:
      result.error = "cannot inspect worktree status: " & worktreeStatus.output.strip()
      return
    if worktreeStatus.output.strip().len > 0:
      result.error = "worktree has uncommitted changes; commit them before merging: " & info.path
      return
    let worktreeHead = runGit(info.path, @["symbolic-ref", "-q", "HEAD"])
    let expectedRef = "refs/heads/" & info.branch
    if worktreeHead.code != 0 or worktreeHead.output.strip() != expectedRef:
      result.error = "worktree HEAD is no longer on branch " & info.branch &
        "; check out and commit on that branch before merging"
      return
  if result.commits.len == 0:
    result.error = "worktree has no commits on " & info.branch & " to merge"
    return
  let parentHead = runGit(repoCwd, @["symbolic-ref", "-q", "HEAD"])
  if parentHead.code != 0:
    result.error = "parent repository is on a detached HEAD; check out a branch before merging"
    return
  let repoStatus = runGit(repoCwd, @["status", "--porcelain", "--untracked-files=normal"])
  if repoStatus.code != 0:
    result.error = "cannot inspect parent repository status: " & repoStatus.output.strip()
    return
  if repoStatus.output.strip().len > 0:
    result.error = "parent working tree has uncommitted changes; commit or stash them before merging"
    return
  let merged = runGit(repoCwd, @["merge", "--no-ff", "--no-edit", info.branch])
  if merged.code != 0:
    discard runGit(repoCwd, @["merge", "--abort"])
    result.error = "merge failed: " & merged.output.strip()
    return
  result.merged = true
  if not beforeRemove.isNil:
    beforeRemove()
  result.removed = removeWorktree(repoCwd, info.path, info.branch)
  if not result.removed:
    result.error = "merged, but failed to remove worktree " & info.path

proc discardWorktree*(repoCwd: string, info: WorktreeInfo,
                      beforeRemove: proc() {.closure.} = nil): WorktreeSummary =
  ## Remove a worktree and its branch without merging its changes.
  if not info.ok or info.path.len == 0:
    return WorktreeSummary(error: info.error)
  result = summarizeWorktree(info.path, info.baseCommit)
  if not beforeRemove.isNil:
    beforeRemove()
  result.removed = removeWorktree(repoCwd, info.path, info.branch)
  if result.removed:
    result.error = ""
  else:
    result.error = "failed to remove worktree " & info.path
