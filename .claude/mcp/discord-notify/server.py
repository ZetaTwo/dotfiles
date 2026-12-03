#!/usr/bin/env python3
"""Minimal stdio MCP server exposing one tool, DiscordNotification, which posts a
message to the Discord webhook whose URL is in
$XDG_CONFIG_HOME/discord-notify/webhook_url. No dependencies."""

import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

CONFIG_HOME = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
WEBHOOK_FILE = CONFIG_HOME / "discord-notify" / "webhook_url"
PROTOCOL_VERSION = "2025-06-18"
MAX_LEN = 2000  # Discord's limit for message content

TOOL = {
    "name": "DiscordNotification",
    "description": (
        "Post a short message to the user's Discord channel via webhook. Use it to tell the "
        "user something they'd want to know now while they may be away from the terminal: a "
        "long task finished, or you need their decision. Keep it to one or two lines, no "
        "markdown tables; lead with what they'd act on."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "message": {"type": "string", "minLength": 1, "description": "The message text."}
        },
        "required": ["message"],
        "additionalProperties": False,
    },
}


def post(message: str) -> str:
    url = WEBHOOK_FILE.read_text().strip()
    body = json.dumps({"content": message[:MAX_LEN]}).encode()
    req = urllib.request.Request(
        url,
        data=body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            # Discord rejects urllib's default User-Agent.
            "User-Agent": "DiscordBot (local-notifier, 1.0)",
        },
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        return f"Sent (HTTP {resp.status})."


def call_tool(params: dict) -> dict:
    if params.get("name") != TOOL["name"]:
        return {"content": [{"type": "text", "text": "Unknown tool."}], "isError": True}
    message = (params.get("arguments") or {}).get("message", "").strip()
    if not message:
        return {"content": [{"type": "text", "text": "Empty message."}], "isError": True}
    try:
        text, error = post(message), False
    except FileNotFoundError:
        text, error = f"Webhook file {WEBHOOK_FILE} not found.", True
    except urllib.error.HTTPError as e:
        text, error = f"Discord returned HTTP {e.code}.", True
    except Exception as e:  # never echo the URL
        text, error = f"Failed: {type(e).__name__}.", True
    return {"content": [{"type": "text", "text": text}], "isError": error}


def handle(req: dict):
    method, params = req.get("method"), req.get("params") or {}
    if method == "initialize":
        return {
            "protocolVersion": params.get("protocolVersion", PROTOCOL_VERSION),
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "discord-notify", "version": "1.0"},
        }
    if method == "tools/list":
        return {"tools": [TOOL]}
    if method == "tools/call":
        return call_tool(params)
    if method == "ping":
        return {}
    raise LookupError(method)


def main():
    for line in sys.stdin:
        if not line.strip():
            continue
        req = json.loads(line)
        if "id" not in req:  # notification, no reply
            continue
        try:
            reply = {"jsonrpc": "2.0", "id": req["id"], "result": handle(req)}
        except LookupError:
            reply = {"jsonrpc": "2.0", "id": req["id"],
                     "error": {"code": -32601, "message": "Method not found"}}
        sys.stdout.write(json.dumps(reply) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
