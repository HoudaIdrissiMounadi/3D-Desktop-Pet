# 3D Desktop Pet: Loulou

A small 3D moss-sprite character that lives on your Windows desktop. She walks around the screen on her own and reacts when you click her. She can talk with you in Moroccan Darija, French or English

<p align="center"><img src="docs/loulou.png" alt="Loulou, the 3D moss-sprite desktop pet" width="260"></p>

## Features

- **Transparent, always-on-top pet window** (Godot 4). Clicks outside the character pass through to your desktop.
- **Walks around on her own.** She picks a spot, speeds up gently, slows down, pauses and looks around, and stays fully on screen. Sometimes she runs a little.
- **Animations:** idle breathing, walk, run, happy jumps, curious head tilt, stretch, sit, yawn and sleep, wake-up, dance. She also looks toward your mouse pointer.
- **Soft 2D effects:** leaves at her feet, sparkles and hearts, magic dust, a wake-up glow and a small running trail. Each can be turned off.
- **Mouse interactions:**
  - Click her and she reacts with a short line.
  - Double-click to open the panel (chat, tasks, settings).
  - Drag her anywhere.
- **Voice companion (optional):**
  - Say **"Loulou"** (لولو), then your question.
  - The wake word is detected **locally** with [whisper.cpp](https://github.com/ggml-org/whisper.cpp).
- **Text chat** in the panel, if you don't want to use the microphone.

  | Tool | Pet reaction |
  |---|---|
  | `start_task` | thinks |
  | `update_progress` | works, with a progress bar |
  | `complete_task` | celebrates |
  | `fail_task` | looks sad, shows the error |
  | `request_approval` | asks you to Approve / Reject in the panel |

- **Tray icon:**
  - show / hide
  - open panel
  - mute



  - start / stop backend
  - exit
- **Global shortcuts:**
  - `Ctrl+Alt+L` talk now
  - `Ctrl+Alt+M` mute / unmute
  - `Ctrl+Alt+S` stop speaking
- **Offline fallback:** with no internet or no AI available, she answers with a few built-in lines.

## Screenshots

**Her moves:** walking, curious, dancing, happy and talking.

![Loulou walking, curious, dancing, happy and talking](docs/behaviours.png)

how she reacts to each task event.

![Loulou reacting to Claude Code task events](docs/claude_task_updates.png)


## Installation

1. **Download this repository:**
   - Either clone it with git (**Code → Clone**),
   - or **Code → Download ZIP**, then extract it.
2. **Install Python packages:**
   ```powershell
   py -3 -m pip install -r requirements.txt
   ```
3. **Get Godot 4.8.** Download *Godot Engine 4.8, Windows 64-bit* and put `Godot_v4.8-stable_win64.exe` in a folder named `runtime\` inside this project. The launcher can also find Godot in two other ways:
   - the `GODOT` environment variable, set to the full path of the exe;
   - `godot.exe` on your PATH.
4. **(Optional) Voice: whisper.cpp + model.**
   - From the [whisper.cpp releases](https://github.com/ggml-org/whisper.cpp/releases), download the Windows x64 build (`whisper-bin-x64.zip`).
   - Extract it to `tools\whisper.cpp\`, so that `tools\whisper.cpp\whisper-cli.exe` exists (a `Release\` or `bin\Release\` subfolder also works).
   - Put a ggml model in `tools\whisper.cpp\models\`:
     - **Darija** (recommended for the default language): `ggml-small-darija-q5_1.bin` from [unbre4kab1e/whisper-small-darija-ggml](https://huggingface.co/unbre4kab1e/whisper-small-darija-ggml), about 190 MB.
     - **French / English:** any standard multilingual model, such as `ggml-small.bin` or `ggml-base.bin` from [ggerganov/whisper.cpp](https://huggingface.co/ggerganov/whisper.cpp).
   - If no model named `ggml-small-darija-q5_1.bin` is found, the first `ggml-*.bin` in that folder is used.
   - Check each model's license on its page before you use it.
   - The paths can also be set with the environment variables `LOULOU_WHISPER_CLI` and `LOULOU_WHISPER_MODEL`, or with `whisper_cli` / `whisper_model` in `data\settings.json`.

## Usage

| | |
|---|---|
| **Start** | double-click `Start Loulou.bat` (starts the backend hidden, then the pet) |
| **Stop** | tray icon → *Exit (Loulou + backend)*, or double-click `Stop Loulou.bat` |

- **Click** her: a short reaction. **Double-click**: chat / tasks / settings panel. **Drag** her anywhere.
- **Talk:**
  - Say "Loulou" then your sentence, or press `Ctrl+Alt+L`. She stops walking, turns to you and listens.
  - After her answer she listens for about 8 s, so you can reply without saying her name again.
- **Microphone badge:**

  | Colour | Meaning |
  |---|---|
  | grey with a slash | mic off |
  | green | waiting for "Loulou" |
  | red | listening |
  | amber | understanding |

  Click the badge or press `Ctrl+Alt+M` to mute; the mic device is released.


```powershell
py -3 tools\mcp_demo.py
```

```powershell
py -3 tools\approval_demo.py
```

## Configuration

Open the **Settings** tab in the panel (double-click the pet). Settings are saved in `data\settings.json`, which is created on first run.

| Setting | Default |
|---|---|
| Voice (any edge-tts voice), volume, speed, pitch | `ar-MA-MounaNeural` |
| Language: Darija / French / English | Darija |
| AI brain: Claude Sonnet / Claude Haiku / offline | Sonnet |
| Wake word on/off, mic sensitivity | on |
| Walk around the desktop, walk frequency | on |
| Visual effects on/off | on |
| Spoken notifications for Claude tasks, greeting on start | on |

`followup_s` in `data\settings.json` sets how long she keeps listening after a reply (default 8 s).

An OpenAI-compatible local server (for example Ollama) can also be used. Set these keys in `data\settings.json`:

- `"ai_provider": "openai"`
- `openai_base_url`
- `openai_model`
- `openai_key_env`: the name of an environment variable that holds the key. The key itself is never stored in the file.

## Privacy

- Until the wake word is heard, audio stays on your PC. It is kept in memory, and the temporary WAV file passed to whisper.cpp is deleted right after each run.
- The reply text goes to Microsoft's Edge TTS service so it can be spoken.
- Chat history, settings and logs stay in the local `data\` folder. That folder is ignored by git.


## Project structure

```
Start Loulou.bat / Stop Loulou.bat   launchers
backend/pet_server.py   aiohttp: WebSocket hub (/ws), HTTP API (/api/*), SQLite (data/pet.db)
backend/loulou.py       voice companion: wake word + STT (whisper.cpp), TTS (edge-tts), AI brain
backend/mcp_bridge.py   MCP stdio server 
godot/                  Godot 4 project: scripts/pet.gd (window, motion, animation, panel, tray),
                        scripts/fx.gd (2D effects), scripts/voice.gd (mic + playback)
godot/assets/moss_sprite.glb   the 3D character (textures embedded)
tools/                  demo and test scripts
docs/                   screenshots
data/                   created at runtime (settings, chat, logs); not in git
```

## Known limitations

- **Windows only:** the transparent window, global hotkeys and launchers are Windows-specific.
- **Taskbar entry:** the pet also shows up as a taskbar entry; Godot can't hide it.
- **Darija speech recognition** comes from a model trained on read speech, so fast or casual speech is sometimes misheard.
- **Voice output needs internet** (edge-tts).
- **Gender in Darija lines:** the pet doesn't know who is using it. Her built-in Darija lines use forms that suit anyone; Darija has no fully neutral imperative, so a few lines are phrased as statements instead.

## License

*To be decided before publishing.*
