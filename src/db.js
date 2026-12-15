import { DatabaseSync } from 'node:sqlite';
import { mkdirSync } from 'node:fs';
import { dirname } from 'node:path';
import { randomUUID } from 'node:crypto';

export function openDb(file) {
  if (file !== ':memory:') mkdirSync(dirname(file), { recursive: true });
  const db = new DatabaseSync(file);
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA foreign_keys = ON;
    CREATE TABLE IF NOT EXISTS agents (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, handle TEXT UNIQUE NOT NULL,
      purpose TEXT NOT NULL DEFAULT '', persona TEXT NOT NULL DEFAULT '',
      model TEXT, compute TEXT NOT NULL DEFAULT 'default', dreaming INTEGER NOT NULL DEFAULT 1,
      archived INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS conversations (
      id TEXT PRIMARY KEY, agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
      title TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0, source TEXT NOT NULL DEFAULT 'web',
      created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS messages (
      id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
      role TEXT NOT NULL, content TEXT NOT NULL DEFAULT '', meta TEXT, created_at TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS memories (
      id TEXT PRIMARY KEY, agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
      subject TEXT NOT NULL, key TEXT NOT NULL, content TEXT NOT NULL,
      created_at TEXT NOT NULL, updated_at TEXT NOT NULL, UNIQUE(agent_id, key));
    CREATE TABLE IF NOT EXISTS routines (
      id TEXT PRIMARY KEY, agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
      title TEXT NOT NULL, instruction TEXT NOT NULL, kind TEXT NOT NULL, schedule TEXT NOT NULL,
      model TEXT, status TEXT NOT NULL DEFAULT 'active', next_run_at TEXT, created_at TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS routine_runs (
      id TEXT PRIMARY KEY, routine_id TEXT NOT NULL REFERENCES routines(id) ON DELETE CASCADE,
      conversation_id TEXT, status TEXT NOT NULL, output TEXT, started_at TEXT NOT NULL, finished_at TEXT);
    CREATE TABLE IF NOT EXISTS feed_posts (
      id TEXT PRIMARY KEY, agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
      kind TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL DEFAULT '',
      conversation_id TEXT, share_token TEXT UNIQUE, created_at TEXT NOT NULL);
  `);
  return db;
}

export const now = () => new Date().toISOString();
export const uid = () => randomUUID();
