"""Exercise the HTTP API and SSE against a local mock provider.

Usage:
    python3 tests/check_http.py ./niya
"""

import http.client
import http.server
import json
import os
from pathlib import Path
import queue
import re
import socket
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request


class Server(http.server.ThreadingHTTPServer):
    def __init__(self, address, handler):
        super().__init__(address, handler)
        self.release = threading.Event()
        self.errors = []


class Provider(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def send_delta(self, delta, reason="stop", usage=None):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        payload = {"choices": [{"delta": delta, "finish_reason": reason}]}
        if usage:
            payload["usage"] = usage
        self.wfile.write(("data: " + json.dumps(payload) + "\n\ndata: [DONE]\n\n").encode())
        self.wfile.flush()

    def send_stream(self, content, usage=None):
        self.send_delta({"content": content}, "stop", usage)

    def do_POST(self):
        try:
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            messages = request["messages"]
            users = [m["content"] for m in messages if m["role"] == "user"]
            last_user = max((i for i, m in enumerate(messages) if m["role"] == "user"), default=-1)
            results = [m["content"] for m in messages[last_user + 1:] if m["role"] == "tool"]
            raw_prompt = users[-1] if users else ""
            if isinstance(raw_prompt, list):
                has_img = any(isinstance(b, dict) and b.get("type") == "image_url" for b in raw_prompt)
                self.send_stream("image ok" if has_img else "blocks ok")
                return
            prompt = raw_prompt
            if prompt in {"permission", "permission-continue", "permission-deny"}:
                path, content = {
                    "permission": ("../outside-http.txt", "allowed\n"),
                    "permission-continue": ("../outside-http.txt", "continued\n"),
                    "permission-deny": ("../denied-http.txt", "denied\n"),
                }[prompt]
                if not results:
                    call = {"index": 0, "id": "read_1", "type": "function",
                            "function": {"name": "read",
                                         "arguments": json.dumps({"path": path})}}
                    self.send_delta({"tool_calls": [call]}, "tool_calls")
                elif len(results) == 1:
                    call = {"index": 0, "id": "call_1", "type": "function",
                            "function": {"name": "write",
                                         "arguments": json.dumps({"path": path, "content": content})}}
                    self.send_delta({"tool_calls": [call]}, "tool_calls")
                else:
                    self.send_stream("permission ok")
                return
            if prompt == "edit-file":
                if not results:
                    call = {"index": 0, "id": "read_s1", "type": "function",
                            "function": {"name": "read",
                                         "arguments": json.dumps({"path": "sample.txt"})}}
                    self.send_delta({"tool_calls": [call]}, "tool_calls")
                elif len(results) == 1:
                    args = {"path": "sample.txt", "oldText": "alpha", "newText": "beta"}
                    call = {"index": 0, "id": "edit1", "type": "function",
                            "function": {"name": "edit", "arguments": json.dumps(args)}}
                    self.send_delta({"tool_calls": [call]}, "tool_calls")
                else:
                    self.send_stream("edited")
                return
            if prompt == "question":
                if results:
                    self.send_stream("answered")
                else:
                    questions = [{"id": "db", "question": "Database?", "options": ["A", "B"]},
                                 {"id": "flags", "question": "Flags?", "multiSelect": True,
                                  "options": ["C", "D"]}]
                    call = {"index": 0, "id": "ask1", "type": "function",
                            "function": {"name": "ask_question",
                                         "arguments": json.dumps({"questions": questions})}}
                    self.send_delta({"tool_calls": [call]}, "tool_calls")
                return
            if prompt == "burst":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                for idx in range(540):
                    payload = {"choices": [{"delta": {"content": "x"}}]}
                    self.wfile.write(("data: " + json.dumps(payload) + "\n\n").encode())
                end_payload = {"choices": [{"delta": {}, "finish_reason": "stop"}]}
                self.wfile.write(("data: " + json.dumps(end_payload) + "\n\ndata: [DONE]\n\n").encode())
                self.wfile.flush()
                return
            if prompt == "slow":
                self.server.release.wait(10)
            self.send_stream("http " + prompt)
        except (BrokenPipeError, ConnectionResetError):
            return
        except Exception as error:
            self.server.errors.append(repr(error))
            raise


def request(port, method, path, token=None, body=None, headers=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    all_headers = {"Content-Type": "application/json"}
    if token:
        all_headers["Authorization"] = "Bearer " + token
    if headers:
        all_headers.update(headers)
    payload = body if isinstance(body, bytes) else json.dumps(body).encode() if body is not None else None
    connection.request(method, path, body=payload, headers=all_headers)
    response = connection.getresponse()
    data = response.read()
    connection.close()
    parsed = json.loads(data) if data else {}
    return response.status, parsed


def read_sse(port, token, session_id, events, stop, last_event_id=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    headers = {"Authorization": "Bearer " + token}
    if last_event_id is not None:
        headers["Last-Event-ID"] = str(last_event_id)
    connection.request("GET", f"/v1/sessions/{session_id}/events", headers=headers)
    response = connection.getresponse()
    assert response.status == 200, response.status
    current_id = None
    while not stop.is_set():
        line = response.readline()
        if not line:
            break
        text = line.decode("utf-8", "replace").strip()
        if text.startswith("id: "):
            try:
                current_id = int(text[4:])
            except ValueError:
                current_id = None
        elif text.startswith("data: "):
            try:
                event = json.loads(text[6:])
                event["_id"] = current_id
                events.append(event)
            except json.JSONDecodeError:
                pass
    connection.close()


def read_replay(port, token, session_id, last_event_id, timeout=5):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    connection.request("GET", f"/v1/sessions/{session_id}/events",
                       headers={"Authorization": "Bearer " + token,
                                "Last-Event-ID": str(last_event_id)})
    response = connection.getresponse()
    assert response.status == 200, response.status
    events = []
    current_id = None
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            line = response.readline()
        except (TimeoutError, OSError):
            break
        if not line:
            break
        text = line.decode("utf-8", "replace").strip()
        if text.startswith("id: "):
            current_id = int(text[4:])
        elif text.startswith("data: "):
            try:
                event = json.loads(text[6:])
                event["_id"] = current_id
                events.append(event)
            except json.JSONDecodeError:
                pass
        if any(event.get("type") == "agent_end" for event in events):
            break
    connection.close()
    return events


def wait_for_event(events, kind, start=0, timeout=10, predicate=None):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        for event in events[start:]:
            if event.get("type") == kind and (predicate is None or predicate(event)):
                return event
        time.sleep(0.05)
    raise AssertionError(f"Timed out waiting for {kind}: {events[-10:]}")


def check_catalog_and_reads(port, token, agent, workspace):
    # Hold credential lookup open until another request has been served.
    config = agent / "models.json"
    original = config.read_text(encoding="utf-8")
    settings = json.loads(original)
    settings["providers"]["local-test"]["apiKey"] = "!python3 slow_key.py"
    config.write_text(json.dumps(settings), encoding="utf-8")
    (workspace / "slow_key.py").write_text(
        "from pathlib import Path\nimport time\nPath('started').touch()\n"
        "for _ in range(250):\n"
        "    if Path('release').exists(): break\n"
        "    time.sleep(.02)\nprint('test-key')\n", encoding="utf-8")
    try:
        with ThreadPoolExecutor(max_workers=1) as pool:
            for path in ("/v1/models", "/v1/providers"):
                (workspace / "started").unlink(missing_ok=True)
                (workspace / "release").unlink(missing_ok=True)
                pending = pool.submit(request, port, "GET", path, token)
                try:
                    deadline = time.monotonic() + 5
                    while not (workspace / "started").exists() and time.monotonic() < deadline:
                        time.sleep(.02)
                    assert (workspace / "started").exists(), path
                    start = time.monotonic()
                    assert request(port, "GET", "/v1/health")[0] == 200
                    assert time.monotonic() - start < 2 and not pending.done(), path
                finally:
                    (workspace / "release").touch()
                status, data = pending.result(timeout=10)
                assert status == 200 and "test-key" not in json.dumps(data), data
    finally:
        config.write_text(original, encoding="utf-8")

    limits = request(port, "GET", "/v1/capabilities", token)[1]["limits"]
    assert limits["maxConnections"] == 128
    assert limits["readTimeoutMs"] == 10000
    # Incomplete request lines must occupy slots too. A queued request is
    # served once an accepted client closes, without restarting the server.
    address = ("127.0.0.1", port)
    with ExitStack() as stack:
        clients = [stack.enter_context(socket.create_connection(address, timeout=5))
                   for _ in range(limits["maxConnections"] + 1)]
        queued = clients[-1]
        queued.sendall(b"GET /v1/health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        queued.settimeout(.25)
        try:
            queued.recv(1)
            raise AssertionError("server exceeded the connection limit")
        except socket.timeout:
            pass
        clients[0].close()
        queued.settimeout(5)
        response = http.client.HTTPResponse(queued)
        response.begin()
        assert response.status == 200, response.status
        response.close()
    with socket.create_connection(("127.0.0.1", port), timeout=15) as client:
        client.sendall(b"POST /v1/sessions HTTP/1.1\r\nHost: localhost\r\nContent-Length: 3\r\n\r\n{")
        assert request(port, "GET", "/v1/health")[0] == 200
        response = http.client.HTTPResponse(client)
        response.begin()
        assert response.status == 408, response.status
        response.close()
    assert request(port, "GET", "/v1/health")[0] == 200


def main():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix="niya-http-") as tmp, \
            Server(("127.0.0.1", 0), Provider) as provider:
        threading.Thread(target=provider.serve_forever, daemon=True).start()
        root = Path(tmp)
        (root / "outside-http.txt").write_text("original\n", encoding="utf-8")
        (root / "denied-http.txt").write_text("keep\n", encoding="utf-8")
        workspace = root / "workspace"
        workspace.mkdir()
        agent = root / "agent"
        agent.mkdir()
        (agent / "models.json").write_text(json.dumps({"providers": {"local-test": {
            "baseUrl": f"http://127.0.0.1:{provider.server_port}/v1",
            "api": "openai-completions",
            "models": [{"id": "http", "maxTokens": 4096}],
        }}}), encoding="utf-8")
        env = {key: value for key, value in os.environ.items()
               if key.upper() not in {"HTTPS_PROXY", "HTTP_PROXY"}}
        for args, diagnostic in [
            (["--sandbox", "read-olny"], "--sandbox expects"),
            (["--security", "strcit"], "--security expects"),
            (["--port", "-1"], "--port expects"),
            (["--port", "65536"], "--port expects"),
            (["--max-sessions", "0"], "--max-sessions expects"),
            (["--port"], "Missing value for --port"),
            (["--port", "--no-mcp"], "Missing value for --port"),
            (["--acp"], "Unknown serve option"),
        ]:
            invalid = subprocess.run([binary, "serve", "--port", "0", *args], cwd=workspace,
                                     env=env, capture_output=True, text=True, timeout=10)
            assert invalid.returncode != 0, args
            assert diagnostic in invalid.stderr and "listening" not in invalid.stderr, invalid.stderr
        help_result = subprocess.run([binary, "serve", "--help"], capture_output=True,
                                     text=True, timeout=10, check=True)
        assert "Usage: niya serve" in help_result.stdout
        with subprocess.Popen([binary, "serve", "--port", "0", "--print-ready",
                               "--exit-on-stdin-close", "--permission-timeout", "0", "--agent-dir", str(agent)],
                              cwd=workspace, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              env={k: v for k, v in env.items() if k != "NIYA_HTTP_TOKEN"}) as child:
            handshake = json.loads(child.stdout.readline())
            assert handshake["token"]
            check_catalog_and_reads(int(handshake["url"].rsplit(":", 1)[1]),
                                    handshake["token"], agent, workspace)
            child.stdin.close()
            child.wait(timeout=5)
            assert child.returncode == 0
        token_file = root / "token"
        token_file.write_text("test-token")
        process = subprocess.Popen(
            [binary, "serve", "--port", "0", "--token-file", str(token_file), "--print-ready",
             "--permission-timeout", "2",
             "--agent-dir", str(agent), "--workspace", str(workspace),
             "--model", "local-test/http", "--api-key", "test-key", "--no-mcp"],
            cwd=workspace, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8")
        try:
            port = None
            stderr_lines = queue.Queue()

            def read_stderr():
                for line in process.stderr:
                    stderr_lines.put(line)

            threading.Thread(target=read_stderr, daemon=True).start()
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and port is None:
                try:
                    line = stderr_lines.get(timeout=0.5)
                except queue.Empty:
                    continue
                match = re.search(r"127\.0\.0\.1:(\d+)", line)
                if match:
                    port = int(match.group(1))
            assert port, "server did not print a port"
            ready = json.loads(process.stdout.readline())
            assert ready["url"].endswith(f":{port}") and ready["type"] == "ready", ready
            assert ready["protocolVersion"] == 1 and "token" not in ready, ready

            def api(path, body=None, expected=200):
                status, data = request(port, "POST" if body is not None else "GET", "/v1/" + path,
                                       token="test-token", body=body)
                assert status == expected, (path, status, data)
                return data

            caps = api("capabilities")
            assert caps["limits"]["permissionTimeoutMs"] == 2000
            assert {"dialogs.questions", "snapshot", "steer", "changes.session"} <= set(caps["features"])
            assert "test-key" not in json.dumps(api("providers"))
            assert api("sessions", {"cwd": str(root)}, 403)["code"] == "outside_workspace"
            assert api("sessions", {"sessionPath": str(root / "test.jsonl")}, 403)["code"] == "outside_workspace"

            status, health = request(port, "GET", "/v1/health")
            assert status == 200 and health["status"] == "ok", (status, health)
            status, _ = request(port, "GET", "/v1/sessions")
            assert status == 401, status
            status, models = request(port, "GET", "/v1/models", token="test-token")
            assert status == 200 and any(m["id"] == "http" for m in models["models"]), models

            status, created = request(port, "POST", "/v1/sessions", token="test-token",
                                      body={"cwd": str(workspace)})
            assert status == 201, (status, created)
            session_id = created["sessionId"]
            assert created["instanceId"]
            stale, _ = request(port, "POST", f"/v1/sessions/{session_id}/cancel", token="test-token",
                               headers={"X-Niya-Instance": "stale"})
            assert stale == 412
            api(f"sessions/{session_id}/updates?after=-1", expected=400)
            assert api(f"sessions/{session_id}/updates?after=999999")["resync"]

            # Multiple open sessions must not duplicate /v1/models entries.
            status, created_two = request(port, "POST", "/v1/sessions", token="test-token",
                                          body={"cwd": str(workspace), "name": "other"})
            assert status == 201, (status, created_two)
            second_session_id = created_two["sessionId"]
            status, models_two = request(port, "GET", "/v1/models", token="test-token")
            assert status == 200
            http_models = [m for m in models_two["models"] if m["id"] == "http"]
            assert len(http_models) == 1, models_two
            status, _ = request(port, "POST", f"/v1/sessions/{second_session_id}/close",
                                token="test-token")
            assert status == 202, status

            other = "sessions/" + second_session_id + "/"
            resumed = api("sessions", {"sessionPath": created_two["sessionPath"]}, 201)
            assert resumed["sessionId"] == second_session_id
            assert api("sessions", {"sessionId": second_session_id}, 409)["code"] == "session_locked"
            assert api(other + "rename", {"name": "desktop"})["name"] == "desktop"
            assert "desktop" in json.dumps(api("sessions/history"))
            assert api(other + "entries")["entries"]
            assert "markdown" in api(other + "export")
            for enabled in (False, True):
                resources = api(other + "resources", {"kind": "tools", "name": "read", "enabled": enabled})
                assert ("read" in resources["activeTools"]) == enabled, resources
            for route in ("agents/unknown/steer", "delete"):
                for malformed in (b"{", []):
                    status, _ = request(port, "POST", "/v1/" + other + route,
                                        token="test-token", body=malformed)
                    assert status == 400, (route, status)
            assert api(other + "agents")["agents"] == []
            assert api(other + "diff", expected=422)["code"] == "not_a_git_worktree"
            stored = created_two["sessionPath"]
            for suffix in [".goal", ".plan"]:
                with open(stored + suffix, "w") as f:
                    f.write("{}")
            os.makedirs(stored + ".files", exist_ok=True)
            api(other + "delete", {"deleteFile": True}, 202)
            for suffix in [".goal", ".plan", ".files", ".leaf", ".lock"]:
                assert not os.path.exists(stored + suffix), suffix
            assert not os.path.exists(created_two["sessionPath"])
            base = "sessions/" + session_id + "/"
            assert api(base + "steer", {"text": "idle"}, 409)["code"] == "not_running"
            events = []
            stop = threading.Event()
            reader = threading.Thread(target=read_sse,
                                      args=(port, "test-token", session_id, events, stop),
                                      daemon=True)
            reader.start()
            time.sleep(0.2)

            status, prompt = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                     token="test-token", body={"text": "hello"})
            assert status == 202, (status, prompt)
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if any(event.get("type") == "agent_end" for event in events):
                    break
                time.sleep(0.05)
            assert any(event.get("type") == "agent_end" for event in events), events

            ids = [event["_id"] for event in events if event.get("_id") is not None]
            assert ids, events
            replay = read_replay(port, "test-token", session_id, 0)
            assert any(event.get("type") == "agent_end" for event in replay), replay

            assert events[0]["type"] == "snapshot", events[:1]
            start = len(events)
            api(base + "prompt", {"text": "question"}, 202)
            question = wait_for_event(events, "dialog", start)
            assert question["kind"] == "question", question
            assert api(base + "snapshot")["dialogs"][0]["questions"] == question["questions"]
            answer = base + "dialogs/" + question["dialogId"]
            api(answer, {"answers": []}, 400)
            api(answer, {"answers": [{"id": "db", "customText": "other"},
                                      {"id": "flags", "selected": ["C", "D"]}]}, 202)
            assert wait_for_event(events, "dialog_resolved", start)["decision"] == "answer"
            wait_for_event(events, "agent_end", start)
            start = len(events)
            api(base + "prompt", {"text": "permission-deny"}, 202)
            assert wait_for_event(events, "dialog_resolved", start)["decision"] == "timeout"
            wait_for_event(events, "agent_end", start)

            (workspace / "sample.txt").write_text("alpha")
            start = len(events)
            api(base + "prompt", {"text": "edit-file"}, 202)
            edit = wait_for_event(events, "tool_execution_end", start,
                                  predicate=lambda e: e.get("toolName") == "edit")
            assert "beta" in edit["diff"], edit
            wait_for_event(events, "agent_end", start)
            assert "beta" in json.dumps(api(base + "diff?scope=session")["changes"])
            subprocess.run(["git", "init", "-q"], cwd=workspace, check=True)
            assert "sample.txt" in json.dumps(api(base + "diff?scope=workspace")["sections"])

            # An existing file outside the workspace requires approval on each write.
            permission_start = len(events)
            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                token="test-token", body={"text": "permission"})
            assert status == 202, status
            dialog = wait_for_event(events, "dialog", permission_start)
            assert dialog["action"] == "outside_workspace" and dialog["sessionPermissionLabel"] == "", dialog
            status, pending = request(port, "GET", f"/v1/sessions/{session_id}/dialogs",
                                      token="test-token")
            assert status == 200 and any(d["dialogId"] == dialog["dialogId"]
                                         for d in pending["dialogs"]), pending
            status, _ = request(port, "POST",
                                f"/v1/sessions/{session_id}/dialogs/{dialog['dialogId']}",
                                token="test-token", body={"decision": "allow_session"})
            assert status == 400, status
            status, _ = request(port, "POST",
                                f"/v1/sessions/{session_id}/dialogs/{dialog['dialogId']}",
                                token="test-token", body={"decision": "allow"})
            assert status == 202, status
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if any(event.get("type") == "agent_end" for event in events[permission_start:]):
                    break
                time.sleep(0.05)
            assert (root / "outside-http.txt").read_text() == "allowed\n"
            status, pending = request(port, "GET", f"/v1/sessions/{session_id}/dialogs",
                                      token="test-token")
            assert pending["dialogs"] == [], pending

            continued_start = len(events)
            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                token="test-token", body={"text": "permission-continue"})
            assert status == 202, status
            dialog = wait_for_event(events, "dialog", continued_start)
            status, _ = request(port, "POST",
                                f"/v1/sessions/{session_id}/dialogs/{dialog['dialogId']}",
                                token="test-token", body={"decision": "allow"})
            assert status == 202, status
            wait_for_event(events, "agent_end", continued_start)
            assert (root / "outside-http.txt").read_text() == "continued\n"

            # Permission deny: an existing file keeps its original contents.
            deny_start = len(events)
            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                token="test-token", body={"text": "permission-deny"})
            assert status == 202, status
            dialog = wait_for_event(events, "dialog", deny_start)
            status, _ = request(port, "POST",
                                f"/v1/sessions/{session_id}/dialogs/{dialog['dialogId']}",
                                token="test-token", body={"decision": "deny"})
            assert status == 202, status
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if any(event.get("type") == "agent_end" for event in events[deny_start:]):
                    break
                time.sleep(0.05)
            assert (root / "denied-http.txt").read_text() == "keep\n"

            status, goal = request(port, "POST", f"/v1/sessions/{session_id}/goal",
                                   token="test-token", body={"goal": "all checks pass", "maxCycles": 3, "maxCostUsd": 0.5,
                                                                "verifyCommand": "echo done"})
            assert goal["goal"]["maxCostUsd"] == 0.5 and goal["goal"]["maxCycles"] == 3
            api(base + "goal", {"goal": "bad", "maxCycles": 0}, 400)
            api(base + "goal", {"goal": "bad", "maxCostUsd": "nan"}, 400)
            assert status == 200 and goal["goal"]["status"] == "armed", goal
            status, goal = request(port, "GET", f"/v1/sessions/{session_id}/goal",
                                   token="test-token")
            assert status == 200 and goal["goal"]["goal"] == "all checks pass", goal
            status, goal = request(port, "POST", f"/v1/sessions/{session_id}/goal/cancel",
                                   token="test-token")
            assert status == 200 and goal["goal"]["status"] == "cancelled", goal

            status, messages = request(port, "GET", f"/v1/sessions/{session_id}/messages",
                                       token="test-token")
            assert status == 200 and messages["messages"], messages
            assert "http hello" in json.dumps(messages), messages

            # SessionOps routes: tree, stats, model, thinking, rewind journal, fork.
            status, tree = request(port, "GET", f"/v1/sessions/{session_id}/tree",
                                   token="test-token")
            assert status == 200 and tree["leafId"], tree
            status, stats = request(port, "GET", f"/v1/sessions/{session_id}/stats",
                                    token="test-token")
            assert status == 200 and stats["sessionId"] == session_id, stats
            status, model_res = request(port, "POST", f"/v1/sessions/{session_id}/model",
                                        token="test-token", body={"model": "local-test/http"})
            assert status == 200 and model_res["model"]["id"] == "http", model_res
            status, think_res = request(port, "POST", f"/v1/sessions/{session_id}/thinking",
                                        token="test-token", body={"level": "off"})
            assert status == 200 and think_res["level"] == "off", think_res
            status, journal_res = request(port, "GET", f"/v1/sessions/{session_id}/rewind/journal",
                                          token="test-token")
            assert status == 200 and journal_res["pending"] is False, journal_res
            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/rewind/journal",
                                token="test-token", body={"mode": "resume"})
            assert status == 404, status
            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/rewind/journal",
                                token="test-token", body={"mode": "invalid"})
            assert status == 400, status
            status, forked = request(port, "POST", f"/v1/sessions/{session_id}/fork",
                                     token="test-token", body={})
            assert status == 201 and forked["sessionId"] != session_id, forked
            status, _ = request(port, "POST", f"/v1/sessions/{forked['sessionId']}/close",
                                token="test-token")
            assert status == 202, status

            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                token="test-token", body={"text": "slow"})
            assert status == 202
            time.sleep(0.3)
            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                token="test-token", body={"text": "second"})
            assert status == 409, status
            # Mutating session ops must be serialized and return 409 while a turn is active.
            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/rewind",
                                token="test-token", body={"entryId": tree["leafId"]})
            assert status == 409, status
            api(base + "rename", {"name": "blocked"}, 409)
            for op in ("steer", "followup"):
                api(base + op, {"text": op}, 202)
            snap = api(base + "snapshot")
            assert snap["state"]["pendingMessageCount"] == 2 and snap["state"]["isStreaming"]
            assert "slow" in json.dumps(snap["messages"])
            api(base + "queue/clear", {}, 202)
            assert api(base + "state")["pendingMessageCount"] == 0
            assert api(base + "diff?scope=session")["partial"]
            provider.release.set()
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                status, descriptor = request(port, "GET", f"/v1/sessions/{session_id}",
                                             token="test-token")
                if not descriptor.get("busy"):
                    break
                time.sleep(0.05)

            # History truncation & overflow resync: emit >512 events then reconnect with a stale Last-Event-ID.
            burst_start = len(events)
            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                token="test-token", body={"text": "burst"})
            assert status == 202, status
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                status, descriptor = request(port, "GET", f"/v1/sessions/{session_id}",
                                             token="test-token")
                if not descriptor.get("busy"):
                    break
                time.sleep(0.05)
            assert not descriptor.get("busy"), descriptor
            # Allow SSE reader to drain either agent_end or an explicit queue_overflow resync signal.
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                if any(ev.get("type") in {"agent_end", "resync_required"}
                       for ev in events[burst_start:]):
                    break
                time.sleep(0.05)
            assert any(
                ev.get("type") == "agent_end" or
                (ev.get("type") == "resync_required" and ev.get("reason") == "queue_overflow")
                for ev in events[burst_start:]
            ), events[burst_start:burst_start + 10]
            stale_replay = read_replay(port, "test-token", session_id, 0, timeout=5)
            assert any(
                ev.get("type") == "resync_required" and ev.get("reason") == "history_truncated"
                for ev in stale_replay
            ), stale_replay[:5]
            assert stale_replay[1]["type"] == "snapshot", stale_replay[:2]
            assert api(base + "updates?after=0")["resync"]
            current = api(base + "snapshot")
            assert current["lastRun"]["turnId"] == current["turnId"]
            page = api(base + "updates?after=" + str(current["eventId"] - 150))
            assert 0 < len(page["events"]) <= 128
            assert page["cursor"] == current["eventId"] - 150 + len(page["events"])

            stop.set()
            reader.join(timeout=5)

            # A shared agent directory must not leak other workspaces through search.
            outside = root / "private"
            outside.mkdir()
            bucket = "--" + re.sub(r"[/\\:]", "-", str(outside).strip("/\\")) + "--"
            foreign = agent / "sessions" / bucket / "foreign.jsonl"
            foreign.parent.mkdir(parents=True, exist_ok=True)
            foreign.write_text(json.dumps({"type": "session", "version": 3, "id": "foreign",
                                           "cwd": str(outside), "timestamp": "2026-01-01T00:00:00Z"}) + "\n")
            status, results = request(port, "GET", "/v1/sessions/search?all=true&q=foreign", token="test-token")
            assert status == 200 and not results["sessions"], results

            # Multi-frontend parity: mode, plan, tasks, btw, cross-workspace search, image-only prompt.
            status, mode_resp = request(port, "POST", f"/v1/sessions/{session_id}/mode",
                                        token="test-token", body={"mode": "yolo"})
            assert status == 200 and mode_resp["mode"] == "yolo", (status, mode_resp)
            status, desc = request(port, "GET", f"/v1/sessions/{session_id}", token="test-token")
            assert status == 200 and desc["securityMode"] == "yolo", (status, desc)
            status, mode_resp = request(port, "POST", f"/v1/sessions/{session_id}/mode",
                                        token="test-token", body={"mode": "auto"})
            assert status == 200 and mode_resp["mode"] == "auto", (status, mode_resp)

            status, browser_resp = request(port, "GET", "/v1/browser", token="test-token")
            assert status == 200 and browser_resp["mode"] == "auto-connect", (status, browser_resp)
            status, browser_resp = request(port, "POST", "/v1/browser/config", token="test-token",
                                           body={"mode": "profile", "headed": True, "cdp": "9333"})
            assert (status == 200 and browser_resp["mode"] == "profile"
                    and browser_resp["headed"] is True and browser_resp["cdp"] == "9333"), (status, browser_resp)
            saved_settings = json.loads((agent / "settings.json").read_text(encoding="utf-8"))
            assert saved_settings["browser"]["mode"] == "profile", saved_settings
            status, browser_err = request(port, "POST", "/v1/browser/config", token="test-token",
                                          body={"mode": "bogus"})
            assert status == 400 and "Invalid browser mode" in browser_err["error"], (status, browser_err)

            status, plan_resp = request(port, "POST", f"/v1/sessions/{session_id}/plan/enter",
                                        token="test-token")
            assert status == 200 and plan_resp["plan"]["active"] is True, (status, plan_resp)
            status, plan_resp = request(port, "POST", f"/v1/sessions/{session_id}/plan/exit",
                                        token="test-token")
            assert status == 200 and plan_resp["plan"]["active"] is False, (status, plan_resp)

            status, task_resp = request(port, "POST", f"/v1/sessions/{session_id}/tasks",
                                        token="test-token", body={"command": "echo http-task-ok"})
            assert status == 201 and task_resp["id"] > 0, (status, task_resp)
            tid = task_resp["id"]
            status, tasks_list = request(port, "GET", f"/v1/sessions/{session_id}/tasks",
                                         token="test-token")
            assert status == 200 and any(t["id"] == tid for t in tasks_list["tasks"]), (status, tasks_list)

            status, btw_resp = request(port, "POST", f"/v1/sessions/{session_id}/btw",
                                       token="test-token", body={"question": "side check"})
            assert status == 200 and "text" in btw_resp, (status, btw_resp)

            status, search_resp = request(port, "GET", "/v1/sessions/search?q=", token="test-token")
            assert status == 200 and len(search_resp["sessions"]) >= 1, (status, search_resp)

            status, img_resp = request(port, "POST", f"/v1/sessions/{session_id}/prompt",
                                       token="test-token",
                                       body={"text": "", "images": [{"data": "iVBORw0KGgo=", "mimeType": "image/png"}]})
            assert status == 202 and img_resp.get("turnId"), (status, img_resp)
            for _ in range(50):
                st, sd = request(port, "GET", f"/v1/sessions/{session_id}", token="test-token")
                if st == 200 and not sd.get("busy"):
                    break
                time.sleep(0.05)

            status, _ = request(port, "POST", f"/v1/sessions/{session_id}/close",
                                token="test-token")
            assert status == 202, status

            restored = api("sessions", {"sessionId": session_id}, 201)
            assert restored["sessionId"] == session_id
            assert "http hello" in json.dumps(api(base + "messages"))
            api(base + "close", {}, 202)

            # Verify async close does not block health checks while aborting an in-flight turn,
            # and repeated create/close cycles cleanly release locks/channels.
            provider.release.clear()
            for _ in range(3):
                status, temp_sess = request(port, "POST", "/v1/sessions", token="test-token",
                                            body={"cwd": str(workspace)})
                assert status == 201, (status, temp_sess)
                temp_id = temp_sess["sessionId"]
                status, _ = request(port, "POST", f"/v1/sessions/{temp_id}/prompt",
                                    token="test-token", body={"text": "slow"})
                assert status == 202, status
                time.sleep(0.1)
                close_result = []
                def close_bg():
                    close_result.append(request(port, "POST", f"/v1/sessions/{temp_id}/close",
                                                token="test-token"))
                closer = threading.Thread(target=close_bg)
                closer.start()
                h_status, h_body = request(port, "GET", "/v1/health")
                assert h_status == 200 and h_body["status"] == "ok", (h_status, h_body)
                closer.join(timeout=10)
                assert close_result and close_result[0][0] == 202, close_result
            provider.release.set()

            status, _ = request(port, "POST", "/v1/admin/shutdown", token="test-token")
            assert status == 202, status
            process.wait(timeout=10)
            assert process.returncode == 0, process.returncode
        finally:
            if process.poll() is None:
                process.kill()
        assert not provider.errors, provider.errors
        print("HTTP API and SSE checks OK")


if __name__ == "__main__":
    main()
