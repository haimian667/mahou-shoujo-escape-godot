extends Node
var server = TCPServer.new()
var peers = {}
var states = {}
var actors = {}
var movement = preload("res://multiplayer/network/remote_motion.gd").new(60)
var cooldown = {}
var stage
var body
var host = false
const LEVELS = ["大宅", "魔法学院", "学校", "别墅", "典雅城堡"]
var level_pick
var join_editor
# Local to this client. The party status, seed and room rules never carry it.
var my_rope = false
var dungeon = false
var expedition
var shadow
var cards


func card_table():
	return is_instance_valid(cards) and cards.occupied()


func at_table(id):
	return is_instance_valid(cards) and cards.seated(id)


func cards_open():
	return is_instance_valid(cards) and cards.opened


func in_shadow():
	return not dungeon and is_instance_valid(shadow) and shadow.active


func in_after_room():
	return in_shadow() and shadow.data.get("after_room", false) and shadow.data.get("phase", "") == "end"


func in_live_room():
	return (
		in_shadow()
		and shadow.data.phase == "play"
		and shadow.data.has("panel_turn")
		and not shadow.data.has("arena")
	)


func in_match_panel():
	return in_after_room() or in_live_room()


func protected_point(slot):
	return in_match_panel() and shadow.data.has("panel_turn") and shadow.crawl.fixed_slot(slot)


func protected_action(kind, value):
	return in_match_panel() and shadow.data.has("panel_turn") and shadow.crawl.fixed_action(kind, value)


var coop_started = false
var coop_difficulty = 20
var coop_hardcore = false
var return_data = []
var returning = false
var saved_policy = false
var saved_event = 0
var me = 0
var waiting = false
var loading = false
var timer = 0
var sent = 0
var last_move_input = false
var menu
var entry
var device_entry
var device = preload("res://multiplayer/device/device_menu.gd").new()
var layer
var panel
var addr
var port
var status
var notice
var toggle
var slotpick
var itempick
var targetbutton
var touch_btn
var selfbutton
var gear = preload("res://multiplayer/room/wardrobe.gd").new()
var slots = []
var items = []
var blocked = []
var font = preload("res://factory/art/fonts/body.otf")
var info = ""
var until = 0
var walls = []
var tags = {}
var flashes = {}
var orig
var saved = ""
# Shared source for desktop and touch controls.
var touch_ui = OS.has_feature("mobile")
var mobile
var send_btn
var done_btn


# Apply the former softest preset once, before the title sounds.
func _install_audio():
	var bus = AudioServer.get_bus_index(&"Master")
	if bus < 0:
		return
	var shelf = AudioEffectHighShelfFilter.new()
	shelf.cutoff_hz = 2200.
	shelf.resonance = .5
	shelf.gain = db_to_linear(-3.8)
	var comp = AudioEffectCompressor.new()
	comp.threshold = -12.5
	comp.ratio = 1.4
	comp.attack_us = 3500.
	comp.release_ms = 110.
	comp.gain = 0.
	var limiter = AudioEffectHardLimiter.new()
	limiter.pre_gain_db = 0.
	limiter.ceiling_db = -3.
	limiter.release = .1
	for effect in [shelf, comp, limiter]:
		AudioServer.add_bus_effect(bus, effect)


# fix2 changed the profile namespace and the in-progress save schema.
# Only copy the compatible permanent data. Never replace a new profile.
func _carry_profile():
	var progress = preload("res://player/escape_progress.gd")
	var prefix = progress.PROFILE_PREFIX
	if FileAccess.file_exists(prefix + "escape_progress.cfg") or FileAccess.file_exists(prefix + "talents.cfg"):
		return
	for name_ in ["escape_progress.cfg", "talents.cfg"]:
		var source = "user://" + name_
		if not FileAccess.file_exists(source):
			continue
		var cfg = ConfigFile.new()
		if cfg.load(source) != OK:
			continue
		if name_ == "escape_progress.cfg":
			var amount = cfg.get_value("escape", "credit", -1)
			if not amount is int or amount < 0 or amount > progress.LIMIT:
				continue
			for field in ["awards", "tapes", "tape_awards"]:
				if not cfg.get_value("escape", field, {}) is Dictionary:
					return
		elif not cfg.has_section("build"):
			continue
		if (
			DirAccess.copy_absolute(
				ProjectSettings.globalize_path(source), ProjectSettings.globalize_path(prefix + name_)
			)
			!= OK
		):
			push_warning("无法导入旧角色配置 " + name_)


var bolt_guard = preload("res://multiplayer/room/bolt_guard.gd").new()


func _bolt_focus(what):
	if (
		(
			what
			in [
				NOTIFICATION_APPLICATION_FOCUS_OUT,
				NOTIFICATION_APPLICATION_PAUSED,
				NOTIFICATION_WM_WINDOW_FOCUS_OUT
			]
		)
		and me
		and not loading
		and is_instance_valid(stage)
	):
		bolt_guard.cancel(stage.player)
		ChatGuard.clear_movement(self)


func _notification(what):
	_bolt_focus(what)
	if what == NOTIFICATION_WM_GO_BACK_REQUEST and is_instance_valid(device) and device.opened:
		device.close_view()
		return
	if what == NOTIFICATION_WM_GO_BACK_REQUEST and not loading and touch_ui:
		_mobile_back()


func _ready():
	if touch_ui:
		get_tree().quit_on_go_back = false
	_carry_profile()
	_install_audio()
	process_mode = Node.PROCESS_MODE_ALWAYS
	add_child(device)
	device.setup(self)
	get_tree().scene_changed.connect(changed)
	initial.call_deferred()


func initial():
	await get_tree().process_frame
	if not menu and not me:
		changed()


func changed():
	var sc = get_tree().current_scene
	if not sc:
		return
	if sc == stage and loading:
		loading = false
		setup()
		return
	close_net()
	if sc.name == "TitleScreen":
		menu = sc
		entry = Button.new()
		entry.name = "OnlineRoom"
		entry.text = "联机房间"
		sc.get_node("Menu").add_child(entry)
		sc._style_button(entry, false)
		entry.pressed.connect(show_room)
		device_entry = Button.new()
		device_entry.name = "DevicePair"
		device_entry.text = "郊狼"
		sc.get_node("Menu").add_child(device_entry)
		sc._style_button(device_entry, false)
		device_entry.pressed.connect(device.open_view)
		layout()
		if saved:
			show_room("host" if saved.begins_with("电脑配对码") else "join")


func layout():
	var c = menu.get_node("Menu/Catalog")
	var end = menu.get_node("Menu/Help")
	entry.size = Vector2(end.position.x + end.size.x - c.position.x, c.size.y)
	entry.position = c.position + Vector2(0, c.size.y + 26)
	var audio = menu.get_node("Menu/Audio")
	device_entry.size = Vector2(audio.size.x, c.size.y)
	device_entry.position = Vector2(audio.position.x, entry.position.y)


func close_net():
	mobile = null
	send_btn = null
	done_btn = null
	relay.stop()
	join_editor = null
	return_data = []
	returning = false
	saved_policy = false
	saved_event = 0
	expedition = null
	dungeon = false
	coop_started = false
	coop_difficulty = 20
	coop_hardcore = false
	clean_v5()
	typing = false
	history.clear()
	suspended.clear()
	chat_until = 0
	reset_room()
	server.stop()
	for p in peers.values():
		p.stream_peer.disconnect_from_host()
	if is_instance_valid(layer):
		layer.queue_free()
	layer = null
	peers.clear()
	states.clear()
	cooldown.clear()
	actors.clear()
	tags.clear()
	flashes.clear()
	awaiting_gear.clear()
	slots.clear()
	items.clear()
	blocked.clear()
	walls = []
	me = 0
	stage = null
	body = null
	host = false
	loading = false
	waiting = false
	menu = null
	info = ""


func widget(parent, node, x, y, w, h, caption = "", sz = 19, tint = ""):
	parent.add_child(node)
	if tint:
		node.add_theme_color_override("font_color", Color(tint))
	node.position = Vector2(x, y)
	node.size = Vector2(w, h)
	node.add_theme_font_override("font", font)
	node.add_theme_font_size_override("font_size", sz)
	if node is Label:
		node.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		node.mouse_filter = Control.MOUSE_FILTER_IGNORE
		node.add_theme_constant_override("outline_size", 5)
	if node is BaseButton:
		node.focus_mode = Control.FOCUS_NONE
	if not node is OptionButton:
		node.text = caption
	return node


func button(p, x, y, w, h, s, cb):
	var a = widget(p, Button.new(), x, y, w, h, s)
	a.pressed.connect(cb)
	return a


func make_panel(w, h):
	layer = CanvasLayer.new()
	layer.layer = 110
	add_child(layer)
	panel = Panel.new()
	layer.add_child(panel)
	panel.size = Vector2(w, h)
	var style = StyleBoxFlat.new()
	style.bg_color = Color("141b2afa")
	style.border_color = Color("cfa476")
	style.set_border_width_all(2)
	style.set_corner_radius_all(8)
	panel.add_theme_stylebox_override("panel", style)


func cancel():
	relay.stop()
	join_editor = null
	if waiting:
		if peers.has(1):
			peers[1].stream_peer.disconnect_from_host()
		peers.clear()
		waiting = false
	cache_form()
	net.reset()
	if is_instance_valid(menu):
		menu.process_mode = old_menu_mode
	layer.hide()
	layer.queue_free()
	layer = null
	form = ""


func stream(sock):
	var s = PacketPeerStream.new()
	s.stream_peer = sock
	return s


func connect_room(create, bind_address: String = "*"):
	if relay.active or (create and is_instance_valid(relay_page) and relay_page.visible):
		return
	if waiting or loading or (is_instance_valid(join_editor) and join_editor.opened):
		return
	if form != ("host" if create else "join"):
		return
	var bridge = create and relay_switch.button_pressed
	var ip = "" if create else preload("res://multiplayer/network/room_relay.gd").normalize(addr.text)
	if not create and ip.count(":") == 1:
		port.text = ip.get_slice(":", 1).strip_edges()
		ip = ip.get_slice(":", 0).strip_edges()
		addr.text = ip
	port.text = port.text.strip_edges()
	var n = port.text.to_int()
	if not bridge and (not port.text.is_valid_int() or n < 1 or n > 65535):
		status.text = "端口范围为 1 到 65535"
		return
	cache_form()
	net.prepare(
		create,
		nickname_cache,
		pick_color,
		pass_field.text,
		ip + ":" + str(n),
		host_options.duplicate() + [randi()] if create else [8, true, 0, 0, 0]
	)
	host = create
	if create:
		var problem = net.name_error(1, net.nickname(1))
		if problem:
			status.text = problem
			return
	if bridge:
		relay_last = relay_addr.text.strip_edges()
		relay.begin(self, relay_last, relay_code.text)
		relay_more.disabled = relay.active
		if not relay.active:
			host = false
		return
	if host:
		if server.listen(n, bind_address) != OK:
			status.text = "端口占用，请更换端口"
			return
		enter(1)
	else:
		var sock = StreamPeerTCP.new()
		if ip == "" or sock.connect_to_host(ip, n) != OK:
			status.text = "地址无效"
			return
		peers[1] = stream(sock)
		waiting = true
		timer = Time.get_ticks_msec()
		status.text = "正在连接房主…"


func enter(id):
	if touch_ui:
		DisplayServer.virtual_keyboard_hide()
	join_editor = null
	me = id
	form = ""
	waiting = false
	loading = true
	menu = null
	layer.queue_free()
	layer = null
	dungeon = coop_started
	if dungeon:
		return_data = net.reconnect
		net.reconnect = []
		launch_factory()
		return
	launch_house()


func _unload_map():
	# Keep the listening socket, live connections and room identity between scenes.
	loading = true
	get_tree().paused = false
	clean_v5(false)
	typing = false
	suspended.clear()
	chat_until = 0
	reset_room()
	if is_instance_valid(layer):
		layer.hide()
		layer.queue_free()
	layer = null
	expedition = null
	states.clear()
	cooldown.clear()
	actors.clear()
	tags.clear()
	flashes.clear()
	awaiting_gear.clear()
	slots.clear()
	items.clear()
	blocked.clear()
	walls = []
	body = null
	orig = null
	info = ""


func start_run(seed_value, level):
	if loading or dungeon or not me:
		return
	if typing:
		close_chat()
	chat_held.clear()
	close_extensions()
	states[me] = snapshot()
	return_data = [states[me].duplicate(true), current_extra()]
	saved_policy = steward.gag_mode
	saved_event = activities.event_choice
	if host:
		net.store_lounge()
	net.rules[4] = seed_value
	coop_difficulty = level
	coop_started = true
	_unload_map()
	dungeon = true
	launch_factory()


func return_home():
	if loading or not dungeon or not me:
		return
	_unload_map()
	dungeon = false
	coop_started = false
	returning = true
	net.reconnect = return_data
	return_data = []
	launch_house()


func launch_house():
	stage = load("res://factory/factory.tscn").instantiate()
	for unit in stage.get_node("Patrols").get_children():
		var beam = unit.get("_beam")
		if is_instance_valid(beam) and beam.get_parent() == null:
			beam.free()
		unit.free()
	stage.get_node("PatrolEncounter").process_mode = Node.PROCESS_MODE_DISABLED
	stage.get_node("Floor").set_script(load("res://multiplayer/room/lounge.gd"))
	stage.get_node("Player").set_script(load("res://multiplayer/room/actor.gd"))
	stage.get_node("Player/Marker").set_script(FieldPixels)
	stage.get_node("Player/BodyParts").set_script(load("res://multiplayer/room/rules.gd"))
	get_tree().change_scene_to_node(stage)


func launch_factory():
	loading = true
	typing = false
	states.clear()
	actors.clear()
	tags.clear()
	identity_marks.clear()
	stage = load(ProjectSettings.get_setting_with_override("application/run/play_scene")).instantiate()
	stage.set_script(load("res://multiplayer/expedition/expedition_stage.gd"))
	stage.coop_seed = net.rules[4]
	stage.coop_alert = coop_difficulty
	stage.coop_hardcore = coop_hardcore
	stage.get_node("Player").set_script(load("res://multiplayer/expedition/expedition_player.gd"))
	stage.get_node("Player/Marker").set_script(FieldPixels)
	stage.get_node("PatrolEncounter").set_script(load("res://multiplayer/expedition/expedition_shift.gd"))
	var run_key = "" if host else (net.identity + "/" + str(stage.coop_seed)).sha256_text()
	stage.coop_rope = load("res://multiplayer/expedition/dungeon_loadout.gd").prepare(
		stage.get_node("Player"), run_key, my_rope
	)
	get_tree().paused = false
	get_tree().change_scene_to_node(stage)


func house():
	# The factory's unexplored-room overlay is not needed in the social map.
	# The independent blindfold effect stays intact. Expeditions use a fresh scene.
	var fog = stage.get_node("RoomSight")
	fog.hide()
	fog.set_process(false)
	var floorplan = stage.get_node("Floor")
	floorplan.furnish(net.rules[3])
	walls.append_array(floorplan.walls)
	var bounds = floorplan.art_bounds.grow(44.)
	stage.camera.limit_left = floori(bounds.position.x)
	stage.camera.limit_top = floori(bounds.position.y)
	stage.camera.limit_right = ceili(bounds.end.x)
	stage.camera.limit_bottom = ceili(bounds.end.y)
	for group in ["Doors", "Equipment", "ManaSprings", "GroundItems"]:
		var root = stage.get_node_or_null(group)
		if not root:
			continue
		root.process_mode = Node.PROCESS_MODE_DISABLED
		if root is CanvasItem:
			root.hide()
		for obj in root.get_children():
			if obj is CanvasItem:
				obj.hide()
			if obj is Node2D:
				obj.position = Vector2(-2200, -2100 - obj.get_index() * 80)
		for obj in root.find_children("*", "CollisionObject2D", true, false):
			obj.collision_mask = 0
			obj.collision_layer = 0
	stage.player.position = floorplan.spawn_at(me)
	stage.camera.reset_smoothing()


# The native fix2 pause menu now has a separate abandon confirmation.
# Leaving online always goes through the existing room / party prompt.
func _route_pause():
	var pause_ui = stage.get_node("Overlay/Location/PauseMenu")
	pause_ui.save_button.hide()
	pause_ui.load_button.hide()
	var leave_button = pause_ui.abandon
	leave_button.pressed.disconnect(pause_ui._ask_abandon)
	leave_button.text = ("提前回房" if host else "退出副本") if dungeon else "退出房间"
	leave_button.pressed.connect(_pause_exit.bind(pause_ui))


func _pause_exit(pause_ui):
	pause_ui._resume()
	if dungeon:
		expedition._ask_exit()
	else:
		ask_exit()


