# Stage 6: stability, real-Mac validation, voice input

"Real Mac" means it ran on this Mac against real macOS services. "Simulated" means fakes in automated tests.
The real-Mac checks run through `swift run skydrive-probe`, a development tool, from a terminal that already has Screen
Recording and Accessibility permission. They use the same capture, executor and AppModel code as the app. The packaged
app itself was **not** launched in this stage, for the reason given under Signing.

## Results
| Item | Result | Kind |
|---|---|---|
| Pause → Continue race | Fixed: the brain's echo of a pause this app requested (`user`, `user_takeover`) no longer re-pauses locally; pauses the brain starts still do. A regression test fails without the fix and passes with it. | Simulated (real brain, fake screen) |
| Signing / Keychain | `build-app.sh` now signs with a stable identity (`$SKYDRIVE_SIGN_IDENTITY`, else the first Apple Development identity), chosen by hash so no certificate name is printed. Designated requirement: bundle id + Apple-anchored development certificate, which is stable across rebuilds. Not yet seen working: the first launch of the new build will ask once (the existing item trusts an old ad-hoc build). Choosing Always Allow should stop the prompts. | Real build; the prompt behaviour is unverified |
| Keychain declined | A clear message with recovery steps replaces a bare status code | Code only |
| Stale coordinates | A proposal whose frame is unknown, evicted or **older than 20 s** is refused. Frame geometry is dropped whenever capture stops. | Simulated + real (probe B: geometry dropped on pause) |
| Gemini request format | Re-checked against the current docs (request shape, error table, retry guidance) | Docs |
| Gemini resilience | 30 s per-attempt timeout; retries only 408/429/5xx/network with exponential backoff, jitter and `Retry-After`; at most 2 retries; never retries 400/401/402/403/404 or a user stop; plain-language error kinds; a reply must be a JSON object. A real bug was found and fixed: a missing `Retry-After` header meant an immediate retry. | Simulated (fake fetch) |
| **Gemini against the real API** | **Not tested: no key is stored.** To configure: Settings › AI › paste the key › Save, choose "Gemini" as the planner, then Restart Brain. | none |
| ScreenCaptureKit | Real frames; 3.6 fps while the screen changes, under the 4 fps cap; 1280×832 JPEG, 129–264 KB; sequence increasing; no frames after stop; an unchanging screen sends heartbeats only | **Real Mac** |
| Frames → brain | Production AppModel + ScreenFrameSource + real Node brain: real frames crossed the binary WebSocket and the brain reported `frame 1280x832`. Capture stopped on pause and emergency stop and resumed on Continue. | **Real Mac** |
| Executor on a real window | On the probe's own test window: click pressed the button once (via `ax-press`); typing put "hello skydrive" in the field (`ax-insert`); a password field was refused and nothing was typed; a key chord was posted. The probe types only after checking that its own field has keyboard focus. | **Real Mac** |
| Executor event fallback (CGEvent clicks/typing) | Not exercised for real: AX handled every action | Simulated only |
| Takeover on real input | Not tested for real (the model logic is tested) | Simulated |
| Overlay on screen | Not visually verified | none |
| Voice input | Built: push-to-talk mic button, listening indicator with live text, cancel on Esc/Pause/Stop/disconnect/typing, 60 s limit, permission asked on first mic press only. On-device recognition is required unless the user allows Apple's servers (Settings › AI › Voice); the bar says which is in use. Audio is not stored. | State machine simulated (7 tests). **Real microphone not tested.** |
| Multi-display | Mapping uses each frame's own display geometry (left, above and offset displays tested). Capture still uses only the **main display**, and there's no display picker. This Mac has one display. | Simulated |

## Finding from the probe
An Accessibility action on an element of the **calling process** runs synchronously on the calling thread. The
executor must therefore run on the main thread if it might target our own windows. `AppModel.run` already does.

## Tests
- `npm test`: **58/58**.
- `swift test`: **81/81** (6 new suites: voice, multi-display, staleness, pause race).
- `skydrive-probe`: all real-Mac checks passed. The still-screen check is now informational, because whether the screen is still depends on what else is moving.
- `build-app.sh`: built and signed with the stable identity.

## Remaining limitations
- Gemini has never been called for real.
- The packaged app hasn't been launched since this stage's changes; the first launch needs your Always Allow on the Keychain prompt.
- Voice hasn't been tried with a real microphone or speech permission.
- Takeover hasn't been tried with real input, and the overlay hasn't been seen on screen.
- Capture covers the main display only.
- Frames are 130–260 KB each. That's fine for one screenshot per planning step, but heavy if every frame went to the cloud.
