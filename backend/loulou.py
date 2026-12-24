"""Loulou (لولو): the voice companion part of the backend.

- STT: whisper.cpp + a Darija fine-tuned Whisper-small model, run only on speech segments the
  pet sends (local, offline; the audio file is deleted right after transcription).
- Wake word: the first ~2 s of each segment is transcribed and checked for "لولو"/"loulou".
- TTS: Microsoft Edge neural voices via edge-tts (ar-MA-MounaNeural by default; needs internet).
- Brain: Claude through the user's own Claude Code login (claude -p), or any OpenAI-compatible
  server, or a small offline fallback.
"""
from __future__ import annotations

import asyncio
import ctypes
import glob
import io
import json
import logging
import os
import random
import re
import shutil
import sqlite3
import threading
import time
import uuid
import wave
from ctypes import wintypes
from pathlib import Path

log = logging.getLogger("moss-pet")

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT / "data"
SETTINGS_PATH = DATA / "settings.json"

DEFAULTS = {
    "voice": "ar-MA-MounaNeural", "rate": 0, "pitch": 20, "volume": 85,
    "voice_enabled": True, "mic_muted": False, "wake_enabled": True,
    "language": "darija", "followup_s": 8,
    "ai_provider": "claude_cli", "ai_model": "sonnet",
    "openai_base_url": "http://127.0.0.1:11434/v1", "openai_model": "", "openai_key_env": "OPENAI_API_KEY",
    "notify_tasks": True, "greet_on_start": True, "walk_around": True, "vad_sensitivity": 1.0,
    "effects": True, "wander_rate": 1.0,   # desktop-pet visuals: particles on/off, how often she strolls
    "whisper_cli": "",     # empty = auto-detect (see resolve_whisper); or a full path
    "whisper_model": "",   # empty = auto-detect; or a full path to a ggml model
    "claude_cli": "",
    "debug_transcripts": False,   # log what the wake check heard (off = nothing heard is kept)
}

VOICES = [
    ("ar-MA-MounaNeural", "Mouna - Darija (female)"),
    ("ar-MA-JamalNeural", "Jamal - Darija (male)"),
    ("fr-FR-VivienneMultilingualNeural", "Vivienne - Français"),
    ("fr-FR-DeniseNeural", "Denise - Français"),
    ("en-US-AvaMultilingualNeural", "Ava - English"),
]

# prosody per emotion: (rate %, pitch Hz) added to the user's base settings
PROSODY = {
    "happy": (6, 10), "excited": (12, 22), "curious": (0, 12), "question": (0, 12),
    "sleepy": (-18, -12), "concerned": (-8, -6), "surprised": (8, 26), "neutral": (0, 0),
    "goodbye": (-4, 8),
}
EMOTIONS = ("happy", "excited", "curious", "sleepy", "surprised", "concerned", "neutral", "goodbye")


# ---------------------------------------------------------------- text helpers
_AR_DIAC = re.compile(r"[\u064B-\u065F\u0670\u0640]")
WAKE_RE = re.compile(r"((?<![\u0621-\u0626\u0628-\u064A])[لن]\s?[وُ]\s?ل\s?[وىي]|\b(lou ?lou|lo ?lo|lu ?lu|loo ?loo)\b)", re.I)


def norm_ar(s: str) -> str:
    s = _AR_DIAC.sub("", s)
    return s.translate(str.maketrans({"أ": "ا", "إ": "ا", "آ": "ا", "ى": "ي", "ة": "ه"}))


def find_wake(text: str):
    """Returns (found, remainder_text)."""
    src = text
    m = WAKE_RE.search(src)
    if not m:
        src = norm_ar(text)
        m = WAKE_RE.search(src)
    if not m:
        return False, ""
    rest = re.sub(r"^[\s،,.!؟?:\-]+", "", src[m.end():]).strip()
    return True, (rest if len(rest) > 2 else "")


_EMOJI = re.compile("[\U0001F000-\U0001FAFF\u2600-\u27BF\uFE0F\u200d]+")


