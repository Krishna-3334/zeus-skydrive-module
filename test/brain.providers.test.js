// Universal provider system: adapters, registry, capability checks, connection tool. No network and no real keys:
// every request goes to a fake fetch. These tests check OUR request shapes, parsing, validation and redaction,
// not any vendor's live behaviour.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { anthropicVision, ANTHROPIC_VERSION } from '../src/brain/providers/anthropic-vision.js';
import { openaiCompatibleVision } from '../src/brain/providers/openai-compatible-vision.js';
import { createProvider, capabilities, PROVIDERS, catalog } from '../src/brain/providers/index.js';
import { parseJsonObject, checkBaseUrl, makeRedactor } from '../src/brain/providers/http.js';
import { handle } from '../src/brain/provider-tool.js';
import { visionPlanner } from '../src/brain/planners/vision.js';

const IMG = Buffer.from([0xff, 0xd8, 0xff, 0xd9]);
const step = { system: 'sys', prompt: 'do it', image: IMG };
const ok = (json) => ({ ok: true, status: 200, json: async () => json });
const err = (status, message = 'nope') => ({ ok: false, status, statusText: 'x', headers: { get: () => null }, json: async () => ({ error: { message } }) });
const recorder = (reply) => { const calls = []; const f = async (url, init) => { calls.push({ url, init, body: init.body ? JSON.parse(init.body) : null }); return typeof reply === 'function' ? reply(calls.length) : reply; }; f.calls = calls; return f; };
const noSleep = async () => {};

test('Claude: Messages API shape, version header, image before text, key only in a header', async () => {
  const key = 'sk-ant-TESTKEY-0123456789';
  const f = recorder(ok({ content: [{ type: 'text', text: '```json\n{"say":"hi","done":true}\n```' }], stop_reason: 'end_turn' }));
  const a = anthropicVision({ apiKey: key, fetchImpl: f });
  assert.deepEqual(await a.decide(step), { say: 'hi', done: true }, 'fenced JSON is accepted');
  const c = f.calls[0];
  assert.equal(c.url, 'https://api.anthropic.com/v1/messages');
  assert.equal(c.init.headers['x-api-key'], key);
  assert.equal(c.init.headers['anthropic-version'], ANTHROPIC_VERSION);
  assert.ok(!c.url.includes(key));
  assert.deepEqual(c.body.messages[0].content[0], { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: IMG.toString('base64') } });
  assert.equal(c.body.messages[0].content[1].type, 'text');
  assert.match(c.body.system, /exactly one JSON object/);
});

test('Claude: 529 overloaded is retried; 401 is not; key never in errors', async () => {
  const key = 'sk-ant-TESTKEY-0123456789';
  const f = recorder((n) => (n === 1 ? err(529) : ok({ content: [{ type: 'text', text: '{"done":true}' }] })));
  assert.deepEqual(await anthropicVision({ apiKey: key, fetchImpl: f, sleepImpl: noSleep }).decide(step), { done: true });
  assert.equal(f.calls.length, 2);
  const g = recorder(err(401, `invalid x-api-key ${key} (sk-ant-T****6789)`));
  await assert.rejects(anthropicVision({ apiKey: key, fetchImpl: g, sleepImpl: noSleep }).decide(step), (e) => e.kind === 'auth' && !e.message.includes(key) && !e.message.includes('sk-ant-T'));
  assert.equal(g.calls.length, 1);
});

