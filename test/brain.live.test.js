// Live perception: one persistent model session fed with a continuous stream of frames.
// Everything here is synthetic: drawn-by-hand "frames" (bytes, not pictures), a deterministic mock model, and a mock Gemini
// Live server on 127.0.0.1. No network, no key, no real screen. It checks OUR streaming, limits and safety, not a model.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import WebSocket, { WebSocketServer } from 'ws';
import { FramePump } from '../src/brain/perception/frame-pump.js';
import { ChangeLog, staleReason } from '../src/brain/perception/stale.js';
import { livePlanner } from '../src/brain/planners/live.js';
import { visionPlanner } from '../src/brain/planners/vision.js';
import { localPlanner } from '../src/brain/planners/local.js';
import { geminiLive } from '../src/brain/providers/gemini-live.js';
import { createProvider, capabilities } from '../src/brain/providers/index.js';
import { createBrainServer } from '../src/brain/server.js';
import { authMac } from '../src/brain/protocol.js';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(cond, what = 'condition', ms = 3000) {
  const end = Date.now() + ms;
  while (Date.now() < end) { const v = cond(); if (v) return v; await sleep(5); }
  assert.fail(`timed out: ${what}`);
}
const same = { x: 0, y: 0, w: 0, h: 0 };
let seq = 0;
const mk = (text, { rect = same, w = 1000, h = 1000, at = Date.now() } = {}) => {
  seq += 1;
  return { meta: { frame_id: `frame${String(seq).padStart(5, '0')}`, seq, captured_at: at, width: w, height: h, format: 'jpeg', ...(rect ? { changed_rect: rect } : {}) }, image: Buffer.from(text), receivedAt: at };
};

/** The parts of server.js's ctx a live planner uses, driven by the test. */
function fakeCtx({ text = 'watch the build and press the button', results = [], onPropose } = {}) {
  const controller = new AbortController(); const observers = new Set(); let state = 'active', latest = null, resume = [];
  const ctx = {
    instruction: { id: 'ins00001', text }, signal: controller.signal, texts: [], proposals: [], app: 'Fixture',
    sessionConfig: () => ({ instant_commands: false }), latestFrame: () => latest,
    latestElements: () => ({ appName: ctx.app, elements: [], receivedAt: Date.now() }),
    status() {}, text: (d) => ctx.texts.push(d), usage() {},
    observe: (o) => { observers.add(o); return () => observers.delete(o); },
    whenActive: () => (state === 'active' ? Promise.resolve() : new Promise((r) => resume.push(r))),
    async propose(type, params, opts) { ctx.proposals.push({ type, params, opts }); return onPropose ? onPropose(opts) : results.shift() ?? { status: 'executed' }; },
    // test controls
    frame: (f) => { latest = f; for (const o of [...observers]) o.onFrame?.(f); },
    set: (s) => { state = s; for (const o of [...observers]) o.onState?.(s); if (s === 'active') resume.splice(0).forEach((r) => r()); },
    stop: () => controller.abort(new Error('stopped by user')), observers,
  };
  return ctx;
}

/** Deterministic stand-in for a live model: `onTurn(kind, seen, emit)` decides from every frame it was streamed. */
function mockLive(onTurn, { maxFps = 100, buffered = () => 0 } = {}) {
  const sessions = [];
  return {
    sessions, stream: { kind: 'frames', encodedVideo: false, maxFps },
    async connect({ signal, onEvent, system }) {
      const s = { frames: [], asks: [], responses: [], closed: false, afterClose: 0, system, emit: onEvent };
      sessions.push(s);
      signal.addEventListener('abort', () => { s.closed = true; }, { once: true });
      const turn = (kind) => queueMicrotask(() => { if (!s.closed) onTurn(kind, s, onEvent, sessions.length); });
      return {
        sendFrame: (f) => { if (s.closed) s.afterClose++; else s.frames.push({ text: f.image.toString(), at: Date.now(), meta: f.meta }); },
        bufferedBytes: buffered,
        ask: (t) => { s.asks.push(t); turn('ask'); }, respond: (r) => { s.responses.push(r); turn('respond'); }, close() { s.closed = true; },
      };
    },
  };
}
const act = (id, args) => ({ type: 'call', calls: [{ id, name: 'mac_action', args }] });
const finish = (summary) => ({ type: 'call', calls: [{ id: 'fin', name: 'finish', args: { summary } }] });
const fast = { settleMs: 5, freshFrameMs: 60, firstFrameMs: 300, turnTimeoutMs: 2000 };
const run = (p, ctx, o) => livePlanner(p, { ...fast, ...o })(ctx);

