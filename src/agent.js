// Agent runtime: persona + memory index + workspace context, a bounded tool-calling loop, streamed events.
import { now, uid } from './db.js';
import { httpError } from './workspace.js';

const MAX_STEPS = 8;
const HISTORY_LIMIT = 40; // older turns are compacted into a summary line

export const TOOLS = [
  { name: 'list_files', description: 'List files in the shared workspace.', parameters: { type: 'object', properties: { path: { type: 'string', description: 'Optional subfolder' } } } },
  { name: 'read_file', description: 'Read a workspace file as text (docx, xlsx, pdf are parsed).', parameters: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] } },
  { name: 'write_file', description: 'Create or overwrite a file in the shared workspace. Use clear names and subfolders.', parameters: { type: 'object', properties: { path: { type: 'string' }, content: { type: 'string' } }, required: ['path', 'content'] } },
  { name: 'delete_file', description: 'Delete a file or folder from the shared workspace.', parameters: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] } },
  { name: 'remember', description: 'Save a durable fact, preference or correction to agent memory (shared by everyone who talks to this agent).', parameters: { type: 'object', properties: { subject: { type: 'string', enum: ['people', 'projects', 'feedback', 'reference'] }, key: { type: 'string', description: 'short kebab-case id; reuse to update' }, content: { type: 'string' } }, required: ['subject', 'key', 'content'] } },
  { name: 'forget', description: 'Remove memories whose key or content matches the query.', parameters: { type: 'object', properties: { query: { type: 'string' } }, required: ['query'] } },
  { name: 'recall', description: 'Search memory. Empty query returns everything.', parameters: { type: 'object', properties: { query: { type: 'string' } } } },
  { name: 'update_plan', description: 'Show or update the live todo checklist for multi-step work.', parameters: { type: 'object', properties: { items: { type: 'array', items: { type: 'object', properties: { text: { type: 'string' }, status: { type: 'string', enum: ['pending', 'in_progress', 'done'] } }, required: ['text', 'status'] } } }, required: ['items'] } },
  { name: 'create_routine', description: 'Schedule recurring or future work that runs with no human in the loop. kind: once (needs at ISO time), interval (minutes), daily/weekdays (time HH:MM), weekly (day 0=Sun..6, time).', parameters: { type: 'object', properties: { title: { type: 'string' }, instruction: { type: 'string', description: 'Full self-contained instruction for the future run' }, kind: { type: 'string', enum: ['once', 'interval', 'daily', 'weekdays', 'weekly'] }, at: { type: 'string' }, minutes: { type: 'number' }, time: { type: 'string' }, day: { type: 'number' } }, required: ['title', 'instruction', 'kind'] } },
  { name: 'list_routines', description: "List this agent's routines.", parameters: { type: 'object', properties: {} } },
  { name: 'update_routine', description: 'Pause, resume, or cancel a routine, or change its instruction.', parameters: { type: 'object', properties: { id: { type: 'string' }, status: { type: 'string', enum: ['active', 'paused', 'cancelled'] }, instruction: { type: 'string' } }, required: ['id'] } },
  { name: 'post_to_feed', description: 'Post a result card to the workspace feed (use for routine results nobody is watching).', parameters: { type: 'object', properties: { title: { type: 'string' }, body: { type: 'string', description: 'markdown' } }, required: ['title', 'body'] } },
];

