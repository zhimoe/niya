"""Cross-process remote CLI and PTY checks using a loopback provider."""
import http.server
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time

from check_http import Provider, Server, request


def check_terminal(cmd, env, client_dir, root, url, sid):
    import fcntl
    import pty
    import select
    import struct
    import termios

    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 112, 0, 0))
    proc = subprocess.Popen([*cmd, "--session", sid], env=dict(env, TERM="xterm-256color"),
                            cwd=client_dir, stdin=slave, stdout=slave, stderr=slave)
    os.close(slave)
    output = bytearray()
    # Strip only SGR styling. Keep cursor motion and alternate-screen exits
    # observable, and match codes split between successive PTY reads.
    sgr = re.compile(rb"\x1b\[[0-9;:]*m")

    def wait(text, timeout=8):
        if text in output:
            del output[:output.index(text) + len(text)]
            return
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if select.select([master], [], [], 0.1)[0]:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                output.extend(data)
                output[:] = sgr.sub(b"", output)
                if text in output:
                    del output[:output.index(text) + len(text)]
                    return
        raise AssertionError((text, proc.poll(), bytes(output[-1400:])))

    try:
        wait(b"Remote")
        wait(b"first-turn")
        os.write(master, b"second-turn\r")
        wait(b"http second-turn")
        os.write(master, b"permission\r")
        wait(b"Allow once")
        os.write(master, b"\r")
        wait(b"Edited 1 file")
        wait(b"permission ok")
        for _ in range(100):
            if (root / "outside-http.txt").read_text() == "allowed\n":
                break
            time.sleep(0.03)
        assert (root / "outside-http.txt").read_text() == "allowed\n"
        os.write(master, b"slow\r")
        wait(b"Thinking")
        os.write(master, b"\x1b")
        wait(b"cancelled")
        os.write(master, b"/detach\r")
        wait(b"\x1b[?1049l")
        proc.wait(timeout=6)
        assert proc.returncode == 0
        assert not (client_dir / ".niya").exists()
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=3)
        os.close(master)


def check_mid_turn_resync(binary, env):
    # A history gap can cover message_end while agent_end is still pending.
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_):
            pass

        def do_GET(self):
            data = {
                "/v1/capabilities": {"protocolVersion": 1, "features": ["updates"]},
                "/v1/sessions/s/snapshot": {
                    "session": {"instanceId": "i", "busy": self.server.started},
                    "eventId": 600, "turnId": "t", "dialogs": [],
                    "messages": [{"role": "assistant", "content": [{"type": "text", "text": "recovered"}]}]
                    if self.server.started else []},
                "/v1/sessions/s/prompt": {"eventId": 1, "turnId": "t"},
                "/v1/sessions/s/updates?after=1": {"resync": True},
                "/v1/sessions/s/updates?after=600": {
                    "events": [{"type": "agent_end", "exitCode": 0}], "cursor": 601, "latest": 601},
            }[self.path]
            payload = json.dumps(data).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            self.server.started = True
            self.do_GET()

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.started = False
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            proc = subprocess.run([binary, "connect", f"http://127.0.0.1:{server.server_port}",
                                   "--session", "s", "-p", "test"], env=dict(env, NIYA_HTTP_TOKEN="test"),
                                  text=True, capture_output=True, timeout=10)
            assert proc.returncode == 0 and proc.stdout.strip() == "recovered", proc
        finally:
            server.shutdown()


def main():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory() as tmp, Server(("127.0.0.1", 0), Provider) as provider:
        threading.Thread(target=provider.serve_forever, daemon=True).start()
        root = Path(tmp)
        workspace, agent, client_dir = (root / name for name in ("workspace", "agent", "client"))
        for folder in [workspace, agent, client_dir]:
            folder.mkdir()
        (root / "outside-http.txt").write_text("original\n")
        (agent / "models.json").write_text(json.dumps({"providers": {"local-test": {
            "baseUrl": f"http://127.0.0.1:{provider.server_port}/v1",
            "api": "openai-completions", "models": [{"id": "http"}]}}}))
        env = {k: v for k, v in os.environ.items() if k.upper() not in
               {"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NIYA_SESSION_DIR", "NIYA_HTTP_TOKEN"}}
        check_mid_turn_resync(binary, env)
        process = subprocess.Popen([binary, "serve", "--port", "0", "--print-ready", "--no-mcp",
                                    "--agent-dir", str(agent), "--model", "local-test/http", "--api-key", "local"],
                                   cwd=workspace, env=env, stdout=subprocess.PIPE, text=True)
        try:
            ready = json.loads(process.stdout.readline())
            url, token = ready["url"], ready["token"]
            port = int(url.rsplit(":", 1)[1])
            cmd = [binary, "connect", url]
            env.update(NIYA_HTTP_TOKEN=token, NIYA_AGENT_DIR=str(client_dir / ".niya"))

            def run(*args, code=0, key=token, stdin=None):
                result = subprocess.run([*cmd, *args], cwd=client_dir, env=dict(env, NIYA_HTTP_TOKEN=key),
                                        capture_output=True, input=stdin, text=True, timeout=15)
                assert token not in result.stdout + result.stderr
                assert result.returncode == code, result
                return result.stdout.strip()

            run("--list", code=1, key="invalid")
            run("--session", "../evil", "-p", "no", code=1)
            assert run("-p", "first-turn") == "http first-turn"
            sessions = json.loads(run("--list"))["sessions"]
            assert len(sessions) == 1, (sessions, list(agent.rglob("*.jsonl")), workspace, ready["workspace"])
            sid = sessions[0].get("sessionId", sessions[0].get("id"))
            assert sid, sessions
            # Isolate the denied turn so a PTY repaint cannot match its old
            # tool summary and stop draining output before approval is sent.
            rows = [json.loads(line) for line in run("-p", "permission", "--json").splitlines()]
            assert any(row["type"] == "dialog_resolved" and row["decision"] == "deny" for row in rows)
            assert rows[-1]["type"] == "agent_end"
            assert (root / "outside-http.txt").read_text() == "original\n"
            assert not (client_dir / ".niya").exists()
            assert run("-p", "--acp") == "http --acp"
            secret = root / "token"
            secret.write_text(token + "\n")
            assert run("--token-file", str(secret), key="", stdin="piped-turn") == "http piped-turn"
            image = root / "tiny.png"
            image.write_bytes(b"\x89PNG\r\n\x1a\n")
            assert run("--image", str(image)) == "image ok"
            burst = run("-p", "burst")
            assert burst == "x" * 540, (len(burst), burst[:40])
            if os.name == "posix":
                check_terminal(cmd, env, client_dir, root, url, sid)
                run("--session", sid, "--cwd", str(client_dir), "-p", "wrong-root", code=1)
                assert run("--session", sid, "--cwd", str(workspace), "-p", "attached") == "http attached"
                status, snap = request(port, "GET", f"/v1/sessions/{sid}/snapshot", token)
                assert status == 200 and not snap["session"]["busy"], snap
                assert "http second-turn" in json.dumps(snap)
            assert not provider.errors, provider.errors
        finally:
            provider.release.set()
            process.terminate()
            process.wait(timeout=10)
            provider.shutdown()
    print("Remote print, JSONL, history, dialogs and terminal checks OK")


if __name__ == "__main__":
    main()