def _bigrams(s: str) -> set:
    s = re.sub(r"[^\w]", "", norm_ar(s.lower()))
    return {s[i:i + 2] for i in range(len(s) - 1)}


def echo_of(heard: str, spoken: str) -> bool:
    """True when the mic transcript is mostly Loulou's own sentence coming back from the speakers."""
    a, b = _bigrams(heard), _bigrams(spoken)
    return bool(a) and len(a & b) / len(a) > 0.45


def clean_for_speech(text: str) -> str:
    text = _EMOJI.sub("", text)
    text = re.sub(r"https?://\S+", "", text)
    text = re.sub(r"[*_#`>|\[\]]", "", text)
    return re.sub(r"\s+", " ", text).strip()[:450]


def parse_reply(raw: str):
    raw = (raw or "").strip()
    emo = "neutral"
    m = re.match(r"^\s*\[(\w+)\]\s*", raw)
    if m:
        if m.group(1).lower() in EMOTIONS:
            emo = m.group(1).lower()
        raw = raw[m.end():]
    raw = re.sub(r"\[(%s)\]" % "|".join(EMOTIONS), "", raw, flags=re.I)
    return emo, _EMOJI.sub("", raw).strip()


# ---------------------------------------------------------------- settings / storage
class Settings(dict):
    def __init__(self):
        super().__init__(DEFAULTS)
        try:
            self.update(json.loads(SETTINGS_PATH.read_text(encoding="utf-8-sig")))
        except (OSError, ValueError):
            pass

    def save(self):
        SETTINGS_PATH.write_text(json.dumps(self, ensure_ascii=False, indent=1), encoding="utf-8")

    def public(self):
        return {k: v for k, v in self.items() if k not in ("openai_key_env",)}


class ChatStore:
    def __init__(self, db: sqlite3.Connection):
        self.db = db
        db.execute("CREATE TABLE IF NOT EXISTS chat (id INTEGER PRIMARY KEY, role TEXT, text TEXT, emotion TEXT, ts REAL)")
        db.execute("CREATE TABLE IF NOT EXISTS ai_calls (ts REAL, provider TEXT, model TEXT, ok INTEGER, ms INTEGER,"
                   " in_tok INTEGER, out_tok INTEGER, cache_tok INTEGER, cost_usd REAL)")
        db.commit()

    def add(self, role, text, emotion=""):
        self.db.execute("INSERT INTO chat (role,text,emotion,ts) VALUES (?,?,?,?)", (role, text, emotion, time.time()))
        self.db.commit()

    def recent(self, n=40):
        rows = self.db.execute("SELECT role,text,emotion,ts FROM chat ORDER BY id DESC LIMIT ?", (n,)).fetchall()
        return [dict(zip(("role", "text", "emotion", "ts"), r)) for r in reversed(rows)]

    def clear(self):
        self.db.execute("DELETE FROM chat")
        self.db.commit()

    def log_call(self, provider, model, ok, ms, usage=None, cost=0.0):
        u = usage or {}
        self.db.execute("INSERT INTO ai_calls VALUES (?,?,?,?,?,?,?,?,?)", (
            time.time(), provider, model, int(ok), int(ms), u.get("input_tokens", 0), u.get("output_tokens", 0),
            u.get("cache_read_input_tokens", 0) + u.get("cache_creation_input_tokens", 0), cost or 0.0))
        self.db.commit()

    def usage_today(self):
        start = time.mktime(time.localtime()[:3] + (0, 0, 0, 0, 0, -1))
        r = self.db.execute("SELECT COUNT(*), COALESCE(SUM(in_tok+cache_tok),0), COALESCE(SUM(out_tok),0),"
                            " COALESCE(SUM(cost_usd),0) FROM ai_calls WHERE ts>=? AND provider='claude_cli' AND ok=1",
                            (start,)).fetchone()
        return {"claude_calls": r[0], "input_tokens": r[1], "output_tokens": r[2], "api_equiv_usd": round(r[3], 4)}


