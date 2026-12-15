// Brain process runner shared by `npm run brain` (src/brain/main.js) and test fixtures.
//
// Secret sources (never argv, never an environment variable):
//   --secret-stdin   first line of stdin is the hex secret. stdin then stays open; EOF means the parent
//                    (the Swift app) went away, and the brain shuts down. This is the app-managed mode.
//   (default)        0600 secret file (SKYDRIVE_BRAIN_SECRET_FILE or the default path), for manual runs.
// stdout carries exactly one machine-readable line: {"event":"brain_ready","port":N,"pid":P,"protocol":1,"planner":"none"|"scripted"}.
// All logs go to stderr and never contain secrets, instruction text or frames.
import { homedir } from 'node:os';
import { join } from 'node:path';
import { createBrainServer, notConfiguredPlanner } from './server.js';
import { loadOrCreateSecret, defaultSecretPath } from './secret.js';
import { acquireInstanceLock, AlreadyRunningError } from './lock.js';
import { PROTOCOL_VERSION } from './protocol.js';

export const EXIT = { OK: 0, ERROR: 1, ALREADY_RUNNING: 3, BAD_SECRET: 4 };
export const defaultLockPath = () => join(homedir(), 'Library', 'Application Support', 'ZeusSkydrive', 'brain.lock');

/** Reads exactly `count` newline-terminated lines from stdin (each <= maxLen chars), then stops reading. */
export function readStdinLines(stream, count, { timeoutMs = 5000, maxLen = 1024 } = {}) {
  return new Promise((resolve, reject) => {
    let buf = '';
    const lines = [];
    const t = setTimeout(() => { cleanup(); reject(new Error('timed out waiting for stdin')); }, timeoutMs);
    const onData = (d) => {
      buf += d.toString('utf8');
      let i;
      while (lines.length < count && (i = buf.indexOf('\n')) >= 0) { lines.push(buf.slice(0, i).trim()); buf = buf.slice(i + 1); }
      if (lines.length === count) { cleanup(); resolve(lines); }
      else if (buf.length > maxLen) { cleanup(); reject(new Error('stdin line too long')); }
    };
    const onEnd = () => { cleanup(); reject(new Error('stdin closed before the secret was provided')); };
    const cleanup = () => { clearTimeout(t); stream.off('data', onData); stream.off('end', onEnd); };
    stream.on('data', onData); stream.on('end', onEnd);
  });
}

export async function runBrain({ planner = notConfiguredPlanner, plannerName = 'none', makePlanner, argv = process.argv.slice(2), env = process.env } = {}) {
  const log = (event, fields = {}) => process.stderr.write(JSON.stringify({ t: new Date().toISOString(), event, ...fields }) + '\n');
  const fromStdin = argv.includes('--secret-stdin');
  const providerFromStdin = fromStdin && argv.includes('--provider-stdin');
  let secret, providerConfig = null;
  try {
    if (fromStdin) {
      const lines = await readStdinLines(process.stdin, providerFromStdin ? 2 : 1, { maxLen: 2048 });
      secret = lines[0];
      if (providerFromStdin) {
        // Holds an API key: never logged. JSON.parse errors can quote the input, so they are replaced, not passed on.
        try { providerConfig = JSON.parse(lines[1]); } catch { throw new Error('provider config is not valid JSON'); }
      }
    } else secret = loadOrCreateSecret(env.SKYDRIVE_BRAIN_SECRET_FILE || defaultSecretPath());
  } catch (e) { log('secret_error', { error: e.message.replace(/AIza[0-9A-Za-z_-]+/g, '[redacted]') }); return EXIT.BAD_SECRET; }
  if (makePlanner) {
    try { ({ planner, plannerName } = makePlanner(providerConfig)); }
    catch (e) {
      // A bad provider setup (no key, non-vision model, bad URL...) must not take the brain down: it starts, and
      // every instruction fails with the explanation, so the app can show it.
      const key = providerConfig?.api_key;
      const why = String(e.message).split(key || '\u0000').join('[redacted]').replace(/AIza[0-9A-Za-z_-]+/g, '[redacted]');
      log('planner_error', { error: why });
      plannerName = 'unconfigured';
      planner = async () => { throw new Error(why); };
    }
  }
  providerConfig = null;
  if (!/^[0-9a-f]{64,}$/.test(secret)) { log('secret_error', { error: 'malformed secret' }); return EXIT.BAD_SECRET; }

  let lock;
  try { lock = acquireInstanceLock(env.SKYDRIVE_BRAIN_LOCK || defaultLockPath()); }
  catch (e) {
    if (e instanceof AlreadyRunningError) { process.stdout.write(JSON.stringify({ event: 'brain_already_running', pid: e.info.pid, port: e.info.port }) + '\n'); return EXIT.ALREADY_RUNNING; }
    log('lock_error', { error: e.message }); return EXIT.ERROR;
  }

  const num = (k, d) => (env[k] !== undefined && /^\d+$/.test(env[k]) ? Number(env[k]) : d);
  let brain;
  try {
    brain = createBrainServer({
      secret, port: num('SKYDRIVE_BRAIN_PORT', 8765), planner, log,
      heartbeatMs: num('SKYDRIVE_BRAIN_HEARTBEAT_MS', 10_000),
      reconnectGraceMs: num('SKYDRIVE_BRAIN_RECONNECT_GRACE_MS', 30_000),
    });
    await brain.ready;
  } catch (e) { lock.release(); log('listen_error', { error: e.message }); return EXIT.ERROR; }
  secret = null; // the server keeps its own reference; drop ours

  // Install shutdown handlers BEFORE announcing readiness, so a supervisor's SIGTERM right after
  // `brain_ready` always gets a graceful shutdown and lock release.
  const done = new Promise((resolve) => {
    let stopping = false;
    const shutdown = async (why) => {
      if (stopping) return; stopping = true;
      log('brain_shutdown', { why });
      await brain.close('brain shutting down');
      lock.release();
      resolve(EXIT.OK);
    };
    process.on('SIGTERM', () => shutdown('SIGTERM'));
    process.on('SIGINT', () => shutdown('SIGINT'));
    if (fromStdin) { process.stdin.on('end', () => shutdown('parent closed stdin')); process.stdin.resume(); }
  });

  lock.update({ port: brain.port, planner: plannerName });
  process.stdout.write(JSON.stringify({ event: 'brain_ready', port: brain.port, pid: process.pid, protocol: PROTOCOL_VERSION, planner: plannerName }) + '\n');
  log('brain_listening', { port: brain.port, supervised: fromStdin });
  return done;
}
