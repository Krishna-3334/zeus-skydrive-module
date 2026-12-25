// Anthropic Claude vision provider (REAL AI; sends the screenshot and instruction to Anthropic).
// Checked against the current Claude API docs (platform.claude.com, Messages API + errors, 2026-12-16):
//   POST {base}/messages, headers x-api-key + anthropic-version: 2023-06-01, content blocks
//   {type:"image", source:{type:"base64", media_type, data}} then {type:"text"}; reply in content[].text.
//   529 overloaded_error is transient. Model discovery: GET {base}/models.
// Images go before the text of the user turn, as in Freefall's anthropic.py (MIT, see THIRD_PARTY_NOTICES.md).
// Claude has no JSON response mode here, so the system prompt demands one JSON object and parseJsonObject enforces it.
import { fetchJson, withRetries, parseJsonObject, makeRedactor, b64, checkBaseUrl } from './http.js';

export const DEFAULT_ANTHROPIC_MODEL = 'claude-sonnet-5-5';
export const ANTHROPIC_VERSION = '2023-06-01';
const LABEL = 'Claude';

export function anthropicVision({
  apiKey, model = DEFAULT_ANTHROPIC_MODEL, baseUrl = 'https://api.anthropic.com/v1', fetchImpl = fetch, maxTokens = 1024,
  timeoutMs = 45_000, maxRetries = 2, baseDelayMs = 1_000, maxDelayMs = 20_000, random = Math.random, sleepImpl,
} = {}) {
  if (typeof apiKey !== 'string' || apiKey.length < 10) throw new Error('Claude API key missing');
  const base = checkBaseUrl(baseUrl);
  const redact = makeRedactor(apiKey);
  const headers = { 'content-type': 'application/json', 'x-api-key': apiKey, 'anthropic-version': ANTHROPIC_VERSION };
  const retry = { maxRetries, baseDelayMs, maxDelayMs, random, ...(sleepImpl ? { sleepImpl } : {}) };
  return {
    name: 'anthropic',
    model,
    async decide({ system, prompt, image, mimeType = 'image/jpeg', signal, onUsage }) {
      const body = {
        model, max_tokens: maxTokens, temperature: 0.2,
        system: `${system}\n\nReply with exactly one JSON object and nothing else.`,
        messages: [{ role: 'user', content: [
          { type: 'image', source: { type: 'base64', media_type: mimeType, data: b64(image) } },
          { type: 'text', text: prompt },
        ] }],
      };
      const json = await withRetries(() => fetchJson({ label: LABEL, fetchImpl, url: `${base}/messages`, headers, body, signal, timeoutMs, maxDelayMs, redact }), { signal, ...retry });
      if (onUsage && json.usage) {
        const pt = Number(json.usage.input_tokens || 0);
        const ct = Number(json.usage.output_tokens || 0);
        onUsage({ prompt_tokens: pt, completion_tokens: ct, total_tokens: pt + ct });
      }
      const text = (json.content || []).filter((b) => b.type === 'text' && typeof b.text === 'string').map((b) => b.text).join('');
      if (!text) { const e = new Error(`Claude returned no content (${json.stop_reason || 'unknown'})`); e.kind = 'empty'; throw e; }
      return parseJsonObject(LABEL, text);
    },
    async listModels({ signal } = {}) {
      const json = await fetchJson({ label: LABEL, fetchImpl, url: `${base}/models?limit=100`, method: 'GET', headers, signal, timeoutMs, redact });
      return (json.data || []).map((m) => m.id).filter(Boolean);
    },
  };
}