func setup():
	_route_pause()
	if dungeon:
		body = stage.player.body
		orig = stage.get_node("Overlay/Location/BodyInspector")
		gear.setup(self)
		viewer = preload("res://multiplayer/room/viewer.gd").new()
		stage.add_child(viewer)
		viewer.setup(self)
		expedition = load("res://multiplayer/expedition/expedition.gd").new()
		stage.add_child(expedition)
		expedition.setup(self)
		return
	house()
	body = stage.player.body
	orig = stage.get_node("Overlay/Location/BodyInspector")
	stage.player.pleasure.climax.connect(local_event)
	for x in stage.find_children("*", "Button", true, false):
		if (
			x.tooltip_text.begins_with("高级开锁术")
			or x.tooltip_text.begins_with("开锁术")
			or x.tooltip_text.begins_with("怪力术")
		):
			blocked.append(x)
		if (
			x != orig.untie
			and x.text in ["滑脱", "解开", "上锁", "装备调试", "存档", "读档", "魔法加成", "换成普通皮带", "换成高级皮带", "强化皮带（蓝色）"]
		):
			blocked.append(x)
	for x in [orig.slip, orig.add_lock, orig.unlock_spell] + orig.tool_buttons.values():
		if is_instance_valid(x) and x is BaseButton:
			blocked.append(x)
	for spell in stage.player.build.loadout.duplicate():
		if (
			spell
			and (
				spell.resource_path.get_file()
				in [
					"muscle_spell.tres",
					"blade_spell.tres",
					"remote_spell.tres",
					"unlock_spell.tres",
					"teleport_spell.tres"
				]
			)
		):
			stage.player.build.loadout.erase(spell)
	make_panel(446, 588)
	toggle = button(layer, 260, 68, 90, 36, "互动" if touch_ui else "F 互动", show_actions)
	notice = widget(layer, Label.new(), 487, 65, 515, 42, "", 18)
	notice.add_theme_color_override("font_color", Color("ffda96"))
	heading = widget(panel, Label.new(), 20, 12, 350, 36, "拘束道具", 23)
	heading.clip_text = true
	heading.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	button(panel, 380, 12, 45, 36, "×", panel.hide)
	slotpick = widget(panel, OptionButton.new(), 20, 106, 406, 40)
	itempick = widget(panel, OptionButton.new(), 20, 156, 406, 40)
	categories()
	direct_btn = button(panel, 172, 211, 254, 46, "直接解开", direct_release)
	direct_btn.hide()
	selfbutton = button(panel, 20, 211, 140, 46, "自缚", request.bind(true))
	targetbutton = button(panel, 20, 211, 260, 46, "靠近其他玩家", request.bind(false))
	touch_btn = button(panel, 290, 211, 136, 46, "逗弄", invite_touch)
	paint_button(touch_btn, false)
	touch_btn.tooltip_text = "对方双手受限时直接互动，双手自由时发送邀请"
	touch_btn.hide()
	status = widget(panel, Label.new(), 20, 344, 406, 48, "", 16)
	status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	outfit_ui()
	panel.hide()
	states[me] = snapshot()
	extra_ui()
	init_chat()
	tension_ui()
	message("左侧拖动行走  ·  长按互动开轮盘  ·  点人物看状态" if touch_ui else "长按 F 快捷互动  ·  点人物查看  ·  Y 家具  ·  T 聊天")
	setup_v5()


func action_heading():
	heading.text = "自缚  /  " + nickname(me) if own_mode else "玩家互动  /  " + nickname(picked)
	heading.add_theme_font_size_override("font_size", 19 if heading.text.length() > 16 else 23)
	heading.tooltip_text = heading.text


func show_actions(own = false, selected_id = 0):
	if in_shadow() and (not in_match_panel() or own or not shadow.post.room_pair(shadow, me, selected_id)):
		return
	if is_instance_valid(atlas) and atlas.opened:
		atlas.close_view()
	if (
		native_trial()
		or typing
		or (extension_open() and not in_match_panel())
		or down_now(me)
		or leaving.visible
		or progress.visible
	):
		return
	wheel.hide()
	if panel.visible and own_mode == own:
		panel.hide()
		return
	panel.hide()
	own_mode = own
	picked = me if own else (selected_id if selected_id else closest())
	if not picked:
		message("请靠近其他玩家后点「互动」。" if touch_ui else "请靠近其他玩家再按 F。自缚请按 F6。")
		return
	action_heading()
	selfbutton.visible = own
	targetbutton.visible = not own
	for btn in [selfbutton, targetbutton]:
		btn.position.x = 20
		btn.size.x = 140 if own else 260
	touch_btn.visible = not own
	panel.show()
	var preferred = gear.canonical(body, orig.selected) if own else &""
	var worn = first_worn(picked)
	if not own and in_match_panel() and states.has(picked):
		preferred = &"ankle"
		worn = []
		for row in states[picked][4]:
			if not protected_point(slots[row[0]]):
				worn = row
				break
	if worn and (not own or preferred not in slots or not gear.item_at(body, preferred)):
		preferred = slots[worn[0]]
	if own and not can_direct(preferred):
		var first = next_direct()
		if first != &"":
			preferred = first
	if preferred in slots:
		choose_category(gear.regions[preferred], preferred)
	else:
		choose_category(0)
	update_hud(Time.get_ticks_msec())


func _input(e):
	if device.opened:
		return
	if dungeon or loading or in_shadow():
		return
	if is_instance_valid(join_editor) and join_editor.opened:
		return
	if typing or editing_name() or cards_open():
		return
	if e is InputEventKey and e.pressed and not e.echo and is_instance_valid(layer):
		if me and e.keycode == KEY_F6 and not get_tree().paused and not orig.trying:
			show_actions(e.keycode == KEY_F6)
			get_viewport().set_input_as_handled()
		elif e.keycode == KEY_ESCAPE and panel.visible:
			if me:
				panel.hide()
			else:
				back_room()
			get_viewport().set_input_as_handled()


func message(s):
	info = s
	until = Time.get_ticks_msec() + 3200


func snapshot():
	var p = stage.player
	var worn = []
	var wear = {}
	gear.snapshot(body, worn, wear)
	if p.shadow_crawling and not p.after_controls and body.upper_rope and wear.has(slots.find(&"upper_rope")):
		wear[slots.find(&"upper_rope")] = [9999., 9999.]
	return [
		p.position.x,
		p.position.y,
		p.marker.rotation,
		int(body.hands_bound or body.is_worn(&"wrist")),
		worn,
		int(p.posture),
		float(p.stamina),
		float(p.stamina_limit),
		was_down,
		activity(),
		wear
	]


func position_of(id):
	return Vector2(states[id][0], states[id][1])


func near(a, b, limit = 66.):
	if not states.has(a) or not states.has(b):
		return false
	if a == b:
		return true
	var v = position_of(a)
	var w = position_of(b)
	if v.distance_to(w) > limit:
		return false
	if dungeon:
		var ray = PhysicsRayQueryParameters2D.create(v, w)
		ray.exclude = [stage.player.get_rid()]
		return stage.get_world_2d().direct_space_state.intersect_ray(ray).is_empty()
	for r in walls:
		if (
			AABB(Vector3(r.position.x, -1, r.position.y), Vector3(r.size.x, 2, r.size.y)).intersects_segment(
				Vector3(v.x, 0, v.y), Vector3(w.x, 0, w.y)
			)
			!= null
		):
			return false
	return true


func closest():
	var target = 0
	var dist = 67.
	for id in states:
		if id != me and near(me, id):
			var d = position_of(me).distance_to(position_of(id))
			if d < dist:
				target = id
				dist = d
	return target


func invite_touch():
	if not panel.visible or own_mode or not is_instance_valid(comforts) or not comforts.may_touch(me, picked):
		return
	comforts.ask_touch(picked)
	panel.hide()


func request(own):
	var id = me if own else picked
	if down_now(me) or not near(me, id):
		return
	if not id or body.hands_bound or body.is_worn(&"wrist"):
		return
	if not own and protected_point(current_slot()):
		return
	if not own and not selected_wear().is_empty():
		for equipped in states[id][4]:
			if equipped[0] == slots.find(current_slot()):
				if in_match_panel() and itempick.selected >= 0 and itempick.selected < items.size():
					var next = [equipped[0]] + items[itempick.selected]
					if next != equipped and gear.valid(next, true):
						submit_action(id, "swap", [equipped.duplicate(), next])
						return
				submit_action(id, "release", equipped.duplicate())
				return
		return
	if itempick.selected < 0 or itempick.selected >= items.size():
		return
	var row = [slots.find(current_slot())] + items[itempick.selected]
	submit_action(id, "equip", row)


func first_worn(id):
	if not states.has(id) or states[id][4].is_empty():
		return []
	for row in states[id][4]:
		if slots[row[0]] in [&"wrist", &"armbinder"]:
			return row
	return states[id][4][0]


func apply_release(src, row):
	if protected_action("release", row):
		return
	if src == me or not valid_item(row) or row not in snapshot()[4]:
		return
	var slot = slots[row[0]]
	if not body.release_by_ally(gear.real(body, slot)):
		return
	states[me] = snapshot()
	sent = -1000
	message(nickname(src) + " 帮你解开了" + label_for_row(row))


func valid_swap(data):
	return (
		data is Array
		and data.size() == 2
		and valid_item(data[0])
		and gear.valid(data[1], true)
		and data[0][0] == data[1][0]
		and data[0] != data[1]
	)


func replace_item(src, data):
	if (
		not in_match_panel()
		or not valid_swap(data)
		or protected_action("swap", data)
		or data[0] not in snapshot()[4]
	):
		return
	var backup = body._worn.duplicate()
	var active = body.active_gear.duplicate()
	var timed = body._timed_gear.duplicate()
	var family = body.primary_family
	var old_slot = gear.real(body, slots[data[0][0]])
	if not body.release_by_ally(old_slot) or not gear.install(body, data[1]):
		body._worn.assign(backup)
		body.active_gear.assign(active)
		body._timed_gear.assign(timed)
		body.primary_family = family
		body._refresh_equipment()
		if host:
			action_note(src, "无法更换，原来的装备已保留")
		else:
			send(1, ["cantfit", src])
	else:
		message(nickname(src) + " 更换了" + slot_title(slots[data[0][0]]))
	body.durability_changed.emit()
	states[me] = snapshot()
	sent = -1000


func judge(src, dst, row):
	if (
		down_now(src)
		or not gear.valid(row, true)
		or not near(src, dst)
		or states[src][3]
		or cooldown.get(src, 0) > Time.get_ticks_msec()
	):
		return
	for w in states[dst][4]:
		if w[0] == row[0]:
			if src == me:
				message("该部位已有拘束")
			else:
				send(src, ["busy"])
			return
	cooldown[src] = Time.get_ticks_msec() + 500
	if is_instance_valid(tether):
		tether.expect_bind(src, dst)
	if dst == me:
		apply_item(src, row)
	else:
		send(dst, ["equip", src, row])


func apply_item(src, row, admin = false):
	if not gear.valid(row, true) or protected_action("equip", row):
		return
	if not admin and src == me and (body.hands_bound or body.is_worn(&"wrist")):
		return
	if not install_fresh(row):
		message(gear.last_error)
		if src != me and not admin:
			if host:
				action_note(src, gear.last_error)
			else:
				send(1, ["cantfit", src])
		return
	if row[1] in [5, 9, 21, 22, 23]:
		play_cuff()
	body.durability_changed.emit()
	if body.hands_bound:
		panel.hide()
	message(
		("自缚" if src == me else nickname(src) + " 为你添加") + " · " + gear.title(gear.item_at(body, slots[row[0]]))
	)
	states[me] = snapshot()
	if not admin and is_instance_valid(tether):
		tether.bound_by(src)
	sent = -1000


func install_fresh(row):
	if not gear.install(body, row):
		return false
	var added = gear.item_at(body, slots[row[0]])
	if added and not added.is_accessory and added.kind != body.Binding.Kind.GARTER:
		_drain_on_bind()
	return true


func _drain_on_bind():
	# Only new lobby equipment spends mana. Rejoining and restoring an outfit
	# after a round must keep the saved mana, as must tightening and removal.
	if dungeon or in_shadow():
		return
	var player = stage.player
	if player.mana <= 0. and player.mana_stored <= 0.:
		return
	player.mana = 0.
	if player.mana_stored > 0.:
		player.mana_stored = 0.
		player.mana_storage_changed.emit()
	send_extra(Time.get_ticks_msec(), true)


func local_event(_scale):
	if host:
		broadcast_event(me)
	else:
		send(1, ["event"])


func broadcast_event(id):
	if in_shadow() and shadow.server.concealed == id:
		return
	var nearby = (
		in_shadow() and not shadow.server.contest and shadow.server.phase == "play" and shadow.server.watching(id)
	)
	if id != me and (not nearby or shadow.server.close_to(me, id)):
		flash(id)
	for j in peers:
		if j != id and (not nearby or shadow.server.close_to(j, id)):
			send(j, ["flash", id])


func flash(id):
	if id != me and states.has(id):
		flashes[id] = Time.get_ticks_msec() + 2400


func send(id, msg):
	# Urgent snapshots (doors, rescues, PvP) also establish the next baseline.
	if in_match_panel() and msg[0] in shadow.post.WRAPPED:
		if in_live_room():
			return net.send(id, ["shadow21", shadow.epoch, "live_panel", [shadow.data.panel_turn, msg]])
		return net.send(id, ["shadow21", shadow.epoch, "after_panel", msg])
	var sent_ok = net.send(id, msg)
	if dungeon and not host and msg[0] == "d14frame" and is_instance_valid(expedition):
		expedition.frame_cache = msg[1] if sent_ok else []
	return sent_ok


func valid_state(s):
	if not s is Array or s.size() != 11 or not s[4] is Array or s[4].size() > slots.size():
		return false
	if (
		not s[8] is bool
		or not s[9] is int
		or s[9] < -1
		or s[9] >= slots.size()
		or not s[10] is Dictionary
		or s[10].size() != s[4].size()
	):
		return false
	for pair in s[10].values():
		if not pair is Array or pair.size() != 2:
			return false
		for val in pair:
			if not val is float or not is_finite(val) or val < 0 or val > 100000:
				return false
	for k in [0, 1, 2, 3, 5, 6, 7]:
		if typeof(s[k]) not in [TYPE_FLOAT, TYPE_INT] or not is_finite(s[k]) or abs(s[k]) > 4096:
			return false
	if int(s[5]) not in [0, 1, 2, 3]:
		return false
	if s[7] <= 0 or s[6] < 0 or s[6] > s[7] + .01:
		return false
	var seen = {}
	for row in s[4]:
		if not valid_item(row) or not s[10].has(row[0]) or seen.has(row[0]):
			return false
		seen[row[0]] = true
	return true


func receive(id, msg, after_panel = false):
	if not msg is Array or msg.is_empty():
		return
	if msg[0] == "lens43":
		if is_instance_valid(viewer) and not loading:
			viewer.lens.receive(id, msg, Time.get_ticks_msec())
		return
	if msg[0] == "cards41":
		if is_instance_valid(cards):
			cards.receive(id, msg)
		return
	if dungeon:
		if is_instance_valid(expedition):
			expedition.receive(id, msg)
		return
	if is_instance_valid(shadow) and shadow.receive(id, msg):
		return
	if is_instance_valid(tether) and tether.receive(id, msg):
		return
	if host and msg.size() == 3 and msg[0] == "party15" and msg[1] == "version":
		if is_instance_valid(expedition):
			expedition.receive(id, msg)
		return
	if in_shadow() and not after_panel and msg[0] not in ["talk", "said", "note", "event", "flash", "closing"]:
		return
	if msg[0] == "party15":
		if is_instance_valid(expedition):
			expedition.receive(id, msg)
		return
	if is_instance_valid(activities) and activities.receive(id, msg):
		return
	if is_instance_valid(steward) and steward.receive(id, msg):
		return
	if is_instance_valid(comforts) and comforts.receive(id, msg):
		return
	if host:
		if msg.size() == 4 and msg[0] == "do":
			begin_channel(id, msg[1], msg[2], msg[3])
		elif msg.size() == 2 and msg[0] == "cantfit" and msg[1] is int and states.has(msg[1]) and near(id, msg[1]):
			action_note(msg[1], "该部位已占用或组合不兼容")
		elif msg[0] == "cancel":
			interrupt(id, "已取消")
		elif msg.size() == 3 and msg[0] == "talk":
			relay_chat(id, msg[1], msg[2] == true)
		elif msg.size() == 3 and msg[0] == "hit":
			resolve_hit(id, msg[1], msg[2])
		elif msg[0] == "event" and states.has(id) and flashes.get(id, 0) < Time.get_ticks_msec():
			broadcast_event(id)
	elif not loading:
		if msg.size() == 4 and msg[0] == "said" and msg[1] is int and msg[2] is String:
			display_chat(msg[1], msg[2], msg[3] == true)
		elif msg.size() == 3 and msg[0] == "bar":
			start_bar(msg[1], msg[2])
		elif msg[0] == "finish":
			progress.hide()
			if msg.size() == 4:
				expect_gear(msg[1], msg[2], msg[3])
		elif msg.size() == 2 and msg[0] == "helped" and msg[1] is int:
			helped(msg[1])
		elif msg.size() == 4 and msg[0] == "wear":
			change_wear(msg[1], msg[2], msg[3])
		elif msg[0] == "closing":
			saved = "房主已关闭房间。"
		elif id == 1 and msg.size() == 3 and msg[0] == "room_admin":
			apply_admin(msg[1], msg[2])
		elif id == 1 and msg.size() == 2 and msg[0] == "preset":
			apply_preset(msg[1])
		elif id == 1 and msg.size() == 2 and msg[0] == "charge" and msg[1] is int and msg[1] in range(1, 81):
			stage.player.mana = maxf(0., stage.player.mana - msg[1])
			message("内力传音 · 消耗 %d 点魔力" % msg[1])
		elif msg.size() == 3 and msg[0] == "impact" and msg[1] is int and msg[2] in [20, 25, 30]:
			take_hit(msg[1], msg[2])
		elif msg.size() == 2 and msg[0] == "note" and msg[1] is String:
			message(msg[1].left(80))
		elif msg.size() == 5 and msg[0] == "fx" and msg[3] in [0, 1, 2] and msg[4] is int:
			show_hit(msg[1], msg[2], msg[3], msg[4])
		elif msg.size() == 3 and msg[0] == "equip" and msg[1] is int:
			apply_item(msg[1], msg[2])
		elif after_panel and msg.size() == 3 and msg[0] == "swap":
			replace_item(msg[1], msg[2])
		elif msg.size() == 3 and msg[0] == "release" and msg[1] is int:
			apply_release(msg[1], msg[2])
		elif msg.size() == 3 and msg[0] == "outfit" and msg[1] is int:
			apply_outfit(msg[1], msg[2])
		elif msg.size() == 2 and msg[0] == "flash" and msg[1] is int:
			flash(msg[1])
		elif msg[0] == "busy":
			message("该部位已有拘束")


