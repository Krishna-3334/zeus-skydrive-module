# Stage 5: Freefall component integration

Selected Freefall (MIT) code was adapted into the existing app. There is no second app, no second transport, and no Python. Every reused file names its origin in a header, and `THIRD_PARTY_NOTICES.md` lists them with the MIT notice. Freefall itself was not modified: `git status` in `/Users/krishnakaushik/freefall` shows 0 changes.

## The flow, end to end
```
ScreenCaptureKit (SkydriveCapture) ── JPEG ≤1280 px, ≤4 fps, change-gated, 1 in flight
   └─ AppModel.deliver ─ BrainClient.sendFrame ─ existing binary WebSocket frame ─▶ Node brain
Node vision planner (Gemini) ─ action.propose {frame_id, x, y in frame pixels} ─▶ Swift
Swift: SafetyController gate (own AX lookup at the mapped point) ─▶ observe-only | denied | skipped (execution off)
       | needs confirmation ─▶ Allow / Don't Allow card, 10 s timeout = cancel
       ─▶ final checks (session active, link up, not expired) ─▶ ComputerExecutor (AX first, tagged CGEvents)
Overlay shows proposed / confirming / executing / done / refused at the real screen point.
TakeoverMonitor: untagged user input while an instruction runs ─▶ pause.
```

## Status
| Area | Status | Evidence |
|---|---|---|
| Continuous capture, change gate, sampler, backpressure | Implemented. Sampler, gate and geometry are tested; capture is **untested on real ScreenCaptureKit** | `CaptureSampling` tests |
| Frames over the existing binary transport | Implemented and tested end to end with a fake frame source and the real brain | `framesFlowOnlyWhileTheSessionIsActive` |
| Capture only while a session is active (stops on pause, stop and Esc) | Implemented and tested | same test, plus `observationOffMeansNoCapture` |
| Screen Recording permission | Asked once, only when a session starts with observation on | `missingPermissionAsksOnceAndExplains` |
| Gemini image provider (`gemini-3.8-flash`, inline JPEG, JSON mode) | Implemented; tested with a fake `fetch`. **Never called against the real API (no key)** | `test/brain.vision.test.js` |
| Vision planner loop | Implemented and tested with a fake provider | same |
| Executor (click, double click, move, scroll, type, keys) | Implemented and tested with a recording poster and fake AX. **Never run against real apps** | `Executor` tests |
| Confirmation (Allow, Don't Allow, timeout, pause or Esc withdraw it) | Implemented and tested | `ComputerUseFlow` tests |
| Password fields never typed into | Implemented and tested (fake AX) | `neverTypesIntoAPasswordField` |
| Takeover pauses | Model logic tested; NSEvent monitor **untested** with real input | `userTakeoverPauses` |
| Overlay | Implemented and built; **not seen on screen yet** | none |
| Spoken replies (on-device TTS, off by default) | Implemented; **untested** | none |
| Voice input (speech to text) | **Not built**; the mic button stays disabled | none |
| OpenAI and Anthropic providers | **Not built** | none |

## Safety decisions
- Clicking and typing are **off by default** (Settings › Safety). While off, proposals are shown on the overlay and reported as `skipped`.
- An action can run only after all of these pass:
  1. Swift's own gate, which uses Swift's Accessibility reading at the mapped point; brain labels are hints only.
  2. Confirmation, whenever the gate asks for it.
  3. A re-check, right before input, that the session is active, the link is up and the proposal hasn't expired.
- A proposal that names a frame Swift no longer remembers is refused. It is never mapped with another frame's geometry (a bug found and fixed by this sprint's tests).
- Brain proposals of unknown types, `run_shell` included, have no executor mapping, so they never run.

## Known limitations
- Rapid Pause and then Continue, before the brain acknowledges the pause, can leave the session paused, because the late acknowledgement re-pauses it. That fails safe, but it's a nuisance.
- Each rebuild is ad-hoc signed with a new signature, so macOS asks for your login password before the rebuilt app can read its saved brain secret. Fix: sign with a stable local identity.
- Only the main display is captured.
- The Accessibility prompt appears when you turn on "click and type". Until it's granted, AX targets can't be read, so every click needs confirmation.

## Tests run
`npm test` 52/52. `swift test` 69/69, with no leftover brain processes. `scripts/build-app.sh` builds `Zeus Skydrive.app`.
