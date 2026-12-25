// Local brain: authenticated, versioned WebSocket server for the Swift client.
// The brain only PROPOSES actions. The Swift client validates, confirms and executes (or refuses).
import { WebSocketServer } from 'ws';
import { randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import {
  PROTOCOL_VERSION, SUPPORTED_VERSIONS, PATH, LIMITS, CLOSE, validateEnvelope, authMac,
  classifyRisk, mergeRisk, parseBinaryFrame, ACTION_TYPES, truncateUtf8,
} from './protocol.js';

const newId = () => randomUUID().replace(/-/g, '');
const hex = (n) => randomBytes(n).toString('hex');

export class ProtocolError extends Error { constructor(code, message) { super(message); this.code = code; } }

// Default planner until a real provider is wired in: fails honestly instead of faking AI.
export async function notConfiguredPlanner() { throw new ProtocolError('planner_not_configured', 'No AI planner is configured for the brain yet'); }

export function createBrainServer({
  secret,                       // per-installation secret (hex, >= 32 bytes); required
  host = '127.0.0.1', port = 0,
  heartbeatMs = 10_000, heartbeatTimeoutFactor = 2.5,
  authTimeoutMs = 5_000, sessionTtlMs = 30 * 60_000, reconnectGraceMs = 30_000,
  defaultActionTtlMs = 15_000, confirmActionTtlMs = 45_000,
  planner = notConfiguredPlanner,
  limits = LIMITS,
  log = () => {},
  now = () => Date.now(),
} = {}) {
  if (typeof secret !== 'string' || !/^[0-9a-f]{64,}$/.test(secret)) throw new Error('brain secret must be at least 32 bytes of hex');
  if (!['127.0.0.1', '::1', 'localhost'].includes(host)) throw new Error('brain must bind to loopback only');

  const conns = new Map();     // connId -> conn
  const sessions = new Map();  // sessionId -> session
  let closing = false;

  const wss = new WebSocketServer({
    host, port, path: PATH,
    maxPayload: limits.maxFrameBytes + limits.maxFrameHeaderBytes + 4,
    perMessageDeflate: false,
    // Browsers always send Origin; a native client does not. Rejecting it blocks web pages
    // from reaching the loopback brain (DNS-rebinding / cross-site WebSocket attacks).
    verifyClient: ({ req }, cb) => (req.headers.origin ? cb(false, 403, 'Origin not allowed') : cb(true)),
  });

  const ready = new Promise((resolve, reject) => { wss.once('listening', resolve); wss.once('error', reject); });

  // ---- outbound ----
  function sendChecked(conn, type, data, session) {
    if (!conn || conn.ws.readyState !== 1) return { ok: false, reason: 'disconnected' };
    const msg = { v: PROTOCOL_VERSION, type, id: newId(), ts: now(), ...(session ? { session } : {}), data };
    const err = validateEnvelope(msg, 'b2c');
    if (err) { log('bug_invalid_outbound', { type, err }); return { ok: false, reason: 'invalid_outbound', err }; } // never send malformed frames
    conn.ws.send(JSON.stringify(msg));
    return { ok: true };
  }
  const send = (conn, type, data, session) => sendChecked(conn, type, data, session).ok;
  const sendErr = (conn, code, message, ref) => send(conn, 'error', { code: truncateUtf8(code, 64), message: truncateUtf8(message, 500), ...(ref ? { ref: truncateUtf8(ref, 64) } : {}) });
  const toOwner = (s, type, data) => send(conns.get(s.owner), type, data, s.id);

  // Streaming planners follow frames and state as they happen. A failing observer must never block Stop.
  function notify(s, what, value) { for (const o of [...s.observers]) { try { o[what]?.(value); } catch (e) { log('observer_error', { error: e.message }); } } }

  // ---- sessions ----
  function setState(s, state, reason) {
    s.state = state;
    if (state !== 'active' || !s.recent) s.recent = {};
    notify(s, 'onState', state);
    toOwner(s, 'session.state', { state, ...(reason ? { reason: truncateUtf8(reason, 200) } : {}), expires_at: s.expiresAt });
    if (state === 'active') { for (const w of s.waiters.splice(0)) w(); }
    log('session_state', { session: s.id, state, reason });
  }

  function cancelActions(s, reason) {
    const ids = [];
    for (const [aid, a] of s.actions) {
      if (a.status !== 'pending') continue;
      a.status = 'cancelled'; clearTimeout(a.timer); a.reject(new ProtocolError('action_cancelled', reason)); ids.push(aid);
    }
    if (ids.length) toOwner(s, 'action.cancelled', { action_ids: ids, reason: truncateUtf8(reason, 200) });
  }

  function abortInstruction(s, reason) {
    if (!s.instruction) return;
    const ins = s.instruction; s.instruction = null;
    ins.controller.abort(new ProtocolError('instruction_cancelled', reason));
    toOwner(s, 'instruction.cancelled', { instruction_id: ins.id, reason: truncateUtf8(reason, 200) });
  }

  // Highest priority path. Synchronous: no await between receipt and effect.
  function halt(s, state, reason) {
    cancelActions(s, reason);
    abortInstruction(s, reason);
    s.latestFrame = null;
    s.latestElements = null;
    for (const w of s.waiters.splice(0)) w();
    setState(s, state, reason);
  }

  function getOwnedSession(conn, msg) {
    const s = sessions.get(msg.session);
    if (!s || s.owner !== conn.id) throw new ProtocolError('unknown_session', 'Session does not exist or is not owned by this connection');
    if (s.state === 'stopped' || s.state === 'expired') {
      if (!['session.status', 'action.result', 'action.confirmation'].includes(msg.type)) throw new ProtocolError('session_closed', `Session is ${s.state}`);
    }
    s.lastActivity = now();
    return s;
  }

  function expireIfIdle(s) {
    if (s.state === 'expired') return;
    if (now() - s.lastActivity > sessionTtlMs) halt(s, 'expired', 'session idle timeout');
  }

  // ---- planner bridge ----
  function startInstruction(s, instructionId, text, source) {
    if (s.state !== 'active') throw new ProtocolError('session_not_active', `Session is ${s.state}; start or resume it first`);
    if (s.instruction) {
      cancelActions(s, 'superseded by a new instruction');
      abortInstruction(s, 'superseded by a new instruction');
    }
    const controller = new AbortController();
    const ins = { id: instructionId, controller };
    s.instruction = ins;
    toOwner(s, 'instruction.accepted', { instruction_id: instructionId });
    const live = () => s.instruction === ins && !controller.signal.aborted;

    const waitActive = () => (s.state === 'active' ? Promise.resolve() : new Promise((r) => s.waiters.push(r))).then(() => {
      if (!live()) throw new ProtocolError('instruction_cancelled', 'instruction is no longer running');
    });

    const ctx = {
      recent: s.recent, session: { id: s.id }, instruction: { id: instructionId, text, source }, signal: controller.signal,
      /** Every frame and state change as it happens. Returns the function that ends it. */
      observe: (o) => { s.observers.add(o); return () => s.observers.delete(o); },
      /** Resolves once the session is active; rejects if this instruction ended meanwhile. */
      whenActive: () => waitActive(),
      latestFrame: () => s.latestFrame,
      latestElements: () => s.latestElements,
      sessionConfig: () => s.config,
      status: (phase) => { if (live()) toOwner(s, 'ai.status', { instruction_id: instructionId, phase }); },
      text: (delta) => { if (live()) toOwner(s, 'ai.text.delta', { instruction_id: instructionId, delta: truncateUtf8(delta, 4000) }); },
      usage: ({ prompt_tokens = 0, completion_tokens = 0, total_tokens = 0, instant = false } = {}) => {
        if (live()) toOwner(s, 'ai.usage', {
          instruction_id: instructionId,
          prompt_tokens: Math.max(0, Math.round(prompt_tokens)),
          completion_tokens: Math.max(0, Math.round(completion_tokens)),
          total_tokens: Math.max(0, Math.round(total_tokens || (prompt_tokens + completion_tokens))),
          ...(instant ? { instant: true } : {}),
        });
      },
      async propose(type, params, { frameId, ttlMs, modelRisk, signal } = {}) {
        await waitActive();
        if (signal?.aborted) throw new ProtocolError('action_withdrawn', 'withdrawn by the planner');
        if (!ACTION_TYPES.includes(type)) throw new ProtocolError('invalid_action', `unknown action type ${type}`);
        const risk = mergeRisk(classifyRisk(type, params), modelRisk);
        const actionId = newId(); const created = now();
        const ttl = ttlMs ?? (risk.requires_confirmation ? confirmActionTtlMs : defaultActionTtlMs);
        const data = { action_id: actionId, instruction_id: instructionId, type, params, ...(frameId ? { frame_id: frameId } : {}), risk, created_at: created, expires_at: created + ttl };
        const invalidErr = validateEnvelope({ v: PROTOCOL_VERSION, type: 'action.propose', id: newId(), ts: created, session: s.id, data }, 'b2c');
        if (invalidErr) throw new ProtocolError('invalid_action', invalidErr);
        const p = new Promise((resolve, reject) => {
          const a = { status: 'pending', expiresAt: created + ttl, resolve, reject, confirmation: null };
          a.timer = setTimeout(() => { if (a.status === 'pending') { a.status = 'expired'; toOwner(s, 'action.cancelled', { action_ids: [actionId], reason: 'expired' }); reject(new ProtocolError('action_expired', 'no result before expiry')); } }, ttl + 1000);
          s.actions.set(actionId, a);
          signal?.addEventListener('abort', () => {
            if (a.status !== 'pending') return;
            a.status = 'cancelled'; clearTimeout(a.timer);
            toOwner(s, 'action.cancelled', { action_ids: [actionId], reason: 'withdrawn' });
            reject(new ProtocolError('action_withdrawn', 'withdrawn by the planner'));
          }, { once: true });
        });
        const sent = sendChecked(conns.get(s.owner), 'action.propose', data, s.id);
        if (!sent.ok) {
          const a = s.actions.get(actionId); a.status = 'cancelled'; clearTimeout(a.timer);
          if (sent.reason === 'invalid_outbound') a.reject(new ProtocolError('invalid_action', sent.err));
          else a.reject(new ProtocolError('client_unavailable', 'no client'));
        }
        return p;
      },
    };

    Promise.resolve().then(() => planner(ctx)).then(
      (res) => { if (live()) { s.instruction = null; toOwner(s, 'instruction.completed', { instruction_id: instructionId, summary: truncateUtf8(res?.summary ?? 'Done', 2000) }); } },
      (err) => {
        if (!live()) return; // already reported as cancelled
        s.instruction = null;
        toOwner(s, 'instruction.failed', { instruction_id: instructionId, code: truncateUtf8(err?.code || 'planner_error', 64), message: truncateUtf8(err?.message || err, 500) });
        log('instruction_failed', { session: s.id, code: err?.code });
      },
    );
  }

  // ---- inbound handlers (authenticated) ----
  const handlers = {
    'heartbeat.ping': (conn, msg) => send(conn, 'heartbeat.pong', { ref: msg.id }),
    'heartbeat.pong': () => {},
    'session.create': (conn) => {
      const s = { id: newId(), token: hex(32), owner: conn.id, state: 'idle', createdAt: now(), lastActivity: now(), expiresAt: now() + sessionTtlMs, actions: new Map(), waiters: [], observers: new Set(), instruction: null, latestFrame: null, latestElements: null, config: { custom_instructions: '', model_speed: 'default', instant_commands: true }, graceTimer: null };
      sessions.set(s.id, s); conn.sessions.add(s.id);
      send(conn, 'session.created', { session_token: s.token, expires_at: s.expiresAt }, s.id);
      log('session_created', { session: s.id, conn: conn.id });
    },
    'session.attach': (conn, msg) => {
      const s = sessions.get(msg.session);
      const ok = s && s.token.length === msg.data.session_token.length && timingSafeEqual(Buffer.from(s.token), Buffer.from(msg.data.session_token));
      if (!ok) throw new ProtocolError('unknown_session', 'Session does not exist or token is wrong');
      if (s.state === 'stopped' || s.state === 'expired') throw new ProtocolError('session_closed', `Session is ${s.state}`);
      clearTimeout(s.graceTimer); s.graceTimer = null;
      const prev = conns.get(s.owner); if (prev) prev.sessions.delete(s.id);
      if (prev && prev.id !== conn.id) halt(s, 'paused', 'attached from another connection');
      s.owner = conn.id; conn.sessions.add(s.id); s.lastActivity = now();
      // Never resume execution automatically after a reconnect.
      if (s.state === 'active') halt(s, 'paused', 'reattached'); else setState(s, s.state, 'reattached');
    },
    'session.start': (conn, msg) => { const s = getOwnedSession(conn, msg); if (s.state !== 'idle') throw new ProtocolError('invalid_state', `Cannot start from ${s.state}`); setState(s, 'active'); },
    'session.pause': (conn, msg) => { const s = getOwnedSession(conn, msg); if (s.state === 'active') { cancelActions(s, 'paused'); s.latestFrame = null; s.latestElements = null; setState(s, 'paused', msg.data.reason); } },
    'user.takeover': (conn, msg) => { const s = getOwnedSession(conn, msg); if (s.state === 'active') { cancelActions(s, 'user took over'); s.latestFrame = null; s.latestElements = null; setState(s, 'paused', 'user_takeover'); } },
    'session.resume': (conn, msg) => { const s = getOwnedSession(conn, msg); if (s.state !== 'paused') throw new ProtocolError('invalid_state', `Cannot resume from ${s.state}`); setState(s, 'active', 'resumed'); },
    'session.stop': (conn, msg) => { const s = getOwnedSession(conn, msg); halt(s, 'stopped', 'stopped by user'); },
    'safety.emergency_stop': (conn, msg) => { const s = getOwnedSession(conn, msg); halt(s, 'stopped', truncateUtf8(`emergency stop: ${msg.data.reason}`, 200)); },
    'session.status': (conn, msg) => { const s = getOwnedSession(conn, msg); toOwner(s, 'session.state', { state: s.state, expires_at: s.expiresAt }); },
    'session.config': (conn, msg) => {
      const s = getOwnedSession(conn, msg);
      if (msg.data.custom_instructions !== undefined) s.config.custom_instructions = msg.data.custom_instructions;
      if (msg.data.step_delay_ms !== undefined) s.config.step_delay_ms = msg.data.step_delay_ms;
      if (msg.data.model_speed !== undefined) s.config.model_speed = msg.data.model_speed;
      if (msg.data.instant_commands !== undefined) s.config.instant_commands = msg.data.instant_commands;
    },
    'context.elements': (conn, msg) => {
      const s = getOwnedSession(conn, msg);
      if (s.state !== 'active') return;
      s.latestElements = { frameId: msg.data.frame_id, appName: msg.data.app_name || '', elements: msg.data.elements, receivedAt: now() };
      notify(s, 'onElements', s.latestElements);
    },
    'instruction.text': (conn, msg) => { const s = getOwnedSession(conn, msg); startInstruction(s, msg.data.instruction_id, msg.data.text, 'text'); },
    'instruction.voice': (conn, msg) => { const s = getOwnedSession(conn, msg); if (msg.data.final) startInstruction(s, msg.data.instruction_id, msg.data.transcript, 'voice'); },
    'instruction.cancel': (conn, msg) => {
      const s = getOwnedSession(conn, msg);
      if (s.instruction?.id !== msg.data.instruction_id) throw new ProtocolError('unknown_instruction', 'That instruction is not running');
      cancelActions(s, 'instruction cancelled'); abortInstruction(s, 'cancelled by user');
    },
    'action.confirmation': (conn, msg) => {
      const s = getOwnedSession(conn, msg); const a = s.actions.get(msg.data.action_id);
      if (!a) throw new ProtocolError('unknown_action', 'Unknown action');
      a.confirmation = msg.data.decision;
      if (msg.data.decision === 'required' && s.instruction) toOwner(s, 'ai.status', { instruction_id: s.instruction.id, phase: 'waiting_for_user' });
    },
    'action.result': (conn, msg) => {
      const s = getOwnedSession(conn, msg); const a = s.actions.get(msg.data.action_id);
      if (!a) throw new ProtocolError('unknown_action', 'Unknown action');
      if (a.status !== 'pending') throw new ProtocolError('duplicate_action_result', `Action already ${a.status}`);
      a.status = msg.data.status; clearTimeout(a.timer);
      if (msg.data.status === 'executed' && now() > a.expiresAt) {
        a.status = 'expired_violation'; log('security_expired_execution', { session: s.id, action: msg.data.action_id });
        a.reject(new ProtocolError('action_expired', 'client executed an expired action'));
        throw new ProtocolError('action_expired', 'Action was executed after it expired');
      }
      a.resolve({ status: msg.data.status, detail: msg.data.detail, confirmation: a.confirmation });
    },
  };

  function onBinary(conn, buf) {
    const r = parseBinaryFrame(buf);
    if (r.error) return invalid(conn, r.error);
    const s = sessions.get(r.header.session);
    if (!s || s.owner !== conn.id) return sendErr(conn, 'unknown_session', 'Frame for a session this connection does not own', r.header.id);
    if (s.state !== 'active') return;
    // Privacy: only the newest frame is kept, in memory. Never written to disk or logged.
    s.latestFrame = { meta: r.header.data, image: r.image, receivedAt: now() };
    s.lastActivity = now();
    if (s.state === 'active') notify(s, 'onFrame', s.latestFrame);
  }

  function invalid(conn, why, ref) {
    conn.invalid++;
    if (!conn.authed) { sendErr(conn, 'auth_required', why); return conn.ws.close(CLOSE.AUTH_FAILED, 'invalid handshake'); }
    sendErr(conn, 'invalid_message', why, ref);
    if (conn.invalid > limits.maxInvalidMessages) conn.ws.close(CLOSE.TOO_MANY_INVALID, 'too many invalid messages');
  }

  function onText(conn, raw) {
    if (Buffer.byteLength(raw) > limits.maxTextBytes) { sendErr(conn, 'message_too_large', `text frames are limited to ${limits.maxTextBytes} bytes`); return conn.ws.close(CLOSE.TOO_BIG, 'message too large'); }
    let msg; try { msg = JSON.parse(raw); } catch { return invalid(conn, 'not valid JSON'); }
    const err = validateEnvelope(msg, 'c2b');
    if (err) {
      if (!conn.authed) { sendErr(conn, 'auth_required', err); return conn.ws.close(CLOSE.AUTH_FAILED, 'invalid handshake'); }
      return invalid(conn, err, typeof msg?.id === 'string' ? msg.id : undefined);
    }
    if (Math.abs(now() - msg.ts) > limits.maxClockSkewMs) return invalid(conn, 'timestamp outside allowed window', msg.id);
    if (conn.seen.has(msg.id)) return sendErr(conn, 'duplicate_message', 'Message id already received', msg.id);
    conn.seen.add(msg.id); if (conn.seen.size > 10_000) conn.seen.delete(conn.seen.values().next().value);
    conn.lastSeen = now();

    if (!conn.authed) {
      if (msg.type !== 'auth') { sendErr(conn, 'auth_required', 'First message must be auth'); return conn.ws.close(CLOSE.AUTH_FAILED, 'auth required'); }
      const version = msg.data.versions.filter((v) => SUPPORTED_VERSIONS.includes(v)).sort((a, b) => b - a)[0];
      if (!version) { sendErr(conn, 'unsupported_version', `Supported versions: ${SUPPORTED_VERSIONS.join(',')}`); return conn.ws.close(CLOSE.UNSUPPORTED_VERSION, 'unsupported protocol version'); }
      const expected = Buffer.from(authMac(secret, conn.serverNonce, msg.data.client_nonce), 'hex');
      const given = Buffer.from(msg.data.mac, 'hex');
      if (given.length !== expected.length || !timingSafeEqual(given, expected)) {
        log('auth_failed', { conn: conn.id });
        sendErr(conn, 'auth_failed', 'Authentication failed'); return conn.ws.close(CLOSE.AUTH_FAILED, 'auth failed');
      }
      conn.authed = true; clearTimeout(conn.authTimer);
      send(conn, 'welcome', { version, connection_id: conn.id, heartbeat_ms: heartbeatMs, limits: { max_text_bytes: limits.maxTextBytes, max_frame_bytes: limits.maxFrameBytes } });
      log('auth_ok', { conn: conn.id, client: msg.data.client.name });
      return;
    }
    if (msg.type === 'auth') return invalid(conn, 'already authenticated', msg.id);
    try { handlers[msg.type](conn, msg); }
    catch (e) { if (e instanceof ProtocolError) sendErr(conn, e.code, e.message, msg.id); else { log('handler_error', { type: msg.type, error: e.message }); sendErr(conn, 'internal_error', 'Internal error', msg.id); } }
  }

  wss.on('connection', (ws) => {
    if (closing) return ws.close(CLOSE.GOING_AWAY, 'shutting down');
    const conn = { id: newId(), ws, authed: false, serverNonce: hex(32), seen: new Set(), invalid: 0, lastSeen: now(), sessions: new Set() };
    conns.set(conn.id, conn);
    conn.authTimer = setTimeout(() => { if (!conn.authed) { sendErr(conn, 'auth_timeout', 'Authentication timed out'); ws.close(CLOSE.AUTH_TIMEOUT, 'auth timeout'); } }, authTimeoutMs);
    ws.on('message', (data, isBinary) => {
      if (isBinary) { if (!conn.authed) return ws.close(CLOSE.AUTH_FAILED, 'auth required'); conn.lastSeen = now(); return onBinary(conn, Buffer.isBuffer(data) ? data : Buffer.concat(data)); }
      onText(conn, data.toString('utf8'));
    });
    ws.on('close', () => onClose(conn));
    ws.on('error', (e) => log('ws_error', { conn: conn.id, error: e.message }));
    send(conn, 'hello', { versions: SUPPORTED_VERSIONS, server_nonce: conn.serverNonce, brain: { name: 'zeus-skydrive-brain', version: '0.1.0' } });
  });

  // Client gone: never keep acting. Pause owned sessions; expire them after the grace period.
  function onClose(conn) {
    clearTimeout(conn.authTimer); conns.delete(conn.id);
    for (const sid of conn.sessions) {
      const s = sessions.get(sid); if (!s || s.owner !== conn.id) continue;
      s.owner = null;
      if (s.state === 'active' || s.state === 'paused' || s.state === 'idle') {
        cancelActions(s, 'client disconnected'); abortInstruction(s, 'client disconnected');
        s.latestFrame = null; s.latestElements = null;
        if (s.state === 'active') { s.state = 'paused'; s.recent = {}; notify(s, 'onState', 'paused'); }
        s.graceTimer = setTimeout(() => { halt(s, 'expired', 'client did not reconnect'); sessions.delete(s.id); }, reconnectGraceMs);
      } else {
        s.latestFrame = null; s.latestElements = null;
        sessions.delete(s.id);
      }
    }
    log('conn_closed', { conn: conn.id });
  }

  const tick = setInterval(() => {
    const t = now();
    for (const conn of conns.values()) {
      if (!conn.authed) continue;
      if (t - conn.lastSeen > heartbeatMs * heartbeatTimeoutFactor) { log('heartbeat_timeout', { conn: conn.id }); conn.ws.close(CLOSE.HEARTBEAT_TIMEOUT, 'heartbeat timeout'); setTimeout(() => conn.ws.terminate(), 1000).unref(); continue; }
      send(conn, 'heartbeat.ping', {});
    }
    for (const s of sessions.values()) expireIfIdle(s);
  }, heartbeatMs);
  tick.unref();

  async function close(reason = 'brain shutting down') {
    if (closing) return; closing = true; clearInterval(tick);
    for (const s of sessions.values()) { clearTimeout(s.graceTimer); if (s.state !== 'stopped' && s.state !== 'expired') halt(s, 'stopped', reason); }
    for (const conn of conns.values()) { send(conn, 'brain.shutdown', { reason }); conn.ws.close(CLOSE.GOING_AWAY, 'shutdown'); }
    await new Promise((r) => wss.close(() => r()));
  }

  return {
    ready, close,
    get port() { return wss.address()?.port; },
    url: () => `ws://${host === '::1' ? '[::1]' : '127.0.0.1'}:${wss.address().port}${PATH}`,
    _debug: { sessions, conns },
  };
}
