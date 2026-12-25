// Protocol v1 tests for the local brain. Uses mock clients over real loopback WebSockets.
// The planners here are test fixtures (scripted), not AI. No input events are ever posted.
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { randomBytes, randomUUID } from 'node:crypto';
import { mkdtempSync, rmSync, statSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import WebSocket from 'ws';
import { createBrainServer } from '../src/brain/server.js';
import { authMac, validateEnvelope, classifyRisk, mergeRisk, encodeBinaryFrame, LIMITS, CLOSE } from '../src/brain/protocol.js';
import { loadOrCreateSecret } from '../src/brain/secret.js';

const SECRET = randomBytes(32).toString('hex');
const servers = [];
after(async () => { for (const s of servers) await s.close('test end'); });

async function brain(opts = {}) {
  const b = createBrainServer({ secret: SECRET, heartbeatMs: 5000, ...opts });
  servers.push(b); await b.ready; return b;
}
const mid = () => randomUUID().replace(/-/g, '');

function client(url, { headers } = {}) {
  const ws = new WebSocket(url, { headers });
  const inbox = []; const waiters = [];
  const c = {
    ws, inbox,
    closed: new Promise((r) => ws.on('close', (code, reason) => r({ code, reason: reason.toString() }))),
    opened: new Promise((r, j) => { ws.on('open', r); ws.on('error', j); ws.on('unexpected-response', (_, res) => j(new Error(`HTTP ${res.statusCode}`))); }),
    send(type, data = {}, session, extra = {}) { const m = { v: 1, type, id: mid(), ts: Date.now(), ...(session ? { session } : {}), data, ...extra }; ws.send(JSON.stringify(m)); return m; },
    next(type, ms = 2000) {
      const i = inbox.findIndex((m) => m.type === type);
      if (i >= 0) return Promise.resolve(inbox.splice(i, 1)[0]);
      return new Promise((res, rej) => { const w = { type, res }; waiters.push(w); setTimeout(() => { const k = waiters.indexOf(w); if (k >= 0) { waiters.splice(k, 1); rej(new Error(`timeout waiting for ${type}; got ${inbox.map((m) => m.type).join(',')}`)); } }, ms); });
    },
  };
  ws.on('message', (d) => {
    const m = JSON.parse(d.toString());
    const k = waiters.findIndex((w) => w.type === m.type);
    if (k >= 0) waiters.splice(k, 1)[0].res(m); else inbox.push(m);
  });
  return c;
}

async function authed(b, { secret = SECRET, versions = [1] } = {}) {
  const c = client(b.url()); await c.opened;
  const hello = await c.next('hello');
  const nonce = randomBytes(16).toString('hex');
  c.send('auth', { versions, client: { name: 'test', version: '0' }, client_nonce: nonce, mac: authMac(secret, hello.data.server_nonce, nonce) });
  return c;
}

async function activeSession(c) {
  await c.next('welcome');
  c.send('session.create');
  const created = await c.next('session.created');
  c.send('session.start', {}, created.session);
  assert.equal((await c.next('session.state')).data.state, 'active');
  return created;
}

test('successful connection: hello, auth, welcome with negotiated version', async () => {
  const b = await brain(); const c = await authed(b);
  const w = await c.next('welcome');
  assert.equal(w.data.version, 1);
  assert.equal(w.data.limits.max_text_bytes, LIMITS.maxTextBytes);
  assert.equal(validateEnvelope(w, 'b2c'), null);
  c.ws.close();
});

test('failed authentication closes with 4401', async () => {
  const b = await brain(); const c = await authed(b, { secret: randomBytes(32).toString('hex') });
  assert.equal((await c.next('error')).data.code, 'auth_failed');
  assert.equal((await c.closed).code, CLOSE.AUTH_FAILED);
});

test('invalid handshake: first message is not auth', async () => {
  const b = await brain(); const c = client(b.url()); await c.opened; await c.next('hello');
  c.send('session.create');
  assert.equal((await c.next('error')).data.code, 'auth_required');
  assert.equal((await c.closed).code, CLOSE.AUTH_FAILED);
});

test('invalid handshake: garbage before auth closes', async () => {
  const b = await brain(); const c = client(b.url()); await c.opened; await c.next('hello');
  c.ws.send('not json');
  assert.equal((await c.closed).code, CLOSE.AUTH_FAILED);
});

test('auth timeout closes with 4408', async () => {
  const b = await brain({ authTimeoutMs: 100 }); const c = client(b.url()); await c.opened;
  assert.equal((await c.closed).code, CLOSE.AUTH_TIMEOUT);
});

test('unsupported protocol version is rejected', async () => {
  const b = await brain(); const c = await authed(b, { versions: [2, 3] });
  assert.equal((await c.next('error')).data.code, 'unsupported_version');
  assert.equal((await c.closed).code, CLOSE.UNSUPPORTED_VERSION);
});

test('browser Origin header is refused at upgrade', async () => {
  const b = await brain(); const c = client(b.url(), { headers: { Origin: 'https://evil.example' } });
  await assert.rejects(c.opened, /403/);
});

test('invalid schema: unknown field, wrong direction, bad types get invalid_message and keep the connection', async () => {
  const b = await brain(); const c = await authed(b); await c.next('welcome');
  c.send('session.create', { extra: 1 });
  assert.match((await c.next('error')).data.message, /not allowed/);
  c.send('action.propose', {}, mid()); // brain-to-client type sent by client
  assert.match((await c.next('error')).data.message, /(not allowed in this direction|invalid)/);
  c.ws.send(JSON.stringify({ v: 1, type: 'session.create', id: 'x', ts: Date.now(), data: {} }));
  assert.equal((await c.next('error')).data.code, 'invalid_message');
  c.send('session.create');
  assert.ok(await c.next('session.created'));
  c.ws.close();
});

test('duplicate message ids and stale timestamps are rejected (replay protection)', async () => {
  const b = await brain(); const c = await authed(b); await c.next('welcome');
  const m = c.send('session.create'); await c.next('session.created');
  c.ws.send(JSON.stringify(m));
  assert.equal((await c.next('error')).data.code, 'duplicate_message');
  c.send('session.create', {}, undefined, { ts: Date.now() - 10 * 60_000 });
  assert.match((await c.next('error')).data.message, /timestamp/);
  c.ws.close();
});

test('oversized text message closes with 1009', async () => {
  const b = await brain({ limits: { ...LIMITS, maxTextBytes: 1024 } }); const c = await authed(b); await c.next('welcome');
  c.send('session.create', {}, undefined, { pad: 'x'.repeat(2000) });
  assert.equal((await c.closed).code, CLOSE.TOO_BIG);
});

test('oversized binary frame closes with 1009 (transport limit)', async () => {
  const b = await brain({ limits: { ...LIMITS, maxFrameBytes: 1000, maxFrameHeaderBytes: 100 } }); const c = await authed(b); await c.next('welcome');
  c.ws.send(Buffer.alloc(5000));
  assert.equal((await c.closed).code, CLOSE.TOO_BIG);
});

test('binary screenshot frame is accepted; malformed frame is rejected', async () => {
  let seen;
  const b = await brain({ planner: async (ctx) => { seen = ctx.latestFrame(); return { summary: 'ok' }; } });
  const c = await authed(b); const { session } = await activeSession(c);
  const jpeg = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff]), Buffer.alloc(100)]);
  const header = { v: 1, type: 'frame', id: mid(), ts: Date.now(), session, data: { frame_id: mid(), seq: 1, captured_at: Date.now(), width: 1280, height: 800, format: 'jpeg', byte_length: jpeg.length } };
  c.ws.send(encodeBinaryFrame(header, jpeg));
  c.ws.send(encodeBinaryFrame({ ...header, data: { ...header.data, byte_length: 5 } }, jpeg));
  assert.match((await c.next('error')).data.message, /header says/);
  c.send('instruction.text', { instruction_id: mid(), text: 'look' }, session);
  await c.next('instruction.completed');
  assert.equal(seen.meta.width, 1280); assert.equal(seen.image.length, jpeg.length);
  c.ws.close();
});

