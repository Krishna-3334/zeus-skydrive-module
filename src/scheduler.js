// Background routine runner: fires due routines with no human in the loop, records run history, posts results to the feed.
import { now, uid } from './db.js';
import { computeNext } from './agent.js';

export function createScheduler({ db, agents, intervalMs = 15000, log = () => {} }) {
  let timer = null; let busy = false;

  async function runRoutine(r, { manual = false } = {}) {
    const convId = uid(); const t = now();
    db.prepare('INSERT INTO conversations (id, agent_id, title, source, created_at, updated_at) VALUES (?,?,?,?,?,?)')
      .run(convId, r.agent_id, `Routine: ${r.title}`, 'routine', t, t);
    const runId = uid();
    db.prepare('INSERT INTO routine_runs (id, routine_id, conversation_id, status, started_at) VALUES (?,?,?,?,?)').run(runId, r.id, convId, 'running', t);
    const msg = await agents.run({ agentId: r.agent_id, conversationId: convId, model: r.model || undefined,
      text: `[Routine "${r.title}" fired${manual ? ' manually' : ''} at ${new Date().toString()}. No human is watching; deliver the result to the feed or workspace.]\n\n${r.instruction}` });
    const failed = !!(msg.meta?.error);
    db.prepare('UPDATE routine_runs SET status=?, output=?, finished_at=? WHERE id=?').run(failed ? 'failed' : 'succeeded', msg.content, now(), runId);
    agents.feed(r.agent_id, 'routine', `${failed ? 'Routine failed' : 'Routine ran'}: ${r.title}`, msg.content, convId);
    log('routine', { id: r.id, status: failed ? 'failed' : 'succeeded' });
    return db.prepare('SELECT * FROM routine_runs WHERE id=?').get(runId);
  }

  async function tick() {
    if (busy) return; busy = true;
    try {
      const due = db.prepare("SELECT * FROM routines WHERE status='active' AND next_run_at IS NOT NULL AND next_run_at <= ?").all(now());
      for (const r of due) {
        const next = r.kind === 'once' ? null : computeNext(r.kind, JSON.parse(r.schedule));
        db.prepare('UPDATE routines SET next_run_at=?, status=? WHERE id=?').run(next?.toISOString() ?? null, r.kind === 'once' ? 'completed' : r.status, r.id);
        await runRoutine(r).catch((e) => log('routine_error', { id: r.id, error: e.message }));
      }
    } finally { busy = false; }
  }

  return {
    start() { timer = setInterval(tick, intervalMs); timer.unref?.(); },
    stop() { clearInterval(timer); },
    tick, runRoutine,
  };
}
