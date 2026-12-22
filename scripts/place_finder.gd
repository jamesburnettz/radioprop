class_name PlaceFinder
extends RefCounted
## Turns what someone types to find a place, a US ZIP code or GPS coordinates,
## into a latitude and longitude. Works without the internet.

const ZIP_CODES := "res://data/us_zip_codes.txt"  ## From tools/make_zip_codes.py.


## Returns {"lat", "lon", "zip": true or false}, or {"error"}.
static func find(text: String) -> Dictionary:
	text = text.strip_edges()
	if text.is_empty():
		return {"error": "Enter a ZIP code, such as 24401, or coordinates, such as 38.1496, -79.0717"}
	var zip := RegEx.create_from_string("^(\\d{5})(?:-\\d{4})?$").search(text)
	if zip != null:
		return _find_zip(zip.get_string(1))
	if text.is_valid_int():
		return {"error": "A ZIP code has 5 digits."}
	var found := Gps.parse(text)
	if found.has("error"):
		return found
	if not UsgsTiles.may_cover(found["lat"], found["lon"]):
		if UsgsTiles.may_cover(found["lat"], -found["lon"]):
			return {"error": "USGS has no data there. Is a minus sign missing? Longitudes in the US are negative."}
		return {"error": "USGS only has data for the US, Canada, Mexico and the US islands. For other places, open your own file."}
	return {"lat": found["lat"], "lon": found["lon"], "zip": false}


static func _find_zip(zip: String) -> Dictionary:
	var table := FileAccess.get_file_as_string(ZIP_CODES)
	if table.is_empty():
		return {"error": "The ZIP code list is missing from this copy of the app. Use coordinates instead."}
	var at := table.find("\n%s " % zip)
	if at == -1:
		return {"error": "That ZIP code is not on the map. Some are only for PO boxes or one building. Try a ZIP code nearby, or coordinates."}
	var parts := table.substr(at + 1, table.find("\n", at + 1) - at - 1).split(" ")
	return {"lat": parts[1].to_float(), "lon": parts[2].to_float(), "zip": true}
