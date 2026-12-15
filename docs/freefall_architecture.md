# Freefall architecture (as implemented)

Source references are in `freefall_source_analysis.md`.

```
┌──────────────────────── Freefall.app (Swift, macOS 14+) ─────────────────────────┐
│ FreefallApp: NSStatusItem + NSPopover (ask field, mode switch, task list),       │
│   Settings, Onboarding, History                                                  │
│ FreefallClient:                                                                  │
│   ScreenCapturer (SCStream ≤4 fps, ≤1280px, JPEG 0.7, change-gated, masking)     │
│   InputTap (CGEventTap listen-only) → InputArbiter / KillSwitch (FreefallCore)   │
│   Executor: dry-run | background (AX → CGEventPostToPid) | drive (CGEventPost)   │
│             | guide (no acting)                                                  │
│   AX: element table #N, secure-field exclusion                                   │
│   Audio (AVAudioEngine, hold ⌃Space) · Speech (AVSpeechSynthesizer)             │
│   OverlayPanel (NSPanel .screenSaver, click-through, sharingType=.none):         │
│     companion cursor, bubble, ink, confirm pill                                  │
│   BrainProcess (spawns Python, keys via child env) · KeychainWrite               │
└─────────────▲───────────────────────────────────────────────┬────────────────────┘
              │ WebSocket ws://127.0.0.1:8765/v1/session      │
              │ JSON envelopes + binary media (13-byte header)│ JSON Schema v1 (protocol/)
┌─────────────┴─────────────── Brain (Python, `freefall serve`) ┴──────────────────┐
│ server/session.py, dispatch.py   instant.py (regex fast path, no model)          │
│ brain/loop.py: per turn newest frame + context → provider.stream()               │
│   → LineParser → each complete line → SafetyGate.assess (concurrent)             │
│   → finalize (confirm in order) → command to client → result → verify/replan     │
│ providers/: openai, anthropic, gemini, gemini_computer_use, openai_compatible,   │
│   chatgpt (Codex CLI), realtime                                                  │
│ decide/: fast typed judgments (risk, done, for-me)                               │
│ audio/: STT (cloud / OpenAI-compatible), energy VAD                              │
│ live/: realtime agent with act/find/check/say/task tools (preview)               │
│ mcp/: MCP server (stdio, or HTTP with bearer on 127.0.0.1)                       │
│ telemetry: local JSONL timing                                                    │
└──────────────────────────────────────────────────────────────────────────────────┘
```

## Request flow (planner mode)
1. The user holds Control+Space. The app streams PCM, and STT returns partials. Alternatively the user types in the popover.
2. The brain checks the instant-command regex first; if it matches, it emits DSL lines immediately.
3. Otherwise `Brain._turn` takes the newest frame, builds the prompt (task, recent actions, element table), and streams the provider.
4. Each completed line is parsed. `SafetyGate.assess` runs concurrently with the stream (rules, then a decider risk score).
5. Verdicts are finalized in order. `confirm` sends `confirm.request` and the client shows a countdown pill. Timeout or Cancel means deny.
6. The client executes in the current mode, reports the result, and new frames flow back. The brain verifies `done` with the decider.
7. User input, checked by the client's `InputArbiter`, either interrupts (NACK `user-input`) or kills everything (Esc twice, NACK `escape`).

## Notable design decisions
- **Safety-critical input handling lives in the client** (kill switch, arbiter, held-key release, confirm UI). It keeps working if the brain stalls.
- **Model-agnostic DSL** instead of vendor computer-use tool APIs. Any vision model can drive it, but grounding accuracy depends on the model reading pixel coordinates, mitigated by AX `#N` elements.
- **Background mode as default.** It acts through AX without moving the pointer. This is a Freefall invention, and it differs from Skydive (see `skydive_vs_freefall.md`).
- **Versioned JSON Schema protocol** checked by Python, Swift and Rust tests. This is what makes multiple clients possible.
- **Local-first.** Loopback-only brain, no telemetry, keys in the Keychain.
