extends Node

const Transport := preload("http.gd")
const VERSION := "0.1.0"
const DEFAULT_API := "https://api.playearn.dev"
const MAX_BATCH := 50
const MAX_QUEUE := 500
const MAX_NAME_LENGTH := 100
const MAX_PROPERTIES_BYTES := 8192
const MAX_PROPERTY_DEPTH := 32
const MAX_SAVED_BYTES := 262144
const RETRY_CAP := 30.0
const DEFAULT_ATTEMPTS := 8
const DEFAULT_FLUSH_AT := 20
const DEFAULT_FLUSH_INTERVAL := 10.0
const EVENTS := "/v1/sdk/events"
const CAPTURE_EVENTS := "/v1/sdk/capture/events"

var _http := Transport.new()
var _timer: Timer
var _key := ""
var _base_url := DEFAULT_API
var _mode := ""
var _client := ""
var _flush_at := DEFAULT_FLUSH_AT
var _attempts := DEFAULT_ATTEMPTS
var _retry_base := 0.5
var _debug := false
var _persist := true
var _queue_directory := "user://"
var _session: Dictionary = {}
var _capture := ""
var _poll_token := ""
var _poll_interval := 0.0
var _poll_deadline := 0
var _queue: Array = []
var _batch: Dictionary = {}
var _flush: Transport.Completion
var _refresh: Transport.Completion
var _control := false
var _enabled := true
var _stopped := false
var _closed := false
var _generation := 0
var _save_scheduled := false

func start(options: Dictionary) -> Dictionary:
	if _timer != null or _closed or not is_inside_tree():
		return _error("invalid_session_state")
	var key := str(options.get("publishable_key", ""))
	var mode := str(options.get("mode", "linked"))
	var url := str(options.get("api_base_url", DEFAULT_API)).strip_edges().trim_suffix("/")
	if not key.begins_with("pe_pk_") or key.contains("\n") or key.contains("\r") or (mode == "capture" and not key.begins_with("pe_pk_test_")):
		return _error("invalid_key")
	if not mode in ["linked", "capture", "legacy"]:
		return _error("invalid_mode")
	var origin := RegEx.create_from_string("^https://[^/?#@\\s]+$|^http://(localhost|127[.]0[.]0[.]1):[0-9]{1,5}$")
	if origin.search(url) == null:
		return _error("invalid_url")
	var version := str(options.get("client_version", VERSION))
	if RegEx.create_from_string("^[0-9]+[.][0-9]+[.][0-9]+$").search(version) == null:
		return _error("invalid_version")
	_key = key
	_mode = mode
	_base_url = url
	_client = "godot/%s; platform=%s" % [version, OS.get_name().to_lower()]
	_flush_at = clampi(int(options.get("flush_at", DEFAULT_FLUSH_AT)), 1, MAX_BATCH)
	_attempts = clampi(int(options.get("max_attempts", DEFAULT_ATTEMPTS)), 1, DEFAULT_ATTEMPTS)
	_retry_base = clampf(float(options.get("retry_base", 0.5)), 0.01, RETRY_CAP)
	_debug = bool(options.get("debug", false))
	_persist = bool(options.get("persist_queue", true))
	_queue_directory = str(options.get("queue_directory", "user://"))
	_http.process_mode = Node.PROCESS_MODE_ALWAYS
	_http.stopping.connect(shutdown)
	add_child(_http)
	_timer = Timer.new()
	_timer.ignore_time_scale = true
	_timer.process_mode = Node.PROCESS_MODE_ALWAYS
	add_child(_timer)
	_timer.timeout.connect(_background_flush)
	_timer.start(maxf(0.1, float(options.get("flush_interval", DEFAULT_FLUSH_INTERVAL))))
	if mode == "legacy":
		return await _guest(_generation)
	return {"ok": true}

func player_id() -> String:
	return _session.get("playerId", "")

