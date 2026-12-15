# Protocol security

Threat model: a local process or web page tries to reach the brain; a compromised or confused model (including prompt injection from screen content) proposes harmful actions; the brain hangs, crashes or replays messages; logs leak secrets or screen content.

| # | Requirement | Implementation | Test |
|---|---|---|---|
| 1 | Loopback only | `createBrainServer` throws unless host is 127.0.0.1, ::1 or localhost | `server refuses non-loopback binding…` |
| 1b | No browser access | Upgrade with `Origin` gets 403 (blocks cross-site WebSocket and DNS rebinding) | `browser Origin header is refused…` |
| 2 | Per-installation secret | 32 random bytes, hex, in `~/Library/Application Support/ZeusSkydrive/brain.secret`, created with O_EXCL and mode 0600; refused if group or world accessible or owned by another user (Node `secret.js`, Swift `BrainSecret.load`) | `secret file is created 0600…`, `secretFileWithLoosePermissionsIsRefused` |
| 3 | No hardcoded tokens | None in code; the secret is generated per install | Review |
| 3b | Secret never on the wire | HMAC challenge-response with fresh server and client nonces; constant-time compare | `successful connection…`, `failed authentication…`, `hmacMatchesNodeBrain` |
| 4 | No keys in argv | The brain reads config from env and file only. **Planned:** the app spawns the brain and passes the secret and provider keys over a pipe or environment, never argv | Review |
| 5 | No secrets or screenshots in logs | The brain logs event names and ids only, never `data`, instruction text or frames (confirmed in the e2e run's brain log) | Manual (e2e log inspection) |
| 6 | Strict schema | Hand-written validator: known types, direction check, no unknown fields, typed and bounded values, action params per type | `invalid schema…` |
| 7 | Reject unsupported versions | Handshake negotiation; envelope `v` must be 1 | `unsupported protocol version…` |
| 8 | Message size limits | Text ≤ 64 KiB (close 1009); binary ≤ 8 MiB + 4 KiB header (`ws` maxPayload, close 1009); per-field byte limits | `oversized text…`, `oversized binary…` |
| 9 | No replay of expired proposals | `expires_at` on every proposal; Swift `ActionGate` refuses expired ones; the brain flags `executed` after expiry as a security event | `expired action proposal…`, `gateRejectsDuplicateExpired…` |
| 9b | No message replay | Per-connection id dedupe (10k window) plus ±60 s timestamp window; nonces bind auth to the connection | `duplicate message ids and stale timestamps…` |
| 10 | No duplicate execution | Swift gate remembers every action id; the brain accepts exactly one result per action | `duplicate action result…`, `gateRejectsDuplicate…` |
| 11 | Session-scoped authorization | A session is addressable only by its owning connection; reattach needs the 256-bit session token (constant-time compare) | `session isolation…` |
| 12 | Disconnects handled safely | Client loss pauses sessions, cancels proposals and aborts the planner, then expires after the grace period; reattach is always paused; brain loss pauses Swift locally | `client disconnect…`, `session expires…`, `brainLossPausesExecution` |
| S1 | Emergency stop independent of brain | `SafetyController.emergencyStop` is local and synchronous; nothing can re-activate a halted session | `emergencyStopWorksWithNoBrainConnection`, `emergencyStopIsLocalAndFinal` |
| S2 | Brain never controls input | The brain has no input code; it only emits `action.propose`; this build's Swift side does not execute at all | Architecture |
| S3 | Risk score never sole authority | Deterministic rules set the floor (`classifyRisk`); a model may only raise (`mergeRisk`); Swift re-classifies independently and confirms if *either* side says so | `risk rules: a model can raise but never lower…`, `gateRequiresConfirmationEvenWhenBrainSaysLow` |
| S4 | High-risk actions confirm | Labels matching send, delete, pay, submit, sign-in…, delete key combos, line breaks in typed text, cmd+return | Same as S3 plus `confirmation workflow…` |
| S5 | Confirmation authority | Only the client can send `accepted` or `rejected`; no brain-to-client approval type exists | Schema |

## Stage 3 changes (2026-12-15)
- **Brain spawn and secret handoff:** implemented in `BrainSupervisor`. The secret goes over the stdin pipe (`--secret-stdin`), never argv or the environment. The executable and script are validated, the child environment is built from an allowlist, and a single-instance lock prevents duplicates. Details: `brain_lifecycle.md`, `secure_secret_provisioning.md`.
- **Keychain storage of the installation secret:** `KeychainSecretStore` is implemented (generic password, ThisDeviceOnly) but not yet exercised by tests or used by an app target. Provider API keys are not handled yet.
- **Trusted Accessibility data (replaces label-based trust):**
  - `ActionGate.evaluate(..., target: InspectedElement?)` now classifies risk from the element **Swift itself inspected**: role, subrole, title, description, enabled, pid and bundle id, read by `AXTargetInspector` (`SkydriveAccessibility` target). `AXValue` is never read.
  - The brain's `target_label` is an **untrusted hint**: it can only add reasons. A hint that doesn't match the inspected element is itself a reason to confirm.
  - A pointer action with no verified target, or a `type_text` with no verified focused element, **always needs confirmation**.
  - Typing into a secure text field and acting on a disabled element are **refused**.
  - The inspector never prompts for permission; without permission it returns nil, which means "confirm".
  - Unit-tested with stubbed elements; the live AX lookup is not tested (it needs a permission).
- **Reconnect safety:** a lost brain always pauses; a reattached session stays paused until an explicit `resume()`; an emergency stop pressed while disconnected halts locally at once and is delivered after reattach; bad credentials and version mismatches are never retried. Details: `swift_reconnection.md`.

## Known gaps (not yet implemented)
- **Provider API keys** in the Keychain, handed to the brain over the local channel.
- **`targetResolver` is not wired** to `AXTargetInspector` in an app yet. With no resolver, every pointer or typing action needs confirmation (the fail-safe default).
- **Sensitive-name rules are a regex** over the Accessibility name, for words like send, delete, pay or submit. They will miss some localised or icon-only buttons. That's acceptable only because a missing or unclear name already forces confirmation.
- **No rate limiting** of instructions or proposals beyond the invalid-message cap.
- **Same-user processes:** they can still read node's memory or the 0600 file used in manual mode. A signed, hardened, bundled node narrows this.
- **PID reuse** can make the supervisor adopt a dead brain's pid. That's safe (the client ends up `permanentlyUnavailable`) but not self-healing.
- `SafetyController.onHalt` is not yet wired to an input-release routine. There's no executor yet.
