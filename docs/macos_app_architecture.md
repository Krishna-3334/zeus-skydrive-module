# macOS app architecture (Stage 4)

**Zeus Skydrive** is a native menu-bar app built from the existing Swift package at `macos/SkydriveBridge/`. It uses no Xcode project: SwiftPM builds it, and `scripts/build-app.sh` wraps the binary into a signed `.app`.

## Minimum macOS: 14 (Sonoma)

| API | Needs |
|---|---|
| `@Observable` (Observation) | macOS 14 |
| `MenuBarExtra` | macOS 13 |
| `NSHostingView.sizingOptions` | macOS 13 |
| `NSApp.activate()` (no arguments) | macOS 14 |
| `SMAppService.mainApp` (launch at login) | macOS 13 |

The package already declared `.macOS(.v14)`, and `Info.plist` sets `LSMinimumSystemVersion = 14.0`.

## Targets

```
SkydriveProtocol       envelope, HMAC auth, binary frames              (Stage 2)
SkydriveSafety         KillSwitch, SafetyController, ActionGate        (Stage 2–3; +sessionEnded() in Stage 4)
SkydriveBrainClient    BrainClient, BrainSupervisor, SecretStore,      (Stage 2–3; supervisor now reports the planner)
                       ReconnectPolicy
SkydriveAccessibility  AXTargetInspector (read-only, never prompts)    (Stage 3)
SkydriveAppCore        AppFacts/AppPhase state machine, AppModel,      NEW. No UI code, so it is unit- and integration-tested
                       BrainLauncher, BrainLaunchSettings, Prefs
SkydriveApp            @main SwiftUI app: MenuBarExtra, floating       NEW. AppKit/SwiftUI only
                       control bar, settings window, hotkeys
skydrive-bridge        CLI smoke client                                 (unchanged apart from Stage 3 API)
```

## Runtime objects

```
SkydriveApp (@main, SwiftUI App)
 └─ MenuBarExtra ── MenuContent ───────────────┐
 └─ AppDelegate (NSApplicationDelegate)        │ commands
     ├─ AppModel (@MainActor @Observable) ◀────┤
     │   ├─ SafetyController   (one for the app's lifetime; local stop/pause authority)
     │   ├─ BrainLauncher = BrainSupervisor   (spawn or adopt node src/brain/main.js)
     │   ├─ SecretStore = KeychainSecretStore (secret → brain stdin, → HMAC)
     │   └─ BrainClient        (WebSocket, reconnect, reattach; shares the SafetyController)
     ├─ ControlBarController ── ControlBarPanel (NSPanel) ── ControlBarView (SwiftUI)
     ├─ SettingsWindowController ── SettingsView (SwiftUI TabView)
     ├─ HotKeyCenter (Carbon RegisterEventHotKey: ⇧Space, Esc while a session exists)
     └─ local NSEvent key monitor (Esc when our windows have focus)
```

## How the pieces connect

- **Start-up** (`applicationDidFinishLaunching`):
  1. `.accessory` activation policy, so there's no Dock icon. `LSUIElement` in `Info.plist` does the same before launch.
  2. Show the control bar (a preference).
  3. Register the hotkeys.
  4. `model.startBrain()` (a preference).
  
  No permission is requested at start-up: Accessibility is only *read* (`AXIsProcessTrusted`), and there's no screen capture and no microphone.
- **`AppModel.startBrain()`:**
  1. `BrainLaunchSettings.resolve()` finds the brain code and node. A development build bakes both paths into `Info.plist`; environment variables override them.
  2. `KeychainSecretStore.loadOrCreate()` gets the secret.
  3. `BrainSupervisor.ensureRunning(secret:)` adopts or spawns the brain. The secret goes over stdin.
  4. A new `BrainClient` is created on `ws://127.0.0.1:<port>/v1/brain` and connects.
  
  The blocking steps run in a detached task. A generation counter discards results from a superseded start.
- **Events:** `BrainClient.events` (AsyncStream) is consumed on the main actor, and each event updates `AppFacts`. The UI reads `model.phase`, which is derived from those facts, so the UI can't drift from the real state. See `application_state_machine.md`.
- **Crash recovery:** `BrainSupervisor.onCrash` fires and `AppModel` restarts the brain on the same port, at most 3 times in 60 s. The client reconnects by itself. The old session can't be reattached to a new brain, so it is reported as ended, and the user starts a new one.
- **Quit** (`applicationWillTerminate`): unregister the hotkeys, then `model.shutdown()`. That closes the socket and stops a brain the app started (stdin EOF, SIGTERM, then SIGKILL after 3 s). An adopted brain is left running.
  - **Verified on a real launch:** after quitting, no node process remained, the lock file was removed and port 8765 was free.

## Planner selection (Node side)

- `src/brain/main.js` reads `SKYDRIVE_BRAIN_PLANNER`. This variable is on the supervisor's environment allowlist, and its name contains neither SECRET nor KEY.
  - Default `none`: instructions fail with `planner_not_configured`, and the app says that no AI provider is connected.
  - `scripted`: `src/brain/planners/scripted.js`, the same scripted planner the tests use (moved out of the test fixture). It's labelled **"Scripted test planner · not AI"** in the bar, the menu and Settings.
- The brain reports its planner in the ready line and the lock file, so the app labels it correctly even for an adopted brain.

## Development build

```
cd macos/SkydriveBridge
./scripts/build-app.sh           # → build/Zeus Skydrive.app (release, ad-hoc signed)
open "build/Zeus Skydrive.app"
```

`Info.plist` holds `SkydriveRepoRoot`, the absolute path of this checkout, and `SkydriveNodePath` (`command -v node` at build time). So the dev app runs the brain from your checkout. `SKYDRIVE_REPO_ROOT` and `SKYDRIVE_NODE_PATH` override both. A distributable build has to bundle the brain and a signed node; that isn't done yet.

## Decisions

| Decision | Why |
|---|---|
| A SwiftPM executable wrapped by a script, not an Xcode project | Keeps one package, buildable and testable from the command line. No new tooling or dependency. |
| A separate `SkydriveAppCore` library | The state machine and brain wiring are testable with `swift test` without launching UI. |
| Our own `NSWindow` for Settings, not the SwiftUI `Settings` scene | The `Settings` scene is unreliable to open from a menu-bar-only (accessory) app and from a non-activating panel. |
| Carbon `RegisterEventHotKey` for ⇧Space and Esc | Works without Accessibility or Input Monitoring permission. Esc is grabbed only while a session exists. |
| One `SafetyController` per app run | An emergency stop works even before any client exists, and survives client replacement on brain restart. |
| Stop button = local halt plus `safety.emergency_stop` | Ending a session must be immediate and local. The difference from Esc-Esc is only the recorded reason. |
