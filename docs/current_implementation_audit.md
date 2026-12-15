# Current implementation audit

Audited 2026-12-15. Codebase: `src/` is about 820 lines of Node.js with no runtime dependencies (built-in `node:sqlite`, `node:http`, `node:test`).

## The core finding

The existing code is a **web-based, cloud agent platform** modeled on skydive.com, a different company. It has agents, chat threads, a shared file workspace, memory, scheduled routines and an activity feed. **OpenAI Skydive is a different kind of product.** It's a native macOS mode that sees the screen and drives the user's own mouse and keyboard in real time, steered by voice or text through a floating overlay (see `skydive_reverse_engineering.md`).

As a result, **none of OpenAI Skydive's core capabilities (sections A–D and F7 of the research doc) exist in this code.** Some infrastructure carries over; most of the product surface doesn't.

## Inventory

| Module | What it does | State | Tested | Relevance to OpenAI Skydive |
|---|---|---|---|---|
| `src/ai/index.js` | Provider registry, chosen by env | Works | Indirectly | **Reuse.** Extend with OpenAI-compatible and Claude providers |
| `src/ai/gemini.js` | Gemini REST `generateContent` with function calling | Written to the documented request shape; **never run against the live API** (no key here) | No | **Reuse** for the text and reasoning path. Computer use needs a screenshot-in, action-out model |
| `src/ai/offline.js` | Rule-based regex "provider" | Works | Yes | **Test fixture only.** Under the redirection rules it must never be shown as AI. Move it to `test/fixtures` |
| `src/agent.js` | Bounded tool-call loop (8 steps), event emitter, abort per conversation | Works | Yes | **Reuse the loop pattern** for the perceive, act, observe cycle. Replace the tool set with computer actions |
| `src/agent.js` routines and memory tools | Scheduling, memory upsert and recall | Works | Yes | **Not Skydive.** Keep but park behind a flag |
| `src/scheduler.js` | Fires routines and logs runs | Works | Yes | **Not Skydive.** Park |
| `src/workspace.js` | Per-agent folder with traversal guard | Works | Yes | Reuse as a sandbox helper |
| `src/extract.js` | DOCX, XLSX, best-effort PDF text | DOCX and XLSX untested on real files; PDF heuristic | Partly | Low relevance |
| `src/db.js` | SQLite schema: agents, conversations, messages, memories, routines, runs, feed | Works | Yes | Reuse conversations and messages for session transcripts and the action log |
| `src/server.js` | REST plus SSE streaming, optional bearer token, JSON logging | Works | Yes | Reuse as the local control-plane API the overlay talks to |
| `public/` | **Empty: no frontend exists** | Missing | n/a | The Skydive UI (overlay plus floating control) must be built |

## Tests

- Before this session: none.
- Added `test/backend.test.js`: 11 tests, **11 passing** (`npm test`). They cover agent validation, the multi-step tool loop and persistence, SSE event order, path traversal, upload and read, archived read-only, routine run history, the 404 for a missing frontend, bearer auth, schedule maths, and text extraction.
- These tests use the rule-based provider, so they check plumbing, not model behavior. No provider integration test runs against a real API.

## Bugs and weaknesses found

| # | Issue | Severity | Status |
|---|---|---|---|
| 1 | `GET /` returned `200` with an empty body when `public/index.html` was missing (ENOENT swallowed after `writeHead`) | Medium | **Fixed** (now 404), with a test |
| 2 | No `.gitignore`, so `data/` (SQLite DB, user files) and `.env` could be committed | High | **Fixed** |
| 3 | `delete_file` and `DELETE /api/agents/:id/files` remove data with no confirmation. Skydive pauses for review before permanent deletes (E1) | High | Open: needs a confirmation gate design |
| 4 | Auth is one static shared token; no users or sessions; non-constant-time compare; `?token=` in URLs leaks into logs and history | High | Open |
| 5 | Workspace guard uses `path.resolve` only, not `realpath`, so a symlink inside a workspace can escape | Medium | Open |
| 6 | `createApp({dataDir:':memory:'})` writes files into the repo's `data/tmp-ws` | Low | Open |
| 7 | If an SSE client disconnects, the agent run keeps going (no abort on `req.close`) | Medium | Open |
| 8 | Plan-checklist progress assumes tool calls arrive in plan order | Low | Open |
| 9 | Transcripts and tool args are always stored; Skydive keeps transcripts only when safety flags (E3) | Medium (parity) | Open: needs a retention policy |
| 10 | No token or usage tracking, no streaming of model tokens (only step events), no per-request rate limiting | Medium | Open |
| 11 | No OpenAI-compatible or Claude provider | Medium | Open |
| 12 | Share links (`/api/shared/:token`) are public by design; fine for the feed, irrelevant to Skydive | Low | n/a |

## Reusable versus needs change

- **Reuse as is:** SQLite layer, HTTP and SSE server, structured logging, provider registry interface, path sandbox (after fix #5).
- **Reuse with changes:** the agent loop. Its tools become `screenshot`, `click`, `type`, `scroll`, `key`, `annotate` and `say`. Add a confirmation gate, abort on user input, and speed settings.
- **Park (not Skydive):** routines, scheduler, feed, multi-agent management, memory tools, document extraction. Keep the code and tests, but drop them from the Skydive surface.
- **Build new:** a native macOS client (overlay, floating control, global hotkey, Screen Recording and Accessibility integration, voice input), a computer-use model adapter, a safety and confirmation layer, and usage metering.
