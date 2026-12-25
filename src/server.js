import { createServer } from 'node:http';
import { readFileSync, existsSync, statSync } from 'node:fs';
import { join, extname, resolve, basename, dirname, relative, isAbsolute } from 'node:path';
import { fileURLToPath } from 'node:url';
import { randomBytes, createHash, timingSafeEqual } from 'node:crypto';
import { openDb, now, uid } from './db.js';
import { Workspace, httpError } from './workspace.js';
import { createProvider } from './ai/index.js';
import { createAgentService, createRoutine, updateRoutine } from './agent.js';
import { createScheduler } from './scheduler.js';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css', '.json': 'application/json', '.md': 'text/markdown; charset=utf-8', '.txt': 'text/plain; charset=utf-8', '.csv': 'text/csv; charset=utf-8', '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif', '.webp': 'image/webp', '.svg': 'image/svg+xml', '.pdf': 'application/pdf', '.mp3': 'audio/mpeg', '.wav': 'audio/wav' };
const MAX_UPLOAD = 25 * 1024 * 1024;

export function loadEnv(file = join(ROOT, '.env')) {
  if (!existsSync(file)) return;
  for (const line of readFileSync(file, 'utf8').split('\n')) {
    const m = /^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$/.exec(line);
    if (m && process.env[m[1]] === undefined) process.env[m[1]] = m[2].replace(/^['"]|['"]$/g, '');
  }
}

export function createApp({ env = process.env, dataDir = env.DATA_DIR || join(ROOT, 'data'), provider, schedulerMs } = {}) {
  const log = (event, data = {}) => { if (env.LOG_LEVEL !== 'silent') console.log(JSON.stringify({ t: now(), event, ...data })); };
  const db = openDb(dataDir === ':memory:' ? ':memory:' : join(dataDir, 'skydrive.db'));
  const ws = new Workspace(dataDir === ':memory:' ? join(ROOT, 'data', 'tmp-ws') : join(dataDir, 'workspaces'));
  provider ??= createProvider(env);
  const agents = createAgentService({ db, ws, provider, log });
  const scheduler = createScheduler({ db, agents, intervalMs: schedulerMs ?? Number(env.SCHEDULER_INTERVAL_MS || 15000), log });
  const token = env.SKYDRIVE_API_TOKEN || '';

  const routes = [];
  const route = (method, pattern, handler, opts = {}) => routes.push({ method, re: new RegExp('^' + pattern.replace(/:(\w+)/g, '(?<$1>[^/]+)') + '$'), handler, ...opts });
  const getAgent = (id) => { const a = db.prepare('SELECT * FROM agents WHERE id=? OR handle=?').get(id, id); if (!a) throw httpError(404, 'Agent not found'); return a; };
  const getConv = (id) => { const c = db.prepare('SELECT * FROM conversations WHERE id=?').get(id); if (!c) throw httpError(404, 'Conversation not found'); return c; };
  const parseMsg = (m) => ({ ...m, meta: m.meta ? JSON.parse(m.meta) : null });

  // ---- system ----
  route('GET', '/api/health', () => ({ ok: true }), { public: true });
  route('GET', '/api/config', () => ({ provider: provider.name, model: provider.defaultModel, auth: !!token }), { public: true });

  // ---- agents ----
  route('GET', '/api/agents', ({ query }) => db.prepare('SELECT * FROM agents WHERE archived=? ORDER BY created_at').all(query.get('archived') === '1' ? 1 : 0));
  route('POST', '/api/agents', ({ body }) => {
    const name = String(body.name || '').trim(); const purpose = String(body.purpose || '').trim();
    if (!name) throw httpError(400, 'name is required');
    if (!purpose) throw httpError(400, 'purpose is required');
    let handle = String(body.handle || name).toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') || 'agent';
    for (let i = 2; db.prepare('SELECT 1 FROM agents WHERE handle=?').get(handle); i++) handle = handle.replace(/-\d+$/, '') + '-' + i;
    const id = uid();
    const persona = `# ${name}\n\n## Role\n${purpose}\n\n## Voice\nClear, concise, and direct.\n\n## Guardrails\n- Ask before destructive or irreversible actions.\n- Never invent numbers you did not look up.\n`;
    db.prepare('INSERT INTO agents (id, name, handle, purpose, persona, model, compute, created_at) VALUES (?,?,?,?,?,?,?,?)')
      .run(id, name, handle, purpose, persona, body.model || null, body.compute || 'default', now());
    ws.dir(id);
    agents.feed(id, 'action', `${name} was created`, purpose);
    log('agent_created', { id, handle });
    return { status: 201, body: getAgent(id) };
  });
  route('GET', '/api/agents/:id', ({ p }) => getAgent(p.id));
  route('PATCH', '/api/agents/:id', ({ p, body }) => {
    const a = getAgent(p.id);
    for (const f of ['name', 'purpose', 'persona', 'model', 'compute']) {
      if (!(f in body)) continue;
      if (f === 'model' && (body[f] === null || body[f] === '')) {
        db.prepare('UPDATE agents SET model=NULL WHERE id=?').run(a.id);
      } else if (typeof body[f] !== 'string' || !body[f].trim()) {
        throw httpError(400, `${f} must be a non-empty string`);
      } else {
        db.prepare(`UPDATE agents SET ${f}=? WHERE id=?`).run(body[f], a.id);
      }
    }
    if ('dreaming' in body) db.prepare('UPDATE agents SET dreaming=? WHERE id=?').run(body.dreaming ? 1 : 0, a.id);
    if ('archived' in body) db.prepare('UPDATE agents SET archived=? WHERE id=?').run(body.archived ? 1 : 0, a.id);
    if ('handle' in body) {
      const h = String(body.handle).toLowerCase().replace(/[^a-z0-9-]/g, '');
      if (!h) throw httpError(400, 'invalid handle');
      if (db.prepare('SELECT 1 FROM agents WHERE handle=? AND id!=?').get(h, a.id)) throw httpError(409, 'Handle already taken');
      db.prepare('UPDATE agents SET handle=? WHERE id=?').run(h, a.id);
    }
    return getAgent(a.id);
  });

  // ---- conversations ----
  route('GET', '/api/agents/:id/conversations', ({ p, query }) => db.prepare('SELECT * FROM conversations WHERE agent_id=? AND archived=? ORDER BY updated_at DESC').all(getAgent(p.id).id, query.get('archived') === '1' ? 1 : 0));
  route('POST', '/api/agents/:id/conversations', ({ p, body }) => {
    const a = getAgent(p.id); const id = uid(); const t = now();
    db.prepare('INSERT INTO conversations (id, agent_id, title, created_at, updated_at) VALUES (?,?,?,?,?)').run(id, a.id, String(body.title || 'New conversation'), t, t);
    return { status: 201, body: getConv(id) };
  });
  route('GET', '/api/conversations/:id', ({ p }) => ({ ...getConv(p.id), running: agents.isRunning(p.id), messages: db.prepare('SELECT * FROM messages WHERE conversation_id=? ORDER BY created_at, rowid').all(p.id).map(parseMsg) }));
  route('PATCH', '/api/conversations/:id', ({ p, body }) => {
    getConv(p.id);
    if ('title' in body) db.prepare('UPDATE conversations SET title=? WHERE id=?').run(String(body.title), p.id);
    if ('archived' in body) db.prepare('UPDATE conversations SET archived=? WHERE id=?').run(body.archived ? 1 : 0, p.id);
    return getConv(p.id);
  });
  route('DELETE', '/api/conversations/:id', ({ p }) => { getConv(p.id); if (agents.isRunning(p.id)) throw httpError(409, 'Stop the agent first'); db.prepare('DELETE FROM conversations WHERE id=?').run(p.id); return { deleted: true }; });
  route('POST', '/api/conversations/:id/stop', ({ p }) => ({ stopped: agents.stop(p.id) }));
  route('POST', '/api/conversations/:id/messages', async ({ p, body, res }) => {
    const c = getConv(p.id);
    if (c.archived) throw httpError(409, 'Conversation is archived (read-only). Restore it first.');
    const text = String(body.text || '').trim();
    const attachments = Array.isArray(body.attachments) ? body.attachments.map(String) : [];
    if (!text && !attachments.length) throw httpError(400, 'text is required');
    if (agents.isRunning(c.id)) throw httpError(409, 'Agent is already working in this conversation');
    if (c.title === 'New conversation' && text) db.prepare('UPDATE conversations SET title=? WHERE id=?').run(text.slice(0, 60), c.id);
    const stream = body.stream !== false;
    if (!stream) return agents.run({ agentId: c.agent_id, conversationId: c.id, text: text || 'Please look at the attached files.', attachments });
    res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache', connection: 'keep-alive' });
    const send = (e) => res.write(`data: ${JSON.stringify(e)}\n\n`);
    await agents.run({ agentId: c.agent_id, conversationId: c.id, text: text || 'Please look at the attached files.', attachments, emit: send });
    send({ type: 'done' }); res.end();
    return null;
  });

  // ---- files (shared workspace) ----
  route('GET', '/api/agents/:id/files', ({ p, query }) => {
    const files = ws.list(getAgent(p.id).id, query.get('path') || '');
    const f = query.get('filter');
    return f === 'images' ? files.filter((x) => x.kind === 'image') : f === 'documents' ? files.filter((x) => x.type === 'file' && x.kind !== 'image') : files;
  });
  route('GET', '/api/agents/:id/files/content', ({ p, query, res }) => {
    const path = query.get('path'); if (!path) throw httpError(400, 'path is required');
    const buf = ws.read(getAgent(p.id).id, path);
    const headers = { 'content-type': MIME[extname(path).toLowerCase()] || 'application/octet-stream', 'content-length': buf.length };
    if (query.get('download') === '1') headers['content-disposition'] = `attachment; filename="${basename(path).replace(/"/g, '')}"`;
    res.writeHead(200, headers); res.end(buf); return null;
  }, { raw: true });
  route('GET', '/api/agents/:id/files/text', ({ p, query }) => ({ path: query.get('path'), text: ws.readText(getAgent(p.id).id, query.get('path') || '') }));
  route('PUT', '/api/agents/:id/files', ({ p, query, raw }) => {
    const path = query.get('path'); if (!path) throw httpError(400, 'path query parameter is required');
    const a = getAgent(p.id); const r = ws.write(a.id, path, raw);
    agents.feed(a.id, 'action', `File added: ${r.path}`, `${r.size} bytes uploaded to the shared workspace.`);
    return { status: 201, body: r };
  }, { rawBody: true });
  route('POST', '/api/agents/:id/folders', ({ p, body }) => { if (!body.path) throw httpError(400, 'path is required'); ws.mkdir(getAgent(p.id).id, body.path); return { status: 201, body: { path: body.path } }; });
  route('DELETE', '/api/agents/:id/files', ({ p, query }) => { ws.remove(getAgent(p.id).id, query.get('path') || ''); return { deleted: true }; });

  // ---- memory ----
  route('GET', '/api/agents/:id/memories', ({ p }) => db.prepare('SELECT * FROM memories WHERE agent_id=? ORDER BY subject, updated_at DESC').all(getAgent(p.id).id));
  route('PUT', '/api/agents/:id/memories', ({ p, body }) => {
    const a = getAgent(p.id); if (!body.key || !body.content) throw httpError(400, 'key and content are required');
    const t = now();
    db.prepare(`INSERT INTO memories (id, agent_id, subject, key, content, created_at, updated_at) VALUES (?,?,?,?,?,?,?)
      ON CONFLICT(agent_id, key) DO UPDATE SET content=excluded.content, subject=excluded.subject, updated_at=excluded.updated_at`).run(uid(), a.id, body.subject || 'feedback', body.key, body.content, t, t);
    return db.prepare('SELECT * FROM memories WHERE agent_id=? AND key=?').get(a.id, body.key);
  });
  route('DELETE', '/api/agents/:id/memories/:mid', ({ p }) => { db.prepare('DELETE FROM memories WHERE id=? AND agent_id=?').run(p.mid, getAgent(p.id).id); return { deleted: true }; });

  // ---- routines ----
  route('GET', '/api/agents/:id/routines', ({ p }) => db.prepare("SELECT * FROM routines WHERE agent_id=? AND status!='cancelled' ORDER BY created_at DESC").all(getAgent(p.id).id));
  route('POST', '/api/agents/:id/routines', ({ p, body }) => ({ status: 201, body: createRoutine(db, getAgent(p.id).id, body) }));
  route('GET', '/api/routines/:id', ({ p }) => {
    const r = db.prepare('SELECT * FROM routines WHERE id=?').get(p.id); if (!r) throw httpError(404, 'Routine not found');
    return { ...r, schedule: JSON.parse(r.schedule), runs: db.prepare('SELECT * FROM routine_runs WHERE routine_id=? ORDER BY started_at DESC').all(r.id) };
  });
  route('PATCH', '/api/routines/:id', ({ p, body }) => { const r = db.prepare('SELECT agent_id FROM routines WHERE id=?').get(p.id); if (!r) throw httpError(404, 'Routine not found'); return updateRoutine(db, r.agent_id, p.id, body); });
  route('POST', '/api/routines/:id/run', async ({ p }) => { const r = db.prepare('SELECT * FROM routines WHERE id=?').get(p.id); if (!r) throw httpError(404, 'Routine not found'); return scheduler.runRoutine(r, { manual: true }); });
  route('DELETE', '/api/routines/:id', ({ p }) => { const r = db.prepare('SELECT agent_id FROM routines WHERE id=?').get(p.id); if (!r) throw httpError(404, 'Routine not found'); updateRoutine(db, r.agent_id, p.id, { status: 'cancelled' }); return { cancelled: true }; });

  // ---- feed, sharing, search ----
  route('GET', '/api/feed', ({ query }) => {
    const agent = query.get('agent');
    const rawLimit = query.get('limit');
    let limit = 100;
    if (rawLimit !== null && rawLimit !== '') {
      if (!/^\d+$/.test(rawLimit)) throw httpError(400, 'limit must be a positive integer');
      limit = Math.max(1, Math.min(Number(rawLimit), 500));
    }
    const sql = `SELECT f.*, a.name AS agent_name, a.handle AS agent_handle FROM feed_posts f JOIN agents a ON a.id=f.agent_id ${agent ? 'WHERE f.agent_id=?' : ''} ORDER BY f.created_at DESC, f.rowid DESC LIMIT ?`;
    return agent ? db.prepare(sql).all(agent, limit) : db.prepare(sql).all(limit);
  });
  route('POST', '/api/feed/:id/share', ({ p }) => {
    const post = db.prepare('SELECT * FROM feed_posts WHERE id=?').get(p.id); if (!post) throw httpError(404, 'Post not found');
    const tok = post.share_token || randomBytes(12).toString('hex');
    db.prepare('UPDATE feed_posts SET share_token=? WHERE id=?').run(tok, p.id);
    return { token: tok, url: `/shared/${tok}` };
  });
  route('GET', '/api/shared/:token', ({ p }) => {
    const post = db.prepare('SELECT f.title, f.body, f.kind, f.created_at, a.name AS agent_name FROM feed_posts f JOIN agents a ON a.id=f.agent_id WHERE share_token=?').get(p.token);
    if (!post) throw httpError(404, 'This link is not shared'); return post;
  }, { public: true });
  route('GET', '/api/search', ({ query }) => {
    const escaped = String(query.get('q') || '').toLowerCase().replace(/[\\%_]/g, '\\$&');
    const q = `%${escaped}%`;
    return {
      agents: db.prepare("SELECT id, name, handle, purpose FROM agents WHERE lower(name) LIKE ? ESCAPE '\\' OR lower(handle) LIKE ? ESCAPE '\\' OR lower(purpose) LIKE ? ESCAPE '\\' LIMIT 20").all(q, q, q),
      conversations: db.prepare("SELECT DISTINCT c.id, c.title, c.agent_id FROM conversations c LEFT JOIN messages m ON m.conversation_id=c.id WHERE lower(c.title) LIKE ? ESCAPE '\\' OR lower(m.content) LIKE ? ESCAPE '\\' LIMIT 20").all(q, q),
      posts: db.prepare("SELECT id, title, agent_id, conversation_id FROM feed_posts WHERE lower(title) LIKE ? ESCAPE '\\' OR lower(body) LIKE ? ESCAPE '\\' ORDER BY created_at DESC LIMIT 20").all(q, q),
      routines: db.prepare("SELECT id, title, agent_id FROM routines WHERE status!='cancelled' AND (lower(title) LIKE ? ESCAPE '\\' OR lower(instruction) LIKE ? ESCAPE '\\') LIMIT 20").all(q, q),
    };
  });

  // ---- HTTP plumbing ----
  async function readBody(req, limit) {
    const chunks = []; let size = 0;
    for await (const c of req) { size += c.length; if (size > limit) throw httpError(413, 'Payload too large'); chunks.push(c); }
    return Buffer.concat(chunks);
  }

  const server = createServer(async (req, res) => {
    const url = new URL(req.url, 'http://x'); const started = Date.now();
    try {
      if (!url.pathname.startsWith('/api/')) return serveStatic(url.pathname, res);
      const r = routes.find((x) => x.method === req.method && x.re.test(url.pathname));
      if (!r) throw httpError(404, `No route ${req.method} ${url.pathname}`);
      if (token && !r.public) {
        const auth = req.headers.authorization || '';
        const given = auth.startsWith('Bearer ') ? auth.slice(7) : '';
        const h1 = createHash('sha256').update(given).digest();
        const h2 = createHash('sha256').update(token).digest();
        if (!given || !timingSafeEqual(h1, h2)) throw httpError(401, 'Unauthorized');
      }
      const rawBuf = ['POST', 'PUT', 'PATCH'].includes(req.method) ? await readBody(req, r.rawBody ? MAX_UPLOAD : 1024 * 1024) : Buffer.alloc(0);
      let body = {};
      if (!r.rawBody && rawBuf.length) { try { body = JSON.parse(rawBuf.toString('utf8')); } catch { throw httpError(400, 'Invalid JSON body'); } }
      const p = Object.fromEntries(Object.entries(r.re.exec(url.pathname).groups || {}).map(([k, v]) => [k, decodeURIComponent(v)]));
      const out = await r.handler({ p, query: url.searchParams, body, raw: rawBuf, req, res });
      if (out === null) return;
      const status = out?.status && out.body !== undefined ? out.status : 200;
      const payload = out?.status && out.body !== undefined ? out.body : out;
      res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(payload));
    } catch (err) {
      const status = err.status || 500;
      if (status >= 500) log('error', { path: url.pathname, error: err.stack });
      if (!res.headersSent) { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify({ error: err.message })); }
      else res.end();
    } finally {
      if (url.pathname.startsWith('/api/')) log('http', { method: req.method, path: url.pathname, status: res.statusCode, ms: Date.now() - started });
    }
  });

  function serveStatic(pathname, res) {
    const pub = resolve(ROOT, 'public');
    let decoded;
    try { decoded = decodeURIComponent(pathname); } catch { throw httpError(400, 'Invalid path'); }
    let file = resolve(pub, '.' + decoded);
    const rel = relative(pub, file);
    if (!rel || rel.startsWith('..') || isAbsolute(rel) || !existsSync(file) || statSync(file).isDirectory()) {
      file = join(pub, 'index.html'); // SPA fallback
    }
    if (!existsSync(file)) throw httpError(404, 'Frontend not built: public/index.html is missing');
    res.writeHead(200, { 'content-type': MIME[extname(file)] || 'application/octet-stream' }); res.end(readFileSync(file));
  }

  return { server, db, scheduler, agents, provider, close: () => { scheduler.stop(); server.close(); db.close(); } };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  loadEnv();
  const app = createApp();
  const port = Number(process.env.PORT || 4317);
  app.scheduler.start();
  app.server.listen(port, process.env.HOST || '127.0.0.1', () => console.log(`zeus-skydrive-module on http://localhost:${port} (AI provider: ${app.provider.name}/${app.provider.defaultModel})`));
}
