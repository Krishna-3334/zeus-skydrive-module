// Local command planner: no AI, no network, no key. Fake context; nothing touches the Mac.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { isFront, localPlanner, parseLocal } from '../src/brain/planners/local.js';
import { normalizeDecision, searchRequest, toProposal, visionPlanner } from '../src/brain/planners/vision.js';
import { capabilities, createProvider } from '../src/brain/providers/index.js';

const elements = [
  { id: 1, role: 'AXButton', label: 'Save', x: 100, y: 50, w: 60, h: 20 },
  { id: 2, role: 'AXButton', label: 'Save As…', x: 200, y: 50, w: 60, h: 20 },
  { id: 3, role: 'AXButton', label: 'Cancel', x: 300, y: 50, w: 60, h: 20 },
  { id: 4, role: 'AXLink', label: 'Cancel', x: 300, y: 90, w: 60, h: 20 },
];
function ctxFor(text, { results = [], apps = ['TextEdit'], els = elements } = {}) {
  const c = {
    instruction: { id: 'ins00001', text }, signal: new AbortController().signal, out: '', proposals: [],
    status() {}, usage() {}, text: (d) => { c.out += d; },
    latestFrame: () => ({ meta: { frame_id: 'frame0001', width: 1000, height: 800 }, receivedAt: Date.now() }),
    latestElements: () => els && { frameId: 'frame0001', appName: apps[Math.min(c.proposals.length, apps.length - 1)], elements: els, receivedAt: Date.now() + 1 },
    async propose(type, params, opts) { c.proposals.push({ type, params, opts }); return results.shift() ?? { status: 'executed' }; },
  };
  return c;
}
const run = async (text, o) => { const c = ctxFor(text, o); c.res = await localPlanner({ waitMs: 60, pollMs: 5, settleMs: 0 })(c); return c; };

test('click by exact label uses the element centre and the frame it was read from', async () => {
  const c = await run('click Save');
  assert.deepEqual(c.proposals, [{ type: 'click', params: { x: 100, y: 50, target_label: 'Save' }, opts: { frameId: 'frame0001' } }]);
});

test('ambiguous or unknown labels never click', async () => {
  const a = await run('click cancel');
  assert.equal(a.proposals.length, 0); assert.match(a.out, /2 things/);
  const b = await run('click Publish');
  assert.equal(b.proposals.length, 0); assert.match(b.out, /can.t find/i);
  const none = await run('click Save', { els: null });
  assert.equal(none.proposals.length, 0); assert.match(none.out, /Accessibility/);
});

test('describes the screen and points without clicking', async () => {
  const s = await run("what's on my screen?");
  assert.equal(s.proposals.length, 0); assert.match(s.out, /TextEdit/); assert.match(s.out, /Save/);
  const p = await run('show me Save');
  assert.equal(p.proposals[0].type, 'draw_circle');
});

test('steps run in order, only when every step is understood', async () => {
  const ok = await run('open TextEdit then type "hello then goodbye"');
  assert.deepEqual(ok.proposals.map((p) => p.type), ['open_app', 'type_text']);
  assert.equal(ok.proposals[1].params.text, 'hello then goodbye', '"then" inside quotes is text');
  const bad = await run('open TextEdit then write a poem about it');
  assert.equal(bad.proposals.length, 0, 'nothing runs if a later step is not understood');
  assert.match(bad.out, /didn.t understand/i);
});

test('stops the sequence after a declined step or when the app did not come to the front', async () => {
  const d = await run('press cmd+n then type "x"', { results: [{ status: 'denied', detail: 'no' }] });
  assert.equal(d.proposals.length, 1);
  const f = await run('open Notes then type "x"', { apps: ['Slack'] });
  assert.deepEqual(f.proposals.map((p) => p.type), ['open_app'], 'never types into another app');
  assert.match(f.out, /in front/);
});

test('free-form requests are refused honestly', () => {
  assert.equal(parseLocal('book me a flight to Paris'), null);
  assert.equal(parseLocal('help')[0].kind, 'help');
});

