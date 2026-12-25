# Target architecture (proposal, awaiting review)

> **Superseded 2026-12-15** by `final_architecture_decision.md`. The Freefall source analysis showed that native Swift is the right client; Electron is no longer recommended. Kept for history.

Derived from the documented behavior in `skydive_reverse_engineering.md`. Nothing here has been built yet.

## Decision 1 (blocking, needs the owner): the client platform

Skydive's P0 features (seeing the screen, clicking and typing in any app, the global hotkey, an overlay above all windows, pausing when the user moves the mouse) **can't be built in a web page.** Browsers can't drive other apps. Options:

| Option | What it is | Fidelity to Skydive | Cost | Risk |
|---|---|---|---|---|
| **A. Native macOS app (Swift)** | ScreenCaptureKit for the screen; Accessibility (AX) API plus CGEvent for clicks, keys and the user-input monitor; NSPanel overlay; global hotkey | Highest. Same OS mechanisms Skydive documents (Screen Recording plus Accessibility permissions) | High; needs Xcode, signing, macOS dev skills | Notarization and permission UX |
| **B. Electron or Tauri desktop app** | Desktop capture for the screen; a native input module for mouse and keys; a transparent always-on-top window as the overlay | Medium-high; same permissions | Medium; reuses the JS stack and this backend | Native input modules, overlay click-through edge cases |
| **C. Sandboxed-VM web app** | The agent drives a virtual desktop or browser in a container, streamed to a web page with the overlay drawn in the page | Low. It's not *your* computer, which is Skydive's whole premise | Lowest | Would misrepresent the product if called "Skydive parity" |

**Recommendation: B (Electron) for the first milestone.** It reuses the existing Node backend and tests, ships fastest, and needs the same macOS permissions as the real product. Swift (A) is the long-term high-fidelity path. C is useful only as a safe dev and test harness.

## Decision 2 (blocking): the computer-use model

Skydive needs a model that takes screenshots in and returns UI actions. Our provider layer must support a provider that offers a computer-use tool. Candidates to verify against current docs before Stage E: OpenAI (Responses API computer-use tool), Anthropic Claude (computer-use tool), Google Gemini (computer-use model). Gemini via the existing `src/ai/gemini.js` covers only text and function calling today. Needed from the owner: which provider and keys are available.

## Components

```
┌──────────────────────── Desktop client (Electron, macOS) ────────────────────────┐
│ Floating control (top-center, draggable to top corners): text field, mic, Stop,  │
│   Continue, minimize X, settings                                                 │
│ Overlay window (transparent, click-through): agent cursor, on-screen text,       │
│   annotations and drawings (each with hover X), restyle on request               │
│ Native bridge: screen capture · input injection · user-input monitor ·           │
│   global hotkey (Shift+Space) · Esc-Esc in 1 s · Cmd+D voice/typing               │
│ Permission onboarding: Screen Recording, Accessibility, Microphone               │
└───────────────▲──────────────────────────────────────────┬───────────────────────┘
                │ SSE events (actions, text, annotations)  │ REST (requests, stop, continue, confirm)
┌───────────────┴──────────────── Local runtime (existing Node server) ────────────┴┐
│ Session manager (reuses conversations and messages tables)                       │
│ Agent loop (reuses agent.js pattern): observe(screenshot) → model → action       │
│   → safety gate → execute via client → observe                                   │
│ Safety gate: sensitive-action classifier (send, delete, share info) → review     │
│   pause with a few-second countdown and confirm; policy check before act or say  │
│ Speed: action-speed delays (Deliberate/Balanced/Fast); model-speed → model tier  │
│ Providers: gemini (exists) · openai-compatible · anthropic; each declares        │
│   capabilities {text, tools, computer_use, streaming, usage}                     │
│ Usage meter: active typing and listening time; 50% pause prompt                  │
│ Retention: screenshots and audio in memory only, never written to disk;          │
│   transcript and action log kept only if a safety flag fires (configurable)      │
│ STT: streaming speech-to-text provider (interface only until chosen)             │
└──────────────────────────────────────────────────────────────────────────────────┘
Parked modules (kept and tested, not part of the Skydive surface): routines, scheduler, feed, memory, workspace.
```

## Event protocol (client and runtime)

- Runtime to client (SSE): `action {kind: click|type|key|scroll|move, x, y, text}`, `say {text}`, `annotate {id, shape, rect, label}`, `clear_annotation {id}`, `confirm_required {id, summary, countdown_s}`, `paused {reason: user_input|usage_50}`, `done`, `error`.
- Client to runtime (REST): `POST /sessions`, `POST /sessions/:id/input {text}`, `/stop`, `/continue`, `/confirm/:id {approve}`, `/observation {screenshot, cursor, focused_app}`.
- **User input always wins.** The client stops injecting the moment it sees real mouse or key events, and reports `paused`.

## Security boundaries

- Injection runs only inside an active, visible session. The hotkey, Stop and Esc-Esc always work.
- No arbitrary shell execution. The tool set is UI actions only.
- API keys stay in the runtime (env or the macOS Keychain), never in the client renderer.
- Local API bound to 127.0.0.1 with a per-launch random token (replaces the static token, audit #4).
- `realpath`-based file sandbox (audit #5). Confirmation gate on destructive actions (audit #3).

## Testing strategy

- Unit and integration: the existing `node:test` suite, extended for the safety gate, speed timing and the provider contract (with recorded fixtures, clearly labelled).
- Provider integration: opt-in live tests that run only when keys are present.
- End-to-end: Option C's sandboxed browser as the harness, with the documented demo tasks (dark-mode guidance and toggle, the chart-and-legend edit).
- Manual on macOS: permission onboarding, hotkeys, user-input takeover.

## Deployment

Local-first desktop app (signed and notarized DMG later). The runtime is bundled into the app. No cloud component is needed except the model and STT providers.
