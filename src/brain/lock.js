// Single-instance lock for the brain: a 0600 JSON file {pid, port, started_at} created with O_EXCL.
// A lock whose pid is no longer alive is stale and is replaced. (PID reuse is a theoretical gap; documented.)
import { openSync, writeSync, closeSync, readFileSync, unlinkSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname } from 'node:path';

export class AlreadyRunningError extends Error {
  constructor(info) { super(`brain already running (pid ${info.pid}, port ${info.port ?? '?'})`); this.code = 'already_running'; this.info = info; }
}

const alive = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; } };

export function acquireInstanceLock(file) {
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  for (let i = 0; i < 2; i++) {
    try {
      const fd = openSync(file, 'wx', 0o600);
      writeSync(fd, JSON.stringify({ pid: process.pid, port: null, started_at: Date.now() })); closeSync(fd);
      let released = false;
      return {
        update(fields) { if (!released) writeFileSync(file, JSON.stringify({ pid: process.pid, started_at: Date.now(), ...fields }), { mode: 0o600 }); },
        release() {
          if (released) return; released = true;
          try { if (JSON.parse(readFileSync(file, 'utf8')).pid === process.pid) unlinkSync(file); } catch { /* already gone */ }
        },
      };
    } catch (e) {
      if (e.code !== 'EEXIST') throw e;
      let info = null; try { info = JSON.parse(readFileSync(file, 'utf8')); } catch { /* unreadable: treat as stale */ }
      if (info && Number.isInteger(info.pid) && alive(info.pid)) throw new AlreadyRunningError(info);
      try { unlinkSync(file); } catch { /* raced */ }
    }
  }
  throw new Error(`could not acquire brain lock ${file}`);
}
