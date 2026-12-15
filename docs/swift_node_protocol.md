# Swift ↔ Node brain protocol, v1

Normative sources: `src/brain/protocol.js` (Node validator; the Node side's source of truth) and `macos/SkydriveBridge/Sources/SkydriveProtocol/Protocol.swift`. This document describes them. If they disagree, the code wins, and the mismatch is a bug.

## Roles
- **Swift app (client):** owns the screen, input devices, UI and **all safety authority**. It validates every proposal independently and is the only side that can execute, confirm, pause, resume or stop.
- **Node brain (server):** plans and **proposes**. It never touches input devices. A proposal is a request, not a command.

## Transport
- WebSocket at `ws://127.0.0.1:<port>/v1/brain` (default port 8765). The brain **refuses to bind** anything except loopback (`127.0.0.1`, `::1`, `localhost`).
- Requests with an `Origin` header are refused at upgrade (HTTP 403). Browsers always send one and native clients don't, so web pages can't reach the brain.
- Text frames carry JSON envelopes (≤ 64 KiB). Binary frames carry screenshots (≤ 8 MiB plus header). `permessage-deflate` is off.

## Envelope
```json
{ "v": 1, "type": "instruction.text", "id": "3f2c…", "ts": 1765836000000, "session": "a1b2…", "data": { … } }
```
| Field | Rule |
|---|---|
| `v` | Must be `1` |
| `type` | One of the types below; direction-checked (a client can't send brain types) |
| `id` | `[A-Za-z0-9_-]{8,64}`, unique per connection (duplicates are rejected) |
| `ts` | Sender clock, ms since epoch; the brain rejects anything more than ±60 s off |
| `session` | Required for session-scoped types, **forbidden** on others |
| `data` | Strict object; unknown fields are rejected |

## A. Connection lifecycle
1. **App startup.** The Swift app reads or creates the per-installation secret (see `protocol_security.md`).
2. **Brain startup.** `npm run brain` (later: spawned by the app with the secret passed over a pipe, never argv).
3. **Connect.** The brain immediately sends `hello {versions:[1], server_nonce, brain}`.
4. **Authenticate and negotiate.** The client sends `auth {versions:[…], client, client_nonce, mac}`, where `mac = HMAC-SHA256(secret, "skydrive-brain-auth-v1\n" + server_nonce + "\n" + client_nonce)`. The secret never crosses the wire. The brain picks the highest common version.
   - Success: `welcome {version, connection_id, heartbeat_ms, limits}`
   - No common version: `error unsupported_version`, close **4406**
   - Bad MAC: `error auth_failed`, close **4401**
   - Anything other than a valid `auth` first, or invalid JSON before auth: close **4401**
   - No auth within 5 s: close **4408**
5. **Heartbeat.** The brain sends `heartbeat.ping` every `heartbeat_ms` (default 10 s). The client answers `heartbeat.pong {ref}`. Any inbound message counts as liveness. Silence for more than 2.5 × `heartbeat_ms` closes with **4410**. The Swift client treats 3 × `heartbeat_ms` without brain traffic as brain loss.
6. **Graceful shutdown.** On SIGINT or SIGTERM the brain stops every session (`session.state stopped`), sends `brain.shutdown {reason}`, and closes with **1001**.
7. **Unexpected disconnect (client side lost).** The brain cancels pending proposals, aborts the running instruction, marks active sessions **paused**, and keeps them for a reconnect grace period (30 s), then **expires** them.
8. **Unexpected disconnect (brain lost).** Swift sets its local state to `paused` (execution stops), and the emergency stop keeps working locally.
9. **Reconnect.** Open a new connection, authenticate again, then `session.attach {session_token}` with the token from `session.created`. The session comes back **paused**, never automatically active. The user resumes explicitly.

## B. Sessions
| Client sends | Effect | Brain replies |
|---|---|---|
| `session.create {}` | New session (state `idle`) owned by this connection | `session.created {session_token, expires_at}` (envelope `session` = id) |
| `session.start` | `idle` to `active` | `session.state active` |
| `session.pause {reason}` | `active` to `paused`; pending proposals cancelled | `action.cancelled`, `session.state paused` |
| `session.resume` | `paused` to `active` (only from paused) | `session.state active` |
| `session.stop` | Any state to `stopped` (final) | `action.cancelled`, `instruction.cancelled`, `session.state stopped` |
| `session.status` | None | `session.state` |
| `session.attach {session_token}` | Re-own after reconnect; comes back paused | `session.state` |

States: `idle`, `active`, `paused`, `stopped`, `expired`. A session expires after 30 min idle or a missed reconnect grace period. Only the owning connection can address a session; anything else gets `unknown_session`.

## C. User instructions
- `instruction.text {instruction_id, text ≤ 8000 B}`: starts a run. Needs an `active` session. A new instruction **supersedes** the running one (`instruction.cancelled "superseded…"`).
- `instruction.voice {instruction_id, transcript, final}`: only `final: true` starts a run; partials are accepted and ignored in v1.
- `instruction.cancel {instruction_id}`: cancels the run and its pending proposals.
- `user.takeover {}`: user moved the mouse or typed. Pause with reason `user_takeover`.

## D. Screen frames (binary)
Base64-in-JSON was rejected (33% larger, extra copy, JSON parse cost on multi-MB strings). Each frame is one binary WebSocket message:
```
[u32 big-endian header length N][N bytes UTF-8 JSON header][image bytes]
header = { v:1, type:"frame", id, ts, session,
           data:{ frame_id, seq, captured_at, width, height, format:"jpeg"|"png", byte_length,
                  display_id?, changed_rect?:{x,y,w,h} } }
```
The brain checks the header length (≤ 4 KiB), schema, that `byte_length` equals the actual image length, and the JPEG or PNG magic bytes. The session must be owned by the connection. **Only the newest frame per session is kept, in memory.** Frames are never written to disk or logged. Coordinates in actions refer to the pixel space of `frame_id`.

## E. AI responses (brain to client)
| Type | Data |
|---|---|
| `instruction.accepted` | `instruction_id` |
| `ai.status` | `instruction_id`, `phase`: `observing`, `planning`, `acting`, `verifying` or `waiting_for_user`. Status only; **no chain-of-thought is ever sent** |
| `ai.text.delta` | `instruction_id`, `delta` (≤ 4000 B) for user-visible text |
| `instruction.completed` | `instruction_id`, `summary` |
| `instruction.failed` | `instruction_id`, `code`, `message` (e.g. `planner_not_configured`) |
| `instruction.cancelled` | `instruction_id`, `reason` |

## F. Action proposals
`action.propose`:
```json
{ "action_id": "…", "instruction_id": "…", "type": "click",
  "params": { "x": 100, "y": 200, "target_label": "Send" }, "frame_id": "…",
  "risk": { "level": "high", "reasons": ["target \"Send\" looks irreversible"], "requires_confirmation": true },
  "created_at": 1765836000000, "expires_at": 1765836045000 }
```
Session id is in the envelope. TTL is 15 s by default, or 45 s if confirmation is required.

| type | params |
|---|---|
| `click` | `x, y, button? (left/right/middle), target_label?` |
| `double_click` | `x, y, target_label?` |
| `scroll` | `x, y, dx, dy` |
| `type_text` | `text (≤ 2000 B), target_label?` |
| `key_press` | `keys[≤5]` (lower-case key names) |
| `move_pointer` | `x, y` |
| `wait` | `ms ≤ 10000` (observation) |
| `request_screenshot` | `{}` (observation) |
| `explain` | `text` (overlay text; observation) |
| `highlight` | `x, y, w, h, label?` (overlay; observation) |

Client responses:
- `action.confirmation {action_id, decision: required, accepted, rejected or expired}`. Informs the brain; the brain shows `waiting_for_user`.
- `action.result {action_id, status: executed, denied, failed, expired or skipped, detail?}`. **Exactly one per action.** A second gets `duplicate_action_result`. `executed` reported after `expires_at` gets `action_expired` and is logged as a security event.
- The brain sends `action.cancelled {action_ids, reason}` when proposals become void (pause, takeover, stop, cancel, disconnect, expiry).

## G. Safety messages and priority
| Message | Direction | Effect |
|---|---|---|
| `safety.emergency_stop {reason}` | Client to brain | Session `stopped`, pending proposals cancelled, planner aborted. Final |
| `session.pause` / `user.takeover` | Client to brain | `paused`; pending proposals cancelled; the planner blocks in `propose()` until resume |
| `session.resume` | Client to brain | Only from `paused` |
| `action.confirmation` | Client to brain | Accepted or rejected **comes only from the client**. No brain-to-client message can approve anything |
| `action.cancelled` | Brain to client | Void proposals |
| Brain unavailable | Local (Swift) | Socket close, error or heartbeat loss sets local state to `paused` |

**Priority.**
1. Swift applies every safety transition **locally first, synchronously**, before sending. The emergency stop needs no reply.
2. The brain handles safety messages synchronously on receipt, with no `await` between receipt and effect. After a stop, the planner's `propose()` throws and no further proposals are sent (tested).
3. The Swift `ActionGate` rejects any proposal unless the local state is `active`, so proposals in flight during a stop are never executed.

## Errors
`error {code, message, ref?}`, where `ref` is the offending message id. Codes include `invalid_message`, `duplicate_message`, `auth_required`, `auth_failed`, `auth_timeout`, `unsupported_version`, `message_too_large`, `unknown_session`, `session_closed`, `session_not_active`, `invalid_state`, `unknown_instruction`, `unknown_action`, `duplicate_action_result`, `action_expired`, `internal_error`. More than 20 invalid messages closes the connection with **4429**.

## Close codes
1000 normal, 1001 brain shutdown, 1009 too big, 4401 auth, 4406 version, 4408 auth timeout, 4410 heartbeat, 4429 too many invalid messages.

## Versioning
Adding an optional field keeps v1. Removing or renaming a field, or changing its meaning, needs v2 at `/v2/brain`. The handshake advertises versions on both sides.
