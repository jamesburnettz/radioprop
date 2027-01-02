class_name LayersPanel
extends VBoxContainer
## Map layers: boundaries, named places and buildings made from USGS downloads
## by tools/map_layers.py. This box goes on the Terrain tab (open, remove, find a
## place); shown_box goes on the View tab (which layers show).

signal open_chosen(path: String)
signal remove_pressed
signal shown_changed
signal place_action(place: Dictionary, action: StringName)  ## go, pin, person or repeater

const HOW_TO := "Boundaries, fire stations, schools and buildings from the USGS National Map. Download a state's Governmental Unit Boundaries (GeoPackage) and Structures (File GDB) under Boundaries and Structures, then convert them once with tools/map_layers.py. Open the layers.json it makes. See the README."
const MAX_FOUND := 8

var layers: MapLayers
var shown: Array[bool] = []          ## By layer number.
var show_names := true               ## Names of areas on the map.
var solid_buildings := true          ## 3D buildings near the view.
var shown_box := VBoxContainer.new()

var _note := UiKit.note()
var _remove: Button
var _find_box := VBoxContainer.new()
var _search := LineEdit.new()
var _found := VBoxContainer.new()
var _toggles := VBoxContainer.new()
var _names_toggle: CheckButton
var _solid_toggle: CheckButton
var _dialog := FileDialog.new()
var _menu := PopupMenu.new()
var _menu_place := {}


func _ready() -> void:
	add_theme_constant_override("separation", 8)
	var buttons := HBoxContainer.new()
	buttons.add_child(UiKit.button("Open map layers...", func() -> void: _dialog.popup_centered_ratio(0.7),
			"The layers.json made by tools/map_layers.py"))
	_remove = UiKit.button("Remove", func() -> void: remove_pressed.emit())
	buttons.add_child(_remove)
	add_child(buttons)
	add_child(_note)
	_search.placeholder_text = "Find a place by name"
	_search.clear_button_enabled = true
	_search.text_changed.connect(func(_t: String) -> void: _show_found())
	_find_box.add_child(_search)
	_find_box.add_child(_found)
	add_child(_find_box)

	shown_box.add_theme_constant_override("separation", 6)
	UiKit.section(shown_box, "Map layers")
	shown_box.add_child(_toggles)
	_names_toggle = UiKit.toggle("Names of areas", show_names, func(on: bool) -> void:
		show_names = on
		shown_changed.emit())
	shown_box.add_child(_names_toggle)
	_solid_toggle = UiKit.toggle("Solid buildings near the view", solid_buildings, func(on: bool) -> void:
		solid_buildings = on
		shown_changed.emit(), "Within about a mile of where you look, or walk.")
	shown_box.add_child(_solid_toggle)

	_dialog.file_mode = FileDialog.FILE_MODE_OPEN_FILE
	_dialog.access = FileDialog.ACCESS_FILESYSTEM
	_dialog.use_native_dialog = true
	_dialog.filters = PackedStringArray(["layers.json;Map layers"])
	_dialog.file_selected.connect(func(path: String) -> void: open_chosen.emit(path))
	add_child(_dialog)
	_menu.id_pressed.connect(func(id: int) -> void: place_action.emit(_menu_place, [&"go", &"pin", &"person", &"repeater"][id]))
	add_child(_menu)
	show_layers(null, "")


## Shows what is loaded, with a toggle for each layer. note: why there is none,
## or "" for the usual hint.
func show_layers(loaded: MapLayers, note: String, saved_shown: Dictionary = {}) -> void:
	layers = loaded
	shown.clear()
	for child in _toggles.get_children():
		child.queue_free()
	_remove.visible = loaded != null
	_find_box.visible = loaded != null
	shown_box.visible = loaded != null
	if loaded == null:
		_note.text = note if not note.is_empty() else HOW_TO
		_search.text = ""
		_show_found()
		return
	var places := 0
	for k in loaded.layer_count():
		var info := loaded.layer_info(k)
		var on: bool = saved_shown.get(info["id"], info["shown"]) == true
		shown.append(on)
		if info["kind"] != MapLayers.Kind.BUILDINGS:
			places += int(info["on_map"])
		var text := "%s (%s)" % [info["title"], _count(info["on_map"])]
		_toggles.add_child(UiKit.toggle(text, on, func(value: bool) -> void:
			shown[k] = value
			shown_changed.emit()))
	_note.text = "%s: %s and %s on this map." % [loaded.title, _count(places, "place"), _count(loaded.building_count(), "building")]
	if not note.is_empty():
		_note.text += "\n" + note
	_show_found()


func set_note(text: String) -> void:
	_note.text = text


## Settings saved with the app.
func restore_options(names: bool, solid: bool) -> void:
	_names_toggle.button_pressed = names
	_solid_toggle.button_pressed = solid


## Shown or not, by layer id, for saving.
func shown_by_id() -> Dictionary:
	var by_id := {}
	if layers != null:
		for k in shown.size():
			by_id[layers.layer_info(k)["id"]] = shown[k]
	return by_id


func is_shown(kind: MapLayers.Kind) -> bool:
	if layers == null:
		return false
	for k in shown.size():
		if shown[k] and layers.layer_info(k)["kind"] == kind:
			return true
	return false


## The menu for a place clicked on the map. at: in screen pixels, as
## Control.get_screen_position() gives them.
func open_menu(place: Dictionary, at: Vector2) -> void:
	_menu_place = place
	_menu.clear()
	_menu.add_separator(place["name"])
	_menu.add_item("Look here", 0)
	_menu.add_item("Drop GPS pin here", 1)
	_menu.add_item("Put a station here", 2)
	_menu.add_item("Put a repeater here", 3)
	_menu.reset_size()
	_menu.position = Vector2i(at)
	_menu.popup()


func _show_found() -> void:
	for child in _found.get_children():
		child.queue_free()
	if layers == null or _search.text.strip_edges().length() < 2:
		return
	var found := layers.find(_search.text, MAX_FOUND)
	if found.is_empty():
		_found.add_child(UiKit.note("Nothing on this map by that name."))
	for place: Dictionary in found:
		_found.add_child(UiKit.note("%s\n%s" % [place["name"], place["info"] if not place["info"].is_empty() else place["layer_title"]]))
		var buttons := HBoxContainer.new()
		for item: Array in [["Go", &"go"], ["Pin", &"pin"], ["+ Station", &"person"], ["+ Repeater", &"repeater"]]:
			buttons.add_child(UiKit.button(item[0], func() -> void: place_action.emit(place, item[1])))
		_found.add_child(buttons)


static func _count(n: int, what: String = "") -> String:
	var text := thousands(n)
	if what.is_empty():
		return text
	return "%s %s%s" % [text, what, "" if n == 1 else "s"]


## 1234567 as "1,234,567".
static func thousands(n: int) -> String:
	var digits := str(absi(n))
	var out := ""
	while digits.length() > 3:
		out = "," + digits.right(3) + out
		digits = digits.left(digits.length() - 3)
	return ("-" if n < 0 else "") + digits + out
