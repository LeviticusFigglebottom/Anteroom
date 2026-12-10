extends CanvasLayer
## On-screen controls for phones and tablets. Autoloaded as `Touch`.
##
## It switches itself on for mobile browsers (web_android / web_ios) and for
## any device the moment a finger touches the screen, and off again on a
## touchscreen laptop as soon as a key is pressed, so keyboard-and-mouse play
## is untouched. Everything it does goes through the game's own input actions
## (as InputEventActions, so both polled and event-driven code see them) and
## through the same look call the mouse uses.
##
##   left of the screen   a floating stick: walk (push to the rim to run)
##   right of the screen  drag to look; a quick tap reaches (interact)
##   buttons              jump, crouch, wake, journal, pause, and once you carry
##                        keepsakes: use the held one, and swap between them
##
## In dialogue a tap anywhere advances and the stick picks choices.

const LOOK_GAIN := 0.8          # screen pixels of finger travel -> the mouse-look scale
const TAP_TIME := 0.25          # seconds: a touch shorter than this, that barely moved, is a tap
const TAP_SLOP := 14.0          # pixels
const RUN_AT := 0.92            # stick deflection that also holds sprint

var active := false
var _mobile := false
var _last_touch_ms := -100000
var _ui: Control

var _stick_id := -1
var _stick_origin := Vector2.ZERO
var _stick_pos := Vector2.ZERO
var _dirs := {"move_left": 0.0, "move_right": 0.0, "move_forward": 0.0, "move_back": 0.0}
var _running := false

var _look_id := -1
var _look_t0 := 0.0
var _look_travel := 0.0

## name -> {action, label, hold (bool), id (finger index or -1)}
var _buttons := {
	"jump": {"action": "jump", "label": "jump", "hold": true},
	"crouch": {"action": "crouch", "label": "crouch", "hold": false},
	"keepsake": {"action": "use_keepsake", "label": "keepsake", "hold": false},
	"prev": {"action": "keepsake_prev", "label": "< swap", "hold": false},
	"next": {"action": "keepsake_next", "label": "swap >", "hold": false},
	"wake": {"action": "wake", "label": "wake", "hold": true},
	"journal": {"action": "journal", "label": "journal", "hold": false},
	"pause": {"action": "pause", "label": "pause", "hold": false},
}


func _ready() -> void:
	layer = 50
	process_mode = Node.PROCESS_MODE_ALWAYS
	for b in _buttons.values():
		b["id"] = -1
	_ui = Control.new()
	_ui.name = "TouchUI"
	_ui.set_anchors_preset(Control.PRESET_FULL_RECT)
	_ui.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_ui.draw.connect(_draw_ui)
	add_child(_ui)
	_mobile = OS.has_feature("web_android") or OS.has_feature("web_ios") \
		or OS.has_feature("android") or OS.has_feature("ios")
	_set_active(_mobile)


func _set_active(on: bool) -> void:
	if active == on:
		return
	active = on
	visible = on
	if not on:
		_release_all()
	_ui.queue_redraw()


## What the overlay may do right now.
##   "play"     everything
##   "dialogue" stick (choices) and tap-to-advance
##   "journal"  only the journal and pause buttons
##   ""         nothing: menus and the title screen take taps themselves
func _mode() -> String:
	var hud = World.hud
	if hud == null or hud.title_open or hud.paused or hud.settings_open:
		return ""
	if hud.journal_open:
		return "journal"
	if hud.dialogue_active:
		return "dialogue"
	return "play"


func _process(_delta: float) -> void:
	if not active:
		return
	# the keyboard hints at the top of the screen mean nothing on a phone
	var hud = World.hud
	if hud and hud.help_label and hud.help_label.visible:
		hud.help_label.visible = false
	if _mode() == "" and (_stick_id >= 0 or _look_id >= 0 or _any_held()):
		_release_all()
	_ui.queue_redraw()


## True while a finger is (or just was) on the screen. Browsers also report
## touches as ordinary mouse/pointer motion; the HUD asks this so those
## copies never turn the camera a second time.
func owns_pointer() -> bool:
	return active and (_stick_id >= 0 or _look_id >= 0 or Time.get_ticks_msec() - _last_touch_ms < 700)