test('OpenAI: chat completions with a data-URL image, bearer auth, JSON mode', async () => {
  const key = 'sk-proj-TESTKEY-0123456789';
  const f = recorder(ok({ choices: [{ message: { content: '{"say":"ok","action":null,"done":true}' }, finish_reason: 'stop' }] }));
  const o = openaiCompatibleVision({ apiKey: key, model: 'gpt-6.2-astra', baseUrl: 'https://api.openai.com/v1', fetchImpl: f });
  assert.deepEqual(await o.decide(step), { say: 'ok', action: null, done: true });
  const c = f.calls[0];
  assert.equal(c.url, 'https://api.openai.com/v1/chat/completions');
  assert.equal(c.init.headers.authorization, `Bearer ${key}`);
  assert.equal(c.body.messages[1].content[1].image_url.url, `data:image/jpeg;base64,${IMG.toString('base64')}`);
  assert.deepEqual(c.body.response_format, { type: 'json_object' });
});

test('OpenAI-compatible: keyless Ollama sends no Authorization; refusals and empty replies are errors', async () => {
  const f = recorder(ok({ choices: [{ message: { content: [{ type: 'text', text: '{"done":true}' }] } }] }));
  const o = openaiCompatibleVision({ id: 'ollama', label: 'Ollama', needsKey: false, model: 'llava', baseUrl: 'http://localhost:11434/v1', jsonMode: false, fetchImpl: f });
  assert.deepEqual(await o.decide(step), { done: true }, 'array content parts are joined');
  assert.equal(f.calls[0].init.headers.authorization, undefined);
  assert.equal(f.calls[0].body.response_format, undefined, 'no JSON mode where the endpoint may not support it');
  const r = openaiCompatibleVision({ apiKey: 'k-12345678', model: 'm', baseUrl: 'https://x.test/v1', fetchImpl: async () => ok({ choices: [{ message: { refusal: 'cannot help' } }] }) });
  await assert.rejects(r.decide(step), (e) => e.kind === 'refused');
  const e = openaiCompatibleVision({ apiKey: 'k-12345678', model: 'm', baseUrl: 'https://x.test/v1', fetchImpl: async () => ok({ choices: [{ message: { content: '' }, finish_reason: 'length' }] }) });
  await assert.rejects(e.decide(step), (x) => x.kind === 'empty' && /length/.test(x.message));
});

test('network failures and timeouts are classified and retried a bounded number of times', async () => {
  let calls = 0;
  const down = async () => { calls++; throw new TypeError('fetch failed'); };
  await assert.rejects(anthropicVision({ apiKey: 'sk-ant-TESTKEY-1', fetchImpl: down, sleepImpl: noSleep, maxRetries: 1 }).decide(step), (e) => e.kind === 'network');
  assert.equal(calls, 2);
  const hang = (u, init) => new Promise((_, rej) => init.signal.addEventListener('abort', () => rej(init.signal.reason)));
  await assert.rejects(openaiCompatibleVision({ apiKey: 'k-12345678', model: 'm', baseUrl: 'https://x.test/v1', fetchImpl: hang, timeoutMs: 30, maxRetries: 0 }).decide(step), (e) => e.kind === 'timeout');
});

test('malformed model output is rejected, never guessed', () => {
  assert.deepEqual(parseJsonObject('X', 'Sure! {"done":true} Hope that helps'), { done: true });
  assert.throws(() => parseJsonObject('X', 'I clicked it'), (e) => e.kind === 'invalid_json');
  assert.throws(() => parseJsonObject('X', '[{"done":true}]'), (e) => e.kind === 'invalid_json');
  assert.throws(() => parseJsonObject('X', ''), (e) => e.kind === 'empty');
});