test('no planner configured: instruction fails honestly', async () => {
  const b = await brain(); const c = await authed(b); const { session } = await activeSession(c);
  c.send('instruction.text', { instruction_id: mid(), text: 'hi' }, session);
  assert.equal((await c.next('instruction.failed')).data.code, 'planner_not_configured');
  c.ws.close();
});

test('streaming: status, text deltas, action proposal, result, completion', async () => {
  let result;
  const b = await brain({ planner: async (ctx) => {
    ctx.status('planning'); ctx.text('Opening '); ctx.text('the menu');
    result = await ctx.propose('click', { x: 10, y: 20, target_label: 'View' });
    return { summary: 'clicked View' };
  } });
  const c = await authed(b); const { session } = await activeSession(c);
  const iid = mid(); c.send('instruction.text', { instruction_id: iid, text: 'open view' }, session);
  assert.equal((await c.next('instruction.accepted')).data.instruction_id, iid);
  assert.equal((await c.next('ai.status')).data.phase, 'planning');
  assert.equal((await c.next('ai.text.delta')).data.delta, 'Opening ');
  const p = await c.next('action.propose');
  assert.equal(p.data.risk.level, 'low'); assert.ok(p.data.expires_at > p.data.created_at);
  assert.equal(validateEnvelope(p, 'b2c'), null);
  c.send('action.result', { action_id: p.data.action_id, status: 'executed' }, session);
  assert.equal((await c.next('instruction.completed')).data.summary, 'clicked View');
  assert.equal(result.status, 'executed');
  c.ws.close();
});

