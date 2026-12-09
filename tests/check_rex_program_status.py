"""Run Niya in an isolated local Rex server and verify OSC 7501 events.

Usage: python3 tests/check_rex_program_status.py /path/to/niya /path/to/rex
"""

import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time


class Model(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def send_chunk(self, payload):
        self.wfile.write(f"{len(payload):x}\r\n".encode() + payload + b"\r\n")
        self.wfile.flush()

    def send_delta(self, delta, reason=None):
        choice = {"delta": delta, "finish_reason": reason}
        self.send_chunk(f"data: {json.dumps({'choices': [choice]})}\n\n".encode())

    def do_POST(self):
        messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
        prompt = next(msg["content"] for msg in reversed(messages) if msg["role"] == "user")
        if prompt == "model error":
            error = b'{"error":{"message":"private mock provider error"}}'
            self.send_response(401)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(error)))
            self.end_headers()
            self.wfile.write(error)
            return

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        if prompt == "interrupt me":
            self.send_delta({"content": "Partial response before cancellation\n\n"})
            self.server.release_interrupt.wait(timeout=15)
            self.close_connection = True
            return

        calls = {
            "allow write": ("write", {"path": "allowed.txt", "content": "allowed\n"}),
            "deny write": ("write", {"path": "denied.txt", "content": "denied\n"}),
            "ask question": ("ask_question", {"question": "Pick a private value",
                                               "options": ["First", "Second"], "allowOther": False}),
        }
        if prompt in calls and messages[-1]["role"] == "user":
            name, args = calls[prompt]
            self.send_delta({"tool_calls": [{"index": 0, "id": "call-1", "type": "function",
                "function": {"name": name, "arguments": json.dumps(args)}}]}, "tool_calls")
        else:
            self.send_delta({"content": "Status test complete"}, "stop")
        self.send_chunk(b"data: [DONE]\n\n")
        self.send_chunk(b"")


class Rex:
    def __init__(self, binary, endpoint, cwd):
        self.args = [str(binary), "--autostart=false", "--timeout=3s", "-S", endpoint]
        self.cwd = cwd
        self.changed = threading.Condition()
        self.events = {}

    def call(self, *args):
        result = subprocess.run([*self.args, *args], cwd=self.cwd, text=True, capture_output=True, timeout=8)
        assert result.returncode == 0, (args, result.stdout, result.stderr)
        return result.stdout

    def read_events(self, stream):
        for line in stream:
            envelope = json.loads(line)
            if envelope["type"] != "session_event":
                continue
            payload = envelope["payload"]
            event = payload.get("event", {}).get("payload", {})
            if event.get("name") != "program_status_changed":
                continue
            with self.changed:
                self.events.setdefault(payload["session_id"], []).append(event["payload"])
                self.changed.notify_all()

    def new(self, label, command, setting=""):
        created = json.loads(self.call("new", label, "--keep-open", "--shell=none", "--json",
            "--env", f"NIYA_PROGRAM_STATUS={setting}", "--env", "TMUX=", "--env", "STY=",
            "--env", "HERDR_ENV=", "--env", "NO_COLOR=1", "--cwd", str(self.cwd), "--", *command))
        return created["session_id"], created["initial_windows"][0]["block_ids"][0]

    def prompt(self, session, text):
        self.call("send", "-s", session, text)
        self.call("send-key", "-s", session, "enter")

    def program_status(self, block):
        return json.loads(self.call("block", "call", "-b", block, "program_status"))["records"]

    def wait_screen(self, session, marker):
        until = time.monotonic() + 8
        while time.monotonic() < until:
            screen = self.call("capture", "-s", session)
            if marker in screen:
                return
            time.sleep(0.05)
        raise AssertionError((marker, screen))


def exercise(rex, command, label, model_server):
    session, block = rex.new(label, command)
    received = 0

    def status(expected, kind=None, message=None):
        nonlocal received
        with rex.changed:
            assert rex.changed.wait_for(lambda: len(rex.events.get(session, [])) > received, timeout=8), (
                expected, rex.events.get(session), rex.call("capture", "-s", session))
            event = rex.events[session][received]
            received += 1
        assert event["reason"] == "report" and event["id"] == "", event
        record = event["record"]
        assert record["app"] == "niya" and record["state"] == expected, record
        assert record.get("kind") == kind and record.get("msg") == message, record

    status("idle")
    for prompt, kind, message, marker, answer in [
        ("allow write", "permission", "Waiting for tool approval", "Allow once", "1"),
        ("deny write", "permission", "Waiting for tool approval", "Allow once", "2"),
        ("ask question", "question", "Waiting for an answer", "Pick a private value", "1"),
    ]:
        rex.wait_screen(session, "Ask anything")
        rex.prompt(session, prompt)
        status("working")
        status("blocked", kind, message)
        rex.wait_screen(session, marker)
        rex.call("send-key", "-s", session, answer)
        status("working")
        status("done")
    assert (rex.cwd / "allowed.txt").read_text() == "allowed\n"
    assert not (rex.cwd / "denied.txt").exists()

    for prompt, outcome, message in [
        ("!!printf 'rex-local-%s\\n' command", "done", None),
        ("!false", "error", "Work failed"),
    ]:
        rex.wait_screen(session, "Ask anything")
        rex.prompt(session, prompt)
        status("working")
        status(outcome, message=message)

    rex.wait_screen(session, "Ask anything")
    rex.prompt(session, "/login report-test")
    status("blocked", "auth", "Waiting for a credential")
    rex.wait_screen(session, "Enter API key")
    rex.call("send-key", "-s", session, "enter")
    status("idle")

    rex.wait_screen(session, "Ask anything")
    model_server.release_interrupt = threading.Event()
    rex.prompt(session, "interrupt me")
    status("working")
    rex.wait_screen(session, "Partial response")
    rex.call("send-key", "-s", session, "esc" if label == "fullscreen" else "ctrl+c")
    status("idle")
    model_server.release_interrupt.set()

    rex.wait_screen(session, "Ask anything")
    rex.prompt(session, "model error")
    status("working")
    status("error", message="Work failed")
    rex.wait_screen(session, "Ask anything")
    rex.prompt(session, "/quit")
    rex.call("wait", block, "--for", "5s")
    assert [record["state"] for record in rex.program_status(block)] == ["error"]
    with rex.changed:
        assert len(rex.events[session]) == received, rex.events[session][received:]
    print(f"Rex {label}: approval, denial, question, shell, auth, cancellation, and failure passed")


