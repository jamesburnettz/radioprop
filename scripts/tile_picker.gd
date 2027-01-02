class_name TilePicker
extends Control
## A little map of the tiles around a place, north up. Click one to add it or to
## take it away again.

signal tile_clicked(cell: Vector2i)

const REACH := 3  ## Tiles shown each way: enough for a row of four that starts at home.
const CELL := Vector2(66, 32)
const GAP := 2.0

var home := Vector2i.ZERO           ## The tile the place is in.
var spot := Vector2(0.5, 0.5)       ## Where in it, 0 to 1 from its north-west corner.
var chosen: Array[Vector2i] = []
var here: Array[Vector2i] = []      ## Already on this computer.
var none: Array[Vector2i] = []      ## USGS has no such tile.
var names := false                  ## Off while coordinates are hidden.
var locked := false                 ## While downloading.

var _over := Vector2i(-1, -1)


func _init() -> void:
	custom_minimum_size = CELL * (REACH * 2 + 1)
	size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	mouse_exited.connect(func() -> void:
		_over = Vector2i(-1, -1)
		queue_redraw())


## The tile at a position, or one far away if there is none.
func cell_under(at: Vector2) -> Vector2i:
	var n := Vector2i((at / CELL).floor())
	if n.x < 0 or n.y < 0 or n.x > REACH * 2 or n.y > REACH * 2:
		return Vector2i(9999, 9999)
	return home + Vector2i(REACH - n.y, n.x - REACH)


func rect_of(cell: Vector2i) -> Rect2:
	return Rect2(Vector2(cell.y - home.y + REACH, home.x - cell.x + REACH) * CELL, CELL - Vector2(GAP, GAP))


func _gui_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion:
		_over = cell_under(event.position)
		queue_redraw()
	elif event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT and not locked:
		var cell := cell_under(event.position)
		if cell.x != 9999:
			tile_clicked.emit(cell)


func _get_tooltip(at: Vector2) -> String:
	var cell := cell_under(at)
	if cell.x == 9999:
		return ""
	if cell in none:
		return "USGS has no elevation here. It may be open sea."
	if cell == home:
		return "Your place is in this tile."
	return ("Click to leave this tile out." if cell in chosen else "Click to add this tile.") + (" Already on this computer." if cell in here else "")


func _draw() -> void:
	var font := get_theme_default_font()
	for row in range(-REACH, REACH + 1):
		for column in range(-REACH, REACH + 1):
			var cell := home + Vector2i(-row, column)
			var r := rect_of(cell)
			var on := cell in chosen
			var color := Color(0.18, 0.5, 0.76) if on else Color(0.31, 0.35, 0.4)
			if cell in none:
				color = Color(0.15, 0.16, 0.18)
			elif cell == _over and not locked:
				color = color.lightened(0.12)
			draw_rect(r, color)
			if cell in none:
				draw_line(r.position, r.end, Color(1, 1, 1, 0.15), 1.0, true)
			if cell in here:
				draw_rect(r.grow(-1.0), Color(0.45, 0.8, 0.5), false, 2.0)
			if names:
				draw_string(font, r.position + Vector2(0, r.size.y * 0.5 + 4.0), UsgsTiles.name_of(cell), HORIZONTAL_ALIGNMENT_CENTER, r.size.x, 12, Color(1, 1, 1, 0.95 if on else 0.5))
	var dot := rect_of(home).position + spot * rect_of(home).size
	draw_circle(dot, 5.0, Color.WHITE)
	draw_circle(dot, 3.5, Color(0.9, 0.2, 0.2))
