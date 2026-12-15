# OpenAI Skydive versus Freefall

Skydive evidence: **Documented** (OpenAI blog [O] or Help Center [H], see `skydive_reverse_engineering.md`) or **Unknown**. Nothing about Skydive is *Verified*, because we have no access to it. Freefall evidence: verified in source (file refs in `freefall_source_analysis.md`) unless marked README-only.

## Where Freefall differs from Skydive (the important part)

| Topic | Skydive (documented) | Freefall (in source) | Implication for us |
|---|---|---|---|
| Main surface | Floating control **top-center**, draggable to either top corner; minimize with X or the shortcut [H] | Menu-bar popover plus an on-screen companion cursor; no top-center bar | Build Skydive's floating control. Don't copy the popover |
| Hotkey semantics | Control+Space **starts** a session; pressing it again minimizes or stops [H][O] | Control+Space is **hold-to-talk** | Use Skydive's toggle semantics |
| Voice and typing toggle | Cmd+D [H]; mute the mic while typing [H] | No Cmd+D; mic open only while the key is held | Build a session-scoped mic with Cmd+D |
| Listening model | Continuous listening during a session (usage counts "Listening in the background") [H] | Push-to-talk (Live mode is continuous, preview) | Continuous plus VAD, closer to Live mode |
| How it acts | "Its own cursor"; user input takes priority; moving the mouse pauses it, and it may retake the pointer when the user stops [H][O] | Default **Background** (AX, pointer never moves); Drive uses the real pointer and **stops** the command when touched | Skydive behaves like a visible agent cursor with **pause and Continue**, not Freefall's stop. Whether Skydive's cursor is the system pointer or virtual is **Unknown** |
| Resume | Continue button or Return [H] | No resume; a stopped command is gone; replan | Add a paused state and Continue |
| Stop | Stop button (ends the task, keeps Skydive open); Esc twice in 1 s; shortcut [H][O] | Esc twice in 1 s (`KillSwitch`); popover stop | Same kill switch logic; add the Stop button to the floating control |
| Sensitive actions | "ask for your review and pause for a few seconds" before e.g. sending or permanently deleting [O]. What happens on timeout is **Unknown** | Countdown pill capped at 10 s; **timeout = deny**; categories: send, delete, pay, credentials; can be turned off in Settings | Keep a countdown. Default to timeout = cancel (safer) until Skydive is observed. Don't allow turning off send, delete, pay or credentials |
| Annotations | Overlay text, drawings, circles where to click, restyle text colors, clear by asking or hover then X [O][H] | `circle`, `arrow`, `highlight`, `clear`, `point`, `say` bubble; Guide mode | Freefall's ink model is a good technical match; add hover-X per drawing and restyling |
| Guidance versus doing | Same session: "Where is dark mode?" points, then "turn it on" acts [H] | Separate **Guide mode** that refuses acting | Skydive uses intent within one session, not a mode switch |
| Speed | Model speed (Default/Fastest); Action speed (Deliberate/Balanced/Fast) [H] | Speed comes from architecture (streaming lines, decider); no user speed settings | Add both settings |
| Starts before the request is finished | Yes [M][O] | Partial-transcript checks (README) and Live mode | Similar approach is feasible |
| Custom instructions | Settings > Custom instructions [H] | Not found in source (unverified absence) | Build it |
| Usage limits | 50% pause and usage metering [H] | None (BYO key) | P3; local usage meter only |
| Models | OpenAI GPT-6 family only [O] | Any vendor, DSL-based; one real computer-use adapter (Gemini) | Need a provider path that's good at grounding (see decision doc) |
| Retention | No screen, audio or video stored; transcript only if a safety flag fires [O] | No telemetry; local JSONL timing logs under `runs/` (contain actions); frames not stored (README) | Ship with retention off by default; opt-in local logs |
| Safeguards | Real-time check of what it's "about to say or do"; can block [O]. Details in the unread system-card appendix | Rules, then decider risk, then confirm; deny list; prompt-injection instruction | Freefall's gate is a reasonable baseline. Skydive's actual policy is **Unknown** |
| Permissions | Screen Recording, Accessibility/Device Control, Microphone (optional) [H] | Same, plus Input Monitoring if the listen tap needs it | Same set |
| Platform | macOS; Windows "soon" | macOS; Windows and Linux Rust clients experimental | macOS first |

## Where they match (and Freefall shows how)
Screen capture with ScreenCaptureKit; clicks and typing through CGEvent and AX; Esc-twice kill switch; user-input priority through a listen-only event tap that ignores self-tagged events; overlay `NSPanel` excluded from capture (`sharingType = .none`); never reading password fields; Keychain for keys.

## Freefall features that are not Skydive (don't reproduce as parity)
Dry-run mode, Background mode as default, Guide as a separate mode, instant regex commands, MCP server, ChatGPT-via-Codex provider, multi-vendor DSL, Private (single-app) capture mode, Windows and Linux clients, six-clock benchmarking. Some are useful as engineering tools (dry-run for tests, MCP for later Zeus integration), but they aren't parity items.
