class_name UsgsTiles
extends RefCounted
## Names of USGS 3DEP elevation tiles. Each covers one degree by one degree and is
## called after its NORTH-west corner: n34w085 runs from 33 to 34 north. (SRTM
## files use the south-west corner instead.)
##
## A cell is Vector2i(north edge, west edge) in whole degrees, west negative.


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
