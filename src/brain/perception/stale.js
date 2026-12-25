// While a live model thinks, the screen keeps moving. Decides whether an action still fits the screen it was based on.
const POINTED = new Set(['click', 'double_click', 'right_click', 'drag', 'scroll', 'highlight', 'draw_circle', 'draw_arrow']);
const NEAR_PX = 24;

/**
 * Collects what changed after the frame the model was asked about. Every received frame is added, sent or not: a change can
 * be known here up to a second before the rate limit lets the model see it.
 */
export class ChangeLog {
  #entries = []; #last = null;
  add({ meta }) {
    const last = this.#last, r = meta.changed_rect; this.#last = meta;
    let change = null;
    if (last && meta.seq !== last.seq + 1) change = 'unknown'; // a frame got lost, and with it what had changed
    else if (last && (meta.width !== last.width || meta.height !== last.height)) change = 'resized';
    else if (last && !r) change = 'unknown'; // the app did not say what changed: assume the worst
    else if (last && r.w > 0 && r.h > 0) change = r;
    this.#entries.push({ id: meta.frame_id, change });
    if (this.#entries.length > 400) this.#entries.splice(0, 200); // a basis that old is no longer found: see reset
  }
  /** Start counting after this frame. If it is no longer known, everything still in the log counts. */
  reset(basis) { this.#entries.splice(0, this.#entries.findIndex((e) => e.id === basis.meta.frame_id) + 1); }
  near(x, y) {
    return this.#entries.some(({ change: r }) => r && (typeof r === 'string'
      || (x >= r.x - NEAR_PX && x <= r.x + r.w + NEAR_PX && y >= r.y - NEAR_PX && y <= r.y + r.h + NEAR_PX)));
  }
}

/** A reason not to act, or null. Swift checks the real target again afterwards. */
export function staleReason({ type, params }, { changes, askedAt, now, maxDecisionMs, appThen, appNow }) {
  if (now - askedAt > maxDecisionMs) return `the decision took ${Math.round((now - askedAt) / 1000)} s`;
  if (appThen && appNow && appThen !== appNow && !['open_app', 'close_app', 'open_url', 'wait', 'explain', 'clear_annotations'].includes(type)) return 'another app came to the front';
  if (POINTED.has(type)) {
    if (changes.near(params.x, params.y)) return 'the screen changed at that spot';
    if (Number.isFinite(params.from_x) && changes.near(params.from_x, params.from_y)) return 'the screen changed at that spot';
  }
  return null;
}