export function createAgentService({ db, ws, provider, log = () => {} }) {
  const running = new Map(); // conversationId -> AbortController

  function context(agent) {
    const mems = db.prepare('SELECT subject, key, content FROM memories WHERE agent_id=? ORDER BY subject, updated_at DESC').all(agent.id);
    const files = ws.list(agent.id).filter((f) => f.type === 'file').slice(0, 100).map((f) => f.path);
    return [
      `You are ${agent.name} (@${agent.handle}), an AI agent with your own shared file workspace, memory, and routines.`,
      `## Persona\n${agent.persona || agent.purpose}`,
      `## Memory index\n${mems.length ? mems.map((m) => `- [${m.subject}] ${m.key}: ${m.content}`).join('\n') : '(empty)'}`,
      `## Shared workspace files\n${files.length ? files.map((f) => `- ${f}`).join('\n') : '(empty)'}`,
      `## Operating rules\n- Current time: ${new Date().toString()}.\n- Describe outcomes; plan multi-step work with update_plan and keep it current.\n- Save deliverables to the workspace with clear names. When the user states a durable preference or correction, call remember.\n- Ask before destructive actions unless the user was explicit. Never invent numbers you did not read.\n- For recurring/future requests call create_routine with a fully self-contained instruction.`,
    ].join('\n\n');
  }

  function loadHistory(conversationId) {
    const rows = db.prepare('SELECT role, content, meta FROM messages WHERE conversation_id=? ORDER BY created_at, rowid').all(conversationId);
    const msgs = [];
    for (const r of rows) {
      const meta = r.meta ? JSON.parse(r.meta) : {};
      if (r.role === 'user') msgs.push({ role: 'user', text: r.content + (meta.attachments?.length ? `\n\n[Attached to workspace: ${meta.attachments.join(', ')}]` : '') });
      else if (r.role === 'assistant') msgs.push({ role: 'assistant', text: r.content });
      else if (r.role === 'compaction') msgs.push({ role: 'user', text: `[Summary of earlier conversation] ${r.content}` });
    }
    if (msgs.length > HISTORY_LIMIT) {
      const dropped = msgs.splice(0, msgs.length - HISTORY_LIMIT);
      msgs.unshift({ role: 'user', text: `[Earlier context compacted: ${dropped.length} messages. Topics: ${dropped.filter((m) => m.role === 'user').map((m) => m.text.slice(0, 60)).join(' | ').slice(0, 1500)}]` });
    }
    while (msgs.length && msgs[0].role !== 'user') msgs.shift();
    return msgs;
  }

  function addMessage(conversationId, role, content, meta) {
    const id = uid(); const t = now();
    db.prepare('INSERT INTO messages (id, conversation_id, role, content, meta, created_at) VALUES (?,?,?,?,?,?)').run(id, conversationId, role, content, meta ? JSON.stringify(meta) : null, t);
    db.prepare('UPDATE conversations SET updated_at=? WHERE id=?').run(t, conversationId);
    return { id, role, content, meta, created_at: t };
  }

  function feed(agentId, kind, title, body, conversationId) {
    db.prepare('INSERT INTO feed_posts (id, agent_id, kind, title, body, conversation_id, created_at) VALUES (?,?,?,?,?,?,?)').run(uid(), agentId, kind, title, body || '', conversationId || null, now());
  }

  async function execTool(agent, conversationId, name, args, emit) {
    switch (name) {
      case 'list_files': return { files: ws.list(agent.id, args.path || '') };
      case 'read_file': return { path: args.path, content: ws.readText(agent.id, args.path) };
      case 'write_file': {
        const r = ws.write(agent.id, args.path, String(args.content ?? ''));
        feed(agent.id, 'action', `Saved ${r.path}`, `${r.size} bytes written to the shared workspace.`, conversationId);
        return r;
      }
      case 'delete_file': ws.remove(agent.id, args.path); return { path: args.path, deleted: true };
      case 'remember': {
        const t = now(); const key = String(args.key || '').trim() || uid().slice(0, 8);
        db.prepare(`INSERT INTO memories (id, agent_id, subject, key, content, created_at, updated_at) VALUES (?,?,?,?,?,?,?)
          ON CONFLICT(agent_id, key) DO UPDATE SET content=excluded.content, subject=excluded.subject, updated_at=excluded.updated_at`)
          .run(uid(), agent.id, args.subject || 'feedback', key, String(args.content), t, t);
        emit({ type: 'memory', key, content: args.content });
        return { key, content: args.content };
      }
      case 'forget': {
        const raw = String(args.query || '').trim().toLowerCase();
        if (!raw) return { removed: [], error: 'query is required' };
        const escaped = raw.replace(/[\\%_]/g, '\\$&');
        const q = `%${escaped}%`;
        const rows = db.prepare("SELECT id, key FROM memories WHERE agent_id=? AND (lower(key) LIKE ? ESCAPE '\\' OR lower(content) LIKE ? ESCAPE '\\')").all(agent.id, q, q);
        for (const r of rows) db.prepare('DELETE FROM memories WHERE id=?').run(r.id);
        return { removed: rows.map((r) => r.key) };
      }
      case 'recall': {
        const words = String(args.query || '').toLowerCase().split(/\W+/).filter((w) => w.length > 2 && !['the', 'about', 'what', 'you'].includes(w));
        const all = db.prepare('SELECT subject, key, content FROM memories WHERE agent_id=?').all(agent.id);
        return { memories: words.length ? all.filter((m) => words.some((w) => (m.key + ' ' + m.content).toLowerCase().includes(w))) : all };
      }
      case 'update_plan': emit({ type: 'plan', items: args.items || [] }); return { ok: true };
      case 'create_routine': return createRoutine(db, agent.id, args);
      case 'list_routines': return { routines: db.prepare("SELECT id, title, kind, schedule, status, next_run_at FROM routines WHERE agent_id=? AND status!='cancelled'").all(agent.id) };
      case 'update_routine': return updateRoutine(db, agent.id, args.id, args);
      case 'post_to_feed': feed(agent.id, 'card', args.title, args.body, conversationId); return { title: args.title, posted: true };
      default: throw new Error(`Unknown tool ${name}`);
    }
  }

  // Run one agent turn for a user message. emit(event) streams progress. Returns the final assistant message.
  async function run({ agentId, conversationId, text, attachments = [], model, emit = () => {} }) {
    const agent = db.prepare('SELECT * FROM agents WHERE id=?').get(agentId);
    if (!agent) throw httpError(404, 'Agent not found');
    if (running.has(conversationId)) throw httpError(409, 'Agent is already working in this conversation');
    const ctrl = new AbortController(); running.set(conversationId, ctrl);
    const plan = { items: null };
    const wrapped = (e) => { if (e.type === 'plan') plan.items = e.items; emit(e); };
    const steps = [];
    try {
      const user = addMessage(conversationId, 'user', text, attachments.length ? { attachments } : null);
      wrapped({ type: 'user', message: user });
      const system = context(agent);
      const messages = loadHistory(conversationId);
      let final = '';
      for (let i = 0; i < MAX_STEPS; i++) {
        if (ctrl.signal.aborted) throw new Error('Stopped by user');
        wrapped({ type: 'thinking', step: i + 1 });
        const out = await provider.generate({ system, messages, tools: TOOLS, model: model || agent.model || undefined, signal: ctrl.signal });
        messages.push({ role: 'assistant', text: out.text, calls: out.calls, raw: out.raw });
        if (!out.calls?.length) { final = out.text || '(no response)'; break; }
        const results = [];
        let done = 0;
        for (const call of out.calls) {
          if (ctrl.signal.aborted) throw new Error('Stopped by user');
          wrapped({ type: 'tool_start', name: call.name, args: call.args });
          let result;
          try { result = await execTool(agent, conversationId, call.name, call.args || {}, wrapped); }
          catch (err) { result = { error: err.message }; }
          steps.push({ name: call.name, args: summarizeArgs(call.args), ok: !result?.error, error: result?.error });
          wrapped({ type: 'tool_end', name: call.name, ok: !result?.error, error: result?.error });
          if (call.name !== 'update_plan' && plan.items && done < plan.items.length) { plan.items[done].status = result?.error ? 'pending' : 'done'; done++; wrapped({ type: 'plan', items: plan.items }); }
          results.push({ id: call.id, name: call.name, result });
        }
        messages.push({ role: 'tool', results });
        if (i === MAX_STEPS - 1) final = 'I hit my step limit for this turn. Tell me to continue and I will pick up from here.';
      }
      const msg = addMessage(conversationId, 'assistant', final, { steps, plan: plan.items, provider: provider.name });
      wrapped({ type: 'message', message: msg });
      log('turn', { agent: agent.handle, conversationId, steps: steps.length });
      return msg;
    } catch (err) {
      const stopped = ctrl.signal.aborted;
      const msg = addMessage(conversationId, 'assistant', stopped ? '⏹ Stopped. Tell me how you want to continue.' : `⚠️ ${err.message}`, { steps, error: !stopped, stopped });
      wrapped({ type: stopped ? 'stopped' : 'error', message: msg, error: err.message });
      return msg;
    } finally { running.delete(conversationId); }
  }

  function stop(conversationId) { const c = running.get(conversationId); if (c) c.abort(); return !!c; }

  return { run, stop, addMessage, feed, isRunning: (id) => running.has(id), _execToolForTest: execTool };
}

