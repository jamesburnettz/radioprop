extends Node
## Serves files from memory over HTTP on this computer, for testing downloads. It
## knows byte ranges and If-Match, and can be told to misbehave.

var files := {}        ## Path -> PackedByteArray.
var tag := "\"one\""
var fail_next := 0     ## Answers this many requests with error 503.
var hang := false      ## Accepts requests but never answers.
var log: Array[String] = []  ## "GET /path bytes=0-9".
var port := 0

var _server := TCPServer.new()
var _open: Array = []  ## [connection, text received so far, bytes still to send]


func _ready() -> void:
	_server.listen(0, "127.0.0.1")
	port = _server.get_local_port()


func _process(_delta: float) -> void:
	while _server.is_connection_available():
		_open.append([_server.take_connection(), "", PackedByteArray()])
	for c: Array in _open.duplicate():
		var peer: StreamPeerTCP = c[0]
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			_open.erase(c)
		elif not c[2].is_empty():  # bit by bit: the receiver runs on this thread too
			c[2] = c[2].slice(peer.put_partial_data(c[2].slice(0, 1048576))[1])
		elif peer.get_available_bytes() > 0:
			c[1] += peer.get_utf8_string(peer.get_available_bytes())
			if c[1].contains("\r\n\r\n") and not hang:
				c[2] = _answer(c[1])
				c[1] = ""


func _answer(request: String) -> PackedByteArray:
	var lines := request.split("\r\n")
	var path := lines[0].get_slice(" ", 1)
	var named := {}
	for line in lines.slice(1):
		named[line.get_slice(":", 0).to_lower()] = line.substr(line.find(":") + 1).strip_edges()
	log.append(("GET %s %s" % [path, named.get("range", "")]).strip_edges())
	var body := PackedByteArray()
	var status := "200 OK"
	var extra := ""
	if fail_next > 0:
		fail_next -= 1
		status = "503 Busy"
	elif not files.has(path):
		status = "404 Not Found"
	elif named.has("if-match") and named["if-match"] != tag:
		status = "412 Precondition Failed"
	else:
		body = files[path]
		if named.has("range"):
			var ends: PackedStringArray = named["range"].trim_prefix("bytes=").split("-")
			extra = "Content-Range: bytes %s/%d\r\n" % ["-".join(ends), body.size()]
			body = body.slice(int(ends[0]), int(ends[1]) + 1)
			status = "206 Partial Content"
	return ("HTTP/1.1 %s\r\nContent-Length: %d\r\nETag: %s\r\n%sConnection: close\r\n\r\n" % [status, body.size(), tag, extra]).to_utf8_buffer() + body