func begin_sign_in() -> Dictionary:
	if not _active() or _mode != "linked" or _control or not _session.is_empty():
		return _error("invalid_session_state")
	_control = true
	var generation := _generation
	var response := await _send("/v1/sdk/sign-in", generation, {"PlayEarn-Key": _key}, null, {}, "POST", 1)
	if generation != _generation:
		return _error("invalid_session_state")
	_control = false
	_poll_token = ""
	if not response.ok:
		return response
	var body: Dictionary = response.value
	var code := str(body.get("code", ""))
	var url := str(body.get("verificationUrl", ""))
	_poll_token = str(body.get("pollToken", ""))
	_poll_interval = maxf(1.0, float(body.get("intervalSeconds", 3)))
	var expiry := str(body.get("expiresAt", "")).trim_suffix("Z").get_slice(".", 0)
	if code.is_empty() or url.is_empty() or _poll_token.is_empty() or expiry.is_empty():
		_poll_token = ""
		return _error("invalid_response")
	_poll_deadline = Time.get_ticks_msec() + maxi(0, int((Time.get_unix_time_from_datetime_string(expiry) - Time.get_unix_time_from_system()) * 1000.0))
	return {"ok": true, "value": {"code": code, "verificationUrl": url, "intervalSeconds": _poll_interval, "expiresAt": body.get("expiresAt")}}

func complete_sign_in() -> Dictionary:
	if not _active() or _poll_token.is_empty() or _control:
		return _error("invalid_session_state")
	_control = true
	var generation := _generation
	var delay := _poll_interval
	while generation == _generation and Time.get_ticks_msec() < _poll_deadline and _active():
		var remaining := float(_poll_deadline - Time.get_ticks_msec()) / 1000.0
		await _http.wait(minf(delay, remaining))
		if generation != _generation:
			return _error("invalid_session_state")
		if Time.get_ticks_msec() >= _poll_deadline:
			break
		var response := await _send("/v1/sdk/sign-in/poll", generation, _bearer(_poll_token), null, {}, "POST", 1)
		if generation != _generation:
			return _error("invalid_session_state")
		if response.ok:
			_control = false
			_poll_token = ""
			if not _set_session(response.value, false):
				return _error("invalid_response")
			_restore()
			_background_flush.call_deferred()
			return {"ok": true, "value": player_id()}
		if response.code == "authorization_pending":
			continue
		if _retryable(response.status):
			delay = maxf(minf(RETRY_CAP, delay * 2), response.get("retry_after", 0.0))
			continue
		_control = false
		_poll_token = ""
		return response
	_control = false
	_poll_token = ""
	return _error("expired_token")

func cancel_sign_in() -> void:
	if not _poll_token.is_empty() or (_control and _mode == "linked" and _session.is_empty()):
		_poll_token = ""
		_invalidate()

func sign_out() -> Dictionary:
	if _mode != "linked" or _control:
		return _error("invalid_session_state")
	var token: String = _session.get("refreshToken", "")
	_erase_save()
	_session.clear()
	_poll_token = ""
	_clear_events()
	_invalidate()
	if token.is_empty():
		return {"ok": true}
	_control = true
	var generation := _generation
	var response := await _send("/v1/sdk/sign-out", generation, {}, {"refreshToken": token}, {}, "POST", 1)
	if generation == _generation:
		_control = false
	return response

func start_test_capture(code: String) -> Dictionary:
	if not _active() or _mode != "capture" or _control or not _capture.is_empty():
		return _error("invalid_session_state")
	if code.length() != 16 or not code.is_valid_hex_number(false):
		return _error("invalid_code")
	_control = true
	var generation := _generation
	var response := await _send("/v1/sdk/capture/pair", generation, {"PlayEarn-Key": _key}, {"code": code}, {}, "POST", 1)
	if generation != _generation:
		return _error("invalid_session_state")
	_control = false
	if not response.ok:
		return response
	var body: Dictionary = response.value
	_capture = str(body.get("accessToken", ""))
	if _capture.is_empty() or not body.has("runId"):
		_capture = ""
		return _error("invalid_response")
	return {"ok": true, "value": body.runId}

func stop_test_capture() -> void:
	if _mode == "capture":
		_capture = ""
		_clear_events()
		_invalidate()

func track(event_name: Variant, properties: Variant = null) -> String:
	if not _can_track():
		return ""
	if not event_name is String or event_name.is_empty() or event_name.length() > MAX_NAME_LENGTH:
		_log("dropped an event with an invalid name length")
		return ""
	var event := {"name": event_name, "schemaVersion": 1}
	if properties != null:
		if not properties is Dictionary or not _json_value(properties, 0):
			_log("dropped unwritable event properties")
			return ""
		var encoded := JSON.stringify(properties, "", true, true)
		if encoded.to_utf8_buffer().size() > MAX_PROPERTIES_BYTES:
			_log("dropped event properties over the size limit")
			return ""
		event.properties = properties.duplicate(true)
	var id := _http.uuid7()
	event.id = id
	if _queue.size() + _batch.get("events", []).size() >= MAX_QUEUE:
		_queue.pop_front()
	_queue.append(event)
	_save_later()
	if _queue.size() == _flush_at and _flush == null:
		_background_flush.call_deferred()
	return id

