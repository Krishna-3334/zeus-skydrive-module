# Implementation roadmap

Estimates assume one experienced engineer familiar with Swift and macOS APIs. They are rough planning numbers, not commitments. Each milestone ends with tests passing and a manual check on a real Mac.

## M0: Foundations (2–3 days)
- Run Freefall's Python and Swift tests **from a copy outside its repo** to confirm the reference behavior we rely on.
- Run vendor docs checks (Context7) for computer-use APIs: Gemini computer use, OpenAI computer-use tool, Anthropic computer-use tool. Record request shapes and limits.
- Write `protocol/skydrive-protocol.v1.json` (session, frame meta, utterance, action request, action result, confirm request and reply, pause, resume, stop, say, annotate, clear, state). Add schema tests in Node.
- Fix the open security issues in the existing backend: realpath sandbox, abort on disconnect, constant-time token compare, delete confirmation. Move parked modules to `src/extras/`.
- Add `THIRD_PARTY_NOTICES.md` (Freefall MIT notice) before any port.
- **Exit:** schema tests green; existing 11 tests plus security regression tests green.

## M1: Swift shell (4–6 days)
- SwiftPM app `macos/` with menu-bar and Dock presence, onboarding (Screen Recording, Accessibility, Microphone), Keychain key storage.
- Floating control: top-center, draggable to top corners, text field, Stop, minimize X. Control+Space toggles start, minimize and stop.
- Kill switch (Esc twice in 1 s) and Stop working **with no brain connected**.
- ScreenCaptureKit capture (change-gated, downscaled JPEG, own windows excluded) streaming to the brain over WebSocket.
- **Exit:** swift-testing unit tests for the kill switch and protocol decode; manual: frames arrive, Stop and Esc-Esc work.

## M2: Acting and overlay (5–7 days)
- Executor: click, type, key, scroll and drag via CGEvent with self-tagged events; AX press and insert with read-back verification; secure-field exclusion.
- Listen-only event tap feeds an input arbiter: user input leads to **paused** state; Continue button or Return resumes (Skydive behavior, not Freefall's stop).
- Overlay `NSPanel`: agent cursor, text bubble, circle, arrow, highlight; per-drawing hover X; click-through; excluded from capture.
- Action speed: Deliberate, Balanced, Fast.
- **Exit:** end-to-end against a fixture app (type into a field, press a button, read the result via AX), done in a test target like Freefall's `FixtureApp`.

## M3: Brain and safety (6–8 days)
- Provider v2: image input, streaming, capability flags, usage accounting. Gemini first, then OpenAI and Anthropic.
- Perceive-act loop: newest frame plus AX element list, then model, then action requests, then results, then verify. Step and time limits; replan on interrupt or redirect.
- Safety gate: deny rules, always-confirm classes, model risk score with timeout and local fallback. Client countdown (timeout = cancel). Untrusted-content tagging. Log redaction.
- Custom instructions. Retention: nothing persisted by default.
- **Exit:** gate unit tests (send, delete, pay, password, injection text on screen), a provider contract test with recorded fixtures, and opt-in live provider tests.

## M4: Voice (4–6 days)
- Session-scoped mic with energy VAD; streaming STT (choose provider; consider on-device options); Cmd+D toggles voice and typing; mute while typing.
- Spoken replies via AVSpeechSynthesizer; barge-in stops speech.
- Stretch: start acting on partial transcripts.
- **Exit:** WAV-fixture STT tests; manual voice round trip.

## M5: Parity polish (3–5 days)
Model speed tiers, overlay text restyling, local usage meter and optional budget pause, Dock menu (Send Feedback, Quit), signed build.

**Total: about 24–35 working days** to a first build that covers the documented Skydive feature set. The largest uncertainties are grounding accuracy of the chosen model (M3) and how Skydive's own cursor and confirm timeout really behave (needs observation).

## Risks
| Risk | Mitigation |
|---|---|
| No access to Skydive, so UX details are guessed | Request recordings; keep visuals configurable; mark Unknowns in the matrix |
| Model grounding (clicking the right pixel) is unreliable | AX element targeting first; pixel clicks second; verify after acting |
| macOS permission resets on each unsigned rebuild (Freefall documents this) | Stable local signing identity from M1 |
| Prompt injection from screen content | Untrusted tagging, client-enforced confirm classes, no shell tool |
| Porting Freefall logic subtly changes behavior | Port its tests alongside the logic |
| Scope creep into Freefall-only features | Parity matrix is the scope gate |

## Testing strategy
Unit tests (swift-testing, node:test) for every safety path; a protocol schema conformance test on both sides; fixture-app end-to-end tests with no real model; recorded-provider contract tests; opt-in live-model tests; a manual macOS checklist per milestone (permissions, hotkeys, takeover, kill switch). CI on macOS with secret scanning.

## Next 30-minute session
1. Run Freefall's tests from a scratch copy (Python with a temporary venv that has pytest; Swift via `app/scripts/test.sh` in the copy) and record results.
2. Check the vendor computer-use APIs in current docs and record findings in `docs/provider_computer_use.md`.
3. Draft `protocol/skydrive-protocol.v1.json` plus Node schema tests.
4. Get owner sign-off on this decision, especially the Node versus Python brain question.
