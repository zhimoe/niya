"""End-to-end checks for profiles, structured reports, background delivery, and worktrees.

Usage:
    python3 tests/check_subagent_advanced.py ./niya
"""

import http.server
import json
import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time


def call(name, arguments, index=0):
    return {"index": index, "id": f"call_{index}", "type": "function",
            "function": {"name": name, "arguments": json.dumps(arguments)}}


def spawn(task, index=0, **extra):
    arguments = {"task": task, "agent": "general"}
    arguments.update(extra)
    return call("spawn_agent", arguments, index)


class Server(http.server.ThreadingHTTPServer):
    def __init__(self, address, handler):
        super().__init__(address, handler)
        self.bg_release = threading.Event()
        self.bg_done = threading.Event()
        self.errors = []


def unwrap_untrusted(text):
    prefix = '<untrusted-data source="tool:wait_agent">\n'
    suffix = '\n</untrusted-data>'
    if text.startswith(prefix) and text.endswith(suffix):
        return text[len(prefix):-len(suffix)]
    return text


def task_body(prompt):
    # Fork-context workers preserve the parent system prompt prefix and place
    # the first task inside <subagent_task> instead of passing it verbatim.
    marker = "<subagent_task>\n"
    if marker in prompt:
        return prompt.split(marker, 1)[1].split("\n</subagent_task>", 1)[0]
    return prompt


