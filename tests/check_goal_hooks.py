"""Exercise goal mode and shell hooks through the real CLI.

Usage:
    python3 tests/check_goal_hooks.py ./niya
"""

import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading


class State:
    def __init__(self):
        self.mode = "goal"
        self.main_calls = 0
        self.verifier_calls = 0
        self.requests = []
        self.errors = []

    def reset(self, mode):
        self.mode = mode
        self.main_calls = 0
        self.verifier_calls = 0
        self.requests.clear()
        self.errors.clear()


STATE = State()


class Server(http.server.ThreadingHTTPServer):
    pass


class Provider(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def stream(self, content, reason="stop"):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        payload = {"choices": [{"delta": {"content": content}, "finish_reason": reason}]}
        self.wfile.write(("data: " + json.dumps(payload) + "\n\ndata: [DONE]\n\n").encode())
        self.wfile.flush()

    def tool_call(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        call = {"index": 0, "id": "call_hook", "type": "function",
                "function": {"name": "read", "arguments": json.dumps({"path": "note.txt"})}}
        payload = {"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}]}
        self.wfile.write(("data: " + json.dumps(payload) + "\n\ndata: [DONE]\n\n").encode())
        self.wfile.flush()

    def do_POST(self):
        try:
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            STATE.requests.append(body)
            messages = body.get("messages", [])
            system = " ".join(m.get("content", "") for m in messages if m.get("role") == "system")
            tool_results = [m.get("content", "") for m in messages if m.get("role") == "tool"]
            if "strict completion verifier" in system:
                STATE.verifier_calls += 1
                satisfied = STATE.verifier_calls >= 2
                payload = {"satisfied": satisfied, "confidence": 0.9,
                           "feedback": "" if satisfied else "the tests have not run yet"}
                self.stream(json.dumps(payload))
                return
            STATE.main_calls += 1
            if STATE.mode in ("hook", "after", "secret"):
                if not tool_results:
                    self.tool_call()
                else:
                    self.stream("tool result: " + tool_results[-1])
            elif STATE.mode == "stop":
                self.stream("claimed done" if STATE.main_calls == 1 else "fixed after hook")
            else:
                self.stream("claimed done" if STATE.main_calls == 1 else "fixed after check")
        except Exception as error:
            STATE.errors.append(repr(error))
            raise


def write_settings(agent, hooks=None):
    path = agent / "settings.json"
    path.write_text(json.dumps({"hooks": hooks or {}}), encoding="utf-8")


def main():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix="niya-goal-hooks-") as tmp, \
            Server(("127.0.0.1", 0), Provider) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        root = Path(tmp)
        workspace = root / "workspace"
        workspace.mkdir()
        (workspace / "note.txt").write_text("note-content\n", encoding="utf-8")
        agent = root / "agent"
        agent.mkdir()
        (agent / "models.json").write_text(json.dumps({"providers": {"local": {
            "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
            "api": "openai-completions",
            "models": [{"id": "goal", "maxTokens": 4096}],
        }}}), encoding="utf-8")
        env = {key: value for key, value in os.environ.items()
               if key.upper() not in {"HTTPS_PROXY", "HTTP_PROXY"}}
        common = [binary, "-p", "--no-session", "--no-mcp", "--agent-dir", str(agent),
                  "--model", "local/goal", "--api-key", "test-key"]

        def run(extra, prompt=None):
            args = common + extra
            if prompt:
                args.append(prompt)
            result = subprocess.run(args, cwd=workspace, env=env, capture_output=True,
                                    text=True, encoding="utf-8", timeout=60)
            assert result.returncode == 0, (result.stdout, result.stderr, STATE.errors)
            return result.stdout

        STATE.reset("goal")
        write_settings(agent)
        out = run(["--goal", "make the tests pass"])
        assert "fixed after check" in out, out
        assert STATE.main_calls == 2, STATE.main_calls
        assert STATE.verifier_calls == 2, STATE.verifier_calls

        STATE.reset("hook")
        write_settings(agent, {"before_tool": [{
            "matcher": "read", "command": "echo '{\"deny\":\"no reads\"}'"}]})
        out = run(["--tools", "read"], "hook")
        assert "Blocked by before_tool hook" in out and "no reads" in out, out
        assert "note-content" not in out, out

        STATE.reset("after")
        write_settings(agent, {"after_tool": [{
            "matcher": "read", "command": "echo '{\"action\":\"append\",\"content\":\"[hook-ok]\"}'"}]})
        out = run(["--tools", "read"], "after")
        assert "[hook-ok]" in out, out

        STATE.reset("secret")
        write_settings(agent)
        (workspace / "note.txt").write_text(
            "token=ghp_abcdefghijklmnopqrstuvwxyz\n", encoding="utf-8")
        out = run(["--tools", "read"], "secret")
        assert "ghp_" not in out, out
        assert "[REDACTED:github-token]" in out, out

        STATE.reset("stop")
        write_settings(agent, {"stop": [{
            "command": "test -f .hook-done || { touch .hook-done; echo 'tests fail' >&2; exit 2; }"}]})
        out = run([], "stop")
        assert "fixed after hook" in out, out
        assert STATE.main_calls == 2, STATE.main_calls

        assert not STATE.errors, STATE.errors
        print("Goal mode and hooks checks OK")


if __name__ == "__main__":
    main()
