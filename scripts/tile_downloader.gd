class_name TileDownloader
extends Node
## Fetches elevation tiles from the USGS server. A file comes in pieces, so one
## that was cut off goes on from where it stopped, even after a restart.

const PIECE := 16 * 1024 * 1024
const TRIES := 4                 ## Per piece, waiting longer each time.
const STALL_S := 30.0            ## Give up on a connection this long without data.
const CANCELLED := "Cancelled."

var done_bytes := 0              ## Of everything fetch() was asked for.
var _turn := 0                   ## cancel() moves it on; work begun in an earlier turn stops.
var _running := {}               ## Request -> its thread.


## The app is closing: threads must end first.
func _exit_tree() -> void:
	cancel()
	for request: Request in _running:
		request.stop = true
		_running[request].wait_to_finish()
	_running.clear()


func cancel() -> void:
	_turn += 1


## Asks how big these tiles are. Returns {"found": {cell: {"size", "tag"}},
## "missing": cells USGS does not have}, or {"error"}.
func look_up(cells: Array[Vector2i], detail: UsgsTiles.Detail) -> Dictionary:
	var turn := _turn
	var found := {}
	var missing: Array[Vector2i] = []
	var answers := {}
	for cell in cells:  # all at once
		_look_up_one(cell, detail, turn, answers)
	while answers.size() < cells.size():
		await get_tree().process_frame
	for cell in cells:
		var r: Dictionary = answers[cell]
		if r.has("error"):
			return r
		var size := int(r["headers"].get("content-range", "").get_slice("/", 1))
		if r["code"] in [403, 404]:
			missing.append(cell)
		elif r["code"] == 206 and size > 0:
			found[cell] = {"size": size, "tag": r["headers"].get("etag", "")}
		else:
			return {"error": "The USGS server answered with an error (%d). Try again later." % r["code"]}
	return {"found": found, "missing": missing}


## Asks for one byte, not HEAD: Godot waits forever for a body after HEAD when the
## file does not exist, because the server announces a chunked one.
func _look_up_one(cell: Vector2i, detail: UsgsTiles.Detail, turn: int, answers: Dictionary) -> void:
	answers[cell] = await _ask(UsgsTiles.url(cell, detail), PackedStringArray(["Range: bytes=0-0"]), turn)


## Downloads files, each {"url", "path", "size", "tag"}. Returns what went wrong, or "".
func fetch(files: Array[Dictionary]) -> String:
	var turn := _turn
	done_bytes = 0
	DirAccess.make_dir_recursive_absolute(UsgsTiles.FOLDER)
	var wanted := 0
	for f in files:
		wanted += f["size"] - _already(_part(f))
	var folder := DirAccess.open(UsgsTiles.FOLDER)
	if folder == null:
		return "Could not make a folder for the download."
	var room := folder.get_space_left()
	if room > 0 and room < wanted + 50000000:
		return "Not enough disk space: %s needed, %s free." % [UsgsTiles.megabytes(wanted), UsgsTiles.megabytes(room)]
	var before := 0
	for f in files:
		var problem := await _fetch_one(f, before, turn)
		if not problem.is_empty():
			return problem
		before += f["size"]
	done_bytes = before
	return ""


## The name holds the server's tag for this edition of the file, so pieces of two
## editions never mix.
static func _part(f: Dictionary) -> String:
	return "%s.%s.part" % [f["path"], str(f["tag"]).md5_text().left(8)]


static func _already(path: String) -> int:
	return FileAccess.get_size(path) if FileAccess.file_exists(path) else 0


