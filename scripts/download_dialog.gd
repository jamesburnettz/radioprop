class_name DownloadDialog
extends ConfirmationDialog
## Finds a place by ZIP code or coordinates and downloads its elevation from USGS.
## Nothing is sent until Find is pressed, and then only the names of the tiles.

## The files are ready to load, around this place.
signal tiles_ready(paths: PackedStringArray, lat: float, lon: float)

const DETAILS := ["Standard: a height every 100 ft", "High: a height every 34 ft"]

var open_files := Callable()    ## Set by main.gd: the files of the map on screen.
var hide_gps := true:
	set(v):
		hide_gps = v
		_text.secret = v
		_show_plan()

var _text := LineEdit.new()
var _find: Button
var _detail: OptionButton
var _tiles_note := UiKit.note("Click tiles to add or remove them, up to %d (north is up). A map is a rectangle, so corners fill in by themselves. Green outline: already on this computer." % UsgsTiles.MOST_CELLS)
var _tiles := TilePicker.new()
var _note := UiKit.note()
var _bar := ProgressBar.new()
var _downloader := TileDownloader.new()
var _place := {}                ## Found by the last Find, or empty.
var _plan := {}                 ## What to load: see _make_plan().
var _picked: Array[Vector2i] = []  ## Tiles chosen by clicking. Empty: choose for the user.
var _known := {}                ## Answers from USGS so far: [cell, detail] -> {"size", "tag"}, or {} for no tile.
var _round := 0                 ## Counts lookups, so a late answer is dropped.
var _busy := false              ## Downloading.
var _began := 0
var _began_bytes := -1


func _init() -> void:
	title = "Download terrain"
	dialog_hide_on_ok = false
	add_child(_downloader)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 8)
	box.add_child(UiKit.note("Free elevation data from the US Geological Survey, for the US, Canada and Mexico. It is kept on this computer, so it also works offline afterwards."))
	_text.placeholder_text = "24401   or   38.1496, -79.0717"
	_text.secret = hide_gps
	_text.text_changed.connect(func(_t: String) -> void: _forget_place())
	_text.text_submitted.connect(func(_t: String) -> void: _on_find())
	_find = UiKit.button("Find", _on_find)
	var search := HBoxContainer.new()
	_text.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	search.add_child(_text)
	search.add_child(_find)
	box.add_child(UiKit.row("ZIP or GPS", search))
	_detail = UiKit.options(DETAILS, 0, func(_i: int) -> void: _look_up())
	box.add_child(UiKit.row("Detail", _detail, "High is better for hilly land and for links that only just work. It is a much larger download and only covers the US."))
	box.add_child(_tiles_note)
	_tiles.tile_clicked.connect(_on_tile_clicked)
	box.add_child(_tiles)
	_note.custom_minimum_size = Vector2(480, 60)
	box.add_child(_note)
	_bar.custom_minimum_size.y = 22
	box.add_child(_bar)
	add_child(box)
	confirmed.connect(_on_ok)
	canceled.connect(_stop)
	set_process(false)


## Opens the window. With text, also looks that up.
func open(text: String = "") -> void:
	_text.text = text
	_known = {}
	_forget_place()
	_set_busy(false)
	var current := UsgsTiles.cells_in(open_files.call())
	# To join well, the new part should be as sharp as the map it joins.
	_detail.select(UsgsTiles.Detail.HIGH if current.values().any(func(c: Dictionary) -> bool: return c["detail"] == UsgsTiles.Detail.HIGH) else UsgsTiles.Detail.STANDARD)
	popup_centered(Vector2i(560, 330))
	_text.grab_focus()
	if not text.is_empty():
		_on_find()


func _forget_place() -> void:
	_round += 1
	_downloader.cancel()
	_place = {}
	_plan = {}
	_picked = []
	_show_tiles(false)
	_say("", false)
	_show_plan()


func _on_find() -> void:
	if _busy:
		return
	_forget_place()
	var found := PlaceFinder.find(_text.text)
	if found.has("error"):
		_say(found["error"], true)
		return
	_place = found
	_look_up()


func _show_tiles(on: bool) -> void:
	_tiles.visible = on
	_tiles_note.visible = on
	if visible:
		reset_size.call_deferred()  # back to small when the tiles go
		move_to_center.call_deferred()


