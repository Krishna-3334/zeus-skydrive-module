# Feature status, 2026-12-26

Compared with the publicly visible behaviour of a computer-control assistant. This is **not** full parity.
"Verified" says how: *tests* (automated, input recorded and not sent to macOS), *real Mac* (`skydrive-probe`, on its own test window), *rendered* (interface drawn off screen).

| Feature | Status | Verified |
|---|---|---|
| Typed requests | Works | tests |
| Spoken requests, on-device recognition, sends after a pause | Works in code | tests with a fake recognizer; **not** tried with a real microphone |
| Hands-free voice follow-ups | Opt-in, one utterance per turn. Turns alternate rather than streaming full-duplex speech. | Fake recognizer tests for success, cancellation and failure. No microphone benchmark. |
| Spoken replies | Optional, on-device voice | not tested this round |
| Screen observation (up to 4 frames a second, one display, only while a session is active) | Works | real Mac |
| Live screen stream into one open AI session (Gemini model `gemini-3.8-live`) | **Never run against Google** | tests with a mock server on this Mac and synthetic frames |
| Reading control names through Accessibility | Works for the front window; web pages and custom-drawn apps may expose little | real Mac: `skydrive-probe live` finds and presses a named button in a separate test app |
| Keys and typing reach your app after you type in the bar | Fixed 2026-12-24 (the bar used to keep the keyboard) | real Mac, separate test app; tests |
| Steps joined with "then" (open an app, press keys, type) | Works, also when the app shares no control names | real Mac, separate test app; tests |
| Web search by request ("search the web for…", "search youtube for…") | Works in code | tests of the address only |
| Click, type, key chords | Works | real Mac |
| Double-click, right-click, drag, scroll | Works in code | tests |
| Opening and closing apps, opening web pages | Works in code | tests with a fake launcher |
| Circles, arrows, highlights, explanations on screen | Works in code | proposal and translation tests; not inspected on a real screen |
| Status pill, step list with the result of each step | Works | tests, rendered |
| Several tasks at once, task history after quitting | Missing: one task at a time, nothing is saved | |
| Interrupting with a new request | Works | tests |
| Pause on user takeover, Continue | Works | tests |
| Stop button, Esc twice | Works | tests, real Mac (stop); hotkey not pressed on a real Mac |
| Approval before consequential actions, re-checked after Allow | Works | tests |
| Multi-step AI tasks on real apps | **Unproven** in this project | loop logic only, with fake providers |

## Release checks, 2026-12-26

The Node suite covers superseded requests, post-action frame freshness, stale app changes, single-use control references and timestamp checks with synthetic data. The Swift suite covers voice rearming, UI rendering, protocol limits and session behavior. Passing these tests does not measure parity with OpenAI Skydive. Codex still starts a separate inference process per step. Live microphone quality, video seeking across different browsers, permission persistence across future releases and end-to-end model latency need real-world checks.

## Earlier measured response times (2026-12-24)

On this Mac (16 GB, Apple silicon), debug build. Repeat with `swift test --filter Latency`.

| What | Result |
|---|---|
| Stop takes effect locally, while another app is still launching | 0.02 to 0.07 ms |
| Simple command, from sending to the key event being posted (30 runs, nothing else running) | median 1.6 ms, 95th percentile 3.3 ms, worst 64 ms (an earlier run: 3.4, 14 and 188 ms). During the full test suite: median 5.0 ms, 95th percentile 148 ms |
| Request naming a control Accessibility can see ("click Save"), any planner, inside the brain | 3 ms, no model call |
| Local AI, `qwen3.5:2b` in Ollama, request to action, model already loaded, one 768 px synthetic picture | 2.5 to 4.0 s, median 3.1 s (5 requests). An earlier run of the same code, on a busier Mac: 9.8 to 20.0 s, median 12.9 s |
| Request typed in the bar to the event arriving in a separate test app: key press / click by name | 22 ms / 15 ms (one run each; an earlier run, not from a clean build, gave 93 / 59 ms) |
| "open … then press cmd+n then type …", from sending to the text arriving | 1.1 s, including starting the test app |
| The same picture request before tuning (1280 px, full prompt) | about 35 s per look |

