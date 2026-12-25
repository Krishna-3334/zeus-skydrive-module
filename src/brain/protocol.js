// Swift <-> Node brain protocol, version 1. Single source of truth for the Node side.
// Spec: docs/swift_node_protocol.md. Every inbound message is validated here, strictly
// (unknown types and unknown fields are rejected).
import { createHmac } from 'node:crypto';

export const PROTOCOL_VERSION = 1;
export const SUPPORTED_VERSIONS = [1];
export const PATH = '/v1/brain';
export const AUTH_LABEL = 'skydrive-brain-auth-v1';

/** Truncate `str` so its UTF-8 byte length is <= `maxBytes`, never splitting a code point or surrogate pair. */
export function truncateUtf8(str, maxBytes) {
  const s = String(str ?? '');
  if (Buffer.byteLength(s, 'utf8') <= maxBytes) return s;
  let out = '';
  let bytes = 0;
  for (const ch of s) {
    const b = Buffer.byteLength(ch, 'utf8');
    if (bytes + b > maxBytes) break;
    out += ch;
    bytes += b;
  }
  return out;
}

export const LIMITS = {
  maxTextBytes: 64 * 1024,          // any JSON text frame
  maxFrameBytes: 8 * 1024 * 1024,   // any binary screenshot frame (header + image)
  maxFrameHeaderBytes: 4096,
  maxClockSkewMs: 60_000,           // envelope ts must be within this of brain time
  maxInvalidMessages: 20,           // then the connection is closed
};

// WebSocket close codes (4000-4999 are application-defined).
export const CLOSE = {
  NORMAL: 1000, GOING_AWAY: 1001, POLICY: 1008, TOO_BIG: 1009,
  AUTH_FAILED: 4401, AUTH_TIMEOUT: 4408, UNSUPPORTED_VERSION: 4406, HEARTBEAT_TIMEOUT: 4410, TOO_MANY_INVALID: 4429,
};

export const ACTION_TYPES = [
  'click', 'double_click', 'right_click', 'drag', 'scroll', 'type_text', 'key_press', 'move_pointer',
  'open_app', 'close_app', 'open_url', 'wait', 'request_screenshot', 'explain', 'highlight', 'draw_circle', 'draw_arrow', 'clear_annotations',
];
// Observation-only actions never post input events.
export const OBSERVE_ONLY = new Set([
  'wait', 'request_screenshot', 'explain', 'highlight', 'draw_circle', 'draw_arrow', 'clear_annotations',
]);
export const RISK_LEVELS = ['low', 'medium', 'high'];
export const SESSION_STATES = ['idle', 'active', 'paused', 'stopped', 'expired'];

// ---- field specs ----
const str = (max, extra = {}) => ({ t: 'string', max, ...extra });
const id = { t: 'string', max: 64, pattern: /^[A-Za-z0-9_-]{8,64}$/ };
const int = (min, max) => ({ t: 'int', min, max });
const num = (min, max) => ({ t: 'number', min, max });
const opt = (spec) => ({ ...spec, optional: true });
const obj = (fields) => ({ t: 'object', fields });
const arr = (of, max) => ({ t: 'array', of, max });
const enm = (values) => ({ t: 'enum', values });
const COORD = num(-100000, 100000);
const RECT = obj({ x: COORD, y: COORD, w: num(0, 100000), h: num(0, 100000) });
const AX_ELEMENT = obj({
  id: int(1, 500),
  role: str(64),
  label: str(160),
  x: COORD,
  y: COORD,
  w: num(0, 100000),
  h: num(0, 100000),
});