test('frame pump: bounded rate, and the newest frame replaces a waiting one', async () => {
  const sent = [];
  const pump = new FramePump({ send: (f) => sent.push({ t: Date.now(), id: f.image.toString() }), maxFps: 20 });
  for (let i = 0; i < 60; i++) { pump.offer(mk(`f${i}`)); await sleep(5); }
  await sleep(60); pump.close();
  for (let i = 1; i < sent.length; i++) assert.ok(sent[i].t - sent[i - 1].t >= 48, `gap ${sent[i].t - sent[i - 1].t} ms`);
  assert.ok(sent.length >= 4 && sent.length <= 12, `sent ${sent.length}`);
  assert.equal(sent.at(-1).id, 'f59', 'the last screen always gets through');
  assert.equal(pump.stats.sent + pump.stats.replaced, 60, 'every frame was sent or replaced, none queued');
});

test('frame pump: a slow socket holds back one frame, never a queue; close drops it', async () => {
  let buffered = 1e9; const sent = [];
  const pump = new FramePump({ send: (f) => sent.push(f.image.toString()), bufferedBytes: () => buffered, maxFps: 1000, retryMs: 5 });
  for (let i = 0; i < 20; i++) { pump.offer(mk(`f${i}`)); await sleep(2); }
  assert.equal(sent.length, 0); assert.ok(pump.stats.blocked > 0);
  buffered = 0; await until(() => sent.length, 'drain');
  assert.deepEqual(sent, ['f19']);
  buffered = 1e9; pump.offer(mk('late')); const waiting = pump.sentAfter(Date.now() + 1000, 5000);
  pump.close(); buffered = 0; await sleep(20);
  assert.deepEqual(sent, ['f19']); assert.equal(await waiting, null, 'waiters are released on close');
});

test('the model sees what happened BETWEEN decisions, which one picture per decision misses', async () => {
  // A code flashes up while the model is thinking and is gone again before the next decision.
  const flash = async (ctx) => { ctx.frame(mk('idle')); await sleep(30); ctx.frame(mk('code 7')); await sleep(30); ctx.frame(mk('idle')); };
  const provider = mockLive(async (kind, s, emit) => {
    if (kind === 'ask') { await sleep(120); return emit(act('a1', { type: 'wait', ms: 1 })); }
    emit(finish(`saw ${s.frames.map((f) => f.text).find((t) => t.startsWith('code')) ?? 'nothing'}`));
  });
  const ctx = fakeCtx(); const done = run(provider, ctx); await flash(ctx);
  assert.equal((await done).summary, 'saw code 7');
  assert.equal(provider.sessions.length, 1, 'one session for all decisions');

  const pictures = []; const still = fakeCtx(); still.now = Date.now;
  const old = visionPlanner({ decide: async (r) => { pictures.push(r.image.toString()); await sleep(120); return pictures.length === 1 ? { action: { type: 'wait', ms: 1 }, done: false } : { done: true, summary: 'x' }; } }, { minStepMs: 0, settleMs: 0, frameTimeoutMs: 60 })(still);
  await flash(still); await old;
  assert.ok(!pictures.includes('code 7'), 'the still-picture planner never got that frame');
});