Input rows record the key event instead of sending it to macOS, so the target app's own reaction time is not included. When the first control names have not arrived yet, up to 0.8 s of waiting is added. Animation smoothness was not measured.

**The local AI is still noticeably slow.** Timing it showed about 4 to 8 s to read the picture and 5 s or more to write a 33-token answer; this Mac was short of memory and swapping at the time, which makes both worse. Closing other apps should help; that was not tested. What was done: smaller pictures for local models only, a short prompt, a cap on answer length, loading the model when the brain starts, and no second look when the model says one action is enough (the result then says "not checked").

It hit the right button in 5 of 5 requests on one simple synthetic picture. That says little about real, crowded screens, where smaller pictures also make small text harder to read.

## Live perception

There are three different ways Skydrive's planners look at the screen:

| | What the model gets | Used by |
|---|---|---|
| One picture per decision | The newest screenshot each time it has to decide. Anything in between is lost. **Not live.** | every AI provider and model except the one below |
| Continuous stream of frames | One connection stays open for the whole request. Separate JPEG pictures flow into it at up to 1 a second, also while the model thinks, while you are asked for approval and while an action runs. | Gemini with the model `gemini-3.8-live` |
| Encoded video | A real video stream (H.264 or similar). | **Nothing.** Google documents 1 separate image a second as the maximum for this API |

So this is a slow frame stream, not video: something visible for less than about a second can be missed.

- **When it runs:** only during a request that simple commands can't handle. Nothing is streamed while idle, paused or stopped.
- **When the model decides:** at the start and after each action. In between it receives frames but does not act by itself.
- **Too much data:** at most one frame waits, and a newer one replaces it. No queue of old screens builds up on a slow connection.
- **Stop, Pause, or moving the mouse:** the connection is cut at once. Continue opens a new one with a text list of what was done, not the old pictures.
- **Outdated decisions:** an action is not carried out if the decision took over 10 s, another app came to the front, the display size changed, or the screen changed near the target. The model is told to look again; after 4 in a row the request ends. For typing and keys only the first two apply, plus the usual focus and password checks.
- **Withdrawn actions:** if the model takes a proposal back, its approval card disappears and Allow no longer works.
- **Approval** is unchanged: the app's own safety check still decides.
- **Privacy:** more of your screen goes to Google than with one picture per step, including while an approval card is waiting. The bar and Settings say so. Session resumption, which would keep the context at Google for up to 2 hours, is not used.
- **Local mode:** no live view by a model. Ollama documents no session that frames can be streamed into, so for local use there is only the test mock.

Not known until it is tried with a real key: whether Google accepts the setup message as written, how well and how fast the model acts, and what it costs. The model can only reply with audio, so Skydrive uses the transcript and drops the sound. Microphone audio is not streamed.

## Known limits

- Some apps at times give macOS no control names at all (seen once with TextEdit; it recovered by itself). Skydrive then says so by name. Keys still work, clicking by name does not.
- When the focused field can't be read, typing is refused only if macOS reports secure input, which it does for standard password fields. A custom password box that never turns it on would not be recognised.
- Controls inside web pages are usually not visible by name in Chrome; use keys such as cmd+l, or an AI provider.
- The approval rules recognise English words and what Accessibility reports. A harmless-looking button that does something consequential, or a label in another language, can run without asking. Settings › Safety › Strict asks far more often.
- If Accessibility cannot name a target but the AI gives it a harmless label, the click runs in the default mode. Strict mode asks.
- Text on screen could try to mislead an AI provider. The approval rules are the protection, not the model.
- After Allow, the target is compared by role, name, state and app. If Accessibility reports nothing, a change cannot be noticed.
- Return asks in many ordinary forms and chat apps. That is deliberate.
- A key press or click already handed to macOS cannot be taken back by Stop.
- A launch already under way when you press Stop may still finish.
- Signed ad-hoc: after a rebuild macOS may ask again for permissions. Using a saved AI provider key may also bring up a Keychain question; the "local" planner needs nothing from the Keychain.
- If an ad-hoc build is force-quit, its brain process may stay behind and the next launch cannot connect to it. End that `node … src/brain/main.js` process, then use Restart Brain.
- The final app bundle was built and its signature verified, but it has not been used for a full session on a real Mac.
- Development build: it needs this folder and Node to stay where they are.