func disconnect_id(id):
	if host and in_shadow():
		shadow.server.left(id)
	if is_instance_valid(expedition):
		expedition.left(id)
	if is_instance_valid(activities):
		activities.left(id)
	if is_instance_valid(steward):
		steward.left(id)
	if is_instance_valid(tether):
		tether.left(id)
	if is_instance_valid(comforts):
		comforts.left(id)
	awaiting_gear.erase(id)
	var old_name = nickname(id)
	peers.erase(id)
	if host:
		net.forget(id)
	if host and is_instance_valid(cards):
		cards.left(id)
	channels.erase(id)
	if host:
		for j in channels.keys():
			if channels[j][0] == id:
				interrupt(j, "目标已离开")
	aid_ready.erase(id)
	bubbles.erase(id)
	states.erase(id)
	cooldown.erase(id)
	for map in [anchor, down, next_hit, hit_until, flashes]:
		map.erase(id)
	if host:
		room_note(old_name + " 已退出房间")
	if not host:
		if waiting:
			waiting = false
			status.text = "无法加入，请检查地址、端口或房间人数。"
		else:
			if not saved:
				saved = "房主已离开或连接中断，房间已关闭。"
			get_tree().paused = false
			close_net()
			get_tree().change_scene_to_file("res://factory/title_screen.tscn")


var awaiting_gear = {}


func expect_gear(dst, kind, data):
	if not dst is int or dst == me or not states.has(dst):
		return
	if kind == "outfit":
		if not data is int or data < 0 or data >= outfits.size():
			return
	elif kind not in ["equip", "release"] or not valid_item(data):
		return
	awaiting_gear[dst] = [kind, data, Time.get_ticks_msec() + 4000]


func confirm_gear(id, replica, before, rows, now):
	var action = awaiting_gear[id]
	if now > action[2]:
		awaiting_gear.erase(id)
		return
	if action[0] == "release":
		if action[1] in rows or action[1] not in before:
			return
		message("已帮 " + nickname(id) + " 解开" + label_for_row(action[1]))
		if panel.visible and not own_mode and picked == id and slots[action[1][0]] == current_slot():
			var next = first_worn(id)
			if next:
				choose_category(gear.regions[slots[next[0]]], slots[next[0]])
		awaiting_gear.erase(id)
		return
	var expected = outfits[action[1]] if action[0] == "outfit" else [action[1]]
	var added = []
	for row in rows:
		if row not in before and row in expected:
			added.append(row)
	if added.is_empty():
		return
	awaiting_gear.erase(id)
	var item = gear.item_at(replica.body, slots[added[0][0]])
	if item:
		play_equipped(item)
	else:
		play_tension()
	interaction_voice(false, replica.body.is_worn(&"mouth"))
	var detail = (
		OUTFIT_NAMES[action[1]] + "  %d 处" % added.size()
		if action[0] == "outfit"
		else (gear.title(item) if item else SHORT[slots[added[0][0]]])
	)
	message("已为 " + nickname(id) + " 添加 · " + detail)


# The recipient still has their own native voice. Reproduce only a short
# reply for the initiator, without interrupting their own character's lines.
var response_voice
var tension_sound
var response_rng = RandomNumberGenerator.new()
var last_response = {}


func interaction_voice(touch: bool, muffled: bool):
	if loading or not is_instance_valid(stage):
		return
	var bank = "reaction/impact_muffled" if muffled else "reaction/impact"
	if touch:
		bank = "reaction/gag_tense" if muffled else "qte/high"
	var count = 6 if touch and muffled else 3
	var take = response_rng.randi_range(1, count)
	if take == last_response.get(bank, 0):
		take = take % count + 1
	last_response[bank] = take
	var clip = load("res://factory/audio/albion/%s/%02d.wav" % [bank, take])
	if not clip:
		return
	if not is_instance_valid(response_voice):
		response_voice = AudioStreamPlayer.new()
		response_voice.bus = preload("res://factory/audio_mix.gd").route(&"Voice")
		response_voice.volume_db = -9.
		stage.add_child(response_voice)
	response_voice.stream = clip
	response_voice.play()


func play_tension():
	if not is_instance_valid(tension_sound):
		tension_sound = AudioStreamPlayer.new()
		tension_sound.bus = preload("res://factory/audio_mix.gd").route(&"Effects")
		tension_sound.stream = preload("res://factory/audio/rope-leather-tension.mp3")
		tension_sound.volume_db = 4.
		stage.add_child(tension_sound)
	tension_sound.play()


var cuff_sound


func play_cuff():
	if not is_instance_valid(cuff_sound):
		cuff_sound = AudioStreamPlayer.new()
		cuff_sound.bus = preload("res://factory/audio_mix.gd").route(&"Effects")
		cuff_sound.stream = preload("res://factory/audio/hop/cuff_01.wav")
		stage.add_child(cuff_sound)
	cuff_sound.play()


func play_equipped(item):
	if item.kind in [5, 9, 21, 22, 23]:
		play_cuff()
		return
	play_tension()


func visuals(_dt, now):
	for id in actors.keys():
		if not states.has(id):
			movement.erase(id)
			actors[id].queue_free()
			identity_marks.erase(id)
			actors.erase(id)
			tags.erase(id)
			tagrects.erase(id)
			tag_levels.erase(id)
			tag_geometry.erase(id)
			tag_parts.erase(id)
			bubbles.erase(id)
			bubble_nodes.erase(id)
	for id in states:
		var s = states[id]
		if id != me:
			if not actors.has(id):
				var r = load("res://player/player.tscn").instantiate()
				r.get_node("Marker").set_script(FieldPixels)
				r.process_mode = Node.PROCESS_MODE_DISABLED
				r.collision_layer = 0
				r.collision_mask = 0
				r.get_node("Camera").enabled = false
				stage.add_child(r)
				r.position = position_of(id)
				actors[id] = r
			var actor = actors[id]
			movement.present(id, actor, position_of(id), s[2], now)
			if actor.posture != int(s[5]):
				actor.posture = int(s[5])
				actor.marker.queue_redraw()
			if actor.marker.pixel_mode:
				actor.marker._physics_process(0.)
			var before = actor.get_meta("gear", [])
			if not is_same(before, s[4]) and before != s[4]:
				actor.set_meta("gear", s[4])
				gear.restore(actor.body, s[4])
				gear.apply_wear(actor.body, s[10])
				actor.set_meta("wear", s[10])
				if awaiting_gear.has(id):
					confirm_gear(id, actor, before, s[4], now)
			else:
				var amounts = actor.get_meta("wear", {})
				if not is_same(amounts, s[10]) and amounts != s[10]:
					gear.apply_wear(actor.body, s[10])
					actor.set_meta("wear", s[10])
			if not actor.marker.pixel_mode and now - last_redraw >= 50:
				actor.marker.queue_redraw()
		var owner_actor = stage.player if id == me else actors[id]
		color_mark(id, owner_actor)
		if not tags.has(id):
			tag_geometry.erase(id)
			var tag = Label.new()
			owner_actor.add_child(tag)
			tag.add_theme_font_override("font", font)
			tag.add_theme_font_size_override("font_size", 22)
			tag.add_theme_constant_override("outline_size", 7)
			tag.scale = Vector2.ONE * .185
			tag.add_theme_constant_override("line_spacing", -3)
			tag.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
			tag.mouse_filter = Control.MOUSE_FILTER_IGNORE
			tag.z_index = 80
			tags[id] = tag
	if now - last_redraw >= 50:
		last_redraw = now
		place_tags(now)
		position_bubbles(now)


func _process(dt):
	if relay.active and not loading:
		relay.tick(self, Time.get_ticks_msec())
	if is_instance_valid(menu):
		layout()
		if touch_ui and is_instance_valid(layer) and form != "":
			_mobile_place_form(_mobile_keyboard_top())
	if loading or not (waiting or me):
		return
	var now = Time.get_ticks_msec()
	net.poll(now)
	if loading or not me or not is_instance_valid(stage):
		return
	bolt_guard.poll(self, now)
	if is_instance_valid(viewer):
		viewer.lens.tick(now)
	if dungeon:
		expedition.tick(dt, now)
		return
	for x in blocked:
		if is_instance_valid(x):
			x.disabled = true
			x.hide()
	for it in body._worn.values():
		it.has_lock = false
	var escape = stage.player.escape
	var allow_untie = not in_shadow() and not down_now(me)
	body.track_untie(escape, allow_untie)
	if (
		escape.target != null
		and escape.method != gear.R.Method.STRUGGLE
		and (escape.method != gear.R.Method.UNTIE or not allow_untie)
	):
		escape.cancel()
	if in_shadow():
		shadow.tick(dt, now)
	else:
		combat_tick(dt)
	# Publish starts and stops immediately. During a steady run batch more
	# changes per tick. Keep the faster cadence for projectile combat.
	var moving = stage.player.velocity.length_squared() > .01
	var edge = last_move_input != moving
	last_move_input = moving
	var interval = 60 if (in_shadow() and shadow.data.has("arena")) or channels else 75
	var due = now - sent >= interval or edge
	if due or now - last_gather >= 32:
		last_gather = now
		states[me] = snapshot()
	if host and channels:
		channel_tick(now)
	if due:
		sent = now if edge or now - sent >= 2 * interval else sent + interval
		net.sync()
		send_extra(now)
	visuals(dt, now)
	if is_instance_valid(tether):
		tether.tick(now)
	if in_shadow():
		chat_tick(now)
		shadow.hud(now)
		shadow.ui.meeting.sync()
		return
	update_hud(now)
	chat_tick(now)
	display_efforts()
	ui_tick(now)


var down = {}
var anchor = {}
var next_hit = {}
var was_down = false
var exhausted_now = false
var spent_struggling = false
var leaving
var exitbutton
var own_mode = false
var picked = 0
var heading
var hit_until = {}
var effects = []


func reset_room():
	down.clear()
	anchor.clear()
	next_hit.clear()
	hit_until.clear()
	effects.clear()
	was_down = false
	exhausted_now = false
	spent_struggling = false
	picked = 0
	leaving = null


func on_stamina_empty():
	# The native action clears its target before the next room tick.
	var a = stage.player.escape
	spent_struggling = a.paying_qte_stamina or (a.target != null and a.method == 0)
	exhausted_now = not spent_struggling
	sent = -1000


func extra_ui():
	var p = stage.player
	p.stamina_depleted.connect(on_stamina_empty)
	p.techniques.strike.connect(on_strike)
	p.bolt_fired.connect(on_spell)
	exitbutton = button(layer, 12, 68, 76, 36, "退出", ask_exit)
	toggle.position = Vector2(135, 68)
	toggle.size = Vector2(350, 36)
	notice.position = Vector2(15, 112 if touch_ui else 105)
	notice.size.x = 750
	panel.position = Vector2(12, 145)
	panel.scale = (
		Vector2.ONE * minf(1.19 if touch_ui else .87, (get_viewport().get_visible_rect().size.y - 152.) / 588.)
	)
	leaving = ConfirmationDialog.new()
	leaving.title = "退出房间"
	leaving.dialog_text = "退出将关闭房间，所有玩家都会返回标题。确定退出？" if host else "确定退出房间并返回标题？房主仍在线时，状态会保留 5 分钟。"
	leaving.ok_button_text = "退出房间"
	leaving.cancel_button_text = "取消"
	leaving.process_mode = Node.PROCESS_MODE_ALWAYS
	layer.add_child(leaving)
	leaving.confirmed.connect(exit_room)


func ask_exit():
	if is_instance_valid(quick_menu):
		quick_menu.close_view()
	if is_instance_valid(atlas) and atlas.opened:
		atlas.close_view()
	panel.hide()
	leaving.popup_centered(Vector2i(500, 155))


func exit_room():
	if host:
		for j in peers:
			send(j, ["closing"])
	get_tree().paused = false
	close_net()
	get_tree().change_scene_to_file("res://factory/title_screen.tscn")


func editing_name():
	return is_instance_valid(quick_menu) and quick_menu.renaming


func rename_error(reason):
	if editing_name():
		quick_menu.rename_error(reason)
	else:
		message(reason)


func rename_text(old, display):
	return "「%s」改名为「%s」" % [old, display]


func renamed(id, old, display):
	if id == me and editing_name():
		quick_menu.close_view()
	var text = rename_text(old, display)
	message(text)
	# Keep system notices in the local log without sending a chat message,
	# consuming mana, or attaching a speech bubble to a player.
	if not dungeon and is_instance_valid(chatlog):
		append_history("系统  " + text)
	if is_instance_valid(quick_menu):
		quick_menu.last_status.clear()
		if quick_menu.opened:
			quick_menu.refresh_name()
	if dungeon or in_shadow():
		return
	if is_instance_valid(steward) and steward.opened:
		steward.player_ids.clear()
	if is_instance_valid(comforts):
		if comforts.opened:
			comforts._targets(true)
		if comforts.touch_from == id and is_instance_valid(comforts.touch_name):
			comforts.touch_name.text = display + " 邀请你互动\n逗弄 · 增加快感值"
	if is_instance_valid(activities):
		activities.player_renamed(id, display)
	if is_instance_valid(panel) and panel.visible and not own_mode and picked == id:
		action_heading()
	if is_instance_valid(wheel) and wheel.visible and quick_id == id:
		wheel_title.text = display.left(4) + " · 关闭"


func room_note(s):
	message(s)
	for j in peers:
		send(j, ["note", s])


func down_now(id):
	return down.get(id, false)


func on_strike(move, dir, _reach, _heights, _damage):
	attack(int(move), dir)


func on_spell(dir, _target, _charge, _damage):
	attack(2, dir)


func attack(kind, dir):
	if in_shadow():
		return
	if typing or down_now(me) or not states.has(me):
		return
	if host:
		resolve_hit(me, kind, dir)
	else:
		send(1, ["hit", kind, dir])


func resolve_hit(src, kind, dir):
	var now = Time.get_ticks_msec()
	if at_table(src) or not net.rules[1] or not states.has(src) or down_now(src) or now < next_hit.get(src, 0):
		return
	if not kind is int or kind < 0 or kind > 2 or not dir is Vector2 or not dir.is_finite() or dir.length() < .1:
		return
	if kind == 0 and states[src][3]:
		return
	interrupt(src, "出招打断了互动")
	next_hit[src] = now + roundi([310, 620, 360][kind] * (skills.attack_factor(src, kind) if skills else 1.))
	var target = 0
	var range_limit = [45., 54., 235.][kind]
	var best = INF
	var origin = position_of(src)
	dir = dir.normalized()
	for j in states:
		if j == src or at_table(j) or down_now(j) or not near(src, j, range_limit):
			continue
		var d = position_of(j) - origin
		if d.length() > 8 and d.normalized().dot(dir) < (.60 if kind != 2 else .70):
			continue
		if kind == 2 and abs(dir.cross(d)) > 19:
			continue
		if d.length() < best:
			best = d.length()
			target = j
	if not target:
		return
	if is_instance_valid(activities) and not activities.allow_pair(src, target):
		return
	interrupt(target, "受到攻击，互动中断")
	var dmg = [20, 30, 25][kind]
	if target == me:
		take_hit(src, dmg)
	else:
		send(target, ["impact", src, dmg])
	show_hit(src, target, kind, dmg)
	for j in peers:
		send(j, ["fx", src, target, kind, dmg])