const summarizeArgs = (a = {}) => Object.fromEntries(Object.entries(a).map(([k, v]) => [k, typeof v === 'string' && v.length > 120 ? v.slice(0, 120) + '…' : v]));

// ---- routines ----
export function computeNext(kind, s, from = new Date()) {
  const at = (base, time) => { const [h, m] = String(time || '09:00').split(':').map(Number); const d = new Date(base); d.setHours(h, m || 0, 0, 0); return d; };
  switch (kind) {
    case 'once': { const d = new Date(s.at); if (isNaN(d)) throw httpError(400, 'once routine needs a valid "at" time'); return d > from ? d : null; }
    case 'interval': { const n = Number(s.minutes); if (!(n >= 1)) throw httpError(400, 'interval routine needs minutes >= 1'); return new Date(from.getTime() + n * 60000); }
    case 'daily': case 'weekdays': case 'weekly': {
      for (let i = 0; i < 8; i++) {
        const d = at(new Date(from.getTime() + i * 86400000), s.time);
        if (d <= from) continue;
        if (kind === 'weekdays' && (d.getDay() === 0 || d.getDay() === 6)) continue;
        if (kind === 'weekly' && d.getDay() !== Number(s.day ?? 1)) continue;
        return d;
      }
      return null;
    }
    default: throw httpError(400, `Unknown routine kind ${kind}`);
  }
}