def main(niya, rex_binary):
    with tempfile.TemporaryDirectory(prefix="niya-rex-", dir="/tmp") as tmp, \
            http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model) as model_server:
        model_server.release_interrupt = threading.Event()
        threading.Thread(target=model_server.serve_forever, daemon=True).start()
        root = Path(tmp).resolve()
        workspace = root / "work"
        workspace.mkdir()
        agent_dir = root / "agent"
        agent_dir.mkdir()
        (agent_dir / "models.json").write_text(json.dumps({"providers": {"mock": {
            "api": "openai-completions", "apiKey": "local-test",
            "baseUrl": f"http://127.0.0.1:{model_server.server_port}/v1", "models": [{"id": "test"}],
        }}}), encoding="utf-8")
        (agent_dir / "settings.json").write_text('{"shellPath":"/bin/sh","permissions":{"ask":["write(*)"]}}', encoding="utf-8")
        command = [str(niya), "--agent-dir", str(agent_dir), "--model", "mock/test", "--no-mcp",
                   "--no-session", "--security", "auto", "--tools", "write,ask_question"]

        socket = Path(tmp) / "rex.sock"
        endpoint = "unix://" + str(socket)
        config = root / "init.lua"
        config.write_text("", encoding="utf-8")
        with (root / "server.log").open("w+") as log:
            server = subprocess.Popen([str(rex_binary), "server", "run", "--listen", endpoint,
                "--state-dir", str(root), "--restore=false", "--config", str(config)],
                stdout=log, stderr=subprocess.STDOUT)
            try:
                until = time.monotonic() + 5
                while not socket.exists() and server.poll() is None and time.monotonic() < until:
                    time.sleep(0.05)
                if not socket.exists():
                    log.seek(0)
                    raise AssertionError(log.read())
                rex = Rex(rex_binary, endpoint, workspace)
                listener = subprocess.Popen([*rex.args, "events", "--all", "--json"],
                    text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
                reader = threading.Thread(target=rex.read_events, args=(listener.stdout,), daemon=True)
                reader.start()
                try:
                    # A separate session exercises the opt-out and brings the event listener online.
                    silent, silent_block = rex.new("disabled", command, setting="0")
                    rex.wait_screen(silent, "Ask anything")
                    rex.prompt(silent, "hello")
                    rex.wait_screen(silent, "Status test complete")
                    rex.wait_screen(silent, "Ask anything")
                    rex.prompt(silent, "/quit")
                    rex.call("wait", silent_block, "--for", "5s")
                    assert rex.program_status(silent_block) == []
                    with rex.changed:
                        assert not rex.events.get(silent), rex.events[silent]
                    exercise(rex, command, "fullscreen", model_server)
                    exercise(rex, [*command, "--no-alt-screen"], "inline", model_server)

                    success, success_block = rex.new("completion", [*command, "hello"])
                    rex.wait_screen(success, "Status test complete")
                    rex.wait_screen(success, "Ask anything")
                    rex.prompt(success, "/quit")
                    rex.call("wait", success_block, "--for", "5s")
                    assert [record["state"] for record in rex.program_status(success_block)] == ["done"]

                    env = {**os.environ, "NIYA_PROGRAM_STATUS": "1", "REX_BLOCK": "block:test"}
                    printed = subprocess.run([*command, "--mode", "json", "hello"], cwd=workspace, env=env,
                        capture_output=True, check=True, timeout=8)
                    assert b"\x1b]7501;" not in printed.stdout + printed.stderr
                    assert any(json.loads(line).get("type") == "agent_end" for line in printed.stdout.splitlines())
                    redirected = subprocess.run(command, cwd=workspace, env=env, input=b"/quit\n",
                        capture_output=True, check=True, timeout=8)
                    assert b"\x1b]7501;" not in redirected.stdout + redirected.stderr
                    print("Rex retained done/error after exit. Opt-out, JSON, and redirected output passed.")
                finally:
                    model_server.release_interrupt.set()
                    listener.terminate()
                    listener.wait(timeout=5)
                    reader.join(timeout=5)
            finally:
                server.terminate()
                server.wait(timeout=5)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
