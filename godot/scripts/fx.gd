extends Control
## Light 2D particle effects for Loulou (sparkles, leaves, motes, hearts, dust, rings).
## Pure CPU + canvas drawing, capped count, and it sleeps (no _process, no redraw)
## when nothing is alive, so it costs nothing while idle.

const MAX_P := 70
const MINT := Color(0.72, 1.0, 0.82)
const SOFT_GOLD := Color(1.0, 0.96, 0.7)
const LEAF_COLS := [Color(0.42, 0.7, 0.26), Color(0.55, 0.8, 0.32), Color(0.34, 0.6, 0.22), Color(0.66, 0.86, 0.45)]
const HEART_COLS := [Color(1.0, 0.66, 0.74), Color(0.98, 0.78, 0.84), Color(0.72, 0.95, 0.78)]

var enabled := true
var ps: Array = []          # each particle: Dictionary
var _time := 0.0


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_process(false)


## True while a particle that may leave the character's outline is alive
## (the window's click/draw region is enlarged for that time).
func needs_room() -> bool:
	for p in ps:
		if p.room:
			return true
	return false


func clear() -> void:
	ps.clear()
	queue_redraw()
	set_process(false)


func _add(p: Dictionary) -> void:
	if not enabled:
		return
	if ps.size() >= MAX_P:
		ps.pop_front()
	p.age = 0.0
	if not p.has("room"): p.room = true
	if not p.has("rot"): p.rot = 0.0
	if not p.has("spin"): p.spin = 0.0
	if not p.has("g"): p.g = 0.0
	ps.append(p)
	set_process(true)


# ------------------------------------------------------------------ emitters
func sparkles(c: Vector2, n := 6, spread := 70.0) -> void:
	for i in n:
		var a := randf() * TAU
		_add({"k": "star", "p": c + Vector2(cos(a), sin(a) * 0.7) * randf_range(spread * 0.4, spread),
			"v": Vector2(randf_range(-10, 10), randf_range(-30, -12)), "life": randf_range(0.8, 1.4),
			"size": randf_range(4.0, 7.5), "col": MINT if randf() < 0.6 else SOFT_GOLD, "spin": randf_range(-2, 2)})


func hearts(c: Vector2, n := 3) -> void:
	for i in n:
		_add({"k": "heart", "p": c + Vector2(randf_range(-55, 55), randf_range(-10, 15)),
			"v": Vector2(randf_range(-8, 8), randf_range(-38, -24)), "life": randf_range(1.3, 1.9),
			"size": randf_range(5.0, 7.5), "col": HEART_COLS.pick_random()})


func leaf(feet: Vector2, walk_vel: Vector2) -> void:
	# window coordinates move with Loulou: -walk_vel keeps the leaf where it fell on screen
	_add({"k": "leaf", "p": feet + Vector2(randf_range(-22, 22), randf_range(-14, 0)),
		"v": Vector2(-walk_vel.x * 0.9 + randf_range(-12, 12), randf_range(-30, -12)), "g": 70.0,
		"life": randf_range(0.9, 1.3), "size": randf_range(4.5, 6.5), "col": LEAF_COLS.pick_random(),
		"rot": randf() * TAU, "spin": randf_range(-4, 4), "drag": -walk_vel.x * 0.9})


func leaves_burst(c: Vector2, n := 5) -> void:
	for i in n:
		var a := randf_range(-PI, 0)
		_add({"k": "leaf", "p": c, "v": Vector2(cos(a), sin(a)) * randf_range(40, 80), "g": 60.0,
			"life": randf_range(1.0, 1.5), "size": randf_range(4.5, 6.5), "col": LEAF_COLS.pick_random(),
			"rot": randf() * TAU, "spin": randf_range(-5, 5)})


func mote(c: Vector2, rx := 70.0, ry := 100.0) -> void:
	# discrete glowing speck that stays inside the character outline
	_add({"k": "mote", "p": c + Vector2(randf_range(-rx, rx), randf_range(-ry, ry)),
		"v": Vector2(randf_range(-5, 5), randf_range(-12, -4)), "life": randf_range(1.8, 2.8),
		"size": randf_range(1.6, 2.6), "col": MINT, "room": false})


func dust(feet: Vector2, n := 8) -> void:
	for i in n:
		var dir := -1.0 if i % 2 == 0 else 1.0
		_add({"k": "dust", "p": feet + Vector2(randf_range(-10, 10), randf_range(-4, 2)),
			"v": Vector2(dir * randf_range(30, 70), randf_range(-14, -4)), "life": randf_range(0.5, 0.8),
			"size": randf_range(3.0, 5.0), "col": Color(0.86, 0.97, 0.86) if randf() < 0.6 else MINT})


