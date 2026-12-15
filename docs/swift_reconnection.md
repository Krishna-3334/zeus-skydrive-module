# Swift reconnection and session recovery (Stage 3)

File: `macos/SkydriveBridge/Sources/SkydriveBrainClient/BrainClient.swift`, plus `ReconnectPolicy.swift`.

## Rules

1. **Losing the brain always pauses.** Every disconnect calls `SafetyController.brainUnavailable()` (active → paused) before anything else.
2. **Never resume automatically.** After a reattach the brain reports the session as `paused`, and so does the client. Only `BrainClient.resume()`, an explicit user action, makes it active again.
3. **Emergency stop is local and always available.** `emergencyStop()` sets the local state to `halted` synchronously, whether or not a connection exists. If disconnected, the stop is queued and sent to the brain right after the next successful reattach. A reconnect never clears a halt; only `createSession()` (`beginNewSession()`) starts fresh.
4. **No tight loops.** Retries use exponential backoff with jitter, a cap, and a maximum number of attempts.

## Threading

All mutable client state lives on one serial `DispatchQueue`, which is also the URLSession delegate queue. The heartbeat watchdog is a `DispatchSourceTimer` on that queue, so it no longer depends on a main run loop.

Each connection gets a **generation number**. Callbacks from an older socket, such as a late receive failure or a timer, are ignored, so one physical loss can't trigger two reconnects.

## Backoff (`ReconnectPolicy`)

`delay(n) = clamp(min(maxDelay, initialDelay × multiplier^(n-1)) × (1 ± jitter), 0.05, maxDelay)`

Defaults:

| Setting | Default |
|---|---|
| initial delay | 0.25 s |
| multiplier | ×2 |
| cap | 10 s |
| jitter | ±20 % |
| max attempts | 10 (≈ 50 s in total) |

There is a 0.05 s minimum, so a zero delay can't spin. Unit-tested: growth, cap, jitter bounds and the minimum.

## How each disconnect is classified

| Cause | Detected by | Kind | Client behaviour |
|---|---|---|---|
| Brain crash / killed | socket receive error | transient | pause, retry with backoff |
| Network interruption / socket drop | receive error or close | transient | pause, retry |
| WebSocket handshake timeout | 5 s timer per attempt | transient | retry |
| Brain heartbeat silence | watchdog (3× `heartbeat_ms`) | transient | retry |
| Server heartbeat close (4410), going away (1001) | close code | transient | retry |
| Brain graceful shutdown | `brain.shutdown`, then close | transient | pause, retry (a restarted brain may come back) |
| Invalid authentication (4401, `auth_failed`, `auth_required`) | close code / error code | **fatal** | `permanentlyUnavailable`, no retry |
| Protocol version mismatch (4406, `unsupported_version`, or `hello` without v1) | close code / error / hello | **fatal** | `permanentlyUnavailable`, no retry |
| Retry budget used up | attempt counter | permanent | `permanentlyUnavailable` |
| `shutdown()` (app quitting) | API call | user-initiated | cancels pending retry, never reconnects |

`cancelReconnection()` cancels a scheduled retry but leaves a live link alone.

## Reattachment

1. After `welcome`, if the client still holds `sessionID` and `sessionToken`, it sends `session.attach {session_token}`.
2. While reattaching, commands that need an attached session are not sent: `resume()` returns false and an emergency stop is queued.
3. The reply decides what happens next:
   - **`session.state`:** the client emits `.reattached(state:)`, re-applies `brainUnavailable()`, and flushes any queued emergency stop. The brain itself pauses an active session on reattach (`src/brain/server.js` `session.attach`).
   - **`error unknown_session` / `session_closed`:** this happens when the brain restarted or the grace period passed. The client clears the session id and token and emits `.sessionLost(reason:)`. The local state stays paused, or halted if it was halted. Starting over needs `createSession()`.
4. If the client is away longer than the brain's `reconnectGraceMs` (30 s by default), the brain expires the session and deletes it; the attach then fails as `unknown_session`.

## Events added

`reconnecting(attempt:delay:)`, `reattached(state:)`, `sessionLost(reason:)`, `permanentlyUnavailable(reason:)`. The existing events are unchanged.

## API changes

- `disconnect()` was replaced by `shutdown()`, which also finishes the event stream.
- `createSession()` now calls `safety.beginNewSession()`.
- `resume()` returns `Bool`: false when not connected, while reattaching, or when not paused.
- New: `targetResolver`, a hook that supplies the trusted Accessibility element for each proposal (see `protocol_security.md`, Stage 3).

## Tests

These are in `Tests/SkydriveBridgeTests/IntegrationTests.swift`; each one runs against a real brain process. The full list is in `integration_test_report.md`.
