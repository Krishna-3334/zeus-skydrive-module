# Brain process lifecycle (Stage 3)

The Swift app and the Node brain are two separately managed processes. The app can start the brain, adopt one that is already running, notice when it crashes, and stop it. The brain can also be run by hand (`npm run brain`) for development.

## Components

| Side | File | Role |
|---|---|---|
| Node | `src/brain/run.js` | `runBrain()`: reads the secret, takes the instance lock, starts the server, prints the ready line, handles shutdown. Shared by `main.js` and the test fixture. |
| Node | `src/brain/lock.js` | `acquireInstanceLock()`: single-instance lock file. |
| Node | `src/brain/main.js` | Production entry point: `runBrain()` with the default planner (not configured yet). |
| Node | `test/fixtures/e2e-brain.mjs` | Test entry point: `runBrain()` with a scripted planner. Not AI. |
| Swift | `Sources/SkydriveBrainClient/BrainSupervisor.swift` | Validates, starts, adopts, watches and stops the brain. |

## Start-up sequence (app-managed)

1. The app gets the installation secret from `KeychainSecretStore` (see `secure_secret_provisioning.md`).
2. `BrainSupervisor.ensureRunning(secret:)`:
   1. **Already running?** It reads the lock file (`{pid, port}`) and checks the pid with `kill(pid, 0)`. If the pid is alive (or alive but owned by someone else, `EPERM`), it **adopts** that brain and does not start another.
   2. **Validate the executable.** The node path must be absolute. Symlinks are resolved, and the target must be a regular file, executable, not writable by group or others, and owned by root or the current user.
   3. **Validate the script.** After symlinks are resolved, it must sit inside `allowedRoot`, end in `.js` or `.mjs`, be a regular file, not be group/world-writable, and be owned by root or the current user. A symlink that points outside the root is refused (tested).
   4. **Spawn** with `Process`: `executableURL = node`, `arguments = [script, "--secret-stdin"]`. There's no shell and no PATH lookup at spawn time. The environment is **rebuilt from an allowlist**: `PATH=/usr/bin:/bin`, `HOME`, `SKYDRIVE_BRAIN_PORT`, `SKYDRIVE_BRAIN_LOCK`, plus only `SKYDRIVE_BRAIN_*` tuning keys. Any key containing `SECRET` or `KEY` is refused (tested). The parent's environment is not inherited.
   5. It writes `secret + "\n"` to the child's stdin and **keeps stdin open**. The pipe is set to `F_SETNOSIGPIPE`, so a child that dies early gives an error instead of killing the app.
   6. It waits up to `readyTimeout` (10 s) for the stdout line `{"event":"brain_ready","port":…,"pid":…,"protocol":1}`. Only that line is parsed. stderr (JSON logs) goes to `/dev/null` by default.
3. The `BrainClient` connects to `ws://127.0.0.1:<port>/v1/brain`.

On the brain side, `runBrain()`:
- reads the first stdin line (≤1024 chars, 5 s timeout);
- requires at least 64 hex characters, otherwise exits with **4**;
- takes the lock (exits **3**, printing `{"event":"brain_already_running",pid,port}`, if a live brain holds it; a stale lock is replaced);
- starts the server and drops its reference to the secret string;
- **installs its shutdown handlers before** it prints the ready line. A test caught a race when this was done the other way around.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Clean shutdown (SIGTERM, SIGINT or stdin EOF) |
| 1 | Unexpected error |
| 3 | Another brain is already running (duplicate prevented) |
| 4 | Missing or malformed secret |

## Health and crash detection

- **Supervisor:** the `Process.terminationHandler` fires on any exit. If `stop()` wasn't called, `onCrash(status)` runs. Tested with SIGKILL.
- **Client:**
  - The brain pings every `heartbeat_ms`. The client's `DispatchSourceTimer` watchdog drops the link after 3 missed intervals.
  - Every loss pauses local execution (`SafetyController.brainUnavailable()`) and starts a reconnect (see `swift_reconnection.md`).
- **Restart:** the app calls `ensureRunning` again. A brain killed with SIGKILL leaves a stale lock; the new brain sees the dead pid and replaces the lock. A restarted brain has no sessions, so the client's reattach fails with `unknown_session` and it reports `sessionLost`. Tested.
- **Automatic restart budget:** not implemented. Today the app decides whether to call `ensureRunning` from `onCrash`. A restart limit (for example, 3 within 60 s) is planned.

## Shutdown

`BrainSupervisor.stop()` for a brain it spawned:
1. Closes stdin. The brain treats EOF as "the parent is gone" and shuts down cleanly.
2. Sends SIGTERM.
3. Waits `stopGrace` (3 s), then sends SIGKILL.

On a clean shutdown the brain sends `brain.shutdown` to clients, stops every session and releases the lock. Tested: the lock file is gone after stop.

If the **app** crashes, the stdin pipe closes and the brain exits by itself, so no orphan brain is left behind.

An **adopted** brain (one the supervisor didn't start) is only forgotten by `stop()`, never signalled. Tested: it is still alive afterwards.

## Known gaps

- **PID reuse:** if a brain dies and the OS reuses its pid for an unrelated process before the next start, `liveBrain` reports "alive". The brain refuses to start (exit 3), and the supervisor would adopt a port where nothing answers. The client then fails and reports `permanentlyUnavailable`, so this is safe but not self-healing. Fix: store the process start time in the lock and compare it.
- **Adopting a brain started by hand:** if `npm run brain` is running with the secret *file*, and the app holds a different Keychain secret, authentication fails as `permanentlyUnavailable`. That's correct and safe. Using one secret source for both modes is part of the planned packaging work.
- **No code-signature check on node:** the checks look at ownership and permissions only. A bundled, signed node binary (checked with `SecStaticCodeCheckValidity`) is the target for the packaged app.
- The supervisor is not yet wired into an app: there's no macOS app target yet, so the integration tests drive it directly.
