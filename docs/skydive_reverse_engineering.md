# OpenAI Skydive: reverse-engineering notes

Status: research only, from public sources. Compiled 2026-12-15, one day after launch.

## Access limitation (read first)

**I have not used OpenAI Skydive.** It runs only in the ChatGPT desktop app for macOS and needs a ChatGPT Pro (100/200/500) plan outside the EEA, UK and Switzerland, or a Business Premium seat. This research environment has neither, so nothing below comes from hands-on observation. All of it comes from the published sources listed below. Anything those sources don't state is marked **UNVERIFIED**.

To move items from "documented" to "observed", we need screen recordings or screenshots from someone with access. The most useful would be: the setup flow, the overlay at rest, the overlay mid-task, a confirmation pause, the settings panel, and the usage-limit pause.

## Sources

| ID | Source | Type |
|---|---|---|
| O | https://openai.com/index/meet-skydive/ (OpenAI blog, 2026-12-14) | Primary |
| H | https://help.openai.com/articles/20001745 "Using Skydive on your Mac" (OpenAI Help Center) | Primary |
| C | https://community.openai.com/t/meet-skydive-use-your-computer-at-the-speed-of-thought/1431315 (OpenAI announcement post) | Primary |
| M | https://www.macrumors.com/2026/12/14/openai-skydive-real-time-mac-control/ | Press |
| N | https://www.cnbc.com/2026/12/14/openai-rolls-out-skydive-lets-users-control-computer-by-talking-to-it.html | Press |
| X | https://x.com/OpenAI/status/2132557293476823050 (OpenAI on X; seen only as a search snippet, could not be fetched) | Primary, snippet only |

