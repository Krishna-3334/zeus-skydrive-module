# zeus-skydrive-module

An independent project to recreate the documented behavior of **OpenAI Skydive**, the real-time computer-control mode in the ChatGPT macOS app. It is kept separate from the Zeus codebase.

**Status: usable local prototype (2026-12-24).** A native macOS app takes typed or spoken requests, watches the screen while a session is active, moves the pointer, types, draws on the screen, asks before consequential actions, and can be stopped at any moment. What works, what is limited and what is missing: [docs/feature_status.md](docs/feature_status.md).

<p align="center">
  <a href="docs/demo/multitasking.mp4"><img src="docs/demo/multitasking.gif" width="400" alt="Zeus Skydrive switches to Desktop 2, searches Safari, returns to Desktop 1 and finishes a calculation in Calculator"></a>
</p>

<p align="center"><em>Two desktops, one command bar, using local commands. Waits are edited out and the desktop indicator was added in editing. <a href="docs/demo/multitasking.mp4">Watch the video</a>.</em></p>

## Run it

Requires macOS 14+, Xcode or the Swift 6 toolchain, and Node 22.5+ (tested with Node 24.7 and Swift 6.4).

```bash
npm install                                   # only if node_modules/ is missing (one dependency: ws)
cd macos/SkydriveBridge
./scripts/build-app.sh                        # creates build/Zeus Skydrive.app
open "build/Zeus Skydrive.app"
```

The first session needs two permissions, which only you can grant in System Settings › Privacy & Security: **Screen & System Audio Recording** (to see the screen) and **Accessibility** (to click and type). The microphone is requested the first time you click it.

The build script uses `SKYDRIVE_SIGN_IDENTITY` if supplied, then the certificate fingerprint in `macos/SkydriveBridge/.signing-identity` (local, ignored by Git). If the pinned identity is unavailable the build stops. Without either setting a fresh checkout uses ad-hoc signing, which can require new permissions after every build. Keep using the same signed app at the same path. Switching from an ad-hoc copy may require granting permissions again. The app is not notarized.

To start without AI whatever was saved before: `open "build/Zeus Skydrive.app" --args -plannerMode local`

## Use it

A blue blossom floats at the top of the screen with a status pill under it.

- **Type** in the "Control computer" field and press Return. Click the blossom to show or hide the field; Shift+Space shows or hides everything.
- **Speak**: press Control+Shift+Space from any app. Pause or tap the shortcut again to send. In the composer, Command+D starts or cancels speech.
- **Follow-ups** are opt-in under Settings → AI → Voice. Start with the mic. When a voice request finishes, the mic reopens if the composer is visible and the session is active. Say “stop listening” or press Esc to end. Turning on spoken replies turns off listening for follow-ups. Choose a pause of 0.8, 1.6 or 2.4 seconds.
- **Point and click** with “show me Save” then “click it” within 15 seconds. A local follow-up requires the same unique control, app and position. A new session or pause clears the reference.
- **Video playback** supports “jump to 10 minutes”, “rewind” (10 seconds) and “fast forward 30 seconds” in vision mode. Local YouTube slider data takes priority. If a fresh slider reading confirms playback, the transcript says so. Otherwise it reports the click as unverified.
- **Timing** appears in the details card. Time to first action includes approval time and excludes speech recognition and the target app’s response. Settings → Safety → Action speed adjusts inter-step pauses. Waiting for a target, a fresh frame or approval can take longer.
- **Approve**: consequential actions show a yellow card. Not answering within 10 seconds means no.
- **Stop**: the red Stop button, or Esc twice within a second. Moving the mouse or typing while it works pauses it.
- **Interrupt**: send a new request; it replaces the running one.

### Who decides what to do (Settings › AI › Planner)

