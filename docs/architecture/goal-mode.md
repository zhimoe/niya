# Goal Mode 与 Verifier

Goal Mode 把一个“完成条件”绑定到会话，并在每轮结束时用独立 verifier 判断是否真的完成。它不依赖 agent 自述，适合测试修复、迁移、长任务和需要证据的交付。

## 状态

目标状态保存在 session 旁的 sidecar，不修改 Pi v3 JSONL：

```text
<session>.jsonl.goal
```

内存 session（`--no-session`）只保存在内存中。sidecar 结构：

```json
{
  "version": 1,
  "goal": "把所有 CLI 测试迁移到新的 runner，并保证 nimble test 通过",
  "status": "armed",
  "createdAt": 1796100000000,
  "updatedAt": 1796100000000,
  "startEntryId": "entry-id",
  "verifierModel": "",
  "checks": [
    {
      "at": 1796100000000,
      "satisfied": false,
      "feedback": "三个旧测试还没有迁移",
      "confidence": 0.9,
      "usage": {"input": 1200, "output": 120, "totalTokens": 1320}
    }
  ]
}
```

状态：

- `armed`：目标有效，每轮结束检查。
- `satisfied`：verifier 判定完成，目标退役。
- `cancelled`：用户取消。
- `paused`：显式暂停；执行 `/goal resume` 后恢复检查。

检查记录最多保留 50 条。

## 多端参数

RPC `set_goal`、ACP `_niya/goal` 的 set 操作和 HTTP `POST /v1/sessions/{id}/goal` 使用相同字段。可传 `{"goal":"修复测试","verifyCommand":"nimble test","maxCycles":4,"maxCostUsd":2.0}`。SDK 的 setGoal 使用同名可选参数。轮次范围 1–30，默认 8。费用上限为非负有限数，默认 0 表示不设上限。非法参数不会替换已有目标。验证命令使用运行时 bash 工具，受当前权限、工具可用性和进程沙箱控制。

## 生命周期

1. `/goal <text>` 或 `niya --goal <text>` 写入 goal 状态，`startEntryId` 指向当前 leaf。
2. 写入一条 kickoff 用户消息并运行一轮（TUI/CLI 自动开始；RPC/HTTP/SDK 返回后由客户端发送第一条 prompt）。
3. 每轮模型以 `stop` 结束且没有工具调用时，运行 verifier。
4. 不满足：把 verifier feedback 作为新的用户消息追加，继续同一 run，直到满足、达到检查上限、轮数上限、取消或错误。
5. 满足：标记 `satisfied`，发送 notice，结束 run。
6. 用户中断：保留 `armed`，不自动检查；下次用户 prompt 再继续。`/goal cancel` 标记 `cancelled`。

## Verifier

Verifier 是一个**无工具、单次调用**的模型请求：

- 系统提示要求只根据证据判断，不信任 agent 自述。
- 输入：
  - 原始 goal。
  - 从 `startEntryId` 到当前的会话证据：用户消息、工具调用、工具结果；裁剪到 32 KiB。
  - 当前 workspace 的 diff（Git 可用时，裁剪到 12 KiB）。
  - verifier 自己的反馈历史（最近 3 次）。
- 输出 JSON：

```json
{"satisfied": false, "confidence": 0.82, "feedback": "命令 xxx 仍然失败；先修复 ..."}
```

- 模型默认使用当前模型；可用 `goal.verifierModel` 指定更便宜的模型。解析失败或调用失败时：
  - 记录 notice 和 check 错误；
  - 目标保持 `armed`；
  - 本次 run 结束，不自动重试，避免循环；下一次用户 prompt 再检查。
- verifier 的 usage 计入 session total 和 receipt。
- verifier 请求经过与主循环相同的 redaction 和 taint。

## 证据来源

- session 中 goal 起点之后的消息。
- 工具调用参数和结果，尤其是 `bash` 的退出码、`write`/`edit` 的路径、测试输出。
- 可选 workspace diff（Git 仓库内）；Git 不可用时跳过，不阻塞。
- 不把 agent 最终回复当成完成证据，只作为上下文。

## 配置

```json
{
  "goal": {
    "enabled": true,
    "maxChecksPerRun": 4,
    "verifierModel": "",
    "evidenceBytes": 32768,
    "diffBytes": 12288
  }
}
```

- `maxChecksPerRun` 默认 4，最大 12。
- verifier 调用受 `maxTurnsPerRun` 和 abort 约束；检查本身不占用 agent 的工具轮数，但每次反馈继续会增加一轮。
- 关闭 `goal.enabled` 后现有 goal 保留但不再检查，`/goal` 提示禁用。

## 客户端接口

- TUI：`/goal <text>`、`/goal`、`/goal cancel`、`/goal pause`、`/goal resume`。
- RPC：`set_goal`、`get_goal`、`pause_goal`、`resume_goal`、`cancel_goal`。
- HTTP：`GET/POST /v1/sessions/{id}/goal`。生命周期操作使用 `POST .../goal/pause`、`.../resume` 或 `.../cancel`。
- SDK：`setGoal`、`goal`、`pauseGoal`、`resumeGoal`、`cancelGoal`。
- ACP：调用 `_niya/goal`，通过 `action` 选择 `get`、`set`（或 `arm`）、`pause`、`resume`、`cancel`。 [ACP 分派](../../src/niya/acp.nim)

## 安全

- goal 文本由用户输入，按用户消息处理。
- verifier 输入包含外部工具内容，必须 taint；verifier 输出只作为反馈，不能直接执行。
- verifier 不注册任何工具，不能读写文件或调用 MCP。
- verifier 不能扩大权限，不参与审批。
- goal sidecar 只保存在 session 所有者的目录，权限与 session 一致。

## 测试

[实现](../../src/niya/goal.nim) · [单元测试](../../tests/test_goal.nim) · [端到端验证](../../tests/check_goal_hooks.py)

- goal 写入/读取/取消/恢复；sidecar 不改变 Pi JSONL。
- 满足后退役，不继续。
- 不满足时带 feedback 继续，达到上限停止。
- verifier 输出无效、超时、取消、错误。
- 证据包含工具调用和测试结果，不包含未执行的成功声明。
- `--no-session` 不写 sidecar。
- TUI/RPC/HTTP/SDK 四个入口的 goal 状态一致。
- 续跑和 resume 后 goal 仍存在。
- verifier 请求经过 redaction/taint。

## 非目标

- 不自动合并 worktree 子 Agent 的修改。
- 不让 verifier 代替用户审批。
- 不把 goal 写成新的 Pi JSONL entry 类型。
- v1 不做 goal 共享、跨会话、跨进程调度。