test('acts from the newest streamed frame, waits for a newer one before answering, one action at a time', async () => {
  const provider = mockLive((kind, s, emit) => {
    if (kind === 'ask') return emit({ type: 'call', calls: [{ id: 'a1', name: 'mac_action', args: { type: 'click', x: 500, y: 250, target: 'OK' } }, { id: 'a2', name: 'mac_action', args: { type: 'click', x: 1, y: 1 } }] });
    emit(finish(`last seen: ${s.frames.at(-1).text}`));
  });
  const ctx = fakeCtx({ onPropose: async () => { setTimeout(() => ctx.frame(mk('clicked', { rect: { x: 480, y: 240, w: 40, h: 20 } })), 20); return { status: 'executed' }; } });
  const first = mk('before'); ctx.frame(first);
  const r = await run(provider, ctx, { freshFrameMs: 500 });
  assert.equal(r.summary, 'last seen: clicked');
  assert.equal(ctx.proposals.length, 1);
  assert.deepEqual(ctx.proposals[0].params, { x: 500, y: 250, target_label: 'OK' });
  assert.equal(ctx.proposals[0].opts.frameId, first.meta.frame_id, 'Swift can still check which screen it was based on');
  const [resp] = provider.sessions[0].responses;
  assert.deepEqual(resp.map((x) => x.response.status), ['executed', 'ignored']);
  assert.equal(ctx.observers.size, 0, 'nothing keeps listening afterwards');
});

test('stale decisions are not carried out', async (t) => {
  const cases = {
    'the target spot changed meanwhile': [(c) => c.frame(mk('new', { rect: { x: 490, y: 490, w: 20, h: 20 } })), /changed at that spot/],
    'the app did not say what changed': [(c) => c.frame(mk('new', { rect: null })), /changed at that spot/],
    'a frame was lost on the way': [(c) => { seq += 1; c.frame(mk('new')); }, /changed at that spot/],
    'the display changed size': [(c) => c.frame(mk('new', { w: 800 })), /changed at that spot/],
    'another app came to the front': [(c) => { c.app = 'Mail'; }, /another app/],
    'the decision took too long': [() => sleep(150), /took/],
  };
  for (const [name, [change, why]] of Object.entries(cases)) {
    await t.test(name, async () => {
      const provider = mockLive(async (kind, s, emit) => {
        if (kind === 'ask') { await change(ctx); return emit(act('a1', { type: 'click', x: 500, y: 500 })); }
        emit(finish(s.responses[0][0].response.status + ': ' + s.responses[0][0].response.detail));
      });
      const ctx = fakeCtx(); ctx.frame(mk('before'));
      const r = await run(provider, ctx, { maxDecisionMs: 100 });
      assert.match(r.summary, /^stale: /); assert.match(r.summary, why);
      assert.equal(ctx.proposals.length, 0);
    });
  }
  await t.test('a change elsewhere does not block', async () => {
    const provider = mockLive((kind, s, emit) => { if (kind === 'ask') { ctx.frame(mk('new', { rect: { x: 0, y: 0, w: 50, h: 50 } })); return emit(act('a1', { type: 'click', x: 500, y: 500 })); } emit(finish('ok')); });
    const ctx = fakeCtx(); ctx.frame(mk('before')); await run(provider, ctx);
    assert.equal(ctx.proposals.length, 1);
  });
  await t.test('a screen that never holds still ends the request', async () => {
    const provider = mockLive((_k, _s, emit) => { ctx.frame(mk('new', { rect: { x: 500, y: 500, w: 9, h: 9 } })); emit(act('a1', { type: 'click', x: 500, y: 500 })); });
    const ctx = fakeCtx(); ctx.frame(mk('before'));
    assert.match((await run(provider, ctx)).summary, /kept changing/); assert.equal(ctx.proposals.length, 0);
  });
});

