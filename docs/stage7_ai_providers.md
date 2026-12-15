# Stage 7: provider-independent AI

## Pieces
- **Brain, common interface:** `src/brain/providers/index.js`. Each provider exposes `decide({system, prompt, image, signal})`, which returns one JSON object, and `listModels()`. It also holds the registry, the capability metadata, and `createProvider` validation. The vision planner and everything after it (proposals, Swift gate, confirmation, executor, overlay, takeover, emergency stop) are unchanged.
- **Brain, adapters:**
  - `gemini-vision.js`: Gemini API.
  - `anthropic-vision.js`: Claude Messages API.
  - `openai-compatible-vision.js`: OpenAI Chat Completions, also used for OpenRouter, Groq, xAI, DeepSeek, Mistral, Ollama and custom endpoints.
- **Brain, shared HTTP layer:** `http.js` handles the timeout, transient-only retries with backoff, jitter and Retry-After, error classes, redaction (including partly masked keys that vendors echo back), strict JSON-object parsing, and the endpoint rule (https only; plain http only to this Mac).
- **Brain, Settings helper:** `src/brain/provider-tool.js` serves the catalog, the connection test and model discovery. It reads one JSON line on stdin and writes one JSON line out.
- **App:** `AIProviders.swift` holds the provider list (mirrors Node; a test checks they agree), per-provider settings, and the stdin config line. `ProviderTool` runs the helper. `ProviderSettingsView.swift` is the Settings › AI providers UI.
- **Planner mode:** `ai` replaces `gemini`, and Stage 5 settings are migrated. A provider setup the brain can't use (no vision, bad URL…) no longer stops the brain: it starts, and the first instruction explains the problem.

## Status per provider
| Provider | Adapter | Request format checked against official docs | Real successful request |
|---|---|---|---|
| Gemini | own | yes (ai.google.dev) | **no** (no key) |
| Claude | own | yes (platform.claude.com) | **no** (no key) |
| OpenAI | shared, OpenAI-compatible | yes (developers.openai.com) | **no**. One request with a fake key reached OpenAI and got a 401, which Zeus classified as a bad key and redacted correctly. That is not a success. |
| OpenRouter, Groq, xAI, DeepSeek, Mistral | shared, OpenAI-compatible | **no**: endpoint presets from known public base URLs | no |
| Ollama | shared, keyless | **no** | no (not running on this Mac) |
| Custom | shared | n/a | no |

## Capabilities
`capabilities(provider, model)` reports `text`, `vision` (true / false / unknown), `structuredOutput` (JSON mode, or "prompted" and enforced by the parser), `toolCalling`, `streaming`, `nativeComputerUse` (offered by the vendor) and `mode: "vision-adapter"`. These rules are based on model names, not live checks.

- **Models that can't read images** (e.g. `deepseek-chat`) are refused.
- **Models Zeus doesn't know** need the user to turn on "This model accepts images".
- **Native computer use** (each vendor's own tool) is **not implemented**. Every provider runs in Zeus's screenshot (vision adapter) mode.

## Not done
- Native computer-use mode.
- Streaming of provider replies: Zeus uses whole replies per step.
- Provider tool/function calling: actions come back as JSON instead.
- Verification of the eight non-core providers.
- A real API success for any provider.
- Switching provider needs a brain restart (Settings › AI › Restart Brain), but not an app restart.
- The Settings UI builds but hasn't been clicked through.