func flush() -> Dictionary:
	if not _active():
		return _error("disabled")
	if _flush != null:
		var running := _flush
		await running.finished
		return running.result
	if not _can_track() or (_queue.is_empty() and _batch.is_empty()):
		return {"ok": true, "value": []}
	var generation := _generation
	var completion := Transport.Completion.new()
	_flush = completion
	var result := await _drain(generation)
	if _flush == completion:
		_flush = null
	completion.resolve(result)
	return result

func rewards() -> Dictionary:
	return await _authed("/v1/sdk/players/me/rewards", _generation, null, {}, "GET")

func portal_link() -> Dictionary:
	return await _authed("/v1/sdk/players/handoff", _generation)

func spend_points(amount: String, idempotency_key: String, reason := "") -> Dictionary:
	return await _authed("/v1/sdk/points/spend", _generation, {"amount": amount, "reason": reason, "idempotencyKey": idempotency_key})

func set_enabled(enabled: bool) -> void:
	if _enabled == enabled:
		return
	_enabled = enabled
	if not enabled:
		_erase_all_saves()
		_poll_token = ""
		_clear_events()
		_invalidate()

func shutdown() -> void:
	if _closed:
		return
	_save()
	_closed = true
	if _timer != null:
		_timer.stop()
	_session.clear()
	_capture = ""
	_poll_token = ""
	_clear_events()
	_invalidate()

func _notification(what: int) -> void:
	if what in [NOTIFICATION_APPLICATION_PAUSED, NOTIFICATION_APPLICATION_FOCUS_OUT, NOTIFICATION_WM_CLOSE_REQUEST]:
		_save()

func _exit_tree() -> void:
	shutdown()

func _drain(generation: int) -> Dictionary:
	var results := []
	while not _queue.is_empty() or not _batch.is_empty():
		if _batch.is_empty():
			var count := mini(_flush_at, _queue.size())
			_batch = {"events": _queue.slice(0, count), "delivery": {"id": _http.uuid7(), "attempts": 0}}
			_queue = _queue.slice(count)
		var events: Array = _batch.events
		var delivery: Dictionary = _batch.delivery
		var payload := {"events": events}
		var response: Dictionary
		var delay := float(delivery.get("retry_at", 0)) - Time.get_ticks_msec() / 1000.0
		if delay > 0:
			await _http.wait(delay)
		if generation != _generation:
			return _error("invalid_session_state")
		if _mode == "capture":
			response = await _send(CAPTURE_EVENTS, generation, _bearer(_capture), payload, delivery)
		else:
			response = await _authed(EVENTS, generation, payload, delivery)
		if generation != _generation:
			return _error("invalid_session_state")
		if not response.ok:
			if response.status == 401 and _mode == "capture":
				stop_test_capture()
			elif not (_retryable(response.status) or response.status == 426):
				_batch = {}
			_save_later()
			return response
		var acknowledgements: Variant = response.value.get("results") if response.value is Dictionary else null
		if not _acknowledges(acknowledgements, events):
			_save_later()
			return _error("invalid_response")
		results.append_array(acknowledgements)
		var retry := []
		for index in events.size():
			if acknowledgements[index].status == "retry":
				retry.append(events[index])
		_batch = {}
		if not retry.is_empty():
			_batch = {"events": retry, "delivery": delivery}
			_save_later()
			return {"ok": true, "value": results}
		_save_later()
	return {"ok": true, "value": results}

func _authed(path: String, generation: int, body: Variant = null, delivery: Dictionary = {}, method := "POST") -> Dictionary:
	if not _active():
		return _error("disabled")
	if _session.is_empty():
		return _error("unauthorized", 401)
	if delivery.is_empty():
		delivery = {"id": _http.uuid7(), "attempts": 0}
	var access: String = _session.accessToken
	var response := await _send(path, generation, _bearer(access), body, delivery, method)
	if generation != _generation:
		return _error("invalid_session_state")
	if response.ok or response.status != 401:
		return response
	if _session.get("accessToken") == access:
		var refresh := await _refresh_session(generation)
		if not refresh.ok:
			return refresh
	if generation != _generation or _session.is_empty():
		return _error("invalid_session_state")
	return await _send(path, generation, _bearer(_session.accessToken), body, delivery, method)