test('both ends of a drag are checked', () => {
  const log = new ChangeLog(); const a = mk('a'); log.add(a); log.reset(a); log.add(mk('b', { rect: { x: 100, y: 100, w: 10, h: 10 } }));
  const env = { changes: log, askedAt: 0, now: 1, maxDecisionMs: 100 };
  assert.match(staleReason({ type: 'drag', params: { x: 800, y: 800, from_x: 105, from_y: 105 } }, env), /spot/);
  assert.equal(staleReason({ type: 'drag', params: { x: 800, y: 800, from_x: 500, from_y: 500 } }, env), null);
});

test('a change that arrived before the model was asked, but after its newest frame, still counts', () => {
  const log = new ChangeLog(); const sent = mk('sent'); log.add(sent);
  log.add(mk('waiting for the rate limit', { rect: { x: 500, y: 500, w: 10, h: 10 } }));
  log.reset(sent); assert.equal(log.near(505, 505), true); assert.equal(log.near(50, 50), false);
});

test('Stop ends the session and the stream at once, also while the model is thinking', async () => {
  const provider = mockLive(() => {}); const ctx = fakeCtx(); ctx.frame(mk('a'));
  const done = assert.rejects(run(provider, ctx), /stopped by user/); await until(() => provider.sessions[0]?.asks.length, 'asked');
  const s = provider.sessions[0]; ctx.stop();
  assert.equal(s.closed, true, 'closed before stop() returned');
  const n = s.frames.length; for (let i = 0; i < 5; i++) { ctx.frame(mk('after stop')); await sleep(5); }
  await done;
  assert.equal(s.frames.length, n); assert.equal(s.afterClose, 0);
});

test('Pause or takeover closes the session; Continue opens a new one that knows what was done', async () => {
  const provider = mockLive((kind, s, emit, nth) => {
    if (nth === 1 && kind === 'ask') return emit(act('a1', { type: 'key_press', keys: ['cmd', 'n'] }));
    if (nth === 2) emit(finish('resumed'));
  });
  const ctx = fakeCtx(); ctx.frame(mk('a')); const done = run(provider, ctx);
  await until(() => provider.sessions[0]?.responses.length, 'first action answered');
  ctx.set('paused'); assert.equal(provider.sessions[0].closed, true);
  ctx.frame(mk('private')); await sleep(40);
  assert.equal(provider.sessions.length, 1, 'nothing reopens while paused');
  assert.ok(!provider.sessions[0].frames.some((f) => f.text === 'private')); assert.equal(provider.sessions[0].afterClose, 0);
  ctx.set('active'); ctx.frame(mk('back'));
  assert.equal((await done).summary, 'resumed');
  assert.match(provider.sessions[1].asks[0], /Already done:\nkey_press .*-> executed/);
});

test('a call the model takes back is withdrawn, and the request goes on', async () => {
  const provider = mockLive((kind, s, emit) => { if (kind === 'ask') emit(act('a1', { type: 'click', x: 5, y: 5 })); });
  const ctx = fakeCtx({ onPropose: ({ signal }) => new Promise((_, rej) => signal.addEventListener('abort', () => rej(Object.assign(new Error('w'), { code: 'action_withdrawn' })))) });
  ctx.frame(mk('a')); const done = run(provider, ctx); await until(() => ctx.proposals.length, 'proposed');
  const { emit, responses } = provider.sessions[0];
  emit({ type: 'cancel', ids: ['a1'] }); await sleep(10); emit(finish('changed my mind'));
  assert.equal((await done).summary, 'changed my mind'); assert.equal(responses.length, 0, 'a withdrawn call is not answered');
});

test('a lost connection reopens at most twice, then stops and says so', async () => {
  const provider = mockLive((_k, _s, emit) => emit({ type: 'closed', reason: 'gone' }));
  const ctx = fakeCtx(); ctx.frame(mk('a'));
  assert.match((await run(provider, ctx)).summary, /session lost/);
  assert.equal(provider.sessions.length, 3); assert.match(ctx.texts.join(''), /gone/);
});

