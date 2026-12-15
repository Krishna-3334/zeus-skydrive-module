// Per-installation shared secret for client authentication.
// Stored in a 0600 file owned by the user; never passed on the command line, never logged.
// The Swift app reads the same file (later milestone: Keychain, handed to the brain over a pipe).
import { openSync, writeSync, closeSync, readFileSync, statSync, mkdirSync } from 'node:fs';
import { randomBytes } from 'node:crypto';
import { homedir } from 'node:os';
import { join, dirname } from 'node:path';

export const defaultSecretPath = () => join(homedir(), 'Library', 'Application Support', 'ZeusSkydrive', 'brain.secret');

export function loadOrCreateSecret(file = defaultSecretPath()) {
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  try {
    const fd = openSync(file, 'wx', 0o600); // O_CREAT|O_EXCL: never overwrite an existing secret
    writeSync(fd, randomBytes(32).toString('hex')); closeSync(fd);
  } catch (e) { if (e.code !== 'EEXIST') throw e; }
  const st = statSync(file);
  if ((st.mode & 0o077) !== 0) throw new Error(`Refusing to use ${file}: permissions must be 0600`);
  if (typeof process.getuid === 'function' && st.uid !== process.getuid()) throw new Error(`Refusing to use ${file}: not owned by the current user`);
  const secret = readFileSync(file, 'utf8').trim();
  if (!/^[0-9a-f]{64,}$/.test(secret)) throw new Error(`Secret file ${file} is malformed`);
  return secret;
}
