"""Optional live check for the pi-web-access MCP integration.

Disabled by default. Run explicitly with:

    NIYA_LIVE_PI_WEB_ACCESS=1 python3 tests/check_pi_web_access.py ./niya

The script connects the compiled CLI to `npx -y pi-web-access`, verifies the
four documented tools, then performs a direct MCP handshake and fetches
https://example.com through the server's fetch_content tool.
"""

import json
import os
from pathlib import Path
import queue
import re
import shutil
import subprocess
import sys
import tempfile
import threading


TOOL_NAMES = ["web_search", "fetch_content", "get_search_content", "source_check"]


def skip(message):
    print("SKIP: " + message)
    return 0


def node_version():
    node = shutil.which("node")
    if not node:
        return None
    try:
        raw = subprocess.check_output([node, "--version"], text=True, timeout=20).strip()
    except (OSError, subprocess.SubprocessError):
        return None
    match = re.match(r"v?(\d+)\.(\d+)\.(\d+)", raw)
    if not match:
        return None
    return tuple(int(part) for part in match.groups())


def rpc_send(process, payload):
    process.stdin.write(json.dumps(payload) + "\n")
    process.stdin.flush()


def rpc_wait(lines, request_id, timeout):
    while True:
        try:
            raw = lines.get(timeout=timeout)
        except queue.Empty:
            raise RuntimeError("Timed out waiting for MCP response id %s" % request_id)
        if raw is None:
            raise RuntimeError("pi-web-access exited before responding to id %s" % request_id)
        raw = raw.strip()
        if not raw:
            continue
        try:
            message = json.loads(raw)
        except json.JSONDecodeError:
            print("  (non-JSON server output: %s)" % raw[:200])
            continue
        if message.get("id") == request_id:
            return message


def direct_fetch_check():
    process = subprocess.Popen(
        ["npx", "-y", "pi-web-access"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        encoding="utf-8",
        bufsize=1,
    )
    lines = queue.Queue()

    def reader():
        try:
            for line in process.stdout:
                lines.put(line)
        finally:
            lines.put(None)

    thread = threading.Thread(target=reader, daemon=True)
    thread.start()
    try:
        rpc_send(process, {
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": "niya-live-check", "version": "0"},
            },
        })
        init = rpc_wait(lines, 1, 180)
        if "result" not in init:
            raise RuntimeError("initialize failed: %s" % json.dumps(init)[:500])
        rpc_send(process, {"jsonrpc": "2.0", "method": "notifications/initialized"})
        rpc_send(process, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
        listing = rpc_wait(lines, 2, 120)
        tools = (listing.get("result") or {}).get("tools") or []
        names = {tool.get("name") for tool in tools}
        print("  direct tools: " + ", ".join(sorted(name for name in names if name)))
        for required in ("fetch_content", "web_search"):
            if required not in names:
                raise RuntimeError("missing %s in direct tools/list" % required)
        fetch_tool = next(tool for tool in tools if tool.get("name") == "fetch_content")
        schema = fetch_tool.get("inputSchema") or {}
        properties = schema.get("properties") or {}
        arguments = None
        if "url" in properties:
            arguments = {"url": "https://example.com"}
        elif "urls" in properties:
            arguments = {"urls": ["https://example.com"]}
        elif "url_or_urls" in properties:
            arguments = {"url_or_urls": "https://example.com"}
        if arguments is None:
            raise RuntimeError("cannot infer a URL argument from fetch_content schema: %s"
                               % json.dumps(schema)[:500])
        rpc_send(process, {
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": {"name": "fetch_content", "arguments": arguments},
        })
        called = rpc_wait(lines, 3, 180)
        result = called.get("result") or {}
        if called.get("error"):
            raise RuntimeError("fetch_content failed: %s" % json.dumps(called["error"])[:500])
        content = result.get("content") or []
        text = "\n".join(part.get("text", "") for part in content if isinstance(part, dict))
        if not text.strip():
            raise RuntimeError("fetch_content returned no text")
        print("  fetch_content returned %d characters" % len(text))
        if "example" not in text.lower():
            print("  (warning: fetched text did not contain 'example')")
    finally:
        try:
            process.stdin.close()
        except Exception:
            pass
        try:
            process.terminate()
            process.wait(timeout=10)
        except Exception:
            try:
                process.kill()
            except Exception:
                pass


def cli_check(niya_binary):
    with tempfile.TemporaryDirectory(prefix="niya-pi-web-access-") as tmp:
        root = Path(tmp)
        workspace = root / "workspace"
        agent_dir = root / "agent"
        workspace.mkdir()
        agent_dir.mkdir()
        (agent_dir / "mcp.json").write_text(json.dumps({
            "mcpServers": {
                "pi-web-access": {
                    "command": "npx",
                    "args": ["-y", "pi-web-access"],
                    "exposure": "direct",
                    "timeout": 300,
                }
            }
        }), encoding="utf-8")
        command = [str(Path(niya_binary).resolve()), "mcp", "list", "--json",
                   "--agent-dir", str(agent_dir)]
        print("  running: " + " ".join(command))
        completed = subprocess.run(command, cwd=workspace, capture_output=True,
                                   text=True, encoding="utf-8", timeout=300)
        if completed.returncode != 0:
            raise RuntimeError("niya mcp list failed (%d):\n%s\n%s" % (
                completed.returncode, completed.stdout, completed.stderr))
        payload = json.loads(completed.stdout)
        servers = {server["name"]: server for server in payload.get("servers", [])}
        if "pi-web-access" not in servers:
            raise RuntimeError("pi-web-access is missing from mcp list: %s" % completed.stdout[:500])
        server = servers["pi-web-access"]
        if server.get("state") != "connected":
            raise RuntimeError("pi-web-access is not connected: %s" % json.dumps(server)[:500])
        exposed = {tool["name"] for tool in server.get("tools", [])}
        missing = [name for name in TOOL_NAMES if name not in exposed]
        if missing:
            raise RuntimeError("missing tools %s in %s" % (missing, sorted(exposed)))
        exposures = {tool["exposure"] for tool in server.get("tools", [])
                     if tool["name"] in TOOL_NAMES}
        if exposures != {"direct"}:
            raise RuntimeError("expected direct exposure, got %s" % sorted(exposures))


def main():
    if os.environ.get("NIYA_LIVE_PI_WEB_ACCESS") not in {"1", "true", "yes"}:
        return skip("NIYA_LIVE_PI_WEB_ACCESS is not set")
    if len(sys.argv) < 2:
        print("usage: check_pi_web_access.py <niya-binary>", file=sys.stderr)
        return 2
    if not Path(sys.argv[1]).exists():
        return skip("niya binary not found: " + sys.argv[1])
    version = node_version()
    if version is None:
        return skip("node is not available")
    if version < (22, 19, 0):
        return skip("Node %s is older than 22.19" % ".".join(str(part) for part in version))
    if not shutil.which("npx"):
        return skip("npx is not available")
    print("P0 live check: pi-web-access MCP")
    cli_check(sys.argv[1])
    direct_fetch_check()
    print("OK: pi-web-access MCP integration verified")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:
        print("FAIL: %s" % error, file=sys.stderr)
        sys.exit(1)
