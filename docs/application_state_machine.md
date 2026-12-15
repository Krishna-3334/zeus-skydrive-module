# Application state machine (Stage 4)

File: `Sources/SkydriveAppCore/AppPhase.swift`. Tests: `Tests/SkydriveBridgeTests/AppModelTests.swift`.

## Design: the phase is derived, never set

`AppModel` holds **facts**, each owned by a single source. The UI phase is a pure function of them (`AppFacts.phase`). No code path can set the phase to "Active", so it can't claim Active while the brain or session is unavailable.

| Fact | Set by | Values |
|---|---|---|
| `brain` | supervisor (launch, crash, restart) | notStarted, starting, running, failed(msg) |
| `link` | BrainClient events | down, connecting, up, reconnecting(n), unavailable(reason) |
| `hasSession`, `brainSessionState` | brain messages (`session.created`, `session.state`), `sessionLost` | idle, active, paused, stopped, expired |
| `local`, `haltReason` | `SafetyController` (Swift's own authority) | idle, active, paused, halted |
| `endReason` | user stop / session lost; cleared only by a new session | text |

## Derivation, in priority order

1. `local == halted` → **Stopped**(halt reason). This wins over everything, including a dead brain or link.
2. `brain`: notStarted → **Disconnected**; starting → **Starting**; failed → **Error**(message).
3. `link`: unavailable → **Disconnected**(reason); reconnecting(n) → **Reconnecting**(n); connecting → **Connecting**; down → **Disconnected**.
4. No session → **Ready**, or **Stopped**(endReason) if the last session ended.
5. Brain session state:
   - `active` → **Active** only if local is also `active`, otherwise **Paused**.
   - `paused` → **Paused**.
   - `stopped` or `expired` → **Stopped**.
   - `idle` → **Ready**.

## Transitions

```
            startBrain                 brain ready             welcome
 Disconnected ─────────▶ Starting ───────────────▶ Connecting ───────▶ Ready
      ▲  ▲                  │ launch/secret error                         │ Start / type + Return
      │  │                  ▼                                             ▼
      │  │                Error ◀── 4+ crashes/min ──┐        session.created → session.start
      │  │ retries used up                           │                     │ brain: active
      │  └──────────────── Reconnecting ◀── socket lost / brain crash ──── Active ◀──┐
      │                       │ reattach OK                     Pause (local) │      │ Continue
      │                       ├────────────────────────────────▶ Paused ──────┘──────┘ (explicit only)
      │                       │ reattach refused (brain restarted / grace expired)
      │                       ▼
      │                    Stopped("Session ended: …") ◀── Stop button / Esc Esc / menu Emergency Stop
      │                       │                             (from ANY phase, local, immediate)
      └── Quit/shutdown       └── New session (explicit) → Ready → Active
```

## Rules and how they are enforced

| Rule | Mechanism | Test |
|---|---|---|
| Never show Active without a link, a running brain and a brain-confirmed active session | derivation steps 1–5 | `activeNeedsLinkBrainAndLocalAgreement` |
| Brain starts → Ready | `brainStarted`, then the `connected` event | `startsBrainConnectsAndShowsReady` |
| Start session → Active | `session.created` → `startSession` → brain `active` | `typingInReadyStartsASessionAndStreamsTheReply` |
| Pause → Paused, immediately | `SafetyController.pause()` before the network | `pauseAndContinue` |
| Continue only when explicit | `resume()` needs local paused, link up, not reattaching | `pauseAndContinue`, and Stage 3 reattach tests |
| Brain disconnect → Reconnecting | `reconnecting` event; the safety controller pauses | `crashShowsReconnectingRestartsAndEndsTheSession` |
| Reconnection fails → Disconnected | `permanentlyUnavailable` → `link = .unavailable` | `adoptedBrainWithOtherCredentialsShowsDisconnected` |
| Emergency stop → Stopped | local halt first, the brain told when reachable | `escTwiceIsAnEmergencyStopAndOneEscIsNot`, `emergencyStopWorksWithNoBrainAtAll`, `emergencyStopWhileReconnectingStaysStopped` |
| Ordinary updates can't clear Stopped | only `beginNewSession()` (via `startSession`) clears a halt; events and Continue don't | `haltWinsOverEverything`, `stopIsStickyUntilANewSession` |
| Brain-initiated pause also pauses locally | `session.state paused` → `safety.pause()` | via `pauseAndContinue` |

## Emergency stop paths

All of these converge on `AppModel.emergencyStop(reason:)`, which calls `BrainClient.emergencyStop` (`SafetyController.emergencyStop` first, synchronously), or the bare `SafetyController` when no client exists:

- **Esc twice within 1 s:**
  - Through a Carbon hotkey, registered **only while a session exists** and not halted. While registered, a single Esc is consumed by Skydrive.
  - Through a local key monitor, when the bar or settings has focus.
  - `KillSwitch` holds the 1 s window.
- The **Stop** button on the bar.
- The **Emergency Stop** item in the menu-bar menu.

None of these depend on Node. If the brain is down, the stop is queued and delivered after reattach (Stage 3). If the session can't be reattached, it's already gone.