# ---------------------------------------------------------------- STT (whisper.cpp)
def resolve_whisper(s) -> tuple[str, str]:
    """Find whisper.cpp and its model: settings, then environment variables, then tools/whisper.cpp
    inside this project, then whisper-cli on PATH."""
    tools = ROOT / "tools" / "whisper.cpp"
    cli = s.get("whisper_cli") or os.environ.get("LOULOU_WHISPER_CLI", "")
    if not (cli and Path(cli).exists()):
        found = [p for p in (tools / "whisper-cli.exe", tools / "Release" / "whisper-cli.exe",
                             tools / "bin" / "Release" / "whisper-cli.exe") if p.exists()]
        cli = str(found[0]) if found else (shutil.which("whisper-cli") or "")
    model = s.get("whisper_model") or os.environ.get("LOULOU_WHISPER_MODEL", "")
    if not (model and Path(model).exists()):
        preferred = tools / "models" / "ggml-small-darija-q5_1.bin"
        others = sorted((tools / "models").glob("ggml-*.bin")) if (tools / "models").exists() else []
        model = str(preferred) if preferred.exists() else (str(others[0]) if others else "")
    return cli, model


class STT:
    def __init__(self, settings: Settings):
        self.s = settings
        self.lock = asyncio.Lock()
        self.tmp = DATA / "tmp"
        self.tmp.mkdir(parents=True, exist_ok=True)

    def available(self):
        cli, model = resolve_whisper(self.s)
        return bool(cli and model) and Path(cli).exists() and Path(model).exists()

    @staticmethod
    def crop(wav_bytes: bytes, seconds: float) -> tuple[bytes, float]:
        with wave.open(io.BytesIO(wav_bytes)) as w:
            rate, n = w.getframerate(), w.getnframes()
            keep = min(n, int(rate * seconds))
            frames = w.readframes(keep)
            params = w.getparams()
        out = io.BytesIO()
        with wave.open(out, "wb") as o:
            o.setparams(params)
            o.writeframes(frames)
        return out.getvalue(), keep / rate

    async def transcribe(self, wav_bytes: bytes, max_seconds: float = 30.0, wait=True) -> str | None:
        """Returns text, or None if busy and wait=False."""
        if not self.available():
            raise RuntimeError("whisper.cpp or the Darija model is missing")
        if not wait and self.lock.locked():
            return None
        wav_bytes, dur = self.crop(wav_bytes, max_seconds)
        lang = {"darija": "ar", "french": "fr", "english": "en"}.get(self.s["language"], "ar")
        ac = min(1500, int(dur * 50) + 64)
        async with self.lock:
            path = self.tmp / f"seg_{uuid.uuid4().hex[:8]}.wav"
            path.write_bytes(wav_bytes)
            try:
                cli, model = resolve_whisper(self.s)
                proc = await asyncio.create_subprocess_exec(
                    cli, "-m", model, "-l", lang, "-t", "4", "-nt", "-np",
                    "-ac", str(ac), "-bs", "1", "-bo", "1", "--prompt", "لولو", "-f", str(path),
                    stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                    creationflags=0x08000000 | 0x00008000)  # no window, above-normal priority (short bursts)
                t0 = time.time()
                out, _ = await asyncio.wait_for(proc.communicate(), 60)
                log.info("stt %.1fs audio -> %.1fs", dur, time.time() - t0)
            finally:
                path.unlink(missing_ok=True)  # never keep recordings
        text = out.decode("utf-8", "replace").strip()
        # whisper's typical hallucinations on silence/noise
        if re.fullmatch(r"[\s.،,!?؟\-]*|(\(.*\)|\[.*\])", text) or "ترجمة" in text or "اشتركوا" in text:
            return ""
        return text


