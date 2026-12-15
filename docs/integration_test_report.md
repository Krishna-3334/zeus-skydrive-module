# Integration test report (Stage 3), 2026-12-15

Machine: macOS (Darwin 27.0), Node v24.7.0 (`/opt/homebrew/bin/node`), Swift 6.4 with Xcode.
None of the tests use real screen capture, input execution, microphone, Accessibility permission or API keys.

## Baseline, before Stage 3 changes

| Suite | Result |
|---|---|
| `npm test` | 38/38 pass |
| `swift test` | 10/10 pass |

## Final

| Suite | Command | Result |
|---|---|---|
| Node: backend, protocol, lifecycle | `npm test` | **43/43 pass** |
| Swift: unit and integration | `cd macos/SkydriveBridge && swift test` | **28/28 pass**, run 5 times in a row with no failures (≈5.4 s each). No `e2e-brain.mjs` processes were left afterwards (`pgrep`). |

## How the Swift integration tests work

`Tests/SkydriveBridgeTests/IntegrationTests.swift` (suite `BrainIntegration`, run in series):
- **The real brain:** `BrainSupervisor` starts the actual Node runner, `src/brain/run.js` via `test/fixtures/e2e-brain.mjs`. That file uses a scripted planner that streams fixed text; it is not AI.
- **Per-test isolation:** each test gets its own temporary lock file, a free loopback port and a fresh secret from `InMemorySecretStore`, which reaches the brain over stdin.
- **Speed:** the heartbeat is set to 500 ms. `BrainClient` connects over a real WebSocket.

## The 18 required scenarios

| # | Scenario | Test | Result |
|---|---|---|---|
| 1 | Successful startup | Swift `startAuthenticateStreamAndShutDownGracefully` (spawned, ready line, port); Node `supervised start…` | Pass |
| 2 | Authentication | same Swift test (HMAC auth → `connected`) | Pass |
| 3 | Version negotiation | same Swift test (asserts v1); Node protocol tests for unsupported versions | Pass |
| 4 | Swift connection | same Swift test | Pass |
| 5 | Instruction exchange | same Swift test (`instruction.completed`) | Pass |
| 6 | Streaming response | same Swift test (concatenated deltas equal the expected text) | Pass |
| 7 | Connection interruption | `interruptionReconnectsReattachesAndStaysPausedUntilExplicitResume` (`dropConnectionForTesting`) | Pass |
| 8 | Automatic reconnection | same test (`reconnecting`, then a second `connected`) | Pass |
| 9 | Session reattachment | same test (same session id, `reattached`) | Pass |
| 10 | Reconnected session stays paused | same test (local `.paused`, brain `paused`, no `active` within 500 ms) | Pass |
| 11 | Explicit resume | same test (`resume()` → brain `active`) | Pass |
| 12 | Brain process crash | `crashEmergencyStopWhileDisconnectedRestartAndSessionLost` (SIGKILL, `onCrash` fires, local paused) | Pass |
| 13 | Brain restart | same test (new brain on the same port, client reconnects, `sessionLost`) | Pass |
| 14 | Graceful shutdown | Swift test 1 (`brain.shutdown` received, lock removed); Node `supervised start…` (stdin EOF → exit 0) | Pass |
| 15 | Emergency stop during disconnection | test 3 (halted at once, no brain, survives the reconnect) and `emergencyStopDuringDisconnectionIsDeliveredAfterReattach` (queued stop reaches the brain → `stopped`; `resume()` refused) | Pass |
| 16 | Expired session | `sessionExpiresIfClientStaysAwayPastGrace` (200 ms grace → `sessionLost`, no reattach, no resume) | Pass |
| 17 | Invalid authentication | `invalidSecretIsPermanentAndNeverRetried` (`permanentlyUnavailable`, 0 retries); Node `wrong secret` | Pass |
| 18 | Duplicate process prevention | `secondSupervisorAdoptsInsteadOfStartingADuplicate` (same pid, adopted, not killed by `stop()`); Node `second brain exits 3` and `stale lock replaced` | Pass |

## Other new tests

| Test | Area |
|---|---|
| `unreachableBrainBecomesPermanentlyUnavailable` (integration) | retry budget: exactly 3 attempts, then permanent |
| `startAuthenticate…` (last part) | app shutdown during reconnection: no attempts after `shutdown()` |
| `backoffGrowsIsCappedAndJittered`, `closeCodesClassifyFatalVersusTransient` | `ReconnectPolicy`, `DisconnectKind` |
| `clickWithoutVerifiedTargetNeedsConfirmation`, `trustedSensitiveNameOverridesHarmlessBrainHint`, `typingIntoSecureFieldIsRefused`, `disabledTargetIsRefused` | trusted Accessibility gate (using stubbed `InspectedElement`, no Accessibility permission) |
| `beginNewSessionClearsHaltOnlyWhenAskedExplicitly` | halt survives brain loss, resume and activate |
| `supervisorRefusesUntrustedExecutablesAndScripts`, `supervisorRefusesSecretsInEnvironment` | executable and script validation; no secrets in the environment |
| `inMemorySecretStoreIsStableAndStrong` | secret generation |
| Node `brain.lifecycle.test.js` (5) | stdin provisioning, secret never in stderr, duplicate exit 3, stale lock, bad secret exit 4, wrong-secret auth |

## Not covered by automated tests

- **Protocol version mismatch against a live brain:** the brain can't be made to offer another version without a test-only flag. It is covered by the Node protocol tests and the Swift close-code unit test.
- **`KeychainSecretStore`:** kept out of tests on purpose, to avoid touching the login Keychain.
- **`AXTargetInspector` on real UI:** it needs the Accessibility permission, and the tests must not request permissions.
- **PID-reuse adoption** (see `brain_lifecycle.md`).