func show_hit(src, dst, kind, dmg):
	if not states.has(dst) or not states.has(src):
		return
	hit_until[dst] = Time.get_ticks_msec() + 240
	var fx = Line2D.new()
	fx.width = 2.5
	fx.z_index = 59
	fx.default_color = Color("93dfff" if kind == 2 else "ffba77")
	var dest = position_of(dst)
	var v = position_of(src)
	fx.add_point(v)
	fx.add_point(dest)
	stage.add_child(fx)
	var tw = fx.create_tween().set_pause_mode(Tween.TWEEN_PAUSE_PROCESS)
	tw.tween_property(fx, "modulate:a", 0., .22)
	tw.tween_callback(fx.queue_free)
	if not down_now(dst) and (src == me or dst == me):
		message("P%d  %s命中 P%d   −%d" % [src, ["近身打", "飞踢", "魔法弹"][kind], dst, dmg])


func take_hit(src, dmg):
	if was_down:
		return
	var p = stage.player
	p.spend_stamina(minf(float(dmg), p.stamina))
	if p.stamina <= .001:
		start_rest()
		message("P%d 击倒了你，体力回满后恢复行动" % src)


func start_rest():
	if was_down:
		return
	var p = stage.player
	was_down = true
	spent_struggling = false
	sent = -1000
	down[me] = true
	anchor[me] = p.position
	panel.hide()
	p._release_controls()
	p.techniques.cancel_input()
	p.escape.cancel()
	p.velocity = Vector2.ZERO
	p.apply_fitted_posture(2, anchor[me])
	p.room_down = true
	if host:
		room_note("P%d 已倒地，体力回满后恢复行动" % me)


func accept_pos(id, s):
	if net.card_due and is_instance_valid(cards):
		cards.received_pose(id, s)
	if (
		in_shadow()
		and host
		and shadow.server.watching(id)
		and shadow.server.phase != "end"
		and net.updated39.has(id)
	):
		# The initial free-room frame must never replace the prone avatar.
		if not shadow.crawl.has_core(s):
			return
		shadow.server.arriving.erase(id)
	if in_shadow() and shadow.data.has("arena"):
		shadow.arena.accept(id, s)
	var prev = down_now(id)
	if prev and s[6] < s[7] - .001:
		s[8] = true
	# The wire format rounds stamina. Only the down flag identifies a knockdown.
	if s[8]:
		if not prev:
			anchor[id] = Vector2(s[0], s[1])
			room_note("P%d 已倒地，体力回满后恢复行动" % id)
		down[id] = true
		if prev and is_instance_valid(tether):
			tether.accept_drag(id, Vector2(s[0], s[1]))
		s[0] = anchor[id].x
		s[1] = anchor[id].y
		s[5] = 2
		s[8] = true
	elif prev:
		down.erase(id)
		anchor.erase(id)
		room_note("P%d 体力已回满，恢复行动" % id)
	states[id] = s


func combat_tick(dt):
	var p = stage.player
	if p.stamina > 0.:
		spent_struggling = false
	if not was_down and (exhausted_now or (p.stamina <= 0. and not spent_struggling)):
		start_rest()
	exhausted_now = false
	if not was_down:
		return
	p.position = anchor[me]
	p.velocity = Vector2.ZERO
	if p.posture != 2:
		p.apply_fitted_posture(2, anchor[me])
	p.recover_stamina(minf(dt, .1))
	if p.stamina >= p.stamina_limit - .001:
		was_down = false
		down.erase(me)
		anchor.erase(me)
		sent = -1000
		p.room_down = false
		p.apply_fitted_posture(0, p.position)
		if host:
			room_note("P%d 体力已回满，恢复行动" % me)
		else:
			message("体力已回满，可以移动")


func update_hud(now):
	var lock = down_now(me)
	hud_allowed = (
		not get_tree().paused
		and not orig.trying
		and not typing
		and (quick_menu.opened or not extension_open())
		and not leaving.visible
		and not home.hooking()
	)
	notice.text = info if now < until else ""
	if get_tree().paused or orig.trying or lock:
		panel.hide()
	if panel.visible:
		var tied = bool(states[me][3])
		var valid = near(me, picked)
		var direct = own_mode and can_direct(current_slot())
		direct_btn.visible = own_mode
		selfbutton.visible = own_mode
		if own_mode:
			direct_slot = current_slot() if direct else &""
			var ready = direct or next_direct() != &""
			direct_btn.disabled = progress.visible or not ready
			direct_btn.text = (
				("直接解开 · " + worn_name(me, current_slot())) if direct else ("查看可直接解开" if ready else "暂无可直接解开")
			)
		selfbutton.disabled = tied or not selected_wear().is_empty() or items.is_empty()
		targetbutton.disabled = tied or not valid
		touch_btn.disabled = (
			own_mode
			or not valid
			or progress.visible
			or not comforts.may_touch(me, picked)
			or now < comforts.touch_next
		)
		touch_btn.text = (
			("逗弄 %d 秒" % ceili((comforts.touch_next - now) * .001))
			if now < comforts.touch_next
			else ("直接逗弄" if comforts.touch_direct(picked) else "逗弄 · 邀请")
		)
		targetbutton.text = (
			("给 P%d 添加拘束" % picked if not down_now(picked) else "拘束倒地玩家 P%d" % picked) if valid else "目标已离开范围"
		)
		status.text = "点「直接解开」取下当前道具。" if direct else ("普通道具请在身体面板中解开或挣扎。" if own_mode else "选择已穿戴的部位即可帮忙解开。")
		var allowed = valid and allow_action(me, picked, "equip", 0)
		var can_fill = allowed and not tied and not progress.visible
		for n in outfit_buttons.size():
			outfit_buttons[n].disabled = not can_fill or not outfit_available(picked, n)
		refresh_tension(tied, valid)
		if own_mode and not direct and not direct_btn.disabled:
			status.text = "点「查看可直接解开」定位到可取下的道具。"
		if not own_mode and valid and not allowed:
			if selected_wear().is_empty():
				targetbutton.disabled = true
			tighten.disabled = true
			if not tied:
				status.text = "房主限制了互动，仍可帮忙解开、放松或搀扶。"
			if activities.racing(me) or activities.racing(picked):
				targetbutton.disabled = true
				loosen.disabled = true
				status.text = "脱困赛期间，暂停参赛者与他人之间的装备操作。"


var chatbox
var chatlog
var chatkey
var history = []
var chat_until = 0
var typing = false

var suspended = []
var guard
var avoid = []
var tagrects = {}
var tag_levels = {}
var tag_geometry = {}
var tag_parts = {}
var tag_order = []
var chat_held = {}
const ChatGuard = preload("res://multiplayer/room/room_input.gd")


func chat_inside(p):
	if in_shadow() and shadow.ui.meeting.inside(p):
		return true
	for n in [chatmode, chatbox, send_btn, done_btn]:
		if is_instance_valid(n) and n.is_visible_in_tree() and n.get_global_rect().has_point(p):
			return true
	return false


func init_chat():
	nearby_chat = false
	guard = ChatGuard.new()
	guard.room = self
	stage.add_child(guard)
	chatkey = button(layer, 492, 68, 106, 36, "聊天" if touch_ui else "T  聊天", open_chat)
	chatlog = widget(layer, Label.new(), 16, 0, 435, 100, "", 16)
	chatlog.add_theme_color_override("font_color", Color("d2f5fc"))
	chatlog.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
	chatlog.autowrap_mode = TextServer.AUTOWRAP_ARBITRARY
	chatlog.clip_text = true
	chatlog.hide()
	chatbox = widget(layer, LineEdit.new(), 14, 0, 435, 40, "", 17)
	chatbox.max_length = 80
	chatbox.placeholder_text = ("输入消息，点发送" if touch_ui else "Enter 发送 · Esc 收起")
	chatbox.text_submitted.connect(submit_chat)
	chatbox.keep_editing_on_text_submit = true
	chatbox.hide()


func open_chat():
	if in_shadow() and not shadow.chat_allowed():
		return
	if is_instance_valid(atlas) and atlas.opened:
		atlas.close_view()
	if typing or editing_name() or cards_open() or not me or leaving.visible or get_tree().paused or orig.trying:
		return
	panel.hide()
	wheel.hide()
	holding = 0
	if in_shadow():
		shadow.ui.meeting.reveal()
	typing = true
	ChatGuard.pause_chat(self, guard)
	chatbox.show()
	chatbox.grab_focus()
	chatbox.edit()


func close_chat():
	if not typing:
		return
	typing = false
	ChatGuard.resume_chat(self)
	chatbox.release_focus()
	if touch_ui:
		DisplayServer.virtual_keyboard_hide()
	chatbox.hide()


func submit_chat(raw):
	if not typing or not me:
		return
	var line = clean_chat(raw)
	if line.is_empty():
		return
	if in_shadow() and not in_after_room() and shadow.data.out:
		line = "呜".repeat(line.length())
	elif body.is_worn(&"mouth") and (gag_enabled() or stage.player.mana < line.length()):
		if not gag_enabled():
			message("魔力不足，已改为呜声")
		line = "呜".repeat(line.length())
	if host:
		relay_chat(me, line, nearby_chat)
	else:
		states[me] = snapshot()
		net.sync()
		if body.is_worn(&"mouth"):
			send_extra(Time.get_ticks_msec(), true)
		send(1, ["talk", line, nearby_chat])
	chatbox.clear()
	chatbox.grab_focus()
	chatbox.edit()


func clean_chat(raw):
	return raw.left(80).replace("\n", " ").replace("\r", " ").replace("\t", " ").strip_edges()


func relay_chat(id, raw, local = false):
	if not states.has(id) or not raw is String:
		return
	var line = clean_chat(raw)
	if line.is_empty():
		return
	var now = Time.get_ticks_msec()
	if now - net.chat_time.get(id, -1000) < 320:
		return
	net.chat_time[id] = now
	if in_shadow() and not in_after_room():
		shadow.chat(id, line)
		return
	for row in states[id][4]:
		if slots[row[0]] != &"mouth":
			continue
		var cost = line.length()
		var extra = net.extras.get(id, [])
		var pool = (
			stage.player.mana
			if id == me
			else (
				extra[0]
				if extra is Array and extra.size() == 3 and extra[0] is float and is_finite(extra[0])
				else 0.
			)
		)
		if gag_enabled() or pool < cost:
			line = "呜".repeat(cost)
		else:
			if id == me:
				stage.player.mana = maxf(0., pool - cost)
				message("内力传音 · 消耗 %d 点魔力" % cost)
			else:
				extra[0] = pool - cost
				send(id, ["charge", cost])
		break
	if not local or position_of(id).distance_to(position_of(me)) <= 165:
		display_chat(id, line, local)
	for j in peers:
		if not local or (states.has(j) and position_of(id).distance_to(position_of(j)) <= 165):
			send(j, ["said", id, line, local])


func display_chat(id, line, local = false):
	if in_shadow() and not local and shadow.ui.meeting.receive(id, clean_chat(line)):
		return
	bubble(id, line, local)
	append_history(("附近 " if local else "全房 ") + nickname(id) + "  " + clean_chat(line))


func append_history(line):
	history.append(line)
	if history.size() > 8:
		history.pop_front()
	chat_until = Time.get_ticks_msec() + 7000
	var recent = []
	var count = 0
	for k in range(history.size() - 1, -1, -1):
		var cost = ceili(history[k].length() / 22.)
		if count + cost > 5:
			break
		count += cost
		recent.push_front(history[k])
	chatlog.text = "\n".join(recent)


func chat_tick(now):
	if in_shadow() and shadow.data.phase in ["talk", "vote"]:
		if touch_ui:
			send_btn.hide()
			done_btn.hide()
		if typing and (orig.trying or get_tree().paused or leaving.visible):
			close_chat()
		return
	var y = 144.
	if not (touch_ui and typing):
		y = get_viewport().get_visible_rect().size.y - 144
		var posture = stage.get_node_or_null("Overlay/Location/PostureControls")
		if posture and posture.is_visible_in_tree():
			# Input height 40, panel backing 8, gap 8. The log follows from y.
			y = minf(y, posture.get_global_rect().position.y - 56)
	if touch_ui:
		send_btn.visible = typing
		done_btn.visible = typing
		if in_shadow():
			chatmode.hide()
			chatbox.position.x = 14.
			chatbox.size.x = 535.
		else:
			chatbox.position.x = 141.
			chatbox.size.x = 408.
	chatbox.position.y = y
	chatlog.position.y = 208. if touch_ui and typing else y - 112
	chatkey.visible = not typing and not orig.trying and not get_tree().paused
	chatlog.visible = (typing or now < chat_until) and not orig.trying and not get_tree().paused
	if typing:
		if orig.trying or get_tree().paused or leaving.visible:
			close_chat()
			return
		if not chatbox.has_focus() and (not touch_ui or not send_btn.button_pressed):
			chatbox.grab_focus()
			chatbox.edit()
		var muzzle = gear.CLOTH_NAME if gear.cloth_item(body.binding_at(&"mouth")) else "口球"
		chatbox.placeholder_text = (
			(muzzle + " · 每字发成「呜」" if gag_enabled() else "内力传音 · 每字 1 魔力，剩余 %d" % int(stage.player.mana))
			if body.is_worn(&"mouth")
			else ("输入消息，点发送" if touch_ui else "Enter 发送 · Esc 收起")
		)


func label_for_row(row):
	return gear.CLOTH_NAME if gear.cloth_row(row) else SHORT.get(slots[row[0]], "")


func worn_name(id, slot):
	if slot == &"mouth" and states.has(id):
		for row in states[id][4]:
			if gear.cloth_row(row):
				return gear.CLOTH_NAME
	return SHORT.get(slot, str(slot))


func parts_text(rows):
	var list = []
	for row in rows:
		if row[1] in [12, 14] or (row[1] == 24 and slots[row[0]] != &"upper_rope"):
			continue
		var part = "白布" if gear.cloth_row(row) else SHORT.get(slots[row[0]], "")
		if part not in list:
			list.append(part)
	var lines = []
	for k in range(0, list.size(), 5):
		lines.append("·".join(list.slice(k, k + 5)))
	return "\n".join(lines)


func _tag_parts(id, rows):
	var cached = tag_parts.get(id)
	if cached and (is_same(cached[0], rows) or cached[0] == rows):
		return cached[1]
	var value = parts_text(rows)
	tag_parts[id] = [rows, value]
	return value


func place_tags(now):
	var order = states.keys()
	order.sort()
	avoid.clear()
	var game = in_shadow()
	if game:
		order = order.filter(func(id): return (id == me and stage.player.visible) or shadow.seen(id))
	var rearrange = order != tag_order
	for id in order:
		var s = states[id]
		var label = tags[id]
		var v = label.get_parent().position
		var active = flashes.get(id, 0) > now
		var shown = shadow.disguise.display(id) if game else id
		var first = "%s  %d%%" % [nickname(shown), int(100 * s[6] / maxf(1., s[7]))]
		if at_table(id):
			first += " 打牌中"
		elif down_now(id):
			first += " 倒地"
		if active:
			first += " 高潮"
		if s[9] >= 0:
			first += " 挣扎中"
		if is_instance_valid(tether) and tether.following(id):
			first += " 牵引中"
		var second = _tag_parts(id, s[4])
		if game and not shadow.data.has("arena"):
			var cause = shadow.reason(id)
			if shadow.spectator(id):
				second = "爬行" if not in_after_room() else ""
			elif cause:
				second = cause
			elif not in_after_room() and shadow.is_bound(id):
				second = "爬行 · 绳索 9999"
		elif game and not in_after_room() and shadow.is_bound(id):
			second = "爬行 · 绳索 9999"
		if game and shadow.data.has("arena"):
			second = shadow.arena.tag(id)
		var caption = first + ("\n" + second if second else "")
		if label.text != caption:
			label.text = caption
			label.reset_size()
		label.modulate = Color("ff95bb") if active else player_color(shown)
		if down_now(id):
			label.modulate = Color("ffad83")
		if hit_until.get(id, 0) > now:
			label.modulate = Color("ff6859")
		if game and shadow.red_name(id):
			label.modulate = shadow.ALLY_RED
		if measure_tag(id, label, v):
			rearrange = true
	place_measured_tags(order, rearrange)


# Both the lobby and the factory use actor-local offsets so the displayed
# text follows interpolation continuously between layout passes.
func measure_tag(id, label, v):
	var dim = label.size * label.scale
	avoid.append(Rect2(v - Vector2(11, 12), Vector2(22, 24)))
	var prior_box = tag_geometry.get(id)
	if prior_box and prior_box.position == v and prior_box.size == dim:
		return false
	tag_geometry[id] = Rect2(v, dim)
	return true


