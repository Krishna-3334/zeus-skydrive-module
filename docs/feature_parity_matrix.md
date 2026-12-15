# Feature parity matrix: Skydive, Freefall, existing project, plan

Labels: **Verified** (observed or tested by us), **Documented** (official OpenAI source), **Partially implemented**, **Not implemented**, **Unknown**, **Not applicable**.
For Freefall, "Implemented" means present in source; none of it was run by us. Existing project = `zeus-skydrive-module/src` as of 2026-12-15 (11 tests passing).

| # | Feature | OpenAI Skydive | Freefall implementation | Existing project | Our planned implementation |
|---|---|---|---|---|---|
| C1 | Sees the screen | Documented | Implemented (`Capture.swift`, SCStream ≤4 fps) | Not implemented | Swift ScreenCaptureKit, change-gated (M1) |
| C2 | Clicks and types in any app | Documented | Implemented (`Executor.swift` CGEvent + AX) | Not implemented | Swift executor (M2) |
| C3 | Its own cursor | Documented; real versus virtual **Unknown** | Partially implemented (companion overlay; real pointer only in Drive) | Not implemented | Overlay agent cursor plus real input; confirm by observation (M2) |
| C4 | Multi-step, cross-app tasks | Documented | Implemented (`brain/loop.py`, max 6 turns) | Partially implemented (text tool loop, no computer tools) | Perceive-act loop in brain (M3) |
| C5 | User input pauses; may retake pointer | Documented | Partially implemented (`InputArbiter` interrupts; no resume) | Not implemented | Arbiter leads to a **paused** state (M2) |
| C6 | Continue or Return resumes | Documented | Not implemented | Not implemented | M2 |
| C7 | Stop button (keeps session open) | Documented | Partially implemented (popover stop) | Partially implemented (`POST /conversations/:id/stop`, API only) | Floating-control Stop (M1) |
| C8 | Esc twice in 1 s exits | Documented | Implemented (`KillSwitch`, client-side) | Not implemented | Port logic to our Swift client (M1) |
| C9 | Waits for slow apps | Documented | Implemented (`_settle`, frame wait budget) | Not implemented | M3 |
| A1 | Launch from ChatGPT icon | Documented | Not applicable | Not applicable | Not applicable (own launcher) |
| A2 | Dock icon launch | Documented | Not implemented (menu-bar app) | Not implemented | M1 |
| A3 | Control+Space toggles session | Documented | Partially implemented (Control+Space is hold-to-talk) | Not implemented | Toggle semantics (M1) |
| A4 | Floating control top-center, draggable to top corners | Documented; visuals **Unknown** | Not implemented | Not implemented | M1 |
| A5 | Minimize (shortcut or X) | Documented | Not implemented | Not implemented | M1 |
| A6 | Dock menu: Send Feedback, Quit | Documented | Not implemented | Not implemented | M5 |
| B1 | Typed requests | Documented | Implemented (popover field) | Partially implemented (API) | Floating control text field (M1) |
| B2 | Voice requests | Documented | Implemented (push-to-talk; cloud STT) | Not implemented | Continuous listening plus VAD (M4) |
| B3 | Cmd+D voice/typing toggle | Documented | Not implemented | Not implemented | M4 |
| B4 | Mute mic while typing | Documented | Not applicable (mic only while held) | Not implemented | M4 |
| B5 | Starts acting mid-utterance | Documented ([M], [O]) | Partially implemented (partials, Live preview) | Not implemented | M4 (stretch) |
| B6 | Interrupt and redirect mid-task | Documented | Partially implemented (interrupt then replan) | Partially implemented (abort only) | M3 |
| D1 | On-screen text replies | Documented | Implemented (`say` bubble) | Not implemented | M2 |
| D2 | Circle where to click | Documented | Implemented (`circle`, `point`, Guide) | Not implemented | M2 |
| D3 | Simple drawings | Documented | Implemented (`arrow`, `highlight`) | Not implemented | M2 |
| D4 | Clear drawing (ask, or hover X) | Documented | Partially implemented (`clear` command; no per-item hover X found) | Not implemented | M2 |
| D5 | Restyle overlay text colors | Documented | Not implemented (not found) | Not implemented | M5 |
| E1 | Review pause before send or permanent delete | Documented (timeout behavior **Unknown**) | Implemented (countdown ≤10 s; timeout = deny; can be disabled) | Not implemented (file delete has **no** confirm) | Client-side countdown; timeout = cancel; can't be disabled for critical classes (M3) |
| E2 | Real-time safeguard on act or say | Documented; policy **Unknown** | Implemented (rules, decider risk, deny list) | Not implemented | Gate in brain plus client enforcement (M3) |
| E3 | No screen, audio or video retention | Documented | Implemented (no frame storage; local timing JSONL) | Not implemented (stores all transcripts and tool args) | Off by default (M3) |
| E4 | Untrusted screen text can't override instructions | Unknown (not stated) | Implemented (prompt rule; untrusted labels) | Not implemented | M3 (required by our security spec) |
| E5 | Password fields never read | Unknown | Implemented (`AXSecureTextField` excluded) | Not applicable | M2 |
| F1 | Model speed (Default/Fastest) | Documented | Not implemented | Not implemented | Maps to model tier (M5) |
| F2 | Action speed (Deliberate/Balanced/Fast) | Documented | Not implemented | Not implemented | Inter-action delays (M2) |
| F3 | Custom instructions | Documented | Not implemented (not found) | Partially implemented (agent `persona`) | M3 |
| F4 | Usage metering | Documented | Not implemented | Not implemented | Local meter (M5) |
| F5 | 50% usage pause | Documented | Not applicable (BYO key) | Not implemented | Optional budget pause (M5) |
| F6 | Out-of-usage and credits | Documented | Not applicable | Not implemented | Not applicable |
| F7 | Permission onboarding | Documented | Implemented (`OnboardingView`) | Not implemented | M1 |
| F8 | Opens chats in ChatGPT or Codex | Documented | Not applicable | Not applicable | Not applicable |
| K1 | API keys in Keychain | Unknown (OpenAI-hosted) | Implemented (`KeychainWrite.swift`) | Not implemented (env vars) | M1 |
| K2 | No keys in logs | Unknown | Implemented (`redact.py`) | Not implemented | M3 |

Summary: Skydive is all **Documented** or **Unknown**, never **Verified**. Freefall implements 21 of the 37 Skydive rows in some form (14 fully, 7 partly), and several of those differ from Skydive in behavior. The existing project implements **none** of the Skydive rows fully; 5 are partial: C4, C7, B1, B6, and F3 (via the agent persona).