test('a spoken answer ends the request; no frames, declines and "clicking is off" stop it', async () => {
  let ctx = fakeCtx(); ctx.frame(mk('a'));
  assert.equal((await run(mockLive((_k, _s, emit) => { emit({ type: 'turn_end' }); emit({ type: 'text', text: 'Two windows ' }); emit({ type: 'text', text: 'are open.' }); emit({ type: 'turn_end' }); }), ctx)).summary, 'Two windows are open.');
  ctx = fakeCtx(); assert.match((await run(mockLive(() => {}), ctx, { firstFrameMs: 30 })).summary, /no screen frames/); assert.match(ctx.texts.join(''), /Screen Recording/);
  const clicker = () => mockLive((_k, _s, emit) => emit(act('a', { type: 'click', x: 1, y: 1 })));
  ctx = fakeCtx({ results: [{ status: 'skipped' }] }); ctx.frame(mk('a')); assert.match((await run(clicker(), ctx)).summary, /turned off/);
  ctx = fakeCtx({ results: [{ status: 'denied' }] }); ctx.frame(mk('a')); assert.match((await run(clicker(), ctx)).summary, /declined/); assert.equal(ctx.proposals.length, 1);
});

// ---- the real Gemini Live adapter against a mock server on this Mac ----
const KEY = 'FAKE-live-key-0123456789';
async function mockGemini(onMessage, { accept = true } = {}) {
  const wss = new WebSocketServer({ host: '127.0.0.1', port: 0, verifyClient: () => accept }); await new Promise((r) => wss.on('listening', r));
  const log = { urls: [], messages: [], closes: 0 };
  wss.on('connection', (ws, req) => {
    log.urls.push(req.url); ws.on('close', () => log.closes++);
    ws.on('message', (d) => { const m = JSON.parse(d); log.messages.push({ at: Date.now(), m }); if (m.setup) ws.send(JSON.stringify({ setupComplete: {} })); onMessage?.(m, (o) => ws.send(Buffer.from(JSON.stringify(o))), ws, log); });
  });
  return { log, base: `http://127.0.0.1:${wss.address().port}/v1beta`, close: () => { for (const c of wss.clients) c.terminate(); return new Promise((r) => wss.close(r)); } };
}

test('Gemini Live wire format: setup, frames, tool answers, several events in one message', async () => {
  const g = await mockGemini((m, send) => { if (m.realtimeInput?.text) send({ serverContent: { outputTranscription: { text: 'ok' }, turnComplete: true }, toolCall: { functionCalls: [{ id: 'c1', name: 'finish', args: { summary: 's' } }] }, usageMetadata: { promptTokenCount: 5, responseTokenCount: 2, totalTokenCount: 7 } }); });
  try {
    const events = [];
    const s = await geminiLive({ apiKey: KEY, model: 'gemini-3.8-live', baseUrl: g.base }).connect({ system: 'rules', onEvent: (e) => events.push(e) });
    s.sendFrame(mk('jpegbytes')); s.ask('hello'); await until(() => events.length >= 4, 'events');
    s.respond([{ id: 'c1', name: 'finish', response: { status: 'ok' } }]); await until(() => g.log.messages.length === 4, 'all messages');
    const [setup, frame, ask, resp] = g.log.messages.map((x) => x.m);
    assert.equal(g.log.urls[0].split('?')[0], '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent');
    assert.equal(setup.setup.model, 'models/gemini-3.8-live'); assert.equal(setup.setup.systemInstruction.parts[0].text, 'rules');
    assert.equal(setup.setup.realtimeInputConfig.turnCoverage, 'TURN_INCLUDES_AUDIO_ACTIVITY_AND_ALL_VIDEO');
    assert.ok(!('sessionResumption' in setup.setup), 'no screen context kept for resumption');
    assert.deepEqual(frame, { realtimeInput: { video: { data: Buffer.from('jpegbytes').toString('base64'), mimeType: 'image/jpeg' } } });
    assert.deepEqual(ask, { realtimeInput: { text: 'hello' } });
    assert.deepEqual(resp, { toolResponse: { functionResponses: [{ id: 'c1', name: 'finish', response: { status: 'ok' } }] } });
    assert.deepEqual(events.map((e) => e.type), ['text', 'call', 'usage', 'turn_end']);
    s.close(); await until(() => g.log.closes === 1, 'socket closed');
  } finally { await g.close(); }
});

