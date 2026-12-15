# Stage 4 implementation report: native macOS app (2026-12-15)

## Audit (before coding)

The Stage 3 components were reused as they were: `BrainClient`, `BrainSupervisor`, `SecretStore`, `ReconnectPolicy`, `ActionGate`, `SafetyController` and `AXTargetInspector`. Two gaps were found:

1. `src/brain/main.js` had no planner, so every instruction failed with `planner_not_configured`. The full flow could not be tried without faking AI.
   - **Fix:** the existing scripted test planner moved to `src/brain/planners/scripted.js` and became opt-in with `SKYDRIVE_BRAIN_PLANNER=scripted`. It's labelled "not AI" everywhere. The default is still "no provider".
2. `SafetyController` couldn't return to idle when a session ended normally without also clearing a halt.
   - **Fix:** added `sessionEnded()`, which never clears a halt.

## Results

| Check | Command | Result |
|---|---|---|
| Node tests | `npm test` | **43/43 pass** |
| Swift tests | `cd macos/SkydriveBridge && swift test` | **45/45 pass** on 5 runs in a row (≈5.3 s). No leftover brain processes. |
| Debug build | `swift build` | succeeds, no warnings in our code |
| App bundle | `./scripts/build-app.sh` | succeeds: release build, `Info.plist` lints, ad-hoc signature (`Identifier=com.zeus.skydrive`) |
| Real launch | `open "build/Zeus Skydrive.app"` | **works** (details below) |

### What the real launch verified (by inspecting processes, not by clicking)

- The app process started. It spawned `node …/src/brain/main.js --secret-stdin`, with **no secret in argv**. The brain's environment contained only `PATH`, `HOME`, `SKYDRIVE_BRAIN_PORT` and `SKYDRIVE_BRAIN_LOCK`.
- The brain listened on `127.0.0.1:8765` only. The app held an **established** WebSocket connection to it.
- The lock file held `{pid, started_at, port, planner:"none"}`.
- The control bar showed **Ready** at the top centre, and the menu-bar icon appeared. The screenshot is in `docs/screenshots/control_bar_ready.png`.
- Quitting through an AppleEvent quit the app, **stopped the brain, removed the lock and freed the port**.
- This launch created the Keychain item `com.zeus.skydrive.brain` / `installation-secret` in the login Keychain.

**Not done by hand:** clicking Start, typing, Pause, Continue, Stop, the menu items, opening Settings, dragging, ⌃Space and Esc in the running app. I can't drive the UI from this environment. The same commands are verified through `AppModel` against the real `main.js` in the tests below; the SwiftUI and AppKit wiring around them is built but not exercised automatically.

## New tests (17)

**Pure state machine** (`PhaseDerivation`, 4 tests):
- starting, connecting and ready phases;
- Active requires the link, the brain and the local state to agree;
- a halt wins over everything;
- ended sessions show Stopped.

**AppModel against the real brain entry point** (`AppModelIntegration`, 13 tests). These run `src/brain/main.js` with the scripted planner via `BrainSupervisor`, an in-memory secret, a temporary lock file and a free port:

| Test | Area |
|---|---|
| `startsBrainConnectsAndShowsReady` | brain start-up, connection status, UI sync callback |
| `typingInReadyStartsASessionAndStreamsTheReply` | session creation, instruction, streaming |
| `pauseAndContinue` | pause and resume |
| `stopIsStickyUntilANewSession` | stop; can't be undone by events or Continue |
| `escTwiceIsAnEmergencyStopAndOneEscIsNot` | emergency stop, 1 s window |
| `emergencyStopWorksWithNoBrainAtAll` | emergency stop without Node |
| `proposalsAreShownButNeverExecuted` | the gate requires confirmation for an unverified target; reported to the brain as `skipped` |
| `adoptsAnAlreadyRunningBrain` | existing brain adoption; quitting leaves it running |
| `adoptedBrainWithOtherCredentialsShowsDisconnected` | reconnection fails → Disconnected, with a clear message |
| `crashShowsReconnectingRestartsAndEndsTheSession` | brain disconnection, reconnection state, automatic restart, never Active again without a new session |
| `emergencyStopWhileReconnectingStaysStopped` | stop during disconnection survives reconnect |
| `launchFailureShowsError` | missing node and refused script → Error |
| `shutdownStopsTheBrainWeStarted` | application shutdown: process gone, lock released |

## Status

| Feature | Status |
|---|---|
| App target (`SkydriveApp`), SwiftUI lifecycle, AppDelegate, `.app` bundle script, placeholder icon drawn in code | **Implemented**; built and launched |
| Menu-bar extra (status, show/hide bar, start, pause/continue, stop, emergency stop, restart brain, settings, quit) | **Implemented**; built; not clicked by hand |
| Floating control bar (panel, layout, states, transcript, proposals, banners, snapping, multiple displays) | **Implemented**; Ready state seen in the real app; behaviour behind it tested through AppModel |
| State machine (9 phases, derived) | **Implemented, tested** |
| Brain integration (Keychain secret → supervisor → client), crash restart (≤3/min) | **Implemented, tested** (in-memory secret in tests; Keychain used only in the real launch) |
| Emergency stop: Stop button, menu item, Esc-Esc | Logic **implemented, tested**. Carbon Esc hotkey and local monitor **implemented, not tested** (no UI automation). |
| Settings: General, AI, Safety, Privacy, About | **Implemented**; built; not opened by hand. Launch at login uses `SMAppService` and is **untested**. |
| Voice | **Planned**; the button is disabled with a tooltip |
| AI providers | **Planned**; Settings says "No AI provider is connected" |
| Action execution | **Not implemented, by design**: proposals are shown and reported as `skipped` |

## Files

**Created:**
- Swift app: `Sources/SkydriveAppCore/{AppPhase,AppModel,BrainLaunch}.swift`, `Sources/SkydriveApp/{SkydriveApp,ControlBarController,ControlBarView,SettingsView,HotKeys}.swift`, `Tests/SkydriveBridgeTests/AppModelTests.swift`, `scripts/build-app.sh`
- Brain: `src/brain/planners/scripted.js`
- Docs: `docs/macos_app_architecture.md`, `docs/floating_control_ui.md`, `docs/application_state_machine.md`, this report, `docs/screenshots/control_bar_ready.png`

**Modified:**
- `Package.swift` (two targets, two products)
- `BrainSupervisor.swift` (`Running.planner`)
- `Safety.swift` (`sessionEnded()`)
- `IntegrationTests.swift` (helpers made internal so they can be shared)
- `src/brain/main.js` (opt-in planner), `src/brain/run.js` (`plannerName` in the ready line and lock), `test/fixtures/e2e-brain.mjs` (imports the shared planner)
- `.gitignore` (`macos/SkydriveBridge/build/`)

## Known limitations

- **Development build only:**
  - The app runs the brain from this checkout (path baked into `Info.plist`) using your Homebrew node.
  - It's ad-hoc signed, so after a rebuild macOS may ask once whether it can use its Keychain item.
  - There's no notarization and no bundled node.
- **⌃Space** is often taken by macOS's "Select the previous input source"; Settings shows whether registration worked.
- **Esc** is grabbed system-wide while a session exists, so a single Esc does nothing in other apps during a session.
- **Port:** the brain uses port 8765. If something else holds it, the brain fails to start and the bar shows Error.
- **AI:** the default planner is "none". To try the flow, choose Settings › AI › "Scripted test planner (not AI)" and then Restart Brain.
- **Coordinates:** proposal coordinates aren't yet defined relative to a screenshot. The Accessibility lookup is wired but is informational only.
