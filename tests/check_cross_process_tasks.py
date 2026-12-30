"""End-to-end checks for persistent cross-process background shell tasks.

Usage:
    python3 tests/check_cross_process_tasks.py ./niya
"""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def rpc_run(binary, workspace, agent_dir, commands, timeout=20):
    payload = "\n".join(json.dumps(command) for command in commands) + "\n"
    completed = subprocess.run(
        [str(binary), "--mode", "rpc", "--no-mcp", "--agent-dir", str(agent_dir),
         "--model", "local-test/cli"],
        cwd=str(workspace),
        input=payload,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=timeout,
    )
    if completed.returncode != 0:
        raise AssertionError("RPC exited %d:\n%s\n%s" % (
            completed.returncode, completed.stdout, completed.stderr))
    records = []
    for line in completed.stdout.splitlines():
        line = line.strip()
        if line:
            records.append(json.loads(line))
    return records


def response_for(records, request_id):
    for record in records:
        if record.get("type") == "response" and record.get("id") == request_id:
            return record
    raise AssertionError("missing RPC response %s in %r" % (request_id, records))


def wait_for_task(binary, workspace, agent_dir, task_id, predicate, timeout=10):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        records = rpc_run(binary, workspace, agent_dir, [
            {"id": "list", "type": "list_tasks"},
            {"id": "log", "type": "task_log", "taskId": task_id},
        ])
        listed = response_for(records, "list")
        logged = response_for(records, "log")
        if listed.get("success") and logged.get("success"):
            tasks = listed["data"]["tasks"]
            task = next((item for item in tasks if item["id"] == task_id), None)
            last = (task, logged["data"])
            if task is not None and predicate(task, logged["data"]):
                return task, logged["data"]
        time.sleep(0.1)
    raise AssertionError("timed out waiting for task %d; last=%r" % (task_id, last))


def main():
    if len(sys.argv) < 2:
        print("usage: check_cross_process_tasks.py <niya-binary>", file=sys.stderr)
        return 2
    binary = Path(sys.argv[1]).resolve()
    if not binary.exists():
        print("niya binary not found: " + str(binary), file=sys.stderr)
        return 2
    with tempfile.TemporaryDirectory(prefix="niya-xproc-tasks-") as tmp:
        root = Path(tmp)
        workspace = root / "workspace"
        workspace.mkdir()
        agent_dir = root / "agent"
        agent_dir.mkdir()
        (agent_dir / "models.json").write_text(json.dumps({"providers": {
            "local-test": {
                "api": "openai-completions",
                "apiKey": "test",
                "baseUrl": "http://127.0.0.1:9/v1",
                "models": [{"id": "cli"}],
            }
        }}), encoding="utf-8")

        # Process A starts a task, switches session (task stays visible), then exits.
        # Bound the fixtures even if a leaked pipe handle prevents RPC from returning.
        command = ("printf 'XPROC_START\\n'; i=0; "
                   "while [ ! -f release-xproc ] && [ \"$i\" -lt 400 ]; do i=$((i+1)); sleep 0.05; done; "
                   "printf 'XPROC_DONE\\n'; exit 3")
        records = rpc_run(binary, workspace, agent_dir, [
            {"id": "run", "type": "run_task", "command": command},
            {"id": "new", "type": "new_session"},
            {"id": "list", "type": "list_tasks"},
        ])
        run_reply = response_for(records, "run")
        assert run_reply["success"], run_reply
        task_id = run_reply["data"]["id"]
        assert task_id > 0, run_reply
        new_reply = response_for(records, "new")
        assert new_reply["success"], new_reply
        list_reply = response_for(records, "list")
        assert list_reply["success"], list_reply
        assert any(task["id"] == task_id for task in list_reply["data"]["tasks"]), list_reply

        # Process B takes over: sees the detached task and its live log.
        task, log = wait_for_task(
            binary, workspace, agent_dir, task_id,
            lambda task, log: task["state"] == "running" and "XPROC_START" in log["text"])
        assert task["command"].startswith("printf 'XPROC_START"), task
        assert task["logPath"], task

        # Releasing the task finishes it with its exit code and final log.
        (workspace / "release-xproc").write_text("go", encoding="utf-8")
        task, log = wait_for_task(
            binary, workspace, agent_dir, task_id,
            lambda task, log: task["state"] == "exited" and "XPROC_DONE" in log["text"])
        assert task["exitCode"] == 3, task

        # Cross-process stop: start a long task in A, stop it from B.
        long_command = "printf 'XPROC_SLEEP\\n'; i=0; while [ $i -lt 150 ]; do sleep 0.2; i=$((i+1)); done"
        records = rpc_run(binary, workspace, agent_dir, [
            {"id": "run2", "type": "run_task", "command": long_command},
        ])
        run2 = response_for(records, "run2")
        assert run2["success"], run2
        long_id = run2["data"]["id"]
        wait_for_task(
            binary, workspace, agent_dir, long_id,
            lambda task, log: task["state"] == "running" and "XPROC_SLEEP" in log["text"])
        records = rpc_run(binary, workspace, agent_dir, [
            {"id": "stop", "type": "stop_task", "taskId": long_id},
        ])
        stop_reply = response_for(records, "stop")
        assert stop_reply["success"], stop_reply
        task, _ = wait_for_task(
            binary, workspace, agent_dir, long_id,
            lambda task, _log: task["state"] in {"cancelled", "exited", "failed"})
        assert task["state"] == "cancelled", task

        # A stale supervisor record must not occupy a permanent running slot.
        meta_path = Path(task["logPath"]).with_suffix(".json")
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        meta.update(state="running", supervisorPid=2147483647)
        meta_path.write_text(json.dumps(meta), encoding="utf-8")
        records = rpc_run(binary, workspace, agent_dir, [{"id": "lost", "type": "list_tasks"}])
        tasks = response_for(records, "lost")["data"]["tasks"]
        assert next(t for t in tasks if t["id"] == long_id)["state"] == "failed", tasks

        # The store is keyed by workspace, so another workspace cannot see these tasks.
        other_workspace = root / "other-workspace"
        other_workspace.mkdir()
        records = rpc_run(binary, other_workspace, agent_dir, [
            {"id": "list", "type": "list_tasks"},
        ])
        other_list = response_for(records, "list")
        assert other_list["success"] and other_list["data"]["tasks"] == [], other_list

    print("Cross-process background shell task checks OK")


if __name__ == "__main__":
    raise SystemExit(main())
