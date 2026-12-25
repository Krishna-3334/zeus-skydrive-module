// Feeds captured frames into an open model session at a bounded rate. Newest wins: while the rate limit or a slow
// socket holds a frame back, a newer one replaces it, so there is never a queue of old screens to catch up on.
export class FramePump {
  #pending = null; #timer = null; #lastSentAt = -Infinity; #waiters = new Set(); #closed = false;
  /** Meta of the newest frame handed to the session (no image is kept). */
  lastSent = null;
  stats = { offered: 0, sent: 0, replaced: 0, blocked: 0 };

  constructor({ send, bufferedBytes = () => 0, maxFps = 1, maxBufferedBytes = 256 * 1024, retryMs = 50, now = Date.now }) {
    Object.assign(this, { send, bufferedBytes, maxBufferedBytes, retryMs, now, intervalMs: 1000 / maxFps });
  }

  offer(frame) {
    if (this.#closed || !frame) return;
    this.stats.offered++;
    if (this.#pending) this.stats.replaced++;
    this.#pending = frame;
    this.#schedule(this.#lastSentAt + this.intervalMs - this.now());
  }

  #schedule(ms) {
    if (this.#timer || this.#closed) return;
    this.#timer = setTimeout(() => { this.#timer = null; this.#fire(); }, Math.max(0, ms));
  }

  #fire() {
    if (this.#closed || !this.#pending) return;
    const early = this.#lastSentAt + this.intervalMs - this.now();
    if (early > 0) return this.#schedule(early);
    if (this.bufferedBytes() > this.maxBufferedBytes) { this.stats.blocked++; return this.#schedule(this.retryMs); }
    const f = this.#pending; this.#pending = null;
    this.#lastSentAt = this.now();
    this.send(f);
    this.stats.sent++;
    this.lastSent = { frameId: f.meta.frame_id, seq: f.meta.seq, capturedAt: f.meta.captured_at, receivedAt: f.receivedAt, sentAt: this.#lastSentAt, meta: f.meta };
    for (const w of [...this.#waiters]) w();
  }

  /** The newest sent frame once one that ARRIVED after `t` has gone out; null after timeoutMs or when closed. */
  sentAfter(t, timeoutMs) {
    const ok = () => this.lastSent && this.lastSent.receivedAt > t;
    if (ok()) return Promise.resolve(this.lastSent);
    if (this.#closed) return Promise.resolve(null);
    return new Promise((resolve) => {
      const finish = (v) => { clearTimeout(timer); this.#waiters.delete(check); resolve(v); };
      const check = () => { if (ok()) finish(this.lastSent); else if (this.#closed) finish(null); };
      const timer = setTimeout(() => finish(null), timeoutMs);
      this.#waiters.add(check);
    });
  }

  close() {
    if (this.#closed) return;
    this.#closed = true; this.#pending = null; clearTimeout(this.#timer); this.#timer = null;
    for (const w of [...this.#waiters]) w();
  }
}
