// Per-agent shared workspace on local disk ("a folder both you and the agent read and write").
import { mkdirSync, readdirSync, statSync, readFileSync, writeFileSync, rmSync, existsSync } from 'node:fs';
import { join, resolve, relative, extname, dirname } from 'node:path';
import { extractText } from './extract.js';

export class Workspace {
  constructor(root) { this.root = resolve(root); mkdirSync(this.root, { recursive: true }); }

  dir(agentId) { const d = join(this.root, agentId); mkdirSync(d, { recursive: true }); return d; }

  // Resolve a user/agent supplied path, refusing anything that escapes the agent's folder.
  safe(agentId, p = '') {
    const base = this.dir(agentId);
    const full = resolve(base, String(p).replace(/^\/+/, ''));
    const rel = relative(base, full);
    if (rel.startsWith('..') || resolve(base, rel) !== full) throw httpError(400, 'Path escapes workspace');
    return full;
  }

  list(agentId, sub = '') {
    const base = this.dir(agentId);
    const out = [];
    const walk = (d) => {
      for (const name of readdirSync(d)) {
        if (name.startsWith('.')) continue;
        const full = join(d, name); const st = statSync(full);
        const path = relative(base, full).split('\\').join('/');
        if (st.isDirectory()) { out.push({ path, type: 'dir' }); walk(full); }
        else out.push({ path, type: 'file', size: st.size, kind: kindOf(name), modified: st.mtime.toISOString() });
      }
    };
    const start = this.safe(agentId, sub);
    if (existsSync(start)) walk(start);
    return out;
  }

  read(agentId, p) {
    const full = this.safe(agentId, p);
    if (!existsSync(full) || statSync(full).isDirectory()) throw httpError(404, `No such file: ${p}`);
    return readFileSync(full);
  }

  // Text view of a file for the agent (documents are parsed: docx, xlsx, pdf best-effort).
  readText(agentId, p) { return extractText(p, this.read(agentId, p)); }

  write(agentId, p, data) {
    if (!p || /\/$/.test(p)) throw httpError(400, 'A file path is required');
    const full = this.safe(agentId, p);
    mkdirSync(dirname(full), { recursive: true });
    writeFileSync(full, data);
    return { path: relative(this.dir(agentId), full).split('\\').join('/'), size: statSync(full).size };
  }

  mkdir(agentId, p) { mkdirSync(this.safe(agentId, p), { recursive: true }); }

  remove(agentId, p) {
    const full = this.safe(agentId, p);
    if (full === this.dir(agentId)) throw httpError(400, 'Refusing to delete the workspace root');
    if (!existsSync(full)) throw httpError(404, `No such file: ${p}`);
    rmSync(full, { recursive: true });
  }
}

export function kindOf(name) {
  const e = extname(name).toLowerCase();
  if (['.png', '.jpg', '.jpeg', '.gif', '.webp', '.svg'].includes(e)) return 'image';
  if (['.csv', '.tsv', '.xlsx'].includes(e)) return 'spreadsheet';
  if (['.mp3', '.wav', '.m4a', '.ogg'].includes(e)) return 'audio';
  return 'document';
}

export function httpError(status, message) { const e = new Error(message); e.status = status; return e; }
