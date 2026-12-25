// Regression baseline for the existing backend (pre-redirection). Uses the offline rule-based provider:
// these tests verify plumbing (persistence, tool loop, SSE, sandboxing, auth), NOT AI quality.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createApp } from '../src/server.js';
import { computeNext } from '../src/agent.js';
import { extractText } from '../src/extract.js';

let app, base, dir;
const j = async (method, path, body, headers = {}) => {
  const r = await fetch(base + path, { method, headers: { 'content-type': 'application/json', ...headers }, body: body ? JSON.stringify(body) : undefined });
  return { status: r.status, body: await r.json().catch(() => null) };
};

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'zsm-'));
  app = createApp({ dataDir: dir, env: { LOG_LEVEL: 'silent', AI_PROVIDER: 'offline' }, schedulerMs: 1e9 });
  await new Promise((r) => app.server.listen(0, r));
  base = `http://localhost:${app.server.address().port}`;
});
after(() => { app.close(); rmSync(dir, { recursive: true, force: true }); });

async function agentAndConv() {
  const a = (await j('POST', '/api/agents', { name: 'Tester', purpose: 'tests' })).body;
  const c = (await j('POST', `/api/agents/${a.id}/conversations`, {})).body;
  return { a, c };
}

test('agent creation validates input and generates unique handles', async () => {
  assert.equal((await j('POST', '/api/agents', { name: '' })).status, 400);
  const x = await j('POST', '/api/agents', { name: 'Dup', purpose: 'p' });
  const y = await j('POST', '/api/agents', { name: 'Dup', purpose: 'p' });
  assert.equal(x.status, 201); assert.notEqual(x.body.handle, y.body.handle);
});

test('conversation turn runs multi-step tools and persists messages', async () => {
  const { a, c } = await agentAndConv();
  const r = await j('POST', `/api/conversations/${c.id}/messages`, { text: 'save a file called notes.md: hello world then remember that we ship on Fridays', stream: false });
  assert.equal(r.status, 200);
  assert.deepEqual(r.body.meta.steps.map((s) => s.name), ['update_plan', 'write_file', 'remember']);
  const conv = (await j('GET', `/api/conversations/${c.id}`)).body;
  assert.equal(conv.messages.length, 2);
  const mems = (await j('GET', `/api/agents/${a.id}/memories`)).body;
  assert.ok(mems.some((m) => m.content.includes('Fridays')));
  const files = (await j('GET', `/api/agents/${a.id}/files`)).body;
  assert.ok(files.some((f) => f.path === 'notes.md'));
});

test('streaming endpoint emits SSE events in order', async () => {
  const { c } = await agentAndConv();
  const r = await fetch(`${base}/api/conversations/${c.id}/messages`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ text: 'list files' }) });
  assert.match(r.headers.get('content-type'), /text\/event-stream/);
  const types = (await r.text()).split('\n\n').filter(Boolean).map((x) => JSON.parse(x.slice(6)).type);
  assert.deepEqual(types, ['user', 'thinking', 'tool_start', 'tool_end', 'thinking', 'message', 'done']);
});

test('workspace rejects path traversal', async () => {
  const { a } = await agentAndConv();
  assert.equal((await j('GET', `/api/agents/${a.id}/files/text?path=../../etc/passwd`)).status, 400);
  const put = await fetch(`${base}/api/agents/${a.id}/files?path=../escape.txt`, { method: 'PUT', body: 'x' });
  assert.equal(put.status, 400);
});

test('upload then read back through the text extractor', async () => {
  const { a } = await agentAndConv();
  const put = await fetch(`${base}/api/agents/${a.id}/files?path=data/t.csv`, { method: 'PUT', body: 'a,b\n1,2\n' });
  assert.equal(put.status, 201);
  assert.equal((await j('GET', `/api/agents/${a.id}/files/text?path=data/t.csv`)).body.text, 'a,b\n1,2\n');
});

test('archived conversations are read-only', async () => {
  const { c } = await agentAndConv();
  await j('PATCH', `/api/conversations/${c.id}`, { archived: true });
  assert.equal((await j('POST', `/api/conversations/${c.id}/messages`, { text: 'hi', stream: false })).status, 409);
});

