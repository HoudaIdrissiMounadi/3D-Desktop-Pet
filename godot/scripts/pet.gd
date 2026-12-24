extends Node3D
## Loulou (لولو): the Moss Sprite desktop companion. Transparent always-on-top character that
## walks around, listens for "Loulou", talks with a Darija voice and reacts to Claude's tasks.

const WS_URL := "ws://127.0.0.1:8765/ws"
const API_URL := "http://127.0.0.1:8765/api/"
const CFG_PATH := "user://pet.cfg"
const WIN_SIZE := Vector2i(300, 400)
const PET_RECT := Rect2(55, 120, 190, 275)      # window-space area the character occupies
const BUBBLE_RECT := Rect2(10, 8, 280, 104)
const BADGE_C := Vector2(236, 300)               # mic indicator centre (inside the click area)
const BADGE_R := 14.0

enum State { IDLE, WALK, THINK, WORK, SUCCESS, ERROR, WAIT, LISTEN, SPEAK, HAPPY, SURPRISED, CONCERNED, SLEEPY, SIT, STRETCH, LOOK, RUN, CURIOUS, YAWN, WAKE, DANCE, JUMP }

var state: int = State.IDLE
var state_time := 0.0
var t := 0.0
var next_blink := 2.5
var blink_t := -1.0

# character parts (from the GLB)
var model: Node3D
var head: Node3D
var arm_l: Node3D
var arm_r: Node3D
var eye_l: Node3D
var eye_r: Node3D
var eye_scale_l := Vector3.ONE
var eye_scale_r := Vector3.ONE
var mouth_open: MeshInstance3D
var mouth_base := Vector3.ONE
var mouth_s := 0.0
var base_rot_y := 0.0
var face_dir := 0.0          # -1 walking left, +1 right, 0 facing the user

# voice / companion
var voice   # voice.gd
var emotion := "neutral"
var settings := {}
var voices: Array = []
var chat_log: Array = []
var usage := {}
var stt_ok := true
var mic_state := "off"
var thinking := false

# behaviour
var last_interaction := 0.0
var next_behaviour := 18.0
var conv_home := Vector2(-1, -1)
var conv_until := 0.0
# smooth desktop motion
var pos_f := Vector2.ZERO       # window position (float, for sub-pixel smooth motion)
var vel := Vector2.ZERO
var target := Vector2.ZERO
var has_target := false
var max_speed := 50.0
var running := false
var legs_left := 0
var pending_leg := false
var turn_wait := 0.0
var step_phase := 0.0
var step_fx := 0.0
var ambient_t := 2.0
var jump_fx := 0
var last_click := -10.0
var room_active := false
var fx   # fx.gd particles
var demo := OS.get_cmdline_user_args().has("--demo")
var pet_motion := 0.0
var pet_motion_t := 0.0
var last_tickle := -100.0
var look := Vector2.ZERO
var sleepy_said := false

# UI
var theme_ui: Theme
var bubble: PanelContainer
var bubble_label: Label
var bubble_until := 0.0
var badge   # MicBadge
var panel: Window
var ui := {}
var tray: StatusIndicator
var tray_menu: PopupMenu

# networking
var ws := WebSocketPeer.new()
var ws_open := false
var reconnect_at := 0.0
var snapshot := {}
var http: HTTPRequest

# dragging
var dragging := false
var press_pos := Vector2i.ZERO
var grab_offset := Vector2i.ZERO
var moved := false

var pet_hidden := false
var cfg := ConfigFile.new()


class MicBadge extends Control:
	## Always-visible microphone indicator: grey+slash = muted, green = waiting for "Loulou",
	## red pulsing = listening to you, amber = understanding.
	var st := "off"
	var tt := 0.0

	func _process(delta: float) -> void:
		tt += delta
		if st in ["listen", "recording", "processing"]:
			queue_redraw()

	func set_state(s: String) -> void:
		st = s
		queue_redraw()

	func _draw() -> void:
		var c := size * 0.5
		var col := Color(0.55, 0.57, 0.53)
		match st:
			"wake": col = Color(0.27, 0.62, 0.2)
			"listen", "recording": col = Color(0.85, 0.16, 0.12).lerp(Color(1, 0.45, 0.4), 0.5 + 0.5 * sin(tt * 7.0))
			"processing": col = Color(0.95, 0.62, 0.1)
		if st in ["listen", "recording"]:
			draw_circle(c, 13.0 + 2.0 * sin(tt * 7.0), Color(col, 0.3))
		draw_circle(c, 11.0, col)
		draw_circle(c, 11.0, Color(1, 1, 1, 0.9), false, 1.5)
		var w := Color.WHITE
		draw_rect(Rect2(c + Vector2(-2.5, -6.5), Vector2(5, 8.5)), w)                 # capsule
		draw_circle(c + Vector2(0, -6.5), 2.5, w)
		draw_circle(c + Vector2(0, 2.0), 2.5, w)
		draw_arc(c + Vector2(0, 0.5), 5.0, 0.2, PI - 0.2, 10, w, 1.4)                  # stand
		draw_line(c + Vector2(0, 5.5), c + Vector2(0, 8), w, 1.4)
		if st == "off":
			draw_line(c + Vector2(-7, -7), c + Vector2(7, 7), Color(0.8, 0.1, 0.1), 2.2)


func _ready() -> void:
	var win := get_window()
	win.size = WIN_SIZE
	win.transparent = true
	win.borderless = true
	win.always_on_top = true
	win.title = "Loulou"
	get_viewport().transparent_bg = true
	theme_ui = Theme.new()
	var font := SystemFont.new()
	font.font_names = PackedStringArray(["Segoe UI", "Tahoma", "Arial"])
	theme_ui.default_font = font
	_restore_position()
	pos_f = Vector2(DisplayServer.window_get_position())
	next_behaviour = 8.0
	_build_scene()
	_build_bubble()
	_build_tray()
	http = HTTPRequest.new()
	add_child(http)
	voice = preload("res://scripts/voice.gd").new()
	add_child(voice)
	voice.mic_state.connect(_on_mic_state)
	voice.result.connect(_on_voice_result)
	voice.playback_started.connect(_on_playback_started)
	voice.playback_finished.connect(_on_playback_finished)
	_update_passthrough()
	_connect_ws()
	get_tree().auto_accept_quit = false
	last_interaction = 0.0
	if OS.get_cmdline_user_args().has("--debug-shot"):
		await get_tree().create_timer(2.0).timeout
		var img := get_viewport().get_texture().get_image()
		img.save_png(ProjectSettings.globalize_path("res://").path_join("../data/debug_shot.png"))


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		_quit(false)


# ------------------------------------------------------------------ scene
func _build_scene() -> void:
	var cam := Camera3D.new()
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	cam.size = 1.62
	cam.position = Vector3(0, 0.66, 5)
	add_child(cam)
	cam.current = true

	var env := Environment.new()
	env.background_mode = Environment.BG_CLEAR_COLOR
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.86, 0.92, 0.82)
	env.ambient_light_energy = 0.4
	env.tonemap_mode = Environment.TONE_MAPPER_AGX
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)

	var key := DirectionalLight3D.new()
	key.light_energy = 1.1
	key.light_color = Color(1.0, 0.97, 0.92)
	key.rotation_degrees = Vector3(-38, -32, 0)
	add_child(key)
	var fill := DirectionalLight3D.new()
	fill.light_energy = 0.45
	fill.light_color = Color(0.9, 1.0, 0.9)
	fill.rotation_degrees = Vector3(-10, 60, 0)
	add_child(fill)
	var rim := DirectionalLight3D.new()
	rim.light_energy = 0.6
	rim.rotation_degrees = Vector3(-25, 160, 0)
	add_child(rim)

	var doc := GLTFDocument.new()
	var st := GLTFState.new()
	var path := ProjectSettings.globalize_path("res://assets/moss_sprite.glb")
	if doc.append_from_file(path, st) != OK:
		push_error("could not load " + path)
		return
	var scene := doc.generate_scene(st)
	model = Node3D.new()
	add_child(model)
	model.add_child(scene)
	base_rot_y = deg_to_rad(-11.5)
	model.rotation.y = base_rot_y
	head = scene.find_child("HeadPivot", true, false)
	arm_l = scene.find_child("ArmPivot_L", true, false)
	arm_r = scene.find_child("ArmPivot_R", true, false)
	eye_l = scene.find_child("Eye_L", true, false)
	eye_r = scene.find_child("Eye_R", true, false)
	if eye_l: eye_scale_l = eye_l.scale
	if eye_r: eye_scale_r = eye_r.scale
	_tune_materials(scene)
	_build_mouth(scene)


func _build_mouth(scene: Node) -> void:
	# A small dark opening under the stitched mouth; its height follows the voice playback level.
	var m := scene.find_child("Mouth", true, false)
	if not (m is MeshInstance3D):
		return
	var mi := m as MeshInstance3D
	var box: AABB = mi.transform * mi.get_aabb()
	mouth_open = MeshInstance3D.new()
	var sph := SphereMesh.new()
	sph.radius = 0.5
	sph.height = 1.0
	sph.radial_segments = 16
	sph.rings = 8
	mouth_open.mesh = sph
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.36, 0.09, 0.11)
	mat.roughness = 0.7
	mouth_open.material_override = mat
	mi.get_parent().add_child(mouth_open)
	var c := box.get_center()
	mouth_open.position = Vector3(c.x, c.y - box.size.y * 0.6, box.end.z - box.size.z * 0.1)
	var w := maxf(box.size.x, 0.02)
	mouth_base = Vector3(w * 0.72, w * 0.62, maxf(box.size.z, 0.01) * 0.9)
	mouth_open.scale = Vector3(mouth_base.x, 0.001, mouth_base.z)
	mouth_open.visible = false


