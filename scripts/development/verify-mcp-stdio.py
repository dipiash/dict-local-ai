#!/usr/bin/env python3
"""Verify the shipped MCP command, using an isolated data folder and no speech models."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def request(binary, environment, request_id, method):
    message = json.dumps({"jsonrpc": "2.0", "id": request_id, "method": method})
    result = subprocess.run(
        [binary, "--mcp"], input=message + "\n", text=True, capture_output=True,
        env=environment, timeout=30, check=True,
    )
    reply = json.loads(result.stdout)
    if reply.get("id") != request_id or reply.get("jsonrpc") != "2.0":
        raise RuntimeError(f"Unexpected protocol response for {method}")
    return reply["result"]


def check(binary):
    with tempfile.TemporaryDirectory(prefix="dict-mcp-check-") as directory:
        root = Path(directory)
        environment = dict(os.environ, DICT_DATA_DIR=str(root / "data"),
                           DICT_LOG_DIR=str(root / "logs"))
        (root / "data").mkdir()
        if request(binary, environment, 1, "tools/list")["tools"]:
            raise RuntimeError("The default exposed MCP tools")
        (root / "data" / "preferences.json").write_text(
            json.dumps({"mcpEnabled": True}), encoding="utf-8"
        )
        tools = request(binary, environment, 2, "tools/list")["tools"]
        if {tool["name"] for tool in tools} != {"status", "transcribe_file"}:
            raise RuntimeError("The enabled server exposed an unexpected set of tools")
        if not request(binary, environment, 3, "initialize").get("protocolVersion"):
            raise RuntimeError("The command did not negotiate a protocol version")


if __name__ == "__main__":
    check(sys.argv[1])
    print("PASS: packaged MCP defaults and stdio handshake")
