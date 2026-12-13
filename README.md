# Play.Earn for Godot

The Play.Earn Godot 4.7 addon is available under the MIT license. Use the [latest GitHub release](https://github.com/piksi-world/playearn-godot-sdk/releases/latest) to download the versioned ZIP and checksum.

1. Extract `addons/playearn/` into your Godot project.
2. In **Project > Project Settings > Globals > Autoload**, add `res://addons/playearn/playearn.gd` as `PlayEarn`. You can also instantiate the script and add it to the scene tree.
3. To upgrade, replace `addons/playearn/` with the folder from the new release and test your game.

Use the API origin and channel publishable key supplied for your game. Start with a Points Test channel. For Android exports, enable the `INTERNET` permission. Verify each exported target separately.

## Capture a gameplay event

Start a Test Capture in the Play.Earn creator dashboard. Pass its one-use code to your debug setup.

```gdscript
func pair_playearn(code: String) -> Dictionary:
	var started := await PlayEarn.start({
		"api_base_url": "https://api.example.com",
		"publishable_key": "pe_pk_test_REPLACE_ME",
		"mode": "capture",
	})
	if not started.ok:
		return started
	return await PlayEarn.start_test_capture(code)

func on_target_hit() -> void:
	PlayEarn.track("target.hit", {"zone": "bullseye"})
```

Call `await PlayEarn.flush()` to see ordered acknowledgements. Open the paired run in the creator dashboard to inspect the event and preview quest matches. `stop_test_capture()` clears the local pairing and its memory-only events. Stop the run in the dashboard to revoke its capture token. Capture has no effect on player balances.

## Link players and read rewards

Start a fresh client in `linked` mode. From your sign-in UI, call `await PlayEarn.begin_sign_in()`. Display its `value.code` and `value.verificationUrl`. After showing those details, call `await PlayEarn.complete_sign_in()` to poll until approval, decline or expiry. Use `cancel_sign_in()` when the player closes the prompt.

After approval, `await PlayEarn.rewards()` returns the balance. Keep amounts as strings. `await PlayEarn.spend_points(amount, idempotency_key, reason)` debits Points. Reuse the purchase key if you retry. `await PlayEarn.portal_link()` returns the hosted portal destination. Call `await PlayEarn.sign_out()` to clear the current player and revoke the session. Flush first if you want to send pending events before signing out.

Client events use trust level 1. A funded Coin quest requires gameplay verified and submitted by your own trusted game backend.

## Options and limits

| Option | Default |
| --- | --- |
| `api_base_url` | `https://api.playearn.dev` placeholder. Supply your assigned HTTPS origin. Plain HTTP is limited to an explicit localhost or 127.0.0.1 port. |
| `mode` | `linked`. Use `capture` for Test Capture. `legacy` is for local guest fixtures. |
| `flush_at` | 20 events, configurable from 1 to 50. |
| `flush_interval` | 10 seconds, minimum 0.1 seconds. |
| `max_attempts` | 8 per delivery window, configurable from 1 to 8. |
| `retry_base` | 0.5 seconds, configurable from 0.01 to 30 seconds. Full jitter is capped at 30 seconds and the server's `Retry-After` takes precedence. |
| `persist_queue` | `true` for linked events. Capture and local guest events stay in memory. |
| `queue_directory` | `user://`. An override must name an existing writable directory. |
| `debug` | `false`. Debug logs report dropped input without printing payloads or credentials. |

`track(name, properties)` returns a UUIDv7 immediately or an empty string when the event is dropped. The name must be 1 to 100 characters. Properties must be a JSON object of at most 8,192 serialized bytes and at most 32 levels deep. Each client holds up to 500 events including the current batch. It drops the oldest waiting event when the queue is full. Up to 50 events share one request, with one events request in flight, eight HTTP requests total, a 512 KiB response cap and a 30-second request timeout.

Calls that report an outcome return `{ "ok": true, "value": ... }` on success, or `{ "ok": false, "code": "...", "status": ... }` on failure. A successful call with no payload may omit `value`. Local codes include `invalid_key`, `invalid_url`, `invalid_version`, `invalid_mode`, `invalid_code`, `invalid_session_state`, `invalid_response`, `busy`, `network_error`, `disabled` and `expired_token`. An HTTP failure can include the server's error code and a `trace_id`. A 426 stops requests for this client instance.

Linked events are saved after tracking and on pause, focus loss and shutdown. The saved queue keeps up to the newest 256 KiB and resumes if the same player reapproves. Credentials stay in memory. A crash before the save completes can lose recent events. Opt-out via `set_enabled(false)` clears the queue and saved copies for this project and key. `shutdown()` saves eligible events and cancels work without waiting for the network. Use a fresh instance to change modes.