func place_measured_tags(order, rearrange):
	# UI text, effects and colors above are live. Only the placement depends
	# entirely on the visible roster, interpolated positions and label sizes.
	if not rearrange:
		if bubbles:
			avoid.append_array(tagrects.values())
		return
	tag_order = order
	tagrects.clear()
	for id in order:
		var label = tags[id]
		var v = tag_geometry[id].position
		var dim = tag_geometry[id].size
		var base = -Vector2(dim.x * .5, dim.y + 14)
		var found = false
		var prior = tag_levels.get(id, 0)
		for level in 12:
			var local = base - Vector2(0, level * (dim.y + 3.))
			var rect = Rect2(v + local, dim).grow(.7)
			var test = rect.grow(1.15) if level < prior else rect
			var clear = true
			for obstacle in avoid:
				if obstacle.intersects(test):
					clear = false
					break
			if clear:
				if label.position != local:
					label.position = local
				tag_levels[id] = level
				tagrects[id] = rect
				avoid.append(rect)
				found = true
				break
		label.visible = found


const CATS = ["头颈", "手胸", "臀腿", "敏感部位"]
const SHORT = {
	&"upper_rope": "上身绳",
	&"suit": "全身衣",
	&"tape_left": "手胶带",
	&"tape_right": "手胶带",
	&"tape_together": "双手胶带",
	&"shoulder_left": "左肩",
	&"shoulder_right": "右肩",
	&"rope_shoulder_left": "左肩绳",
	&"rope_shoulder_right": "右肩绳",
	&"wrist_rope": "腕绳",
	&"armbinder_upper_band": "臂加固",
	&"armbinder_wrist_band": "腕加固",
	&"nipples_outer": "胸部",
	&"egg_1": "跳蛋",
	&"egg_2": "跳蛋",
	&"egg_3": "跳蛋",
	&"eyes": "眼罩",
	&"mouth": "口球",
	&"neck": "项圈",
	&"armbinder": "单手套",
	&"upper_arm_top": "大臂上",
	&"mid_upper_arm": "大臂中",
	&"above_elbow": "肘上",
	&"below_elbow": "肘下",
	&"mid_forearm": "小臂",
	&"wrist": "手腕",
	&"palm": "手掌",
	&"fingers": "手指",
	&"thigh_root": "腿根",
	&"mid_thigh": "大腿",
	&"above_knee": "膝上",
	&"below_knee": "膝下",
	&"mid_calf": "小腿",
	&"ankle": "脚踝",
	&"sole": "脚掌",
	&"toes": "脚趾",
	&"footwear": "鞋履",
	&"nipples": "胸部",
	&"anus": "股间",
	&"vagina_outer": "股间"
}
var category_buttons = []
var choices = []
var selected_category = 0
var catalog = {}
const OUTFIT_NAMES = ["蓝色皮带", "黑色皮带", "红色皮带", "浅棕绳缚", "红色绳缚", "蓝色绳缚"]
const OUTFIT_FLAGS = [[0, 1], [1, 0], [0, 0]]
var outfit_buttons = []
var outfits = []


func outfit_ui():
	outfit_buttons.clear()
	outfits.clear()
	room_rule(434, 386)
	widget(panel, Label.new(), 20, 437, 406, 28, "一键全身  ·  只补空位，不含单手套", 16, "eed4ab")
	for idx in 6:
		var rows = []
		var rope = idx >= 3
		var flags = gear.FLAGS[idx - 3] if rope else OUTFIT_FLAGS[idx]
		if rope:
			rows.append([slots.find(&"upper_rope"), 24, 1, 1, idx - 1])
			for key in [&"eyes", &"mouth", &"neck"]:
				rows.append([slots.find(key)] + gear.options(key)[0][0])
		for slot in slots:
			if (
				slot == &"armbinder"
				or (rope and slot in [&"mid_upper_arm", &"above_elbow", &"below_elbow", &"mid_forearm", &"wrist"])
			):
				continue
			for pair in gear.options(slot):
				var data = pair[0]
				if data[0] in ([18, 19, 28] if rope else [0, 1]) and data.slice(1, 3) == flags:
					rows.append([slots.find(slot)] + data)
					break
		outfits.append(rows)
		var btn = button(
			panel,
			20 + 138 * (idx % 3),
			468 + (51 if rope else 0),
			130,
			44,
			OUTFIT_NAMES[idx],
			request_outfit.bind(idx)
		)
		btn.tooltip_text = "全身绳缚 · 眼罩、口球、项圈、日式前缚、直臂背缚、胸绳、股绳、双手、双腿和双脚" if rope else "一键全身皮带"
		paint_button(btn, false)
		var tint = Color(["285899", "232735", "923c49", "906745", "a14737", "295887"][idx])
		for state in ["normal", "hover", "pressed", "disabled"]:
			var box = btn.get_theme_stylebox(state)
			box.bg_color = (
				tint if state == "normal" else tint.lightened(.12) if state == "hover" else tint.darkened(.2)
			)
			if state == "disabled":
				box.bg_color = Color("242c40")
				box.border_color = Color("3f4861")
		btn.add_theme_color_override("font_disabled_color", Color("8994af"))
		outfit_buttons.append(btn)


func outfit_available(id, index = 0):
	if not states.has(id):
		return false
	var b = stage.player.body if id == me else (actors[id].body if actors.has(id) else null)
	if not b:
		return false
	for row in outfits[index]:
		if protected_action("equip", row):
			continue
		if not states[id][10].has(row[0]) and gear.fits(b, row):
			return true
	return false


func request_outfit(index):
	if panel.visible and outfit_available(picked, index):
		submit_action(picked, "outfit", index)


func apply_outfit(src, index, admin = false):
	if not index is int or index < 0 or index >= outfits.size():
		return
	if not admin and src == me and (body.hands_bound or body.is_worn(&"wrist")):
		return
	var count = 0
	for row in outfits[index]:
		if protected_action("equip", row):
			continue
		if install_fresh(row):
			count += 1
	if not count:
		message("没有可穿戴的空位")
		return
	body.durability_changed.emit()
	states[me] = snapshot()
	if not admin and is_instance_valid(tether):
		tether.bound_by(src)
	sent = -1000
	if body.hands_bound:
		panel.hide()
	message(("自缚" if src == me else nickname(src) + " 为你添加") + " · " + OUTFIT_NAMES[index] + "  %d 处" % count)


var direct_btn
var direct_slot = &""


func categories():
	category_buttons.clear()
	catalog.clear()
	for j in 4:
		var b = button(panel, 20 + 102 * j, 58, 100, 36, CATS[j], choose_category.bind(j))
		b.toggle_mode = true
		category_buttons.append(b)
	gear.setup(self)
	slotpick.get_popup().max_size = Vector2i(0, 440)
	itempick.get_popup().max_size = Vector2i(0, 440)
	slotpick.item_selected.connect(fill_items)
	choose_category(0)


func choose_category(cat, preferred = &""):
	selected_category = cat
	for i in 4:
		category_buttons[i].button_pressed = (i == cat)
	slotpick.clear()
	choices.clear()
	for slot in slots:
		if gear.regions[slot] != cat:
			continue
		if (
			gear.options(slot).is_empty()
			and (not states.has(picked) or not states[picked][10].has(slots.find(slot)))
		):
			continue
		choices.append(slot)
		slotpick.add_item(slot_label(slot))
	var idx = maxi(0, choices.find(preferred))
	slotpick.select(idx)
	fill_items(idx)


func current_slot():
	return choices[slotpick.selected]


func slot_title(slot):
	return gear.labels.get(slot, str(slot))


func slot_label(slot):
	var worn = states.has(picked) and states[picked][10].has(slots.find(slot))
	return slot_title(slot) + ("    · 对局固定" if protected_point(slot) else ("    · 已穿戴" if worn else ""))


func fill_items(i):
	itempick.clear()
	items.clear()
	var key = choices[i]
	var taken = states.has(picked) and states[picked][10].has(slots.find(key))
	for pair in catalog[key] if taken else gear.options(key):
		items.append(pair[0])
		itempick.add_item(pair[1])
	if taken and in_match_panel():
		for current in states[picked][4]:
			if current[0] == slots.find(key) and items.has(current.slice(1)):
				itempick.select(items.find(current.slice(1)))


func valid_item(row):
	return gear.valid(row)


func gear_install(b, row):
	return gear.install(b, row)


func can_direct(slot):
	return slot in slots and gear.item_at(body, slot) != null and body.can_release_self(gear.real(body, slot))


func next_direct():
	for row in states[me][4]:
		var slot = slots[row[0]]
		if can_direct(slot):
			return slot
	return &""


func direct_release():
	if not panel.visible or not own_mode or picked != me or typing or progress.visible:
		return
	if down_now(me) or get_tree().paused or orig.trying or leaving.visible:
		return
	var slot = current_slot()
	if direct_slot != slot or not can_direct(slot):
		var first = next_direct()
		if first != &"":
			choose_category(gear.regions[first], first)
		update_hud(Time.get_ticks_msec())
		return
	var removed = worn_name(me, slot)
	if not body.release_self(gear.real(body, slot)):
		return
	states[me] = snapshot()
	sent = -1000
	message("已解开 · " + removed)
	var next = next_direct()
	if next != &"":
		choose_category(gear.regions[next], next)
		update_hud(Time.get_ticks_msec())
	else:
		panel.hide()


var tighten
var loosen
var measure
var actionbar


func tension_ui():
	tighten = button(panel, 20, 267, 198, 39, "勒紧  +10%", adjust.bind(1))
	loosen = button(panel, 228, 267, 198, 39, "放松  −10%", adjust.bind(-1))
	measure = widget(panel, Label.new(), 20, 311, 406, 31, "", 17, "fbd69a")
	actionbar = widget(layer, Label.new(), 610, 66, 375, 40, "", 16, "fbd69a")


func activity():
	var a = stage.player.escape
	if a.target != null and a.method == 0:
		return slots.find(gear.canonical(stage.player.body, a.slot))
	return -1


func display_efforts():
	var notes = []
	for j in states:
		var idx = states[j][9]
		if idx >= 0:
			notes.append("%s 正在挣扎·%s" % [nickname(j), worn_name(j, slots[idx])])
	actionbar.text = "   ".join(notes.slice(0, 2))
	if notes.size() > 2:
		actionbar.text += "  +%d" % (notes.size() - 2)


func selected_wear():
	if not states.has(picked):
		return []
	return states[picked][10].get(slots.find(current_slot()), [])


func adjust(sign_):
	if not panel.visible or body.hands_bound or body.is_worn(&"wrist") or down_now(me) or not near(me, picked):
		return
	var idx = slots.find(current_slot())
	submit_action(picked, "tune", [idx, sign_])


func check_adjust(src, dst, idx, sign_):
	if (
		not dst is int
		or not idx is int
		or not sign_ is int
		or sign_ not in [-1, 1]
		or idx < 0
		or idx >= slots.size()
	):
		return
	if not near(src, dst) or down_now(src) or states[src][3] or not states[dst][10].has(idx):
		return
	if cooldown.get(src, 0) > Time.get_ticks_msec():
		return
	cooldown[src] = Time.get_ticks_msec() + 400
	if dst == me:
		change_wear(src, idx, sign_)
	else:
		send(dst, ["wear", src, idx, sign_])


func change_wear(src, idx, sign_, admin = false):
	if (
		not idx is int
		or not src is int
		or not sign_ is int
		or sign_ not in [-1, 1]
		or idx < 0
		or idx >= slots.size()
	):
		return
	var slot = slots[idx]
	if protected_point(slot):
		return
	if not admin and src == me and body.hands_bound:
		return
	var it = gear.item_at(body, slot)
	if not it:
		return
	var pieces = [it]
	if slot == &"upper_rope":
		pieces = body._worn.values().filter(func(p): return p.kind == 24)
	var changed_wear = false
	for piece in pieces:
		var before = piece.durability
		var amount = maxf(1., roundf(piece.max_durability * .1))
		piece.durability = clampf(before + sign_ * amount, minf(1., before), piece.max_durability)
		if not is_equal_approx(piece.durability, before):
			changed_wear = true
	if not changed_wear:
		return
	body.durability_changed.emit()
	states[me] = snapshot()
	sent = -1000
	message(
		(
			"P%d %s了%s  ·  耐久 %d / %d"
			% [
				src,
				"勒紧" if sign_ > 0 else "放松",
				worn_name(me, slot),
				ceili(it.durability),
				ceili(it.max_durability)
			]
		)
	)


func refresh_tension(tied, valid):
	var pair = selected_wear()
	var busy = not valid or tied or pair.is_empty()
	tighten.disabled = busy or pair[0] >= pair[1]
	loosen.disabled = busy or pair[0] <= 1
	measure.text = (
		"该部位未穿戴拘束" if pair.is_empty() else "当前耐久  %d / %d   ·   调整只改变当前值" % [ceili(pair[0]), ceili(pair[1])]
	)
	if states.has(picked) and slotpick.get_meta("worn", []) != states[picked][4]:
		slotpick.set_meta("worn", states[picked][4])
		choose_category(selected_category, current_slot())
	if protected_point(current_slot()):
		tighten.disabled = true
		loosen.disabled = true
		targetbutton.disabled = true
		targetbutton.text = "对局固定"
		itempick.disabled = true
		status.text = "手臂和口球固定保留，可调整其他部位。"
		return
	var replaceable = in_match_panel() and not own_mode and not pair.is_empty() and items.size() > 1
	itempick.disabled = not pair.is_empty() and not replaceable
	var swapping = false
	if not pair.is_empty():
		for row in states[picked][4]:
			if row[0] == slots.find(current_slot()):
				var index = items.find(row.slice(1))
				if replaceable:
					swapping = index >= 0 and itempick.selected >= 0 and itempick.selected != index
				elif index >= 0:
					itempick.select(index)
		if not own_mode and valid:
			targetbutton.text = (
				"更换  ·  " + slot_title(current_slot())
				if swapping
				else "帮忙解开  ·  " + worn_name(picked, current_slot())
			)
			targetbutton.disabled = tied or progress.visible
	if tied and not own_mode:
		status.text = "手部受限，无法给别人操作。自身普通道具可从身体面板挣扎。"
	elif replaceable:
		status.text = "选择不同道具即可更换。保留当前选项可帮忙解开。"
	elif not pair.is_empty() and not own_mode:
		status.text = "帮忙解开会直接取下该件。放松只降低当前耐久。"


var steward
var activities
var loadout
var comforts
var config_btn
var race_btn
var self_open
var admin_btn
var net = preload("res://multiplayer/network/link.gd").new(self)
var nick_field
var pass_field
var capacity
var ff
var perm
var pick_color = 0
var palette = []
var nickname_cache = ""
var addr_cache = "127.0.0.1"
var port_cache = "24567"
var viewer
var skills
var home
var atlas
var filter_events = {}
var dungeon_transfer
var info_ping
var chatmode
var nearby_chat = false
var bubbles = {}
var bubble_nodes = {}
var identity_marks = {}
var last_touch = 0
var last_gather = 0
var last_redraw = 0
var last_misc = []
var prev_extra_at = 0


func nickname(id):
	var prefix = "【观战】" if in_shadow() and shadow.spectator(id) else ""
	return prefix + net.nickname(id)


func player_color(id):
	if in_shadow() and shadow.data.has("arena"):
		return shadow.arena.color(id)
	return net.tint(id)


func busy_ui():
	if in_shadow():
		return true
	return (
		(is_instance_valid(home) and home.hooking())
		or extension_open()
		or (is_instance_valid(atlas) and atlas.opened)
		or not me
		or typing
		or loading
		or panel.visible
		or wheel.visible
		or progress.visible
		or leaving.visible
		or (is_instance_valid(viewer) and viewer.opened)
		or get_tree().paused
		or orig.trying
	)


func pick_hue(idx):
	pick_color = idx
	for i in palette.size():
		var btn = palette[i]
		var hue = Color(net.COLORS[i])
		var style = StyleBoxFlat.new()
		style.bg_color = hue
		style.set_corner_radius_all(14)
		style.set_border_width_all(3 if i == idx else 0)
		style.border_color = Color.WHITE
		btn.add_theme_stylebox_override("normal", style)
		var hover = style.duplicate()
		hover.bg_color = hue.lightened(.25)
		btn.add_theme_stylebox_override("hover", hover)
		btn.add_theme_stylebox_override("pressed", hover)
		btn.add_theme_color_override("font_color", Color("192333"))
		btn.text = "✓" if i == idx else ""


var form = ""
var old_menu_mode = 0
var relay = preload("res://multiplayer/network/room_relay.gd").new()
var relay_switch
var relay_addr
var relay_code
var relay_more
var relay_apply
var relay_page
var relay_caption
var relay_summary
var relay_fields
var relay_cancel
var relay_message
var relay_previous = []
var relay_last = ""
var relay_tip = ""


