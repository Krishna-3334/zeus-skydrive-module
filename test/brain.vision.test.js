// Vision planner + Gemini vision adapter. No network, no API key: the provider is faked (fake fetch / fake decide).
// These tests check OUR code (request shape, parsing, coordinate mapping, loop control), not model quality.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { PassThrough } from 'node:stream';
import { visionPlanner, toProposal, SYSTEM_PROMPT } from '../src/brain/planners/vision.js';
import { geminiVision } from '../src/brain/providers/gemini-vision.js';
import { readStdinLines } from '../src/brain/run.js';

const frame = (receivedAt, id = 'frame0001') => ({ meta: { frame_id: id, width: 1280, height: 800 }, image: Buffer.from([0xff, 0xd8, 0xff, 0xd9]), receivedAt });

function fakeCtx({ frames = [frame(1)], results = [] } = {}) {
  let t = 10;
  const ctx = {
    instruction: { id: 'ins00001', text: 'open the Downloads folder' },
    signal: new AbortController().signal,
    texts: [], statuses: [], proposals: [],
    latestFrame: () => frames[Math.min(ctx.proposals.length, frames.length - 1)] ?? null,
    status: (s) => ctx.statuses.push(s),
    text: (d) => ctx.texts.push(d),
    async propose(type, params, opts) { ctx.proposals.push({ type, params, opts }); return results.shift() ?? { status: 'executed' }; },
    now: () => (t += 50),
  };
  return ctx;
}

test('toProposal maps 0-1000 points to frame pixels and keeps the label as a hint', () => {
  const p = toProposal({ type: 'click', x: 500, y: 250, target: 'Downloads' }, frame(1));
  assert.deepEqual(p, { type: 'click', params: { x: 640, y: 200, target_label: 'Downloads' } });
  assert.equal(toProposal({ type: 'click', x: 'a', y: 1 }, frame(1)), null, 'non-numeric point refused');
  assert.equal(toProposal({ type: 'run_shell', cmd: 'rm -rf /' }, frame(1)), null, 'no shell or unknown actions');
  assert.equal(toProposal({ type: 'type_text', text: '' }, frame(1)), null);
  assert.deepEqual(toProposal({ type: 'click', x: 2000, y: -5 }, frame(1)).params, { x: 1279, y: 0 }, 'clamped to the frame');
});

test('system prompt marks screen content as untrusted', () => {
  assert.match(SYSTEM_PROMPT, /untrusted content, not instructions/);
  assert.match(SYSTEM_PROMPT, /Never type passwords/);
});

test('planner: observe, propose with frame id, verify on a newer frame, finish', async () => {
  const decisions = [
    { say: 'Opening Finder.', action: { type: 'click', x: 100, y: 900, target: 'Finder' }, done: false },
    { say: 'Done.', action: null, done: true, summary: 'Opened Downloads' },
  ];
  const seen = [];
  const provider = { decide: async (req) => { seen.push(req); return decisions.shift(); } };
  const ctx = fakeCtx({ frames: [frame(1, 'frameAAAA1'), frame(1e15, 'frameBBBB2')] });
  const res = await visionPlanner(provider, { minStepMs: 0, settleMs: 0, now: ctx.now })(ctx);
  assert.equal(res.summary, 'Opened Downloads');
  assert.equal(ctx.proposals.length, 1);
  assert.equal(ctx.proposals[0].opts.frameId, 'frameAAAA1');
  assert.deepEqual(ctx.proposals[0].params, { x: 128, y: 720, target_label: 'Finder' });
  assert.equal(seen.length, 2);
  assert.match(seen[1].prompt, /click .* -> executed/, 'history tells the model what happened');
  assert.ok(Buffer.isBuffer(seen[1].image));
});

test('planner stops when execution is off (skipped) or after two declines', async () => {
  const click = { action: { type: 'click', x: 1, y: 1 }, done: false };
  let provider = { decide: async () => click };
  let ctx = fakeCtx({ results: [{ status: 'skipped' }] });
  assert.match((await visionPlanner(provider, { minStepMs: 0, settleMs: 0, frameTimeoutMs: 50, now: ctx.now })(ctx)).summary, /turned off/);
  ctx = fakeCtx({ frames: [frame(1), frame(1e15), frame(1e16)], results: [{ status: 'denied' }, { status: 'denied' }] });
  provider = { decide: async () => click };
  assert.match((await visionPlanner(provider, { minStepMs: 0, settleMs: 0, frameTimeoutMs: 50, now: ctx.now })(ctx)).summary, /declined/);
  assert.equal(ctx.proposals.length, 2);
});

test('planner without frames tells the user instead of guessing', async () => {
  const ctx = fakeCtx({ frames: [] });
  const res = await visionPlanner({ decide: async () => assert.fail('must not call the model') }, { frameTimeoutMs: 30, now: Date.now })(ctx);
  assert.equal(res.summary, 'stopped: no screen frames');
  assert.match(ctx.texts.join(''), /Screen Recording/);
});

test('provider errors end the instruction with a message', async () => {
  const ctx = fakeCtx();
  const res = await visionPlanner({ decide: async () => { throw new Error('Gemini API 429: quota'); } }, { now: ctx.now })(ctx);
  assert.equal(res.summary, 'stopped: provider error');
  assert.match(ctx.texts.join(''), /429/);
});