test('routine create, manual run records history and feed post', async () => {
  const { a } = await agentAndConv();
  const r = (await j('POST', `/api/agents/${a.id}/routines`, { title: 'Files', instruction: 'list files', kind: 'interval', minutes: 5 })).body;
  const run = (await j('POST', `/api/routines/${r.id}/run`)).body;
  assert.equal(run.status, 'succeeded');
  const detail = (await j('GET', `/api/routines/${r.id}`)).body;
  assert.equal(detail.runs.length, 1);
  const feed = (await j('GET', `/api/feed?agent=${a.id}`)).body;
  assert.ok(feed.some((p) => p.kind === 'routine'));
});

test('missing frontend returns 404, not an empty 200', async () => {
  const r = await fetch(base + '/');
  assert.equal(r.status, 404);
});

test('bearer auth guards the API when a token is configured', async () => {
  const d = mkdtempSync(join(tmpdir(), 'zsm-auth-'));
  const secured = createApp({ dataDir: d, env: { LOG_LEVEL: 'silent', AI_PROVIDER: 'offline', SKYDRIVE_API_TOKEN: 's3cret' }, schedulerMs: 1e9 });
  await new Promise((r) => secured.server.listen(0, r));
  const b = `http://localhost:${secured.server.address().port}`;
  assert.equal((await fetch(b + '/api/agents')).status, 401);
  assert.equal((await fetch(b + '/api/agents?token=s3cret')).status, 401, 'query string tokens must not be accepted');
  assert.equal((await fetch(b + '/api/agents', { headers: { authorization: 'Bearer s3cret' } })).status, 200);
  assert.equal((await fetch(b + '/api/health')).status, 200);
  secured.close(); rmSync(d, { recursive: true, force: true });
});

test('memory forget escapes LIKE wildcards and rejects empty query', async () => {
  const { a } = await agentAndConv();
  await j('PUT', `/api/agents/${a.id}/memories`, { key: 'style', content: 'short replies' });
  await j('PUT', `/api/agents/${a.id}/memories`, { key: 'discount', content: '50% off promo' });
  await j('PUT', `/api/agents/${a.id}/memories`, { key: 'flag', content: 'use_tabs' });

  // Direct tool execution: empty must reject, % and _ match ONLY literal % and _ (never unrelated rows)
  assert.deepEqual((await app.agents._execToolForTest(a, null, 'forget', { query: '' })).removed, []);
  assert.deepEqual((await app.agents._execToolForTest(a, null, 'forget', { query: '%' })).removed, ['discount']);
  assert.deepEqual((await app.agents._execToolForTest(a, null, 'forget', { query: '_' })).removed, ['flag']);
  assert.deepEqual((await j('GET', `/api/agents/${a.id}/memories`)).body.map((m) => m.key), ['style']);

  // Search also escapes %
  const searchPct = (await j('GET', '/api/search?q=%25')).body;
  assert.equal(searchPct.agents.length, 0, 'search with % must not match every agent');
});

test('feed rejects non-numeric limit and PATCH rejects null name', async () => {
  const { a } = await agentAndConv();
  assert.equal((await j('GET', '/api/feed?limit=abc')).status, 400);
  assert.equal((await j('PATCH', `/api/agents/${a.id}`, { name: null })).status, 400);
  assert.equal((await j('GET', `/api/agents/${a.id}`)).body.name, a.name);
});

test('agent run clears running flag even if emit throws on user message', async () => {
  const { a, c } = await agentAndConv();
  await assert.rejects(
    () => app.agents.run({ agentId: a.id, conversationId: c.id, text: 'hi', emit: () => { throw new Error('stream closed'); } }),
    /stream closed/,
  );
  assert.equal(app.agents.isRunning(c.id), false);
});

test('serveStatic does not serve sibling directories matching public prefix', async () => {
  const siblingDir = join(dir, '..', 'public-secret');
  const r = await fetch(base + '/../public-secret/secret.txt');
  assert.equal(r.status, 404);
  const badPct = await fetch(base + '/%E0%A4%A');
  assert.equal(badPct.status, 400);
  void siblingDir;
});

test('schedule computation', () => {
  const from = new Date('2026-12-15T10:00:00');
  assert.equal(computeNext('interval', { minutes: 30 }, from).getTime(), from.getTime() + 30 * 60000);
  const wk = computeNext('weekdays', { time: '09:00' }, new Date('2026-12-18T10:00:00')); // Friday after 9
  assert.equal(wk.getDay(), 1);
  assert.equal(computeNext('once', { at: '2020-01-01T00:00:00Z' }, from), null);
});

test('text extraction handles plain text and flags binary', () => {
  assert.equal(extractText('a.md', Buffer.from('# hi')), '# hi');
  assert.match(extractText('a.bin', Buffer.from([0, 1, 2])), /Binary file/);
});