func _on_tile_clicked(cell: Vector2i) -> void:
	if _busy or _place.is_empty() or cell in _tiles.none:
		return
	var home := UsgsTiles.cell_at(_place["lat"], _place["lon"])
	if cell == home:
		_say("Your place is in that tile, so it stays.", false)
		return
	var now := UsgsTiles.after_click(_tiles.chosen, cell, home, _place["lat"], _place["lon"])
	if now == _tiles.chosen:
		_say("That would take more than %d tiles. Click a blue one to remove it first." % UsgsTiles.MOST_CELLS, true)
		return
	_picked = now
	_look_up()


## Works out which tiles are needed and asks USGS about those not here yet.
func _look_up() -> void:
	if _place.is_empty() or _busy:
		return
	_round += 1
	var mine := _round
	_downloader.cancel()
	_plan = {}
	_show_plan()
	_say("Asking USGS...", false)
	await get_tree().process_frame  # lets a cancelled lookup finish first
	await get_tree().process_frame
	if mine != _round:
		return
	var plan := await _make_plan()
	if mine != _round:
		return
	if plan.has("error"):
		_say(plan["error"], true)
		return
	_plan = plan
	_show_plan()


## The tiles to start with: the one the place is in, those within 10 miles of it,
## and the map on screen if one map can hold both.
func _suggest(current: Dictionary) -> Array[Vector2i]:
	var cells := UsgsTiles.cells_near(_place["lat"], _place["lon"], UsgsTiles.NEARBY_M)
	var both := cells.duplicate()
	for cell: Vector2i in current:
		if cell not in both:
			both.append(cell)
	both = UsgsTiles.block(both)
	return both if both.size() <= UsgsTiles.MOST_CELLS else cells


## The file that holds a tile, if it is on this computer, or "".
func _path_here(cell: Vector2i, detail: UsgsTiles.Detail, current: Dictionary) -> String:
	if current.has(cell) and current[cell]["detail"] >= detail:
		return current[cell]["path"]
	var kept := UsgsTiles.kept_at(cell, detail)
	return kept if FileAccess.file_exists(kept) else ""


## {"have": paths already here, "get": files for TileDownloader.fetch(),
## "cells", "detail", "left_out": USGS lacks some that were wanted}, or {"error"}.
func _make_plan() -> Dictionary:
	var mine := _round
	var lat: float = _place["lat"]
	var lon: float = _place["lon"]
	var detail := _detail.selected as UsgsTiles.Detail
	var home := UsgsTiles.cell_at(lat, lon)
	var current := UsgsTiles.cells_in(open_files.call())
	var cells := _picked if not _picked.is_empty() else _suggest(current)
	_tiles.home = home
	_tiles.spot = Vector2(lon - home.y, home.x - lat)
	_tiles.chosen = cells
	_tiles.here = []
	_tiles.none = []
	var here := {}
	for row in range(-TilePicker.REACH, TilePicker.REACH + 1):
		for column in range(-TilePicker.REACH, TilePicker.REACH + 1):
			var cell := home + Vector2i(row, column)
			var path := _path_here(cell, detail, current)
			if not path.is_empty():
				here[cell] = path
				_tiles.here.append(cell)
	_mark_missing(detail)
	_tiles.queue_redraw()
	var ask: Array[Vector2i] = []
	for cell in cells:
		if not here.has(cell) and not _known.has([cell, detail]):
			ask.append(cell)
	if not ask.is_empty():
		var answer := await _downloader.look_up(ask, detail)
		if mine != _round:
			return {}
		if answer.has("error"):
			return answer
		for cell in ask:
			_known[[cell, detail]] = answer["found"].get(cell, {})
	var missing: Array[Vector2i] = []
	for cell in cells:
		if not here.has(cell) and _known[[cell, detail]].is_empty():
			missing.append(cell)
	if home in missing:
		_show_tiles(false)
		return {"error": "USGS has no high-detail data there. Choose Standard." if detail == UsgsTiles.Detail.HIGH
				else "USGS has no elevation data there. It may be open sea."}
	if not missing.is_empty():
		cells = UsgsTiles.largest_block(cells, missing, home, lat, lon)
		_tiles.chosen = cells
	_mark_missing(detail)
	_tiles.queue_redraw()
	_show_tiles(true)
	var have: Array[String] = []
	var wanted: Array[Dictionary] = []
	for cell in cells:
		if here.has(cell):
			have.append(here[cell])
		else:
			var f: Dictionary = _known[[cell, detail]]
			wanted.append({"url": UsgsTiles.url(cell, detail), "path": UsgsTiles.kept_at(cell, detail), "size": f["size"], "tag": f["tag"]})
	return {"have": have, "get": wanted, "cells": cells, "detail": detail, "left_out": not missing.is_empty()}