Not read: the Skydive appendix of the GPT-6.1 Terra system card (https://deploymentsafety.openai.com/gpt-6-1-terra/skydive), and the Axios and Yahoo articles (both returned 403). The system card appendix is the most important unread source for safety behavior.

Not a source: **skydive.com** is an unrelated company (a cloud agent platform). The existing code in this repo was modeled on it by mistake. See `current_implementation_audit.md`.

## Product purpose

Skydive is "a new way to control your computer by speaking or typing" [C]. It's a mode of the ChatGPT Mac app. It sees the screen, then clicks, types and navigates across the user's own apps in real time while the user watches and steers [C][M]. OpenAI positions it as much faster than its earlier computer use: about 10× [C], or 17× at Default and 26× at Fastest model speed [O][M]. OpenAI also highlights it for accessibility, for people who struggle with a keyboard or mouse [M][N]. It follows OpenAI's acquisition of the Mac app "Sky" [M].

It isn't a chat product with tools. The main surface is a small floating control plus a screen-wide overlay, sitting on top of the user's real desktop.

## Verified capabilities

Difficulty: S (small), M (medium), L (large), XL (needs native OS integration or research-grade model capability). "Impl" is the status in this repo today.

### A. Launch and session

| # | Capability | User interaction | Expected behavior | Evidence | Diff. | Impl |
|---|---|---|---|---|---|---|
| A1 | Entry point in ChatGPT | Click the Skydive icon bottom-left, right of the profile | Starts a session | [O][C][M][H] | M | None |
| A2 | Dock icon | Click the Skydive icon in the Dock | Starts a session | [O] | M (native) | None |
| A3 | Global shortcut | Control+Space by default; set during setup, changed in Settings > Keyboard shortcuts | Starts a session; pressing it again minimizes; also stops | [H][O] | M (native) | None |
| A4 | Floating control | Opens top-center of the screen; can be dragged to either top corner | Persistent compact UI over all apps | [H] | M | None |
| A5 | Minimize | Press the shortcut again, or hover and click X | Hides the control | [H] | S | None |
| A6 | Dock menu | Right-click the Dock icon: Send Feedback (if available), Quit | | [H] | S (native) | None |

### B. Input

| # | Capability | User interaction | Expected behavior | Evidence | Diff. | Impl |
|---|---|---|---|---|---|---|
| B1 | Typed requests | Text field in the control | Starts or steers the task | [H][C] | S | Partial (chat API, no UI) |
| B2 | Voice requests | Mic icon (needs microphone permission) | Speech drives the task | [H][C] | L | None |
| B3 | Switch voice and typing | Cmd+D, or the mic icon, at any time in a session | Changes input mode | [H][C][M] | M | None |
| B4 | Mute mic | Expand the text field, click the mic | Type without it listening | [H] | S | None |
| B5 | Act while the user is still talking | Keep describing the request | "will often start working on the first step of a task while you're still describing the full request" | [M] | XL | None |
| B6 | Interrupt and redirect | Speak or type mid-task | Changes direction without restarting | [C][M] | L | None |

### C. Computer control

| # | Capability | User interaction | Expected behavior | Evidence | Diff. | Impl |
|---|---|---|---|---|---|---|
| C1 | Sees the screen | Grant Screen Recording | Live view of the screen; finds controls in apps | [H][M][C] | L (native) | None |
| C2 | Clicks and types | Grant Accessibility / Device Control | Operates any app | [H][C] | L (native) | None |
| C3 | Own cursor | None | Skydive "can use its own cursor to make the change" | [H] | L | None |
| C4 | Cross-app workflows | Natural-language goal | Moves between apps and files | [C][M] | XL | None |
| C5 | User input takes priority | Move the mouse or type | Pauses Skydive ("some actions may continue"); it may take the pointer back when the user stops | [O][H] | L | None |
| C6 | Resume | Continue button or Return | Resumes after a pause | [H] | S | None |
| C7 | Stop task | Stop button | Ends the current task without closing Skydive | [H][O] | S | Partial (`/stop` API) |
| C8 | Exit session | Esc twice within 1 s, or the shortcut | Exits immediately. Esc in a focused text field may clear the draft, so use Stop there | [H][O][C] | M | None |
| C9 | Waits for slow apps | None | Speed is limited by app render and page load | [O] | M | None |

### D. Overlay communication

| # | Capability | User interaction | Expected behavior | Evidence | Diff. | Impl |
|---|---|---|---|---|---|---|
| D1 | On-screen text responses | None | Replies as overlay text, "faster iteration than turn-by-turn voice" | [O] | M | None |
| D2 | Annotations and "circle where to click" | "Where do I turn on dark mode?" | Draws on the overlay to guide the user without acting | [O][H][C] | L | None |
| D3 | Simple drawings | Ask it to draw | Drawn on the overlay | [O][N] | M | None |
| D4 | Clear drawings | Ask it, or hover a drawing and click its X | Removes the overlay item | [H] | S | None |
| D5 | Restyle overlay text | "change the color of the background or text" | Text style changes | [O] | S | None |

### E. Safety and confirmation

| # | Capability | User interaction | Expected behavior | Evidence | Diff. | Impl |
|---|---|---|---|---|---|---|
| E1 | Review pause before sensitive actions | None | Asks for review and "pause[s] for a few seconds" before actions "like sending a message or permanently deleting files". The full list is UNVERIFIED | [O][M][H] | M | **Contradicts current code** (`delete_file` runs without confirmation) |
| E2 | Real-time safeguards | None | Checks what it "is about to say or do"; can block a response or stop an action | [O] | L | None |
| E3 | Retention when flagged | None | No screen images, video or audio stored. A transcript, a text summary of the screen and an action record may be kept if a safety check flags | [O][H][M] | M | Partial (transcripts are always stored) |

### F. Settings, usage, permissions

| # | Capability | User interaction | Expected behavior | Evidence | Diff. | Impl |
|---|---|---|---|---|---|---|
| F1 | Model speed | Default for everyone; Fastest on Pro 500 | Different response latency tiers | [H][O] | M | None |
| F2 | Action speed | Deliberate / Balanced (default) / Fast | How fast it clicks and types; independent of model speed | [H] | S | None |
| F3 | Custom instructions | Skydive settings > Custom instructions > Edit (e.g. "Use Apple Mail for email.") | Standing instructions | [H] | S | Partial (agent `persona`) |
| F4 | Usage metering | None | Counts while typing or listening, including background listening. Shared with ChatGPT Work and Codex | [H] | M | None |
| F5 | 50% usage pause | None | The first time 50% of the 5-hour or weekly allowance is used: pauses the task, stops listening, asks to continue | [H] | S | None |
| F6 | Out of usage | None | Reaching 100% doesn't stop the task by itself; "Out of usage" ends the session; credits can be bought in Settings > Usage | [H] | S | None |
| F7 | Permission onboarding | Setup asks for Screen Recording, Accessibility (drag the icon into the list if it's missing), Microphone (optional) | Guided OS permission grants | [H] | M (native) | None |
| F8 | Opens chats in ChatGPT or Codex | None | Those chats follow normal ChatGPT training settings | [H] | M | None |

### G. Demonstrated tasks (for acceptance tests)

- Dark mode: "Where do I turn on dark mode?" (points to it), then "Can you turn it on for me?" (does it) [H]
- "Turn this into a bar chart and move the legend below it.", then "Keep the bar chart, but put the legend on the right." [H]
- Teach layer masks in a photo editor by circling where to click [O]
- Draw and type on screen, play the web game 2048, draft an email, create a graphic on a website [N]
- Accessibility demo: video editing [N]
- Benchmark: OSWorld 2.1, about 2 min per task against 11 min before, with similar accuracy to GPT-6.1 Terra [O]

## Data handling (documented)

- Screen video and microphone audio are never stored or trained on [O][H].
- It hears audio only while on and in listening mode [H].
- Transcripts, a screen text summary and an action record may be kept only when safety checks flag [O].

## Unverified or unknown

- The exact model (only "GPT-6 model family" [O]; GPT-6.1 Terra is the comparison baseline)
- How screen input reaches the model (frame rate, resolution, accessibility-tree use)
- Overlay visuals: layout, fonts, colors, animation, how its cursor looks
- A separate pause control. The sources describe only pause-by-mouse and Stop.
- Full list of actions that trigger a review pause, and how the review dialog looks
- Whether a transcript or history view exists inside Skydive
- Minimum macOS version (one forum commenter mentions macOS 26; not official), language support, session length limits
- Windows behavior (announced as "soon")
- Mouse-speed setting. [O] says it's coming; [H] already describes "Action speed".
- Plan eligibility for Free and Go ([M] excludes them; [H] mentions only Plus and Business Standard)
