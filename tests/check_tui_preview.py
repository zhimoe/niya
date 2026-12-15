"""Exercise clickable file links and the in-TUI preview pane against the fullscreen TUI."""

import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unicodedata


def _display_width(ch):
    if unicodedata.combining(ch):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1


def _strip_ansi(s):
    s = re.sub(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", "", s)
    return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", s)


def _patch_row(old_bytes, col_1based, patch_bytes, erase_tail):
    if col_1based == 1 and erase_tail:
        return _strip_ansi(patch_bytes.decode("utf-8", errors="replace")).encode("utf-8")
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


def read_repaints(master, marker=b""):
    output = bytearray()
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        if not select.select([master], [], [], 0.08 if output else 0.5)[0]:
            if output.endswith(b"\x1b[?2026l") and marker in output:
                return output
            continue
        output.extend(os.read(master, 65536))
        if marker in output and output.endswith(b"\x1b[?2026l"):
            return output
    raise AssertionError(f"Timed out waiting for TUI repaint {marker!r}: {output[-1000:]!r}")


def screen_plain(screen):
    return "\n".join(screen.get(row, b"").decode("utf-8", errors="replace") for row in sorted(screen))


def find_link(screen, needle="src/demo.nim:3"):
    for row in sorted(screen):
        text = screen[row].decode("utf-8", errors="replace")
        idx = text.find(needle)
        if idx >= 0:
            col = sum(_display_width(ch) for ch in text[:idx]) + 1
            return row, col
    raise AssertionError(f"{needle!r} not visible in screen:\n{screen_plain(screen)}")


def click(master, row, col):
    os.write(master, f"\x1b[<0;{col};{row}M\x1b[<0;{col};{row}m".encode())


with tempfile.TemporaryDirectory(prefix="niya-preview-") as tmp:
    root = Path(tmp)
    agent_dir = root / "agent"
    agent_dir.mkdir()
    (agent_dir / "models.json").write_text(json.dumps({"providers": {"local-test": {
        "api": "openai-completions", "apiKey": "test",
        "baseUrl": "http://127.0.0.1:9/v1", "models": [{"id": "stream", "contextWindow": 6000}],
    }}}), encoding="utf-8")
    workspace = root / "workspace"
    (workspace / "src").mkdir(parents=True)
    lines = [f"content-{i:03d}" for i in range(1, 81)]
    lines[2] = "line three target"
    (workspace / "src" / "demo.nim").write_text("\n".join(lines) + "\n", encoding="utf-8")
    session = root / "session.jsonl"
    records = [
        {"type": "session", "version": 3, "id": "preview", "cwd": tmp},
        {"type": "message", "id": "reply", "parentId": None,
         "message": {"role": "assistant",
                     "content": "See `src/demo.nim:3` for details.\n\nTail line",
                     "usage": {"input": 4, "output": 3}}},
    ]
    session.write_text("".join(json.dumps(record) + "\n" for record in records), encoding="utf-8")

    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 132, 0, 0))
    env = {**os.environ, "TERM": "xterm-256color", "NO_COLOR": "1", "NIYA_PROGRAM_STATUS": "0"}
    env.pop("REX_BLOCK", None)
    env.pop("HTTPS_PROXY", None)
    env.pop("HTTP_PROXY", None)
    env.update(HOME=tmp, ZDOTDIR=tmp)
    command = [sys.argv[1], "--no-session", "--no-mcp", "--tools", "read", "--agent-dir", str(agent_dir),
               "--model", "local-test/stream", "--session", str(session)]
    process = subprocess.Popen(command, cwd=workspace, env=env, stdin=slave, stdout=slave, stderr=slave)
    try:
        initial = read_repaints(master)
        screen = {}
        apply_repaints(screen, initial)
        link_row, link_col = find_link(screen)
        click(master, link_row, link_col)
        opened = read_repaints(master, marker="← back".encode())
        assert b"\x1b[2J" not in opened
        apply_repaints(screen, opened)
        plain = screen_plain(screen)
        assert "src/demo.nim:3" in plain and "line three target" in plain, plain
        assert "│" in plain, plain
        assert "content-001" in plain, plain

        # Wheel over the right preview pane scrolls the file, not the transcript.
        os.write(master, b"\x1b[<65;100;10M")
        scrolled = read_repaints(master, marker=b"content-031")
        apply_repaints(screen, scrolled)
        plain = screen_plain(screen)
        assert "content-031" in plain and "content-001" not in plain, plain
        os.write(master, b"\x1b[<64;100;10M")
        unscrolled = read_repaints(master, marker=b"content-001")
        apply_repaints(screen, unscrolled)
        plain = screen_plain(screen)
        assert "content-001" in plain and "content-031" not in plain, plain

        # Escape closes the preview and restores the ordinary full-width transcript.
        os.write(master, b"\x1b")
        closed = read_repaints(master)
        apply_repaints(screen, closed)
        plain = screen_plain(screen)
        assert "← back" not in plain and "content-001" not in plain, plain
        assert "See src/demo.nim:3 for details." in plain, plain

        # Narrow terminals fall back to a full-width preview above the dock.
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        screen = {}
        resized = read_repaints(master, marker=b"\x1b[2J")
        apply_repaints(screen, resized)
        link_row, link_col = find_link(screen)
        click(master, link_row, link_col)
        opened = read_repaints(master, marker="← back".encode())
        apply_repaints(screen, opened)
        plain = screen_plain(screen)
        assert "line three target" in plain and "See src/demo.nim:3" not in plain, plain
        assert "│" not in plain, plain
        # Clicking the header's back row closes the overlay.
        click(master, 1, 3)
        closed = read_repaints(master)
        apply_repaints(screen, closed)
        plain = screen_plain(screen)
        assert "← back" not in plain and "See src/demo.nim:3" in plain, plain
    finally:
        process.terminate()
        process.wait(timeout=5)
        os.close(master)
        os.close(slave)
