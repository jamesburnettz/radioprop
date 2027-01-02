class_name UsgsTiles
extends RefCounted
## Names of USGS 3DEP elevation tiles. Each covers one degree by one degree and is
## called after its NORTH-west corner: n34w085 runs from 33 to 34 north. (SRTM
## files use the south-west corner instead.)
##
## A cell is Vector2i(north edge, west edge) in whole degrees, west negative.

enum Detail { STANDARD, HIGH }  ## 1 arc-second (100 ft) and 1/3 arc-second (34 ft).

const MOST_CELLS := 4           ## More than this would be thinned out too much.
const NEARBY_M := 10.0 * Units.METERS_PER_MILE  ## Tiles this close to a place are worth having too.
const FOLDER := "user://tiles"
const SERIES: Array[String] = ["1", "13"]
const SPACING_FT: Array[float] = [101.0, 34.0]
const MOST_SAMPLES := 120.0e6   ## kMaxSamples in native/src/model.hpp: more are thinned out.

## The folder the newest tiles are in. The tests put their own server here.
static var server := "https://prd-tnm.s3.amazonaws.com/StagedProducts/Elevation"


static func cell_at(lat: float, lon: float) -> Vector2i:
	return Vector2i(floori(lat) + 1, floori(lon))


## Such as "n34w085".
static func name_of(cell: Vector2i) -> String:
	return "%s%02d%s%03d" % ["n" if cell.x >= 0 else "s", absi(cell.x), "e" if cell.y >= 0 else "w", absi(cell.y)]


## Roughly where USGS has tiles: North America, Hawaii and the US islands in the
## Pacific. Only a hint: plenty of tiles inside it are open sea.
static func may_cover(lat: float, lon: float) -> bool:
	if lat >= 14.0 and lat <= 84.0 and lon >= -180.0 and lon <= -52.0:
		return true
	if lat >= 50.0 and lat <= 55.0 and lon >= 170.0:  # the far Aleutians
		return true
	return (lat >= 5.0 and lat <= 16.0 and lon >= 134.0 and lon <= 164.0) or (lat >= -15.0 and lat <= -14.0 and lon >= -171.0 and lon <= -169.0)


## How far a spot is past the edges of a map of this size, in words: "2.5 mi
## north". x is meters east of the center, z meters south.
static func how_far_off(at: Vector2, size: Vector2) -> String:
	var half := size * 0.5
	var past := Vector2(maxf(absf(at.x) - half.x, 0.0), maxf(absf(at.y) - half.y, 0.0))
	var way := ""
	if past.y > 0.0:
		way = "south" if at.y > 0.0 else "north"
	if past.x > 0.0:
		way += "east" if at.x > 0.0 else "west"
	return "%s %s" % [Units.distance(past.length()), way]


static func file_name(cell: Vector2i, detail: Detail) -> String:
	return "USGS_%s_%s.tif" % [SERIES[detail], name_of(cell)]


static func url(cell: Vector2i, detail: Detail) -> String:
	return "%s/%s/TIFF/current/%s/%s" % [server, SERIES[detail], name_of(cell), file_name(cell, detail)]


## Where a downloaded tile is kept.
static func kept_at(cell: Vector2i, detail: Detail) -> String:
	return FOLDER.path_join(file_name(cell, detail))


## The tile a place is in, then any others within so many meters of it.
static func cells_near(lat: float, lon: float, within_m: float) -> Array[Vector2i]:
	var cells: Array[Vector2i] = [cell_at(lat, lon)]
	var up := within_m / 111000.0
	var across := up / maxf(cos(deg_to_rad(lat)), 0.05)
	for step: Vector2 in [Vector2(up, 0), Vector2(-up, 0), Vector2(0, across), Vector2(0, -across),
			Vector2(up, across), Vector2(up, -across), Vector2(-up, across), Vector2(-up, -across)]:
		var cell := cell_at(lat + step.x, lon + step.y)
		if cell not in cells:
			cells.append(cell)
	return cells