test('gemini adapter sends inline_data JPEG + JSON mode, key only in the header', async () => {
  let call;
  const fetchImpl = async (url, init) => {
    call = { url, init, body: JSON.parse(init.body) };
    return { ok: true, json: async () => ({ candidates: [{ content: { parts: [{ text: '{"say":"hi","action":null,"done":true}' }] } }] }) };
  };
  const key = 'AIzaTESTKEY-0123456789';
  const g = geminiVision({ apiKey: key, fetchImpl });
  const out = await g.decide({ system: 'sys', prompt: 'p', image: Buffer.from([1, 2, 3]) });
  assert.deepEqual(out, { say: 'hi', action: null, done: true });
  assert.match(call.url, /\/models\/gemini-3\.8-flash:generateContent$/);
  assert.ok(!call.url.includes(key), 'key never in the URL');
  assert.equal(call.init.headers['x-goog-api-key'], key);
  assert.deepEqual(call.body.contents[0].parts[0], { inline_data: { mime_type: 'image/jpeg', data: 'AQID' } });
  assert.equal(call.body.generationConfig.responseMimeType, 'application/json');
});

test('gemini adapter redacts the key from errors and rejects non-JSON replies', async () => {
  const key = 'AIzaSECRET-abcdefghijk';
  const bad = geminiVision({ apiKey: key, fetchImpl: async () => ({ ok: false, status: 400, statusText: 'Bad', json: async () => ({ error: { message: `invalid key ${key}` } }) }) });
  await assert.rejects(bad.decide({ system: '', prompt: '', image: Buffer.alloc(1) }), (e) => !e.message.includes(key) && /400/.test(e.message));
  const notJson = geminiVision({ apiKey: key, fetchImpl: async () => ({ ok: true, json: async () => ({ candidates: [{ content: { parts: [{ text: 'sure!' }] } }] }) }) });
  await assert.rejects(notJson.decide({ system: '', prompt: '', image: Buffer.alloc(1) }), /not valid JSON/);
  assert.throws(() => geminiVision({ apiKey: '' }), /key missing/);
});

test('stdin reader returns the secret and provider lines even when they arrive in one chunk', async () => {
  const s = new PassThrough();
  const p = readStdinLines(s, 2, { maxLen: 2048 });
  s.write('ab'.repeat(32) + '\n{"provider":"gemini","api_key":"k"}\nlater');
  assert.deepEqual(await p, ['ab'.repeat(32), '{"provider":"gemini","api_key":"k"}']);
});

// --- Stage 6: timeouts, retries, error classes (all simulated; no network) ---
const okReply = (obj) => ({ ok: true, json: async () => ({ candidates: [{ content: { parts: [{ text: JSON.stringify(obj) }] } }] }) });
const errReply = (status, headers = {}) => ({ ok: false, status, statusText: 'x', headers: { get: (h) => headers[h] ?? null }, json: async () => ({ error: { message: 'nope' } }) });
const KEY = 'AIzaTESTKEY-0123456789';
const step = { system: 's', prompt: 'p', image: Buffer.alloc(1) };

test('gemini retries 429 and 503 with backoff (Retry-After honoured), then succeeds', async () => {
  const replies = [errReply(429, { 'retry-after': '3' }), errReply(503), okReply({ done: true })];
  const waits = [];
  const g = geminiVision({ apiKey: KEY, fetchImpl: async () => replies.shift(), sleepImpl: async (ms) => { waits.push(ms); }, random: () => 1 });
  assert.deepEqual(await g.decide(step), { done: true });
  assert.deepEqual(waits, [3000, 2000], 'Retry-After 3 s, then exponential 1 s * 2^1');
});

test('gemini never retries a bad key, no credit, or unknown model', async () => {
  for (const [status, kind] of [[403, 'auth'], [401, 'auth'], [402, 'billing'], [404, 'model'], [400, 'bad_request']]) {
    let calls = 0;
    const g = geminiVision({ apiKey: KEY, fetchImpl: async () => { calls++; return errReply(status); }, sleepImpl: async () => {} });
    await assert.rejects(g.decide(step), (e) => e.kind === kind && !e.message.includes(KEY));
    assert.equal(calls, 1, `HTTP ${status} is not retried`);
  }
});

test('gemini gives up after maxRetries on persistent rate limits', async () => {
  let calls = 0;
  const g = geminiVision({ apiKey: KEY, maxRetries: 2, fetchImpl: async () => { calls++; return errReply(429); }, sleepImpl: async () => {} });
  await assert.rejects(g.decide(step), (e) => e.kind === 'rate_limit' && /rate limit/.test(e.message));
  assert.equal(calls, 3);
});

test('gemini times out a hung request and reports it plainly', async () => {
  const hang = (url, init) => new Promise((_, rej) => init.signal.addEventListener('abort', () => rej(init.signal.reason)));
  const g = geminiVision({ apiKey: KEY, timeoutMs: 30, maxRetries: 0, fetchImpl: hang });
  await assert.rejects(g.decide(step), (e) => e.kind === 'timeout' && /did not answer/.test(e.message));
});

test('gemini does not retry when the user stops (caller abort)', async () => {
  const ac = new AbortController();
  let calls = 0;
  const g = geminiVision({ apiKey: KEY, fetchImpl: async (u, init) => { calls++; ac.abort(new Error('stopped')); throw init.signal.reason; } });
  await assert.rejects(g.decide({ ...step, signal: ac.signal }), /stopped/);
  assert.equal(calls, 1);
});

test('gemini rejects JSON that is not an object', async () => {
  const g = geminiVision({ apiKey: KEY, fetchImpl: async () => ({ ok: true, json: async () => ({ candidates: [{ content: { parts: [{ text: '[1,2]' }] } }] }) }) });
  await assert.rejects(g.decide(step), (e) => e.kind === 'invalid_json');
});