func _refresh_session(generation: int) -> Dictionary:
	if _refresh != null:
		var running := _refresh
		await running.finished
		return running.result
	var completion := Transport.Completion.new()
	_refresh = completion
	var response := await _send("/v1/sdk/sessions/refresh", generation, {}, {"refreshToken": _session.refreshToken}, {}, "POST", 1)
	if generation == _generation:
		if response.ok:
			if not _set_session(response.value, _mode == "legacy"):
				response = _error("invalid_response")
		elif response.status == 401:
			_save()
			_session.clear()
			if _mode == "legacy":
				response = await _guest(generation)
			else:
				_clear_events()
	if _refresh == completion:
		_refresh = null
	completion.resolve(response)
	return response

func _guest(generation: int) -> Dictionary:
	var response := await _send("/v1/sdk/players/guest", generation, {"PlayEarn-Key": _key}, null, {}, "POST", 1)
	if response.ok and not _set_session(response.value, true):
		return _error("invalid_response")
	return response if not response.ok else {"ok": true}

func _set_session(body: Variant, guest: bool) -> bool:
	if not body is Dictionary or not body.get("tokens") is Dictionary:
		return false
	var tokens: Dictionary = body.tokens
	var id := str(body.get("playerId", ""))
	var access := str(tokens.get("accessToken", ""))
	var refresh := str(tokens.get("refreshToken", ""))
	if id.is_empty() or access.is_empty() or refresh.is_empty():
		return false
	_session = {"playerId": id, "accessToken": access, "refreshToken": refresh, "isGuest": guest}
	return true

func _send(path: String, generation: int, extra: Dictionary, body: Variant, delivery: Dictionary, method := "POST", limit := 0) -> Dictionary:
	if delivery.is_empty():
		delivery = {"id": _http.uuid7(), "attempts": 0}
	var last := _error("network_error")
	var attempts := limit if limit > 0 else _attempts
	for index in attempts:
		if generation != _generation:
			return _error("invalid_session_state")
		if not _active():
			return _error("disabled")
		delivery.attempts += 1
		var headers := {
			"PlayEarn-Client": _client,
			"PlayEarn-Request-Id": delivery.id,
			"PlayEarn-Attempt": str(delivery.attempts),
			"PlayEarn-Sent-At": Time.get_datetime_string_from_system(true) + "Z",
			"traceparent": _http.traceparent(),
		}
		headers.merge(extra)
		if body != null:
			headers["Content-Type"] = "application/json"
		var response: Dictionary = await _http.send(_base_url + path, method, headers, body)
		if generation != _generation:
			return _error("invalid_session_state")
		var status: int = response.status
		var data: Variant = response.get("body")
		if status >= 200 and status < 300:
			return {"ok": true, "value": data}
		var default_code := "network_error" if status == 0 else "http_error"
		var code := str(data.get("code", default_code)) if data is Dictionary else str(response.get("code", default_code))
		last = _error(code, status)
		var headers_received: Dictionary = response.get("headers", {})
		last.trace_id = headers_received.get("x-trace-id", "")
		last.retry_after = maxf(0.0, float(headers_received.get("retry-after", "0")))
		if status == 426:
			_stopped = true
		if not _retryable(status) or code == "busy":
			return last
		var ceiling := minf(RETRY_CAP, _retry_base * pow(2.0, index))
		var delay := maxf(last.retry_after, randf() * ceiling)
		delivery.retry_at = Time.get_ticks_msec() / 1000.0 + delay
		if index + 1 < attempts:
			await _http.wait(delay)
	return last

func _background_flush() -> void:
	if _flush == null and _active():
		await flush()

func _active() -> bool:
	return _timer != null and _enabled and not _stopped and not _closed

func _can_track() -> bool:
	return _active() and (not _capture.is_empty() if _mode == "capture" else not _session.is_empty())

func _clear_events() -> void:
	_queue = []
	_batch = {}

func _invalidate() -> void:
	_generation += 1
	_control = false
	if _http.is_inside_tree():
		_http.cancel()

func _save_later() -> void:
	if _save_scheduled or _save_path().is_empty():
		return
	_save_scheduled = true
	_save.call_deferred()

func _save_path() -> String:
	if not _persist or _mode != "linked" or player_id().is_empty():
		return ""
	return _save_prefix() + player_id().sha256_text() + ".bin"