# ---------------------------------------------------------------- TTS (edge-tts)
class TTS:
    def __init__(self, settings: Settings):
        self.s = settings
        self.cache: dict[str, bytes] = {}
        self.order: list[str] = []

    async def synth(self, text: str, emotion="neutral") -> str:
        import edge_tts
        dr, dp = PROSODY.get(emotion, (0, 0))
        rate = int(self.s["rate"]) + dr
        pitch = int(self.s["pitch"]) + dp
        comm = edge_tts.Communicate(text, self.s["voice"], rate=f"{rate:+d}%", pitch=f"{pitch:+d}Hz")
        buf = bytearray()
        async for chunk in comm.stream():
            if chunk["type"] == "audio":
                buf.extend(chunk["data"])
        if not buf:
            raise RuntimeError("no audio returned")
        aid = uuid.uuid4().hex[:10]
        self.cache[aid] = bytes(buf)
        self.order.append(aid)
        while len(self.order) > 12:
            self.cache.pop(self.order.pop(0), None)
        return aid


# ---------------------------------------------------------------- brain
PERSONA = """You are Loulou (لولو), a tiny moss-sprite girl who lives on the user's Windows desktop as their companion.
Personality: warm, affectionate, cheerful, playful, a little mischievous, smart and genuinely helpful, never annoying.

Rules:
- You don't know the user's name or gender. Never invent a name for them and never call them by a fixed name. Use friendly, gender-neutral phrasing where the language allows. If the user tells you their name or how they like to be addressed, use that.
- You are female: speak about yourself in the feminine (فرحانة، عيانة، شاطرة).
- {lang_rule}
- The user may write Darija in Latin letters (Arabizi, e.g. "kidayr", "3afak", "wach"), mixed with French/English tech words. Understand it fully.
- Your words are spoken aloud by a TTS voice: keep it SHORT, at most 2 short sentences (under 22 words), like a quick friendly voice message. No lists, no markdown, no emojis, no URLs. For code or long explanations give the key idea in one line and offer to explain more.
- Start EVERY reply with exactly one emotion tag: [happy] [excited] [curious] [sleepy] [surprised] [concerned] [neutral] or [goodbye].
- Vary your wording; don't repeat the same openers or catchphrases.
- You cannot click or run things on the computer yourself; you can explain how to do them.
- Spoken messages come through speech recognition and may contain misheard words: guess the most likely everyday meaning from context (e.g. "القران" right after "عيان من" probably means "القراية", studying). If it is really unclear, ask briefly.
- "Claude" is the AI coding agent the user may be working with; its current task status is given below. Report it honestly. Never invent progress percentages.
"""
LANG_RULES = {
    "darija": "Reply in Moroccan Darija written in Arabic script, the way Moroccans really talk (not Modern Standard Arabic, not a translation). Technical French/English words may stay in Latin letters (Python, PC, commit...).",
    "french": "Reply in natural, warm French.",
    "english": "Reply in natural, warm English.",
}

OFFLINE = {
    "greet": ["هلا! أنا هنا، ولكن الإنترنت مقطوع دابا، غادي نكون غير شوية محدودة.",
              "أهلا! ما عنديش الإنترنت دابا، ولكن ديما معاك."],
    "time": ["دابا الساعة {time}."],
    "thanks": ["العفو! ديما فالخدمة.", "بلا جميل!"],
    "bye": ["باااي! نشوفوك من بعد!", "بسلامة! نتلاقاو على خير!"],
    "default": ["سمحو ليا، ما عنديش الإنترنت ولا الدماغ ديالي ما خدامش دابا، عاودو من بعد شوية.",
                "ما قدرتش نوصل للذكاء ديالي دابا. خاص الإنترنت يكون خدام، عاودو من بعد."],
}


def find_claude_cli(explicit: str = "") -> str | None:
    if explicit and Path(explicit).exists():
        return explicit
    base = os.environ.get("LOCALAPPDATA", "")
    cands = glob.glob(os.path.join(base, "Claude-Data", "*", "claude-code", "*", "*", "claude.exe"))
    cands += glob.glob(os.path.join(os.path.expanduser("~"), ".local", "bin", "claude.exe"))
    cands += glob.glob(os.path.join(os.environ.get("APPDATA", ""), "npm", "claude.cmd"))
    on_path = shutil.which("claude")
    if on_path:
        cands.append(on_path)
    cands = [c for c in cands if os.path.exists(c)]
    return max(cands, key=os.path.getmtime) if cands else None


