# Secure secret provisioning (Stage 3)

The brain authenticates the Swift client with HMAC challenge-response (protocol v1). Both sides need the same per-installation secret: 32 random bytes, hex-encoded. This document covers where that secret lives and how it reaches the brain. The authentication design itself is unchanged.

## Decision

| Mode | Where the secret lives | How the brain gets it |
|---|---|---|
| **App-managed (target)** | macOS Keychain (`KeychainSecretStore`) | Swift writes it to the brain's **stdin pipe** (`--secret-stdin`) |
| Manual development (`npm run brain`) | `~/Library/Application Support/ZeusSkydrive/brain.secret`, mode 0600, owner checked | brain reads the file; the Swift CLI reads the same file (`BrainSecret.load`) |
| Tests | `InMemorySecretStore` (Swift) / a temp value (Node tests) | stdin pipe |

## Ways to pass the secret

| Channel | Verdict | Reason |
|---|---|---|
| Command-line argument | **Rejected** | Visible to every local user through `ps` and `sysctl KERN_PROCARGS2`. |
| Environment variable | **Rejected** | Readable by the same user (`ps eww`), inherited by any child, and often dumped in crash reports and diagnostics. No compelling reason exists here. The supervisor **refuses** any `extraEnvironment` key containing `SECRET` or `KEY` (tested). |
| File | Allowed for manual mode only | It sits on disk. Mitigated by 0600 permissions, an owner check and O_EXCL creation, but it outlives the process. |
| **stdin pipe** | **Chosen** | An anonymous pipe that only the parent and child hold. Nothing on disk, in argv or in the environment. EOF on that pipe also tells the brain its parent has died. |
| XPC / Unix socket with peer credentials | Deferred | Stronger peer identity, but more machinery than needed while the brain is a plain node child. Revisit when the brain is packaged. |

## Brain side (`src/brain/run.js`)

- It reads the **first line** of stdin only, with a 5 s timeout and at most 1024 characters, then stops reading the secret.
- It requires at least 64 hex characters; anything else exits with code 4. No partial secret is logged.
- After `createBrainServer` it sets its own `secret` variable to `null`. The HMAC key still lives inside the server closure; JavaScript can't zero strings.
- It never writes the secret to stdout or stderr. A lifecycle test captures all of stderr and asserts the secret isn't in it.

## Swift side

- **`KeychainSecretStore.loadOrCreate()`:**
  - A generic password item: service `com.zeus.skydrive.brain`, account `installation-secret`.
  - Accessibility: `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so it isn't synced and doesn't migrate to another device through a backup.
  - On first use it creates 32 bytes with `SecRandomCopyBytes`. A malformed stored value throws instead of being used.
  - This is **compiled but not yet exercised by an automated test**, so the test run doesn't touch the developer's login Keychain. A signed app with a stable designated requirement is needed for silent access across updates.
- **`BrainSupervisor`:** writes the secret to stdin once and doesn't log it. The `Config` doesn't store it; `ensureRunning(secret:)` takes it as a parameter.
- **`BrainClient`:** holds the secret only to compute the HMAC. It's never sent: only the MAC travels over the socket.

## What the lock file contains

Only `{pid, port, ...}`. No secret. Tested in both Node (`brain.lifecycle.test.js`) and Swift (`startAuthenticateStreamAndShutDownGracefully`).

## Remaining risks

1. **Same-user processes:** any process running as the same user can attach a debugger to node (unless the runtime is hardened) and read the secret from memory, or read the 0600 file in manual mode. The Keychain prompts only for other apps' items, and node is not code-signed today. The trust boundary is the user account, the same as for Skydive's own local helpers. Hardened runtime and a signed, bundled node narrow this.
2. **Keychain access control by code signature** depends on the app being signed; an unsigned development build may be prompted.
3. **Rotation:** there's no command yet to rotate the installation secret. It's planned: delete the item, then restart the brain.