export function createRoutine(db, agentId, a) {
  if (!a.title || !a.instruction) throw httpError(400, 'title and instruction are required');
  const schedule = { at: a.at, minutes: a.minutes, time: a.time, day: a.day };
  const next = computeNext(a.kind, schedule);
  if (!next) throw httpError(400, 'That time is in the past');
  const id = uid();
  db.prepare('INSERT INTO routines (id, agent_id, title, instruction, kind, schedule, model, status, next_run_at, created_at) VALUES (?,?,?,?,?,?,?,?,?,?)')
    .run(id, agentId, a.title, a.instruction, a.kind, JSON.stringify(schedule), a.model || null, 'active', next.toISOString(), now());
  return db.prepare('SELECT * FROM routines WHERE id=?').get(id);
}

export function updateRoutine(db, agentId, id, a) {
  const r = db.prepare('SELECT * FROM routines WHERE id=? AND agent_id=?').get(id, agentId);
  if (!r) throw httpError(404, 'Routine not found');
  if (a.instruction) db.prepare('UPDATE routines SET instruction=? WHERE id=?').run(a.instruction, id);
  if (a.title) db.prepare('UPDATE routines SET title=? WHERE id=?').run(a.title, id);
  if ('model' in a) db.prepare('UPDATE routines SET model=? WHERE id=?').run(a.model || null, id);
  if (a.status) {
    let next = r.next_run_at;
    if (a.status === 'active' && r.status !== 'active') next = computeNext(r.kind, JSON.parse(r.schedule))?.toISOString() ?? null;
    db.prepare('UPDATE routines SET status=?, next_run_at=? WHERE id=?').run(a.status, next, id);
  }
  return db.prepare('SELECT * FROM routines WHERE id=?').get(id);
}
