// Gemini vision provider for the computer-use planner (REAL AI; sends the screenshot and instruction to Google).
// Checked against the current Gemini API docs (ai.google.dev, image understanding + API errors + troubleshooting,
// 2026-12-15):
//   POST {base}/models/{model}:generateContent, header x-goog-api-key, parts [{inline_data:{mime_type,data}}, {text}],
//   generationConfig.responseMimeType "application/json". Points use Gemini's convention: normalized 0-1000.
//   Retry only transient errors (408, 429, 5xx) with exponential backoff + jitter and a retry cap; never retry
//   400 / 401 / 402 / 403 / 404. Model discovery: GET {base}/models.
// The API key travels only in the header (never the URL), and errors never include it.
import { fetchJson, withRetries, parseJsonObject, makeRedactor, b64, checkBaseUrl } from './http.js';
import { isGeminiLiveModel } from './gemini-live.js';

export const DEFAULT_GEMINI_MODEL = 'gemini-3.8-flash';
const LABEL = 'Gemini';

export function geminiVision({
  apiKey, model = DEFAULT_GEMINI_MODEL, baseUrl = 'https://generativelanguage.googleapis.com/v1beta', fetchImpl = fetch,
  timeoutMs = 30_000, maxRetries = 2, baseDelayMs = 1_000, maxDelayMs = 20_000, random = Math.random, sleepImpl,
} = {}) {
  if (typeof apiKey !== 'string' || apiKey.length < 10) throw new Error('Gemini API key missing');
  const base = checkBaseUrl(baseUrl);
  const redact = makeRedactor(apiKey);
  const headers = { 'content-type': 'application/json', 'x-goog-api-key': apiKey };
  const retry = { maxRetries, baseDelayMs, maxDelayMs, random, ...(sleepImpl ? { sleepImpl } : {}) };
  return {
    name: 'gemini',
    model,
    /** One planning step: latest screenshot + text context -> parsed JSON object. */
    async decide({ system, prompt, image, mimeType = 'image/jpeg', signal, onUsage }) {
      const body = {
        systemInstruction: { parts: [{ text: system }] },
        contents: [{ role: 'user', parts: [{ inline_data: { mime_type: mimeType, data: b64(image) } }, { text: prompt }] }],
        generationConfig: { responseMimeType: 'application/json', temperature: 0.2 },
      };
      const json = await withRetries(() => fetchJson({ label: LABEL, fetchImpl, url: `${base}/models/${encodeURIComponent(model)}:generateContent`, headers, body, signal, timeoutMs, maxDelayMs, redact }), { signal, ...retry });
      if (onUsage && json.usageMetadata) {
        const pt = Number(json.usageMetadata.promptTokenCount || 0);
        const ct = Number(json.usageMetadata.candidatesTokenCount || 0);
        onUsage({ prompt_tokens: pt, completion_tokens: ct, total_tokens: Number(json.usageMetadata.totalTokenCount || (pt + ct)) });
      }
      const cand = json.candidates?.[0];
      const text = (cand?.content?.parts || []).filter((p) => typeof p.text === 'string' && !p.thought).map((p) => p.text).join('');
      if (!text) { const e = new Error(`Gemini returned no content (${cand?.finishReason || json.promptFeedback?.blockReason || 'unknown'})`); e.kind = 'empty'; throw e; }
      return parseJsonObject(LABEL, text);
    },
    /** Model ids this key can use for generateContent, plus the live model Zeus supports. Also the connection test (no tokens spent). */
    async listModels({ signal } = {}) {
      const json = await fetchJson({ label: LABEL, fetchImpl, url: `${base}/models?pageSize=200`, method: 'GET', headers, signal, timeoutMs, redact });
      return (json.models || []).filter((m) => (m.supportedGenerationMethods || ['generateContent']).includes('generateContent') || isGeminiLiveModel(String(m.name || '').replace(/^models\//, '')))
        .map((m) => String(m.name || '').replace(/^models\//, '')).filter(Boolean);
    },
  };
}
