# Protocol implementation report (Stage 2)

## Audit (re-checked this session)
- Existing REST and SSE backend (`src/server.js`, `src/agent.js`, `src/ai/*`) unchanged in behavior; its 11 tests still pass.
- **New finding, fixed:** the REST server bound all interfaces (`listen(port)`). It now binds `127.0.0.1` unless `HOST` is set (`src/server.js:231`).
- Still open from earlier audits, deliberately not touched this stage: symlink escape in `src/workspace.js`, static REST token, no abort on SSE disconnect, file delete without confirmation. These affect the legacy REST surface, not the new brain.
- Participation: the new brain is a separate module (`src/brain/`). It doesn't use the old agent loop yet. Its `planner` hook is where the provider registry (`src/ai/`) and a refactored loop will plug in next.

## Decisions
| Decision | Reason |
|---|---|
| Separate brain process and module, own port | Keeps the legacy backend usable; isolates the security-critical surface |
| `ws@8.23.2` as the only new dependency | Node has no WebSocket server; hand-writing RFC 6455 framing for a security boundary is riskier than a mature, dependency-free library |
| Hand-written strict validator (no ajv) | Small fixed schema; avoids a second dependency; per-type action param checks |
| HMAC challenge-response | The secret never crosses the socket; fresh nonces prevent handshake replay |
| Binary frames with a length-prefixed JSON header | No base64 overhead; self-describing; validated magic bytes |
| Reattach always paused | A reconnect must never resume computer control without the user |
| Swift re-classifies risk; rules set the floor | A model score is never the sole authorization |
| Default planner fails with `planner_not_configured` | No fake AI on the real path |

## Status
| Item | Status |
|---|---|
| Protocol spec v1 (docs plus Node validator plus Swift types) | **Implemented, tested** |
| Node WebSocket server: loopback, Origin refusal, auth, version negotiation, heartbeat, sessions, reattach, size limits, replay and dedupe, proposals with TTL, confirmation recording, emergency stop, graceful shutdown | **Implemented, tested** (27 tests) |
| Node secret file management | **Implemented, tested** |
| Swift `SkydriveProtocol` (envelope, HMAC, binary frame) | **Implemented, tested** |
| Swift `SkydriveSafety` (KillSwitch, SafetyController, ActionGate with independent risk rules) | **Implemented, tested** |
| Swift `BrainClient` (connect, auth, session, instruction, stream, pause, takeover, resume, emergency stop, brain-loss pause, heartbeat watchdog) | **Implemented**, exercised by the manual e2e run; **no automated socket tests** |
| `skydrive-bridge` CLI | **Implemented**, run end to end once |
| Swift reconnect logic (auto-reconnect plus `session.attach`) | **Partial**: the brain side is tested; the Swift client has no attach or reconnect method yet |
| Frame sending from Swift | **Partial**: encoder tested; no capture, no send call wired |
| Real AI planner | **Planned** |
| Input execution, overlay, UI, permissions | **Planned** (not in scope) |

## Files
Created: `src/brain/protocol.js`, `src/brain/server.js`, `src/brain/secret.js`, `src/brain/main.js`, `test/brain.protocol.test.js`, `test/fixtures/e2e-brain.mjs`, `macos/SkydriveBridge/` (Package.swift; `SkydriveProtocol`, `SkydriveSafety`, `SkydriveBrainClient`, `skydrive-bridge`; tests), `THIRD_PARTY_NOTICES.md`, `docs/swift_node_protocol.md`, `docs/protocol_security.md`, `docs/protocol_test_plan.md`, this report.
Modified: `src/server.js` (loopback bind), `package.json` (`brain` script, `ws` dependency), `.gitignore` (Swift build dirs), `package-lock.json` (new).

## Remaining work
1. Swift: `reconnect()` with backoff plus `session.attach`; automated Swift integration tests against a spawned brain (port `test/fixtures/e2e-brain.mjs` into a test).
2. App-managed brain lifecycle: spawn Node from Swift, pass the secret over a pipe, Keychain storage.
3. Wire the planner hook to the provider registry, with image input, as a perceive-propose loop.
4. Take `target_label` from Swift's own AX lookup, not the brain, before any execution exists.
5. Fix the legacy REST security gaps listed above, or retire those routes from the default build.

## Stage 3 update (2026-12-15)
| Item | Status |
|---|---|
| Swift reconnect: backoff with jitter, cap, retry budget, cancellation, `shutdown()` during reconnect | **Implemented, tested** (integration) |
| Swift reattach with session token; stays paused; explicit `resume()` | **Implemented, tested** (integration) |
| Fatal vs transient classification (4401, 4406, auth and version errors) | **Implemented, tested** (unit plus integration for bad auth) |
| Emergency stop while disconnected: local halt, queued delivery after reattach | **Implemented, tested** (integration) |
| Serial-queue client, `DispatchSourceTimer` watchdog, generation guard | **Implemented**, exercised by all integration tests |
| Node `runBrain`: `--secret-stdin`, instance lock, ready line, EOF/SIGTERM shutdown, exit codes | **Implemented, tested** (5 Node lifecycle tests) |
| Swift `BrainSupervisor`: validation, adopt-or-spawn, readiness, crash callback, graceful stop and SIGKILL | **Implemented, tested** (integration); automatic restart budget **planned** |
| `KeychainSecretStore` | **Implemented, untested** (kept out of tests on purpose) |
| Trusted Accessibility gate (`InspectedElement`, `TargetInspector`, `AXTargetInspector`) | Gate **implemented and unit-tested**; live AX lookup **implemented, untested**; app wiring **planned** |
| The earlier "Partial: Swift reconnect" row | Now complete |

Tests: Node 43/43, Swift 28/28 (see `integration_test_report.md`).
