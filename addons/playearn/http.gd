extends Node

signal stopping

const TIMEOUT_SECONDS := 30.0
const MAX_REQUESTS := 8
const MAX_RESPONSE_BYTES := 524288
const MAX_REDIRECTS := 0

class Completion extends RefCounted:
	signal finished
	var result: Dictionary

	func resolve(value: Dictionary) -> void:
		result = value
		finished.emit()

var _requests: Dictionary = {}
var _waits: Dictionary = {}
var _crypto := Crypto.new()

func send(url: String, method: String, headers: Dictionary, body: Variant) -> Dictionary:
	if _requests.size() >= MAX_REQUESTS:
		return {"status": 0, "code": "busy"}
	var request := HTTPRequest.new()
	request.timeout = TIMEOUT_SECONDS
	request.body_size_limit = MAX_RESPONSE_BYTES
	request.max_redirects = MAX_REDIRECTS
	add_child(request)
	var completion := Completion.new()
	_requests[request] = completion
	request.request_completed.connect(_complete.bind(request), CONNECT_ONE_SHOT)
	var lines := PackedStringArray()
	for key in headers:
		lines.append("%s: %s" % [key, headers[key]])
	var verb := HTTPClient.METHOD_GET if method == "GET" else HTTPClient.METHOD_POST
	var payload := "" if body == null else JSON.stringify(body, "", true, true)
	if request.request(url, lines, verb, payload) != OK:
		_requests.erase(request)
		request.queue_free()
		return {"status": 0, "code": "network_error"}
	await completion.finished
	return completion.result

func wait(seconds: float) -> void:
	var timer := get_tree().create_timer(seconds, true, false, true)
	var completion := Completion.new()
	_waits[timer] = completion
	timer.timeout.connect(_finish_wait.bind(timer), CONNECT_ONE_SHOT)
	await completion.finished

func _exit_tree() -> void:
	stopping.emit()
	cancel()

func cancel() -> void:
	var requests := _requests.duplicate()
	var waits := _waits.duplicate()
	_requests.clear()
	_waits.clear()
	for request in requests:
		request.cancel_request()
		request.queue_free()
		requests[request].resolve({"status": 0, "code": "invalid_session_state"})
	for timer in waits:
		waits[timer].resolve({})

func uuid7() -> String:
	var bytes := _crypto.generate_random_bytes(16)
	var ms := int(Time.get_unix_time_from_system() * 1000.0)
	for index in range(5, -1, -1):
		bytes[index] = ms & 255
		ms >>= 8
	bytes[6] = (bytes[6] & 15) | 112
	bytes[8] = (bytes[8] & 63) | 128
	var hex := bytes.hex_encode()
	return "%s-%s-%s-%s-%s" % [hex.substr(0, 8), hex.substr(8, 4), hex.substr(12, 4), hex.substr(16, 4), hex.substr(20)]

func traceparent() -> String:
	return "00-%s-%s-01" % [_crypto.generate_random_bytes(16).hex_encode(), _crypto.generate_random_bytes(8).hex_encode()]

func _finish_wait(timer: SceneTreeTimer) -> void:
	var completion: Completion = _waits.get(timer)
	_waits.erase(timer)
	if completion != null:
		completion.resolve({})

func _complete(result: int, status: int, headers: PackedStringArray, body: PackedByteArray, request: HTTPRequest) -> void:
	var completion: Completion = _requests.get(request)
	_requests.erase(request)
	request.queue_free()
	if completion == null:
		return
	if result != HTTPRequest.RESULT_SUCCESS:
		completion.resolve({"status": 0, "code": "network_error"})
		return
	var fields := {}
	for line in headers:
		var parts := line.split(":", true, 1)
		if parts.size() == 2:
			fields[parts[0].to_lower()] = parts[1].strip_edges()
	var content: Variant = null if body.is_empty() else JSON.parse_string(body.get_string_from_utf8())
	completion.resolve({"status": status, "headers": fields, "body": content})
