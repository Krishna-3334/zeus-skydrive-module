# Floating control bar (Stage 4)

Files: `Sources/SkydriveApp/ControlBarController.swift` (window), `Sources/SkydriveApp/ControlBarView.swift` (SwiftUI).

![Control bar, Ready state, captured from the running app on 2026-12-15](screenshots/control_bar_ready.png)

*The screenshot is the real app (`build/Zeus Skydrive.app`) with the brain connected. It's cropped to the bar so no other windows show.*

## What Skydive documents vs. what we built

| Skydive (OpenAI Help Center) | Ours |
|---|---|
| Floating control at the top centre | Same: top of the visible frame (below the menu bar), centred |
| Can be dragged to either top corner | Drag anywhere; on release it snaps to left, centre or right at the top of that display, and the choice is saved. Also settable in Settings › General. |
| Ctrl+Space toggles a session | ⌃Space shows or hides the bar and focuses the text field. It does **not** start a session: starting one with no instruction is meaningless while no AI exists. If macOS has ⌃Space for input sources, registration fails and Settings says so. |
| Esc twice within 1 s exits | Same (see `application_state_machine.md`) |
| Stop button; Continue / Return resumes | Stop button; the primary button reads Continue when paused |
| Its exact look is unknown | Our own design (below), not a copy |

## Window

`ControlBarPanel` is an `NSPanel` with these settings:

| Setting | Effect |
|---|---|
| `.borderless` | No title bar or frame |
| `.nonactivatingPanel` | Clicking it doesn't activate the app or take focus from your frontmost app |
| `level = .floating` | Floats above normal windows |
| `canJoinAllSpaces`, `fullScreenAuxiliary` | Present on every Space and beside full-screen apps |
| `canBecomeKey = true` | The text field can take keyboard focus |
| Clear background, no window shadow | The SwiftUI card draws its own shadow |

**Size:** the width is fixed at 640 pt. SwiftUI reports its height through a preference, and the controller resizes the panel **keeping the top edge fixed**, so the bar grows downward as text streams in.

**Multiple displays:** the bar appears on the display under the pointer when shown, re-anchors when display settings change, and snapping uses the display it was dropped on.

## Layout

```
┌──────────────────────────────────────────────────────────────────────────┐
│ ● Ready     Ask Skydrive to do something…          🎙  [▶ Start]  ■  ⚙ │  52 pt row
├──────────────────────────────────────────────────────────────────────────┤
│ ⛔ banner (stopped / error / reconnecting / disconnected), if any         │
│ 👤 your instruction                                                       │  transcript,
│ Streaming reply text ▍                                                    │  up to 240 pt,
│ ┌ 🖱 Proposed click at (100, 200) on “Send” (brain's label, unverified) ┐│  auto-scrolls
│ └ Safety gate: needs your confirmation (…) · Not executed …            ┘│
│ ⏳ Planning…   [Scripted test planner · not AI]                  Clear    │
└──────────────────────────────────────────────────────────────────────────┘
```

The detail area appears only when there is something to show.

## Visual design

- **Card:** `NSVisualEffectView` (`.hudWindow`, behind-window blending, dark appearance) plus a 28% black tint for contrast. 18 pt continuous corner radius, a 0.5 pt white border at 13%, and a soft shadow (radius 14, y 7).
- **Type:** system font (SF Pro). 14 pt input, 12 pt semibold labels, 11–13 pt transcript.
- **Status dot colours:**

| Phase | Colour |
|---|---|
| Ready | green |
| Active | blue |
| Paused | yellow |
| Starting, Connecting, Reconnecting | orange |
| Stopped, Error | red |
| Disconnected | grey |

  The dot pulses while Active, Starting, Connecting or Reconnecting.
- **Animation:** restrained. 0.18 s ease-out when the detail area appears, 0.12 s hover fades, and a 0.18 s snap animation after dragging.

## Controls

Every control is wired to `AppModel`, and the unavailable ones are disabled.

| Control | Action | Enabled when |
|---|---|---|
| Text field (Return) | `send`: in Ready or Stopped it starts a new session, then sends; in Active it sends | Ready, Active, Stopped, with a live link |
| 🎙 Voice | none | **Always disabled**: tooltip "Voice input isn't available yet" |
| Primary: Start | `startSession` | Ready |
| Primary: Pause | `pause` (local first) | Active |
| Primary: Continue | `resume` (explicit only) | Paused with a live link |
| Primary: New session | `startSession` (clears a halt) | Stopped with a live link |
| Primary: Retry | `startBrain` | Disconnected, Error, or Stopped without a link |
| Primary while busy | spinner + "Connecting", disabled | Starting, Connecting, Reconnecting |
| ■ Stop | `stop` (local halt + brain notified) | a session exists and isn't already stopped |
| ⚙ Settings | opens the Settings window | always |
| Clear | empties the transcript (in memory only) | transcript not empty |

## Not done

- **Voice:** not built. The button is disabled.
- **Cmd+D (voice/typing switch):** not built.
- **Excluding the bar from future screen capture:** not done yet. The plan is an `SCContentFilter` that excludes our app in the capture stage, rather than `sharingType = .none`.
- **Accessibility audit:** VoiceOver labels exist on the icon buttons, but there's been no full audit.
- **Screenshots of the other states:** none. Only Ready was captured from the real app, because I can't click the UI from here. The other states are verified by tests (`stage4_implementation_report.md`).