test('duplicate action result for the same action id is rejected', async () => {
  const b = await brain({ planner: async (ctx) => { await ctx.propose('scroll', { x: 0, y: 0, dx: 0, dy: 100 }); await new Promise((r) => setTimeout(r, 300)); return { summary: 'x' }; } });
  const c = await authed(b); const { session } = await activeSession(c);
  c.send('instruction.text', { instruction_id: mid(), text: 'scroll' }, session);
  const p = await c.next('action.propose');
  c.send('action.result', { action_id: p.data.action_id, status: 'executed' }, session);
  c.send('action.result', { action_id: p.data.action_id, status: 'executed' }, session);
  assert.equal((await c.next('error')).data.code, 'duplicate_action_result');
  c.ws.close();
});

test('expired action proposal cannot be reported as executed', async () => {
  const b = await brain({ planner: async (ctx) => { await ctx.propose('click', { x: 1, y: 1 }, { ttlMs: 50 }).catch(() => {}); return { summary: 'x' }; } });
  const c = await authed(b); const { session } = await activeSession(c);
  c.send('instruction.text', { instruction_id: mid(), text: 'click' }, session);
  const p = await c.next('action.propose');
  await new Promise((r) => setTimeout(r, 120));
  c.send('action.result', { action_id: p.data.action_id, status: 'executed' }, session);
  assert.equal((await c.next('error')).data.code, 'action_expired');
  c.ws.close();
});

test('session isolation: another connection cannot drive or attach without the token', async () => {
  const b = await brain(); const a = await authed(b); const { session } = await activeSession(a);
  const o = await authed(b); await o.next('welcome');
  o.send('session.pause', { reason: 'user' }, session);
  assert.equal((await o.next('error')).data.code, 'unknown_session');
  o.send('session.attach', { session_token: randomBytes(32).toString('hex') }, session);
  assert.equal((await o.next('error')).data.code, 'unknown_session');
  a.ws.close(); o.ws.close();
});

test('heartbeat: silent client is closed with 4410; responsive client stays', async () => {
  const b = await brain({ heartbeatMs: 100 });
  const silent = await authed(b); await silent.next('welcome');
  const alive = await authed(b); await alive.next('welcome');
  alive.ws.on('message', (d) => { const m = JSON.parse(d.toString()); if (m.type === 'heartbeat.ping') alive.send('heartbeat.pong', { ref: m.id }); });
  assert.equal((await silent.closed).code, CLOSE.HEARTBEAT_TIMEOUT);
  assert.equal(alive.ws.readyState, WebSocket.OPEN);
  alive.ws.close();
});

test('client disconnect during an active instruction aborts it; reconnect reattaches as paused, never auto-resumes', async () => {
  let aborted = false;
  const b = await brain({ planner: (ctx) => new Promise((_, rej) => ctx.signal.addEventListener('abort', () => { aborted = true; rej(ctx.signal.reason); })) });
  const c = await authed(b); const created = await activeSession(c);
  c.send('instruction.text', { instruction_id: mid(), text: 'long task' }, created.session);
  await c.next('instruction.accepted');
  c.ws.close(); await c.closed;
  await new Promise((r) => setTimeout(r, 50));
  assert.equal(aborted, true);
  const r = await authed(b); await r.next('welcome');
  r.send('session.attach', { session_token: created.data.session_token }, created.session);
  const st = await r.next('session.state');
  assert.equal(st.data.state, 'paused');
  r.send('session.resume', {}, created.session);
  assert.equal((await r.next('session.state')).data.state, 'active');
  r.ws.close();
});

