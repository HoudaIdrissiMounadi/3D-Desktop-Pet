"""Backend test for Loulou without the pet: wake word, Darija STT, Claude reply, TTS audio.

Synthesizes everyday Darija sentences (a different voice than Loulou's), converts them to the
16 kHz mono WAV the pet sends, posts them to /voice/segment and prints what happens.
"""
import asyncio
import io
import json
import sys
import time

import aiohttp
import edge_tts
import numpy as np
import soundfile as sf

BASE = "http://127.0.0.1:8765"
CASES = [
    ("wake", "لولو، كيف داير الجو اليوم عندك؟ أنا عيانة شوية"),
    ("wake", "واش شفتي الماتش البارح؟ كان واعر بزاف"),  # no wake word: must be ignored
    ("wake", "لولو"),
    ("followup", "عاوني عافاك، عندي امتحان ف Python غدا وما عرفتش منين نبدا"),
]


async def to_wav(text, voice="ar-MA-JamalNeural"):
    buf = bytearray()
    async for c in edge_tts.Communicate(text, voice, rate="+5%").stream():
        if c["type"] == "audio":
            buf.extend(c["data"])
    data, sr = sf.read(io.BytesIO(bytes(buf)), dtype="float32")
    if data.ndim > 1:
        data = data.mean(axis=1)
    n = int(len(data) * 16000 / sr)
    data = np.interp(np.linspace(0, len(data) - 1, n), np.arange(len(data)), data)
    out = io.BytesIO()
    sf.write(out, np.concatenate([np.zeros(4000), data, np.zeros(4000)]), 16000, subtype="PCM_16", format="WAV")
    return out.getvalue()


async def main():
    async with aiohttp.ClientSession() as s, s.ws_connect(BASE.replace("http", "ws") + "/ws") as ws:
        async def drain(seconds):
            end = time.time() + seconds
            while time.time() < end:
                try:
                    m = await ws.receive(timeout=end - time.time())
                except asyncio.TimeoutError:
                    return
                d = json.loads(m.data)
                if d["type"] in ("chat", "speak", "voice", "usage"):
                    show = {k: v for k, v in d.items() if k in ("type", "phase", "role", "text", "emotion", "id", "provider", "usage", "tts_error")}
                    print("   ws:", json.dumps(show, ensure_ascii=False))
                    if d["type"] == "speak" and d.get("id"):
                        async with s.get(f"{BASE}/tts/{d['id']}.mp3") as r:
                            print(f"      audio {r.status} {len(await r.read())} bytes")
                        if d["kind"] in ("reply", "ack"):
                            return
        await ws.send_str(json.dumps({"type": "get_loulou"}))
        await drain(8)
        for mode, text in CASES:
            wav = await to_wav(text)
            t = time.time()
            async with s.post(f"{BASE}/voice/segment?mode={mode}", data=wav) as r:
                res = await r.json()
            print(f"\n[{mode}] said: {text}\n   -> {json.dumps(res, ensure_ascii=False)}  ({time.time()-t:.1f}s)")
            if res["action"] in ("message", "wake", "interrupt"):
                t = time.time()
                await drain(60)
                print(f"   (reply pipeline {time.time()-t:.1f}s)")


if __name__ == "__main__":
    asyncio.run(main())
