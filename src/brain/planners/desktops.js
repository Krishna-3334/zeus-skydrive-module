import { fileURLToPath } from 'node:url';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const run = promisify(execFile);
export const desktopRequest = /^(?:please\s+)?(?:switch|slide|go|move)(?:\s+over)?\s+to\s+(?:the\s+)?desktop\s*(\d{1,2}|one|two|three|four|five|six|seven|eight|nine)[.!?]?$/i;

// Read only. macOS may lag during animations or omit inactive displays.
export async function readSpaces(signal) {
  const helper = fileURLToPath(new URL('../../../macos/SkydriveBridge/build/read-spaces', import.meta.url));
  const { stdout } = await run(helper, [], { signal, timeout: 1500 });
  const displays = JSON.parse(stdout).filter(m => m.Spaces?.length);
  if (displays.length !== 1) return null;
  const m = displays[0];
  const ids = m.Spaces.map(s => s.ManagedSpaceID);
  const index = ids.indexOf(m['Current Space']?.ManagedSpaceID);
  if (index < 0 || !ids.every(Number.isSafeInteger) || new Set(ids).size !== ids.length) return null;
  return { index, ids, desktops: m.Spaces.filter(s => s.type === 0).map(s => s.ManagedSpaceID) };
}

export async function switchDesktop(ctx, number, sleep, read = readSpaces) {
  const n = Number(number) || 'zero one two three four five six seven eight nine'.split(' ').indexOf(number.toLowerCase());
  const finish = summary => { ctx.text(summary + '\n'); return { summary }; };
  const snapshot = async () => {
    ctx.signal.throwIfAborted();
    try { return await read(ctx.signal); }
    catch { ctx.signal.throwIfAborted(); return null; }
  };
  const start = await snapshot();
  if (!start) return finish('Cannot determine the active desktop on this display. No shortcut sent.');
  const target = start.ids.indexOf(start.desktops[n - 1]);
  if (target < 0) return finish('Desktop ' + n + ' is unavailable.');
  if (target === start.index) return finish('Already on Desktop ' + n + '.');
  const direction = Math.sign(target - start.index);
  for (let i = start.index; i !== target; i += direction) {
    ctx.signal.throwIfAborted();
    ctx.status('acting');
    const result = await ctx.propose('key_press', { keys: ['ctrl', direction > 0 ? 'right' : 'left'] }, {});
    ctx.usage?.({ instant: true });
    if (result.status !== 'executed') return finish('Desktop switch stopped. ' + (result.detail || result.status));
    ctx.status('verifying');
    let moved = false;
    for (let poll = 0; poll < 8; poll++) {
      await sleep(poll ? 200 : 550);
      const next = await snapshot();
      if (!next || next.ids.join() !== start.ids.join()) break;
      if (next.index === i + direction) { moved = true; break; }
      if (next.index !== i) break;
    }
    if (!moved) return finish('Could not verify the switch. Check the Control + Arrow shortcuts in Mission Control settings.');
  }
  return finish('Switched to Desktop ' + n + '.');
}