func _tune_materials(n: Node) -> void:
	if n is MeshInstance3D:
		var mi := n as MeshInstance3D
		for i in mi.mesh.get_surface_count():
			var m := mi.mesh.surface_get_material(i)
			if m is StandardMaterial3D:
				var sm := m as StandardMaterial3D
				if mi.name.begins_with("Head"):     # soft moss fuzz look
					sm.rim_enabled = true
					sm.rim = 0.25
					sm.rim_tint = 0.8
					sm.roughness = 1.0
				elif mi.name.begins_with("Eye"):
					sm.roughness = 0.05
					sm.metallic_specular = 0.9
					sm.clearcoat_enabled = true
					sm.clearcoat = 1.0
	for c in n.get_children():
		_tune_materials(c)


# ------------------------------------------------------------------ speech bubble + mic badge
func _build_bubble() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	var root := Control.new()
	root.theme = theme_ui
	root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.size = Vector2(WIN_SIZE)
	layer.add_child(root)
	fx = preload("res://scripts/fx.gd").new()
	fx.size = Vector2(WIN_SIZE)
	root.add_child(fx)
	bubble = PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.98, 0.99, 0.95, 0.96)
	sb.border_color = Color(0.36, 0.5, 0.2)
	sb.set_border_width_all(2)
	sb.set_corner_radius_all(14)
	sb.content_margin_left = 12; sb.content_margin_right = 12
	sb.content_margin_top = 8; sb.content_margin_bottom = 8
	bubble.add_theme_stylebox_override("panel", sb)
	bubble.position = BUBBLE_RECT.position
	bubble.custom_minimum_size = Vector2(BUBBLE_RECT.size.x, 0)
	bubble.mouse_filter = Control.MOUSE_FILTER_IGNORE
	bubble_label = Label.new()
	bubble_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	bubble_label.custom_minimum_size = Vector2(BUBBLE_RECT.size.x - 24, 0)
	bubble_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	bubble_label.add_theme_color_override("font_color", Color(0.15, 0.22, 0.1))
	bubble_label.add_theme_font_size_override("font_size", 14)
	bubble.add_child(bubble_label)
	bubble.visible = false
	root.add_child(bubble)
	badge = MicBadge.new()
	badge.size = Vector2(BADGE_R * 2 + 6, BADGE_R * 2 + 6)
	badge.position = BADGE_C - badge.size * 0.5
	badge.mouse_filter = Control.MOUSE_FILTER_IGNORE
	badge.tooltip_text = "Microphone"
	root.add_child(badge)


func say(text: String, seconds := 4.0, color := Color(0.15, 0.22, 0.1)) -> void:
	if text.length() > 170:
		text = text.substr(0, 165) + "…"
	bubble_label.text = text
	bubble_label.add_theme_color_override("font_color", color)
	bubble.visible = true
	bubble.reset_size()
	bubble_until = t + seconds if seconds > 0 else 1e12
	_update_passthrough()


func _hide_bubble() -> void:
	bubble.visible = false
	_update_passthrough()


func _update_passthrough() -> void:
	# Only the character (and the bubble when shown) catch the mouse; the rest of the
	# window lets clicks through to the desktop.
	var pts := PackedVector2Array()
	var c := PET_RECT.get_center()
	var g := 36.0 if room_active else 0.0      # a bit more room while effects fly around her
	for i in 24:
		var a := TAU * i / 24.0
		var pt := c + Vector2(cos(a) * (PET_RECT.size.x * 0.5 + g), sin(a) * (PET_RECT.size.y * 0.5 + g))
		pts.append(Vector2(clampf(pt.x, 0.0, WIN_SIZE.x), clampf(pt.y, 0.0, WIN_SIZE.y)))
	if bubble and bubble.visible:
		var r := Rect2(bubble.position, bubble.size)
		# The window region also clips drawing, so the bubble must be part of one connected
		# outline: extend the bubble rectangle down until it overlaps the character ellipse.
		var bottom := maxf(r.end.y, PET_RECT.position.y + 40.0)
		var top := PackedVector2Array([r.position, Vector2(r.end.x, r.position.y), Vector2(r.end.x, bottom), Vector2(r.position.x, bottom)])
		var merged := Geometry2D.merge_polygons(pts, top)
		var best := pts
		var best_area := 0.0
		for poly in merged:
			if Geometry2D.is_polygon_clockwise(poly) == Geometry2D.is_polygon_clockwise(pts):
				var area := 0.0
				for i in poly.size():
					area += poly[i].cross(poly[(i + 1) % poly.size()])
				if absf(area) > best_area:
					best_area = absf(area)
					best = poly
		pts = best
	if pet_hidden:
		pts = PackedVector2Array([Vector2(0, 0), Vector2(1, 0), Vector2(1, 1)])
	DisplayServer.window_set_mouse_passthrough(pts)


# ------------------------------------------------------------------ panel (chat / tasks / settings)
func _build_panel() -> void:
	panel = Window.new()
	panel.title = "Loulou - لولو"
	panel.size = Vector2i(400, 580)
	panel.always_on_top = true
	panel.visible = false
	panel.theme = theme_ui
	panel.close_requested.connect(func(): panel.hide())
	add_child(panel)

	var bg := Panel.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.95, 0.97, 0.92)
	bg.add_theme_stylebox_override("panel", sb)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	panel.add_child(bg)
	var m := MarginContainer.new()
	m.set_anchors_preset(Control.PRESET_FULL_RECT)
	for side in ["left", "right", "top", "bottom"]:
		m.add_theme_constant_override("margin_" + side, 8)
	panel.add_child(m)
	var tabs := TabContainer.new()
	m.add_child(tabs)
	ui.tabs = tabs

	var chat := VBoxContainer.new()
	chat.name = "لولو"
	tabs.add_child(chat)
	_build_chat_tab(chat)
	var tasks := MarginContainer.new()
	tasks.name = "Claude tasks"
	tabs.add_child(tasks)
	_build_tasks_tab(tasks)
	var sc := ScrollContainer.new()
	sc.name = "Settings"
	tabs.add_child(sc)
	_build_settings_tab(sc)
	_refresh_panel()
	_render_chat()
	_refresh_settings_ui()


func _build_chat_tab(v: VBoxContainer) -> void:
	v.add_theme_constant_override("separation", 6)
	ui.mic_status = _label(v, "", 13, Color(0.3, 0.4, 0.22))
	var sc := ScrollContainer.new()
	sc.size_flags_vertical = Control.SIZE_EXPAND_FILL
	sc.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	v.add_child(sc)
	ui.chat_scroll = sc
	ui.chat_list = VBoxContainer.new()
	ui.chat_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	ui.chat_list.add_theme_constant_override("separation", 6)
	sc.add_child(ui.chat_list)
	var row := HBoxContainer.new()
	v.add_child(row)
	ui.input = LineEdit.new()
	ui.input.placeholder_text = "كتبي لـ لولو... / write to Loulou"
	ui.input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	ui.input.text_submitted.connect(func(_s): _send_chat())
	row.add_child(ui.input)
	var send := Button.new(); send.text = "إرسال"; send.pressed.connect(_send_chat); row.add_child(send)
	var row2 := HBoxContainer.new()
	v.add_child(row2)
	var talk := Button.new(); talk.text = "🎤 Talk"; talk.tooltip_text = "Listen now (Ctrl+Alt+L)"
	talk.pressed.connect(_start_talking); row2.add_child(talk)
	var stop := Button.new(); stop.text = "■ Stop"; stop.tooltip_text = "Stop speaking (Ctrl+Alt+S)"
	stop.pressed.connect(_stop_speaking); row2.add_child(stop)
	ui.mic_on = CheckButton.new(); ui.mic_on.text = "Mic"; ui.mic_on.tooltip_text = "Mute / unmute (Ctrl+Alt+M)"
	ui.mic_on.toggled.connect(func(on): _set_setting("mic_muted", not on)); row2.add_child(ui.mic_on)
	ui.voice_on = CheckButton.new(); ui.voice_on.text = "Voice"
	ui.voice_on.toggled.connect(func(on): _set_setting("voice_enabled", on)); row2.add_child(ui.voice_on)