## The smallest full rectangle around these cells. A map is a rectangle, so an
## L-shaped set would leave a hole.
static func block(cells: Array[Vector2i]) -> Array[Vector2i]:
	var lo := cells[0]
	var hi := cells[0]
	for c in cells:
		lo = lo.min(c)
		hi = hi.max(c)
	var out: Array[Vector2i] = []
	for north in range(hi.x, lo.x - 1, -1):
		for west in range(lo.y, hi.y + 1):
			out.append(Vector2i(north, west))
	return out


## The largest full rectangle that holds "home" and leaves out the missing cells
## (open sea has no tiles). Among equals, the one whose far edges are farthest
## from the place.
static func largest_block(cells: Array[Vector2i], missing: Array[Vector2i], home: Vector2i, lat: float, lon: float) -> Array[Vector2i]:
	var best: Array[Vector2i] = [home]
	var best_room := -1.0
	for a in cells:
		for b in cells:
			var tried := block([a, b])
			if home not in tried or tried.any(func(c: Vector2i) -> bool: return c in missing or c not in cells):
				continue
			var north := float(maxi(a.x, b.x))
			var south := float(mini(a.x, b.x) - 1)
			var west := float(mini(a.y, b.y))
			var east := float(maxi(a.y, b.y) + 1)
			var shrink := cos(deg_to_rad(lat))
			var room := minf(minf(north - lat, lat - south), minf(lon - west, east - lon) * shrink)
			if tried.size() > best.size() or (tried.size() == best.size() and room > best_room):
				best = tried
				best_room = room
	return best


## The tiles to have after clicking one: a new one joins, along with any others
## that make the map a full rectangle, and a chosen one goes. The one with the
## place in it always stays. Unchanged if it would take more than MOST_CELLS.
static func after_click(chosen: Array[Vector2i], clicked: Vector2i, home: Vector2i, lat: float, lon: float) -> Array[Vector2i]:
	if clicked == home:
		return chosen
	if clicked in chosen:
		return largest_block(chosen, [clicked], home, lat, lon)
	var more := block(chosen + ([clicked] as Array[Vector2i]))
	return more if more.size() <= MOST_CELLS else chosen


## About how far apart the heights are in a map of so many tiles, in feet.
static func spacing_ft(count: int, detail: Detail, lat: float) -> float:
	var across := 364800.0 / SPACING_FT[detail]  # feet in a degree
	return SPACING_FT[detail] * sqrt(maxf(count * across * across * cos(deg_to_rad(lat)) / MOST_SAMPLES, 1.0))


## Which cells these files hold, going by their names: cell -> {path, detail}.
## Empty if any of them is not a USGS tile with its own name.
static func cells_in(paths: Array) -> Dictionary:
	var pattern := RegEx.create_from_string("^USGS_(1|13)_([ns])(\\d{2})([ew])(\\d{3})[_.]")
	var out := {}
	for path: String in paths:
		var m := pattern.search(path.get_file())
		if m == null or not FileAccess.file_exists(path):
			return {}
		var cell := Vector2i(int(m.get_string(3)) * (1 if m.get_string(2) == "n" else -1), int(m.get_string(5)) * (1 if m.get_string(4) == "e" else -1))
		out[cell] = {"path": path, "detail": SERIES.find(m.get_string(1))}
	return out


## Downloaded files, and how many bytes they take up.
static func kept() -> Dictionary:
	var bytes := 0
	var files := DirAccess.get_files_at(FOLDER) if DirAccess.dir_exists_absolute(FOLDER) else PackedStringArray()
	for f in files:
		bytes += FileAccess.get_size(FOLDER.path_join(f))
	return {"count": files.size(), "bytes": bytes}


## Deletes downloaded tiles, finished or not, except those the open map uses.
static func delete_kept(in_use: Array) -> void:
	if not DirAccess.dir_exists_absolute(FOLDER):
		return
	for f in DirAccess.get_files_at(FOLDER):
		if FOLDER.path_join(f) not in in_use:
			DirAccess.remove_absolute(FOLDER.path_join(f))


static func megabytes(bytes: int) -> String:
	return "%.1f GB" % (bytes / 1e9) if bytes >= 1000000000 else "%d MB" % ceili(bytes / 1e6)
