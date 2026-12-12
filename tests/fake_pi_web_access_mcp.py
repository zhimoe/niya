"""Offline stand-in for the pi-web-access MCP server.

Speaks newline-delimited JSON-RPC 2.0 over stdio and advertises the four tools
documented for pi-web-access. No network access is performed.
"""

import json
import sys

PROTOCOL_VERSION = "2024-11-05"

TOOLS = [
    {
        "name": "web_search",
        "description": "Search the web.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string"},
                "numResults": {"type": "integer"},
            },
            "required": ["query"],
        },
    },
    {
        "name": "fetch_content",
        "description": "Fetch a URL as Markdown.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "url": {"type": "string"},
                "prompt": {"type": "string"},
            },
            "required": ["url"],
        },
    },
    {
        "name": "get_search_content",
        "description": "Read stored search or fetch output.",
        "inputSchema": {
            "type": "object",
            "properties": {"responseId": {"type": "string"}},
            "required": ["responseId"],
        },
    },
    {
        "name": "source_check",
        "description": "Collect passages relevant to a claim.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "claim": {"type": "string"},
                "url": {"type": "string"},
            },
            "required": ["claim"],
        },
    },
]


def reply(request_id, result):
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": result}) + "\n")
    sys.stdout.flush()


def reply_error(request_id, code, message):
    sys.stdout.write(json.dumps({
        "jsonrpc": "2.0", "id": request_id,
        "error": {"code": code, "message": message},
    }) + "\n")
    sys.stdout.flush()


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except json.JSONDecodeError:
            continue
        method = message.get("method")
        request_id = message.get("id")
        if request_id is None:
            # Notification (for example notifications/initialized).
            continue
        if method == "initialize":
            reply(request_id, {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake-pi-web-access", "version": "0.0.0"},
            })
        elif method == "ping":
            reply(request_id, {})
        elif method == "tools/list":
            reply(request_id, {"tools": TOOLS})
        elif method == "tools/call":
            params = message.get("params") or {}
            name = params.get("name", "")
            arguments = params.get("arguments") or {}
            if name == "fetch_content":
                text = "fake fetch_content ok: " + str(arguments.get("url", ""))
            else:
                text = "fake " + name + " ok"
            reply(request_id, {"content": [{"type": "text", "text": text}]})
        else:
            reply_error(request_id, -32601, "Method not found: " + str(method))


if __name__ == "__main__":
    main()