test('Gemini Live failures never show the key', async () => {
  const refused = await mockGemini(null, { accept: false });
  const opts = { apiKey: KEY, model: 'gemini-3.8-live' };
  await assert.rejects(geminiLive({ ...opts, baseUrl: refused.base }).connect({ system: '', onEvent() {} }), (e) => /401/.test(e.message) && !e.message.includes(KEY));
  await refused.close();
  const rude = await mockGemini((m, _s, ws) => { if (m.realtimeInput) ws.close(1008, `bad key ${KEY}`); });
  const events = []; const s = await geminiLive({ ...opts, baseUrl: rude.base }).connect({ system: '', onEvent: (e) => events.push(e) });
  s.ask('x'); await until(() => events.length, 'closed'); assert.match(events[0].reason, /1008/); assert.ok(!events[0].reason.includes(KEY));
  await rude.close();
  assert.throws(() => geminiLive({ ...opts, baseUrl: 'http://example.com/v1beta' }), 'no unencrypted remote endpoint');
});

test('only the supported live model is accepted, and it is described as frames, not video', () => {
  const p = createProvider({ provider: 'gemini', api_key: KEY, model: 'gemini-3.8-live' });
  assert.deepEqual(p.stream, { kind: 'frames', encodedVideo: false, maxFps: 1 });
  assert.equal(capabilities('gemini', 'gemini-3.8-live').mode, 'live-frames');
  assert.throws(() => createProvider({ provider: 'gemini', api_key: KEY, model: 'gemini-9-live-preview' }), /does not support the live model/);
  assert.equal(createProvider({ provider: 'gemini', api_key: KEY, model: 'gemini-3.8-flash' }).stream, undefined);
});

// ---- whole chain: app connection -> brain server -> live planner -> Gemini adapter -> mock Gemini server ----
async function app(planner) {
  const secret = randomBytes(32).toString('hex');
  const brain = createBrainServer({ secret, planner, log() {} }); await brain.ready; const { port } = brain;
  const ws = new WebSocket(`ws://127.0.0.1:${port}/v1/brain`); const got = []; ws.on('message', (d) => got.push(JSON.parse(d)));
  let session; let n = 0;
  const send = (type, data = {}) => ws.send(JSON.stringify({ v: 1, type, id: randomBytes(8).toString('hex'), ts: Date.now(), ...(session ? { session } : {}), data }));
  const wait = (type) => until(() => got.find((m) => m.type === type && !m.used && (m.used = true)), type, 6000).catch(() => assert.fail(`no ${type}; got ${JSON.stringify(got.slice(3).map((m) => [m.type, m.data]))}`));
  const hello = await wait('hello'); const nonce = randomBytes(16).toString('hex');
  send('auth', { versions: [1], client: { name: 't', version: '0' }, client_nonce: nonce, mac: authMac(secret, hello.data.server_nonce, nonce) });
  await wait('welcome'); send('session.create'); session = (await wait('session.created')).session; send('session.start'); await wait('session.state');
  const frame = (text, rect = same) => {
    const image = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff]), Buffer.from(text)]); n += 1;
    const head = Buffer.from(JSON.stringify({ v: 1, type: 'frame', id: randomBytes(8).toString('hex'), ts: Date.now(), session, data: { frame_id: `frm${String(n).padStart(6, '0')}`, seq: n, captured_at: Date.now(), width: 1000, height: 1000, format: 'jpeg', byte_length: image.length, changed_rect: rect } }));
    const len = Buffer.alloc(4); len.writeUInt32BE(head.length); ws.send(Buffer.concat([len, head, image]));
  };
  return { send, wait, frame, got, close: async () => { ws.terminate(); await brain.close(); } };
}
const instruction = (text) => ({ instruction_id: randomBytes(8).toString('hex'), text });
const liveFrames = (log) => log.messages.filter((x) => x.m.realtimeInput?.video);