| Planner | AI? | Leaves this Mac? | Notes |
|---|---|---|---|
| Simple commands (default for new installs) | No | Nothing | Fixed phrases; say "help" |
| AI provider: Ollama | Yes | Nothing, with a locally stored model | Measured at 2.5 to 20 s per action that needs the model, depending on how busy the Mac is; controls it can name directly are immediate. Set it up in Settings › AI › Ollama, model `qwen3.5:2b`. Ollama models that run in the cloud do send data |
| ChatGPT via Codex | Yes | Screenshots and tasks go to OpenAI | Uses your Codex ChatGPT login and plan allowance |
| AI provider: Gemini, Claude, OpenAI, others | Yes | **Screenshots and your requests go to that company** | Needs your own API key |
| Live screen stream: Gemini with model `gemini-3.8-live` | Yes | **About one screen frame a second goes to Google for as long as a request runs** | Needs your own API key. Untested with Google, see [Live perception](docs/feature_status.md#live-perception) |
| Scripted test planner | No | Nothing | For development |

Settings saved by an earlier version are kept, so an existing install may still be set to a cloud provider. The line under the text field always says which one is running. After a change, choose Restart Brain.

Simple commands, for example: `open Notes`, `open github.com in Safari`, `click Save`, `show me Save`, `type "hello"`, `press cmd+n`, `scroll down`, `what's on my screen`, and steps joined with "then": `open TextEdit then press cmd+n then type "hello"`.

### ChatGPT and Claude

In Settings › AI, choose **ChatGPT via Codex** and **Test Connection**. If needed, use **Sign in with ChatGPT** to open the Codex browser login. Keep the model set to `auto` or enter an available image-capable model. Choose **Use ChatGPT via Codex** and **Restart Brain**. Testing checks local login only. For a live check, open a non-sensitive window and ask “Answer only, what is on screen?”

Requires a recent Codex CLI in Homebrew, /usr/local/bin, ~/.local/bin, Codex.app or the OpenAI VS Code extension. Each AI step starts a separate ephemeral Codex request. A private temporary image is removed when the request finishes. The token counter reports model usage, not remaining plan allowance. Repeated steps can consume substantial usage.

**Anthropic Claude** uses an Anthropic API key with separate billing. Its optional ChatGPT fallback is off by default. Enabling it allows the same screenshot and task context to go to OpenAI after network failures, timeouts, server errors or rate limits. It uses the Codex default model. Restart Brain after changing this option.

### What always asks first

Clicking anything whose name suggests sending, deleting, paying, signing in, sharing, installing or security; Return or a typed line break anywhere except search fields, TextEdit and Notes; pasting or pressing Return in a terminal; deleting outside a text field; opening Terminal, System Settings and similar apps; web addresses carrying sign-in details or a lot of data; and clicks on something nobody can name. After you allow an action the target is read again, and nothing happens if it changed. Password fields and Skydrive's own windows are always refused.

## Tests

```bash
npm test                                      # Node: brain, planners, protocol, providers
cd macos/SkydriveBridge && swift test         # Swift: gate, app model, interface, latency (starts the real local brain)
swift run skydrive-probe live                 # optional, whole path on a separate test app; takes the keyboard for a few seconds
swift run skydrive-probe                      # optional, real screen capture and input on its own test window; needs both permissions
```

`SKYDRIVE_SNAPSHOT_DIR=/some/folder swift test --filter Interface` also saves pictures of the interface, rendered off screen.

More detail: `docs/macos_app_architecture.md`, `docs/swift_node_protocol.md`, `docs/protocol_security.md`, `docs/stage8_api_key_setup.md`. The `stage*` documents are dated reports and describe the project as it was then.

## Legacy REST runtime (from session 1, modeled on an unrelated product)

Requires Node 22.5 or later (uses the built-in `node:sqlite`). The only npm dependency, `ws`, is used by the brain, not this runtime.

```bash
cp .env.example .env   # optional
npm test               # all Node tests (backend, brain protocol, brain lifecycle)
npm start              # API on http://localhost:4317 (there is no frontend yet; / returns 404)
```

With no `GEMINI_API_KEY` set, the server falls back to `AI_PROVIDER=offline`, a **rule-based test fixture, not an AI model**. Use it only for development and tests.
