extends Node
## World — the machinery of travel between areas. Autoloaded as `World`.
##
## An area is a scene whose root extends `AreaBase`. Travel unloads the current
## area, instantiates the next one under `area_root`, drops the player on the
## requested spawn point and fades back in. The registry lives in
## `src/data/areas.gd` (`AreaRegistry`).

signal travel_started(area_id: String, spawn_id: String)
signal area_changed(area_id: String, spawn_id: String)
signal area_built(area: Node3D)
## Web only: how much of a freshly built area has been revealed (0..1). See _warm_reveal().
signal warm_progress(fraction: float)

## Web builds compile each new shader the first time something using it is
## drawn, all inside one frame. Drawing a whole area on its first frame froze
## the tab for seconds (Firefox offers to stop the page). So on the web a new
## area is revealed in instalments: everything starts culled and comes back a
## batch per frame, the batch sized so that no single frame runs long. It
## happens behind the travel fade, or the loading curtain on first boot.
## Behind the curtain a frame can run long without anyone seeing it; this
## budget only has to stay well clear of the browser's unresponsive-page alarm.
const WARM_TARGET_MS := 250

var current_area: Node3D = null
var current_area_id := ""
var current_spawn_id := ""
var previous_area_id := ""
var traveling := false
## Set by Main: the Node3D inside the low-res SubViewport that areas are parented to.
var area_root: Node3D = null
## Set by Main: the HUD (fades, area name toasts).
var hud: Node = null
## When true (headless tours, tests) travel skips fades and waits.
var quiet := false


func info(area_id: String) -> Dictionary:
	return AreaRegistry.info(area_id)

func has_area(area_id: String) -> bool:
	return AreaRegistry.has(area_id)

func area_name(area_id: String) -> String:
	return String(info(area_id).get("name", area_id))


## Travel to `area_id`, arriving at `spawn_id`.
## opts: color (fade colour), duration, silent (no area name toast), keep_velocity
func travel(area_id: String, spawn_id: String = "default", opts: Dictionary = {}) -> void:
	if traveling:
		return
	if not has_area(area_id):
		push_error("World.travel: unknown area '%s'" % area_id)
		return
	if area_root == null:
		push_error("World.travel: no area_root set (is Main running?)")
		return
	traveling = true
	travel_started.emit(area_id, spawn_id)
	var color: Color = opts.get("color", Color.BLACK)
	var dur: float = float(opts.get("duration", 0.7))
	var out_dur: float = float(opts.get("out_duration", dur))
	var in_dur: float = float(opts.get("in_duration", dur))
	if Game.player and Game.player.has_method("set_frozen"):
		Game.player.set_frozen(true)
	if hud and not quiet:
		await hud.fade_out(color, out_dur)
	_unload_current()
	var scene_path: String = info(area_id).scene
	var scene: PackedScene = load(scene_path) as PackedScene if ResourceLoader.exists(scene_path) else null
	if scene == null:
		push_error("World.travel: could not load %s" % scene_path)
		_abort_travel("That door leads nowhere yet.")
		return
	if OS.has_feature("web"):
		# a frame between loading and building keeps the browser's tasks short
		await get_tree().process_frame
	var area := scene.instantiate()
	if not (area is AreaBase):
		push_error("World.travel: %s is not an AreaBase" % scene_path)
		area.free()
		_abort_travel("That door leads nowhere yet.")
		return
	previous_area_id = current_area_id
	current_area_id = area_id
	current_spawn_id = spawn_id
	# count the visit before _ready() so build() sees the current visit number (1 on the first visit)
	var n := Game.visit(area_id)
	Game.set_flag("visited_" + area_id, true)
	area_root.add_child(area)
	current_area = area
	_place_player(area, spawn_id)
	if area.has_method("on_enter"):
		area.on_enter(spawn_id, n)
	area_built.emit(area)
	await _warm_reveal(area)
	Audio.set_ambience(String(info(area_id).get("ambience", "")))
	if not quiet:
		await get_tree().process_frame
		await get_tree().process_frame
	if Game.player and Game.player.has_method("set_frozen"):
		Game.player.set_frozen(false)
	if hud and not quiet:
		hud.fade_in(in_dur)
		if not opts.get("silent", false):
			hud.show_area_name(area_name(area_id), String(info(area_id).get("subtitle", "")))
	traveling = false
	area_changed.emit(area_id, spawn_id)