test('session expires if the client does not reconnect within the grace period', async () => {
  const b = await brain({ reconnectGraceMs: 80 }); const c = await authed(b); const created = await activeSession(c);
  c.ws.close(); await c.closed; await new Promise((r) => setTimeout(r, 200));
  const r = await authed(b); await r.next('welcome');
  r.send('session.attach', { session_token: created.data.session_token }, created.session);
  assert.equal((await r.next('error')).data.code, 'unknown_session');
  r.ws.close();
});

test('emergency stop takes priority: pending action cancelled, no proposals after stop, planner aborted', async () => {
  let aborted = false;
  const b = await brain({ planner: async (ctx) => {
    ctx.signal.addEventListener('abort', () => { aborted = true; });
    for (let i = 0; i < 100; i++) await ctx.propose('scroll', { x: 0, y: 0, dx: 0, dy: 10 });
    return { summary: 'x' };
  } });
  const c = await authed(b); const { session } = await activeSession(c);
  c.send('instruction.text', { instruction_id: mid(), text: 'scroll forever' }, session);
  const p = await c.next('action.propose');
  c.send('safety.emergency_stop', { reason: 'esc esc' }, session);
  const cancelled = await c.next('action.cancelled');
  assert.deepEqual(cancelled.data.action_ids, [p.data.action_id]);
  assert.equal((await c.next('session.state')).data.state, 'stopped');
  await new Promise((r) => setTimeout(r, 100));
  assert.equal(c.inbox.filter((m) => m.type === 'action.propose').length, 0);
  assert.equal(aborted, true);
  c.send('instruction.text', { instruction_id: mid(), text: 'again' }, session);
  assert.equal((await c.next('error')).data.code, 'session_closed');
  c.ws.close();
});

test('pause and user takeover cancel pending proposals and hold the planner until resume', async () => {
  const b = await brain({ planner: async (ctx) => {
    await ctx.propose('click', { x: 1, y: 1 }).catch(() => {});
    await ctx.propose('click', { x: 2, y: 2 });
    return { summary: 'resumed and finished' };
  } });
  const c = await authed(b); const { session } = await activeSession(c);
  c.send('instruction.text', { instruction_id: mid(), text: 'two clicks' }, session);
  await c.next('action.propose');
  c.send('user.takeover', {}, session);
  assert.equal((await c.next('action.cancelled')).data.reason, 'user took over');
  assert.equal((await c.next('session.state')).data.reason, 'user_takeover');
  await new Promise((r) => setTimeout(r, 100));
  assert.equal(c.inbox.filter((m) => m.type === 'action.propose').length, 0, 'no proposals while paused');
  c.send('session.resume', {}, session);
  const p2 = await c.next('action.propose');
  assert.equal(p2.data.params.x, 2);
  c.send('action.result', { action_id: p2.data.action_id, status: 'executed' }, session);
  assert.equal((await c.next('instruction.completed')).data.summary, 'resumed and finished');
  c.ws.close();
});

test('confirmation workflow: high-risk action requires confirmation; rejection reaches the planner as denied', async () => {
  let outcome;
  const b = await brain({ planner: async (ctx) => { outcome = await ctx.propose('click', { x: 5, y: 5, target_label: 'Send' }); return { summary: outcome.status }; } });
  const c = await authed(b); const { session } = await activeSession(c);
  c.send('instruction.text', { instruction_id: mid(), text: 'send it' }, session);
  const p = await c.next('action.propose');
  assert.equal(p.data.risk.level, 'high'); assert.equal(p.data.risk.requires_confirmation, true);
  c.send('action.confirmation', { action_id: p.data.action_id, decision: 'required' }, session);
  assert.equal((await c.next('ai.status')).data.phase, 'waiting_for_user');
  c.send('action.confirmation', { action_id: p.data.action_id, decision: 'rejected' }, session);
  c.send('action.result', { action_id: p.data.action_id, status: 'denied', detail: 'user rejected' }, session);
  assert.equal((await c.next('instruction.completed')).data.summary, 'denied');
  assert.equal(outcome.confirmation, 'rejected');
  c.ws.close();
});

