"""Moss Pet MCP server (stdio, JSON-RPC 2.0, no third-party packages).

Claude Code launches this; each tool call is forwarded to the pet backend's HTTP API on
127.0.0.1:8765.  If the backend is not running, it is started in the background.
"""
from __future__ import annotations

import json
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

API = "http://127.0.0.1:8765/api/"
HERE = Path(__file__).resolve().parent
PROTOCOL = "2025-06-18"

TOOLS = [
    {"name": "start_task", "description": "Tell the Moss Pet a new task has started. The pet switches to its thinking/working state. Returns task_id.",
     "inputSchema": {"type": "object", "properties": {"title": {"type": "string", "description": "Short task title"},
                                                      "detail": {"type": "string"}}, "required": ["title"]}},
    {"name": "update_task", "description": "Change the current (or given) task's title, detail or status message.",
     "inputSchema": {"type": "object", "properties": {"task_id": {"type": "string"}, "title": {"type": "string"},
                                                      "detail": {"type": "string"}, "message": {"type": "string"}}}},
    {"name": "update_progress", "description": "Report REAL progress (0-100) of the current or given task. Only report a number you can justify (e.g. steps done / steps total).",
     "inputSchema": {"type": "object", "properties": {"progress": {"type": "number", "minimum": 0, "maximum": 100},
                                                      "message": {"type": "string"}, "task_id": {"type": "string"}},
                     "required": ["progress"]}},
    {"name": "complete_task", "description": "Mark the current (or given) task as finished. The pet celebrates and shows a notification.",
     "inputSchema": {"type": "object", "properties": {"task_id": {"type": "string"}, "message": {"type": "string"}}}},
    {"name": "fail_task", "description": "Mark the current (or given) task as failed. The pet shows its error state.",
     "inputSchema": {"type": "object", "properties": {"task_id": {"type": "string"}, "error": {"type": "string"}},
                     "required": ["error"]}},
    {"name": "request_approval", "description": "Ask the user a yes/no question through the pet and wait for the answer. Returns approved, rejected or timeout.",
     "inputSchema": {"type": "object", "properties": {"question": {"type": "string"}, "detail": {"type": "string"},
                                                      "timeout_s": {"type": "number", "default": 120}},
                     "required": ["question"]}},
    {"name": "get_pet_status", "description": "Read the pet's current task, counts and recent history.",
     "inputSchema": {"type": "object", "properties": {}}},
]
ACTION = {"get_pet_status": "status"}


def call_backend(action: str, args: dict, timeout: float) -> dict:
    req = urllib.request.Request(API + action, data=json.dumps(args).encode(), method="POST",
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read())
    except urllib.error.HTTPError as e:
        try:
            msg = json.loads(e.read()).get("error", str(e))
        except Exception:
            msg = str(e)
        raise RuntimeError(msg) from None


def ensure_backend() -> None:
    try:
        call_backend("status", {}, 1.5)
        return
    except (urllib.error.URLError, OSError, RuntimeError):
        pass
    exe = Path(sys.executable)
    pyw = exe.with_name("pythonw.exe") if exe.with_name("pythonw.exe").exists() else exe
    subprocess.Popen([str(pyw), str(HERE / "pet_server.py")], cwd=str(HERE),
                     creationflags=getattr(subprocess, "DETACHED_PROCESS", 0) | getattr(subprocess, "CREATE_NO_WINDOW", 0),
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(30):
        time.sleep(0.3)
        try:
            call_backend("status", {}, 1.0)
            return
        except (urllib.error.URLError, OSError, RuntimeError):
            continue


def tool_call(name: str, args: dict) -> dict:
    if name not in {t["name"] for t in TOOLS}:
        return {"content": [{"type": "text", "text": f"unknown tool {name}"}], "isError": True}
    try:
        ensure_backend()
        timeout = float(args.get("timeout_s", 120)) + 10 if name == "request_approval" else 10
        res = call_backend(ACTION.get(name, name), args, timeout)
        if name == "get_pet_status":
            res = {"current": res.get("current"), "counts": res.get("counts"),
                   "recent": [{k: t[k] for k in ("id", "title", "status", "progress")} for t in res.get("history", [])[:8]]}
        return {"content": [{"type": "text", "text": json.dumps(res)}], "isError": False}
    except Exception as e:  # report, never crash the MCP session
        return {"content": [{"type": "text", "text": f"Moss Pet backend error: {e}"}], "isError": True}


def handle(msg: dict) -> dict | None:
    mid, method = msg.get("id"), msg.get("method")
    if mid is None:  # notification
        return None
    if method == "initialize":
        result = {"protocolVersion": msg.get("params", {}).get("protocolVersion", PROTOCOL),
                  "capabilities": {"tools": {}}, "serverInfo": {"name": "moss-pet", "version": "1.0.0"}}
    elif method == "tools/list":
        result = {"tools": TOOLS}
    elif method == "tools/call":
        p = msg.get("params", {})
        result = tool_call(p.get("name", ""), p.get("arguments") or {})
    elif method == "ping":
        result = {}
    else:
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"method not found: {method}"}}
    return {"jsonrpc": "2.0", "id": mid, "result": result}


def main() -> None:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        reply = handle(msg)
        if reply is not None:
            sys.stdout.write(json.dumps(reply) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
