"""Exercise ACP v1 and v2 over stdio against a local mock provider.

Usage:
    python3 tests/check_acp.py ./niya
"""

import http.server
import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading


class Server(http.server.ThreadingHTTPServer):
    def __init__(self, address, handler):
        super().__init__(address, handler)
        self.errors = []


class Provider(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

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
        users = [m["content"] for m in messages if m["role"] == "user"]
        last_user = max((i for i, m in enumerate(messages) if m["role"] == "user"), default=-1)
        results = [m["content"] for m in messages[last_user + 1:] if m["role"] == "tool"]
        prompt = users[-1] if users else ""
        if prompt == "question" and not results:
            call = {"index": 0, "id": "ask", "type": "function",
                    "function": {"name": "ask_question", "arguments": '{"question":"Why?"}'}}
            self.send_stream({"tool_calls": [call]}, "tool_calls")
            return
        if prompt == "hello":
            self.send_stream({"content": "acp hello"}, "stop")
            return
        if prompt in {"permission", "permission-continue"}:
            if not results:
                call = {"index": 0, "id": "read_1", "type": "function",
                        "function": {"name": "read",
                                     "arguments": json.dumps({"path": "../outside.txt"})}}
                self.send_stream({"tool_calls": [call]}, "tool_calls")
            elif len(results) == 1:
                content = "allowed\n" if prompt == "permission" else "continued\n"
                call = {"index": 0, "id": "call_1", "type": "function",
                        "function": {"name": "write",
                                     "arguments": json.dumps({"path": "../outside.txt",
                                                              "content": content})}}
                self.send_stream({"tool_calls": [call]}, "tool_calls")
            else:
                self.send_stream({"content": "permission ok"}, "stop")
            return
        self.send_stream({"content": "unknown"}, "stop")


class Client:
    """Buffered line reader; select on a buffered stdout stream can stall."""

    def __init__(self, process):
        self.process = process
        self.frames = queue.Queue()
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()

    def _read(self):
        while True:
            line = self.process.stdout.readline()
            if not line:
                break
            try:
                self.frames.put(json.loads(line))
            except json.JSONDecodeError:
                self.frames.put({"type": "invalid", "raw": line})

    def send(self, payload):
        self.process.stdin.write(json.dumps(payload) + "\n")
        self.process.stdin.flush()

    def read_frame(self, timeout=15):
        try:
            return self.frames.get(timeout=timeout)
        except queue.Empty:
            self.process.kill()
            stderr = self.process.stderr.read()
            raise AssertionError(f"Timed out waiting for ACP frame; stderr={stderr!r}")


def wait_response(client, request_id, allow_permission=True, permission_option="allow"):
    notifications = []
    while True:
        frame = client.read_frame()
        if frame.get("method") == "_niya/ask_question":
            notifications.append(frame)
            client.send({"jsonrpc": "2.0", "id": frame["id"],
                         "result": {"answers": [{"id": "q1", "customText": "testing"}]}})
            continue
        if frame.get("method") == "session/request_permission" and allow_permission:
            assert permission_option in {option["optionId"] for option in frame["params"]["options"]}, frame
            notifications.append(frame)
            client.send({"jsonrpc": "2.0", "id": frame["id"],
                         "result": {"outcome": {"outcome": "selected", "optionId": permission_option}}})
            continue
        if frame.get("id") == request_id and ("result" in frame or "error" in frame):
            return frame, notifications
        notifications.append(frame)


def wait_for_update(client, session_update, allow_permission=True):
    while True:
        frame = client.read_frame()
        if frame.get("method") == "session/request_permission" and allow_permission:
            client.send({"jsonrpc": "2.0", "id": frame["id"],
                         "result": {"outcome": {"outcome": "selected", "optionId": "allow"}}})
            continue
        update = frame.get("params", {}).get("update", {})
        if update.get("sessionUpdate") == session_update:
            return update


def start_client(binary, agent, workspace):
    env = {key: value for key, value in os.environ.items()
           if key.upper() not in {"HTTPS_PROXY", "HTTP_PROXY"}}
    process = subprocess.Popen(
        [binary, "acp", "--agent-dir", str(agent), "--model", "local-test/acp",
         "--api-key", "test-key", "--no-mcp"],
        cwd=workspace, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True, encoding="utf-8")
    return process, Client(process)


def stop_client(process):
    process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()


def main():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix="niya-acp-") as tmp, \
            Server(("127.0.0.1", 0), Provider) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        root = Path(tmp)
        (root / "outside.txt").write_text("original\n", encoding="utf-8")
        workspace = root / "workspace"
        workspace.mkdir()
        agent = root / "agent"
        agent.mkdir()
        (agent / "models.json").write_text(json.dumps({"providers": {"local-test": {
            "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
            "api": "openai-completions",
            "models": [{"id": "acp", "maxTokens": 4096}],
        }}}), encoding="utf-8")

        for args, diagnostic in [
            (["--sandbox", "read-olny"], "--sandbox expects"),
            (["--security", "strcit"], "--security expects"),
            (["--max-turns", "0"], "--max-turns expects"),
            (["--model", "--no-mcp"], "Missing value for --model"),
            (["--unknown"], "Unknown ACP option"),
        ]:
            invalid = subprocess.run([binary, "--acp", *args], cwd=workspace, input="",
                                     capture_output=True, text=True, timeout=10)
            assert invalid.returncode != 0 and not invalid.stdout, args
            assert diagnostic in invalid.stderr, invalid.stderr

        # ACP v1
        process, client = start_client(binary, agent, workspace)
        try:
            client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                         "params": {"protocolVersion": 1, "_meta": {"niya": {"questions": True}}}})
            response, _ = wait_response(client, 1)
            assert response["result"]["protocolVersion"] == 1, response
            assert response["result"]["agentCapabilities"]["loadSession"] is True, response
            assert response["result"]["agentCapabilities"]["promptCapabilities"]["embeddedContext"] is True, response
            client.send({"jsonrpc": "2.0", "id": 10, "method": "authenticate",
                         "params": {"methodId": "none"}})
            auth_resp, _ = wait_response(client, 10)
            assert "result" in auth_resp, auth_resp
            client.send({"jsonrpc": "2.0", "id": 2, "method": "session/new",
                         "params": {"cwd": str(workspace), "mcpServers": []}})
            response, _ = wait_response(client, 2)
            session_id = response["result"]["sessionId"]
            assert "modes" in response["result"] and "configOptions" in response["result"], response
            client.send({"jsonrpc": "2.0", "id": 11, "method": "session/list",
                         "params": {"cwd": str(workspace)}})
            list_resp, _ = wait_response(client, 11)
            assert any(s["sessionId"] == session_id for s in list_resp["result"]["sessions"]), list_resp
            client.send({"jsonrpc": "2.0", "id": 112, "method": "session/resume",
                         "params": {"sessionId": session_id, "cwd": str(root)}})
            mismatch, _ = wait_response(client, 112)
            assert mismatch["error"]["code"] == -32602, mismatch
            client.send({"jsonrpc": "2.0", "id": 12, "method": "session/set_mode",
                         "params": {"modeId": "auto"}})
            mode_resp, _ = wait_response(client, 12)
            assert mode_resp["result"]["modeId"] == "auto", mode_resp
            client.send({"jsonrpc": "2.0", "id": 13, "method": "session/set_config_option",
                         "params": {"configId": "thought_level", "value": "off"}})
            cfg_resp, _ = wait_response(client, 13)
            assert "configOptions" in cfg_resp["result"], cfg_resp
            client.send({"jsonrpc": "2.0", "id": 14, "method": "_niya/doctor", "params": {}})
            doc_resp, _ = wait_response(client, 14)
            assert len(doc_resp["result"]["checks"]) >= 1, doc_resp
            client.send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                         "params": {"sessionId": session_id,
                                    "prompt": [{"type": "text", "text": "hello"}]}})
            response, notifications = wait_response(client, 3)
            assert response["result"]["stopReason"] == "end_turn", response
            assert any(frame.get("params", {}).get("update", {}).get("sessionUpdate") ==
                       "agent_message_chunk" for frame in notifications), notifications

            client.send({"jsonrpc": "2.0", "id": 44, "method": "session/prompt",
                         "params": {"sessionId": session_id,
                                    "prompt": [{"type": "text", "text": "question"}]}})
            _, frames = wait_response(client, 44)
            assert any(f.get("method") == "_niya/ask_question" for f in frames), frames
            client.send({"jsonrpc": "2.0", "id": 4, "method": "session/prompt",
                         "params": {"sessionId": session_id,
                                    "prompt": [{"type": "text", "text": "permission"}]}})
            response, notifications = wait_response(client, 4)
            assert response["result"]["stopReason"] == "end_turn", response
            permission = next(frame for frame in notifications if frame.get("method") == "session/request_permission")
            assert {option["optionId"] for option in permission["params"]["options"]} == {"allow", "reject"}, permission
            assert (root / "outside.txt").read_text() == "allowed\n"

            client.send({"jsonrpc": "2.0", "id": 7, "method": "session/prompt",
                         "params": {"sessionId": session_id,
                                    "prompt": [{"type": "text", "text": "permission-continue"}]}})
            response, notifications = wait_response(client, 7)
            assert response["result"]["stopReason"] == "end_turn", response
            assert any(frame.get("method") == "session/request_permission" for frame in notifications)
            assert (root / "outside.txt").read_text() == "continued\n"

            client.send({"jsonrpc": "2.0", "id": 5, "method": "session/load",
                         "params": {"sessionId": session_id, "cwd": str(workspace)}})
            response, load_notifs = wait_response(client, 5)
            assert "result" in response, response
            assert any(f.get("params", {}).get("update", {}).get("sessionUpdate") == "user_message_chunk"
                       for f in load_notifs), load_notifs
            assert any(f.get("params", {}).get("update", {}).get("sessionUpdate") == "agent_message_chunk"
                       for f in load_notifs), load_notifs

            client.send({"jsonrpc": "2.0", "id": 6, "method": "nope", "params": {}})
            response, _ = wait_response(client, 6)
            assert response["error"]["code"] == -32601, response
        finally:
            stop_client(process)

        # ACP v2
        process, client = start_client(binary, agent, workspace)
        try:
            client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                         "params": {"protocolVersion": 2,
                                    "info": {"name": "test", "version": "1.0"}}})
            response, _ = wait_response(client, 1)
            assert response["result"]["protocolVersion"] == 2, response
            client.send({"jsonrpc": "2.0", "id": 2, "method": "session/new",
                         "params": {"cwd": str(workspace), "mcpServers": []}})
            response, _ = wait_response(client, 2)
            session_id = response["result"]["sessionId"]
            client.send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                         "params": {"sessionId": session_id,
                                    "prompt": [{"type": "text", "text": "hello"}]}})
            response, _ = wait_response(client, 3)
            assert response["result"]["messageId"], response
            update = wait_for_update(client, "state_update")
            assert update["state"] in ["running", "idle"], update
            while update.get("state") != "idle":
                update = wait_for_update(client, "state_update")
            assert update.get("stopReason") == "end_turn", update

            client.send({"jsonrpc": "2.0", "id": 4, "method": "session/resume",
                         "params": {"sessionId": session_id, "cwd": str(workspace)}})
            response, _ = wait_response(client, 4)
            assert "result" in response, response

            client.send({"jsonrpc": "2.0", "id": 130, "method": "_niya/goal",
                         "params": {"action": "set", "goal": "confirmed", "maxCycles": 4}})
            response, _ = wait_response(client, 130)
            assert response["result"]["goal"]["maxCycles"] == 4, response
            client.send({"jsonrpc": "2.0", "id": 131, "method": "_niya/goal", "params": {"action": "cancel"}})
            response, _ = wait_response(client, 131)
            assert response["result"]["goal"]["status"] == "cancelled", response

            # Multi-frontend parity: security_mode, plan_mode, _niya/mode, _niya/plan, _niya/tasks, _niya/btw, _niya/search_sessions.
            client.send({"jsonrpc": "2.0", "id": 40, "method": "session/set_config_option",
                         "params": {"optionId": "security_mode", "value": "yolo"}})
            response, _ = wait_response(client, 40)
            assert "result" in response, response
            client.send({"jsonrpc": "2.0", "id": 41, "method": "_niya/mode", "params": {}})
            response, _ = wait_response(client, 41)
            assert response["result"]["mode"] == "yolo", response
            client.send({"jsonrpc": "2.0", "id": 42, "method": "_niya/mode", "params": {"mode": "auto"}})
            response, _ = wait_response(client, 42)
            assert response["result"]["mode"] == "auto", response

            client.send({"jsonrpc": "2.0", "id": 43, "method": "_niya/plan", "params": {"action": "enter"}})
            response, _ = wait_response(client, 43)
            assert response["result"]["plan"]["active"] is True, response
            client.send({"jsonrpc": "2.0", "id": 44, "method": "_niya/plan", "params": {"action": "exit"}})
            response, _ = wait_response(client, 44)
            assert response["result"]["plan"]["active"] is False, response

            client.send({"jsonrpc": "2.0", "id": 45, "method": "_niya/tasks",
                         "params": {"action": "run", "command": "echo acp-task-ok"}})
            response, _ = wait_response(client, 45)
            task_id = response["result"]["id"]
            assert task_id > 0, response
            client.send({"jsonrpc": "2.0", "id": 46, "method": "_niya/tasks", "params": {"action": "list"}})
            response, _ = wait_response(client, 46)
            assert any(t["id"] == task_id for t in response["result"]["tasks"]), response

            client.send({"jsonrpc": "2.0", "id": 47, "method": "_niya/btw",
                         "params": {"question": "quick side check"}})
            response, _ = wait_response(client, 47)
            assert "text" in response["result"], response

            client.send({"jsonrpc": "2.0", "id": 48, "method": "_niya/search_sessions",
                         "params": {"query": "hello", "allWorkspaces": True}})
            response, _ = wait_response(client, 48)
            assert len(response["result"]["sessions"]) >= 1, response

            client.send({"jsonrpc": "2.0", "id": 5, "method": "session/close",
                         "params": {"sessionId": session_id}})
            response, _ = wait_response(client, 5)
            assert "result" in response, response
        finally:
            stop_client(process)

        # ACP accepts an exact workspace session ID, never a filename or prefix.
        process, client = start_client(binary, agent, workspace)
        try:
            client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                         "params": {"protocolVersion": 1}})
            wait_response(client, 1)
            path = next((agent / "sessions").rglob(f"*{session_id}.jsonl"))
            for i, spec in enumerate([str(path), session_id[:8], session_id], 2):
                client.send({"jsonrpc": "2.0", "id": i, "method": "session/resume",
                             "params": {"sessionId": spec, "cwd": str(workspace)}})
                reply, _ = wait_response(client, i)
                assert ("result" in reply) == (spec == session_id), reply
        finally:
            stop_client(process)

        # Version negotiation failure
        process, client = start_client(binary, agent, workspace)
        try:
            client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                         "params": {"protocolVersion": 0}})
            response, _ = wait_response(client, 1)
            assert response["error"]["code"] == -32022, response
            assert response["error"]["data"]["supported"] == [1, 2], response
        finally:
            stop_client(process)

        assert not server.errors, server.errors
        print("ACP v1/v2 checks OK")


if __name__ == "__main__":
    main()