func _input(event: InputEvent) -> void:
	if event is InputEventScreenTouch or event is InputEventScreenDrag:
		_last_touch_ms = Time.get_ticks_msec()
		if not active:
			_set_active(true)
	elif event is InputEventMouseMotion and active and not _mobile and not owns_pointer() \
			and event.device != InputEvent.DEVICE_ID_EMULATION and (event as InputEventMouseMotion).relative.length() > 2.0:
		# a real mouse on a touchscreen laptop: back to keyboard-and-mouse
		_set_active(false)
		return
	elif event is InputEventKey and event.pressed and active and not _mobile:
		# a touchscreen laptop whose owner went back to the keyboard
		_set_active(false)
		return
	if not active:
		return
	var mode := _mode()
	if mode == "":
		return
	if event is InputEventScreenTouch:
		var t := event as InputEventScreenTouch
		if t.pressed:
			if _touch_down(t.index, t.position, mode):
				get_viewport().set_input_as_handled()
		else:
			if _touch_up(t.index, mode):
				get_viewport().set_input_as_handled()
	elif event is InputEventScreenDrag:
		var d := event as InputEventScreenDrag
		if d.index == _stick_id:
			_stick_pos = d.position
			_update_stick()
			get_viewport().set_input_as_handled()
		elif d.index == _look_id:
			_look_travel += d.relative.length()
			if mode == "play" and Game.player:
				Game.player.on_mouse_motion(d.screen_relative * LOOK_GAIN)
			get_viewport().set_input_as_handled()


func _touch_down(index: int, pos: Vector2, mode: String) -> bool:
	for key in _visible_buttons(mode):
		var b: Dictionary = _buttons[key]
		var r := _button_rect(key)
		if pos.distance_to(r.position) <= r.size.x * 1.15:
			b["id"] = index
			_send(b["action"], true)
			if not b["hold"]:
				_release_later(b["action"])
			return true
	if mode == "journal":
		return false
	var size := _ui.size
	if pos.x < size.x * 0.45 and _stick_id < 0:
		_stick_id = index
		_stick_origin = pos
		_stick_pos = pos
		return true
	if _look_id < 0:
		_look_id = index
		_look_t0 = Time.get_ticks_msec() / 1000.0
		_look_travel = 0.0
		return true
	return false


func _touch_up(index: int, mode: String) -> bool:
	for b in _buttons.values():
		if b["id"] == index:
			b["id"] = -1
			if b["hold"]:
				_send(b["action"], false)
			return true
	if index == _stick_id:
		_stick_id = -1
		_stick_pos = _stick_origin
		_update_stick()
		return true
	if index == _look_id:
		_look_id = -1
		var quick := Time.get_ticks_msec() / 1000.0 - _look_t0 < TAP_TIME
		if quick and _look_travel < TAP_SLOP:
			var action := "dialogue_advance" if mode == "dialogue" else "interact"
			_send(action, true)
			_release_later(action)
		return true
	return false


func _update_stick() -> void:
	var radius := _stick_radius()
	var v := (_stick_pos - _stick_origin) / radius
	if v.length() > 1.0:
		v = v.normalized()
	if _stick_id < 0:
		v = Vector2.ZERO
	var want := {
		"move_left": maxf(0.0, -v.x), "move_right": maxf(0.0, v.x),
		"move_forward": maxf(0.0, -v.y), "move_back": maxf(0.0, v.y),
	}
	for action in want:
		var s: float = want[action]
		if s < 0.15:
			s = 0.0
		if absf(s - float(_dirs[action])) > 0.02 or (s == 0.0) != (float(_dirs[action]) == 0.0):
			_dirs[action] = s
			_send(action, s > 0.0, s)
	var run := v.length() >= RUN_AT
	if run != _running:
		_running = run
		_send("sprint", run)


func _send(action: String, pressed: bool, strength: float = 1.0) -> void:
	if not InputMap.has_action(action):
		return
	var ev := InputEventAction.new()
	ev.action = action
	ev.pressed = pressed
	ev.strength = strength if pressed else 0.0
	Input.parse_input_event(ev)


## Polled actions need to stay down for a physics tick to register as "just pressed".
func _release_later(action: String) -> void:
	get_tree().create_timer(0.12, true, false, true).timeout.connect(func() -> void: _send(action, false))


func _any_held() -> bool:
	for b in _buttons.values():
		if b["id"] >= 0:
			return true
	return false