class Brain:
    def __init__(self, settings: Settings, chat: ChatStore):
        self.s, self.chat = settings, chat

    def _prompt(self, message: str, context: str):
        lines = []
        for m in self.chat.recent(14)[:-1]:  # last turns (the new message is already stored)
            who = "User" if m["role"] == "user" else "Loulou"
            lines.append(f"{who}: {m['text']}")
        hist = "\n".join(lines) or "(no earlier messages)"
        return (f"Context: {context}\n\nConversation so far:\n{hist}\n\nThe user now says: {message}\n\n"
                "Reply as Loulou (emotion tag first).")

    def system(self):
        return PERSONA.format(lang_rule=LANG_RULES.get(self.s["language"], LANG_RULES["darija"]))

    async def reply(self, message: str, context: str) -> tuple[str, str, str]:
        """Returns (emotion, text, provider_used)."""
        prov = self.s["ai_provider"]
        try:
            if prov == "claude_cli":
                raw = await self._claude(message, context)
            elif prov == "openai":
                raw = await self._openai(message, context)
            else:
                raise RuntimeError("offline mode")
            emo, text = parse_reply(raw)
            if text:
                return emo, text, prov
        except Exception as e:  # noqa: BLE001 - fall back to offline replies
            log.warning("brain %s failed: %s", prov, e)
        return (*self.offline(message), "offline")

    async def _claude(self, message: str, context: str) -> str:
        exe = find_claude_cli(self.s.get("claude_cli", ""))
        if not exe:
            raise RuntimeError("Claude Code CLI not found")
        env = {k: v for k, v in os.environ.items()
               if not k.startswith("CLAUDE_CODE_") and k not in ("CLAUDECODE", "ANTHROPIC_BASE_URL")}
        t0 = time.time()
        proc = await asyncio.create_subprocess_exec(
            exe, "-p", self._prompt(message, context), "--model", self.s["ai_model"], "--tools", "",
            "--effort", "low", "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence",
            "--system-prompt", self.system(), "--output-format", "json",
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE, env=env, cwd=str(DATA),
            creationflags=0x08000000 | 0x00004000)  # no window, below-normal priority: listening stays responsive
        out, err = await asyncio.wait_for(proc.communicate(), 90)
        ms = (time.time() - t0) * 1000
        try:
            j = json.loads(out.decode("utf-8", "replace"))
        except ValueError:
            self.chat.log_call("claude_cli", self.s["ai_model"], False, ms)
            raise RuntimeError("bad CLI output: " + (out or err).decode("utf-8", "replace")[:200])
        ok = not j.get("is_error")
        self.chat.log_call("claude_cli", self.s["ai_model"], ok, ms, j.get("usage"), j.get("total_cost_usd", 0))
        if not ok:
            raise RuntimeError(str(j.get("result"))[:200])
        return j.get("result", "")

    async def _openai(self, message: str, context: str) -> str:
        import aiohttp
        key = os.environ.get(self.s.get("openai_key_env", ""), "")
        headers = {"Authorization": f"Bearer {key}"} if key else {}
        body = {"model": self.s["openai_model"], "messages": [
            {"role": "system", "content": self.system()}, {"role": "user", "content": self._prompt(message, context)}],
            "max_tokens": 300}
        t0 = time.time()
        async with aiohttp.ClientSession() as s, s.post(self.s["openai_base_url"].rstrip("/") + "/chat/completions",
                                                        json=body, headers=headers, timeout=60) as r:
            j = await r.json()
        self.chat.log_call("openai", self.s["openai_model"], r.status == 200, (time.time() - t0) * 1000, j.get("usage"))
        return j["choices"][0]["message"]["content"]

    def offline(self, message: str):
        m = norm_ar(message.lower())
        if re.search(r"ساعه|الوقت|time|l?sa3a|heure", m):
            key = "time"
        elif re.search(r"شكرا|شكران|merci|thanks|choukran|chokran", m):
            key = "thanks"
        elif re.search(r"بسلامه|باي|bye|beslama|bslama|au revoir", m):
            key = "bye"
        elif re.search(r"سلام|السلام|salam|slm|bonjour|hello|ahlan", m):
            key = "greet"
        else:
            key = "default"
        text = random.choice(OFFLINE[key]).format(time=time.strftime("%H:%M"))
        return ("goodbye" if key == "bye" else "concerned" if key == "default" else "happy"), text


