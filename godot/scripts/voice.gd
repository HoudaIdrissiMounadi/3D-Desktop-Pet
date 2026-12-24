extends Node
## Loulou's ears and mouth: microphone capture + energy VAD -> speech segments (16 kHz WAV) sent
## to the local backend, and playback of her TTS replies with a live level for the mouth.
## Nothing is recorded to disk here; segments live in memory only until they are uploaded.

signal mic_state(s: String)          # "off", "wake", "listen", "recording", "processing"
signal result(d: Dictionary)          # backend decision for a segment
signal playback_started
signal playback_finished(followup: bool)

const BASE := "http://127.0.0.1:8765"
const FRAME := 320                    # 20 ms at 16 kHz

var muted := true
var sensitivity := 1.0
var volume := 0.85
var listen_until := 0.0               # follow-up / push-to-talk window (seconds, engine time)
var speaking := false
var level := 0.0                      # last mic frame RMS (debug / UI)

var _capture: AudioEffectCapture
var _mic: AudioStreamPlayer
var _voice: AudioStreamPlayer
var _voice_bus := 0
var _step := 3.0
var _acc := 0.0
var _sum := 0.0
var _cnt := 0
var _frame := PackedFloat32Array()
var _preroll: Array[PackedFloat32Array] = []
var _seg := PackedFloat32Array()
var _seg_mode := "wake"
var _in_speech := false
var _loud := 0
var _quiet := 0
var _noise := 0.004
var _up: HTTPRequest
var _uploading := false
var _queue: Array = []
var _tts: HTTPRequest
var _pending_followup := false
var _now := 0.0
var _last_state := ""
var _debug := OS.get_cmdline_user_args().has("--voice-debug")
var _dbg_t := 0.0
var _dbg_max := 0.0
var _dbg_frames := 0


func _ready() -> void:
	var sink := AudioServer.bus_count
	AudioServer.add_bus(sink)
	AudioServer.set_bus_name(sink, "Sink")
	AudioServer.set_bus_mute(sink, true)             # mic audio is analysed, never played back
	var mb := AudioServer.bus_count
	AudioServer.add_bus(mb)
	AudioServer.set_bus_name(mb, "Mic")
	AudioServer.set_bus_send(mb, "Sink")
	_capture = AudioEffectCapture.new()
	_capture.buffer_length = 0.5
	AudioServer.add_bus_effect(mb, _capture)
	_voice_bus = AudioServer.bus_count
	AudioServer.add_bus(_voice_bus)
	AudioServer.set_bus_name(_voice_bus, "Voice")
	AudioServer.set_bus_send(_voice_bus, "Master")

	_mic = AudioStreamPlayer.new()
	_mic.stream = AudioStreamMicrophone.new()
	_mic.bus = "Mic"
	add_child(_mic)
	_voice = AudioStreamPlayer.new()
	_voice.bus = "Voice"
	_voice.finished.connect(_on_voice_finished)
	add_child(_voice)
	_up = HTTPRequest.new()
	_up.timeout = 90
	_up.request_completed.connect(_on_upload_done)
	add_child(_up)
	_tts = HTTPRequest.new()
	_tts.timeout = 30
	_tts.request_completed.connect(_on_tts_done)
	add_child(_tts)
	_step = AudioServer.get_mix_rate() / 16000.0


# ------------------------------------------------------------------ public
func set_muted(m: bool) -> void:
	if m == muted:
		return
	muted = m
	_in_speech = false
	_preroll.clear()
	if m:
		_mic.stop()                                    # releases the microphone device
	else:
		_capture.clear_buffer()
		_mic.play()
	mic_state.emit(state_name())


func open_listen(seconds: float) -> void:
	listen_until = _now + seconds
	mic_state.emit(state_name())


func close_listen() -> void:
	listen_until = 0.0
	mic_state.emit(state_name())


func is_listening() -> bool:
	return _now < listen_until


func state_name() -> String:
	if muted:
		return "off"
	if _in_speech:
		return "recording"
	if _uploading and _seg_mode != "wake":
		return "processing"
	return "listen" if is_listening() else "wake"


func play(id: String, followup: bool) -> void:
	_pending_followup = followup
	_tts.cancel_request()
	_tts.request(BASE + "/tts/%s.mp3" % id)


func stop_playback() -> void:
	_tts.cancel_request()
	if _voice.playing or speaking:
		_voice.stop()
		speaking = false
		playback_finished.emit(false)


func mouth_level() -> float:
	if not speaking:
		return 0.0
	var db := AudioServer.get_bus_peak_volume_left_db(_voice_bus, 0)
	return clampf((db + 40.0) / 30.0, 0.0, 1.0)


