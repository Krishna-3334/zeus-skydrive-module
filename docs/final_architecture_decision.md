# Final architecture decision (proposed; pending owner sign-off)

## Decision
**Option D, hybrid:** a **native Swift macOS app** owns everything that touches the OS and the user (capture, input, overlay, floating control, hotkeys, voice I/O, Keychain, and the safety-critical stop, pause and confirm paths). It talks to a **separate local brain process** over a **versioned, schema-validated WebSocket protocol**. The brain is **TypeScript on Node**, grown from the existing `zeus-skydrive-module` backend. Selected Freefall algorithms are ported with MIT attribution, not vendored wholesale.

This supersedes the "Electron first" recommendation in `target_architecture.md`. That recommendation came before the Freefall evidence, which shows the native macOS APIs we need are well-trodden in Swift and awkward from Electron.

## Options compared

| Criterion | A. Electron + Node | B. Swift + Node | C. Swift + Python | D. Hybrid (Swift client, Node brain, ported Freefall ideas) |
|---|---|---|---|---|
| ScreenCaptureKit | Via native addon or `desktopCapturer` (less control over filters and frame status) | Native | Native | Native |
| Accessibility (AX) and CGEventTap | Needs native addons; tap callbacks across a JS boundary | Native | Native | Native |
| Overlay (`NSPanel .screenSaver`, click-through, `sharingType = .none`) | Transparent BrowserWindow; excluding it from capture and per-region click-through are fragile | Native | Native | Native |
| Floating control and hotkeys | OK | Native | Native | Native |
| Voice (AVAudioEngine, on-device TTS) | Web Audio, no AVSpeech | Native | Native | Native |
| Kill switch independent of brain | Possible, but runs in JS | In client | In client | In client (hard rule) |
| Computer-use loop | Node | Node | Python (could reuse about 10k tested Freefall lines) | Node, porting the specific Freefall pieces we need |
| Reuse of existing project | High | High | Low (backend abandoned) | High (server, SQLite sessions, provider registry, tests) |
| Risk of "Freefall with a new name" | Low | Low | **High** | Low |
| Testing | Hard to test native bits | Swift Testing plus node:test | Swift Testing plus pytest | Swift Testing plus node:test plus protocol schema tests in both |
| Zeus integration later | Via backend API | Via brain API | Via brain API | Via brain API and protocol (client never talks to Zeus) |
| Dev complexity | Lowest at first; grows with native addons | Two languages | Two languages | Two languages, plus porting effort |

## Why the others are weaker
- **A (Electron):** every P0 Skydive feature is an OS integration (SCStream filters, AX, CGEventTap with self-tagged events, a non-activating click-through overlay excluded from capture). In Electron each needs a hand-written native addon, so we'd write the Swift or Obj-C anyway, behind a weaker boundary. Its safety-critical input handling would run in a JS event loop that a hung renderer can block.
- **B (Swift + existing Node as is):** correct direction, but the existing backend has no computer-use loop, no image input (`src/ai/gemini.js` sends text only), and four open security issues. B without a deliberate brain redesign underestimates the work. D is B done properly.
- **C (Swift + Python):** fastest path to working behavior, because we could lift Freefall's brain. But it abandons the existing backend and makes us a Freefall derivative whose behavior follows Freefall's design (DSL, Background default, Guide mode, hold-to-talk) rather than Skydive's. It's a credible fallback if the porting effort in D turns out higher than estimated.