## Return to the flat. Keepsakes come with you; the toggles do not.
func wake() -> void:
	Game.stats.wakes += 1
	Game.reset_toggles()
	Game.set_flag("has_woken", true)
	travel("apartment", "bed", {"color": Color.WHITE, "duration": 1.4})


## Falling out of the world lands you between channels.
func fall_out() -> void:
	Game.stats.falls += 1
	Game.reset_toggles()
	travel("static", "default", {"color": Color.WHITE, "duration": 0.15})


## Re-enter the current area at a spawn (used by loops that need a rebuild).
func reload_here(spawn_id: String = "default", opts: Dictionary = {}) -> void:
	if current_area_id != "":
		travel(current_area_id, spawn_id, opts)


func spawn_transform(area: Node, spawn_id: String) -> Transform3D:
	if "spawns" in area:
		var spawns: Dictionary = area.spawns
		if spawns.has(spawn_id):
			return spawns[spawn_id]
	var m := area.find_child("Spawn_" + spawn_id, true, false)
	if m is Node3D:
		return (m as Node3D).global_transform
	if "spawns" in area and area.spawns.has("default"):
		push_warning("World: area '%s' has no spawn '%s'; using default" % [current_area_id, spawn_id])
		return area.spawns["default"]
	push_warning("World: area '%s' has no spawn '%s' and no default" % [current_area_id, spawn_id])
	return Transform3D(Basis(), Vector3(0, 1, 0))


## Undo the fade/freeze when a travel cannot complete, so the player is never
## left staring at a black screen with dead controls.
func _abort_travel(message: String) -> void:
	traveling = false
	if Game.player and Game.player.has_method("set_frozen"):
		Game.player.set_frozen(false)
	if hud and not quiet:
		hud.fade_in(0.4)
		hud.show_toast(message)


## True when the area is registered AND its scene file exists.
func is_open(area_id: String) -> bool:
	return has_area(area_id) and ResourceLoader.exists(String(info(area_id).get("scene", "")))


func _place_player(area: Node, spawn_id: String) -> void:
	if Game.player == null:
		return
	var t := spawn_transform(area, spawn_id)
	if Game.player.has_method("teleport_to"):
		Game.player.teleport_to(t)
	else:
		Game.player.global_transform = t


func _unload_current() -> void:
	if current_area == null:
		return
	if current_area.has_method("on_exit"):
		current_area.on_exit()
	area_root.remove_child(current_area)
	current_area.queue_free()
	current_area = null


func _warm_reveal(area: Node) -> void:
	if not OS.has_feature("web"):
		return
	var items: Array[GeometryInstance3D] = []
	_collect_geometry(area, items)
	if items.is_empty():
		warm_progress.emit(1.0)
		return
	# visibility_range is unused elsewhere in the game, so it is free to borrow:
	# an end distance of a millimetre culls the instance from every pass
	for gi in items:
		gi.visibility_range_end = 0.001
	var i := 0
	var batch := 24
	var last := Time.get_ticks_msec()
	while i < items.size():
		var stop := mini(i + batch, items.size())
		while i < stop:
			var gi := items[i]
			if is_instance_valid(gi):
				gi.visibility_range_end = 0.0
			i += 1
		warm_progress.emit(float(i) / float(items.size()))
		await get_tree().process_frame
		var now := Time.get_ticks_msec()
		var took := now - last
		last = now
		if took < WARM_TARGET_MS:
			batch = mini(batch * 2, 1024)
		elif took > WARM_TARGET_MS * 2:
			batch = maxi(batch >> 1, 2)


func _collect_geometry(n: Node, out: Array[GeometryInstance3D]) -> void:
	if n is GeometryInstance3D:
		out.append(n as GeometryInstance3D)
	for c in n.get_children():
		_collect_geometry(c, out)