func _save_prefix() -> String:
	return _queue_directory.path_join("playearn-%s-" % (_base_url + "|" + _key).sha256_text())

func _save() -> void:
	_save_scheduled = false
	var path := _save_path()
	if path.is_empty() or not _enabled or _closed:
		return
	if _queue.is_empty() and _batch.is_empty():
		_erase_save()
		return
	var saved := []
	var size := 512
	var events: Array = _batch.get("events", []) + _queue
	for index in range(events.size() - 1, -1, -1):
		var bytes := var_to_bytes(events[index]).size() + 4
		if size + bytes > MAX_SAVED_BYTES:
			break
		saved.push_front(events[index])
		size += bytes
	var saved_batch := {}
	var batch_count: int = _batch.get("events", []).size()
	if not _batch.is_empty() and saved.size() == events.size():
		saved_batch = _batch
		saved = saved.slice(batch_count)
	var bytes := var_to_bytes({"events": saved, "batch": saved_batch})
	if bytes.size() > MAX_SAVED_BYTES:
		return
	var tmp := path + ".tmp"
	var file := FileAccess.open(tmp, FileAccess.WRITE)
	if file != null:
		file.store_buffer(bytes)
		file.close()
		DirAccess.rename_absolute(ProjectSettings.globalize_path(tmp), ProjectSettings.globalize_path(path))

func _restore() -> void:
	var path := _save_path()
	if path.is_empty() or not FileAccess.file_exists(path):
		return
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null or file.get_length() > MAX_SAVED_BYTES:
		return
	var saved: Variant = bytes_to_var(file.get_buffer(file.get_length()))
	if not saved is Dictionary or not saved.get("events") is Array:
		return
	var batch: Variant = saved.get("batch")
	if batch is Dictionary and batch.get("events") is Array and batch.get("delivery") is Dictionary:
		var delivery: Dictionary = batch.delivery
		var events := _restore_events(batch.events)
		if events.size() == batch.events.size() and not events.is_empty() and events.size() <= MAX_BATCH and delivery.get("id") is String and delivery.has("attempts"):
			_batch = {"events": events, "delivery": {"id": delivery.id, "attempts": int(delivery.attempts)}}
	var capacity: int = MAX_QUEUE - _batch.get("events", []).size()
	_queue = _restore_events(saved.events.slice(maxi(0, saved.events.size() - capacity)))

static func _restore_events(saved: Array) -> Array:
	var events := []
	for event in saved:
		if event is Dictionary and event.get("id") is String and event.get("name") is String and event.get("schemaVersion") is int:
			events.append(event)
	return events

func _erase_save() -> void:
	var path := _save_path()
	if not path.is_empty():
		DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
		DirAccess.remove_absolute(ProjectSettings.globalize_path(path + ".tmp"))

func _erase_all_saves() -> void:
	if not _persist or _mode != "linked":
		return
	var prefix := _save_prefix().get_file()
	for name in DirAccess.get_files_at(_queue_directory):
		if name.begins_with(prefix):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(_queue_directory.path_join(name)))

func _log(message: String) -> void:
	if _debug:
		print("PlayEarn: ", message)

static func _json_value(value: Variant, depth: int) -> bool:
	if depth > MAX_PROPERTY_DEPTH:
		return false
	match typeof(value):
		TYPE_NIL, TYPE_BOOL, TYPE_STRING, TYPE_INT:
			return true
		TYPE_FLOAT:
			return is_finite(value)
		TYPE_ARRAY:
			for item in value:
				if not _json_value(item, depth + 1):
					return false
			return true
		TYPE_DICTIONARY:
			for key in value:
				if not key is String or not _json_value(value[key], depth + 1):
					return false
			return true
	return false

static func _acknowledges(results: Variant, events: Array) -> bool:
	if not results is Array or results.size() != events.size():
		return false
	for index in events.size():
		var item: Variant = results[index]
		if not item is Dictionary or item.get("id") != events[index].id or not item.get("status") in ["accepted", "duplicate", "rejected", "retry"]:
			return false
	return true

static func _bearer(token: String) -> Dictionary:
	return {"Authorization": "Bearer " + token}

static func _error(code: String, status := 0) -> Dictionary:
	return {"ok": false, "code": code, "status": status}

static func _retryable(status: int) -> bool:
	return status in [0, 408, 429] or status >= 500