func _release_all() -> void:
	for b in _buttons.values():
		if b["id"] >= 0 and b["hold"]:
			_send(b["action"], false)
		b["id"] = -1
	_stick_id = -1
	_look_id = -1
	for action in _dirs:
		if float(_dirs[action]) > 0.0:
			_dirs[action] = 0.0
			_send(action, false)
	if _running:
		_running = false
		_send("sprint", false)


# --- layout & drawing ---------------------------------------------------------

func _unit() -> float:
	return clampf(minf(_ui.size.x, _ui.size.y) * 0.075, 26.0, 64.0)


func _stick_radius() -> float:
	return _unit() * 1.6


func _visible_buttons(mode: String) -> Array:
	match mode:
		"play":
			var keys: Array = _buttons.keys()
			if Game.keepsakes.is_empty():
				keys = keys.filter(func(k: String) -> bool: return k not in ["keepsake", "prev", "next"])
			elif Game.keepsakes.size() < 2:
				keys = keys.filter(func(k: String) -> bool: return k not in ["prev", "next"])
			return keys
		"journal":
			return ["journal", "pause"]
	return []


## Rect whose position is the button's centre and size.x its radius.
func _button_rect(key: String) -> Rect2:
	var u := _unit()
	var s := _ui.size
	var pad := u * 0.6
	var right := s.x - pad - u
	var bottom := s.y - pad - u
	var at := Vector2.ZERO
	var r := u
	match key:
		"jump":
			at = Vector2(right - u * 0.2, bottom - u * 0.2)
			r = u * 1.2
		"crouch":
			at = Vector2(right - u * 2.9, bottom + u * 0.15)
			r = u * 0.85
		"keepsake":
			at = Vector2(right - u * 0.4, bottom - u * 2.7)
			r = u * 0.95
		"prev":
			at = Vector2(right - u * 2.6, bottom - u * 2.3)
			r = u * 0.7
		"next":
			at = Vector2(right - u * 1.9, bottom - u * 4.0)
			r = u * 0.7
		"wake":
			at = Vector2(right - u * 0.2, bottom - u * 5.1)
			r = u * 0.7
		"journal":
			at = Vector2(s.x - pad - u * 2.4, pad + u * 0.6)
			r = u * 0.6
		"pause":
			at = Vector2(s.x - pad - u * 0.6, pad + u * 0.6)
			r = u * 0.6
	return Rect2(at, Vector2(r, r))


func _draw_ui() -> void:
	if not active:
		return
	var mode := _mode()
	if mode == "":
		return
	var font := ThemeDB.fallback_font
	var u := _unit()
	var ink := Color(0.92, 0.9, 0.84, 0.55)
	var fill := Color(0.05, 0.05, 0.07, 0.28)
	var lit := Color(0.92, 0.9, 0.84, 0.22)
	if mode == "play" or mode == "dialogue":
		var r := _stick_radius()
		if _stick_id >= 0:
			_ui.draw_circle(_stick_origin, r, fill)
			_ui.draw_arc(_stick_origin, r, 0.0, TAU, 48, ink, 2.0, true)
			var knob := _stick_origin + ((_stick_pos - _stick_origin).limit_length(r))
			_ui.draw_circle(knob, u * 0.55, Color(ink, 0.45))
		else:
			# a faint hint of where the stick lives
			var home := Vector2(u * 2.6, _ui.size.y - u * 2.6)
			_ui.draw_arc(home, r, 0.0, TAU, 48, Color(ink, 0.25), 2.0, true)
			_ui.draw_circle(home, u * 0.5, Color(ink, 0.12))
	for key in _visible_buttons(mode):
		var b: Dictionary = _buttons[key]
		var rr := _button_rect(key)
		var c := rr.position
		var rad := rr.size.x
		_ui.draw_circle(c, rad, lit if b["id"] >= 0 else fill)
		_ui.draw_arc(c, rad, 0.0, TAU, 40, ink, 2.0, true)
		var fs := int(clampf(rad * 0.42, 11.0, 22.0))
		var label: String = b["label"]
		var w := font.get_string_size(label, HORIZONTAL_ALIGNMENT_CENTER, -1, fs).x
		_ui.draw_string(font, c + Vector2(-w * 0.5, fs * 0.35), label, HORIZONTAL_ALIGNMENT_CENTER, -1, fs, Color(ink, 0.9))