func trail(p: Vector2, walk_vel: Vector2) -> void:
	_add({"k": "trail", "p": p + Vector2(randf_range(-8, 8), randf_range(-6, 6)),
		"v": Vector2(-walk_vel.x, randf_range(-6, 2)), "life": 0.55, "size": randf_range(1.5, 2.4), "col": MINT})


func wake_glow(c: Vector2) -> void:
	_add({"k": "ring", "p": c, "v": Vector2.ZERO, "life": 1.1, "size": 30.0, "col": MINT, "room": false})
	_add({"k": "ring", "p": c, "v": Vector2.ZERO, "life": 1.4, "size": 18.0, "col": SOFT_GOLD, "room": false})
	for i in 6:
		mote(c, 60.0, 70.0)


# ------------------------------------------------------------------ update + draw
func _process(delta: float) -> void:
	_time += delta
	var i := ps.size() - 1
	while i >= 0:
		var p: Dictionary = ps[i]
		p.age = p.age + delta
		if p.age >= p.life:
			ps.remove_at(i)
		else:
			var v: Vector2 = p.v
			v.y += p.g * delta
			if p.k == "leaf":
				v.x = lerpf(v.x, p.get("drag", 0.0), 1.0 - exp(-delta * 1.5)) + sin(_time * 5.0 + p.rot) * 6.0 * delta
			elif p.k == "dust":
				v *= exp(-delta * 3.0)
			p.v = v
			p.p = (p.p as Vector2) + v * delta
			p.rot = p.rot + p.spin * delta
		i -= 1
	queue_redraw()
	if ps.is_empty():
		set_process(false)


func _draw() -> void:
	for p in ps:
		var u: float = p.age / p.life
		var fade := minf(1.0, u * 6.0) * (1.0 - u * u)   # quick fade-in, soft fade-out
		var c: Color = p.col
		c.a *= fade
		match p.k:
			"star":
				var tw := 0.7 + 0.3 * sin(_time * 12.0 + p.rot * 3.0)
				_star(p.p, p.size * tw, p.rot, c)
			"heart":
				_heart(p.p, p.size * (0.8 + 0.3 * minf(1.0, u * 4.0)), c)
			"leaf":
				_leaf(p.p, p.size, p.rot, c)
			"mote":
				draw_circle(p.p, p.size * 2.6, Color(c, c.a * 0.18))
				draw_circle(p.p, p.size, Color(1, 1, 1, c.a * 0.75))
			"dust":
				draw_circle(p.p, p.size * (1.0 + u * 1.4), Color(c, c.a * 0.5))
			"trail":
				draw_circle(p.p, p.size * (1.0 - u * 0.6), Color(c, c.a * 0.6))
			"ring":
				var r: float = p.size + u * 70.0
				draw_arc(p.p, r, 0.0, TAU, 40, Color(c, c.a * 0.55), 2.0 * (1.0 - u) + 0.6, true)


func _star(c: Vector2, s: float, rot: float, col: Color) -> void:
	var pts := PackedVector2Array()
	for i in 8:
		var a := rot + i * PI / 4.0
		var r := s if i % 2 == 0 else s * 0.32
		pts.append(c + Vector2(cos(a), sin(a)) * r)
	draw_circle(c, s * 0.9, Color(col, col.a * 0.15))
	draw_colored_polygon(pts, col)


func _heart(c: Vector2, s: float, col: Color) -> void:
	draw_circle(c + Vector2(-s * 0.5, -s * 0.2), s * 0.55, col)
	draw_circle(c + Vector2(s * 0.5, -s * 0.2), s * 0.55, col)
	draw_colored_polygon(PackedVector2Array([c + Vector2(-s * 1.02, 0.0), c + Vector2(s * 1.02, 0.0), c + Vector2(0, s * 1.15)]), col)


func _leaf(c: Vector2, s: float, rot: float, col: Color) -> void:
	var pts := PackedVector2Array()
	var ax := Vector2(cos(rot), sin(rot))
	var ay := Vector2(-ax.y, ax.x)
	for i in 10:
		var a := i * TAU / 10.0
		pts.append(c + ax * cos(a) * s + ay * sin(a) * s * 0.45)
	draw_colored_polygon(pts, col)
	draw_line(c - ax * s * 0.9, c + ax * s * 0.9, Color(0.25, 0.45, 0.15, col.a * 0.8), 1.0, true)