test('graceful shutdown notifies clients and closes with 1001', async () => {
  const b = createBrainServer({ secret: SECRET }); await b.ready;
  const c = await authed(b); await activeSession(c);
  await b.close('maintenance');
  assert.equal((await c.next('brain.shutdown')).data.reason, 'maintenance');
  assert.equal((await c.closed).code, CLOSE.GOING_AWAY);
});

test('risk rules: a model can raise but never lower risk', () => {
  const rule = classifyRisk('key_press', { keys: ['cmd', 'backspace'] });
  assert.equal(rule.level, 'high');
  assert.equal(mergeRisk(rule, { level: 'low', reasons: ['model says fine'] }).requires_confirmation, true);
  assert.equal(mergeRisk(classifyRisk('click', { x: 1, y: 1 }), { level: 'high', reasons: ['looks like pay'] }).level, 'high');
  assert.equal(classifyRisk('type_text', { text: 'hi\n' }).requires_confirmation, true);
  assert.equal(classifyRisk('explain', { text: 'x' }).level, 'low');
});

test('server refuses non-loopback binding and weak secrets', () => {
  assert.throws(() => createBrainServer({ secret: SECRET, host: '0.0.0.0' }), /loopback/);
  assert.throws(() => createBrainServer({ secret: 'abc' }), /secret/);
});

test('secret file is created 0600 and refused when group/world readable', () => {
  const d = mkdtempSync(join(tmpdir(), 'zsm-secret-')); const f = join(d, 'brain.secret');
  const s1 = loadOrCreateSecret(f); assert.match(s1, /^[0-9a-f]{64}$/);
  assert.equal(statSync(f).mode & 0o777, 0o600);
  assert.equal(loadOrCreateSecret(f), s1, 'never overwritten');
  chmodSync(f, 0o644); assert.throws(() => loadOrCreateSecret(f), /0600/);
  rmSync(d, { recursive: true, force: true });
});

test('halt clears latestFrame/latestElements, outbound multi-byte text is UTF-8 truncated, and invalid propose reports invalid_action', async () => {
  let caughtCode;
  const b = await brain({
    planner: async (ctx) => {
      try {
        await ctx.propose('key_press', { keys: ['BADKEY'] });
      } catch (e) {
        caughtCode = e.code;
      }
      return { summary: '漢'.repeat(900) };
    },
  });
  const c = await authed(b);
  const { session } = await activeSession(c);
  const jpeg = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff]), Buffer.alloc(64)]);
  const header = { v: 1, type: 'frame', id: mid(), ts: Date.now(), session, data: { frame_id: mid(), seq: 1, captured_at: Date.now(), width: 1280, height: 800, format: 'jpeg', byte_length: jpeg.length } };
  c.ws.send(encodeBinaryFrame(header, jpeg));
  c.send('context.elements', { frame_id: header.data.frame_id, app_name: 'Safari', elements: [{ id: 1, role: 'AXButton', label: 'Search', x: 10, y: 10, w: 50, h: 20 }] }, session);
  await new Promise((r) => setTimeout(r, 30));

  const id = mid();
  c.send('instruction.text', { instruction_id: id, text: 'run' }, session);
  const completed = await c.next('instruction.completed');
  assert.equal(caughtCode, 'invalid_action');
  assert.ok(Buffer.byteLength(completed.data.summary, 'utf8') <= 2000);

  // Stopping clears retained frame & AX elements immediately
  c.send('session.stop', {}, session);
  await c.next('session.state');
  const sess = b._debug.sessions.get(session);
  assert.equal(sess.latestFrame, null);
  assert.equal(sess.latestElements, null);
  c.ws.close();
});

test('a replacement instruction withdraws a pending proposal before the new request starts', async () => {
  const b = await brain({planner:async ctx=>{
    if (ctx.instruction.text==='first') await ctx.propose('click',{x:1,y:2,target_label:'Send'});
    return {summary:ctx.instruction.text};
  }});
  const c = await authed(b); const {session}=await activeSession(c);
  c.send('instruction.text',{instruction_id:mid(),text:'first'},session);
  const old = await c.next('action.propose');
  c.send('instruction.text',{instruction_id:mid(),text:'replacement'},session);
  assert.deepEqual((await c.next('action.cancelled')).data.action_ids,[old.data.action_id]);
  assert.equal((await c.next('instruction.completed')).data.summary,'replacement');
  c.ws.close();
});
