# Third-party notices

## Freefall (MIT)
Source: /Users/krishnakaushik/freefall (https://github.com/walidboulanouar/freefall), inspected at commit 98e1c32.
Used as a design reference. Adapted pattern (re-implemented, not copied verbatim):
- `macos/SkydriveBridge/Sources/SkydriveSafety/Safety.swift` `KillSwitch`: Esc twice within 1 s
  (from `app/Sources/FreefallCore/Safety.swift`).

Stage 5: Freefall source adapted into this project (each file carries a header naming its origin):

| Our file (under `macos/SkydriveBridge/Sources/`) | Freefall origin (under `app/Sources/`) | What was kept / changed |
|---|---|---|
| `SkydriveCapture/Geometry.swift` | `FreefallCore/Mapping.swift`, `FreefallClient/Displays.swift` | Frame-pixel to global-point mapping, display lookup. |
| `SkydriveCapture/FrameGate.swift` | `FreefallClient/FrameGate.swift` | Luma-grid change detection, logic unchanged. |
| `SkydriveCapture/ScreenCapturer.swift` | `FreefallClient/Capture.swift` | SCStream setup, frame-status and luma gating, heartbeat, 1280 px cap, JPEG. Private/target-app modes dropped; sampler with backpressure added. |
| `SkydriveExecutor/ComputerExecutor.swift` | `FreefallClient/Executor.swift`, `AX.swift`, `InputTap.swift` | AX-first click, AX text insert, tagged CGEvents, Unicode typing, key chords. Password-field refusal added; runs only after our gate and confirmation. |
| `SkydriveApp/Overlay.swift` | `FreefallClient/UI/Overlay.swift` | Click-through, screen-saver-level panel per screen. Drawing rewritten. |
| `SkydriveApp/TakeoverAndVoice.swift` | `FreefallClient/InputTap.swift` | Idea of ignoring our own tagged events when detecting takeover. |
| `src/brain/planners/vision.js` (Node) | `src/freefall/brain/loop.py`, `prompt.py` (repo root, not `app/Sources/`) | Observe, decide, act loop shape and untrusted-screen-content rule, re-written in JavaScript. |
| `src/brain/providers/http.js` (Node) | `src/freefall/config.py` `check_base_url` | Rule only: https everywhere, plain http only to loopback. Re-written in JavaScript. |
| `src/brain/providers/anthropic-vision.js` (Node) | `src/freefall/providers/anthropic.py` | Images before the text of the user turn. Re-written; no streaming. |
| `src/brain/providers/openai-compatible-vision.js` (Node) | `src/freefall/providers/openai_compatible.py` | One adapter for every OpenAI-compatible endpoint, with data-URL image parts and no auth header for keyless servers. Re-written; no streaming. |

MIT License

Copyright (c) 2026 Freefall contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## ws (MIT)
npm package `ws` 8.23.2, the WebSocket server for the brain. License: MIT, see node_modules/ws/LICENSE.

## Opensky

Adapted from https://github.com/saadkamal/opensky/tree/20b21ac/app (permissions.js, input-guard.js, browser/control.js).

MIT License

Copyright (c) 2026 Saad Kamal and Opensky contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