func address_label():
	if relay.active:
		return "中转地址  " + relay.endpoint
	return preload("res://multiplayer/network/room_relay.gd").local_info(host_port)


func build_network_options():
	relay_tip = status.text
	relay_more = preload("res://multiplayer/room/room_menu.gd").menu_button(
		self, panel, 517, 13, 56, 46, open_network_options, "其他网络需求 · 电脑中转"
	)
	relay_summary = widget(panel, Label.new(), 30, 209, 240, 44, "", 16, "80e2cd")
	relay_summary.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	relay_summary.clip_text = true
	relay_summary.hide()
	relay_page = Control.new()
	panel.add_child(relay_page)
	relay_page.size = panel.size
	relay_page.hide()
	widget(relay_page, Label.new(), 30, 13, 520, 46, "其他网络需求", 26, "ffdfaa")
	button(relay_page, 588, 18, 42, 36, "×", close_network_options.bind(false))
	relay_switch = widget(relay_page, CheckButton.new(), 24, 76, 610, 53, "电脑中转", 21)
	widget(relay_page, Label.new(), 30, 129, 600, 37, "手机异地开房、电脑运行樱花时开启。平时保持关闭即可。", 17, "b2c9e7")
	relay_fields = Control.new()
	relay_page.add_child(relay_fields)
	relay_fields.position = Vector2(30, 171)
	relay_fields.size = Vector2(600, 204)
	relay_fields.hide()
	widget(relay_fields, Label.new(), 0, 0, 600, 37, "电脑运行「房间中转」，将樱花 TCP 隧道指向工具显示的本地地址。", 16, "b2c9e7")
	widget(relay_fields, Label.new(), 0, 53, 305, 30, "樱花公网地址", 17, "ffdfaa")
	widget(relay_fields, Label.new(), 335, 53, 265, 30, "电脑配对码", 17, "ffdfaa")
	relay_addr = widget(relay_fields, LineEdit.new(), 0, 91, 316, 48, relay_last, 17)
	relay_addr.placeholder_text = "域名:外网端口"
	relay_code = widget(relay_fields, LineEdit.new(), 335, 91, 265, 48, "", 17)
	relay_code.placeholder_text = "12 位字母和数字"
	relay_code.secret = true
	relay_message = widget(relay_fields, Label.new(), 0, 148, 600, 43, "", 16, "80e2cd")
	relay_switch.toggled.connect(fit_network_options)
	relay_cancel = button(relay_page, 30, 491, 155, 51, "取消", close_network_options.bind(false))
	paint_button(relay_cancel, false)
	relay_apply = button(relay_page, 201, 491, 429, 51, "保存并返回", close_network_options.bind(true))
	paint_button(relay_apply, true)


func network_size(h):
	panel.size.y = h
	panel.position.y = roundf((get_viewport().get_visible_rect().size.y - panel.size.y * panel.scale.y) * .5)


func fit_network_options(enabled):
	var h = 458 if enabled else 264
	network_size(h)
	relay_page.size.y = h
	relay_cancel.position.y = h - 77
	relay_apply.position.y = h - 77
	relay_fields.visible = enabled
	relay_message.text = "配对码仅供房主使用。队友用同一公网地址和房间密码加入。"
	relay_message.add_theme_color_override("font_color", Color("80e2cd"))


func open_network_options():
	if relay.active:
		return
	relay_previous = [relay_switch.button_pressed, relay_addr.text, relay_code.text]
	for child in panel.get_children():
		child.visible = child == relay_page
	fit_network_options(relay_switch.button_pressed)


func close_network_options(apply):
	if apply and relay_switch.button_pressed:
		var invalid = preload("res://multiplayer/network/room_relay.gd").validate(relay_addr.text, relay_code.text)
		if invalid:
			relay_message.text = invalid
			relay_message.add_theme_color_override("font_color", Color("ffada0"))
			return
		relay_addr.text = preload("res://multiplayer/network/room_relay.gd").normalize(relay_addr.text)
	if not apply:
		relay_switch.button_pressed = relay_previous[0]
		relay_addr.text = relay_previous[1]
		relay_code.text = relay_previous[2]
	relay_previous.clear()
	network_size(568)
	for child in panel.get_children():
		child.visible = child != relay_page
	var enabled = relay_switch.button_pressed
	relay_caption.text = "电脑中转" if enabled else "本地 TCP 端口"
	port.visible = not enabled
	relay_summary.visible = enabled
	relay_summary.text = relay_addr.text.strip_edges() if relay_addr.text.strip_edges() else "尚未填写公网地址"
	status.text = "电脑中转已启用，请保持中转工具和樱花隧道运行。\n点右上角菜单可修改中转设置。" if enabled else relay_tip


var host_port = "24567"
var host_options = [16, true, 0, 0]
var submit_btn
var choose_host
var choose_join


func cache_form():
	if form == "" or not is_instance_valid(nick_field):
		return
	nickname_cache = nick_field.text.strip_edges()
	if form == "host":
		host_port = port.text
		host_options = [capacity.selected + 1, ff.button_pressed, perm.selected, level_pick.selected]
	else:
		addr_cache = addr.text.strip_edges()
		port_cache = port.text


class PersonalChoice:
	extends Control
	var room
	var choices = []
	var hint
	var locked = false
	var before_join = false

	func setup(source, width, joining):
		room = source
		before_join = joining
		size = Vector2(width, 48)
		mouse_filter = Control.MOUSE_FILTER_IGNORE
		room.widget(self, Label.new(), 0, 0, 141, 48, "我的拘束方式", 18, "ffdfa8")
		for i in 2:
			var btn = room.button(self, 143 + 119 * i, 2, 110, 44, "", select_family.bind(i))
			btn.add_theme_font_size_override("font_size", 18)
			choices.append(btn)
		hint = room.widget(self, Label.new(), 388, 0, width - 388, 48, "", 16, "a5c8de")
		hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		render()

	func select_family(index):
		if locked or room.loading or room.waiting or room.dungeon or room.coop_started:
			return
		if not before_join:
			if not is_instance_valid(room.expedition) or not room.expedition.opened:
				return
			if room.expedition.pending or (not room.host and room.me in room.expedition.ready_ids):
				return
		room.my_rope = index == 1
		render()

	func set_locked(value):
		if locked == value:
			return
		locked = value
		render()

	func render():
		for i in choices.size():
			var chosen = room.my_rope == (i == 1)
			var btn = choices[i]
			btn.text = ("✓  " if chosen else "") + ["皮带", "绳子"][i]
			btn.disabled = locked
			room.paint_button(btn, chosen)
		hint.text = "取消准备后可修改" if locked else ("仅副本生效，重连沿用原选项" if before_join else "仅对自己生效")


func add_personal_choice(parent, x, y, width, joining = false):
	var picker = PersonalChoice.new()
	parent.add_child(picker)
	picker.position = Vector2(x, y)
	picker.setup(self, width, joining)
	return picker


func edit_before_join():
	if waiting or loading or me or form != "join":
		return
	var control = get_viewport().gui_get_focus_owner()
	if control:
		control.release_focus()
	DisplayServer.virtual_keyboard_hide()
	if not is_instance_valid(join_editor):
		join_editor = load("res://multiplayer/expedition/dungeon_loadout.gd").new()
		layer.add_child(join_editor)
		join_editor.setup(self)
	join_editor.open_menu()


func back_room():
	if form == "host" and is_instance_valid(relay_page) and relay_page.visible:
		close_network_options(false)
		return
	if is_instance_valid(join_editor) and join_editor.opened:
		join_editor.close_view()
		return
	var was_page = form != ""
	cancel()
	if was_page:
		show_room()


func choose_form(page):
	cancel()
	show_room(page)


func paint_button(btn, gold):
	for state in ["normal", "hover", "pressed", "disabled"]:
		var bg = StyleBoxFlat.new()
		bg.set_corner_radius_all(6)
		bg.bg_color = Color("f3d298" if gold else "2b3857")
		if state == "hover":
			bg.bg_color = bg.bg_color.lightened(.14)
		if state == "pressed":
			bg.bg_color = bg.bg_color.darkened(.13)
		if not gold:
			bg.border_color = Color("687da3")
			bg.set_border_width_all(1)
		btn.add_theme_stylebox_override(state, bg)
		btn.add_theme_color_override(
			"font_color" if state == "normal" else "font_" + state + "_color", Color("171f32" if gold else "e7edff")
		)


func room_rule(y, width):
	var rule = ColorRect.new()
	panel.add_child(rule)
	rule.position = Vector2(30, y)
	rule.size = Vector2(width, 1)
	rule.color = Color("465573")


func show_room(page = ""):
	if is_instance_valid(layer) or not is_instance_valid(menu):
		return
	form = page
	old_menu_mode = menu.process_mode
	menu.process_mode = Node.PROCESS_MODE_DISABLED
	var create = page == "host"
	var choose = page == ""
	var w = 540 if choose else 660
	make_panel(w, 218 if choose else (568 if create else 477))
	var shade = ColorRect.new()
	layer.add_child(shade)
	layer.move_child(shade, 0)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	shade.color = Color("080d1999")
	if touch_ui:
		var screen_ = get_viewport().get_visible_rect().size
		var sc = minf(1.38, minf((screen_.x - 48.) / panel.size.x, (screen_.y - 56.) / panel.size.y))
		panel.scale = Vector2.ONE * sc
		panel.position = (screen_ - panel.size * sc) * .5
	else:
		panel.position = (get_viewport().get_visible_rect().size - panel.size) * .5
	var title = "联机房间" if choose else ("创建房间" if create else "加入房间")
	widget(panel, Label.new(), 30, 13, w - 120, 46, title, 26, "ffdfaa")
	button(panel, w - 72, 18, 42, 36, "×", cancel)
	room_rule(68, w - 60)
	if choose:
		choose_host = button(panel, 30, 95, 230, 58, "创建房间", choose_form.bind("host"))
		choose_join = button(panel, 280, 95, 230, 58, "加入房间", choose_form.bind("join"))
		paint_button(choose_host, true)
		paint_button(choose_join, false)
		widget(panel, Label.new(), 30, 161, 230, 34, "设定地图和房间规则", 16, "b9cce9").horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		widget(panel, Label.new(), 280, 161, 230, 34, "用好友的地址连接", 16, "b9cce9").horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		return
	widget(panel, Label.new(), 30, 81, 238, 28, "昵称  ·  最多 10 字", 16)
	nick_field = widget(panel, LineEdit.new(), 30, 114, 240, 44, nickname_cache)
	nick_field.max_length = 10
	nick_field.placeholder_text = "默认 · 性奴1号" if create else "留空使用性奴X号"
	widget(panel, Label.new(), 296, 81, 320, 28, "人物颜色", 16)
	palette.clear()
	for i in 8:
		palette.append(button(panel, 296 + i * 42, 119, 34, 34, "", pick_hue.bind(i)))
	pick_hue(pick_color)
	addr = null
	ff = null
	capacity = null
	perm = null
	if not create:
		var preselect = button(panel, 415, 14, 155, 44, "副本天赋", edit_before_join)
		paint_button(preselect, false)
		add_personal_choice(panel, 30, 268, 600, true)
		widget(panel, Label.new(), 30, 177, 280, 26, "房主地址或樱花域名", 16)
		addr = widget(panel, LineEdit.new(), 30, 209, 266, 44, addr_cache, 17)
		addr.placeholder_text = "可粘贴 域名:端口"
	relay_caption = widget(
		panel, Label.new(), 30 if create else 310, 177, 186, 26, "本地 TCP 端口" if create else "连接端口", 16
	)
	port = widget(
		panel,
		LineEdit.new(),
		30 if create else 310,
		209,
		240 if create else 108,
		44,
		host_port if create else port_cache,
		17
	)
	widget(panel, Label.new(), 296 if create else 432, 177, 280, 26, "房间密码  ·  可选" if create else "房间密码", 16)
	pass_field = widget(panel, LineEdit.new(), 296 if create else 432, 209, 334 if create else 198, 44, "", 17)
	pass_field.secret = true
	pass_field.max_length = 48
	pass_field.placeholder_text = "留空则无需密码" if create else "无密码请留空"
	if create:
		widget(panel, Label.new(), 30, 272, 150, 28, "人数上限", 16)
		widget(panel, Label.new(), 190, 272, 135, 28, "玩家伤害", 16)
		widget(panel, Label.new(), 337, 272, 285, 28, "互动权限", 16)
		capacity = widget(panel, OptionButton.new(), 30, 305, 140, 44, "", 17)
		for n in range(1, 17):
			capacity.add_item("%d 人" % n)
		capacity.select(host_options[0] - 1)
		ff = widget(panel, CheckButton.new(), 184, 305, 134, 44, "友伤", 17)
		ff.button_pressed = host_options[1]
		perm = widget(panel, OptionButton.new(), 337, 305, 293, 44, "", 17)
		for s in ["自由互动", "仅对倒地玩家施加拘束", "仅互助（含帮忙解开）"]:
			perm.add_item(s)
		perm.select(host_options[2])
		widget(panel, Label.new(), 30, 361, 76, 44, "地图", 18, "ffdfa8")
		level_pick = widget(panel, OptionButton.new(), 104, 361, 252, 44)
		for label in LEVELS:
			level_pick.add_item(label)
		level_pick.select(host_options[3])
		var hint = widget(panel, Label.new(), 370, 359, 262, 50, "", 16, "a2e8d6")
		var describe = func(i):
			hint.text = ["大宅休闲 · 11 个区域", "历史学院 · 环形剧场", "昆西学校 · 分区教室", "科尔纳罗别墅 · 四柱厅", "蒙莫朗西新堡 · 椭圆厅"][i]
		level_pick.item_selected.connect(describe)
		describe.call(level_pick.selected)
	var base = panel.size.y - 86
	var tip = (
		"电脑开樱花、手机异地开房时，在右上角菜单开启「电脑中转」。" if create else "使用樱花时，请填写房主分享的外网地址和外网端口。\n掉线后 5 分钟内，可在原设备上用相同地址和昵称重新加入。"
	)
	status = widget(panel, Label.new(), 30, base - 62, 600, 56, saved if saved else tip, 16, "b2c9e7")
	saved = ""
	var back = button(panel, 30, base + 9, 155, 51, "返回", back_room)
	submit_btn = button(panel, 201, base + 9, 429, 51, title, connect_room.bind(create))
	paint_button(back, false)
	if create:
		build_network_options()
	paint_button(submit_btn, true)
	if touch_ui:
		port.virtual_keyboard_type = LineEdit.KEYBOARD_TYPE_NUMBER
		if is_instance_valid(addr):
			addr.virtual_keyboard_type = LineEdit.KEYBOARD_TYPE_URL
		if create and is_instance_valid(relay_addr):
			relay_addr.virtual_keyboard_type = LineEdit.KEYBOARD_TYPE_URL
		if create and is_instance_valid(relay_code):
			relay_code.virtual_keyboard_type = LineEdit.KEYBOARD_TYPE_DEFAULT


func block_keys():
	for act in ["mouth_nudge", "transfer_item"]:
		ChatGuard.reserve(self, act, [KEY_T, KEY_F])


func clean_v5(full = true):
	net.scope.clear()
	tether = null
	quick_menu = null
	cards = null
	hud_allowed = true
	shadow = null
	movement.clear()
	ChatGuard.restore(self)
	if full:
		net.reset()
	else:
		net.last_frame.clear()
		net.first.clear()
		net.extras.clear()
		for id in peers:
			net.first[id] = true
	bubbles.clear()
	bubble_nodes.clear()
	tag_levels.clear()
	tag_geometry.clear()
	tag_parts.clear()
	tag_order.clear()
	tagrects.clear()
	avoid.clear()
	identity_marks.clear()
	last_misc = []
	prev_extra_at = 0
	channels.clear()
	aid_ready.clear()
	holding = 0
	wheel = null
	viewer = null
	home = null
	atlas = null
	steward = null
	activities = null
	loadout = null
	comforts = null
	skills = null
	last_gather = 0
	last_redraw = 0
	sent = -1000