test('registry: every provider has an adapter; config problems are explained, not sent', () => {
  assert.equal(PROVIDERS.length, 11);
  assert.deepEqual(catalog().map((p) => p.id), ['codex', 'gemini', 'anthropic', 'openai', 'openrouter', 'groq', 'xai', 'deepseek', 'mistral', 'ollama', 'custom']);
  assert.deepEqual(PROVIDERS.filter((p) => p.status === 'implemented').map((p) => p.id), ['codex', 'gemini', 'anthropic', 'openai']);
  assert.throws(() => createProvider({ provider: 'nope' }), /Unknown AI provider/);
  assert.throws(() => createProvider({ provider: 'openai', model: 'gpt-6.2-astra' }), /no API key/);
  assert.throws(() => createProvider({ provider: 'deepseek', model: 'deepseek-chat', api_key: 'k-12345678' }), /can't read images/);
  assert.throws(() => createProvider({ provider: 'custom', model: 'my-model' }), /endpoint URL/);
  assert.throws(() => createProvider({ provider: 'custom', model: 'my-model', base_url: 'http://192.168.1.5:8000/v1' }), /https/);
  assert.throws(() => createProvider({ provider: 'custom', model: 'my-model', base_url: 'https://llm.example.com/v1' }), /can't confirm/);
  const c = createProvider({ provider: 'custom', model: 'my-model', base_url: 'https://llm.example.com/v1', assume_vision: true });
  assert.equal(c.providerId, 'custom');
  assert.equal(createProvider({ provider: 'ollama', model: 'llava:13b' }).model, 'llava:13b', 'Ollama needs no key');
  assert.throws(() => createProvider({ provider: 'openrouter', api_key: 'k-12345678' }), /choose a model/);
});

test('capability metadata is explicit, and native computer use is flagged but not claimed as used', () => {
  assert.deepEqual(capabilities('gemini', 'gemini-3.8-flash'), { text: true, vision: true, structuredOutput: true, toolCalling: true, streaming: true, livePerception: false, nativeComputerUse: false, mode: 'vision-adapter' });
  assert.equal(capabilities('anthropic', 'claude-sonnet-5-5').nativeComputerUse, true);
  assert.equal(capabilities('anthropic', 'claude-sonnet-5-5').mode, 'vision-adapter');
  assert.equal(capabilities('deepseek', 'deepseek-chat').vision, false);
  assert.equal(capabilities('groq', 'some-new-model').vision, 'unknown');
  assert.equal(checkBaseUrl('http://localhost:11434/v1/'), 'http://localhost:11434/v1');
});

test('switching providers: the same planner drives Gemini, Claude and OpenAI and gets the same proposal', async () => {
  const action = { say: 'Clicking OK.', action: { type: 'click', x: 500, y: 500, target: 'OK' }, done: false };
  const replies = {
    gemini: ok({ candidates: [{ content: { parts: [{ text: JSON.stringify(action) }] } }] }),
    anthropic: ok({ content: [{ type: 'text', text: JSON.stringify(action) }] }),
    openai: ok({ choices: [{ message: { content: JSON.stringify(action) } }] }),
  };
  for (const id of ['gemini', 'anthropic', 'openai']) {
    let n = 0;
    const fetchImpl = async () => (n++ === 0 ? replies[id] : ok(id === 'gemini' ? { candidates: [{ content: { parts: [{ text: '{"done":true,"summary":"ok"}' }] } }] } : id === 'anthropic' ? { content: [{ type: 'text', text: '{"done":true,"summary":"ok"}' }] } : { choices: [{ message: { content: '{"done":true,"summary":"ok"}' } }] }));
    const provider = createProvider({ provider: id, api_key: 'test-key-0123456789' }, { fetchImpl });
    const proposals = [];
    let t = 0;
    const frames = [{ meta: { frame_id: 'frame0001', width: 1280, height: 800 }, image: IMG, receivedAt: 1 }, { meta: { frame_id: 'frame0002', width: 1280, height: 800 }, image: IMG, receivedAt: 10_000 }];
    const ctx = {
      instruction: { id: 'ins00001', text: 'press OK' }, signal: new AbortController().signal, status() {}, text() {},
      latestFrame: () => frames[Math.min(proposals.length, 1)],
      async propose(type, params, opts) { proposals.push({ type, params, opts }); return { status: 'executed' }; },
      now: () => (t += 100),
    };
    await visionPlanner(provider, { minStepMs: 0, settleMs: 0, now: ctx.now })(ctx);
    assert.deepEqual(proposals[0], { type: 'click', params: { x: 640, y: 400, target_label: 'OK' }, opts: { frameId: 'frame0001' } }, id);
  }
});

test('provider tool: connection test lists models, reports capabilities, and never returns the key', async () => {
  const key = 'sk-proj-TESTKEY-0123456789';
  const fetchImpl = async (url) => (url.endsWith('/models') ? ok({ data: [{ id: 'gpt-6.2-astra' }, { id: 'text-only-1' }] }) : err(500));
  const out = await handle({ action: 'test', provider: 'openai', api_key: key, model: 'gpt-6.2-astra' }, { fetchImpl });
  assert.equal(out.ok, true); assert.equal(out.model_count, 2); assert.equal(out.model_listed, true);
  assert.equal(out.capabilities.vision, true); assert.deepEqual(out.usable, { ok: true });
  assert.ok(!JSON.stringify(out).includes(key));
  const bad = await handle({ action: 'test', provider: 'openai', api_key: key }, { fetchImpl: async () => err(401, `bad key ${key}`) });
  assert.equal(bad.ok, false); assert.equal(bad.kind, 'auth'); assert.ok(!JSON.stringify(bad).includes(key));
  const nokey = await handle({ action: 'test', provider: 'anthropic' });
  assert.equal(nokey.ok, false); assert.match(nokey.error, /no API key/);
  const models = await handle({ action: 'models', provider: 'ollama' }, { fetchImpl: async () => ok({ data: [{ id: 'llava' }] }) });
  assert.deepEqual(models.models, ['llava']);
  assert.equal((await handle({ action: 'catalog' })).providers.length, 11);
});

test('redaction also removes partly masked keys echoed by vendors', () => {
  const r = makeRedactor('sk-proj-ABCDEFGH-123456');
  assert.equal(r('key sk-proj-ABCDEFGH-123456 and sk-pr********3456 end'), 'key [redacted] and [redacted] end');
});

test('ChatGPT requires subscription login, cleans up frames and reports usage', async () => {
  const { existsSync, readFileSync } = await import('node:fs');
  let file, usage;
  const execute = async (args, options) => {
    if (args[0] === 'login') return 'Logged in using ChatGPT';
    file = args.at(-2);
    assert.deepEqual(readFileSync(file), IMG);
    assert.ok(args.includes('read-only') && args.includes('--ignore-user-config'));
    assert.ok(options.input.includes(step.prompt));
    return [
      { type: 'item.completed', item: { type: 'agent_message', text: '{"done":true}' } },
      { type: 'turn.completed', usage: { input_tokens: 10, output_tokens: 3 } },
    ].map(e => JSON.stringify(e)).join('\n');
  };
  const cfg = { provider: 'codex' };
  assert.equal((await handle({ ...cfg, action: 'test' }, { execute })).ok, true);
  assert.deepEqual(await createProvider(cfg, { execute }).decide({ ...step, onUsage: u => usage = u }), { done: true });
  assert.equal(usage.total_tokens, 13);
  assert.equal(existsSync(file), false);
  await assert.rejects(createProvider(cfg, { execute: async () => 'Logged in using API key' }).decide(step), /Sign in/);
});

test('Claude fallback is explicit and excludes auth errors and cancellation', async () => {
  let calls = 0;
  const execute = async () => { calls++; throw new Error('fallback reached'); };
  for (const [fallback, status, aborted] of [[undefined, 503, false], ['codex', 401, false], ['codex', 503, true], ['codex', 429, false]]) {
    const provider = createProvider({ provider: 'anthropic', api_key: 'sk-ant-FAKE-0123456789', fallback },
      { execute, fetchImpl: async () => err(status), maxRetries: 0 });
    await assert.rejects(provider.decide({ ...step, signal: aborted ? AbortSignal.abort() : undefined }));
    assert.equal(calls, status === 429 ? 1 : 0);
  }
});
