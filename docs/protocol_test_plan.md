# Protocol test plan and results

Run: `npm test` (Node, includes the pre-existing backend tests) and `cd macos/SkydriveBridge && swift test`.
All tests use loopback sockets, mock or scripted clients and planners, and temporary secrets. No input events are posted and no permissions are requested.

## Required scenarios
| Scenario | Test (file) | Result 2026-12-15 |
|---|---|---|
| Successful connection | `successful connection: hello, auth, welcome…` (test/brain.protocol.test.js) | Pass |
| Failed authentication | `failed authentication closes with 4401` | Pass |
| Invalid handshake | `invalid handshake: first message is not auth`, `…garbage before auth closes`, `auth timeout closes with 4408` | Pass |
| Unsupported version | `unsupported protocol version is rejected` | Pass |
| Invalid schema | `invalid schema: unknown field, wrong direction, bad types…` | Pass |
| Oversized messages | `oversized text message closes with 1009`, `oversized binary frame…` | Pass |
| Duplicate action ids | `duplicate action result…` (Node); `gateRejectsDuplicateExpiredForeignAndInactive` (Swift) | Pass |
| Expired proposals | `expired action proposal cannot be reported as executed` (Node); Swift gate test | Pass |
| Session isolation | `session isolation: another connection cannot drive or attach…` | Pass |
| Heartbeat timeout | `heartbeat: silent client is closed with 4410; responsive client stays` | Pass |
| Reconnection | `client disconnect during an active instruction aborts it; reconnect reattaches as paused…`, `session expires if the client does not reconnect…` | Pass |
| Graceful shutdown | `graceful shutdown notifies clients and closes with 1001` | Pass |
| Brain disconnect during active session | Node: client-side loss covered above. Swift: `brainLossPausesExecution`, `emergencyStopWorksWithNoBrainConnection` | Pass (unit level, see gaps) |
| Emergency-stop priority | `emergency stop takes priority: pending action cancelled, no proposals after stop, planner aborted` | Pass |
| Confirmation workflow | `confirmation workflow: high-risk action requires confirmation…` (Node); `gateRequiresConfirmationEvenWhenBrainSaysLow` (Swift) | Pass |

Additional: Origin refusal, replay (duplicate id and stale ts), binary frame accept and reject, `planner_not_configured`, streaming order, pause and takeover holding the planner, risk merge floor, loopback-only binding, secret permissions, Swift HMAC cross-language vector, envelope round trip, frame layout, kill switch.

## Totals (actually run)
- `npm test`: **38 tests, 38 pass**: 27 protocol plus 11 pre-existing backend tests.
- `swift test`: **10 tests, 10 pass**.
- **Cross-language end-to-end:** `skydrive-bridge` (Swift) against `test/fixtures/e2e-brain.mjs` (real brain plus scripted planner) over loopback. Observed connect v1, then session created and active, instruction accepted, two text deltas, a `click "Send"` proposal that Swift's gate marked `needsConfirmation` independently, a `skipped` result, completion, local pause, local halt and brain `stopped`, exit 0. This is a manual script run, not yet automated in CI.

## Gaps
- The Swift `BrainClient` socket paths (reconnect, heartbeat watchdog, server-initiated close) are covered only by the manual e2e run; there are no automated Swift integration tests against a live brain.
- No fuzzing of the validator. No load or latency tests for 4 fps frames.
- No test yet for the 4429 too-many-invalid close.
