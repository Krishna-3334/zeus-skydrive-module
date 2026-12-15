# zeus-skydrive-module

An independent project to recreate the documented behavior of **OpenAI Skydive**, the real-time computer-control mode in the ChatGPT macOS app. It is kept separate from the Zeus codebase.

**Status: Stage 4, first launchable macOS app.**
- **What runs:** a native Swift menu-bar app (`macos/SkydriveBridge`) with a floating control bar. It starts a local Node "brain" (`src/brain`) and talks to it over an authenticated, versioned WebSocket. You can create sessions, send text instructions, watch streamed replies, pause, continue and stop.
- **No AI provider is connected yet.** For trying the flow there's an opt-in *scripted test planner*, which is not AI.
- **No screen capture, clicking or typing is implemented.** Proposed actions are shown and never executed.

Start with:
- `docs/stage4_implementation_report.md`: current status, test results, limitations
- `docs/macos_app_architecture.md`, `docs/floating_control_ui.md`, `docs/application_state_machine.md`
- `docs/swift_node_protocol.md`, `docs/brain_lifecycle.md`, `docs/swift_reconnection.md`, `docs/secure_secret_provisioning.md`
- `docs/skydive_reverse_engineering.md`, `docs/feature_parity_matrix.md`, `docs/final_architecture_decision.md`, `docs/implementation_roadmap.md`

## Run the macOS app (development build)

Requires macOS 14+, Xcode or the Swift 6 toolchain, and Node 24.

```bash
npm install                                   # ws (the brain's only dependency)
cd macos/SkydriveBridge
./scripts/build-app.sh                        # → build/Zeus Skydrive.app
open "build/Zeus Skydrive.app"
```

The bar appears at the top of the screen and the app lives in the menu bar. With no AI provider connected, instructions report that. To try the flow, choose Settings › AI › "Scripted test planner (not AI)", then click Restart Brain.

Tests: `npm test` (Node) and `cd macos/SkydriveBridge && swift test` (Swift, including integration tests that launch the real brain).

## Legacy REST runtime (from session 1, modeled on an unrelated product)

Requires Node 22.5 or later (uses the built-in `node:sqlite`). The only npm dependency, `ws`, is used by the brain, not this runtime.

```bash
cp .env.example .env   # optional
npm test               # all Node tests (backend, brain protocol, brain lifecycle)
npm start              # API on http://localhost:4317 (there is no frontend yet; / returns 404)
```

With no `GEMINI_API_KEY` set, the server falls back to `AI_PROVIDER=offline`, a **rule-based test fixture, not an AI model**. Use it only for development and tests.
