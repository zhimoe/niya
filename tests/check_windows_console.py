"""Smoke-test Niya in an isolated Windows console with Unicode keys and mouse records."""

from base64 import b64decode
import ctypes
from ctypes import wintypes
import http.server
import json
import os
from pathlib import Path
import queue
import struct
import subprocess
import sys
import tempfile
import threading
import time


PROMPT = "中文🙂"


class ModelServer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        content = request["messages"][-1]["content"]
        self.server.prompts.put(content)
        # Distinguish fresh replies from earlier ECHO rows still visible in
        # the console. The input hint can also be visible before a turn starts.
        reply = "ECHO:images-received" if isinstance(content, list) else "ECHO:" + content
        chunk = {"choices": [{"delta": {"content": reply}, "finish_reason": "stop"}]}
        body = ("data: " + json.dumps(chunk) + "\n\ndata: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def check_console(binary, root):
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    class Coord(ctypes.Structure):
        _fields_ = [("x", ctypes.c_short), ("y", ctypes.c_short)]

    class ScreenInfo(ctypes.Structure):
        _fields_ = [("size", Coord), ("cursor", Coord), ("attributes", wintypes.WORD),
                    ("window", ctypes.c_short * 4), ("maximum", Coord)]

    kernel.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p,
                                   wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
    kernel.CreateFileW.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel.GetConsoleMode.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
    kernel.GetConsoleScreenBufferInfo.argtypes = [wintypes.HANDLE, ctypes.POINTER(ScreenInfo)]
    kernel.ReadConsoleOutputCharacterW.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD,
                                                    Coord, ctypes.POINTER(wintypes.DWORD)]
    kernel.ReadConsoleOutputAttribute.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.WORD), wintypes.DWORD,
                                                  Coord, ctypes.POINTER(wintypes.DWORD)]
    kernel.WriteConsoleInputW.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD,
                                         ctypes.POINTER(wintypes.DWORD)]

    def require(ok):
        if not ok:
            raise ctypes.WinError(ctypes.get_last_error())

    def open_console(device):
        handle = kernel.CreateFileW(device, 0xC0000000, 3, None, 3, 0, None)
        require(handle != ctypes.c_void_p(-1).value and handle is not None)
        return handle

    def mode(handle):
        value = wintypes.DWORD()
        require(kernel.GetConsoleMode(handle, ctypes.byref(value)))
        return value.value

    def screen_rows():
        output = open_console("CONOUT$")
        try:
            info = ScreenInfo()
            require(kernel.GetConsoleScreenBufferInfo(output, ctypes.byref(info)))
            left, top, right, bottom = info.window
            width = right - left + 1
            row = ctypes.create_unicode_buffer(width + 1)
            chars = wintypes.DWORD()
            lines = []
            for y in range(top, bottom + 1):
                require(kernel.ReadConsoleOutputCharacterW(output, row, width, Coord(left, y), ctypes.byref(chars)))
                lines.append(row[:chars.value])
            return left, top, lines
        finally:
            kernel.CloseHandle(output)

    def screen():
        return "\n".join(screen_rows()[2]).encode("utf-16-le", "surrogatepass").decode("utf-16-le", "replace")

    def wait_for(label, process):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            contents = screen()
            if label in contents:
                return
            if process.poll() is not None:
                raise AssertionError(f"Niya exited before displaying {label!r}, code {process.returncode}")
            time.sleep(0.04)
        raise AssertionError(f"Did not see {label!r} in the console:\n{contents}")

    def send_records(handle, records):
        size = len(records) // 20
        count = wintypes.DWORD()
        require(kernel.WriteConsoleInputW(handle, ctypes.create_string_buffer(records), size,
                                          ctypes.byref(count)))
        assert count.value == size

    def send_keys(handle, text):
        # INPUT_RECORD starts with a WORD event type, then padding and a KEY_EVENT_RECORD.
        records = b"".join(struct.pack("<H2xiHHHHI", 1, 1, 1, 0x0D if unit == 13 else 0xE7, 0, unit, 0)
                           for unit, in struct.iter_unpack("<H", text.encode("utf-16-le")))
        send_records(handle, records)

    def send_ctrl_c(handle):
        # VK_C (0x43) with LEFT_CTRL_PRESSED (0x08) and uChar = 3 (ETX).
        record = struct.pack("<H2xiHHHHI", 1, 1, 1, 0x43, 0, 3, 0x08)
        send_records(handle, record)

    def check_mouse_selection(keys, phrase, child):
        left, top, rows = screen_rows()
        row, line = next((i, text) for i, text in enumerate(rows) if phrase in text)
        first = left + line.index(phrase)
        last, y = first + len(phrase) - 1, top + row

        def attribute():
            output = open_console("CONOUT$")
            try:
                value, count = wintypes.WORD(), wintypes.DWORD()
                require(kernel.ReadConsoleOutputAttribute(output, ctypes.byref(value), 1, Coord(first, y),
                                                         ctypes.byref(count)))
                assert count.value == 1
                return value.value
            finally:
                kernel.CloseHandle(output)

        def wait_for_attribute(initial, selected):
            deadline = time.monotonic() + 4
            while time.monotonic() < deadline:
                if (attribute() != initial) == selected:
                    return
                assert child.poll() is None
                time.sleep(0.03)
            raise AssertionError(f"Console selection highlighting did not change as expected for {phrase!r}")

        initial = attribute()
        press = struct.pack("<H2xhhIII", 2, first, y, 1, 0, 0)
        drag = struct.pack("<H2xhhIII", 2, last, y, 1, 0, 1)
        send_records(keys, press + drag)
        wait_for_attribute(initial, selected=True)
        # A vertical wheel report cancels selection. Cancel before release to leave the clipboard untouched.
        wheel = struct.pack("<H2xhhIII", 2, last, y, (120 << 16) | 1, 0, 4)
        release = struct.pack("<H2xhhIII", 2, last, y, 0, 0, 0)
        send_records(keys, wheel + release)
        wait_for_attribute(initial, selected=False)

    agent = root / "agent"
    agent.mkdir()
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), ModelServer) as server:
        server.prompts = queue.Queue()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        (agent / "models.json").write_text(json.dumps({"providers": {"fixture": {
            "api": "openai-completions", "apiKey": "test", "models": [{"id": "echo"}],
            "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
        }}}), encoding="utf-8")
        command = [binary, "--no-session", "--no-mcp", "--no-tools", "--no-context-files",
                   "--agent-dir", str(agent), "--model", "fixture/echo"]
        env = {key: value for key, value in os.environ.items() if not key.lower().endswith("_proxy")}
        env.pop("TERM", None)
        keys = open_console("CONIN$")
        output = open_console("CONOUT$")
        try:
            require(kernel.SetConsoleCP(437) and kernel.SetConsoleOutputCP(437))
            original_modes = (mode(keys), mode(output))
            for term, no_alt, label in [(None, False, "Ask anything"), ("dumb", False, "niya> "),
                                       (None, True, "Ask anything")]:
                if term:
                    env["TERM"] = term
                else:
                    env.pop("TERM", None)
                args = command + (["--no-alt-screen"] if no_alt else [])
                with subprocess.Popen(args, env=env, cwd=root) as child:
                    try:
                        wait_for(label, child)
                        send_keys(keys, PROMPT + "\r")
                        assert server.prompts.get(timeout=8) == PROMPT
                        wait_for("ECHO:", child)
                        wait_for(label, child)
                        if term is None and not no_alt:
                            send_keys(keys, "!echo NIYA_TUI_SHELL_OK\r")
                            wait_for("  NIYA_TUI_SHELL_OK", child)
                            wait_for(label, child)
                            phrase = "mouse-selection-probe"
                            send_keys(keys, phrase)
                            wait_for(phrase, child)
                            check_mouse_selection(keys, phrase, child)
                            send_keys(keys, "\b" * len(phrase))
                            # Legacy conhost encodes pasted CR as VK_RETURN
                            # and removes LF from CRLF before queuing the text.
                            pasted = "xxxfirst paste line\r\nsecond paste line 中文🙂\r\n"
                            subprocess.run(["clip.exe"], input=b"\xff\xfe" + pasted.encode("utf-16-le"),
                                           check=True, timeout=5)
                            # A repeated UTF-16 unit, focus and mouse events, then
                            # a packet boundary before the second line.
                            records = [struct.pack("<H2xiHHHHI", 1, 1, 3, 0xE7, 0, ord("x"), 0),
                                       struct.pack("<H18x", 16), struct.pack("<H18x", 2)]
                            for unit, in struct.iter_unpack("<H", pasted[3:].replace("\r\n", "\r").encode("utf-16-le")):
                                key, scan = (0x0D, 0x1C) if unit == 13 else (0xE7, 0)
                                for down in (1, 0):
                                    records.append(struct.pack("<H2xiHHHHI", 1, down, 1, key, scan, unit, 0))
                                if unit == 13:
                                    send_records(keys, b"".join(records))
                                    records.clear()
                                    time.sleep(0.015)
                            wait_for("second paste line", child)
                            if not server.prompts.empty():
                                raise AssertionError(f"Pasting submitted the prompt: {server.prompts.get_nowait()!r}")
                            send_keys(keys, "\r")
                            submitted = server.prompts.get(timeout=8)
                            assert submitted == pasted.replace("\r\n", "\n"), repr(submitted)
                            wait_for("ECHO:xxxfirst", child)
                            wait_for(label, child)
                            # Console hosts inject dropped files as a batch of Unicode key records.
                            image_data = ("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0l"
                                          "EQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=")
                            plain = root / "first.png"
                            quoted = root / "中文 screenshot.png"
                            for image in (plain, quoted):
                                image.write_bytes(b64decode(image_data))
                            send_keys(keys, str(plain))
                            wait_for("first.png (", child)
                            send_keys(keys, f'"{quoted}"')
                            wait_for("2 images attached", child)
                            send_keys(keys, "\r")
                            content = server.prompts.get(timeout=8)
                            assert [part["image_url"]["url"] for part in content
                                    if part["type"] == "image_url"] == [
                                "data:image/png;base64," + image_data
                            ] * 2
                            wait_for("ECHO:images-received", child)
                            wait_for(label, child)
                        elif no_alt:
                            send_keys(keys, "/session\r")
                            wait_for("Session ID", child)
                            send_keys(keys, "\x12/session")
                            wait_for("History search", child)
                            send_keys(keys, "\x07")
                        send_keys(keys, "/quit\r")
                        try:
                            assert child.wait(timeout=8) == 0
                        except subprocess.TimeoutExpired as exc:
                            raise AssertionError(f"/quit timed out ({term=}, {no_alt=}):\n{screen()}") from exc
                    finally:
                        if child.poll() is None:
                            child.kill()
                assert (mode(keys), mode(output)) == original_modes
                assert kernel.GetConsoleCP() == kernel.GetConsoleOutputCP() == 437

            # Verify Ctrl+C double-press exits cleanly (restoring alt screen & modes) and a fresh launch renders the dock.
            env.pop("TERM", None)
            with subprocess.Popen(command, env=env, cwd=root) as child:
                try:
                    wait_for("Ask anything", child)
                    send_ctrl_c(keys)
                    wait_for("Press Ctrl+C again", child)
                    send_ctrl_c(keys)
                    assert child.wait(timeout=8) == 130
                finally:
                    if child.poll() is None:
                        child.kill()
            assert (mode(keys), mode(output)) == original_modes
            assert kernel.GetConsoleCP() == kernel.GetConsoleOutputCP() == 437
            with subprocess.Popen(command, env=env, cwd=root) as child:
                try:
                    wait_for("Ask anything", child)
                    send_keys(keys, "/quit\r")
                    assert child.wait(timeout=8) == 0
                finally:
                    if child.poll() is None:
                        child.kill()
            assert (mode(keys), mode(output)) == original_modes
            assert kernel.GetConsoleCP() == kernel.GetConsoleOutputCP() == 437
            env.pop("TERM", None)
            with open(os.devnull, "rb") as nul:
                result = subprocess.run(command, stdin=nul, env=env, cwd=root, timeout=8)
                assert result.returncode == 1, "NUL was treated as an interactive console"
            assert (mode(keys), mode(output)) == original_modes
            assert kernel.GetConsoleCP() == kernel.GetConsoleOutputCP() == 437

            printed = subprocess.run(command + ["--print", PROMPT], stdin=subprocess.DEVNULL,
                                     capture_output=True, env=env, cwd=root, timeout=8)
            assert printed.returncode == 0, printed.stderr
            assert ("ECHO:" + PROMPT).encode() in printed.stdout
            assert server.prompts.get(timeout=8) == PROMPT
            commands = [
                {"id": "before", "type": "get_state"},
                {"id": "shell", "type": "bash", "command": "echo NIYA_CMD_OK"},
                {"id": "after", "type": "get_state"},
            ]
            rpc_input = b"".join((json.dumps(record) + "\n").encode() for record in commands)
            rpc = subprocess.run(command + ["--mode", "rpc"], input=rpc_input,
                                 capture_output=True, env=env, cwd=root, timeout=8)
            assert rpc.returncode == 0, rpc.stderr
            lines = [json.loads(line) for line in rpc.stdout.splitlines()]
            records = [line for line in lines if line.get("type") == "response"]
            responses = {line["id"]: line for line in records}
            # State queries can return while the Shell command is still running.
            assert len(records) == 3 and set(responses) == {"before", "shell", "after"}, lines
            assert all(response.get("success") for response in responses.values()), responses
            assert responses["shell"]["data"]["output"].strip() == "NIYA_CMD_OK"
        finally:
            kernel.CloseHandle(keys)
            kernel.CloseHandle(output)
            server.shutdown()


if __name__ == "__main__":
    if os.name != "nt":
        sys.exit("This smoke test requires a Windows console.")
    if len(sys.argv) == 4 and sys.argv[1] == "--child":
        report = Path(sys.argv[3]) / "report.txt"
        try:
            check_console(sys.argv[2], report.parent)
            report.write_text("Windows console, Unicode input, mouse selection, NUL redirection and console restoration passed.\n")
        except Exception:
            import traceback
            report.write_text(traceback.format_exc(), encoding="utf-8")
            raise
    else:
        binary = Path(sys.argv[1] if len(sys.argv) > 1 else "niya.exe").resolve(strict=True)
        with tempfile.TemporaryDirectory(prefix="niya-win-console-") as tmp:
            child = subprocess.run([sys.executable, str(Path(__file__).resolve()), "--child", str(binary), tmp],
                                   creationflags=subprocess.CREATE_NEW_CONSOLE, timeout=45)
            report = Path(tmp) / "report.txt"
            assert report.is_file(), f"The console helper exited with code {child.returncode} without writing a report"
            sys.stdout.buffer.write(report.read_bytes())
            sys.exit(child.returncode)
