"""Demo: talks to the Moss Pet exactly like Claude does - through the MCP bridge over stdio.

Runs a short real task (counting the files in this project, one step at a time), reports
real progress after each step, then completes it; then runs a second task that fails.
Optional: --shots DIR  captures the pet window after each step (Windows only).
"""
import json
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
BRIDGE = HERE.parent / "backend" / "mcp_bridge.py"


class Client:
    def __init__(self):
        self.p = subprocess.Popen([sys.executable, str(BRIDGE)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.n = 0

    def rpc(self, method, params=None):
        self.n += 1
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params or {}}) + "\n")
        self.p.stdin.flush()
        return json.loads(self.p.stdout.readline())

    def tool(self, name, **args):
        r = self.rpc("tools/call", {"name": name, "arguments": args})["result"]
        text = r["content"][0]["text"]
        print(f"  {name}({args}) -> {'ERROR ' if r['isError'] else ''}{text[:110]}")
        return json.loads(text) if not r["isError"] else None


def shot(out, label):
    if not out:
        return
    subprocess.run(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(HERE / "capture_region.ps1"),
                    "-Out", str(Path(out) / f"{label}.png")], check=False)


def main():
    shots = sys.argv[sys.argv.index("--shots") + 1] if "--shots" in sys.argv else None
    c = Client()
    init = c.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "demo", "version": "1"}})
    print("server:", init["result"]["serverInfo"])
    print("tools:", [t["name"] for t in c.rpc("tools/list")["result"]["tools"]])

    files = sorted(p for p in HERE.parent.rglob("*") if p.is_file() and ".godot" not in p.parts)
    chunks = [files[i::4] for i in range(4)]
    t = c.tool("start_task", title="Index Moss Pet project files", detail=f"{len(files)} files in 4 batches")
    time.sleep(1.2); shot(shots, "1_started")
    done = 0
    for i, chunk in enumerate(chunks, 1):
        size = sum(p.stat().st_size for p in chunk)
        done += len(chunk)
        time.sleep(1.0)
        # real progress: batches finished / batches total
        c.tool("update_progress", progress=round(100 * i / len(chunks)), message=f"batch {i}/4: {len(chunk)} files, {size // 1024} KB")
        time.sleep(0.4); shot(shots, f"2_progress_{i}")
    c.tool("complete_task", message=f"indexed {done} files")
    time.sleep(0.8); shot(shots, "3_completed")
    time.sleep(3.5)

    c.tool("start_task", title="Read a file that does not exist")
    time.sleep(1.0)
    try:
        (HERE / "missing.txt").read_text()
    except FileNotFoundError as e:
        c.tool("fail_task", error=f"FileNotFoundError: {Path(e.filename).name}")
    time.sleep(0.8); shot(shots, "4_failed")
    time.sleep(4.5)
    print("status:", c.tool("get_pet_status")["counts"])
    c.p.stdin.close()


if __name__ == "__main__":
    main()