## Technology stack
- **Client:** Swift 6, macOS 14+ (Skydive's minimum macOS is unknown), SwiftUI plus AppKit (`NSPanel`), ScreenCaptureKit, ApplicationServices (AX), CoreGraphics (CGEvent, event taps), AVFoundation (AVAudioEngine, AVSpeechSynthesizer), Security (Keychain), Carbon `RegisterEventHotKey`; SwiftPM, swift-testing; built with Command Line Tools like Freefall.
- **Brain:** Node 22.5+ TypeScript (migrate the current JS), `node:sqlite`, `node:test`, `ws` (the only new dependency, needed for WebSocket), JSON Schema validation (`ajv`) for the protocol.
- **Protocol:** `protocol/skydrive-protocol.v1.json` (JSON Schema 2020-12), modeled on Freefall's envelope approach. Schema tests on both sides.
- **Models:** provider interface declares capabilities `{text, vision, tool_calls, computer_use, streaming, usage}`. First provider: Gemini with image input plus function calling (extends `src/ai/gemini.js`), then OpenAI and Anthropic. **Before M3, check each vendor's current computer-use tool API in its docs.** Freefall only proves the Gemini `computerUse` path (`gemini_computer_use.py`). A rule-based provider stays as a labelled test fixture only.

## Reuse plan for the existing project
| Component | Decision |
|---|---|
| `src/server.js` HTTP, logging, error handling | **Reuse**; add a WebSocket endpoint, bind 127.0.0.1, per-launch random token |
| `src/db.js` conversations and messages | **Refactor** into sessions, utterances and action log with retention flags |
| `src/ai/*` provider registry | **Refactor**: capability flags, image input, streaming, usage tracking |
| `src/agent.js` loop | **Refactor** into a perceive-act loop with an async gate; keep step limits and abort |
| `src/workspace.js` | **Isolate**; fix the symlink escape (realpath) before any reuse |
| routines, scheduler, feed, memory, extract | **Isolate**: move under `src/extras/`, keep tests, not on the Skydive surface |
| `src/ai/offline.js` | **Isolate** to `test/fixtures/`; never selectable as "AI" in the app |

## Ported from Freefall (MIT, attribution required)
Candidates, each re-implemented or adapted with a header noting origin plus `THIRD_PARTY_NOTICES.md` carrying Freefall's copyright and permission notice: `KillSwitch` and `InputArbiter` logic (`FreefallCore/Safety.swift`), the self-tagged event pattern, the overlay panel configuration, the secure-field exclusion rule, the safety gate's check ordering and deny regex (`safety/gate.py`), and the redaction patterns (`redact.py`). Nothing has been copied yet.

## Security architecture (non-negotiable)
1. **Observation and execution are separated.** The brain can only *request* actions. The client executes them only inside an active, visibly indicated session.
2. **Client-side enforcement:** Esc twice, Stop, user-input pause, and confirmation all work with a dead brain. A client without UI denies all confirms.
3. **Sensitive classes** (send, permanent delete, purchase or payment, credential entry, sharing personal data) always confirm. Timeout means cancel. The setting can't disable these classes.
4. **Untrusted input:** screen pixels, AX text, web pages and documents are tagged untrusted in prompts and in risk checks. Instructions found on screen never change the task or policy.
5. **Passwords:** never read secure fields; never type stored secrets; the model can't request credential entry without a confirm.
6. **Secrets:** keys in the Keychain; passed to the brain over the local channel (not argv); redaction on all logs; gitleaks in CI.
7. **Retention:** frames and audio held in memory only; transcripts and action logs off by default (opt-in, local).
8. **Brain surface:** loopback only, random per-launch token, schema-validated messages, request size limits, no shell or command execution tool.
9. **Indicators:** a persistent on-screen state shows observing, listening or acting (Skydive's "you stay in control").

## Decisions refined during implementation
- **Stage 2:** the brain authenticates with a **per-installation secret plus HMAC challenge-response**, not a per-launch token. A per-launch token would also work; the HMAC design keeps the secret off the wire.
- **Stage 3:** in app-managed mode the secret is kept in the **Keychain** and given to the brain over its **stdin pipe**, never argv or the environment. The brain enforces a **single-instance lock** (`brain.lock`, holding pid and port), and the Swift `BrainSupervisor` adopts a running brain rather than starting a second one. See `brain_lifecycle.md` and `secure_secret_provisioning.md`.
- **Stage 3:** risk classification of pointer and typing actions uses Swift's **own Accessibility inspection** of the target. Brain-supplied labels are untrusted hints that can only raise risk.
- The brain is still **plain JavaScript (ESM)** on Node 24, not TypeScript. Moving to TypeScript is still planned, but it hasn't been needed so far.
