"""Exercise scrolling and streaming against the real fullscreen TUI."""

from base64 import b64decode, b64encode
import fcntl
import http.server
import json
import os
from pathlib import Path
import pty
import re
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import unicodedata


def _display_width(ch):
    if unicodedata.combining(ch):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1


def _strip_ansi(s):
    return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", s)


def _patch_row(old_bytes, col_1based, patch_bytes, erase_tail):
    if col_1based == 1 and erase_tail:
        return patch_bytes
    old_plain = _strip_ansi(old_bytes.decode("utf-8", errors="replace"))
    patch_plain = _strip_ansi(patch_bytes.decode("utf-8", errors="replace"))
    cells = []
    for ch in old_plain:
        w = _display_width(ch)
        if w == 0:
            if cells:
                cells[-1] += ch
        else:
            cells.append(ch)
            for _ in range(1, w):
                cells.append("")
    c = max(0, col_1based - 1)
    while len(cells) < c:
        cells.append(" ")
    if c < len(cells) and cells[c] == "" and c > 0:
        cells[c - 1] = " "
    for ch in patch_plain:
        w = _display_width(ch)
        if w == 0:
            if c > 0 and c - 1 < len(cells):
                cells[c - 1] += ch
            continue
        while len(cells) < c + w:
            cells.append(" ")
        cells[c] = ch
        for k in range(1, w):
            cells[c + k] = ""
        c += w
    if erase_tail:
        del cells[c:]
    elif c < len(cells) and cells[c] == "":
        cells[c] = " "
    return "".join(cells).encode("utf-8")


def read_repaints(master, marker=b"", stop_on_marker=False):
    output = bytearray()
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if not select.select([master], [], [], 0.08 if output else 0.5)[0]:
            if output.endswith(b"\x1b[?2026l") and marker in output:
                return output
            continue
        output.extend(os.read(master, 65536))
        if stop_on_marker and marker and marker in output and output.endswith(b"\x1b[?2026l"):
            return output
    raise AssertionError(f"Timed out waiting for TUI repaint {marker!r}: {output[-1000:]!r}")


def read_until(master, marker):
    output = bytearray()
    deadline = time.monotonic() + 5
    while marker not in output:
        remaining = max(0, deadline - time.monotonic())
        if not select.select([master], [], [], remaining)[0]:
            raise AssertionError(f"Timed out waiting for {marker!r}: {output[-1000:]!r}")
        output.extend(os.read(master, 65536))
    return output


def drag_copy(master, row, first, last, expected):
    os.write(master, f"\x1b[<0;{first};{row}M\x1b[<32;{last};{row}M".encode())
    preview = read_repaints(master, marker=b"\x1b[7m")
    assert b"\x1b[2J" not in preview
    os.write(master, f"\x1b[<0;{last};{row}m".encode())
    read_repaints(master, marker=b"\x1b]52;c;" + b64encode(expected.encode()) + b"\x07")


start_model = threading.Event()
resume_model = threading.Event()
unicode_prompt = "中文🙂"
activity_prompt = "Show tool activity"
model_shell_prompt = "Start a model background shell"
image_data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII="
send_next_thought = threading.Event()
finish_thought = threading.Event()
finish_image = threading.Event()
model_requests = []