func restore_last():
	var data = net.reconnect
	net.reconnect = []
	if data.size() != 2 or not valid_state(data[0]):
		return
	var s = data[0]
	var p = stage.player
	gear.restore(body, s[4])
	gear.apply_wear(body, s[10])
	var extra = data[1]
	if extra is Array and extra.size() == 3 and extra[0] is float and extra[1] is float and extra[2] is Dictionary:
		if is_finite(extra[0]):
			p.mana = clampf(extra[0], 0., p.mana_limit)
		if is_finite(extra[1]):
			p.pleasure.value = clampf(extra[1], 0., p.pleasure.maximum)
		for idx in extra[2]:
			var v = extra[2][idx]
			if (
				idx is int
				and idx >= 0
				and idx < slots.size()
				and v is Array
				and v.size() == 2
				and v[0] is float
				and v[1] is float
				and is_finite(v[0])
				and is_finite(v[1])
				and slots[idx] != &"upper_rope"
				and gear.item_at(body, slots[idx])
			):
				var it = gear.item_at(body, slots[idx])
				it.slip_max_durability = clampf(v[1], 0., it.slip_max_durability)
				it.slip_durability = clampf(v[0], 0., it.slip_max_durability)
	p.position = Vector2(s[0], s[1])
	p.marker.rotation = s[2]
	p.apply_fitted_posture(int(s[5]), p.position)
	body.durability_changed.emit()
	p.stamina = clampf(s[6], 0., p.stamina_limit)
	exhausted_now = false
	spent_struggling = not s[8] and p.stamina <= 0.
	if s[8]:
		start_rest()
	stage.camera.reset_smoothing()
	states[me] = snapshot()
	if not returning:
		message("重连成功，已恢复装备、体力和位置")


func current_extra():
	var slip = {}
	for idx in states[me][10]:
		var it = gear.item_at(body, slots[idx])
		if it:
			slip[idx] = [float(it.slip_durability), float(it.slip_max_durability)]
	return [snappedf(stage.player.mana, .1), snappedf(stage.player.pleasure.value, .1), slip]


func send_extra(now, force = false):
	if host or (not force and now - prev_extra_at < 500):
		return
	prev_extra_at = now
	var extra = current_extra()
	if force or extra != last_misc:
		send(1, ["extra", extra])
		last_misc = extra


func add_directions():
	var overlay = load("res://multiplayer/expedition/team_direction.gd").new()
	layer.add_child(overlay)
	overlay.setup(self)


func setup_v5():
	block_keys()
	init_wheel()
	info_ping = widget(layer, Label.new(), 607, 68, 148, 36, "", 16, "9cddce")
	actionbar.position = Vector2(15, 140)
	actionbar.size.x = 650
	if touch_ui:
		chatmode = button(layer, 14, 144, 116, 55, "全房间", flip_chat)
		send_btn = button(layer, 559, 144, 101, 55, "发送", func(): submit_chat(chatbox.text))
		done_btn = button(layer, 671, 144, 98, 55, "收起", close_chat)
		send_btn.hide()
		done_btn.hide()
		paint_button(send_btn, true)
		paint_button(done_btn, false)
		paint_button(chatmode, false)
		chatbox.position = Vector2(141, 144)
		chatbox.size = Vector2(408, 55)
	else:
		chatmode = button(layer, 14, 0, 95, 40, "全房间", flip_chat)
		chatbox.position.x = 115
		chatbox.size.x = 366
	chatmode.hide()
	chatlog.size.x = 475
	chatlog.size.y = 138
	var modules = {
		"home": preload("res://multiplayer/room/home.gd"),
		"skills": preload("res://multiplayer/room/skills.gd"),
		"viewer": preload("res://multiplayer/room/viewer.gd"),
		"atlas": preload("res://multiplayer/room/atlas.gd"),
		"activities": preload("res://multiplayer/room/activities.gd"),
		"steward": preload("res://multiplayer/room/steward.gd"),
		"loadout": preload("res://multiplayer/room/loadout.gd"),
		"comforts": preload("res://multiplayer/room/comforts.gd"),
		"tether": preload("res://multiplayer/room/tether.gd"),
	}
	if touch_ui:
		modules["mobile"] = preload("res://multiplayer/display/mobile.gd")
	for script in modules:
		var node = modules[script].new()
		stage.add_child(node)
		set(script, node)
		node.setup(self)
	expedition = load("res://multiplayer/expedition/party.gd").new()
	stage.add_child(expedition)
	expedition.setup(self)
	shadow = load("res://multiplayer/deception/deception.gd").new()
	stage.add_child(shadow)
	shadow.setup(self)
	cards = preload("res://multiplayer/cards/card_room.gd").new()
	stage.add_child(cards)
	cards.setup(self)
	init_controls()
	add_directions()
	restore_last()
	if returning:
		returning = false
		steward.gag_mode = saved_policy
		if host:
			for id in peers:
				steward.joined(id)
			if saved_event:
				activities.start(0, 0, 0, saved_event)
		message("已返回%s，房间仍然开放。" % LEVELS[net.rules[3]])
	elif host and relay.active:
		message("电脑中转已连接 · 好友加入地址 " + relay.endpoint)


func flip_chat():
	nearby_chat = not nearby_chat
	chatmode.text = "附近" if nearby_chat else "全房间"
	chatbox.grab_focus()
	chatbox.edit()


const FieldPixels = preload("res://multiplayer/display/field_pixels.gd")


func color_mark(id, node):
	var state = states[id]
	node.marker.sync_pose(slots, state[4], not dungeon and state[8])
	if identity_marks.has(id):
		return
	var mark = Line2D.new()
	mark.z_index = 6
	mark.width = .75
	mark.default_color = player_color(id)
	for i in 33:
		mark.add_point(Vector2.from_angle(i * TAU / 32.) * 11.5)
	node.add_child(mark)
	identity_marks[id] = mark
	node.marker.self_modulate = player_color(id).lerp(Color.WHITE, .26)


func bubble(id, line, local):
	if not states.has(id):
		return
	bubbles[id] = [
		Time.get_ticks_msec() + 4300,
		("附近 · " if local else "") + line.left(20) + ("…" if line.length() > 20 else "")
	]


func position_bubbles(now):
	for id in bubbles.keys():
		if not states.has(id) or now >= bubbles[id][0]:
			bubbles.erase(id)
	for id in bubble_nodes.keys():
		if not bubbles.has(id):
			if is_instance_valid(bubble_nodes[id]):
				bubble_nodes[id].queue_free()
			bubble_nodes.erase(id)
	for id in bubbles.keys():
		if not tagrects.has(id):
			if bubble_nodes.has(id):
				bubble_nodes[id].hide()
			continue
		if not bubble_nodes.has(id):
			var l = Label.new()
			tags[id].get_parent().add_child(l)
			l.add_theme_font_override("font", font)
			l.add_theme_font_size_override("font_size", 22)
			l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
			l.mouse_filter = Control.MOUSE_FILTER_IGNORE
			var bg = StyleBoxFlat.new()
			bg.bg_color = Color("0d1929de")
			bg.set_corner_radius_all(10)
			bg.set_content_margin_all(7)
			l.add_theme_stylebox_override("normal", bg)
			l.z_index = 87
			l.scale = Vector2.ONE * .19
			bubble_nodes[id] = l
		var n = bubble_nodes[id]
		var s = bubbles[id][1]
		var caption = s if s.length() <= 12 else s.left(12) + "\n" + s.substr(12)
		if n.text != caption:
			n.text = caption
			n.reset_size()
		var dims = n.size * n.scale
		var origin = n.get_parent().position
		var found = false
		for level in 6:
			var tl = Vector2(-dims.x * .5, tags[id].position.y - .7 - (dims.y + 1) * (level + 1))
			var box = Rect2(origin + tl, dims)
			var clear = true
			for r in avoid:
				if box.intersects(r):
					clear = false
					break
			if clear:
				found = true
				if n.position != tl:
					n.position = tl
				avoid.append(box)
				n.modulate.a = clampf((bubbles[id][0] - now) / 550., 0., 1.)
				break
		n.visible = found


func ui_tick(now):
	update_controls()
	var delay = ("%d ms" % net.ping) if net.ping >= 0 and now - net.last_reply <= 6000 else "…"
	info_ping.text = "%d/%d  %s" % [states.size(), net.rules[0], "房主" if host else delay]
	info_ping.visible = hud_allowed
	chatmode.visible = typing
	chatmode.position.y = chatbox.position.y
	if touch_ui:
		chatlog.position.y = 208 if typing else chatbox.position.y - 145
		var hide_hud = native_trial()
		if hide_hud:
			hud_allowed = false
			quick_menu.suppress()
			for node in [toggle, self_open, chatkey, info_ping, chatlog, atlas.entry]:
				node.hide()
		notice.visible = not hide_hud and not typing
		actionbar.visible = not hide_hud and not typing
	else:
		chatlog.position.y = chatbox.position.y - 145
	wheel_tick(now)


var wheel
var wheel_buttons = []
var holding = 0
var progress
var progress_label
var progress_start = 0
var progress_span = 0
var channels = {}
var aid_ready = {}
var quick_id = 0
var wheel_title


class RingMenu:
	extends Control

	func _draw():
		var mid = size * .5
		draw_circle(mid, 130, Color("0b1425ea"))
		draw_arc(mid, 128., 0., TAU, 96, Color("e4c189"), 2., true)
		draw_arc(mid, 100., 0., TAU, 96, Color("556482"), 1., true)
		for i in 6:
			draw_circle(mid + Vector2.from_angle(TAU * i / 6.) * 100., 3., Color("efd39b"))


func init_wheel():
	wheel = RingMenu.new()
	layer.add_child(wheel)
	wheel.size = Vector2(425, 340)
	wheel.scale = Vector2.ONE * (1.08 if touch_ui else .83)
	wheel.hide()
	wheel_buttons.clear()
	for j in 7:
		var v = Vector2(142, 145) + Vector2.from_angle(-PI / 2 + TAU * j / 6.) * Vector2(159, 127)
		if j == 6:
			v = Vector2(146, 208)
		elif j in [4, 5]:
			v.x -= 2
		elif j in [1, 2]:
			v.x += 4
		var btn = button(
			wheel,
			v.x,
			v.y,
			132 if j == 6 else 141,
			48,
			["详细互动", "捆手腕", "捆脚踝", "搀扶", "查看状态", "放松一处", "解开一处"][j],
			quick.bind(j)
		)
		var bg = StyleBoxFlat.new()
		bg.bg_color = Color("18263ced")
		bg.set_corner_radius_all(14)
		bg.set_border_width_all(1)
		bg.border_color = Color("b8abe3")
		btn.add_theme_stylebox_override("normal", bg)
		var muted = bg.duplicate()
		muted.bg_color = Color("202738f5")
		muted.border_color = Color("52617a")
		btn.add_theme_stylebox_override("disabled", muted)
		btn.add_theme_color_override("font_disabled_color", Color("8997ae"))
		wheel_buttons.append(btn)
	wheel_title = button(wheel, 141, 144, 143, 50, "取消", wheel.hide)
	wheel_title.add_theme_font_size_override("font_size", 16)
	paint_button(wheel_title, true)
	progress = ProgressBar.new()
	layer.add_child(progress)
	progress.position = Vector2(250, 188)
	progress.size = Vector2(310, 30)
	progress.show_percentage = false
	progress_label = widget(progress, Label.new(), 0, -1, 310, 30, "", 17)
	progress_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	progress.hide()


func wheel_tick(now):
	if holding and now - holding >= 350:
		holding = 0
		if busy_ui() or down_now(me):
			return
		quick_id = closest()
		if not quick_id:
			message("请先靠近其他玩家")
			return
		var area = load("res://factory/playfield.gd").rect(get_viewport().get_visible_rect().size)
		var focus = stage.get_canvas_transform() * position_of(me)
		var x = (
			area.position.x + 12
			if focus.x >= area.get_center().x - 100
			else area.end.x - wheel.size.x * wheel.scale.x - 12
		)
		wheel.position = Vector2(x, area.get_center().y - wheel.size.y * wheel.scale.y * .5)
		wheel_title.text = nickname(quick_id).left(4) + " · 关闭"
		wheel.show()
	if wheel.visible:
		if down_now(me) or not near(me, quick_id) or orig.trying or get_tree().paused:
			wheel.hide()
		else:
			for j in [1, 2, 3, 5, 6]:
				wheel_buttons[j].disabled = (
					bool(states[me][3])
					or (j in [1, 2] and not allow_action(me, quick_id, "equip", 0))
					or (j == 3 and not down_now(quick_id))
					or (j in [5, 6] and states[quick_id][4].is_empty())
				)
	if progress.visible:
		progress.value = 100. * (now - progress_start) / maxi(1, progress_span)
		if now - progress_start > progress_span + 2600:
			progress.hide()


func quick(choice):
	wheel.hide()
	var id = quick_id
	if not near(me, id):
		return
	match choice:
		0:
			show_actions(false, id)
		1, 2:
			var idx = slots.find(&"wrist" if choice == 1 else &"ankle")
			submit_action(id, "equip", [idx, 0, 0, 0, 0])
		3:
			submit_action(id, "aid", 0)
		4:
			inspect_id(id)
		5:
			var idx = -1
			for row in states[id][4]:
				if states[id][10][row[0]][0] > 1:
					idx = row[0]
					break
			if idx >= 0:
				submit_action(id, "tune", [idx, -1])
			else:
				message("没有可放松的拘束")
		6:
			var row = first_worn(id)
			if row:
				submit_action(id, "release", row.duplicate())


func inspect_id(id):
	if not is_instance_valid(viewer) or not states.has(id):
		return
	panel.hide()
	wheel.hide()
	viewer.open_player(id)


func guard_input(e):
	if device.opened or (e is InputEventKey and e.keycode == KEY_F10):
		return false
	if loading or dungeon:
		return true
	if in_shadow():
		return shadow.guard(e)
	if cards_open():
		return cards.guard(e)
	if editing_name():
		return quick_menu.name_input(e)
	if not typing and bolt_guard.key(stage.player, e):
		return true
	if is_instance_valid(home) and home.hooking():
		return false
	if is_instance_valid(quick_menu) and quick_menu.opened:
		if e is InputEventKey:
			if e.pressed and not e.echo:
				match e.keycode:
					KEY_ESCAPE:
						quick_menu.close_view()
					KEY_F5:
						open_race()
					KEY_F7:
						open_config()
					KEY_F8:
						open_admin()
					KEY_F9:
						open_coop()
					KEY_T:
						quick_menu.close_view()
						open_chat()
					KEY_M:
						quick_menu.close_view()
						atlas.toggle()
					KEY_F, KEY_F6:
						quick_menu.close_view()
						show_actions(e.keycode == KEY_F6)
			return true
		return false
	if not typing and e is InputEventKey and e.pressed and not e.echo and not loading:
		if extension_open():
			if e.keycode in [KEY_ESCAPE, KEY_F5, KEY_F7, KEY_F8, KEY_F9]:
				close_extensions()
			return true
		if e.keycode == KEY_F5:
			open_race()
			return true
		if e.keycode == KEY_F8 and host:
			open_extension(steward)
			return true
		if e.keycode == KEY_F7:
			open_extension(loadout)
			return true
		if e.keycode == KEY_F9:
			open_extension(comforts)
			return true
		if e.keycode == KEY_M and atlas and (atlas.opened or not busy_ui()):
			atlas.toggle()
			return true
	if extension_open():
		return false
	if is_instance_valid(atlas) and atlas.opened:
		if e is InputEventKey and e.pressed and not e.echo and e.keycode == KEY_ESCAPE:
			atlas.close_view()
			return true
		if e is InputEventMouseButton:
			return false
		if e is InputEventKey and e.keycode in [KEY_F, KEY_F6, KEY_T, KEY_Y]:
			return true
	if not is_instance_valid(wheel) or typing or get_tree().paused or leaving.visible or orig.trying:
		return false
	if e is InputEventKey and e.keycode == KEY_ESCAPE and e.pressed and not e.echo:
		if progress.visible:
			if host:
				interrupt(me, "已取消")
			else:
				send(1, ["cancel"])
			return true
		if wheel.visible:
			wheel.hide()
			return true
		if viewer and viewer.opened:
			viewer.close_view()
			return true
		if panel.visible:
			panel.hide()
			return true
	if e is InputEventKey and (e.keycode == KEY_F or e.physical_keycode == KEY_F) and not e.echo:
		if e.pressed:
			if panel.visible:
				panel.hide()
			elif wheel.visible:
				wheel.hide()
			elif not progress.visible and not down_now(me):
				holding = Time.get_ticks_msec()
		elif holding:
			holding = 0
			show_actions(false)
		return true
	if (
		e is InputEventMouseButton
		and e.button_index == MOUSE_BUTTON_LEFT
		and e.pressed
		and not wheel.visible
		and not panel.visible
		and not progress.visible
	):
		if viewer and viewer.opened and viewer.contains_point(e.position):
			return false
		var bounds = load("res://factory/playfield.gd").rect(get_viewport().get_visible_rect().size)
		if not bounds.has_point(e.position) or e.position.y < 112:
			return false
		var point = stage.get_canvas_transform().affine_inverse() * e.position
		var selected = 0
		var dist = 13.
		for j in actors:
			if not states.has(j):
				continue
			var d = actors[j].position.distance_to(point)
			if (
				tags.has(j)
				and tags[j].visible
				and Rect2(Vector2.ZERO, tags[j].size).has_point(
					tags[j].get_global_transform_with_canvas().affine_inverse() * e.position
				)
			):
				selected = j
				break
			if d < dist:
				dist = d
				selected = j
		if selected:
			inspect_id(selected)
			return true
	return false


