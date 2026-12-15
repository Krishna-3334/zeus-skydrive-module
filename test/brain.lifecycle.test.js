// Brain process lifecycle: real child processes of the brain runner (scripted test planner, no AI, no input).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { mkdtempSync, existsSync, writeFileSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createInterface } from 'node:readline';
import WebSocket from 'ws';
import { authMac } from '../src/brain/protocol.js';

const FIXTURE = join(dirname(fileURLToPath(import.meta.url)), 'fixtures', 'e2e-brain.mjs');
const SECRET = randomBytes(32).toString('hex');

function launch(dir, { secret = SECRET, sendSecret = true } = {}) {
  const lock = join(dir, 'brain.lock');
  const p = spawn(process.execPath, [FIXTURE, '--secret-stdin'], {
    env: { PATH: process.env.PATH, HOME: dir, SKYDRIVE_BRAIN_PORT: '0', SKYDRIVE_BRAIN_LOCK: lock },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const lines = []; const waiters = [];
  createInterface({ input: p.stdout }).on('line', (l) => { const m = JSON.parse(l); lines.push(m); waiters.splice(0).forEach((w) => w(m)); });
  let stderr = ''; p.stderr.on('data', (d) => { stderr += d; });
  if (sendSecret) p.stdin.write(secret + '\n');
  return {
    p, lock, get stderr() { return stderr; },
    firstLine: () => (lines[0] ? Promise.resolve(lines[0]) : new Promise((r) => waiters.push(r))),
    exited: new Promise((r) => p.on('exit', (code, signal) => r({ code, signal }))),
  };
}

async function authOk(port, secret = SECRET) {
  const ws = new WebSocket(`ws://127.0.0.1:${port}/v1/brain`);
  const msgs = [];
  await new Promise((r, j) => { ws.on('open', r); ws.on('error', j); });
  const next = () => new Promise((r) => ws.once('message', (d) => r(JSON.parse(d.toString()))));
  const hello = await next(); msgs.push(hello);
  const nonce = randomBytes(16).toString('hex');
  ws.send(JSON.stringify({ v: 1, type: 'auth', id: randomBytes(8).toString('hex'), ts: Date.now(), data: { versions: [1], client: { name: 't', version: '0' }, client_nonce: nonce, mac: authMac(secret, hello.data.server_nonce, nonce) } }));
  const reply = await next(); ws.close();
  return reply.type;
}

test('supervised start: secret over stdin, ready line, auth works, stdin EOF shuts down cleanly and removes the lock', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'zsm-life-'));
  const b = launch(dir);
  const ready = await b.firstLine();
  assert.equal(ready.event, 'brain_ready'); assert.ok(ready.port > 0); assert.equal(ready.protocol, 1);
  assert.equal(JSON.parse(readFileSync(b.lock, 'utf8')).port, ready.port);
  assert.equal(await authOk(ready.port), 'welcome');
  assert.ok(!b.stderr.includes(SECRET), 'secret must never be logged');
  b.p.stdin.end();
  assert.deepEqual(await b.exited, { code: 0, signal: null });
  assert.equal(existsSync(b.lock), false);
});

test('duplicate process prevention: a second brain with the same lock exits with code 3', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'zsm-life-'));
  const a = launch(dir); const ready = await a.firstLine();
  const b = launch(dir);
  const line = await b.firstLine();
  assert.equal(line.event, 'brain_already_running'); assert.equal(line.port, ready.port);
  assert.equal((await b.exited).code, 3);
  a.p.kill('SIGTERM'); assert.equal((await a.exited).code, 0);
});

test('stale lock from a crashed brain is replaced', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'zsm-life-'));
  writeFileSync(join(dir, 'brain.lock'), JSON.stringify({ pid: 999999, port: 1 }), { mode: 0o600 });
  const b = launch(dir); assert.equal((await b.firstLine()).event, 'brain_ready');
  b.p.kill('SIGTERM'); assert.equal((await b.exited).code, 0);
});

test('malformed or missing secret: brain refuses to start (exit 4), nothing listens', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'zsm-life-'));
  const bad = launch(dir, { secret: 'not-hex' });
  assert.equal((await bad.exited).code, 4);
  const none = launch(dir, { sendSecret: false }); none.p.stdin.end();
  assert.equal((await none.exited).code, 4);
  assert.equal(existsSync(join(dir, 'brain.lock')), false);
});

test('wrong secret from a client is rejected by a supervised brain', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'zsm-life-'));
  const b = launch(dir); const ready = await b.firstLine();
  assert.equal(await authOk(ready.port, randomBytes(32).toString('hex')), 'error');
  b.p.kill('SIGTERM'); await b.exited;
});