export const ACTION_PARAMS = {
  click: obj({ x: COORD, y: COORD, button: opt(enm(['left', 'right', 'middle'])), target_label: opt(str(200)) }),
  double_click: obj({ x: COORD, y: COORD, target_label: opt(str(200)) }),
  right_click: obj({ x: COORD, y: COORD, target_label: opt(str(200)) }),
  drag: obj({ from_x: COORD, from_y: COORD, x: COORD, y: COORD, target_label: opt(str(200)) }),
  scroll: obj({ x: COORD, y: COORD, dx: num(-10000, 10000), dy: num(-10000, 10000) }),
  type_text: obj({ text: str(2000), target_label: opt(str(200)) }),
  key_press: obj({ keys: arr(str(24, { pattern: /^[a-z0-9=+\-[\];',./`\\]+$/ }), 5) }),
  move_pointer: obj({ x: COORD, y: COORD }),
  open_app: obj({ app: str(120, { pattern: /^[A-Za-z0-9 ._+()-]+$/ }) }),
  close_app: obj({ app: str(120, { pattern: /^[A-Za-z0-9 ._+()-]+$/ }) }),
  open_url: obj({ url: str(2000, { pattern: /^https?:\/\/\S+$/i }), app: opt(str(120, { pattern: /^[A-Za-z0-9 ._+()-]+$/ })) }),
  wait: obj({ ms: int(0, 10000) }),
  request_screenshot: obj({}),
  explain: obj({ text: str(2000), x: opt(COORD), y: opt(COORD) }),
  highlight: obj({ x: COORD, y: COORD, w: num(0, 100000), h: num(0, 100000), label: opt(str(200)) }),
  draw_circle: obj({ x: COORD, y: COORD, r: opt(num(4, 2000)), label: opt(str(200)) }),
  draw_arrow: obj({ from_x: COORD, from_y: COORD, x: COORD, y: COORD, label: opt(str(200)) }),
  clear_annotations: obj({}),
};

const RISK = obj({ level: enm(RISK_LEVELS), reasons: arr(str(200), 10), requires_confirmation: { t: 'bool' } });

// dir: c2b = client (Swift) to brain, b2c = brain to client. session: whether envelope.session is required.
export const MESSAGES = {
  // handshake
  hello: { dir: 'b2c', session: false, data: obj({ versions: arr(int(1, 1000), 10), server_nonce: str(64), brain: obj({ name: str(64), version: str(32) }) }) },
  auth: { dir: 'c2b', session: false, data: obj({ versions: arr(int(1, 1000), 10), client: obj({ name: str(64), version: str(32) }), client_nonce: str(64, { pattern: /^[0-9a-f]{32,64}$/ }), mac: str(64, { pattern: /^[0-9a-f]{64}$/ }) }) },
  welcome: { dir: 'b2c', session: false, data: obj({ version: int(1, 1000), connection_id: str(64), heartbeat_ms: int(100, 600000), limits: obj({ max_text_bytes: int(1, 1e9), max_frame_bytes: int(1, 1e9) }) }) },
  // liveness
  'heartbeat.ping': { dir: 'both', session: false, data: obj({}) },
  'heartbeat.pong': { dir: 'both', session: false, data: obj({ ref: opt(str(64)) }) },
  // sessions
  'session.create': { dir: 'c2b', session: false, data: obj({}) },
  'session.created': { dir: 'b2c', session: true, data: obj({ session_token: str(64), expires_at: int(0, 1e14) }) },
  'session.attach': { dir: 'c2b', session: true, data: obj({ session_token: str(64, { pattern: /^[0-9a-f]{64}$/ }) }) },
  'session.start': { dir: 'c2b', session: true, data: obj({}) },
  'session.pause': { dir: 'c2b', session: true, data: obj({ reason: enm(['user', 'user_takeover', 'brain_unavailable', 'other']) }) },
  'session.resume': { dir: 'c2b', session: true, data: obj({}) },
  'session.stop': { dir: 'c2b', session: true, data: obj({}) },
  'session.status': { dir: 'c2b', session: true, data: obj({}) },
  'session.config': { dir: 'c2b', session: true, data: obj({ custom_instructions: opt(str(2000)), model_speed: opt(enm(['default', 'fastest'])), step_delay_ms: opt(int(20, 350)), instant_commands: opt({ t: 'bool' }) }) },
  'session.state': { dir: 'b2c', session: true, data: obj({ state: enm(SESSION_STATES), reason: opt(str(200)), expires_at: opt(int(0, 1e14)) }) },
  // context (read-only accessibility tree + pointer)
  'context.elements': { dir: 'c2b', session: true, data: obj({ frame_id: id, app_name: opt(str(120)), elements: arr(AX_ELEMENT, 60) }) },
  // instructions
  'instruction.text': { dir: 'c2b', session: true, data: obj({ instruction_id: id, text: str(8000) }) },
  'instruction.voice': { dir: 'c2b', session: true, data: obj({ instruction_id: id, transcript: str(8000), final: { t: 'bool' } }) },
  'instruction.cancel': { dir: 'c2b', session: true, data: obj({ instruction_id: id }) },
  'instruction.accepted': { dir: 'b2c', session: true, data: obj({ instruction_id: id }) },
  'instruction.completed': { dir: 'b2c', session: true, data: obj({ instruction_id: id, summary: str(2000) }) },
  'instruction.failed': { dir: 'b2c', session: true, data: obj({ instruction_id: id, code: str(64), message: str(500) }) },
  'instruction.cancelled': { dir: 'b2c', session: true, data: obj({ instruction_id: id, reason: str(200) }) },
  // safety (client authority)
  'user.takeover': { dir: 'c2b', session: true, data: obj({}) },
  'safety.emergency_stop': { dir: 'c2b', session: true, data: obj({ reason: str(200) }) },
  // AI output
  'ai.status': { dir: 'b2c', session: true, data: obj({ instruction_id: id, phase: enm(['observing', 'planning', 'acting', 'verifying', 'waiting_for_user']) }) },
  'ai.text.delta': { dir: 'b2c', session: true, data: obj({ instruction_id: id, delta: str(4000) }) },
  'ai.usage': { dir: 'b2c', session: true, data: obj({ instruction_id: id, prompt_tokens: int(0, 1e9), completion_tokens: int(0, 1e9), total_tokens: int(0, 1e9), instant: opt({ t: 'bool' }) }) },
  // actions
  'action.propose': { dir: 'b2c', session: true, data: obj({ action_id: id, instruction_id: id, type: enm(ACTION_TYPES), params: { t: 'any' }, frame_id: opt(id), risk: RISK, created_at: int(0, 1e14), expires_at: int(0, 1e14) }) },
  'action.cancelled': { dir: 'b2c', session: true, data: obj({ action_ids: arr(id, 1000), reason: str(200) }) },
  'action.confirmation': { dir: 'c2b', session: true, data: obj({ action_id: id, decision: enm(['required', 'accepted', 'rejected', 'expired']) }) },
  'action.result': { dir: 'c2b', session: true, data: obj({ action_id: id, status: enm(['executed', 'denied', 'failed', 'expired', 'skipped']), detail: opt(str(500)) }) },
  // errors and lifecycle
  error: { dir: 'b2c', session: false, data: obj({ code: str(64), message: str(500), ref: opt(str(64)) }) },
  'brain.shutdown': { dir: 'b2c', session: false, data: obj({ reason: str(200) }) },
};

const ENVELOPE_KEYS = new Set(['v', 'type', 'id', 'ts', 'session', 'data']);

function check(spec, value, path) {
  if (value === undefined) return spec.optional ? null : `${path} is required`;
  switch (spec.t) {
    case 'any': return null;
    case 'string':
      if (typeof value !== 'string') return `${path} must be a string`;
      if (Buffer.byteLength(value) > spec.max) return `${path} exceeds ${spec.max} bytes`;
      if (spec.pattern && !spec.pattern.test(value)) return `${path} has an invalid format`;
      return null;
    case 'int': if (!Number.isInteger(value) || value < spec.min || value > spec.max) return `${path} must be an integer in [${spec.min}, ${spec.max}]`; return null;
    case 'number': if (typeof value !== 'number' || !Number.isFinite(value) || value < spec.min || value > spec.max) return `${path} must be a number in [${spec.min}, ${spec.max}]`; return null;
    case 'bool': return typeof value === 'boolean' ? null : `${path} must be a boolean`;
    case 'enum': return spec.values.includes(value) ? null : `${path} must be one of ${spec.values.join('|')}`;
    case 'array':
      if (!Array.isArray(value)) return `${path} must be an array`;
      if (value.length > spec.max) return `${path} has more than ${spec.max} items`;
      for (let i = 0; i < value.length; i++) { const e = check(spec.of, value[i], `${path}[${i}]`); if (e) return e; }
      return null;
    case 'object': {
      if (!value || typeof value !== 'object' || Array.isArray(value)) return `${path} must be an object`;
      for (const k of Object.keys(value)) if (!(k in spec.fields)) return `${path}.${k} is not allowed`;
      for (const [k, s] of Object.entries(spec.fields)) { const e = check(s, value[k], `${path}.${k}`); if (e) return e; }
      return null;
    }
    default: return `${path}: unknown spec`;
  }
}

// Validate a parsed envelope. direction: 'c2b' (what the brain accepts) or 'b2c' (what the brain may send).
export function validateEnvelope(msg, direction = 'c2b') {
  if (!msg || typeof msg !== 'object' || Array.isArray(msg)) return 'message must be a JSON object';
  for (const k of Object.keys(msg)) if (!ENVELOPE_KEYS.has(k)) return `envelope field "${k}" is not allowed`;
  if (msg.v !== PROTOCOL_VERSION) return `unsupported envelope version ${JSON.stringify(msg.v)}`;
  const def = MESSAGES[msg.type];
  if (typeof msg.type !== 'string' || !def) return `unknown message type ${JSON.stringify(msg.type)}`;
  if (def.dir !== 'both' && def.dir !== direction) return `message type ${msg.type} is not allowed in this direction`;
  const e1 = check(id, msg.id, 'id'); if (e1) return e1;
  if (!Number.isInteger(msg.ts) || msg.ts < 0) return 'ts must be an integer (ms since epoch)';
  if (def.session) { const e = check(id, msg.session, 'session'); if (e) return e; }
  else if (msg.session !== undefined) return `message type ${msg.type} must not carry a session`;
  const e2 = check(def.data, msg.data, 'data'); if (e2) return e2;
  if (msg.type === 'action.propose') {
    const ps = ACTION_PARAMS[msg.data.type];
    const e3 = check(ps, msg.data.params, 'data.params'); if (e3) return e3;
  }
  return null;
}

// Client proof of the per-installation secret. Secret never crosses the wire.
export function authMac(secretHex, serverNonce, clientNonce) {
  return createHmac('sha256', Buffer.from(secretHex, 'hex')).update(`${AUTH_LABEL}\n${serverNonce}\n${clientNonce}`).digest('hex');
}

// ---- deterministic risk rules (never replaced by a model score; a model may only raise risk) ----
const HIGH_LABEL = /\b(send|reply|forward|delete|remove|erase|trash|empty ?trash|wipe|purge|destroy|format|pay|payment|purchase|buy|checkout|order|transfer|wire|withdraw|deposit|subscribe|donate|billing|submit|sign ?in|log ?in|sign ?out|password|passkey|2fa|two-factor|mfa|security|privacy|credentials|api ?key|publish|post|tweet|share|export|make ?public|invite|confirm|install|uninstall|revoke|deactivate)\b/i;
const SENSITIVE_APPS = /\b(terminal|iterm|iterm2|script editor|system settings|system preferences|keychain access|disk utility|activity monitor|installer)\b/i;
const PROTECTED_CLOSE_APPS = /\b(finder|zeus skydrive|skydrive|loginwindow|windowserver)\b/i;
const DESTRUCTIVE_TEXT = /(\brm\s+-[a-z]*[rf]|^\s*sudo\s+|\bmkfs\b|\bdd\s+if=|\bcurl\b[^|\n]*\|\s*(?:sh|bash|zsh)|\bchmod\s+-R\s+777|\bkillall\b|\bosascript\s+-e)/i;
const DELETE_COMBOS = [['cmd', 'backspace'], ['cmd', 'delete'], ['cmd', 'shift', 'backspace'], ['cmd', 'shift', 'delete'], ['cmd', 'option', 'backspace']];

export function classifyRisk(type, params = {}) {
  const reasons = [];
  if (OBSERVE_ONLY.has(type)) return { level: 'low', reasons: ['observation only'], requires_confirmation: false };
  if (type === 'open_app') {
    if (params.app && SENSITIVE_APPS.test(params.app)) {
      return { level: 'high', reasons: [`opening "${params.app}" can change system or shell settings`], requires_confirmation: true };
    }
    return { level: 'medium', reasons: ['opens application'], requires_confirmation: false };
  }
  if (type === 'close_app') {
    if (params.app && (PROTECTED_CLOSE_APPS.test(params.app) || SENSITIVE_APPS.test(params.app))) {
      return { level: 'high', reasons: [`closing "${params.app}" needs confirmation`], requires_confirmation: true };
    }
    return { level: 'medium', reasons: ['closes application'], requires_confirmation: false };
  }
  if (type === 'open_url') {
    if (!/^https?:\/\/\S+$/i.test(params.url || '')) {
      return { level: 'high', reasons: ['non-HTTP URL needs confirmation'], requires_confirmation: true };
    }
    return { level: 'low', reasons: ['opens web URL'], requires_confirmation: false };
  }
  if (params.target_label && HIGH_LABEL.test(params.target_label)) reasons.push(`target "${params.target_label}" looks high-impact`);
  if (type === 'type_text') {
    if (/[\r\n]/.test(params.text || '')) reasons.push('text contains a line break (may send or submit)');
    if (DESTRUCTIVE_TEXT.test(params.text || '')) reasons.push('text looks like a potentially destructive command');
  }
  if (type === 'key_press') {
    const keys = new Set(params.keys || []);
    if (DELETE_COMBOS.some((c) => c.every((k) => keys.has(k)))) reasons.push('key combination deletes');
    if ((keys.has('return') || keys.has('enter')) && keys.has('cmd')) reasons.push('cmd+return usually sends');
  }
  if (reasons.length) return { level: 'high', reasons, requires_confirmation: true };
  if (type === 'type_text' || type === 'key_press') return { level: 'medium', reasons: ['changes content'], requires_confirmation: false };
  return { level: 'low', reasons: ['pointer action'], requires_confirmation: false };
}

// A model may only raise risk; the rule result is the floor.
export function mergeRisk(rule, model) {
  if (!model) return rule;
  const rank = (l) => RISK_LEVELS.indexOf(l);
  const level = rank(model.level) > rank(rule.level) ? model.level : rule.level;
  return { level, reasons: [...rule.reasons, ...(model.reasons || [])].slice(0, 10), requires_confirmation: rule.requires_confirmation || level === 'high' || !!model.requires_confirmation };
}

// ---- binary screenshot frames: [u32 BE header length][header JSON][image bytes] ----
const FRAME_HEADER = obj({ frame_id: id, seq: int(0, 2 ** 31), captured_at: int(0, 1e14), width: int(1, 16384), height: int(1, 16384), format: enm(['jpeg', 'png']), byte_length: int(1, LIMITS.maxFrameBytes), display_id: opt(int(0, 2 ** 32)), changed_rect: opt(RECT) });

export function parseBinaryFrame(buf) {
  if (buf.length < 4) return { error: 'binary frame too short' };
  const hlen = buf.readUInt32BE(0);
  if (hlen < 2 || hlen > LIMITS.maxFrameHeaderBytes || 4 + hlen > buf.length) return { error: 'invalid binary frame header length' };
  let header;
  try { header = JSON.parse(buf.subarray(4, 4 + hlen).toString('utf8')); } catch { return { error: 'binary frame header is not JSON' }; }
  if (!header || typeof header !== 'object') return { error: 'binary frame header must be an object' };
  for (const k of Object.keys(header)) if (!['v', 'type', 'id', 'ts', 'session', 'data'].includes(k)) return { error: `frame header field "${k}" is not allowed` };
  if (header.v !== PROTOCOL_VERSION || header.type !== 'frame') return { error: 'binary frame header must have v=1, type="frame"' };
  for (const [k, s] of [['id', id], ['session', id]]) { const e = check(s, header[k], k); if (e) return { error: e }; }
  if (!Number.isInteger(header.ts)) return { error: 'ts must be an integer' };
  const e = check(FRAME_HEADER, header.data, 'data'); if (e) return { error: e };
  const image = buf.subarray(4 + hlen);
  if (image.length !== header.data.byte_length) return { error: `image is ${image.length} bytes, header says ${header.data.byte_length}` };
  const isJpeg = image[0] === 0xff && image[1] === 0xd8;
  const isPng = image.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]));
  if ((header.data.format === 'jpeg' && !isJpeg) || (header.data.format === 'png' && !isPng)) return { error: `image bytes are not ${header.data.format}` };
  return { header, image };
}

export function encodeBinaryFrame(header, image) {
  const h = Buffer.from(JSON.stringify(header), 'utf8'); const len = Buffer.alloc(4); len.writeUInt32BE(h.length, 0);
  return Buffer.concat([len, h, image]);
}