func allow_action(src, dst, kind, data):
	if at_table(src) or at_table(dst):
		return false
	if in_shadow():
		return (
			in_match_panel()
			and kind in ["equip", "release", "swap", "tune", "outfit"]
			and not protected_action(kind, data)
			and shadow.post.room_pair(shadow, src, dst)
		)
	if is_instance_valid(activities) and src != dst and (activities.racing(src) or activities.racing(dst)):
		return false
	if (
		kind in ["equip", "outfit"]
		and src != dst
		and is_instance_valid(activities)
		and not activities.allow_pair(src, dst)
	):
		return false
	if kind == "release":
		return src != dst
	if src == dst:
		return true
	if kind == "aid" or (kind == "tune" and data[1] < 0):
		return true
	return net.rules[2] == 0 or (net.rules[2] == 1 and down_now(dst))


func submit_action(dst, kind, data):
	if kind == "preset" and not states[me][4].is_empty():
		message("请先取下现有装备，再应用个人预设")
		return
	if (
		typing
		or progress.visible
		or down_now(me)
		or body.hands_bound
		or body.is_worn(&"wrist")
		or not near(me, dst)
	):
		return
	if host:
		begin_channel(me, dst, kind, data)
	else:
		send(1, ["do", dst, kind, data])


func action_note(id, s):
	if id == me:
		message(s)
	else:
		send(id, ["note", s])


func begin_channel(src, dst, kind, data):
	if (
		not dst is int
		or not kind is String
		or not near(src, dst)
		or down_now(src)
		or states[src][3]
		or channels.has(src)
	):
		return
	if kind == "equip":
		if not gear.valid(data, true):
			return
		if gear.cloth_row(data) and dst != me and not net.updated35.has(dst):
			action_note(src, "对方需更新到 0.3.11 才能使用白布口塞")
			return
		if states[dst][10].has(data[0]):
			action_note(src, "该部位已有拘束")
			return
	elif kind == "release":
		if src == dst or not valid_item(data):
			return
		if src != me and not net.updated35.has(src) and data[1] == 16 and data[4] == 0:
			for row in states[dst][4]:
				if row[0] == data[0] and gear.cloth_row(row):
					data = row
		if data not in states[dst][4]:
			return
	elif kind == "swap":
		if not in_match_panel() or not valid_swap(data) or data[0] not in states[dst][4]:
			return
	elif kind == "outfit":
		if not data is int or data < 0 or data >= outfits.size() or not outfit_available(dst, data):
			return
	elif kind == "preset":
		if src != dst or not valid_preset(data) or not states[dst][4].is_empty():
			return
	elif kind == "tune":
		if (
			not data is Array
			or data.size() != 2
			or not data[0] is int
			or not data[1] is int
			or data[1] not in [-1, 1]
			or not states[dst][10].has(data[0])
		):
			return
	elif kind == "aid":
		if src == dst or not down_now(dst):
			return
		if Time.get_ticks_msec() < aid_ready.get(dst, 0):
			action_note(src, "刚刚已接受搀扶，请稍候")
			return
	else:
		return
	if protected_action(kind, data):
		action_note(src, "手臂和口球为对局固定装备")
		return
	if not allow_action(src, dst, kind, data):
		action_note(src, "当前房间规则不允许这项互动")
		return
	if src == dst and kind == "tune":
		check_adjust(src, dst, data[0], data[1])
		return
	var now = Time.get_ticks_msec()
	var ms = {
		"swap": 1150, "equip": 1150, "aid": 1550, "release": 1050, "outfit": 1650, "preset": 1650, "tune": 680
	}[kind]
	var behind = (
		src != dst
		and kind not in ["aid", "release"]
		and not down_now(dst)
		and Vector2.UP.rotated(states[dst][2]).dot(position_of(dst).direction_to(position_of(src))) < -.6
	)
	if behind:
		ms = roundi(ms * .8)
	if skills:
		ms = roundi(ms * skills.interaction_factor(src))
	var note = "更换拘束" if kind == "swap" else "添加拘束"
	if kind == "aid":
		note = "搀扶"
	elif kind == "tune":
		note = "放松" if data[1] < 0 else "勒紧"
	elif kind == "outfit":
		note = "添加" + OUTFIT_NAMES[data]
	elif kind == "preset":
		note = "穿戴个人预设"
	elif kind == "release":
		note = "帮忙解开 · " + label_for_row(data)
	if behind:
		note = "背后接近 · " + note
	channels[src] = [dst, kind, data, now + ms, position_of(src)]
	if src == me:
		start_bar(note, ms)
	else:
		send(src, ["bar", note, ms])
	if src != dst:
		action_note(dst, nickname(src) + " 正在" + note.trim_prefix("背后接近 · "))


func start_bar(note, ms):
	if not note is String or not ms is int:
		return
	progress_label.text = note.left(18) + ("    点取消停止" if touch_ui else "    Esc 取消")
	progress_span = ms
	progress_start = Time.get_ticks_msec()
	progress.value = 0
	progress.show()


func interrupt(src, why):
	if not channels.has(src):
		return
	var c = channels[src]
	channels.erase(src)
	if c[1] == "swap":
		c = [c[0], "equip", c[2][1]]
	var track = why == "" and src != c[0] and c[1] in ["equip", "release", "outfit"]
	if src == me:
		progress.hide()
		if track:
			expect_gear(c[0], c[1], c[2])
	else:
		send(src, ["finish", c[0], c[1], c[2]] if track else ["finish"])
	if why != "":
		action_note(src, why)


func channel_tick(now):
	for id in channels.keys():
		var c = channels[id]
		var dst = c[0]
		if (
			not near(id, dst)
			or down_now(id)
			or states[id][3]
			or c[4].distance_to(position_of(id)) > 14
			or not allow_action(id, dst, c[1], c[2])
		):
			interrupt(id, "互动中断")
			continue
		if (c[1] == "release" and c[2] not in states[dst][4]) or (c[1] == "swap" and c[2][0] not in states[dst][4]):
			interrupt(id, "目标装备已变更")
			continue
		if now < c[3]:
			continue
		interrupt(id, "")
		if c[1] == "swap":
			if dst == me:
				replace_item(id, c[2])
			else:
				send(dst, ["swap", id, c[2]])
		elif c[1] == "equip":
			judge(id, dst, c[2])
		elif c[1] == "release":
			if dst == me:
				apply_release(id, c[2])
			else:
				send(dst, ["release", id, c[2]])
		elif c[1] == "outfit":
			if is_instance_valid(tether):
				tether.expect_bind(id, dst)
			if dst == me:
				apply_outfit(id, c[2])
			else:
				send(dst, ["outfit", id, c[2]])
		elif c[1] == "preset":
			if dst == me:
				apply_preset(c[2])
			else:
				send(dst, ["preset", c[2]])
		elif c[1] == "tune":
			check_adjust(id, dst, c[2][0], c[2][1])
		elif down_now(dst) and now >= aid_ready.get(dst, 0):
			aid_ready[dst] = now + 4000
			if dst == me:
				helped(id)
			else:
				send(dst, ["helped", id])
			action_note(id, "已搀扶 " + nickname(dst) + " · 恢复 25% 体力")


func helped(src):
	if not was_down:
		return
	var p = stage.player
	p.stamina = minf(p.stamina_limit, p.stamina + p.stamina_limit * .25)
	message(nickname(src) + " 搀扶了你，恢复 25% 体力")
	sent = -1000


var coop_btn
var quick_menu
var tether
var hud_allowed = true


func init_controls():
	self_open = button(layer, 0, 68, 90, 36, "自缚" if touch_ui else "F6 自缚", show_actions.bind(true))
	race_btn = button(layer, 0, 68, 98, 36, "比赛" if touch_ui else "F5 比赛", open_race)
	atlas.entry.text = ("地图" if touch_ui else "M 地图")
	toggle.tooltip_text = ("靠近玩家后互动，长按互动打开快捷菜单" if touch_ui else "靠近玩家后互动，长按 F 打开快捷菜单")
	self_open.tooltip_text = "查看道具，选择一键全身搭配"
	race_btn.tooltip_text = "发起单挑、邀请多人或回复邀请"
	info_ping.tooltip_text = "房间人数与网络延迟"
	config_btn = button(layer, 0, 68, 95, 36, "配置" if touch_ui else "F7 配置", open_config)
	admin_btn = button(layer, 0, 68, 108, 36, "管理" if touch_ui else "F8 管理", open_admin)
	coop_btn = button(layer, 0, 68, 95, 36, "协作" if touch_ui else "F9 协作", open_coop)
	config_btn.tooltip_text = "个人装备预设与技能"
	admin_btn.tooltip_text = "房主专属 · 房间活动、发言与装备"
	coop_btn.tooltip_text = "协作、求助和遥控授权"
	for btn in [exitbutton, toggle, self_open, chatkey, race_btn, config_btn, admin_btn, coop_btn]:
		paint_button(btn, false)
	quick_menu = preload("res://multiplayer/room/room_menu.gd").new()
	layer.add_child(quick_menu)
	quick_menu.setup(self)
	body.equipment_changed.connect(refresh_material)
	refresh_material()
	update_controls()


func refresh_material():
	# The v0.02 cut-in reads the currently worn material, even in mixed rooms.
	if not is_instance_valid(body):
		return
	gear.update_material(body)


func gag_enabled():
	return is_instance_valid(steward) and steward.gag_mode


func update_controls():
	if not is_instance_valid(quick_menu):
		return
	self_open.visible = hud_allowed and not quick_menu.mobile
	toggle.visible = hud_allowed and not quick_menu.mobile
	chatkey.visible = hud_allowed
	self_open.disabled = was_down
	toggle.disabled = was_down
	toggle.text = (
		("倒地%d%%" % int(stage.player.stamina * 100. / stage.player.stamina_limit))
		if was_down
		else ("互动" if touch_ui else "F 互动")
	)
	quick_menu.refresh()


func extension_open():
	if dungeon:
		return false
	for view in [quick_menu, tether, steward, loadout, activities, comforts, expedition, shadow, cards]:
		if is_instance_valid(view) and view.opened:
			return true
	return false


func close_extensions():
	if dungeon:
		return
	for view in [quick_menu, tether, steward, loadout, activities, comforts, expedition, shadow, cards]:
		if is_instance_valid(view) and view.opened:
			view.close_view()


func open_extension(view, race = false, arena = false):
	if in_shadow() or at_table(me):
		return
	if (
		not is_instance_valid(view)
		or typing
		or loading
		or leaving.visible
		or orig.trying
		or get_tree().paused
		or home.hooking()
	):
		return
	if view == steward and not host:
		return
	close_extensions()
	if viewer.opened:
		viewer.close_view()
	if atlas.opened:
		atlas.close_view()
	panel.hide()
	wheel.hide()
	holding = 0
	if arena:
		shadow.open_menu(true)
	elif race:
		activities.open_race()
	else:
		view.open_menu()


func open_race():
	if is_instance_valid(expedition) and expedition.active:
		open_extension(expedition)
	else:
		open_extension(activities, true)


func open_config():
	open_extension(loadout)


func open_admin():
	open_extension(steward)


func open_coop():
	open_extension(comforts)


func open_tether():
	if not is_instance_valid(tether) or in_shadow() or loading or dungeon:
		return
	if not tether.following(me):
		open_extension(tether)


func player_joined(id):
	if not host:
		return
	if in_shadow():
		shadow.server.rejoined(id)
		return
	if dungeon:
		if is_instance_valid(expedition):
			expedition.joined(id)
		return
	for mod in [steward, activities, expedition, cards]:
		if is_instance_valid(mod):
			mod.joined(id)


func valid_preset(rows):
	if not rows is Array or rows.is_empty() or rows.size() > slots.size():
		return false
	var seen = {}
	for row in rows:
		if not valid_item(row) or seen.has(row[0]):
			return false
		seen[row[0]] = true
	return true


func apply_preset(rows):
	if not valid_preset(rows) or body.has_bindings() or down_now(me):
		return
	gear.restore(body, rows)
	if body.restraint_count > 0:
		_drain_on_bind()
	refresh_material()
	states[me] = snapshot()
	sent = -1000
	message("已穿戴个人预设")


func host_edit(id, op, data):
	if not host or me != 1 or not states.has(id):
		return
	if at_table(id):
		message("这名玩家正在牌桌中")
		return
	if op not in ["equip", "release", "tune", "replace", "move"]:
		return
	if op == "equip" and gear.cloth_row(data) and id != me and not net.updated35.has(id):
		message("对方需更新到 0.3.11 才能使用白布口塞")
		return
	if op not in ["tune", "move"]:
		interrupt(id, "装备变更")
		for j in channels.keys():
			if channels[j][0] == id:
				interrupt(j, "目标装备变更")
	if id == me:
		apply_admin(op, data)
	else:
		if op == "equip":
			expect_gear(id, "equip", data)
		elif op == "replace" and data is int and data >= 0:
			expect_gear(id, "outfit", data)
		send(id, ["room_admin", op, data])


func host_pose(id, point):
	host_edit(id, "move", point)


func host_outfit(id, index):
	host_edit(id, "replace", index)


func apply_admin(op, data):
	var p = stage.player
	if op == "move":
		if data is Vector2 and data.is_finite() and not was_down:
			p.position = data
			p.velocity = Vector2.ZERO
			stage.camera.reset_smoothing()
		return
	if op == "tune":
		if data is Array and data.size() == 2:
			change_wear(1, data[0], data[1], true)
		return
	if op == "replace":
		if not data is int or data < -1 or data >= outfits.size():
			return
	elif op == "release":
		if not valid_item(data) or data not in snapshot()[4]:
			return
	elif op == "equip":
		if not gear.valid(data, true):
			return
	else:
		return
	if p.escape.target != null:
		p.escape.cancel()
	if op == "replace":
		for key in body._worn.keys():
			if body._worn.has(key):
				body.release_by_ally(key)
		if data >= 0:
			apply_outfit(1, data, true)
	elif op == "release":
		body.release_by_ally(gear.real(body, slots[data[0]]))
	elif op == "equip":
		if not install_fresh(data):
			if host:
				message(gear.last_error)
			else:
				send(1, ["cantfit", 1])
			return
	body.durability_changed.emit()
	refresh_material()
	states[me] = snapshot()
	sent = -1000
	message("房主已更新装备" if op != "replace" or data != -1 else "房主已解除全部装备")


func _mobile_keyboard_top():
	if not DisplayServer.has_feature(DisplayServer.FEATURE_VIRTUAL_KEYBOARD):
		return -1.
	var px = DisplayServer.virtual_keyboard_get_height()
	if px <= 0:
		return -1.
	var view = get_viewport()
	var transform = view.get_screen_transform()
	var top_px = DisplayServer.window_get_size().y - px
	return maxf(0., (top_px - transform.origin.y) / maxf(.001, transform.get_scale().y))


func _mobile_place_form(keyboard_top):
	if not is_instance_valid(panel):
		return
	var screen = get_viewport().get_visible_rect().size
	var rest = (screen.y - panel.size.y * panel.scale.y) * .5
	if keyboard_top < 0.:
		panel.position.y = rest
		return
	var edit = get_viewport().gui_get_focus_owner()
	if not edit is LineEdit or not panel.is_ancestor_of(edit):
		return
	# Keep the active field on screen even when the address/code entries
	# extend below the soft keyboard on short landscape phones.
	var rect = edit.get_global_rect()
	var padding = 16.
	var lowest = keyboard_top - padding - rect.end.y + panel.position.y
	var highest = padding - rect.position.y + panel.position.y
	panel.position.y = maxf(highest, minf(rest, lowest))


func native_trial():
	return is_instance_valid(mobile) and is_instance_valid(mobile.trial) and mobile.trial.shade.is_visible_in_tree()


func _mobile_back():
	if cards_open():
		cards.back()
		return
	if editing_name():
		quick_menu._cancel_name()
		return
	if me and is_instance_valid(stage) and bolt_guard.cancel(stage.player):
		return
	if dungeon and is_instance_valid(expedition):
		expedition.back()
		return
	if not me:
		if is_instance_valid(layer) and form != "" and _mobile_keyboard_top() >= 0.:
			var edit = get_viewport().gui_get_focus_owner()
			if edit is LineEdit:
				edit.release_focus()
			DisplayServer.virtual_keyboard_hide()
			return
		if is_instance_valid(layer) and is_instance_valid(menu):
			back_room()
		return
	if in_shadow():
		if typing:
			close_chat()
		elif is_instance_valid(leaving) and leaving.visible:
			leaving.hide()
		else:
			shadow.back()
		return
	if extension_open():
		close_extensions()
		return
	if not is_instance_valid(leaving) or native_trial() or get_tree().paused or orig.trying:
		return
	if typing:
		close_chat()
		return
	if leaving.visible:
		leaving.hide()
		return
	var e = InputEventKey.new()
	e.keycode = KEY_ESCAPE
	e.pressed = true
	if guard_input(e):
		return
	if not orig.backdrop.visible:
		ask_exit()
