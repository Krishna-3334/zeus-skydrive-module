import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const helper = fileURLToPath(new URL('../../../macos/SkydriveBridge/build/find-skip', import.meta.url));
export const skipRequest = /^(?:please\s+)?(?:click\s+)?skip\s+(?:(?:this|the|current)\s+)*(?:youtube\s+)?(?:ads?|advertisements?)[.!?]?$/i;
const button = /^skip ads?$/i;

function findSkip(frame, signal) {
  return new Promise(resolve => {
    const child = execFile(helper, [], { signal, timeout: 1800, maxBuffer: 4096 }, (error, output) => {
      if (error) return resolve([]);
      try { resolve(JSON.parse(output)); } catch { resolve([]); }
    });
    child.stdin.on('error', () => {});
    child.stdin.end(frame.image);
  });
}

export async function skipAd(ctx, sleep, isBrowser, detect = findSkip, waitMs = 8000) {
  const finish = summary => { ctx.text(summary + '\n'); return { summary }; };
  const end = Date.now() + waitMs;
  let previous, lastId, paused = false;
  const off = ctx.observe?.({ onState: state => { if (state !== 'active') paused = true; } });
  ctx.status('observing');
  try {
    while (!paused && Date.now() < end) {
      ctx.signal.throwIfAborted();
      const ax = ctx.latestElements?.(), frame = ctx.latestFrame();
      if (!ax || !frame || !isBrowser(ax.appName) || Date.now() - ax.receivedAt > 1200 ||
          Date.now() - frame.receivedAt > 900 || lastId === frame.meta.frame_id) {
        await sleep(100);
        continue;
      }
      lastId = frame.meta.frame_id;
      const buttons = ax.elements.filter(e => e.role === 'AXButton' && button.test(e.label.trim()));
      let target;
      if (buttons.length === 1 && Date.now() - ax.receivedAt < 500) {
        target = { ...buttons[0], frameId: ax.frameId };
      } else if (!buttons.length) {
        const matches = await detect(frame, ctx.signal);
        const point = matches.length === 1 ? matches[0] : null;
        const stable = point && previous && Math.hypot(point.x - previous.x, point.y - previous.y) < 0.012;
        previous = point;
        if (stable && Date.now() - frame.receivedAt < 850) {
          target = { x: point.x * frame.meta.width, y: point.y * frame.meta.height, frameId: lastId };
        }
      }
      ctx.signal.throwIfAborted();
      if (paused || ctx.latestElements()?.appName !== ax.appName) break;
      if (!target?.frameId) continue;
      ctx.status('acting');
      const result = await ctx.propose('click', { x: Math.round(target.x), y: Math.round(target.y), target_label: 'Skip ad' },
        { frameId: target.frameId, ttlMs: 1000 });
      ctx.usage?.({ instant: true });
      return finish(result.status === 'executed' ? 'Clicked Skip once.' : 'Skip stopped. ' + (result.detail || result.status));
    }
    return finish(paused ? 'Skip cancelled on pause.' : 'No clear Skip ad button appeared in the browser. Nothing clicked.');
  } finally { off?.(); }
}