# ------------------------------------------------------------------ capture + VAD
func _process(delta: float) -> void:
	_now += delta
	var sn := state_name()
	if sn != _last_state:                              # e.g. the follow-up window just closed
		_last_state = sn
		mic_state.emit(sn)
	if _debug and _now - _dbg_t > 3.0:
		_dbg_t = _now
		print("[voice] muted=%s mic_playing=%s frames=%d max_rms=%.4f noise=%.4f speaking=%s uploading=%s state=%s" % [muted, _mic.playing, _dbg_frames, _dbg_max, _noise, speaking, _uploading, state_name()])
		_dbg_max = 0.0
		_dbg_frames = 0
	if muted:
		return
	if not _mic.playing:
		_mic.play()                                    # the input stream can stop on device changes
	var n := _capture.get_frames_available()
	if n <= 0:
		return
	var buf := _capture.get_buffer(n)
	for v in buf:                                      # box-filter downsample to 16 kHz mono
		_sum += (v.x + v.y) * 0.5
		_cnt += 1
		_acc += 1.0
		if _acc >= _step:
			_acc -= _step
			_frame.append(_sum / _cnt)
			_sum = 0.0
			_cnt = 0
			if _frame.size() == FRAME:
				_on_frame(_frame)
				_frame = PackedFloat32Array()


func _on_frame(f: PackedFloat32Array) -> void:
	var e := 0.0
	for s in f:
		e += s * s
	var rms := sqrt(e / FRAME)
	level = rms
	_dbg_frames += 1
	_dbg_max = maxf(_dbg_max, rms)
	var thr := maxf(0.0035, _noise * 3.5) / sensitivity   # laptop mics are quiet (~0.005-0.03 RMS)
	if speaking:
		thr *= 3.0                                     # her own voice from the speakers
	if not _in_speech:
		_preroll.append(f)
		if _preroll.size() > 15:                        # 300 ms kept before speech starts
			_preroll.pop_front()
		if rms > thr:
			_loud += 1
		else:
			_loud = 0
			_noise = clampf(lerpf(_noise, rms, 0.02), 0.0015, 0.05)
		if _loud >= 3:
			_in_speech = true
			_quiet = 0
			_seg_mode = ("ptt" if listen_until - _now > 0.0 else "wake")
			if _seg_mode == "ptt":
				_seg_mode = "followup"
			_seg = PackedFloat32Array()
			for p in _preroll:
				_seg.append_array(p)
			_preroll.clear()
			mic_state.emit("recording")
	else:
		_seg.append_array(f)
		_quiet = _quiet + 1 if rms < thr * 0.7 else 0
		var secs := _seg.size() / 16000.0
		var end_frames := 38 if _seg_mode == "wake" else 65   # 0.75 s / 1.3 s of silence ends it
		if _quiet >= end_frames or secs > 14.0:
			_in_speech = false
			_loud = 0
			if secs - _quiet * 0.02 >= 0.35:
				_send(_seg, _seg_mode)
			_seg = PackedFloat32Array()
			mic_state.emit(state_name())


func _send(samples: PackedFloat32Array, mode: String) -> void:
	if _debug:
		print("[voice] segment %.2fs mode=%s" % [samples.size() / 16000.0, mode])
	if _uploading:
		if mode == "wake":                              # keep only the newest pending wake check
			_queue = _queue.filter(func(q): return q[1] != "wake")
		_queue.append([samples, mode])
		return
	_uploading = true
	var url := BASE + "/voice/segment?mode=%s&speaking=%d" % [mode, 1 if speaking else 0]
	var err := _up.request_raw(url, ["Content-Type: audio/wav"], HTTPClient.METHOD_POST, _wav(samples))
	if err != OK:
		_uploading = false
	mic_state.emit(state_name())


func _on_upload_done(_res: int, code: int, _h: PackedStringArray, body: PackedByteArray) -> void:
	_uploading = false
	var d = JSON.parse_string(body.get_string_from_utf8()) if code == 200 else null
	if typeof(d) != TYPE_DICTIONARY:
		d = {"action": "error", "error": "backend unreachable (%d)" % code}
	result.emit(d)
	if not _queue.is_empty():
		var q = _queue.pop_front()
		_send(q[0], q[1])
	mic_state.emit(state_name())


static func _wav(samples: PackedFloat32Array) -> PackedByteArray:
	var n := samples.size()
	var peak := 0.0001
	for s in samples:
		peak = maxf(peak, absf(s))
	var gain := minf(8.0, 0.9 / peak)                  # quiet laptop mics: normalise
	var b := PackedByteArray()
	b.resize(44 + n * 2)
	b.encode_u32(0, 0x46464952)    # RIFF
	b.encode_u32(4, 36 + n * 2)
	b.encode_u32(8, 0x45564157)    # WAVE
	b.encode_u32(12, 0x20746d66)   # "fmt "
	b.encode_u32(16, 16)
	b.encode_u16(20, 1)
	b.encode_u16(22, 1)
	b.encode_u32(24, 16000)
	b.encode_u32(28, 32000)
	b.encode_u16(32, 2)
	b.encode_u16(34, 16)
	b.encode_u32(36, 0x61746164)   # data
	b.encode_u32(40, n * 2)
	for i in n:
		b.encode_s16(44 + i * 2, clampi(int(samples[i] * gain * 32767.0), -32768, 32767))
	return b


# ------------------------------------------------------------------ playback
func _on_tts_done(_res: int, code: int, _h: PackedStringArray, body: PackedByteArray) -> void:
	if code != 200 or body.is_empty():
		playback_finished.emit(_pending_followup)
		return
	var st := AudioStreamMP3.new()
	st.data = body
	_voice.stream = st
	_voice.volume_db = linear_to_db(maxf(volume, 0.001))
	_voice.play()
	speaking = true
	playback_started.emit()


func _on_voice_finished() -> void:
	speaking = false
	playback_finished.emit(_pending_followup)