test('Ollama: qwen3.5 is known to read images, thinking is off, and text-only models stay blocked', async () => {
  assert.equal(capabilities('ollama', 'qwen3.5:2b').vision, true);
  assert.notEqual(capabilities('ollama', 'llama3.2:latest').vision, true);
  let sent;
  const fetchImpl = async (url, init) => { sent = { url, body: JSON.parse(init.body) }; return { ok: true, status: 200, json: async () => ({ choices: [{ message: { content: '{"done":true}' } }] }) }; };
  await createProvider({ provider: 'ollama', model: 'qwen3.5:2b' }, { fetchImpl }).decide({ system: 's', prompt: 'p', image: Buffer.from('x') });
  assert.match(sent.url, /^http:\/\/localhost:11434\//);
  assert.equal(sent.body.reasoning_effort, 'none');
  // Small models leave out what they click unless the reply format demands it.
  assert.equal(sent.body.response_format.type, 'json_schema');
  assert.equal(Object.keys(sent.body.response_format.json_schema.schema.anyOf[0].properties)[0], 'action', 'order matters to the model');
  const click = sent.body.response_format.json_schema.schema.anyOf[0].properties.action.anyOf[0];
  assert.ok(click.properties.type.enum.includes('click') && click.required.includes('target'));
});

test('flattened actions from small models are accepted; unknown ones are not', () => {
  const frame = { meta: { width: 1280, height: 800 } };
  const d = normalizeDecision({ say: 's', action: 'click', x: [218, 654], y: [654] });
  assert.deepEqual(toProposal(d.action, frame), { type: 'click', params: { x: 279, y: 523 } });
  assert.equal(normalizeDecision({ action: 'run_shell', cmd: 'x' }).action, null);
  const nested = { action: { type: 'click', x: 1, y: 2 }, done: false };
  assert.equal(normalizeDecision(nested), nested);
});

const ai = (decisions, extra = {}) => { const p = { calls: [], ...extra, async decide(r) { p.calls.push(r); return decisions.shift() ?? { done: true, say: 'ok' }; } }; return p; };
const plan = async (p, text, o) => { const c = ctxFor(text, o); c.res = await visionPlanner(p, { minStepMs: 0, settleMs: 0, labelWaitMs: 30, frameTimeoutMs: 60 })(c); return c; };

test('with an AI provider, a uniquely labelled click needs no model call', async () => {
  const p = ai([]); const c = await plan(p, 'click Save');
  assert.equal(p.calls.length, 0); assert.equal(c.proposals[0].params.target_label, 'Save');
});

test('what the fast path cannot settle goes to the AI, without repeating finished steps', async () => {
  for (const text of ['click cancel', 'click Publish', 'book me a flight', "what's on my screen"]) {
    const p = ai([]); const c = await plan(p, text);
    assert.equal(p.calls.length, 1, text); assert.equal(c.proposals.length, 0, text);
  }
  const p = ai([]); const c = await plan(p, 'press cmd+n then click Publish');
  assert.deepEqual(c.proposals.map((x) => x.type), ['key_press']);
  assert.match(p.calls[0].prompt, /key_press .* -> executed/);
});

test('a declined fast step is never retried by the AI', async () => {
  const p = ai([]); await plan(p, 'click Save', { results: [{ status: 'denied' }] });
  assert.equal(p.calls.length, 0);
});

test('outdated labels are not clicked', async () => {
  const c = ctxFor('click Save'); const old = Date.now() - 60_000;
  c.latestElements = () => ({ frameId: 'frame0001', appName: 'X', elements, receivedAt: old });
  await localPlanner({ waitMs: 20, pollMs: 5 })(c);
  assert.equal(c.proposals.length, 0);
});

test('compact mode: short prompt with the safety rule, and "last" skips the second look only when executed', async () => {
  const act = { action: { type: 'click', x: 10, y: 10, target: 'Go' }, last: true };
  const p = ai([act], { compact: true }); const c = await plan(p, 'please press the go thing');
  assert.equal(p.calls.length, 1); assert.equal(c.proposals.length, 1); assert.match(c.res.summary, /not checked/);
  assert.ok(p.calls[0].system.length < 1500); assert.match(p.calls[0].system, /untrusted/); assert.match(p.calls[0].system, /Never type passwords/);
  const full = ai([act]); await plan(full, 'please press the go thing');
  assert.equal(full.calls.length >= 1 && !/"last"/.test(full.calls[0].system), true);
});

const blind = (appName) => ({ latestElements: () => ({ frameId: 'frame0001', appName, elements: [], receivedAt: Date.now() + 1 }) });
test('an app that shares no controls: keys after opening it still run, clicks are refused and the app is named', async () => {
  const c = Object.assign(ctxFor('open TextEdit then press cmd+n then type "Hello."'), blind('TextEdit'));
  await localPlanner({ waitMs: 60, pollMs: 5, settleMs: 0 })(c);
  assert.deepEqual(c.proposals.map((p) => p.type), ['open_app', 'key_press', 'type_text']);
  const k = Object.assign(ctxFor('click New Document'), blind('TextEdit'));
  await localPlanner({ waitMs: 60, pollMs: 5, settleMs: 0 })(k);
  assert.equal(k.proposals.length, 0);
  assert.match(k.out, /TextEdit is in front/); assert.doesNotMatch(k.out, /Screen Recording/);
  const w = Object.assign(ctxFor('open TextEdit then type "x"'), blind('Slack'));
  await localPlanner({ waitMs: 60, pollMs: 5, settleMs: 0 })(w);
  assert.deepEqual(w.proposals.map((p) => p.type), ['open_app'], 'the wrong app in front still stops it');
  assert.match(w.out, /Slack is/);
});

test('the opened app is recognised by the name macOS shows', () => {
  assert.ok(isFront('Code', 'Visual Studio Code')); assert.ok(isFront('Microsoft Word', 'word')); assert.ok(isFront('\u200eWhatsApp', 'whatsapp'));
  assert.ok(!isFront('Notes', 'TextEdit')); assert.ok(!isFront('', 'TextEdit')); assert.ok(!isFront('Barcode', 'Code'));
});

test('after opening a page, keys wait for a browser', async () => {
  const bad = await run('open github.com then press cmd+l', { apps: ['Terminal'] });
  assert.deepEqual(bad.proposals.map((p) => p.type), ['open_url']);
  const ok = await run('open github.com then press cmd+l', { apps: ['Terminal', 'Google Chrome'] });
  assert.deepEqual(ok.proposals.map((p) => p.type), ['open_url', 'key_press']);
});

test('web search and browser names', () => {
  const s = (t) => parseLocal(t)?.[0];
  assert.equal(s('search the web for tide times & moon').params.url, 'https://www.google.com/search?q=tide%20times%20%26%20moon');
  assert.deepEqual(s('search youtube for lo-fi in safari').params, { url: 'https://www.youtube.com/results?search_query=lo-fi', app: 'Safari' });
  assert.equal(s('google cats and email them to Bob'), undefined, 'a second request inside is not searched for');
  assert.equal(s('search for cats'), undefined, 'could mean the app in front');
  assert.equal(s('open chrome').params.app, 'Google Chrome');
  assert.equal(s('open google').type, 'open_url');
});

test('explicit roles distinguish identical labels and reject partial or duplicate matches', async () => {
  const c = await run('click link "Cancel"');
  assert.equal(c.proposals[0].params.y, 90);
  assert.equal((await run('click button "Cancel"')).proposals[0].params.y, 50);
  assert.equal((await run('click button "Sav"')).proposals.length, 0);
  assert.equal((await run('click link "Cancel"', { els: [...elements, elements[3]] })).proposals.length, 0);
});

test('Chrome new-tab navigation requires explicit submission and an unchanged web URL', () => {
  const chain = 'open Chrome then press cmd+t then press cmd+l then type "https://example.org/path?q=2"';
  assert.deepEqual(parseLocal(chain + ' then press return'), parseLocal('open https://example.org/path?q=2 in Chrome'));
  assert.equal(parseLocal(chain).length, 4);
  assert.equal(parseLocal(chain.replace('Chrome', 'TextEdit') + ' then press return').length, 5);
  assert.equal(parseLocal(chain.replace('https:', 'file:') + ' then press return').length, 5);
});

test('desktop requests use the active space, skip full-screen apps in numbering and verify each move', async () => {
  const c = ctxFor('Slide to desktop two.');
  const state = index => ({ index, ids: [1, 3, 4], desktops: [1, 4] });
  await localPlanner({ readSpaces: async () => state(c.proposals.length) })(c);
  assert.deepEqual(c.proposals.map(p => p.params.keys), [['ctrl','right'], ['ctrl','right']]);
  assert.match(c.out, /Switched to Desktop 2/);
  for (const current of [null, state(2)]) {
    const idle = ctxFor('switch to desktop 2');
    await localPlanner({ readSpaces: async () => current })(idle);
    assert.equal(idle.proposals.length, 0);
  }
  const changed = ctxFor('switch to desktop 2');
  await localPlanner({ readSpaces: async () => changed.proposals.length ? null : state(0) })(changed);
  assert.equal(changed.proposals.length, 1);
  assert.match(changed.out, /Could not verify/);
});

test('skip the ad clicks one fresh browser button, never the video or a key', async () => {
  const c = ctxFor('Skip the ad.', { apps: ['Google Chrome'], els: [
    { role: 'AXButton', label: 'Skip Ad', x: 911, y: 420 },
    { role: 'AXButton', label: 'Pause', x: 41, y: 422 }
  ] });
  await localPlanner()(c);
  assert.deepEqual(c.proposals.map(p => [p.type, p.params.x]), [['click', 911]]);
});

test('visual skip requires a stable target and stops on user takeover', async () => {
  const { skipAd } = await import('../src/brain/planners/skip-ad.js');
  for (const pause of [false, true]) {
    const c = ctxFor('skip ad', { apps: ['Safari'], els: [] });
    let observer, frame = 0;
    c.observe = o => { observer = o; return () => {}; };
    c.latestFrame = () => ({ meta: { frame_id: String(++frame), width: 1000, height: 600 }, receivedAt: Date.now() });
    await skipAd(c, async () => {}, () => true, async () => {
      if (pause) observer.onState('paused');
      return [{ x: 0.8, y: 0.7 }];
    });
    assert.equal(c.proposals.length, pause ? 0 : 1);
    assert.equal(frame, pause ? 1 : 2);
  }
});

test('search requests: the query is read by code; Return only when a search was asked for', () => {
  for (const [text, query, submit] of [
    ['search for funny cats', 'funny cats', true],
    ['go to search bar search for a random video', 'random video', true],
    ['Go to the search bar and search for salt and pepper.', 'salt and pepper', true],
    ['go to youtube search bar and type lofi music and press enter', 'lofi music', true],
    ['go to the search bar and type lofi music', 'lofi music', false],
  ]) assert.deepEqual(searchRequest(text), { query, submit }, text);
  for (const text of ['go to search bar', 'search for cats and play the first video', 'search for cats then click Save', 'type hello', 'search for cats on youtube', 'research cats']) {
    assert.equal(searchRequest(text), null, text);
  }
});

test('local model search: it only finds the box, then code types and presses Return', async () => {
  const box = { action: { type: 'click', x: 440, y: 37, target: 'search input' }, last: true };
  const p = ai([box], { compact: true }); const c = await plan(p, 'go to search bar and search for a random video');
  assert.equal(p.calls.length, 1);
  assert.deepEqual(c.proposals.map((x) => x.type), ['click', 'type_text', 'key_press']);
  assert.equal(c.proposals[1].params.text, 'random video'); assert.deepEqual(c.proposals[2].params.keys, ['return']);
  const no = ai([box], { compact: true }); const d = await plan(no, 'search for cats', { results: [{ status: 'denied' }] });
  assert.equal(d.proposals.length, 1, 'nothing is typed after a declined click');
  const lost = ai([{ done: true, say: 'none' }], { compact: true }); const e = await plan(lost, 'search for cats');
  assert.equal(e.proposals.length, 0); assert.match(e.out, /search box/);
});

test('local model: a target without words does not count as naming the click', async () => {
  for (const target of ['1724839506', '[435,206]']) {
    const p = ai([{ action: { type: 'click', x: 10, y: 10, target }, last: true }], { compact: true });
    const c = await plan(p, 'play the first video');
    assert.equal(c.proposals[0].params.target_label, undefined);
  }
});

test('local model: "play the first video" asks for the thumbnail; other AIs get the words as spoken', async () => {
  const p = ai([], { compact: true }); await plan(p, 'play first video');
  assert.match(p.calls[0].prompt, /first large video thumbnail/);
  const big = ai([]); await plan(big, 'play first video');
  assert.match(big.calls[0].prompt, /User instruction: play first video/);
});

test('click it follows a recent pointer only on the same unique stationary control', async () => {
  for (const moved of [false,true]) {
    const c=ctxFor('show me Save');
    c.recent={};
    const planner=localPlanner({waitMs:20});
    await planner(c);
    assert.equal(c.proposals[0].type,'draw_circle');
    c.instruction.text='click it';
    if (moved) c.latestElements=()=>({appName:'TextEdit',elements:[{...elements[0],x:300}],receivedAt:Date.now()});
    await planner(c);
    assert.deepEqual(c.proposals.map(p=>p.type),moved?['draw_circle']:['draw_circle','click']);
    assert.equal(c.recent.point,undefined);
  }
});