class ModelServer(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def write_chunk(self, payload):
        self.wfile.write(f"{len(payload):x}\r\n".encode() + payload + b"\r\n")
        self.wfile.flush()

    def send_delta(self, delta, reason=None):
        choice = {"delta": delta, "finish_reason": reason}
        self.write_chunk(("data: " + json.dumps({"choices": [choice]}) + "\n\n").encode())

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        model_requests.append(request["messages"])
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        content = request["messages"][-1]["content"]
        if isinstance(content, list) and any(part["type"] == "image_url" for part in content):
            finish_image.wait(timeout=6)
            self.send_delta({"content": "Image received"}, "stop")
            self.write_chunk(b"data: [DONE]\n\n")
            self.write_chunk(b"")
            return
        if content == unicode_prompt:
            choice = {"delta": {"content": "echo:" + unicode_prompt}, "finish_reason": "stop"}
            self.write_chunk(("data: " + json.dumps({"choices": [choice]}) + "\n\n").encode())
            self.write_chunk(b"data: [DONE]\n\n")
            self.write_chunk(b"")
            return
        if content == model_shell_prompt:
            shell = "printf 'MODEL_%s\\n' READY; sleep 30"
            self.send_delta({"tool_calls": [
                {"index": 0, "id": "model-shell", "type": "function",
                 "function": {"name": "bash", "arguments": json.dumps({
                     "command": shell, "background": True})}}
            ]}, "tool_calls")
            self.write_chunk(b"data: [DONE]\n\n")
            self.write_chunk(b"")
            return
        if request["messages"][-1].get("tool_call_id") == "model-shell":
            self.send_delta({"content": "Background shell started"}, "stop")
            self.write_chunk(b"data: [DONE]\n\n")
            self.write_chunk(b"")
            return
        if any(msg["role"] == "user" and msg["content"] == activity_prompt for msg in request["messages"]):
            if request["messages"][-1]["role"] == "tool":
                self.send_delta({"content": "Activity complete"}, "stop")
            else:
                self.send_delta({"reasoning_content": "First thought"})
                send_next_thought.wait(timeout=6)
                self.send_delta({"reasoning_content": "\nChecking 中文🙂 next"})
                finish_thought.wait(timeout=6)
                calls = [
                    ("read", {"path": "first.txt"}),
                    ("read", {"path": "second.txt"}),
                    ("bash", {"command": "printf command-output"}),
                    ("bash", {"command": "cat first.txt"}),
                    ("edit", {"path": "second.txt",
                              "edits": [{"oldText": "second file", "newText": "new text"}]}),
                    ("bash", {"command": "false"}),
                ]
                self.send_delta({"tool_calls": [
                    {"index": i, "id": f"activity-{i}", "type": "function",
                     "function": {"name": name, "arguments": json.dumps(args)}}
                    for i, (name, args) in enumerate(calls)
                ]}, "tool_calls")
            self.write_chunk(b"data: [DONE]\n\n")
            self.write_chunk(b"")
            return
        # The PTY driver bounds each read and releases both gates in finally.
        # A separate timer here can end the turn before the driver queues !!.
        start_model.wait()
        for i in range(120):
            text = {59: "STREAM_HOLD", 119: "STREAM_DONE"}.get(i, f"Streaming chunk {i:03d}\n\n")
            choice = {"delta": {"content": text}, "finish_reason": "stop" if i == 119 else None}
            self.write_chunk(("data: " + json.dumps({"choices": [choice]}) + "\n\n").encode())
            if i == 59:
                resume_model.wait()
            else:
                time.sleep(0.002)
        usage = {"choices": [], "usage": {"prompt_tokens": 20, "completion_tokens": 7, "total_tokens": 27}}
        self.write_chunk(("data: " + json.dumps(usage) + "\n\n").encode())
        self.write_chunk(b"data: [DONE]\n\n")
        self.write_chunk(b"")


def apply_repaints(screen, output):
    commands = rb"\x1b\[(?:(\d+);(\d+)H(.*?)(\x1b\[K)?(?=\x1b\[(?:\d+;\d+H|\d+;\d+r|\?7h|\?2026l)|\Z)|(\d+);(\d+)r\x1b\[(\d+)([ST])\x1b\[r)"
    for row, col, text, erase, start, end, distance, direction in re.findall(commands, output):
        if row:
            r = int(row)
            c = int(col)
            screen[r] = _patch_row(screen.get(r, b""), c, text, bool(erase))
        else:
            rows = range(int(start), int(end) + 1)
            amount = int(distance) * (1 if direction == b"S" else -1)
            shifted = {i: screen.get(i + amount, b"") if i + amount in rows else b"" for i in rows}
            screen.update(shifted)


with tempfile.TemporaryDirectory(prefix="niya-scroll-") as tmp, \
        http.server.ThreadingHTTPServer(("127.0.0.1", 0), ModelServer) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    root = Path(tmp)
    agent_dir = root / "agent"
    agent_dir.mkdir()
    (agent_dir / "settings.json").write_text(json.dumps({"permissions": {"ask": ["read(ask.png)"]}}))
    (agent_dir / "models.json").write_text(json.dumps({"providers": {"local-test": {
        "api": "openai-completions", "apiKey": "test",
        "baseUrl": f"http://127.0.0.1:{server.server_port}/v1", "models": [{"id": "stream", "contextWindow": 6000}],
    }}}), encoding="utf-8")
    session = root / "session.jsonl"
    history = "\n\n".join(f"History line {i:03d}" for i in range(100))
    history += "\n\n```text\n" + "\t" * 15 + "Indented code\n```\n\nLatest reply"
    records = [
        {"type": "session", "version": 3, "id": "scroll", "cwd": tmp},
        {"type": "message", "id": "reply", "parentId": None,
         "message": {"role": "assistant", "content": history, "usage": {"input": 4, "output": 3}}},
    ]
    session.write_text("".join(json.dumps(record) + "\n" for record in records), encoding="utf-8")

    workspace = root / "workspace"
    workspace.mkdir()
    (workspace / "second.txt").write_text("second file\n")
    git = shutil.which("git")
    if git:
        def git_run(*args):
            subprocess.run([git, *args], cwd=workspace, check=True, capture_output=True)

        git_run("init", "-q")
        (workspace / "tracked.txt").write_text("base\n")
        (workspace / ".gitignore").write_text("ignored.txt\nallow-shell-finish\n")
        git_run("add", ".")
        git_run("-c", "user.name=Niya Test", "-c", "user.email=niya@example.invalid",
                "-c", "commit.gpgsign=false", "-c", "core.hooksPath=" + os.devnull,
                "commit", "-qm", "Initial commit")
        (workspace / "tracked.txt").write_text("staged-content\n")
        git_run("add", "tracked.txt")
        (workspace / "tracked.txt").write_text("unstaged-content\n")
        (workspace / "新 file.txt").write_text("untracked-content\n")
        (workspace / "ignored.txt").write_text("ignored-content\n")

    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 20, 80, 0, 0))
    env = {**os.environ, "TERM": "xterm-256color", "NO_COLOR": "1", "NIYA_PROGRAM_STATUS": "0"}
    env.pop("REX_BLOCK", None)
    env.pop("HTTPS_PROXY", None)
    env.pop("HTTP_PROXY", None)
    shell = shutil.which("zsh") or shutil.which("bash")
    if shell:
        env.update(HOME=tmp, ZDOTDIR=tmp, SHELL=shell)
        (root / (".zshrc" if Path(shell).name == "zsh" else ".bashrc")).write_text(
            'echo shell-startup-log\nalias ll=\'printf "%s\\n" shell-alias-ran\'\n')
    mock_bin = root / "bin"
    mock_bin.mkdir()
    for utility in ("pbcopy", "wl-copy", "xclip", "xsel"):
        executable = mock_bin / utility
        executable.write_text("#!/bin/sh\n/bin/cat >/dev/null\n")
        executable.chmod(0o755)
    env["PATH"] = str(mock_bin) + os.pathsep + env["PATH"]
    command = [sys.argv[1], "--no-session", "--no-mcp", "--tools", "read,bash,edit", "--agent-dir", str(agent_dir),
               "--model", "local-test/stream", "--session", str(session)]
    process = subprocess.Popen(command, cwd=workspace, env=env, stdin=slave, stdout=slave, stderr=slave)
    try:
        initial = read_repaints(master)
        bottom = {}
        apply_repaints(bottom, initial)
        assert b"Latest reply" in initial and len(bottom) == 20
        assert b"\t" not in initial
        assert "↑4 ↓3 tok".encode() in bottom[20]

        history_row, history_line = next((row, text) for row, text in bottom.items() if b"Latest reply" in text)
        first = history_line.index(b"Latest reply") + 1
        drag_copy(master, history_row, first, first + len("Latest reply") - 1, "Latest reply")
        # One motion report must keep scrolling while held at either edge.
        # Release after the anchor has moved off screen, then inspect OSC 52.
        def edge_copy(start_row, start_col, edge_row, edge_col, frames):
            os.write(master, f"\x1b[<0;{start_col};{start_row}M\x1b[<32;{edge_col};{edge_row}M".encode())
            output = bytearray()
            deadline = time.monotonic() + 6
            while output.count(b"\x1b[?2026l") < frames:
                assert time.monotonic() < deadline and select.select([master], [], [], 1)[0], output[-200:]
                output.extend(os.read(master, 65536))
            os.write(master, f"\x1b[<0;{edge_col};{edge_row}m".encode())
            release = read_repaints(master, marker=b"\x1b]52;c;")
            match = re.search(rb"\x1b]52;c;([^\x07]*)\x07", release)
            assert match and b"\x1b[2J" not in output
            copied = b64decode(match[1])
            assert b"lines above" not in copied and b"Ask anything" not in copied
            numbers = list(map(int, re.findall(rb"History line (\d+)", copied)))
            assert len(numbers) >= 8 and numbers == list(range(numbers[0], numbers[-1] + 1)), copied
            assert not select.select([master], [], [], 0.2)[0]
            return output + release, copied

        up, copied = edge_copy(history_row, first + len("Latest reply") - 1, 1, 1, 24)
        assert copied.endswith(b"Latest reply")
        held = bottom.copy()
        apply_repaints(held, up)
        start_row = next(r for r in sorted(held) if r > 1 and b"History line" in held[r])
        start_text = held[start_row].strip()
        _, copied = edge_copy(start_row, 1, 20, 79, 19)
        assert copied.lstrip().startswith(start_text)
        os.write(master, b"\x1b[<65;20;5M" * 12)
        # Force a repaint even if the downward drag already reached the bottom.
        os.write(master, b"\x0c")
        read_repaints(master, marker=b"Latest reply")
        os.write(master, "中文 draft".encode())
        read_repaints(master, marker=b"draft")
        drag_copy(master, 18, 3, 12, "中文 draft")
        os.write(master, b"\x15")
        read_repaints(master, marker=b"Ask anything")

        os.write(master, b"\x1b[<64;20;5M" * 12)
        up = read_repaints(master)
        assert up.count(b"\x1b[?2026h") == 1, up
        scrolled = bottom.copy()
        apply_repaints(scrolled, up)
        assert scrolled != bottom

        os.write(master, b"\x1b[<65;20;5M" * 18)
        down = read_repaints(master)
        assert down.count(b"\x1b[?2026h") == 1, down
        assert b"\x1b[2J" not in down and b"\t" not in down
        apply_repaints(scrolled, down)
        assert scrolled == bottom

        # A single wheel report that reaches the bottom must preserve the title
        # row and shift the existing body instead of rewriting the whole page.
        os.write(master, b"\x1b[<68;20;5M")  # Shift + vertical wheel up.
        up = read_repaints(master)
        assert b"lines above" in up
        apply_repaints(scrolled, up)
        assert scrolled[1] != bottom[1]
        os.write(master, b"\x1b[<81;20;5M")  # Ctrl + vertical wheel down.
        last = read_repaints(master)
        assert b"\x1b[2;16r\x1b[3S\x1b[r" in last, last
        assert b"lines above" in last
        assert len(re.findall(rb"\x1b\[\d+;\d+H", last)) <= 4, last
        apply_repaints(scrolled, last)
        assert scrolled == bottom

        # A diagonal touchpad gesture can mix downward and horizontal reports
        # at the bottom. Each arrives far enough apart to get its own frame.
        for report in (b"65M", b"66M", b"65M", b"67M", b"70M", b"83M", b"64m"):
            os.write(master, b"\x1b[<" + report[:-1] + b";20;5" + report[-1:])
            assert not select.select([master], [], [], 0.15)[0], report

        # A regular key directly behind the reports still reaches the editor.
        os.write(master, b"\x1b[<65;20;5M" * 3 + b"Z")
        typed = read_repaints(master)
        assert re.search(rb"\x1b\[18;\d+H[^\x1b]*Z", typed), typed
        os.write(master, b"\x0c")
        refresh = read_repaints(master)
        assert b"\x1b[2J" not in refresh and b"Latest reply" in refresh

        os.write(master, b"\x15!")
        shell_mode = read_repaints(master, marker=b"Bash")
        assert b"\x1b[2J" not in shell_mode
        os.write(master, b"!")
        read_repaints(master, marker=b"Local only")
        os.write(master, b"\x1b")
        read_repaints(master, marker=b"Ask anything")

        if shell:
            os.write(master, b"!ll\r")
            shell_alias = read_repaints(master, marker=b"shell-alias-ran")
            assert b"shell-startup-log" not in shell_alias

        os.write(master, b"\x15!printf 'clear-before\\033[2Jclear-after\\n'\r")
        shell_result = read_repaints(master, marker=b"clear-beforeclear-after")
        assert b"\x1b[2J" not in shell_result
        os.write(master, b"\x1b[<64;20;5M" * 12)
        read_repaints(master)
        os.write(master, b"\x1b[<65;20;5M" * 12)
        shell_replay = read_repaints(master, marker=b"clear-beforeclear-after")
        assert b"\x1b[2J" not in shell_replay

        os.write(master, b"\x12clear-before")
        searched = read_repaints(master, marker=b"clear-before")
        search_screen = {}
        apply_repaints(search_screen, searched)
        assert b"History search" in searched
        assert b"1/1" in search_screen[15] and b"!printf" in search_screen[15], search_screen[15]
        os.write(master, b"\r")
        recalled = read_repaints(master, marker=b"Bash")
        assert b"Running shell" not in recalled, recalled
        os.write(master, b"\x1b")
        read_repaints(master, marker=b"Ask anything")

        os.write(master, b"!!printf 'stream-%s\\npartial-%s' shell-first row-start; "
                         b"while [ ! -f allow-shell-finish ]; do sleep 0.05; done; printf '%s\\n' '-done'\r")
        progress = read_repaints(master, marker=b"partial-row-start")
        assert b"stream-shell-first" in progress and b"partial-row-start-done" not in progress
        assert b"\x1b[2J" not in progress and b"shell-startup-log" not in progress
        (workspace / "allow-shell-finish").touch()
        completed = read_repaints(master, marker=b"-done")
        shell_screen = {}
        apply_repaints(shell_screen, progress)
        apply_repaints(shell_screen, completed)
        assert any(b"partial-row-start-done" in row for row in shell_screen.values()), shell_screen
        assert b"\x1b[2J" not in completed

        os.write(master, b"\x1b[200~" + b"Start response " * 32 + b"\x1b[201~\r")
        live_screen = bottom.copy()
        waiting = read_repaints(master, marker=b"Thinking (0s", stop_on_marker=True)
        apply_repaints(live_screen, waiting)
        assert b"Thinking (0s" in live_screen[16] and b"Esc to interrupt" in live_screen[16]
        assert b"Type a message" in live_screen[18]
        assert all("❯".encode() not in row for row in live_screen.values())
        assert "↑4 ↓3 tok".encode() in live_screen[20]
        before = int(re.search(rb"ctx (\d+)%", bottom[20])[1])
        after = int(re.search(rb"ctx (\d+)%", live_screen[20])[1])
        assert after > before

        tick = read_repaints(master, marker=b"Thinking (1", stop_on_marker=True)
        assert set(re.findall(rb"\x1b\[(\d+);\d+H", tick)) == {b"16"}, tick
        assert sum(mark.encode() in tick for mark in "⣾⣷⣯⣟⡿⢿⣻⣽") >= 2
        apply_repaints(live_screen, tick)
        assert b"Thinking (1s" in live_screen[16], live_screen[16]
        start_model.set()

        first = read_repaints(master, marker=b"STREAM_HOLD")
        apply_repaints(live_screen, first)
        os.write(master, b"\x1b[<64;20;5M")
        apply_repaints(live_screen, read_repaints(master, marker=b"End"))
        os.write(master, b"\x1b[<65;20;5M")
        apply_repaints(live_screen, read_repaints(master, marker=b"lines above"))
        assert any(b"STREAM_HOLD" in row for row in live_screen.values())
        os.write(master, b"\x12invalid-history-query")
        read_repaints(master, marker=b"No matching history")
        os.write(master, b"\x1b")
        read_repaints(master, marker=b"Type a message")
        os.write(master, b"!!printf 'queued-%s\\n' 'shell-done'\r")
        read_repaints(master, marker=b"Queued: !!printf", stop_on_marker=True)
        resume_model.set()
        final = read_repaints(master, marker=b"queued-shell-done")
        apply_repaints(live_screen, final)
        assert any(b"STREAM_DONE" in row for row in live_screen.values())
        assert b"Generating" not in live_screen[16]
        assert "↑24 ↓10 tok".encode() in live_screen[20]
        assert len(model_requests) == 1
        frames = (first + final).count(b"\x1b[?2026h")
        # The mock sends 120 deltas. Fewer frames than deltas proves chunk
        # coalescing; the old fixed limit of 60 was tuned on a fast laptop and
        # failed on slower macOS CI runners.
        assert frames < 120, frames

        # Search locates text that is older than the viewport and beyond the
        # model's active output. Closing the selector must restore the editor.
        os.write(master, b"/search HISTORY LINE 011\r")
        matches = read_repaints(master, marker=b"Search conversation")
        assert b"History line 011" in matches and b"No matching entries" not in matches
        os.write(master, b"\r")
        jumped = read_repaints(master, marker=b"History line 011")
        assert b"Latest reply" not in jumped and b"\x1b[2J" not in jumped
        if git:
            os.write(master, b"/diff\r")
            diff_start = read_repaints(master, marker=b"Workspace diff")
            assert b"Staged changes" in diff_start and b"\x1b[2J" not in diff_start
            os.write(master, b"\x1b[F")
            diff_end = read_repaints(master, marker=b"+untracked-content")
            assert b"Untracked files" in diff_end and b"\x1b[2J" not in diff_end
        assert len(model_requests) == 1

        (workspace / "first.txt").write_text("first file\n")
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 80, 0, 0))
        read_repaints(master, marker=b"\x1b[2J")
        os.write(master, b"\x1b[F")
        os.write(master, activity_prompt.encode() + b"\r")
        thought = read_repaints(master, marker=b"First thought", stop_on_marker=True)
        activity_screen = {}
        apply_repaints(activity_screen, thought)
        thought_row = next(row for row in activity_screen if b"Thought for" in activity_screen[row])
        duration = rb"Thought for ([\d.]+)s"
        first_time = float(re.search(duration, activity_screen[thought_row])[1])
        elapsed = read_repaints(master, marker=f"\x1b[{thought_row};".encode(), stop_on_marker=True)
        assert set(re.findall(rb"\x1b\[(\d+);\d+H", elapsed)) == {str(thought_row).encode()}, elapsed
        apply_repaints(activity_screen, elapsed)
        assert float(re.search(duration, activity_screen[thought_row])[1]) > first_time
        send_next_thought.set()
        excerpt = "Checking 中文🙂 next".encode()
        update = read_repaints(master, marker=excerpt, stop_on_marker=True)
        assert set(re.findall(rb"\x1b\[(\d+);\d+H", update)) == {str(thought_row).encode()}, update
        assert b"\x1b[2J" not in update
        finish_thought.set()
        if not git:
            read_repaints(master, marker=b"Allow once")
            os.write(master, b"1")
        completed = read_repaints(master, marker=b"Activity complete")
        apply_repaints(activity_screen, completed)
        collapsed = b"\n".join(activity_screen.values())
        for heading in (b"Thought for", b"Explored 2 files (first.txt, second.txt)",
                        b"Ran 2 commands", b"Edited 1 file (second.txt)", b"Ran (false) failed"):
            assert heading in collapsed, collapsed
        assert b"first file" not in collapsed and b"+new text" not in collapsed
        assert (workspace / "second.txt").read_text() == "new text\n"
        os.write(master, b"/expand all\r")
        expanded = read_repaints(master, marker=b"+new text")
        assert b"Ctrl+O to collapse" in expanded and b"command-output" in expanded
        # Expanding with the keyboard can be undone with the same Ctrl+O binding.
        os.write(master, b"\x0f")
        toggled = read_repaints(master, marker=b"Edited 1 file (second.txt)")
        assert b"Ctrl+O to expand" in toggled and b"+new text" not in toggled
        os.write(master, b"\x0f")
        assert b"Ctrl+O to collapse" in read_repaints(master, marker=b"+new text")

        # A mixed paste stays editable. An all-image paste accepts multiple
        # paths, including shell-escaped spaces and quoted Unicode paths.
        first = workspace / "new capture.png"
        second = workspace / "中文截图.png"
        for attachment in (first, second):
            attachment.write_bytes(b64decode(image_data))
        paste_start, paste_end = b"\x1b[200~", b"\x1b[201~"
        os.write(master, f'"{workspace / "second.txt"}"\x1b[D!'.encode())
        inserted = read_repaints(master, marker='!▏"'.encode())
        insert_screen = {}
        apply_repaints(insert_screen, inserted)
        assert any('second.txt!▏"'.encode() in row for row in insert_screen.values()), insert_screen
        os.write(master, b"\x01\x0b")
        read_repaints(master, marker=b"Ask anything")
        os.write(master, paste_start + f'"{second}" and text'.encode() + paste_end)
        read_repaints(master, marker=b"and text")
        os.write(master, b"\x15")
        read_repaints(master, marker=b"Ask anything")
        escaped = str(first).replace(" ", r"\ ")
        os.write(master, paste_start + f'{escaped} "{second}" '.encode() + paste_end)
        attached = read_repaints(master, marker=b"2 images attached")
        assert str(workspace).encode() not in attached and b"\x1b[2J" not in attached
        os.write(master, b"\x0f")
        details = read_repaints(master, marker="中文截图.png".encode())
        assert b"new capture.png" in details and b"Del remove" in details
        os.write(master, b"\x1b[B")
        moved_sel = read_repaints(master, marker="▸".encode())
        sel_screen = {}
        apply_repaints(sel_screen, details)
        apply_repaints(sel_screen, moved_sel)
        assert any("▸ 中文截图.png".encode() in row for row in sel_screen.values()), sel_screen
        os.write(master, b"\x1b[3~")
        read_repaints(master, marker=b"1 image attached")
        os.write(master, b"\x0f")
        read_repaints(master, marker=b"new capture.png")
        first.unlink()
        os.write(master, b"\r")
        read_repaints(master, marker=b"Thinking")
        # Drop another image while the model request is in progress. Permission
        # prompts for draft input must stay on the terminal thread.
        ask = workspace / "ask.png"
        ask.write_bytes(b64decode(image_data))
        os.write(master, f'"{ask}"'.encode())
        read_until(master, b"Allow once")
        os.write(master, b"1")
        read_repaints(master, marker=b"ask.png (")
        finish_image.set()
        read_repaints(master, marker=b"Image received")
        parts = model_requests[-1][-1]["content"]
        assert [part["image_url"]["url"] for part in parts if part["type"] == "image_url"] == [
            "data:image/png;base64," + image_data
        ]
        assert all(not part["text"] for part in parts if part["type"] == "text")
        os.write(master, b"/paste clear\r")
        read_repaints(master, marker=b"Cleared draft images")
        # Run the user and model jobs concurrently, inspect their live logs,
        # cancel one, and let the other finish without leaving the task panel.
        os.write(master, b"/tasks run printf 'MANUAL_%s\\n' READY; "
                         b"while [ ! -f shell-finish ]; do sleep 0.05; done; "
                         b"printf 'MANUAL_%s\\n' DONE; exit 4\r")
        started = read_repaints(master, marker=b"Started shell task #1")
        assert b"1 bg" in started and b"\x1b[2J" not in started
        os.write(master, model_shell_prompt.encode() + b"\r")
        read_repaints(master, marker=b"Background shell started")
        os.write(master, b"/tasks\r")
        panel = read_repaints(master, marker=b"#2  running")
        assert b"#1  running" in panel and b"#2  running" in panel and b"\x1b[2J" not in panel
        os.write(master, b"\r")
        read_repaints(master, marker=b"MODEL_READY")
        os.write(master, b"p")
        copied_path = read_repaints(master, marker=b"Log path copied")
        match = re.search(rb"\x1b]52;c;([^\x07]*)\x07", copied_path)
        assert match and Path(os.fsdecode(b64decode(match[1]))).read_text() == "MODEL_READY\n"
        os.write(master, b"x")
        read_repaints(master, marker=b"cancelled", stop_on_marker=True)
        os.write(master, b"\x1b")
        read_repaints(master, marker=b"Enter output")
        os.write(master, b"\x1b[B\r")
        read_repaints(master, marker=b"MANUAL_READY")
        (workspace / "shell-finish").touch()
        done = read_repaints(master, marker=b"MANUAL_DONE")
        assert b"exit 4" in done and b"\x1b[2J" not in done
        os.write(master, b"\x1b")
        read_repaints(master, marker=b"Enter output")
        os.write(master, b"\x1b")
        read_repaints(master, marker=b"Ask anything")
    finally:
        start_model.set()
        resume_model.set()
        send_next_thought.set()
        finish_thought.set()
        finish_image.set()
        process.terminate()
        process.wait(timeout=5)
        os.close(master)
        os.close(slave)

    # Terminal sessions with no alternate screen must still accept a Unicode prompt.
    for term, explicit in ((None, False), ("dumb", False), ("xterm-256color", True)):
        fallback_env = env.copy()
        fallback_env.pop("TERM")
        if term is not None:
            fallback_env["TERM"] = term
        master, slave = pty.openpty()
        args = command + (["--no-alt-screen"] if explicit else [])
        process = subprocess.Popen(args, cwd=workspace if explicit else root, env=fallback_env,
                                   stdin=slave, stdout=slave, stderr=slave)
        try:
            if term != "dumb":
                shown = read_repaints(master, marker=b"Ask anything")
                assert b"\x1b[?1049h" not in shown and b"\x1b[?1002h" not in shown
                if explicit:
                    if git:
                        os.write(master, b"/diff\r")
                        diff = read_repaints(master, marker=b"+untracked-content")
                        for heading in (b"Staged changes", b"Unstaged changes", b"Untracked files"):
                            assert heading in diff
                        assert b"+staged-content" in diff and b"+unstaged-content" in diff
                        assert "新 file.txt".encode() in diff
                        assert b"ignored.txt" not in diff and b"\x1b[?1049h" not in diff
                    os.write(master, b"/session\r")
                    report = read_repaints(master, marker=b"Ask anything")
                    assert b"Session ID" in report and b"\x1b[?1049h" not in report
                    os.write(master, b"\x12/session")
                    search = read_repaints(master, marker=b"History search")
                    assert b"1/" in search
                    os.write(master, b"\x1b")
                    read_repaints(master, marker=b"Ask anything")
                os.write(master, b"!echo public-fallback\r")
                read_repaints(master, marker=b"Ask anything")
                os.write(master, b"!!echo private-fallback\r")
                read_repaints(master, marker=b"Ask anything")
                os.write(master, unicode_prompt.encode() + b"\r")
                output = read_repaints(master, marker=b"Ask anything")
            else:
                shown = read_until(master, b"niya> ")
                os.write(master, b"/search History line 011\r")
                search_output = read_until(master, b"niya> ")
                assert b"Conversation match" in search_output and b"History line 010" in search_output
                os.write(master, b"!echo public-fallback\r")
                shell_output = read_until(master, b"niya> ")
                assert b"  public-fallback" in shell_output
                os.write(master, b"!!echo private-fallback\r")
                shell_output = read_until(master, b"niya> ")
                assert b"  private-fallback" in shell_output
                os.write(master, unicode_prompt.encode() + b"\r")
                output = read_until(master, b"niya> ")
                assert b"\x1b[" not in shown + output
            assert ("echo:" + unicode_prompt).encode() in output
            request = json.dumps(model_requests[-1])
            assert "public-fallback" in request and "private-fallback" not in request
            os.write(master, b"/quit\r")
            submitted = b"  /quit\r\n" if term != "dumb" else b"/quit\r\n"
            read_until(master, submitted)
            assert process.wait(timeout=5) == 0
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
            os.close(master)
            os.close(slave)
    server.shutdown()