func _build_tasks_tab(m: MarginContainer) -> void:
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 8)
	m.add_child(v)
	ui.conn = _label(v, "", 12, Color(0.4, 0.45, 0.35))
	_label(v, "CURRENT TASK", 12, Color(0.35, 0.5, 0.2))
	ui.title = _label(v, "No task running", 18, Color(0.12, 0.18, 0.08))
	ui.title.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	ui.status = _label(v, "", 13, Color(0.3, 0.35, 0.25))
	ui.bar = ProgressBar.new()
	ui.bar.custom_minimum_size = Vector2(0, 22)
	ui.bar.max_value = 100
	ui.bar.show_percentage = false
	var fill := StyleBoxFlat.new(); fill.bg_color = Color(0.36, 0.58, 0.18); fill.set_corner_radius_all(6)
	var back := StyleBoxFlat.new(); back.bg_color = Color(0.85, 0.88, 0.8); back.set_corner_radius_all(6)
	ui.bar.add_theme_stylebox_override("fill", fill)
	ui.bar.add_theme_stylebox_override("background", back)
	v.add_child(ui.bar)
	ui.pct = _label(v, "", 13, Color(0.2, 0.3, 0.12))
	ui.msg = _label(v, "", 13, Color(0.3, 0.35, 0.25))
	ui.msg.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	ui.approval = VBoxContainer.new()
	v.add_child(ui.approval)
	ui.approval_q = _label(ui.approval, "", 14, Color(0.55, 0.32, 0.05))
	ui.approval_q.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	var hb := HBoxContainer.new()
	ui.approval.add_child(hb)
	var yes := Button.new(); yes.text = "Approve"; yes.pressed.connect(func(): _answer_approval(true)); hb.add_child(yes)
	var no := Button.new(); no.text = "Reject"; no.pressed.connect(func(): _answer_approval(false)); hb.add_child(no)
	ui.approval.visible = false
	v.add_child(HSeparator.new())
	ui.counts = _label(v, "", 13, Color(0.2, 0.3, 0.12))
	_label(v, "HISTORY", 12, Color(0.35, 0.5, 0.2))
	var sc := ScrollContainer.new()
	sc.size_flags_vertical = Control.SIZE_EXPAND_FILL
	v.add_child(sc)
	ui.history = VBoxContainer.new()
	ui.history.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sc.add_child(ui.history)


func _build_settings_tab(sc: ScrollContainer) -> void:
	var g := GridContainer.new()
	g.columns = 2
	g.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	g.add_theme_constant_override("v_separation", 8)
	sc.add_child(g)
	_label(g, "Voice", 13, Color(0.2, 0.3, 0.12))
	ui.voice_sel = OptionButton.new()
	ui.voice_sel.item_selected.connect(func(i): _set_setting("voice", ui.voice_sel.get_item_metadata(i)))
	g.add_child(ui.voice_sel)
	_label(g, "", 13, Color.BLACK)
	var test := Button.new(); test.text = "▶ Test voice"
	test.pressed.connect(func(): _ws_send({"type": "test_voice"})); g.add_child(test)
	ui.vol = _slider(g, "Volume", 0, 100, "volume")
	ui.rate = _slider(g, "Speed", -40, 40, "rate")
	ui.pitch = _slider(g, "Pitch (cuteness)", -20, 50, "pitch")
	_label(g, "Language", 13, Color(0.2, 0.3, 0.12))
	ui.lang = OptionButton.new()
	for pair in [["darija", "الدارجة (Darija)"], ["french", "Français"], ["english", "English"]]:
		ui.lang.add_item(pair[1]); ui.lang.set_item_metadata(ui.lang.item_count - 1, pair[0])
	ui.lang.item_selected.connect(func(i): _set_setting("language", ui.lang.get_item_metadata(i)))
	g.add_child(ui.lang)
	_label(g, "AI brain", 13, Color(0.2, 0.3, 0.12))
	ui.ai = OptionButton.new()
	for pair in [["sonnet", "Claude Sonnet (best Darija)"], ["haiku", "Claude Haiku (lighter)"], ["offline", "Offline (very limited)"]]:
		ui.ai.add_item(pair[1]); ui.ai.set_item_metadata(ui.ai.item_count - 1, pair[0])
	ui.ai.item_selected.connect(_on_ai_selected)
	g.add_child(ui.ai)
	ui.sens = _slider(g, "Mic sensitivity", 50, 200, "vad_sensitivity")
	ui.wake = _check(g, "Wake word \"لولو\"", "wake_enabled")
	ui.walk = _check(g, "Walk around the desktop", "walk_around")
	ui.wander = _slider(g, "Walk frequency", 20, 250, "wander_rate")
	ui.effects = _check(g, "Visual effects (leaves, sparkles)", "effects")
	ui.notify = _check(g, "Speak Claude task news", "notify_tasks")
	ui.greet = _check(g, "Greet me at start", "greet_on_start")
	_label(g, "Claude usage today", 13, Color(0.2, 0.3, 0.12))
	ui.usage = _label(g, "", 12, Color(0.35, 0.3, 0.2))
	ui.usage.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	ui.usage.custom_minimum_size = Vector2(200, 0)
	_label(g, "", 13, Color.BLACK)
	var clear := Button.new(); clear.text = "Clear conversation history"
	clear.pressed.connect(func(): _ws_send({"type": "clear_chat"})); g.add_child(clear)
	_label(g, "Shortcuts", 13, Color(0.2, 0.3, 0.12))
	_label(g, "Ctrl+Alt+L talk now\nCtrl+Alt+M mute mic\nCtrl+Alt+S stop speaking\nClick Loulou = she reacts; double-click = this panel\nClick Loulou while she talks = stop", 12, Color(0.35, 0.3, 0.2))


func _slider(g: Control, text: String, lo: float, hi: float, key: String) -> HSlider:
	_label(g, text, 13, Color(0.2, 0.3, 0.12))
	var s := HSlider.new()
	s.min_value = lo; s.max_value = hi; s.step = 1
	s.custom_minimum_size = Vector2(190, 0)
	s.drag_ended.connect(func(_c): _set_setting(key, s.value / 100.0 if key in ["vad_sensitivity", "wander_rate"] else int(s.value)))
	g.add_child(s)
	return s


func _check(g: Control, text: String, key: String) -> CheckBox:
	_label(g, "", 13, Color.BLACK)
	var c := CheckBox.new()
	c.text = text
	c.toggled.connect(func(on): _set_setting(key, on))
	g.add_child(c)
	return c


func _on_ai_selected(i: int) -> void:
	var v: String = ui.ai.get_item_metadata(i)
	if v == "offline":
		_set_setting("ai_provider", "offline")
	else:
		_set_setting("ai_provider", "claude_cli")
		_set_setting("ai_model", v)


func _label(parent: Node, text: String, size: int, color: Color) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", color)
	parent.add_child(l)
	return l


func _panel_open() -> bool:
	return panel != null and panel.visible


func _toggle_panel(tab := -1) -> void:
	if panel == null:
		_build_panel()
	if panel.visible and tab < 0:
		panel.hide()
		return
	if tab >= 0:
		ui.tabs.current_tab = tab
	var wp := DisplayServer.window_get_position()
	var screen := DisplayServer.screen_get_usable_rect(DisplayServer.window_get_current_screen())
	var px := wp.x - panel.size.x - 6
	if px < screen.position.x:
		px = wp.x + WIN_SIZE.x + 6
	panel.position = Vector2i(px, clampi(wp.y, screen.position.y, screen.end.y - panel.size.y))
	panel.show()
	_refresh_panel()


func _fmt_progress(p) -> String:
	return "progress not reported yet" if p == null else "%d%%" % int(round(float(p)))


func _refresh_panel() -> void:
	if ui.is_empty():
		return
	ui.conn.text = "Connected to backend" if ws_open else "Backend offline - start it from the tray menu"
	var cur = snapshot.get("current")
	if cur == null:
		ui.title.text = "No task running"
		ui.status.text = "Status: idle"
		ui.bar.value = 0
		ui.pct.text = ""
		ui.msg.text = ""
	else:
		ui.title.text = str(cur.title)
		ui.status.text = "Status: " + str(cur.status)
		ui.bar.value = 0.0 if cur.progress == null else float(cur.progress)
		ui.pct.text = _fmt_progress(cur.progress)
		ui.msg.text = str(cur.get("message", ""))
	var ap = snapshot.get("approval")
	ui.approval.visible = ap != null
	if ap != null:
		ui.approval_q.text = "Claude asks: " + str(ap.question) + ("\n" + str(ap.detail) if str(ap.get("detail", "")) != "" else "")
	var counts: Dictionary = snapshot.get("counts", {})
	ui.counts.text = "Completed: %d    Failed: %d    Running: %d" % [counts.get("completed", 0), counts.get("failed", 0), counts.get("running", 0)]
	for c in ui.history.get_children():
		c.queue_free()
	for task in snapshot.get("history", []):
		var col := Color(0.25, 0.3, 0.2)
		match str(task.status):
			"completed": col = Color(0.2, 0.5, 0.15)
			"failed": col = Color(0.7, 0.15, 0.1)
			"running", "waiting": col = Color(0.2, 0.35, 0.6)
		var line := "%s  [%s]  %s" % [Time.get_datetime_string_from_unix_time(int(task.created_at), true).substr(5, 11), task.status, task.title]
		if task.progress != null and str(task.status) != "completed":
			line += "  %d%%" % int(task.progress)
		if str(task.status) == "failed" and str(task.message) != "":
			line += "\n      " + str(task.message)
		var l := _label(ui.history, line, 12, col)
		l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		l.custom_minimum_size = Vector2(330, 0)
	_refresh_mic_ui()


func _refresh_mic_ui() -> void:
	if ui.is_empty():
		return
	var s := {"off": "🔇 Microphone OFF (muted)", "wake": "🟢 Mic on - say \"لولو\" to talk to me",
		"listen": "🔴 Listening to you...", "recording": "🔴 Hearing you...", "processing": "🟠 Understanding..."}
	ui.mic_status.text = s.get(mic_state, mic_state) + ("" if stt_ok else "   (speech model missing!)")


