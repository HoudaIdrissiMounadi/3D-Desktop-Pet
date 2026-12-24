"""Moss Pet backend: task store (SQLite) + WebSocket hub for the Godot pet + HTTP API for the MCP bridge.

Runs on 127.0.0.1 only.  Progress is only ever what a caller reported: a task starts with
progress = None ("not reported yet") and never gets a made-up number.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import logging
import sqlite3
import time
import uuid
from pathlib import Path

from aiohttp import WSMsgType, web

from loulou import Companion, start_hotkeys

HOST, PORT = "127.0.0.1", 8765
ROOT = Path(__file__).resolve().parent.parent
DB_PATH = ROOT / "data" / "pet.db"
HISTORY_LIMIT = 30

log = logging.getLogger("moss-pet")


# ---------------------------------------------------------------- storage
class Store:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.db = sqlite3.connect(path)
        self.db.row_factory = sqlite3.Row
        self.db.execute("""CREATE TABLE IF NOT EXISTS tasks (
            id TEXT PRIMARY KEY, title TEXT NOT NULL, detail TEXT DEFAULT '',
            status TEXT NOT NULL, progress REAL, message TEXT DEFAULT '',
            created_at REAL, updated_at REAL, finished_at REAL)""")
        # a task left "running" by a crash is not running any more
        self.db.execute("UPDATE tasks SET status='interrupted', finished_at=? WHERE status IN ('running','waiting')",
                        (time.time(),))
        self.db.commit()

    def row(self, task_id: str) -> dict | None:
        r = self.db.execute("SELECT * FROM tasks WHERE id=?", (task_id,)).fetchone()
        return dict(r) if r else None

    def create(self, title: str, detail: str) -> dict:
        now = time.time()
        tid = uuid.uuid4().hex[:10]
        self.db.execute("INSERT INTO tasks (id,title,detail,status,progress,message,created_at,updated_at)"
                        " VALUES (?,?,?,?,?,?,?,?)", (tid, title, detail, "running", None, "", now, now))
        self.db.commit()
        return self.row(tid)

    def update(self, task_id: str, **fields) -> dict:
        if not self.row(task_id):
            raise KeyError(task_id)
        fields["updated_at"] = time.time()
        cols = ", ".join(f"{k}=?" for k in fields)
        self.db.execute(f"UPDATE tasks SET {cols} WHERE id=?", (*fields.values(), task_id))
        self.db.commit()
        return self.row(task_id)

    def current(self) -> dict | None:
        r = self.db.execute("SELECT * FROM tasks WHERE status IN ('running','waiting')"
                            " ORDER BY updated_at DESC LIMIT 1").fetchone()
        return dict(r) if r else None

    def history(self) -> list[dict]:
        rows = self.db.execute("SELECT * FROM tasks ORDER BY created_at DESC LIMIT ?", (HISTORY_LIMIT,))
        return [dict(r) for r in rows]

    def counts(self) -> dict:
        out = {"completed": 0, "failed": 0, "running": 0}
        for status, n in self.db.execute("SELECT status, COUNT(*) FROM tasks GROUP BY status"):
            if status in ("running", "waiting"):
                out["running"] += n
            elif status in out:
                out[status] = n
        return out


# ---------------------------------------------------------------- hub
class Hub:
    def __init__(self, store: Store):
        self.store = store
        self.clients: set[web.WebSocketResponse] = set()
        self.approvals: dict[str, asyncio.Future] = {}
        self.pending_approval: dict | None = None
        self.companion: Companion | None = None

    def snapshot(self) -> dict:
        return {"type": "state", "current": self.store.current(), "history": self.store.history(),
                "counts": self.store.counts(), "approval": self.pending_approval}

    async def broadcast(self, msg: dict) -> None:
        data = json.dumps(msg)
        for ws in list(self.clients):
            try:
                await ws.send_str(data)
            except (ConnectionResetError, RuntimeError):
                self.clients.discard(ws)

    async def emit(self, event: str, task: dict | None, **extra) -> None:
        await self.broadcast({"type": "event", "event": event, "task": task, **extra})
        await self.broadcast(self.snapshot())
        if self.companion:
            asyncio.create_task(self.companion.on_task_event(event, task))


def need(body: dict, key: str) -> str:
    v = body.get(key)
    if v is None or (isinstance(v, str) and not v.strip()):
        raise web.HTTPBadRequest(text=json.dumps({"error": f"missing '{key}'"}), content_type="application/json")
    return v


def task_or_current(hub: Hub, body: dict) -> dict:
    tid = body.get("task_id") or (hub.store.current() or {}).get("id")
    if not tid or not hub.store.row(tid):
        raise web.HTTPNotFound(text=json.dumps({"error": "no such task (and no task is running)"}),
                               content_type="application/json")
    return hub.store.row(tid)


# ---------------------------------------------------------------- HTTP API (used by the MCP bridge)
async def api(request: web.Request) -> web.Response:
    hub: Hub = request.app["hub"]
    action = request.match_info["action"]
    body = await request.json() if request.can_read_body else {}
    s = hub.store

    if action == "status":
        return web.json_response(hub.snapshot())

    if action == "start_task":
        t = s.create(need(body, "title"), body.get("detail", ""))
        await hub.emit("started", t)
        return web.json_response({"task_id": t["id"], "task": t})

    if action == "update_task":
        t = task_or_current(hub, body)
        fields = {k: body[k] for k in ("title", "detail", "message") if k in body}
        t = s.update(t["id"], **fields)
        await hub.emit("updated", t)
        return web.json_response({"task": t})

    if action == "update_progress":
        t = task_or_current(hub, body)
        try:
            p = float(need(body, "progress"))
        except (TypeError, ValueError):
            raise web.HTTPBadRequest(text='{"error":"progress must be a number 0-100"}', content_type="application/json")
        if not 0 <= p <= 100:
            raise web.HTTPBadRequest(text='{"error":"progress must be between 0 and 100"}', content_type="application/json")
        fields = {"progress": p}
        if "message" in body:
            fields["message"] = body["message"]
        t = s.update(t["id"], **fields)
        await hub.emit("progress", t)
        return web.json_response({"task": t})

    if action == "complete_task":
        t = task_or_current(hub, body)
        # completing does not invent a percentage: only set 100 if the caller reported progress before
        fields = {"status": "completed", "finished_at": time.time(), "message": body.get("message", t["message"])}
        if t["progress"] is not None:
            fields["progress"] = 100.0
        t = s.update(t["id"], **fields)
        await hub.emit("completed", t)
        return web.json_response({"task": t})

    if action == "fail_task":
        t = task_or_current(hub, body)
        t = s.update(t["id"], status="failed", finished_at=time.time(), message=body.get("error", "failed"))
        await hub.emit("failed", t)
        return web.json_response({"task": t})

    if action == "request_approval":
        question = need(body, "question")
        timeout = float(body.get("timeout_s", 120))
        aid = uuid.uuid4().hex[:8]
        cur = s.current()
        if cur:
            s.update(cur["id"], status="waiting")
        fut = asyncio.get_running_loop().create_future()
        hub.approvals[aid] = fut
        hub.pending_approval = {"id": aid, "question": question, "detail": body.get("detail", "")}
        await hub.emit("approval", s.current(), approval=hub.pending_approval)
        try:
            approved = await asyncio.wait_for(fut, timeout)
            result = "approved" if approved else "rejected"
        except asyncio.TimeoutError:
            result = "timeout"
        finally:
            hub.approvals.pop(aid, None)
            hub.pending_approval = None
            if cur and s.row(cur["id"])["status"] == "waiting":
                s.update(cur["id"], status="running")
        await hub.emit("approval_done", s.current(), result=result)
        return web.json_response({"approval_id": aid, "result": result})

    if action == "shutdown":
        asyncio.get_running_loop().call_later(0.2, request.app["stop"].set)
        return web.json_response({"ok": True})

    raise web.HTTPNotFound(text=json.dumps({"error": f"unknown action {action}"}), content_type="application/json")


# ---------------------------------------------------------------- WebSocket (used by the Godot pet)
async def ws_handler(request: web.Request) -> web.WebSocketResponse:
    hub: Hub = request.app["hub"]
    ws = web.WebSocketResponse(heartbeat=30)
    await ws.prepare(request)
    hub.clients.add(ws)
    await ws.send_str(json.dumps(hub.snapshot()))
    try:
        async for msg in ws:
            if msg.type != WSMsgType.TEXT:
                continue
            try:
                data = json.loads(msg.data)
            except json.JSONDecodeError:
                continue
            if data.get("type") == "approval_response":
                fut = hub.approvals.get(data.get("id"))
                if fut and not fut.done():
                    fut.set_result(bool(data.get("approved")))
            elif data.get("type") == "get_state":
                await ws.send_str(json.dumps(hub.snapshot()))
            elif hub.companion:
                await hub.companion.control(data, ws)
    finally:
        hub.clients.discard(ws)
    return ws


# ---------------------------------------------------------------- Loulou voice endpoints
async def voice_segment(request: web.Request) -> web.Response:
    hub: Hub = request.app["hub"]
    wav = await request.read()
    mode = request.query.get("mode", "wake")
    speaking = request.query.get("speaking") == "1"
    return web.json_response(await hub.companion.segment(wav, mode, speaking))


async def tts_audio(request: web.Request) -> web.Response:
    data = request.app["hub"].companion.tts.cache.get(request.match_info["aid"])
    if data is None:
        raise web.HTTPNotFound()
    return web.Response(body=data, content_type="audio/mpeg")


async def main(port: int) -> None:
    app = web.Application(client_max_size=8 * 1024 * 1024)
    hub = Hub(Store(DB_PATH))
    hub.companion = Companion(hub, hub.store.db)
    app["hub"] = hub
    app["stop"] = asyncio.Event()
    app.router.add_get("/ws", ws_handler)
    app.router.add_post("/api/{action}", api)
    app.router.add_get("/api/{action}", api)
    app.router.add_post("/voice/segment", voice_segment)
    app.router.add_get("/tts/{aid}.mp3", tts_audio)
    loop = asyncio.get_running_loop()
    start_hotkeys(loop, lambda name: asyncio.ensure_future(hub.broadcast({"type": "hotkey", "action": name})))
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    await web.TCPSite(runner, HOST, port).start()
    log.info("Moss Pet backend on ws://%s:%d/ws", HOST, port)
    await app["stop"].wait()
    await runner.cleanup()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=PORT)
    args = ap.parse_args()
    (ROOT / "data").mkdir(exist_ok=True)
    logging.basicConfig(filename=ROOT / "data" / "backend.log", level=logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")
    try:
        asyncio.run(main(args.port))
    except OSError as e:  # port taken = another backend already runs
        log.error("could not start: %s", e)
