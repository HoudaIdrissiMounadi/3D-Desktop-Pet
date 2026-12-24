"""Approval demo: Claude asks through the pet (MCP request_approval); the 'user' answers.

The answer is sent over the same WebSocket message the pet panel's Approve button sends,
so this checks the full round trip without needing a mouse click.
"""
import asyncio
import json
import subprocess
import sys
import threading
from pathlib import Path

import aiohttp

BRIDGE = Path(__file__).resolve().parent.parent / "backend" / "mcp_bridge.py"


def ask(result: dict):
    p = subprocess.Popen([sys.executable, str(BRIDGE)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
        "name": "request_approval", "arguments": {"question": "Delete 3 temporary build files?", "timeout_s": 30}}}) + "\n")
    p.stdin.flush()
    result["reply"] = json.loads(p.stdout.readline())["result"]["content"][0]["text"]
    p.stdin.close()


async def answer(approve: bool):
    async with aiohttp.ClientSession() as s, s.ws_connect("ws://127.0.0.1:8765/ws") as ws:
        async for msg in ws:
            data = json.loads(msg.data)
            ap = data.get("approval") if data.get("type") == "state" else None
            if ap:
                print("pet shows question:", ap["question"])
                await asyncio.sleep(3)  # time to see the waiting pose
                await ws.send_str(json.dumps({"type": "approval_response", "id": ap["id"], "approved": approve}))
                return


if __name__ == "__main__":
    res = {}
    th = threading.Thread(target=ask, args=(res,))
    th.start()
    asyncio.run(answer(True))
    th.join(15)
    print("Claude receives:", res.get("reply"))