func _render_chat() -> void:
	if ui.is_empty():
		return
	for c in ui.chat_list.get_children():
		c.queue_free()
	for m in chat_log.slice(-60):
		_add_chat_bubble(m)
	_scroll_chat()


func _add_chat_bubble(m: Dictionary) -> void:
	var is_user: bool = str(m.get("role")) == "user"
	var pc := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.83, 0.93, 0.76) if is_user else Color(1, 1, 0.98)
	sb.border_color = Color(0.6, 0.72, 0.5)
	sb.set_border_width_all(1)
	sb.set_corner_radius_all(10)
	sb.content_margin_left = 9; sb.content_margin_right = 9; sb.content_margin_top = 5; sb.content_margin_bottom = 5
	pc.add_theme_stylebox_override("panel", sb)
	pc.size_flags_horizontal = Control.SIZE_SHRINK_END if is_user else Control.SIZE_SHRINK_BEGIN
	var l := Label.new()
	l.text = ("أنا: " if is_user else "لولو: ") + str(m.get("text"))
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	l.custom_minimum_size = Vector2(300, 0)
	l.add_theme_font_size_override("font_size", 14)
	l.add_theme_color_override("font_color", Color(0.12, 0.2, 0.08))
	pc.add_child(l)
	ui.chat_list.add_child(pc)


func _scroll_chat() -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	if ui.has("chat_scroll"):
		ui.chat_scroll.scroll_vertical = int(ui.chat_scroll.get_v_scroll_bar().max_value)


func _refresh_settings_ui() -> void:
	if ui.is_empty() or settings.is_empty():
		return
	ui.mic_on.set_pressed_no_signal(not settings.get("mic_muted", false))
	ui.voice_on.set_pressed_no_signal(settings.get("voice_enabled", true))
	ui.voice_sel.clear()
	for v in voices:
		ui.voice_sel.add_item(str(v[1]))
		ui.voice_sel.set_item_metadata(ui.voice_sel.item_count - 1, v[0])
		if v[0] == settings.get("voice"):
			ui.voice_sel.select(ui.voice_sel.item_count - 1)
	ui.vol.set_value_no_signal(settings.get("volume", 85))
	ui.rate.set_value_no_signal(settings.get("rate", 0))
	ui.pitch.set_value_no_signal(settings.get("pitch", 20))
	ui.sens.set_value_no_signal(float(settings.get("vad_sensitivity", 1.0)) * 100.0)
	for i in ui.lang.item_count:
		if ui.lang.get_item_metadata(i) == settings.get("language"):
			ui.lang.select(i)
	var ai_key: String = "offline" if settings.get("ai_provider") == "offline" else str(settings.get("ai_model", "sonnet"))
	for i in ui.ai.item_count:
		if ui.ai.get_item_metadata(i) == ai_key:
			ui.ai.select(i)
	ui.wake.set_pressed_no_signal(settings.get("wake_enabled", true))
	ui.walk.set_pressed_no_signal(settings.get("walk_around", true))
	ui.wander.set_value_no_signal(float(settings.get("wander_rate", 1.0)) * 100.0)
	ui.effects.set_pressed_no_signal(settings.get("effects", true))
	ui.notify.set_pressed_no_signal(settings.get("notify_tasks", true))
	ui.greet.set_pressed_no_signal(settings.get("greet_on_start", true))
	_refresh_usage()


func _refresh_usage() -> void:
	if ui.is_empty() or not ui.has("usage"):
		return
	ui.usage.text = "%d replies from Claude today (~%d tokens in, %d out).\nThey count toward your Claude plan's usage limits." % [
		usage.get("claude_calls", 0), usage.get("input_tokens", 0), usage.get("output_tokens", 0)]


func _answer_approval(ok: bool) -> void:
	var ap = snapshot.get("approval")
	if ap == null or not ws_open:
		return
	ws.send_text(JSON.stringify({"type": "approval_response", "id": ap.id, "approved": ok}))
	say("Approved!" if ok else "Rejected.", 2.5)


func _send_chat() -> void:
	var text: String = ui.input.text.strip_edges()
	if text == "":
		return
	ui.input.text = ""
	_conversation_touch()
	_ws_send({"type": "chat_text", "text": text})


# ------------------------------------------------------------------ settings
func _apply_settings() -> void:
	voice.set_muted(settings.get("mic_muted", false) or not stt_ok)
	voice.volume = float(settings.get("volume", 85)) / 100.0
	voice.sensitivity = float(settings.get("vad_sensitivity", 1.0))
	if fx:
		fx.enabled = bool(settings.get("effects", true))
		if not fx.enabled:
			fx.clear()
	_refresh_settings_ui()
	_rebuild_tray_menu()


func _set_setting(key: String, value) -> void:
	settings[key] = value
	_apply_settings()
	_ws_send({"type": "settings_update", "settings": {key: value}})


func _ws_send(d: Dictionary) -> void:
	if ws_open:
		ws.send_text(JSON.stringify(d))
	else:
		say("الباكاند ما خدامش... (backend offline)", 3.0, Color(0.6, 0.2, 0.1))


# ------------------------------------------------------------------ tray
func _build_tray() -> void:
	tray_menu = PopupMenu.new()
	add_child(tray_menu)
	tray_menu.id_pressed.connect(_on_tray_item)
	_rebuild_tray_menu()
	tray = StatusIndicator.new()
	tray.tooltip = "Loulou"
	var img := Image.load_from_file(ProjectSettings.globalize_path("res://assets/tray_icon.png"))
	if img:
		tray.icon = ImageTexture.create_from_image(img)
	tray.pressed.connect(_on_tray_pressed)
	add_child(tray)


func _rebuild_tray_menu() -> void:
	if tray_menu == null:
		return
	tray_menu.clear()
	tray_menu.add_item("Talk to Loulou  (Ctrl+Alt+L)", 6)
	tray_menu.add_item("Unmute microphone" if settings.get("mic_muted", false) else "Mute microphone  (Ctrl+Alt+M)", 7)
	tray_menu.add_item("Stop speaking  (Ctrl+Alt+S)", 8)
	tray_menu.add_separator()
	tray_menu.add_item("Hide Loulou" if not pet_hidden else "Show Loulou", 1)
	tray_menu.add_item("Open chat / tasks panel", 2)
	tray_menu.add_separator()
	tray_menu.add_item("Start backend", 3)
	tray_menu.add_item("Stop backend", 4)
	tray_menu.set_item_disabled(tray_menu.get_item_index(3), ws_open)
	tray_menu.set_item_disabled(tray_menu.get_item_index(4), not ws_open)
	tray_menu.add_separator()
	tray_menu.add_item("Exit (Loulou + backend)", 5)


func _on_tray_pressed(button: int, pos: Vector2i) -> void:
	if button == MOUSE_BUTTON_LEFT:
		_toggle_panel()
		return
	_rebuild_tray_menu()
	tray_menu.reset_size()
	tray_menu.position = pos - Vector2i(0, tray_menu.size.y)
	tray_menu.popup()


func _on_tray_item(id: int) -> void:
	match id:
		1: _set_hidden(not pet_hidden)
		2: _toggle_panel()
		3: _start_backend()
		4: _api("shutdown")
		5: _quit(true)
		6: _start_talking()
		7: _set_setting("mic_muted", not settings.get("mic_muted", false))
		8: _stop_speaking()


func _set_hidden(h: bool) -> void:
	pet_hidden = h
	if model: model.visible = not h
	badge.visible = not h
	if h: _hide_bubble()
	_update_passthrough()


func _start_backend() -> void:
	var server := ProjectSettings.globalize_path("res://").path_join("../backend/pet_server.py").simplify_path()
	var pid := OS.create_process("pyw", ["-3", server])
	if pid <= 0:
		pid = OS.create_process("pythonw", [server])
	say("Starting backend..." if pid > 0 else "Could not start Python backend", 3.0)
	reconnect_at = t + 1.5