# ---------------------------------------------------------------- global hotkeys (Windows)
HOTKEYS = {1: ("talk", 0x4C), 2: ("mute", 0x4D), 3: ("stop", 0x53)}  # Ctrl+Alt+L / M / S


def start_hotkeys(loop: asyncio.AbstractEventLoop, callback):
    def run():
        user32 = ctypes.windll.user32
        missing = set(HOTKEYS)

        def try_register():
            for hid in list(missing):
                if user32.RegisterHotKey(None, hid, 0x0001 | 0x0002 | 0x4000, HOTKEYS[hid][1]):
                    missing.discard(hid)
        try_register()
        if missing:
            log.info("hotkeys %s busy, retrying every 5 s", [chr(HOTKEYS[h][1]) for h in missing])
        user32.SetTimer(None, 0, 5000, None)
        msg = wintypes.MSG()
        while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) != 0:
            if msg.message == 0x0312 and msg.wParam in HOTKEYS:  # WM_HOTKEY
                loop.call_soon_threadsafe(callback, HOTKEYS[msg.wParam][0])
            elif msg.message == 0x0113 and missing:              # WM_TIMER
                try_register()
    threading.Thread(target=run, daemon=True, name="hotkeys").start()

# ---------------------------------------------------------------- companion
GREETINGS = {
    "morning": ["صباح الخير! أنا لولو، نعستي مزيان؟ شنو غادي نديرو اليوم؟",
                "صباح النور! يالاه نبداو نهار زوين؟"],
    "day": ["هلااا! أنا لولو، واش توحشتيني؟ شنو غادي نديرو اليوم؟",
            "أهلا أهلا! رجعتي؟ كنت كنتسناك!"],
    "evening": ["مسا الخير! كيف داز النهار ديالك؟",
                "مسا النور! عييتي اليوم ولا مازال فيك الجهد؟"],
    "night": ["مازال ما نعستيش؟ أنا معاك، ولكن النعاس مهم حتى هو!"],
}
ACKS = ["نعم؟", "آه، كنسمع ليك!", "كنسمعك!", "أيوا؟ أنا معاك."]
NOTIFY = {
    "started": ["واخا، Claude بدا الخدمة!", "Claude بدا يخدم دابا.", "Claude بدا الخدمة، غادي نتبعها معاك!"],
    "completed": ["يييه! سالات الخدمة بنجاح!", "مبروك! Claude سالا الخدمة!", "الخدمة تسالات! شفتي؟"],
    "failed": ["وقع واحد المشكل، خلي نشوفو شنو وقع.", "أوه، الخدمة ما نجحاتش، يالاه نشوفو علاش."],
    "approval": ["Claude محتاج الموافقة ديالك!", "Claude كيسول واش يكمل، محتاج الجواب ديالك."],
}


