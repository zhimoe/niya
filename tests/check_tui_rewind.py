"""Exercise /rewind against the real fullscreen TUI.

Usage:
    python3 tests/check_tui_rewind.py ./niya
"""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time


def read_until(master, marker, timeout=10):
    output = bytearray()
    deadline = time.monotonic() + timeout
    while marker not in output:
        remaining = max(0, deadline - time.monotonic())
        if not select.select([master], [], [], remaining)[0]:
            raise AssertionError(f"Timed out waiting for {marker!r}: {output[-2000:]!r}")
        output.extend(os.read(master, 65536))
    return output


def main():
    binary = sys.argv[1]
    with tempfile.TemporaryDirectory(prefix="niya-tui-rewind-") as tmp:
        root = Path(tmp)
        workspace = root / "workspace"
        workspace.mkdir()
        agent_dir = root / "agent"
        agent_dir.mkdir()
        (agent_dir / "models.json").write_text(json.dumps({
            "providers": {
                "local-test": {
                    "api": "openai-completions",
                    "apiKey": "test",
                    "baseUrl": "http://127.0.0.1:9/v1",
                    "models": [{"id": "stream", "contextWindow": 6000}],
                }
            }
        }), encoding="utf-8")

        after = "hello from niya\n"
        digest = hashlib.sha256(after.encode()).hexdigest()
        target = workspace / "a.txt"
        target.write_text(after, encoding="utf-8")

        session = root / "session.jsonl"
        records = [
            {"type": "session", "version": 3, "id": "rewind-tui", "cwd": str(workspace)},
            {"type": "message", "id": "u1", "parentId": None,
             "timestamp": "2026-12-01T00:00:00Z",
             "message": {"role": "user", "content": "start", "timestamp": 1}},
            {"type": "message", "id": "t1", "parentId": "u1",
             "timestamp": "2026-12-01T00:00:01Z",
             "message": {"role": "toolResult", "toolCallId": "call_1", "toolName": "write",
                         "content": [{"type": "text", "text": "ok"}], "isError": False,
                         "timestamp": 2}},
        ]
        session.write_text("".join(json.dumps(record) + "\n" for record in records),
                           encoding="utf-8")

        sidecar = Path(str(session) + ".files")
        (sidecar / "blobs").mkdir(parents=True)
        (sidecar / "blobs" / digest).write_text(after, encoding="utf-8")
        index = {
            "version": 1, "entryId": "t1", "toolCallId": "call_1", "tool": "write",
            "path": str(target), "rel": "a.txt", "before": None, "after": digest,
            "existedBefore": False, "existedAfter": True, "mode": 0,
            "bytes": len(after.encode()), "outside": False,
            "ts": "2026-12-01T00:00:01Z",
        }
        (sidecar / "index.jsonl").write_text(json.dumps(index) + "\n", encoding="utf-8")

        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        env = {**os.environ, "TERM": "xterm-256color", "NO_COLOR": "1"}
        env.pop("HTTPS_PROXY", None)
        env.pop("HTTP_PROXY", None)
        command = [binary, "--session", str(session), "--agent-dir", str(agent_dir),
                   "--model", "local-test/stream", "--no-mcp"]
        process = subprocess.Popen(command, cwd=workspace, env=env,
                                   stdin=slave, stdout=slave, stderr=slave)
        try:
            read_until(master, b"start")
            time.sleep(0.3)
            os.write(master, b"/rewind u1\r")
            read_until(master, b"Move the conversation branch")
            os.write(master, b"\r")
            output = read_until(master, b"Rewound to")
            assert b"Rewound to" in output
            assert not target.exists(), "rewind should delete the file created after u1"
            os.write(master, b"/shell printf 'APPROVED_%s' READY # .env\r")
            guard = read_until(master, b"Allow once")
            assert b"\x1b[?1049l" in guard, "shell must leave the alternate screen"
            os.write(master, b"\r")
            shell_output = read_until(master, b"APPROVED_READY")
            if b"Ask anything" not in shell_output:
                read_until(master, b"Ask anything")
            os.write(master, b"/quit\r")
            process.wait(timeout=5)
            flags = termios.tcgetattr(slave)[3]
            assert flags & termios.ICANON and flags & termios.ECHO
            print("TUI /rewind and approved /shell OK")
        finally:
            try:
                process.terminate()
                process.wait(timeout=5)
            except Exception:
                process.kill()
                process.wait(timeout=5)
            finally:
                os.close(master)
                os.close(slave)

        master, slave = pty.openpty()
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
            with subprocess.Popen(command, cwd=workspace, env=env, stdin=slave,
                                  stdout=slave, stderr=slave) as process:
                try:
                    read_until(master, b"Ask anything")
                    assert not termios.tcgetattr(slave)[3] & termios.ICANON
                    process.send_signal(signal.SIGHUP)
                    process.wait(timeout=5)
                    flags = termios.tcgetattr(slave)[3]
                    assert flags & termios.ICANON and flags & termios.ECHO
                    print("TUI SIGHUP recovery OK")
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait(timeout=5)
        finally:
            os.close(master)
            os.close(slave)


if __name__ == "__main__":
    main()
