// Shared HTTP plumbing for every AI provider adapter: per-attempt timeout, retries for transient errors only
// (408 / 429 / 5xx / 529 / network) with exponential backoff + jitter + Retry-After, plain-language error
// classes, secret redaction, strict JSON-object extraction and base-URL checks.
// The base-URL rule (https, or plain http only to this Mac) follows Freefall's config.check_base_url
// (MIT, Copyright (c) 2026 Freefall contributors; see THIRD_PARTY_NOTICES.md).

const RETRYABLE = new Set([408, 429, 500, 502, 503, 504, 529]);

export function classify(label, status) {
  if (status === 401 || status === 403) return { kind: 'auth', hint: `${label} rejected the API key. Check it in Settings › AI.` };
  if (status === 402) return { kind: 'billing', hint: `The ${label} account has no credit left.` };
  if (status === 404) return { kind: 'model', hint: `${label} does not know this model or endpoint. Check the model in Settings › AI.` };
  if (status === 429) return { kind: 'rate_limit', hint: `${label} rate limit or quota reached. Wait a moment and try again.` };
  if (status === 400 || status === 422) return { kind: 'bad_request', hint: `${label} refused the request.` };
  if (status === 529 || status >= 500) return { kind: 'server', hint: `${label} is having trouble right now.` };
  return { kind: 'http', hint: `${label} returned an error.` };
}

export function sleep(ms, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) return reject(signal.reason);
    const t = setTimeout(() => { signal?.removeEventListener('abort', onAbort); resolve(); }, ms);
    const onAbort = () => { clearTimeout(t); reject(signal.reason); };
    signal?.addEventListener('abort', onAbort, { once: true });
  });
}

function retryAfterMs(res, capMs) {
  const raw = res?.headers?.get?.('retry-after');
  if (raw == null || String(raw).trim() === '') return null; // absent: use backoff (Number(null) would be 0)
  const v = Number(raw);
  return Number.isFinite(v) && v >= 0 ? Math.min(v * 1000, capMs) : null;
}

/** Removes each secret, and also any token starting with its first 5 characters: vendors echo partly masked keys
 *  back in errors (e.g. "sk-proj-ab****wxyz"), which still reveal part of the key. */
export function makeRedactor(...secrets) {
  const list = secrets.filter((s) => typeof s === 'string' && s.length >= 6);
  const esc = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return (text) => list.reduce((t, s) => t.replaceAll(s, '[redacted]').replace(new RegExp(`${esc(s.slice(0, 5))}\\S*`, 'g'), '[redacted]'), String(text ?? ''));
}

/** One HTTP request with a timeout; throws classified errors (`kind`, `retryable`, `retryAfterMs`). */
export async function fetchJson({ label, fetchImpl = fetch, url, method = 'POST', headers = {}, body, signal, timeoutMs = 30_000, maxDelayMs = 20_000, redact = (s) => s }) {
  const timeout = AbortSignal.timeout(timeoutMs);
  const combined = signal ? AbortSignal.any([signal, timeout]) : timeout;
  let res;
  try {
    res = await fetchImpl(url, { method, signal: combined, headers, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
  } catch (e) {
    if (signal?.aborted) throw e; // the user stopped: not an error to retry
    const err = new Error(timeout.aborted ? `${label} did not answer within ${Math.round(timeoutMs / 1000)} s` : `Could not reach ${label}: ${redact(e?.message || e).slice(0, 200)}`);
    err.kind = timeout.aborted ? 'timeout' : 'network'; err.retryable = true;
    throw err;
  }
  const json = await res.json().catch(() => ({}));
  if (!res.ok) {
    const { kind, hint } = classify(label, res.status);
    const detail = json?.error?.message || (typeof json?.error === 'string' ? json.error : '') || res.statusText || '';
    const err = new Error(`${hint} (HTTP ${res.status}: ${redact(detail).slice(0, 200)})`);
    err.status = res.status; err.kind = kind; err.retryable = RETRYABLE.has(res.status);
    err.retryAfterMs = retryAfterMs(res, maxDelayMs);
    throw err;
  }
  return json;
}

/** Retries `attempt()` for transient errors only. Never retries after the caller aborts. */
export async function withRetries(attempt, { signal, maxRetries = 2, baseDelayMs = 1_000, maxDelayMs = 20_000, random = Math.random, sleepImpl = sleep } = {}) {
  for (let n = 0; ; n++) {
    try {
      return await attempt();
    } catch (e) {
      if (signal?.aborted || !e?.retryable || n >= maxRetries) throw e;
      const backoff = Math.min(maxDelayMs, baseDelayMs * 2 ** n) * (0.5 + random() / 2); // jitter
      await sleepImpl(e.retryAfterMs ?? backoff, signal);
    }
  }
}

/** The model's reply must be ONE JSON object. Tolerates ```json fences and text around the object. */
export function parseJsonObject(label, text) {
  if (typeof text !== 'string' || !text.trim()) { const e = new Error(`${label} returned no content`); e.kind = 'empty'; throw e; }
  let t = text.trim().replace(/^```(?:json)?\s*/i, '').replace(/```\s*$/, '');
  let parsed;
  try { parsed = JSON.parse(t); } catch {
    const a = t.indexOf('{'), b = t.lastIndexOf('}');
    try { parsed = a >= 0 && b > a ? JSON.parse(t.slice(a, b + 1)) : undefined; } catch { parsed = undefined; }
    if (parsed === undefined) { const e = new Error(`${label} reply was not valid JSON`); e.kind = 'invalid_json'; throw e; }
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) { const e = new Error(`${label} reply was not a JSON object`); e.kind = 'invalid_json'; throw e; }
  return parsed;
}

/** https anywhere; plain http only to this Mac (Ollama, local servers). Returns the URL without a trailing slash. */
export function checkBaseUrl(url) {
  let u;
  try { u = new URL(url); } catch { throw Object.assign(new Error(`Endpoint URL is not valid: ${String(url).slice(0, 100)}`), { kind: 'config' }); }
  const loopback = ['localhost', '127.0.0.1', '[::1]', '::1'].includes(u.hostname);
  if (u.protocol === 'https:' || (u.protocol === 'http:' && loopback)) return u.toString().replace(/\/+$/, '');
  throw Object.assign(new Error('Endpoint must use https:// (plain http:// is allowed only for this Mac, e.g. Ollama)'), { kind: 'config' });
}

export const b64 = (bytes) => Buffer.from(bytes).toString('base64');
