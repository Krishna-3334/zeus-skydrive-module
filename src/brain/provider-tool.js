// Provider helper the macOS app runs for Settings › AI: list providers, test a connection, discover models.
// Reads ONE JSON line on stdin (it may hold an API key: never argv/env), writes ONE JSON line on stdout, exits.
//   {"action":"catalog"}
//   {"action":"test",   "provider":"openai", "api_key":"...", "base_url"?, "model"?, "assume_vision"?}
//   {"action":"models", "provider":"ollama", "base_url"?}
// "test" lists the provider's models (an authenticated request that spends no tokens) and reports what Zeus knows
// about the chosen model. Output never contains the key.
import { signIn } from './providers/codex.js';
import { catalog, capabilities, createProbe, createProvider, providerById } from './providers/index.js';
import { readStdinLines } from './run.js';
import { makeRedactor } from './providers/http.js';
import { fileURLToPath } from 'node:url';
import { resolve } from 'node:path';

export async function handle(req, deps = {}) {
  const redact = makeRedactor(req?.api_key);
  try {
    if (req?.action === 'catalog') return { ok: true, providers: catalog() };
    if (req?.action === 'login' && req.provider === 'codex') {
      await signIn();
      req = { ...req, action: 'test' };
    }
    if (req?.action !== 'test' && req?.action !== 'models') return { ok: false, kind: 'config', error: 'unknown action' };
    const p = providerById(req.provider);
    const probe = createProbe(req, deps);
    const models = (await probe.listModels()).slice(0, 500);
    if (req.action === 'models') return { ok: true, provider: req.provider, models };
    const model = String(req.model || p.defaultModel || '').trim();
    let usable = null;
    if (model) {
      try { createProvider({ ...req, model }, deps); usable = { ok: true }; } catch (e) { usable = { ok: false, reason: redact(e.message) }; }
    }
    return {
      ok: true, provider: req.provider, status: p.status, model_count: models.length, models,
      model: model || null, model_listed: model ? models.includes(model) : null,
      capabilities: model ? capabilities(p.id, model) : null, usable,
    };
  } catch (e) {
    return { ok: false, kind: e.kind || 'error', error: redact(e.message).slice(0, 400) };
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === resolve(process.argv[1])) { // (paths may contain spaces)
  let out;
  try {
    const [line] = await readStdinLines(process.stdin, 1, { maxLen: 4096, timeoutMs: 5000 });
    let req;
    try { req = JSON.parse(line); } catch { req = null; }
    out = req ? await handle(req) : { ok: false, kind: 'config', error: 'request is not valid JSON' };
  } catch (e) { out = { ok: false, kind: 'config', error: 'no request on stdin' }; }
  process.stdout.write(JSON.stringify(out) + '\n');
  process.exit(0);
}