func _api(action: String, body := {}) -> void:
	if http.get_http_client_status() != HTTPClient.STATUS_DISCONNECTED:
		http.cancel_request()
	http.request(API_URL + action, ["Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify(body))


func _quit(stop_backend: bool) -> void:
	_save_position()
	voice.set_muted(true)
	if stop_backend and ws_open:
		_api("shutdown")
		await get_tree().create_timer(0.4).timeout
	get_tree().quit()


# ------------------------------------------------------------------ websocket
func _connect_ws() -> void:
	ws = WebSocketPeer.new()
	ws.inbound_buffer_size = 1 << 20
	ws.connect_to_url(WS_URL)
	reconnect_at = t + 3.0


func _poll_ws() -> void:
	ws.poll()
	var st := ws.get_ready_state()
	if st == WebSocketPeer.STATE_OPEN:
		if not ws_open:
			ws_open = true
			ws.send_text(JSON.stringify({"type": "get_loulou"}))
			_refresh_panel()
			_rebuild_tray_menu()
		while ws.get_available_packet_count() > 0:
			var data = JSON.parse_string(ws.get_packet().get_string_from_utf8())
			if typeof(data) == TYPE_DICTIONARY:
				_on_message(data)
	elif st == WebSocketPeer.STATE_CLOSED:
		if ws_open:
			ws_open = false
			voice.set_muted(true)
			_refresh_panel()
			_rebuild_tray_menu()
		if t >= reconnect_at:
			_connect_ws()


func _on_message(d: Dictionary) -> void:
	match str(d.get("type")):
		"state":
			snapshot = d
			_refresh_panel()
			if state in [State.IDLE, State.WORK, State.THINK] and not thinking:
				_state_from_snapshot()
		"event":
			_on_event(str(d.get("event")), d.get("task"), d)
		"loulou":
			settings = d.get("settings", {})
			voices = d.get("voices", [])
			chat_log = d.get("chat", [])
			usage = d.get("usage", {})
			stt_ok = d.get("stt_ok", true)
			_apply_settings()
			_render_chat()
		"settings":
			settings = d.get("settings", settings)
			_apply_settings()
		"chat":
			chat_log.append(d)
			if not ui.is_empty():
				_add_chat_bubble(d)
				_scroll_chat()
		"usage":
			usage = d.get("usage", {})
			_refresh_usage()
		"voice":
			if str(d.get("phase")) == "thinking":
				thinking = true
				_conversation_touch()
				set_state(State.THINK)
				say("هممم... خليني نفكر شوية", 0)
		"speak":
			_on_speak(d)
		"hotkey":
			match str(d.get("action")):
				"talk": _start_talking()
				"mute": _set_setting("mic_muted", not settings.get("mic_muted", false))
				"stop": _stop_speaking()


func _state_from_snapshot() -> void:
	var cur = snapshot.get("current")
	if cur == null:
		if state in [State.WORK, State.THINK, State.WAIT]:
			set_state(State.IDLE)
	elif str(cur.status) == "waiting":
		set_state(State.WAIT)
	elif state == State.IDLE:
		set_state(State.WORK)


var record_dir := ""
var record_n := 0


func _record(label: String, delay := 0.7) -> void:
	# Demo recording (--record=DIR): saves the pet's own rendered frame (transparent PNG),
	# never the desktop behind it.
	if record_dir == "":
		for a in OS.get_cmdline_user_args():
			if a.begins_with("--record="):
				record_dir = a.substr(9)
	if record_dir == "":
		return
	record_n += 1
	var n := record_n
	await get_tree().create_timer(delay).timeout
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	img.save_png(record_dir.path_join("%03d_%s.png" % [n, label]))


func _on_event(ev: String, task, d: Dictionary) -> void:
	_record(ev, 1.4 if ev == "completed" else 0.5)
	_wake_up()
	var title := "" if task == null else str(task.title)
	if state in [State.SPEAK, State.LISTEN] or thinking:
		return  # mid-conversation: the panel updates, the spoken news comes when it's quiet
	match ev:
		"started":
			set_state(State.THINK)
			say("New task:\n" + title, 3.0)
		"progress":
			if state != State.WAIT:
				set_state(State.WORK)
			var line := title + "\n" + _fmt_progress(task.progress)
			if str(task.get("message", "")) != "":
				line += " - " + str(task.message)
			say(line, 3.0)
		"updated":
			say(title + ("\n" + str(task.message) if str(task.get("message", "")) != "" else ""), 2.5)
		"completed":
			set_state(State.SUCCESS)
			say("Done!\n" + title, 5.0, Color(0.15, 0.45, 0.1))
			_notify("Task completed", title)
		"failed":
			set_state(State.ERROR)
			say("Oh no... failed:\n" + title + "\n" + str(task.message), 6.0, Color(0.7, 0.12, 0.08))
			_notify("Task failed", title + ": " + str(task.message))
		"approval":
			set_state(State.WAIT)
			say("Claude needs your OK:\n" + str(d.approval.question) + "\n(click me)", 0)
			_toggle_panel(1)
		"approval_done":
			set_state(State.WORK if snapshot.get("current") != null else State.IDLE)
			say("Answer: " + str(d.get("result")), 2.5)


func _notify(title: String, text: String) -> void:
	if tray:
		tray.tooltip = "Loulou - " + title + ": " + text
	DisplayServer.window_request_attention()


# ------------------------------------------------------------------ voice flow
func _on_mic_state(s: String) -> void:
	mic_state = s
	badge.set_state(s)
	_refresh_mic_ui()
	_send_status()


func _send_status() -> void:
	if ws_open:
		ws.send_text(JSON.stringify({"type": "pet_status", "speaking": voice.speaking, "listening": voice.is_listening(), "mic": mic_state}))


func _on_voice_result(d: Dictionary) -> void:
	_record("heard_" + str(d.get("action")), 0.1)
	match str(d.get("action")):
		"interrupt":
			voice.stop_playback()
			_ws_send({"type": "interrupted"})
			_greet_user()
		"wake":
			_greet_user()
		"message":
			_conversation_touch()
			say("🎧 " + str(d.get("text")), 0)
		"error":
			say("ما قدرتش نسمع مزيان: " + str(d.get("error")), 4.0, Color(0.6, 0.2, 0.1))


func _greet_user() -> void:
	# "Loulou!" -> she turns to you, hops a little and comes a bit closer
	_wake_up()
	_conversation_start()
	set_state(State.SURPRISED)
	say("نعم؟ 👂", 0)


func _start_talking() -> void:
	if settings.get("mic_muted", false):
		_set_setting("mic_muted", false)
	voice.stop_playback()
	_conversation_start()
	voice.open_listen(float(settings.get("followup_s", 8)))
	set_state(State.LISTEN)
	say("آه، كنسمع ليك! تكلم معايا...", 0)


func _stop_speaking() -> void:
	voice.stop_playback()
	voice.close_listen()
	_ws_send({"type": "interrupted"})
	thinking = false
	_hide_bubble()
	set_state(State.IDLE)


func _on_speak(d: Dictionary) -> void:
	thinking = false
	_wake_up()
	emotion = str(d.get("emotion", "neutral"))
	var text := str(d.get("text", ""))
	var kind := str(d.get("kind", ""))
	if kind in ["reply", "ack"]:
		_conversation_touch()
	for dly in [0.9, 1.3, 1.7, 2.1]:
		_record("speak_" + emotion, dly)
	var id = d.get("id")
	if id != null and str(id) != "":
		say(text, 0)
		voice.play(str(id), bool(d.get("followup", false)))
		set_state(State.SPEAK)
	else:
		say(text, clampf(text.length() * 0.08, 3.0, 12.0))
		if d.has("tts_error") and not ui.is_empty():
			ui.mic_status.text = str(d.tts_error)
		_after_speech(bool(d.get("followup", false)))


func _on_playback_started() -> void:
	set_state(State.SPEAK)
	_send_status()


func _on_playback_finished(followup: bool) -> void:
	bubble_until = t + 2.5
	_after_speech(followup)
	_send_status()


func _after_speech(followup: bool) -> void:
	if followup:
		voice.open_listen(float(settings.get("followup_s", 8)))
	set_state(_emotion_state(emotion))
	if state == State.IDLE and followup:
		set_state(State.LISTEN)


func _emotion_state(e: String) -> int:
	match e:
		"happy": return State.HAPPY
		"excited": return State.SUCCESS
		"surprised": return State.SURPRISED
		"concerned": return State.CONCERNED
		"sleepy": return State.SLEEPY
		"curious": return State.LISTEN
	return State.IDLE


# ------------------------------------------------------------------ behaviour / movement
const FEET := Vector2(150, 352)        # window-space anchors for effects
const HEAD_TOP := Vector2(150, 140)
const BODY_C := Vector2(150, 245)
const CLICK_LINES := ["أنا هنا! 💚", "هيهي، شنو كاين؟", "كنتسارا شوية فالديسكتوب ديالك 🍃",
	"إلا قلتي «لولو» غادي نسمعك 🌿", "فرحت بيك!", "واش بغيتي نديرو شي حاجة زوينة؟"]


func _ease(rate: float, delta: float) -> float:
	return 1.0 - exp(-rate * delta)


func _usable() -> Rect2i:
	return DisplayServer.screen_get_usable_rect(DisplayServer.window_get_current_screen())


func _rate() -> float:
	if demo:
		return 3.0
	return clampf(float(settings.get("wander_rate", 1.0)), 0.2, 2.5)


func _in_conv() -> bool:
	return t < conv_until or voice.speaking or voice.is_listening() or thinking


func _wake_up() -> void:
	last_interaction = t
	sleepy_said = false
	if state in [State.SLEEPY, State.YAWN]:
		set_state(State.WAKE)


func _conversation_touch() -> void:
	conv_until = t + 14.0
	last_interaction = t


func _conversation_start() -> void:
	# "Loulou!" -> stop walking, turn to the user, and come a little closer
	_conversation_touch()
	running = false
	legs_left = 0
	pending_leg = false
	face_dir = 0.0
	if state in [State.WALK, State.RUN, State.DANCE, State.CURIOUS, State.SIT, State.STRETCH, State.LOOK, State.JUMP]:
		set_state(State.IDLE)
	if conv_home.x < 0:
		conv_home = pos_f
		var r := _usable()
		var dir := signf(r.get_center().x - (pos_f.x + WIN_SIZE.x * 0.5))
		_go_to(Vector2(pos_f.x + dir * 110.0, pos_f.y), 75.0, false)
	else:
		has_target = false


func _go_to(p: Vector2, speed: float, run: bool) -> void:
	var r := _usable()
	p.x = clampf(p.x, r.position.x, r.end.x - WIN_SIZE.x)
	p.y = clampf(p.y, r.position.y, r.end.y - WIN_SIZE.y)
	target = p
	has_target = true
	max_speed = speed
	running = run
	var nd := signf(p.x - pos_f.x)
	if absf(p.x - pos_f.x) > 20.0 and nd != signf(face_dir) and vel.length() < 10.0:
		turn_wait = 0.4          # turn toward the new direction before stepping off


func _pick_destination() -> Vector2:
	var r := _usable()
	var lo_x := float(r.position.x)
	var hi_x := float(r.end.x - WIN_SIZE.x)
	var lo_y := float(r.position.y)
	var hi_y := float(r.end.y - WIN_SIZE.y)
	var dir := 1.0 if randf() < 0.5 else -1.0
	if pos_f.x - lo_x < 220.0:
		dir = 1.0                # prefer the side with room
	elif hi_x - pos_f.x < 220.0:
		dir = -1.0
	var x := clampf(pos_f.x + dir * randf_range(150.0, 460.0), lo_x, hi_x)
	# mostly strolls in the lower part of the screen, like walking on the desk
	var y := clampf(pos_f.y + randf_range(-90.0, 90.0) + (lerpf(lo_y, hi_y, 0.8) - pos_f.y) * 0.4, lo_y, hi_y)
	return Vector2(x, y)


func _walk_leg() -> void:
	var run := randf() < 0.18
	_go_to(_pick_destination(), 125.0 if run else randf_range(42.0, 58.0), run)
	set_state(State.RUN if run else State.WALK)


func _arrived() -> void:
	running = false
	face_dir = 0.0
	_save_position()
	if state in [State.WALK, State.RUN]:
		legs_left -= 1
		if legs_left > 0 and not _in_conv():
			# short pause and a look around, then off again in another direction
			set_state(State.CURIOUS if randf() < 0.6 else State.IDLE)
			pending_leg = true
			next_behaviour = t + randf_range(1.8, 3.5)
		else:
			set_state(State.IDLE)
			next_behaviour = t + randf_range(5.0, 11.0) / _rate()


var _dbg_m := 0.0


func _motion(delta: float) -> void:
	if demo and t - _dbg_m > 1.0:
		_dbg_m = t
		print("[move] t=%.1f pos_f=%s win=%s target=%s has=%s vel=%s usable=%s screen=%d state=%s" % [t, Vector2i(pos_f), DisplayServer.window_get_position(), Vector2i(target), has_target, Vector2i(vel), _usable(), DisplayServer.window_get_current_screen(), State.keys()[state]])
	if dragging:
		vel = Vector2.ZERO
		return
	var desired := Vector2.ZERO
	if has_target:
		var to := target - pos_f
		var d := to.length()
		if d < 1.5:
			pos_f = target
			has_target = false
			vel = Vector2.ZERO
			DisplayServer.window_set_position(Vector2i(pos_f.round()))
			_arrived()
			return
		var slow_r := 150.0 if running else 90.0          # ease out near the destination
		var sp := maxf(max_speed * clampf(d / slow_r, 0.0, 1.0), 8.0)
		desired = to / d * sp
	if turn_wait > 0.0:
		turn_wait -= delta
		desired = Vector2.ZERO
	vel = vel.move_toward(desired, (210.0 if running else 95.0) * delta)   # ease in
	if vel.length_squared() < 0.04:
		vel = Vector2.ZERO
		return
	pos_f += vel * delta
	var r := _usable()
	pos_f.x = clampf(pos_f.x, r.position.x, r.end.x - WIN_SIZE.x)
	pos_f.y = clampf(pos_f.y, r.position.y, r.end.y - WIN_SIZE.y)
	var ip := Vector2i(pos_f.round())
	if ip != DisplayServer.window_get_position():
		DisplayServer.window_set_position(ip)
	var spd := vel.length()
	if fx.enabled and spd > 18.0:
		step_fx -= delta
		if step_fx <= 0.0:
			step_fx = 0.16 if running else 0.45
			fx.leaf(FEET, vel)
			if running:
				fx.trail(BODY_C + Vector2(-signf(vel.x) * 45.0, 25.0), vel)


func _behaviour(delta: float) -> void:
	_motion(delta)
	var in_conv := _in_conv()
	if in_conv:
		if voice.speaking or voice.is_listening() or thinking:
			conv_until = maxf(conv_until, t + 4.0)      # (only real activity keeps the conversation open)
		pending_leg = false
		if state in [State.WALK, State.RUN, State.DANCE, State.CURIOUS, State.SIT, State.STRETCH, State.LOOK, State.YAWN]:
			set_state(State.IDLE)
	# orientation: toward where she walks, otherwise toward the user
	if has_target and absf(target.x - pos_f.x) > 15.0 and not (in_conv and conv_home.x < 0):
		face_dir = signf(target.x - pos_f.x)
	elif not has_target and turn_wait <= 0.0:
		face_dir = 0.0
	# conversation over: walk back to where she was, then resume her stroll
	if conv_home.x >= 0 and not in_conv and not has_target and state in [State.IDLE, State.LISTEN]:
		legs_left = 1
		_go_to(conv_home, 50.0, false)
		conv_home = Vector2(-1, -1)
		set_state(State.WALK)
	if state == State.LISTEN and not voice.is_listening() and mic_state != "recording" and mic_state != "processing" and state_time > 1.0 and not thinking:
		set_state(State.IDLE)
	if in_conv or dragging or pet_hidden or has_target:
		return
	# discreet glowing specks around her
	if fx.enabled and state in [State.IDLE, State.SIT, State.CURIOUS, State.LOOK, State.SLEEPY, State.DANCE]:
		ambient_t -= delta
		if ambient_t <= 0.0:
			ambient_t = randf_range(1.6, 3.4)
			fx.mote(BODY_C + Vector2(0, -25), 55.0, 85.0)
	# getting sleepy when left alone
	var idle_for := t - last_interaction
	if state == State.IDLE and idle_for > (45.0 if demo else 200.0):
		set_state(State.YAWN)
		if not sleepy_said:
			sleepy_said = true
			say("Zzz... فيا النعاس شوية", 4.0)
		return
	if state != State.IDLE or t < next_behaviour:
		return
	if pending_leg:
		pending_leg = false
		_walk_leg()
		return
	var rate := _rate()
	next_behaviour = t + randf_range(6.0, 13.0) / rate
	var roll := randf()
	var walk_p := 0.5 * minf(1.0, rate) if settings.get("walk_around", true) else 0.0
	if roll < walk_p:
		legs_left = randi_range(1, 3)
		_walk_leg()
	elif roll < walk_p + 0.12:
		set_state(State.CURIOUS)
	elif roll < walk_p + 0.20:
		set_state(State.LOOK)
	elif roll < walk_p + 0.27:
		set_state(State.SIT)
	elif roll < walk_p + 0.33:
		set_state(State.STRETCH)
	elif roll < walk_p + 0.40:
		set_state(State.DANCE)
	elif roll < walk_p + 0.46:
		set_state(State.JUMP)


func _to_idle() -> void:
	set_state(State.IDLE)
	next_behaviour = maxf(next_behaviour, t + randf_range(3.0, 7.0) / _rate())


func _click_reaction() -> void:
	if t - last_click < 1.2:
		return
	last_click = t
	has_target = false
	legs_left = 0
	pending_leg = false
	next_behaviour = t + 6.0
	if state == State.WAKE:
		say("ممم... فيقتيني", 3.0)
		return
	var r := randf()
	if r < 0.4:
		set_state(State.HAPPY)
	elif r < 0.7:
		set_state(State.JUMP)
	else:
		set_state(State.DANCE)
	say(CLICK_LINES.pick_random(), 3.0)
	fx.hearts(Vector2(150, 200), 2)


# ------------------------------------------------------------------ input / dragging
func _input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
		if event.pressed:
			if event.position.distance_to(BADGE_C) <= BADGE_R + 3:
				_set_setting("mic_muted", not settings.get("mic_muted", false))
				return
			if event.double_click:
				dragging = false
				_toggle_panel()             # double-click = chat / tasks / settings panel
				return
			dragging = true
			moved = false
			has_target = false
			press_pos = DisplayServer.mouse_get_position()
			grab_offset = press_pos - DisplayServer.window_get_position()
			_wake_up()
		elif dragging:
			dragging = false
			if moved:
				pos_f = Vector2(DisplayServer.window_get_position())
				_save_position()
				conv_home = Vector2(-1, -1)
				legs_left = 0
				pending_leg = false
				next_behaviour = t + 6.0      # rest a moment where she was put, then stroll again
				var r := _usable()
				var inside := Vector2(clampf(pos_f.x, r.position.x, r.end.x - WIN_SIZE.x), clampf(pos_f.y, r.position.y, r.end.y - WIN_SIZE.y))
				if inside.distance_to(pos_f) > 1.0:
					_go_to(inside, 90.0, false)   # dropped partly off-screen: she walks back into view
				if state in [State.WALK, State.RUN]:
					set_state(State.IDLE)
					_state_from_snapshot()
			elif voice.speaking:
				_stop_speaking()          # click while she talks = stop
			else:
				_click_reaction()
	elif event is InputEventMouseMotion:
		var lp: Vector2 = event.position
		if dragging:
			var mp := DisplayServer.mouse_get_position()
			if not moved and (mp - press_pos).length() > 4:
				moved = true
				if state in [State.IDLE, State.WORK, State.THINK, State.SLEEPY, State.SIT, State.LOOK, State.STRETCH, State.CURIOUS, State.DANCE]:
					set_state(State.WALK)
			if moved:
				DisplayServer.window_set_position(mp - grab_offset)
				pos_f = Vector2(mp - grab_offset)
		elif lp.y < PET_RECT.position.y + 110:     # stroking her mossy head
			if t - pet_motion_t > 1.5:
				pet_motion = 0.0
			pet_motion_t = t
			pet_motion += event.relative.length()
			if pet_motion > 500 and t - last_tickle > 20 and state in [State.IDLE, State.SLEEPY, State.SIT, State.LOOK, State.CURIOUS]:
				last_tickle = t
				pet_motion = 0.0
				_wake_up()
				set_state(State.HAPPY)
				say(["هههه! دغدغتيني!", "ممم، الموس ديالي رطب، ياك؟", "هيهي، عاود عاود!"].pick_random(), 3.0)


func _restore_position() -> void:
	if cfg.load(CFG_PATH) == OK and cfg.has_section_key("window", "pos"):
		var p: Vector2i = cfg.get_value("window", "pos")
		for s in DisplayServer.get_screen_count():
			var r := DisplayServer.screen_get_usable_rect(s)
			if r.grow(-40).has_point(p + Vector2i(150, 250)):
				DisplayServer.window_set_position(Vector2i(clampi(p.x, r.position.x, r.end.x - WIN_SIZE.x), clampi(p.y, r.position.y, r.end.y - WIN_SIZE.y)))
				return
	var r := DisplayServer.screen_get_usable_rect(DisplayServer.get_primary_screen())
	DisplayServer.window_set_position(r.end - WIN_SIZE - Vector2i(40, 0))


func _save_position() -> void:
	cfg.set_value("window", "pos", DisplayServer.window_get_position())
	cfg.save(CFG_PATH)


# ------------------------------------------------------------------ animation
func set_state(s: int) -> void:
	if s == state:
		return
	state = s
	state_time = 0.0
	if demo:
		print("[pet] %.1f state=%s pos=%s face=%s" % [t, State.keys()[s], Vector2i(pos_f), face_dir])
	if fx == null:
		return
	match s:
		State.HAPPY:
			fx.sparkles(Vector2(150, 175), 7)
			fx.hearts(Vector2(150, 205), 3)
			_record("happy", 0.5)
		State.SUCCESS:
			fx.sparkles(Vector2(150, 175), 10)
			fx.leaves_burst(Vector2(150, 215), 4)
		State.DANCE:
			fx.hearts(Vector2(150, 205), 2)
			fx.sparkles(Vector2(150, 185), 4)
			_record("dance", 1.0)
		State.WAKE:
			fx.wake_glow(BODY_C)
			_record("wake", 0.35)
		State.SURPRISED:
			fx.sparkles(Vector2(150, 165), 3, 50.0)
		State.JUMP:
			jump_fx = 0
		State.WALK, State.RUN:
			_record("walk_" + ("right" if target.x > pos_f.x else "left"), 1.2)
		State.CURIOUS:
			_record("curious", 1.2)
		State.YAWN:
			_record("yawn", 1.2)


func _process(delta: float) -> void:
	t += delta
	state_time += delta
	_poll_ws()
	if bubble.visible and t > bubble_until and not voice.speaking:
		_hide_bubble()
	match state:
		State.SUCCESS:
			if state_time > 3.2: _settle()
		State.ERROR:
			if state_time > 4.5: _settle()
		State.HAPPY, State.CONCERNED:
			if state_time > 2.2: _settle()
		State.SURPRISED:
			if state_time > 0.9: _settle()
		State.LOOK:
			if state_time > 3.5: _to_idle()
		State.CURIOUS:
			if state_time > 3.4: _to_idle()
		State.STRETCH:
			if state_time > 3.0: _to_idle()
		State.SIT:
			if state_time > 7.0: _to_idle()
		State.YAWN:
			if state_time > 2.6: set_state(State.SLEEPY)
		State.WAKE:
			if state_time > 1.9: _to_idle()
		State.DANCE:
			if fx.enabled and fmod(state_time, 0.9) < delta:
				fx.sparkles(Vector2(150, 190), 2, 60.0)
			if state_time > 4.4: _settle()
		State.JUMP:
			if jump_fx == 0 and state_time > 0.22:
				jump_fx = 1
				fx.dust(FEET, 5)
				fx.sparkles(Vector2(150, 260), 2, 50.0)
				_record("jump", 0.25)
			elif jump_fx == 1 and state_time > 0.82:
				jump_fx = 2
				fx.dust(FEET, 9)
			if state_time > 1.25: _settle()
	# look toward the mouse pointer (where the user is)
	var mp := Vector2(DisplayServer.mouse_get_position())
	var lv := (mp - (pos_f + BODY_C - Vector2(0, 70))) / 450.0
	look = look.lerp(Vector2(clampf(lv.x, -1.0, 1.0), clampf(lv.y, -1.0, 1.0)), _ease(5.0, delta))
	_behaviour(delta)
	if fx:
		var need: bool = fx.needs_room()
		if need != room_active:
			room_active = need
			_update_passthrough()
	# CPU budget: 20 fps when calm, 30 fps while moving or animating
	var calm := state in [State.IDLE, State.SLEEPY, State.SIT, State.THINK, State.LISTEN, State.WORK, State.WAIT] and vel == Vector2.ZERO and not has_target and not dragging
	Engine.max_fps = 20 if calm else 30
	if model:
		_animate(delta)


func _settle() -> void:
	if voice.is_listening():
		set_state(State.LISTEN)
	else:
		_to_idle()
		_state_from_snapshot()


func _animate(delta: float) -> void:
	var pos := Vector3.ZERO
	var rot := Vector3(0, base_rot_y + face_dir * 1.15, 0)
	var sc := 1.0
	var head_rot := Vector3.ZERO
	var al := Vector3.ZERO   # arm rotations (x = forward swing, z = raise sideways)
	var ar := Vector3.ZERO
	var st := state_time
	var eye_k := 1.0
	var mouth_target: float = voice.mouth_level()
	var follows_look := false
	match state:
		State.IDLE:
			sc = 1.0 + 0.014 * sin(t * 2.2)
			head_rot.z = deg_to_rad(2.5) * sin(t * 0.7)
			head_rot.x = deg_to_rad(1.5) * sin(t * 0.9 + 1.0)
			al.z = deg_to_rad(-3) * sin(t * 2.2)
			ar.z = -al.z
			pos.x = 0.006 * sin(t * 0.6)
			follows_look = true
		State.WALK:
			head_rot.z = deg_to_rad(-2) * sin(t * 4.0)
			sc = 1.0 + 0.01 * sin(t * 2.0)
		State.RUN:
			eye_k = 0.9
			head_rot.x = deg_to_rad(4)
		State.THINK:
			head_rot.z = deg_to_rad(12) * smoothstep(0.0, 0.5, st)
			head_rot.x = deg_to_rad(-6)
			ar.x = deg_to_rad(-75) * smoothstep(0.0, 0.5, st)
			ar.z = deg_to_rad(20) * smoothstep(0.0, 0.5, st)
			rot.y += deg_to_rad(8) * sin(t * 1.2)
			sc = 1.0 + 0.008 * sin(t * 2.0)
		State.WORK:
			al.x = deg_to_rad(-40 + 18 * sin(t * 14.0))
			ar.x = deg_to_rad(-40 + 18 * sin(t * 14.0 + PI))
			head_rot.x = deg_to_rad(6 + 3 * sin(t * 7.0))
			pos.y = 0.006 * abs(sin(t * 7.0))
		State.SUCCESS:
			var hop := fmod(st, 0.55) / 0.55
			pos.y = 0.16 * 4.0 * hop * (1.0 - hop) if st < 1.65 else 0.0
			al.z = deg_to_rad(-140)
			ar.z = deg_to_rad(140)
			rot.y += TAU * smoothstep(0.0, 1.1, st) if st < 1.1 else 0.0
			head_rot.x = deg_to_rad(-10)
			eye_k = 0.6
		State.ERROR:
			pos.x = 0.025 * sin(t * 40.0) * max(0.0, 1.0 - st / 1.2)
			head_rot.x = deg_to_rad(18) * smoothstep(0.0, 0.6, st)
			head_rot.z = deg_to_rad(-6)
			al.z = deg_to_rad(8)
			ar.z = deg_to_rad(-8)
			sc = 1.0 - 0.03 * smoothstep(0.0, 0.6, st)
			eye_k = 0.55
		State.WAIT:
			pos.y = 0.02 * abs(sin(t * 3.0))
			head_rot.z = deg_to_rad(10) * sin(t * 1.5)
			ar.z = deg_to_rad(120 + 15 * sin(t * 6.0))
		State.LISTEN:
			# attentive: leans in, head tilted, hand cupped near the ear, eyes a bit wider
			head_rot.z = deg_to_rad(-13) * smoothstep(0.0, 0.4, st)
			head_rot.x = deg_to_rad(-5)
			al.z = deg_to_rad(-105) * smoothstep(0.0, 0.4, st)
			al.x = deg_to_rad(-25)
			pos.y = 0.01 * sin(t * 3.0)
			sc = 1.0 + 0.01 * sin(t * 2.5)
			eye_k = 1.1
			follows_look = true
		State.SPEAK:
			var m := mouth_s
			head_rot.x = deg_to_rad(-2) - m * deg_to_rad(5)
			head_rot.z = deg_to_rad(4) * sin(t * 1.7)
			pos.y = 0.012 * m
			al.x = deg_to_rad(-20) * (0.5 + 0.5 * sin(t * 2.6))
			ar.x = deg_to_rad(-20) * (0.5 + 0.5 * sin(t * 2.6 + 1.8))
			follows_look = true
			match emotion:
				"excited":
					al.z = deg_to_rad(-70); ar.z = deg_to_rad(70)
					pos.y += 0.03 * abs(sin(t * 6.0))
				"happy":
					rot.z = deg_to_rad(4) * sin(t * 2.5)
					eye_k = 0.8
				"concerned":
					head_rot.z = deg_to_rad(-10); al.z = deg_to_rad(10); ar.z = deg_to_rad(-10)
					eye_k = 0.75
				"sleepy":
					head_rot.x = deg_to_rad(10); eye_k = 0.4
				"curious":
					head_rot.z = deg_to_rad(-12)
		State.HAPPY:
			# little jumps of joy
			pos.y = 0.085 * abs(sin(st * 6.5)) * maxf(0.0, 1.0 - st / 2.2)
			rot.z = deg_to_rad(8) * sin(t * 8.0)
			al.z = deg_to_rad(-60); ar.z = deg_to_rad(60)
			eye_k = 0.45
		State.SURPRISED:
			var k := smoothstep(0.0, 0.15, st) * (1.0 - smoothstep(0.5, 0.9, st))
			pos.y = 0.07 * k
			al.z = deg_to_rad(-50) * k; ar.z = deg_to_rad(50) * k
			head_rot.x = deg_to_rad(-12) * k
			eye_k = 1.2
		State.CONCERNED:
			head_rot.z = deg_to_rad(-12); head_rot.x = deg_to_rad(8)
			al.x = deg_to_rad(-30); ar.x = deg_to_rad(-30)
			al.z = deg_to_rad(15); ar.z = deg_to_rad(-15)
			eye_k = 0.75
		State.SLEEPY:
			sc = 1.0 + 0.022 * sin(t * 1.1)
			head_rot.x = deg_to_rad(16) + deg_to_rad(4) * sin(t * 1.1)
			head_rot.z = deg_to_rad(8)
			al.z = deg_to_rad(6); ar.z = deg_to_rad(-6)
			pos.y = -0.015
			eye_k = 0.12
		State.SIT:
			var k := smoothstep(0.0, 0.6, st) * (1.0 - smoothstep(6.3, 7.0, st))
			pos.y = -0.05 * k
			sc = 1.0 - 0.06 * k
			head_rot.z = deg_to_rad(6) * sin(t * 0.8)
			al.x = deg_to_rad(-35) * k; ar.x = deg_to_rad(-35) * k
			follows_look = true
		State.STRETCH:
			var k := sin(clampf(st / 3.0, 0.0, 1.0) * PI)
			al.z = deg_to_rad(-160) * k; ar.z = deg_to_rad(160) * k
			sc = 1.0 + 0.05 * k
			head_rot.x = deg_to_rad(-15) * k
			eye_k = 1.0 - 0.7 * k
		State.LOOK:
			head_rot.y = deg_to_rad(35) * sin(st * 1.8)
			head_rot.z = deg_to_rad(5) * sin(st * 1.8)
			rot.y += deg_to_rad(12) * sin(st * 1.8)
		State.CURIOUS:
			# head tilted, hand near the chin, looking left and right
			var k := smoothstep(0.0, 0.5, st) * (1.0 - smoothstep(2.9, 3.4, st))
			head_rot.z = deg_to_rad(17) * k
			head_rot.y = deg_to_rad(32) * sin(st * 1.4) * k
			head_rot.x = deg_to_rad(-6) * k
			ar.x = deg_to_rad(-60) * k
			ar.z = deg_to_rad(18) * k
			rot.y += deg_to_rad(10) * sin(st * 1.4) * k
			eye_k = 1.12
		State.YAWN:
			var k := sin(clampf(st / 2.4, 0.0, 1.0) * PI)
			al.z = deg_to_rad(-150) * k; ar.z = deg_to_rad(150) * k
			head_rot.x = deg_to_rad(-14) * k + deg_to_rad(14) * smoothstep(2.0, 2.6, st)
			sc = 1.0 + 0.05 * k
			eye_k = maxf(0.12, 1.0 - 0.9 * k - 0.6 * smoothstep(1.8, 2.6, st))
			mouth_target = maxf(mouth_target, 0.95 * k)
		State.WAKE:
			var e := smoothstep(0.0, 1.4, st)
			var k2 := sin(clampf((st - 0.5) / 1.3, 0.0, 1.0) * PI)
			eye_k = 0.15 + 0.85 * e
			head_rot.x = deg_to_rad(16) * (1.0 - e) - deg_to_rad(6) * k2
			al.z = deg_to_rad(-95) * k2; ar.z = deg_to_rad(95) * k2
			sc = 1.0 + 0.035 * k2
		State.DANCE:
			var b := st * 6.0
			var sw := sin(b * 0.5)
			rot.y += deg_to_rad(24) * sw
			rot.z = deg_to_rad(6) * sw
			pos.x = 0.04 * sw
			pos.y = 0.028 * abs(sin(b))
			al.z = deg_to_rad(-60 - 55 * maxf(0.0, sw))
			ar.z = deg_to_rad(60 + 55 * maxf(0.0, -sw))
			head_rot.z = deg_to_rad(11) * sw
			eye_k = 0.6
		State.JUMP:
			if st < 0.22:                          # anticipation squash
				var k := st / 0.22
				sc = 1.0 - 0.09 * k
				pos.y = -0.02 * k
				al.z = deg_to_rad(25) * k; ar.z = deg_to_rad(-25) * k
			elif st < 0.82:                        # airborne, arms up
				var u := (st - 0.22) / 0.6
				pos.y = 0.24 * 4.0 * u * (1.0 - u)
				sc = 1.0 + 0.06 * (1.0 - absf(2.0 * u - 1.0))
				al.z = deg_to_rad(-130); ar.z = deg_to_rad(130)
				head_rot.x = deg_to_rad(-8)
				eye_k = 0.6
			else:                                  # landing squash
				var u := clampf((st - 0.82) / 0.35, 0.0, 1.0)
				sc = 1.0 - 0.08 * sin(u * PI)
				eye_k = 0.7
	# look at the user / pointer when facing her
	if follows_look and face_dir == 0.0:
		head_rot.y += look.x * 0.55
		head_rot.x += look.y * 0.22
		rot.y += look.x * 0.18
	# locomotion layer: footsteps follow the real speed, so starts and stops blend smoothly
	var spd := vel.length()
	var lk := clampf(spd / 50.0, 0.0, 1.0)
	if lk > 0.01:
		step_phase += delta * (5.0 + spd * 0.075)
		var s := sin(step_phase)
		pos.y += absf(s) * (0.045 if running else 0.032) * lk
		rot.z += deg_to_rad(5.0) * s * lk
		rot.x += (0.13 if running else 0.035) * lk
		if state in [State.WALK, State.RUN, State.IDLE, State.LISTEN]:
			al.x = deg_to_rad(45.0 if running else 28.0) * s * lk
			ar.x = -al.x
	if dragging and moved:                     # dangling while carried
		pos.y += 0.01 * sin(t * 9.0)
		al.z = deg_to_rad(-45 + 10 * sin(t * 9.0)); ar.z = deg_to_rad(45 - 10 * sin(t * 9.0))
		eye_k = 1.15
	mouth_s = lerpf(mouth_s, mouth_target, _ease(14.0, delta))
	model.position = model.position.lerp(pos, _ease(14.0, delta))
	model.rotation = rot if state == State.SUCCESS and st < 1.1 else model.rotation.lerp(rot, _ease(6.5, delta))
	var s_cur := model.scale.y + (sc - model.scale.y) * _ease(12.0, delta)
	var sx := 1.0 / sqrt(maxf(s_cur, 0.5))    # squash & stretch keeps the volume
	model.scale = Vector3(sx, s_cur, sx)
	if head: head.rotation = head.rotation.lerp(head_rot, _ease(7.0, delta))
	if arm_l: arm_l.rotation = arm_l.rotation.lerp(al, _ease(9.0, delta))
	if arm_r: arm_r.rotation = arm_r.rotation.lerp(ar, _ease(9.0, delta))
	if mouth_open:
		mouth_open.visible = mouth_s > 0.04
		mouth_open.scale = Vector3(mouth_base.x * (0.75 + 0.25 * mouth_s), mouth_base.y * mouth_s, mouth_base.z)
	_blink(eye_k)


func _blink(eye_k: float) -> void:
	if eye_l == null or eye_r == null:
		return
	if blink_t < 0.0 and t > next_blink:
		blink_t = 0.0
	var k := 1.0
	if blink_t >= 0.0:
		blink_t += get_process_delta_time()
		k = 1.0 - sin(clampf(blink_t / 0.16, 0.0, 1.0) * PI) * 0.92
		if blink_t > 0.16:
			blink_t = -1.0
			next_blink = t + randf_range(2.5, 5.5)
	k = minf(k, eye_k) if eye_k < 1.0 else k * eye_k
	var w := 1.0 if eye_k <= 1.0 else eye_k
	eye_l.scale = Vector3(eye_scale_l.x * w, eye_scale_l.y * k, eye_scale_l.z)
	eye_r.scale = Vector3(eye_scale_r.x * w, eye_scale_r.y * k, eye_scale_r.z)
