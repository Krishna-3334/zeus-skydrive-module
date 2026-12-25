// OpenAI Chat Completions vision adapter, shared by every OpenAI-compatible endpoint (OpenAI, OpenRouter, Groq,
// xAI, DeepSeek, Mistral, Ollama, custom). REAL AI: sends the screenshot and instruction to the configured endpoint.
// Checked against the current OpenAI API reference (developers.openai.com, chat completions, 2026-12-16):
//   POST {base}/chat/completions, Authorization: Bearer <key>, user content parts {type:"text"} and
//   {type:"image_url", image_url:{url:"data:image/jpeg;base64,..."}}; reply in choices[0].message.content.
//   response_format {type:"json_object"} only where the preset says the endpoint supports it.
//   Model discovery: GET {base}/models.
// Shape follows Freefall's openai_compatible.py (MIT, see THIRD_PARTY_NOTICES.md). Keyless endpoints (Ollama) send
// no Authorization header.
import { fetchJson, withRetries, parseJsonObject, makeRedactor, b64, checkBaseUrl } from './http.js';

export function openaiCompatibleVision({
  id = 'openai', label = 'OpenAI', apiKey, needsKey = true, model, baseUrl, jsonMode = true, replySchema, extraBody = {}, fetchImpl = fetch,
  timeoutMs = 45_000, maxRetries = 2, baseDelayMs = 1_000, maxDelayMs = 20_000, random = Math.random, sleepImpl,
} = {}) {
  if (needsKey && (typeof apiKey !== 'string' || apiKey.length < 8)) throw new Error(`${label} API key missing`);
  if (typeof model !== 'string' || !model.trim()) throw new Error(`${label}: no model selected`);
  const base = checkBaseUrl(baseUrl);
  const redact = makeRedactor(apiKey);
  const headers = { 'content-type': 'application/json', ...(apiKey ? { authorization: `Bearer ${apiKey}` } : {}) };
  const retry = { maxRetries, baseDelayMs, maxDelayMs, random, ...(sleepImpl ? { sleepImpl } : {}) };
  return {
    name: id,
    model,
    async decide({ system, prompt, image, mimeType = 'image/jpeg', signal, onUsage }) {
      const body = {
        model, temperature: 0.2,
        messages: [
          { role: 'system', content: `${system}\n\nReply with exactly one JSON object and nothing else.` },
          { role: 'user', content: [
            { type: 'text', text: prompt },
            { type: 'image_url', image_url: { url: `data:${mimeType};base64,${b64(image)}` } },
          ] },
        ],
        ...(replySchema ? { response_format: { type: 'json_schema', json_schema: { name: 'step', schema: replySchema } } }
          : jsonMode ? { response_format: { type: 'json_object' } } : {}),
        ...extraBody,
      };
      const json = await withRetries(() => fetchJson({ label, fetchImpl, url: `${base}/chat/completions`, headers, body, signal, timeoutMs, maxDelayMs, redact }), { signal, ...retry });
      if (onUsage && json.usage) {
        const pt = Number(json.usage.prompt_tokens || 0);
        const ct = Number(json.usage.completion_tokens || 0);
        onUsage({ prompt_tokens: pt, completion_tokens: ct, total_tokens: Number(json.usage.total_tokens || (pt + ct)) });
      }
      const msg = json.choices?.[0]?.message;
      if (msg?.refusal) { const e = new Error(`${label} refused: ${String(msg.refusal).slice(0, 200)}`); e.kind = 'refused'; throw e; }
      const content = Array.isArray(msg?.content) ? msg.content.map((p) => p?.text || '').join('') : msg?.content;
      if (!content) { const e = new Error(`${label} returned no content (${json.choices?.[0]?.finish_reason || 'unknown'})`); e.kind = 'empty'; throw e; }
      return parseJsonObject(label, content);
    },
    /** One-word request so a local server loads the model into memory. */
    async warm() {
      await fetchJson({ label, fetchImpl, url: `${base}/chat/completions`, headers, timeoutMs, redact, body: { model, messages: [{ role: 'user', content: 'hi' }], ...extraBody, max_tokens: 1 } });
    },
    async listModels({ signal } = {}) {
      const json = await fetchJson({ label, fetchImpl, url: `${base}/models`, method: 'GET', headers, signal, timeoutMs, redact });
      return (json.data || json.models || []).map((m) => m.id || m.name).filter(Boolean);
    },
  };
}