func _fetch_one(f: Dictionary, before: int, turn: int) -> String:
	var part := _part(f)
	var size: int = f["size"]
	for other in DirAccess.get_files_at(UsgsTiles.FOLDER):  # pieces of an older edition
		if other.begins_with(f["path"].get_file()) and other.ends_with(".part") and other != part.get_file():
			DirAccess.remove_absolute(UsgsTiles.FOLDER.path_join(other))
	if _already(part) > size:
		DirAccess.remove_absolute(part)
	var file := FileAccess.open(part, FileAccess.READ_WRITE if FileAccess.file_exists(part) else FileAccess.WRITE)
	if file == null:
		return "Could not write the download to disk."
	file.seek_end()
	var have := file.get_length()
	var tries := 0
	while have < size:
		done_bytes = before + have
		var last := mini(have + PIECE, size) - 1
		var headers := PackedStringArray(["Range: bytes=%d-%d" % [have, last]])
		if not str(f["tag"]).is_empty():
			headers.append("If-Match: %s" % f["tag"])
		var r := await _ask(f["url"], headers, turn, before + have)
		if turn != _turn:
			return CANCELLED
		if r.get("code") == 412:
			return "USGS has just replaced that file. Press Find again to get the new one."
		if r.get("code") == 206 and r["body"].size() == last - have + 1:
			if not file.store_buffer(r["body"]):
				return "Could not write the download to disk. Is it full?"
			file.flush()
			have += r["body"].size()
			tries = 0
			continue
		tries += 1
		if tries >= TRIES:
			return "%s What has arrived is kept: try again to carry on from there." % _why(r)
		await get_tree().create_timer(pow(2.0, tries - 1)).timeout
		if turn != _turn:
			return CANCELLED
	file.close()
	var seen := DemImport.inspect(PackedStringArray([part]))
	if seen.has("error"):
		DirAccess.remove_absolute(part)
		return "The downloaded file could not be read. Try again."
	if DirAccess.rename_absolute(part, f["path"]) != OK:
		return "Could not save the downloaded file."
	return ""


static func _why(r: Dictionary) -> String:
	if r.has("error"):
		return r["error"]
	return "The connection to the USGS server was cut off." if r["code"] == 206 else "The USGS server answered with an error (%d)." % r["code"]


## One request. Returns {"code", "headers", "body"}, or {"error"}. While it runs,
## done_bytes counts up from base, unless that is negative.
func _ask(url: String, headers: PackedStringArray, turn: int, base := -1) -> Dictionary:
	var request := Request.new()
	var thread := Thread.new()
	thread.start(request.run.bind(url, headers))
	_running[request] = thread
	while thread.is_alive():
		await get_tree().process_frame
		if turn != _turn:
			request.stop = true
		elif base >= 0:
			done_bytes = base + request.bytes
	thread.wait_to_finish()
	_running.erase(request)
	return {"error": CANCELLED} if turn != _turn else request.answer


## Runs on its own thread, so that the speed does not depend on the frame rate.
## Godot's HTTPRequest can do that too, but then cancelling freezes the app for as
## long as the server stays silent. This one never waits on the connection.
class Request:
	var stop := false  ## Set from outside to give up.
	var bytes := 0     ## Received so far.
	var answer := {}

	func run(url: String, headers: PackedStringArray) -> void:
		var secure := url.begins_with("https://")
		var rest := url.get_slice("://", 1)
		var host := rest.get_slice("/", 0)
		var port := int(host.get_slice(":", 1)) if ":" in host else -1
		var http := HTTPClient.new()
		http.read_chunk_size = 262144
		answer = {"error": "Could not reach the USGS server. Check your internet connection."}
		if http.connect_to_host(host.get_slice(":", 0), port, TLSOptions.client() if secure else null) != OK:
			return
		var body: Array[PackedByteArray] = []
		var asked := false
		var heard := Time.get_ticks_msec()
		while not stop:
			http.poll()
			var status := http.get_status()
			match status:
				HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING, HTTPClient.STATUS_REQUESTING:
					OS.delay_msec(2)
				HTTPClient.STATUS_CONNECTED when not asked:
					asked = true
					if http.request(HTTPClient.METHOD_GET, rest.substr(rest.find("/")), headers) != OK:
						return
				HTTPClient.STATUS_BODY:
					var piece := http.read_response_body_chunk()
					if piece.is_empty():
						OS.delay_msec(1)
					else:
						body.append(piece)
						bytes += piece.size()
						heard = Time.get_ticks_msec()
				_:  # finished, or the connection failed; the caller checks the length
					if http.has_response():
						_finish(http, body)
					return
			if Time.get_ticks_msec() - heard > STALL_S * 1000.0:
				answer = {"error": "The connection to the USGS server stopped."}
				return

	func _finish(http: HTTPClient, pieces: Array[PackedByteArray]) -> void:
		var named := {}
		var lines := http.get_response_headers_as_dictionary()
		for key: String in lines:
			named[key.to_lower()] = str(lines[key])
		var body := PackedByteArray()
		for piece in pieces:
			body.append_array(piece)
		answer = {"code": http.get_response_code(), "headers": named, "body": body}
