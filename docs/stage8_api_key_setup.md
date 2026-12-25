# Stage 8: one-click API key setup

Users add a provider's key from **Settings › AI**. They never edit a `.env` file, set an environment variable, or use the terminal.

## Flow
1. Click a provider in the **AI providers** list. Its status pill reads Not connected, Key saved (not tested), Connected or Test failed.
2. Paste the key into the masked field. The eye button shows the key while pasting.
3. Click **Save** (labelled **Update** when a key already exists).
   - The key is checked first. Empty keys, keys containing spaces and keys that are too short are refused. A key whose prefix belongs to another provider (`sk-ant-`, `AIza`, `sk-or-`, `gsk_`, `xai-`) is also refused, so a key is never sent to the wrong company. Custom endpoints are exempt from the prefix check.
   - The key is written to the Keychain, then **Test Connection** runs automatically.
4. The test lists the provider's models with the key. It reports whether the key was accepted, whether the chosen model is in the list, and whether Zeus knows the model reads images. It does not claim computer use works: the result says no computer-use task has been run with that model yet.
5. **Use <provider>** makes that provider the default and sets the planner to "AI provider".
6. **Remove** asks for confirmation, then deletes the Keychain item.

## Storage
- Keys are stored in the Keychain only, one item per provider:
  - service `com.zeus.skydrive.provider`
  - account `<provider>-api-key`
  - accessibility `AfterFirstUnlockThisDeviceOnly`
  - the item's comment holds the key's last 4 characters, so the settings screen can show `••••1234` without reading the secret
- UserDefaults holds only the model, endpoint, the "accepts images" flag and the last test result. The last test result is a redacted summary with no key.
- The key reaches the brain on the private stdin line (`--provider-stdin`), never in arguments or the environment. Test Connection runs `provider-tool.js` the same way.

## Applying changes
The brain reads the provider, model and key when it starts. After a change, Settings shows a **Restart Brain** banner explaining this.
- Nothing restarts automatically.
- If a session is open, Restart Brain first asks "End Session and Restart?".
- The menu-bar Restart Brain is disabled while a session is open.
- The app itself never needs restarting.

## Tested
**Automated:**
- Swift 97/97 tests pass, including a real Keychain round-trip on a throwaway service: save, update in place, masked hint, delete, and one item per provider.
- Status after save, test, update and remove.
- Wrong-provider key detection.
- Restart-banner state.
- The key stays out of the brain's environment, and no `.env` exists.
- Node 69/69 tests pass.

**Earlier (Stage 7):**
- A fake key against OpenAI returned a real 401, which the app reports without the key.

**Real app:**
- Rebuilt, relaunched, and reached Ready.

## Not tested
- Clicking through the new Settings screen by hand.
- A successful request with a real key. No key has been saved.