class Provider(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "NiyaAdvancedFixture"

    def log_message(self, *_):
        pass

    def send_stream(self, delta, reason, usage=None):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        payload = {"choices": [{"delta": delta, "finish_reason": reason}]}
        if usage:
            payload["usage"] = usage
        self.wfile.write(("data: " + json.dumps(payload) + "\n\ndata: [DONE]\n\n").encode())
        self.wfile.flush()

    def do_POST(self):
        try:
            self.handle_request()
        except Exception as error:
            self.server.errors.append(repr(error))
            raise

    def handle_request(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = request["messages"]
        tools = {t["function"]["name"] for t in request.get("tools", [])}
        users = [m["content"] for m in messages if m["role"] == "user"]
        results = [m["content"] for m in messages if m["role"] == "tool"]
        prompt = users[-1] if users else ""
        if "spawn_agent" in tools:
            self.handle_parent(prompt, users, results)
        else:
            self.handle_child(prompt, users, results, tools)

    def handle_child(self, prompt, users, results, tools):
        prompt = task_body(prompt)
        if prompt.startswith("write-task"):
            assert "write" in tools, tools
            if not results:
                self.send_stream({"tool_calls": [
                    call("write", {"path": "child.txt", "content": "child wrote\n"})]}, "tool_calls")
            else:
                self.send_stream({"content": '{"findings":["child wrote"]}'}, "stop")
            return
        if prompt.startswith("worktree-task"):
            assert "write" in tools, tools
            if not results:
                self.send_stream({"tool_calls": [
                    call("read", {"path": "base.txt"})]}, "tool_calls")
            elif len(results) == 1:
                self.send_stream({"tool_calls": [
                    call("edit", {"path": "base.txt", "edits": [
                        {"oldText": "base", "newText": "worktree edit"}]})]}, "tool_calls")
            elif len(results) == 2:
                self.send_stream({"tool_calls": [
                    call("write", {"path": "worktree.txt", "content": "worktree wrote\n"})]}, "tool_calls")
            else:
                self.send_stream({"content": "worktree done"}, "stop")
            return
        if prompt.startswith("background-task"):
            assert any("background-fork" in message for message in users), users
            self.server.bg_release.wait(8)
            self.send_stream({"content": "background done"}, "stop")
            self.server.bg_done.set()
            return
        self.send_stream({"content": "unknown child task"}, "stop")

    def handle_parent(self, prompt, users, results):
        if prompt == "advanced-write":
            if not results:
                schema = {"type": "object", "required": ["findings"],
                          "properties": {"findings": {"type": "array", "items": {"type": "string"}}}}
                self.send_stream({"tool_calls": [spawn("write-task", output_schema=schema)]}, "tool_calls")
            elif len(results) == 1:
                self.send_stream({"tool_calls": [call("wait_agent", {"ids": ["agent-1"]})]}, "tool_calls")
            else:
                assert results[-1].startswith('<untrusted-data source="tool:wait_agent">'), results[-1]
                job = json.loads(unwrap_untrusted(results[-1]))["agents"][0]
                assert job["status"] == "completed", job
                assert job["profile"] == "general", job
                assert job["structured"]["findings"] == ["child wrote"], job
                self.send_stream({"content": "advanced verified"}, "stop")
            return
        if prompt == "worktree":
            if not results:
                self.send_stream({"tool_calls": [
                    spawn("worktree-task", isolation="worktree")]}, "tool_calls")
            elif len(results) == 1:
                self.send_stream({"tool_calls": [call("wait_agent", {"ids": ["agent-1"]})]}, "tool_calls")
            else:
                assert results[-1].startswith('<untrusted-data source="tool:wait_agent">'), results[-1]
                job = json.loads(unwrap_untrusted(results[-1]))["agents"][0]
                assert job["status"] == "completed", job
                assert job["worktree"]["branch"].startswith("niya/"), job
                assert job["worktree"]["changed"], job
                worktree = Path(job["worktree"]["path"])
                assert (worktree / "worktree.txt").read_text() == "worktree wrote\n", job
                assert (worktree / "base.txt").read_text() == "worktree edit\n", job
                self.send_stream({"content": "worktree verified"}, "stop")
            return
        if prompt == "background-fork":
            if not results:
                self.send_stream({"tool_calls": [
                    spawn("background-task", background=True, context="fork")]}, "tool_calls")
            else:
                self.send_stream({"content": "background started"}, "stop")
            return
        if prompt == "followup":
            assert any("[subagent report" in message for message in users), users
            self.send_stream({"content": "background verified"}, "stop")
            return
        self.send_stream({"content": "unknown parent task"}, "stop")


def run_cli(binary, command, prompt, workspace, env):
    result = subprocess.run(command + ["--mode", "json", prompt], cwd=workspace, env=env,
                            capture_output=True, text=True, encoding="utf-8", timeout=40)
    assert result.returncode == 0, (result.stdout, result.stderr)
    return result.stdout


def read_rpc_lines(stream, lines):
    for line in stream:
        lines.put(line)
    lines.put(None)


def rpc_read_until(lines, marker, timeout=20):
    output = []
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        try:
            line = lines.get(timeout=remaining)
        except queue.Empty:
            break
        if line is None:
            break
        output.append(line)
        if json.loads(line).get("type") == marker:
            return "".join(output)
    raise AssertionError(f"Timed out waiting for {marker}: {''.join(output[-3000:])}")


def main():
    binary = sys.argv[1]
    with tempfile.TemporaryDirectory(prefix="niya-subagent-advanced-") as tmp, \
            Server(("127.0.0.1", 0), Provider) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        root = Path(tmp)
        workspace = root / "workspace"
        workspace.mkdir()
        agent = root / "agent"
        agent.mkdir()
        (agent / "models.json").write_text(json.dumps({"providers": {"local-test": {
            "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
            "api": "openai-completions",
            "models": [{"id": "advanced", "maxTokens": 8192,
                        "samplingParams": {"temperature": 0.2}}],
        }}}), encoding="utf-8")

        git = shutil.which("git")
        if git:
            subprocess.run([git, "init", "-q"], cwd=workspace, check=True)
            (workspace / "base.txt").write_text("base\n")
            subprocess.run([git, "add", "."], cwd=workspace, check=True)
            subprocess.run([git, "-c", "user.name=Niya Test", "-c", "user.email=niya@example.invalid",
                            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=" + os.devnull,
                            "commit", "-qm", "base"], cwd=workspace, check=True)

        env = {key: value for key, value in os.environ.items()
               if key.upper() not in {"HTTPS_PROXY", "HTTP_PROXY"}}
        command = [binary, "--no-mcp", "--agent-dir", str(agent),
                   "--model", "local-test/advanced", "--api-key", "test-key",
                   "--subagents", "--tools",
                   "read,write,edit,grep,find,ls,spawn_agent,list_agents,wait_agent,cancel_agent"]

        out = run_cli(binary, command, "advanced-write", workspace, env)
        assert "advanced verified" in out, out
        assert (workspace / "child.txt").read_text() == "child wrote\n"
        child_sessions = [path for path in agent.rglob("*.jsonl") if "sessions" in path.parts]
        assert child_sessions, list(agent.rglob("*.jsonl"))
        headers = [json.loads(path.read_text().splitlines()[0]) for path in child_sessions]
        assert any(header.get("parentSession") for header in headers), headers

        if git:
            out = run_cli(binary, command, "worktree", workspace, env)
            assert "worktree verified" in out, out
            assert (workspace / "base.txt").read_text() == "base\n"

        rpc_command = command + ["--mode", "rpc"]
        process = subprocess.Popen(rpc_command, cwd=workspace, env=env, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True, encoding="utf-8")
        lines = queue.Queue()
        reader = threading.Thread(target=read_rpc_lines, args=(process.stdout, lines), daemon=True)
        reader.start()
        try:
            process.stdin.write(json.dumps({"id": "bg", "type": "prompt",
                                            "message": "background-fork"}) + "\n")
            process.stdin.flush()
            first = rpc_read_until(lines, "agent_end")
            assert "background started" in first, first
            server.bg_release.set()
            assert server.bg_done.wait(8), "background child did not finish"
            time.sleep(0.3)
            process.stdin.write(json.dumps({"id": "follow", "type": "prompt",
                                            "message": "followup"}) + "\n")
            process.stdin.flush()
            second = rpc_read_until(lines, "agent_end")
            assert "background verified" in second, second
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            reader.join(timeout=5)

        assert not server.errors, server.errors
        print("advanced subagent checks OK")


if __name__ == "__main__":
    main()