test('end to end: frames keep flowing at 1 per second while waiting for approval; the action goes through the app; Stop cuts the socket', async () => {
  const g = await mockGemini((m, send) => { if (m.realtimeInput?.text) send({ toolCall: { functionCalls: [{ id: 'c1', name: 'mac_action', args: { type: 'click', x: 500, y: 500, target: 'Send' } }] } }); });
  const a = await app(livePlanner(createProvider({ provider: 'gemini', api_key: KEY, model: 'gemini-3.8-live', base_url: g.base }), { settleMs: 5 }));
  const feed = setInterval(() => a.frame('screen'), 40);
  try {
    a.send('instruction.text', instruction('look at the page and press the blue thing'));
    const p = await a.wait('action.propose');
    assert.equal(p.data.type, 'click'); assert.equal(p.data.risk.requires_confirmation, true, 'approval rules still apply');
    await sleep(2300); // the app would be asking the user now
    const sent = liveFrames(g.log);
    assert.ok(sent.length >= 3, `only ${sent.length} frames while waiting`);
    for (let i = 1; i < sent.length; i++) assert.ok(sent[i].at - sent[i - 1].at >= 950, `frames ${sent[i].at - sent[i - 1].at} ms apart`);
    assert.equal(g.log.urls.length, 1, 'one connection'); 
    const t = Date.now(); a.send('safety.emergency_stop', { reason: 'test' }); await until(() => g.log.closes === 1, 'cloud socket closed');
    assert.ok(Date.now() - t < 200, `took ${Date.now() - t} ms`);
    const n = liveFrames(g.log).length; await sleep(1100); assert.equal(liveFrames(g.log).length, n, 'nothing after Stop');
    assert.equal((await a.wait('action.cancelled')).data.action_ids[0], p.data.action_id);
  } finally { clearInterval(feed); await a.close(); await g.close(); }
});

test('a withdrawn call reaches the app as action.cancelled', async () => {
  const g = await mockGemini((m, send) => { if (m.realtimeInput?.text) { send({ toolCall: { functionCalls: [{ id: 'c1', name: 'mac_action', args: { type: 'click', x: 5, y: 5, target: 'Send' } }] } }); setTimeout(() => send({ toolCallCancellation: { ids: ['c1'] } }), 60); } });
  const a = await app(livePlanner(createProvider({ provider: 'gemini', api_key: KEY, model: 'gemini-3.8-live', base_url: g.base })));
  try {
    a.frame('screen'); a.send('instruction.text', instruction('look at the page and press the blue thing'));
    const p = await a.wait('action.propose'); const c = await a.wait('action.cancelled');
    assert.deepEqual(c.data, { action_ids: [p.data.action_id], reason: 'withdrawn' });
  } finally { await a.close(); await g.close(); }
});

test('no session is opened for simple commands, when idle, or in local mode', async () => {
  const provider = mockLive(() => assert.fail('a live session was used'));
  let a = await app(livePlanner(provider));
  try { a.frame('screen'); await sleep(50); assert.equal(provider.sessions.length, 0, 'idle');
    a.send('instruction.text', instruction('open TextEdit')); const p = await a.wait('action.propose'); assert.equal(p.data.type, 'open_app');
    a.send('action.result', { action_id: p.data.action_id, status: 'executed' }); await a.wait('instruction.completed'); assert.equal(provider.sessions.length, 0);
  } finally { await a.close(); }
  a = await app(localPlanner({ waitMs: 50 }));
  try { a.frame('screen'); a.send('instruction.text', instruction('look at the page and press the blue thing')); await a.wait('instruction.completed'); assert.equal(provider.sessions.length, 0); } finally { await a.close(); }
});