func _mark_missing(detail: UsgsTiles.Detail) -> void:
	for key: Array in _known:
		if key[1] == detail and _known[key].is_empty() and key[0] not in _tiles.none and key[0] not in _tiles.here:
			_tiles.none.append(key[0])


func _bytes() -> int:
	var total := 0
	for f: Dictionary in _plan.get("get", []):
		total += f["size"]
	return total


## Puts the plan in words and sets the button to match.
func _show_plan() -> void:
	var ok := get_ok_button()
	_tiles.names = not hide_gps
	_tiles.queue_redraw()
	ok.disabled = _plan.is_empty() or _busy
	ok.text = "Download"
	if _plan.is_empty() or _busy:
		return
	var wanted: Array = _plan["get"]
	var cells: Array[Vector2i] = _plan["cells"]
	var text := "Found it."
	if not hide_gps:
		text = "Found %s, in USGS tile%s %s." % [Gps.describe(_place["lat"], _place["lon"]), "" if cells.size() == 1 else "s", ", ".join(cells.map(UsgsTiles.name_of))]
	if wanted.is_empty():
		ok.text = "Open"
		text += " Everything needed is already on this computer."
	else:
		ok.text = "Download (%s)" % UsgsTiles.megabytes(_bytes())
		text += " %d file%s to download" % [wanted.size(), "" if wanted.size() == 1 else "s"]
		text += ", %d already here." % _plan["have"].size() if not _plan["have"].is_empty() else "."
	if _plan["left_out"]:
		text += " USGS has no tile for part of that area, so it is left out."
	var feet := UsgsTiles.spacing_ft(cells.size(), _plan["detail"], _place["lat"])
	if feet > UsgsTiles.SPACING_FT[_plan["detail"]] * 1.05:
		text += " To fit in memory, this many high-detail tiles are thinned to a height about every %d ft." % roundi(feet)
	_say(text, false)


func _say(text: String, bad: bool) -> void:
	_note.text = text
	_note.modulate = Color(1.0, 0.7, 0.55) if bad else Color.WHITE


func _set_busy(on: bool) -> void:
	_busy = on
	_bar.visible = on
	_text.editable = not on
	_tiles.locked = on
	for b: BaseButton in [_find, _detail]:
		b.disabled = on
	set_process(on)


func _on_ok() -> void:
	if _busy or _plan.is_empty():
		return
	var plan := _plan
	_began = Time.get_ticks_msec()
	_began_bytes = -1
	_set_busy(true)
	_show_plan()
	var files: Array[Dictionary] = plan["get"]
	var problem := await _downloader.fetch(files) if not files.is_empty() else ""
	_set_busy(false)
	if problem == TileDownloader.CANCELLED:
		return
	_show_plan()
	if not problem.is_empty():
		_say(problem, true)
		return
	hide()
	var paths := PackedStringArray(plan["have"])
	for f in files:
		paths.append(f["path"])
	tiles_ready.emit(paths, _place["lat"], _place["lon"])


func _stop() -> void:
	_round += 1
	_downloader.cancel()


func _process(_delta: float) -> void:
	var total := _bytes()
	if total == 0:
		return
	var done := _downloader.done_bytes
	_bar.value = 100.0 * done / total
	if _began_bytes < 0 and done > 0:  # part of it may have come earlier
		_began_bytes = done
		_began = Time.get_ticks_msec()
	var seconds := (Time.get_ticks_msec() - _began) / 1000.0
	var text := "Downloading: %s of %s." % [UsgsTiles.megabytes(done), UsgsTiles.megabytes(total)]
	if _began_bytes >= 0 and seconds > 3.0 and done > _began_bytes:
		var left := (total - done) * seconds / (done - _began_bytes)
		text += " About %s left." % ("%d seconds" % maxi(ceili(left), 1) if left < 90.0 else "%d minutes" % ceili(left / 60.0))
	_say(text, false)