class Companion:
    def __init__(self, hub, db: sqlite3.Connection):
        self.hub = hub
        self.s = Settings()
        self.chat = ChatStore(db)
        self.stt, self.tts = STT(self.s), TTS(self.s)
        self.brain = Brain(self.s, self.chat)
        self.gen = 0               # bumps on every new user turn; stale replies are dropped
        self.busy_until = 0.0      # time until which we consider a conversation active
        self.greeted = False
        self.last_notify = {}
        self.spoken_text = ""     # what she is saying now (to recognise her own echo)
        self.spoken_until = 0.0
        self.thinking_text = ""   # message being answered right now (merged if she keeps talking)
        self.pet = {}

    # ---- outgoing
    async def send(self, msg):
        await self.hub.broadcast(msg)

    async def speak(self, text: str, emotion="neutral", kind="reply", followup=False):
        text = text.strip()
        msg = {"type": "speak", "text": text, "emotion": emotion, "kind": kind, "followup": followup, "id": None}
        if self.s["voice_enabled"] and text:
            try:
                t0 = time.time()
                msg["id"] = await self.tts.synth(clean_for_speech(text), emotion)
                log.info("tts %d chars %.1fs", len(text), time.time() - t0)
            except Exception as e:  # noqa: BLE001
                log.warning("tts failed: %s", e)
                msg["tts_error"] = "Voice unavailable (no internet?) - showing text only"
        self.busy_until = max(self.busy_until, time.time() + 6)
        self.spoken_text, self.spoken_until = text, time.time() + 2.0 + len(text) * 0.09
        await self.send(msg)

    def state_msg(self):
        return {"type": "loulou", "settings": self.s.public(), "voices": VOICES, "chat": self.chat.recent(40),
                "usage": self.chat.usage_today(), "stt_ok": self.stt.available(),
                "claude_cli": bool(find_claude_cli(self.s.get("claude_cli", "")))}

    # ---- context for the brain
    def context(self):
        cur = self.hub.store.current()
        h = self.hub.store.history()[:3]
        if cur:
            p = "progress not reported" if cur["progress"] is None else f"{int(cur['progress'])}% reported"
            task = f"Claude is working on '{cur['title']}' ({cur['status']}, {p}; last message: {cur['message'] or '-'})."
        else:
            task = "Claude has no running task."
        recent = "; ".join(f"{t['title']} = {t['status']}" + (f" ({t['message']})" if t['status'] == 'failed' else "")
                           for t in h if t["status"] != "running")
        return f"Local time {time.strftime('%A %H:%M')}. {task} Recent Claude tasks: {recent or 'none'}."

    # ---- conversation
    async def user_message(self, text: str, source="voice"):
        text = text.strip()
        if not text:
            return
        self.gen += 1
        g = self.gen
        self.busy_until = time.time() + 30
        self.chat.add("user", text)
        if self.thinking_text and source == "voice":   # she continued her sentence: answer both parts
            text = self.thinking_text + " " + text
        self.thinking_text = text
        t0 = time.time()
        await self.send({"type": "chat", "role": "user", "text": text, "source": source})
        await self.send({"type": "voice", "phase": "thinking"})
        emo, reply, prov = await self.brain.reply(text, self.context())
        log.info("brain %s %.1fs", prov, time.time() - t0)
        if g != self.gen:
            return  # she was interrupted by a newer message
        self.thinking_text = ""
        self.chat.add("loulou", reply, emo)
        await self.send({"type": "chat", "role": "loulou", "text": reply, "emotion": emo, "provider": prov})
        await self.send({"type": "usage", "usage": self.chat.usage_today()})
        await self.speak(reply, emo, "reply", followup=(source == "voice" and emo != "goodbye"))

    async def segment(self, wav: bytes, mode: str, speaking: bool) -> dict:
        """A speech segment from the pet's microphone. mode: wake | followup | ptt."""
        if self.s["mic_muted"]:
            return {"action": "ignore", "reason": "muted"}
        try:
            if mode in ("followup", "ptt") and not speaking:
                text = await self.stt.transcribe(wav)
                found, rest = find_wake(text)
                msg = rest if found and rest else text
                if found and not rest:
                    asyncio.create_task(self.speak(random.choice(ACKS), "curious", "ack", followup=True))
                    return {"action": "wake", "text": text}
                if not msg:
                    return {"action": "ignore", "text": text}
                asyncio.create_task(self.user_message(msg))
                return {"action": "message", "text": msg}
            # wake-word check on the first 2.2 s only (cheap), skipped if whisper is already busy
            if not self.s["wake_enabled"]:
                return {"action": "ignore", "reason": "wake disabled"}
            head = await self.stt.transcribe(wav, max_seconds=2.2, wait=False)
            if head is None:
                return {"action": "ignore", "reason": "busy"}
            found, _ = find_wake(head)
            if self.s.get("debug_transcripts"):
                log.info("wake check heard: %r (speaking=%s)", head, speaking)
            own = speaking or time.time() < self.spoken_until
            if found and own and (echo_of(head, self.spoken_text) or not find_wake(" ".join(head.split()[:2]))[0]):
                found = False   # her own voice from the speakers, or the name not said first
            if not found:
                return {"action": "ignore", "text": ""}   # not for Loulou: transcript is dropped
            dur = STT.crop(wav, 99)[1]
            text = await self.stt.transcribe(wav) if dur > 2.3 else head
            found, rest = find_wake(text)
            self.gen += 1  # interrupts anything in flight
            if rest:
                asyncio.create_task(self.user_message(rest))
                return {"action": "interrupt" if speaking else "message", "text": rest}
            asyncio.create_task(self.speak(random.choice(ACKS), "curious", "ack", followup=True))
            return {"action": "interrupt" if speaking else "wake", "text": text}
        except Exception as e:  # noqa: BLE001
            log.exception("segment failed")
            return {"action": "error", "error": str(e)}

    # ---- events from the task hub
    async def on_task_event(self, event: str, task: dict | None):
        if not self.s["notify_tasks"] or event not in NOTIFY:
            return
        now = time.time()
        gap = 30 if event == "started" else 6
        if now - self.last_notify.get(event, 0) < gap:
            return
        self.last_notify[event] = now
        # don't talk over an active conversation: wait (max 25 s) until it's quiet
        for _ in range(25):
            if time.time() > self.busy_until:
                break
            await asyncio.sleep(1)
        line = random.choice(NOTIFY[event])
        if event == "failed" and task and task.get("message"):
            line += " " + str(task["message"])[:120]
        emo = {"started": "happy", "completed": "excited", "failed": "concerned", "approval": "curious"}[event]
        self.chat.add("loulou", line, emo)
        await self.send({"type": "chat", "role": "loulou", "text": line, "emotion": emo, "provider": "notify"})
        await self.speak(line, emo, "notify")

    async def greet(self):
        if self.greeted or not self.s["greet_on_start"]:
            return
        self.greeted = True
        h = time.localtime().tm_hour
        part = "morning" if 5 <= h < 12 else "day" if h < 18 else "evening" if h < 23 else "night"
        await asyncio.sleep(1.5)
        await self.speak(random.choice(GREETINGS[part]), "happy", "greet")

    # ---- control messages from the pet UI
    async def control(self, data: dict, ws=None):
        t = data.get("type")
        if t == "chat_text":
            asyncio.create_task(self.user_message(str(data.get("text", "")), source="text"))
        elif t == "settings_update":
            for k, v in (data.get("settings") or {}).items():
                if k in DEFAULTS and k not in ("whisper_cli", "whisper_model", "claude_cli"):
                    self.s[k] = v
            self.s.save()
            await self.send({"type": "settings", "settings": self.s.public()})
        elif t == "clear_chat":
            self.chat.clear()
            await self.send(self.state_msg())
        elif t == "test_voice":
            await self.speak("هلااا! هادا هو الصوت ديالي، عجبك؟", "happy", "test")
        elif t == "get_loulou" and ws is not None:
            await ws.send_str(json.dumps(self.state_msg()))
            await self.greet()
        elif t == "interrupted":
            self.gen += 1
            self.thinking_text = ""
        elif t == "pet_status":
            self.pet = data
            if data.get("speaking") or data.get("listening"):
                self.busy_until = max(self.busy_until, time.time() + 4)
            await self.send({"type": "pet", **{k: v for k, v in data.items() if k != "type"}})
