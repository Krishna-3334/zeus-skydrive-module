import { skipAd, skipRequest } from './skip-ad.js';
// Local command planner. NOT AI: a fixed English grammar plus the Accessibility labels of the front app.
// Nothing leaves the Mac and no key is needed. It only PROPOSES actions; Swift's gate still validates, asks or refuses.
// Requests it does not understand are refused with an explanation, never guessed.
import { desktopRequest, switchDesktop } from './desktops.js';
import { matchInstant } from '../instant.js';

export const LOCAL_PLANNER_NAME = 'local';

export const HELP = `I'm running simple commands on this Mac, without AI. Try:
• open Notes · close Notes · open github.com in Safari · search the web for tides
• click button "Save" · click link "Help"
• click Save · double click Report · right click Desktop
• show me Save (points at it, doesn't click)
• type "hello" · press cmd+n · scroll down · copy · paste · new tab
• what's on my screen
Join steps with "then": open TextEdit then press cmd+n then type "hello"
For free-form requests, choose an AI provider in Settings › AI.`;

const CLICK = /^(double[\s-]?click|right[\s-]?click|click|tap)\s+(?:on\s+)?(?:the\s+)?(.+)$/i;
const POINT = /^(?:show\s+me|point\s+(?:to|at)|where\s+is|where's|find|circle|highlight)\s+(?:the\s+)?(.+?)$/i;
const SCREEN = /^(?:what(?:'s|\s+is)\s+on\s+(?:my|the)\s+screen|what\s+(?:do|can)\s+you\s+see|describe\s+(?:my|the)\s+screen|list\s+(?:the\s+)?(?:buttons|elements|controls))$/i;
const KEYBOARD = new Set(['type_text', 'key_press']);

const strip = (s) => s.trim().replace(/[?.!]+$/, '').trim();
const unquote = (s) => s.trim().replace(/^["“'](.*)["”']$/, '$1').trim();
// \p{Cf}: invisible marks; WhatsApp's name starts with one.
const norm = (s) => String(s || '').toLowerCase().replace(/\p{Cf}/gu, '').replace(/…|\.{3}/g, '').replace(/\s+/g, ' ').trim();

const BROWSER = /\b(chrome|chromium|safari|firefox|arc|brave|edge|opera|vivaldi|orion|duckduckgo|browser)\b/;
const ANY_BROWSER = 'a web browser'; // a page opened without naming the browser

/** Whether `front` is the app that was opened. "Visual Studio Code" shows up as "Code", "word" as "Microsoft Word". */
export function isFront(front, wanted) {
  const a = norm(front), b = norm(wanted);
  if (!a || !b) return false;
  if (wanted === ANY_BROWSER) return BROWSER.test(a);
  return a === b || a.endsWith(' ' + b) || b.endsWith(' ' + a);
}

/** Splits on "then" / "and then" outside double quotes. */
function splitSteps(text) {
  const quoted = [];
  const masked = text.replace(/"[^"]*"|“[^”]*”/g, (q) => `\u0001${quoted.push(q) - 1}\u0001`);
  return masked.split(/\s*,?\s*\b(?:and\s+)?then\b\s*/i).map((p) => p.replace(/\u0001(\d+)\u0001/g, (_, i) => quoted[i]).trim()).filter(Boolean);
}

function parseStep(raw, lastScroll) {
  const s = strip(raw.replace(/’/g, "'").replace(/^please\s+/i, ''));
  if (/^(help|what can you do)$/i.test(s)) return { kind: 'help' };
  if (SCREEN.test(s)) return { kind: 'screen' };
  const c = s.match(CLICK);
  if (c) {
    const v = c[1].toLowerCase();
    // Opensky-style role filtering, scoped to the current native AX snapshot.
    const named = c[2].match(/^(button|link|checkbox|text field|menu item)\s+["“]([^"”]+)["”]$/i);
    const roles = { button: 'AXButton', link: 'AXLink', checkbox: 'AXCheckBox', 'text field': 'AXTextField', 'menu item': 'AXMenuItem' };
    return { kind: 'target', ...(named ? { role: roles[named[1].toLowerCase()] } : {}), type: v.startsWith('double') ? 'double_click' : v.startsWith('right') ? 'right_click' : 'click', label: named ? named[2] : unquote(c[2]) };
  }
  // The raw text, so punctuation inside typed quotes is kept.
  const instant = matchInstant(raw, { lastScroll });
  if (instant) return { kind: 'instant', ...instant };
  const p = s.match(POINT);
  if (p) return { kind: 'target', type: 'draw_circle', label: unquote(p[1]) };
  return null;
}

/** All steps, or null when any step is not understood (then nothing runs). */
export function parseLocal(text, lastScroll = null) {
  const parts = splitSteps(String(text || ''));
  if (!parts.length || parts.length > 10) return null;
  const steps = parts.map((p) => parseStep(p, lastScroll));
  if (!steps.every(Boolean)) return null;
  // Chrome can discard synthetic omnibox input. Only fold an explicit new-tab
  // navigation with Return, and preserve the URL safety gate.
  const [app, tab, focus, input, submit] = steps;
  if (steps.length === 5 && app.type === 'open_app' && app.params.app === 'Google Chrome'
      && tab.type === 'key_press' && tab.params.keys.join('+') === 'cmd+t'
      && focus.type === 'key_press' && focus.params.keys.join('+') === 'cmd+l'
      && input.type === 'type_text' && /^https?:\/\/\S+$/i.test(input.params.text)
      && submit.type === 'key_press' && ['return', 'enter'].includes(submit.params.keys.join('+'))) {
    const nav = parseStep('open ' + input.params.text + ' in Chrome', lastScroll);
    if (nav?.type === 'open_url' && nav.params.url === input.params.text) return [nav];
  }
  return steps;
}

/** Exact label first, then label prefix. More than one match is returned as such: the caller must not guess. */
export function findTargets(elements, label) {
  const want = norm(label);
  if (!want) return [];
  const exact = elements.filter((e) => norm(e.label) === want);
  return exact.length ? exact : elements.filter((e) => norm(e.label).startsWith(want));
}

/**
 * `handOver(ctx, done)`: set when an AI planner stands behind this one. Whatever the grammar or the Accessibility labels
 * can't settle goes to the AI, with the list of steps already done, so nothing is done twice. Declined steps never do.
 */
export function localPlanner({ readSpaces, waitMs = 6000, frontWaitMs = waitMs, maxLabelAgeMs = 5000, pollMs = 50, settleMs = 400, handOver = null, lastScroll, onScroll } = {}) {
  let ownScroll = null;
  return async function plan(ctx) {
    const done = [];
    const delay = ctx.sessionConfig?.().step_delay_ms ?? settleMs;
    const recent = ctx.recent;
    const reference = recent?.point;
    if (recent) delete recent.point; // only the immediately following command may reuse it
    const follow = /^(?:please )?(?:click|tap)(?: on)? (?:it|that|that one)[.!?]*$/i.test(ctx.instruction.text.trim());
    const sleep = (ms) => new Promise((resolve, reject) => {
      if (ctx.signal.aborted) return reject(ctx.signal.reason);
      const onAbort = () => { clearTimeout(t); reject(ctx.signal.reason); };
      const t = setTimeout(() => { ctx.signal.removeEventListener('abort', onAbort); resolve(); }, ms);
      ctx.signal.addEventListener('abort', onAbort, { once: true });
    });
    /** The newest element list received after `after` that satisfies `ok`, or null after waitMs. */
    const elementsAfter = async (after, ok = (e) => e.elements?.length > 0, wait = waitMs) => {
      const valid = e => e && e.receivedAt > after && Date.now() - e.receivedAt < maxLabelAgeMs && ok(e);
      if (ctx.observe) {
        ctx.signal.throwIfAborted();
        const first = ctx.latestElements();
        if (valid(first)) return first;
        return new Promise((resolve, reject) => {
          const finish = e => {
            off(); clearTimeout(timer);
            ctx.signal.removeEventListener('abort', abort);
            if (ctx.signal.aborted) reject(ctx.signal.reason);
            else resolve(e);
          };
          const abort = () => finish(null);
          const timer = setTimeout(abort, wait);
          const off = ctx.observe({ onElements(e) { if (valid(e)) finish(e); } });
          ctx.signal.addEventListener('abort', abort, { once: true });
        });
      }
      const end = Date.now() + wait;
      for (;;) {
        const e = ctx.latestElements();
        if (valid(e)) return e;
        if (Date.now() >= end) return null;
        await sleep(pollMs);
      }
    };
    const say = (s) => ctx.text(s + '\n');

    if (skipRequest.test(ctx.instruction.text.trim())) return skipAd(ctx, sleep, app => isFront(app, ANY_BROWSER));
    const desktop = desktopRequest.exec(ctx.instruction.text.trim());
    if (desktop) return switchDesktop(ctx, desktop[1], sleep, readSpaces);
    const steps = parseLocal(ctx.instruction.text, recent ? recent.scroll : lastScroll ? lastScroll() : ownScroll);
    if (follow && reference) {
      const current = ctx.latestElements();
      const matches = current?.elements?.filter(e => e.label === reference.label && e.role === reference.role) ?? [];
      if (Date.now() - reference.at > 15000 || current?.appName !== reference.app ||
          !(Date.now() - current?.receivedAt < 1200) || matches.length !== 1 ||
          Math.hypot(matches[0].x - reference.x, matches[0].y - reference.y) > 12) {
        say('The control changed or is no longer clear. Please name it again.');
        return { summary: 'stopped: target changed' };
      }
      const el = matches[0];
      ctx.status('acting');
      const r = await ctx.propose('click', { x: el.x, y: el.y, target_label: el.label }, { frameId: current.frameId, ttlMs: 1500 });
      ctx.usage?.({ instant: true });
      const summary = r.status === 'executed' ? 'Clicked ' + el.label : 'stopped: ' + r.status;
      say(summary);
      return { summary };
    }
    if (handOver && (!steps || steps.some((s) => s.kind === 'help' || s.kind === 'screen'))) return handOver(ctx, done);
    if (!steps) {
      say(`I didn't understand that, so I did nothing.\n${HELP}`);
      return { summary: 'not understood (no AI connected)' };
    }

    let lastActionAt = -1;
    let mustBeFront = null; // the app the previous step opened: keystrokes wait until it is really in front
    for (const [i, step] of steps.entries()) {
      const n = steps.length > 1 ? `Step ${i + 1} of ${steps.length}: ` : '';
      if (step.kind === 'help') { say(HELP); continue; }

      if (mustBeFront && (step.kind === 'target' || KEYBOARD.has(step.type))) {
        ctx.status('verifying');
        const front = await elementsAfter(lastActionAt, (e) => isFront(e.appName, mustBeFront), frontWaitMs);
        if (!front && handOver) return handOver(ctx, done);
        if (!front) {
          const now = ctx.latestElements()?.appName;
          say(`${n}I couldn't confirm that ${mustBeFront} is in front${now ? ` (${now} is)` : ''}, so I stopped before clicking or typing.`);
          return { summary: `stopped: ${mustBeFront} not confirmed in front` };
        }
      }

      let type = step.type, params = { ...step.params }, frameId, point;
      if (step.kind === 'screen' || step.kind === 'target') {
        ctx.status('observing');
        const seen = await elementsAfter(lastActionAt, undefined, lastActionAt > 0 ? Math.max(waitMs, frontWaitMs / 3) : waitMs);
        if (!seen && handOver) return handOver(ctx, done);
        if (!seen) {
          const app = ctx.latestElements()?.appName;
          if (app) { // Skydrive's permissions work: it is this app that gave no control names
            say(`${n}${app} is in front, but it isn't telling macOS what its controls are, so I can't click by name. Keys still work, for example "press cmd+n". Quitting and reopening ${app} may help.`);
            return { summary: `stopped: ${app} shares no controls` };
          }
          say(`${n}I can't read the front app's controls. Allow Screen Recording and Accessibility for Zeus Skydrive, and click the app you want first.`);
          return { summary: 'stopped: no screen information' };
        }
        const labels = seen.elements.filter((e) => e.label);
        if (step.kind === 'screen') {
          say(`${n}In front: ${seen.appName || 'unknown app'}. I can see:\n${labels.slice(0, 25).map((e) => `• ${e.label} (${e.role.replace(/^AX/, '')})`).join('\n')}`);
          continue;
        }
        const found = step.role
          ? labels.filter(e => e.role === step.role && norm(e.label) === norm(step.label))
          : findTargets(labels, step.label);
        if (!step.role && found.length !== 1 && handOver) return handOver(ctx, done);
        if (found.length !== 1) {
          say(found.length
            ? `${n}I found ${found.length} things matching "${step.label}": ${found.slice(0, 5).map((e) => `${e.label} (${e.role.replace(/^AX/, '')})`).join(', ')}. I didn't pick one for you.`
            : `${n}I can't find "${step.label}" in ${seen.appName || 'the front app'}. Say "what's on my screen" to see what I can reach.`);
          return { summary: found.length ? 'stopped: more than one match' : 'stopped: not found' };
        }
        const el = found[0];
        frameId = seen.frameId;
        if (type === 'draw_circle' && seen.appName && i === steps.length - 1) {
          point = { app: seen.appName, role: el.role, label: el.label, x: el.x, y: el.y, at: Date.now() };
        }
        params = type === 'draw_circle' ? { x: el.x, y: el.y, label: el.label } : { x: el.x, y: el.y, target_label: el.label };
        say(`${n}${type === 'draw_circle' ? `Here is ${el.label}.` : `${type.replace('_', ' ')} on ${el.label}.`}`);
      } else {
        if (type === 'scroll') {
          const f = ctx.latestFrame();
          params.x = Math.round((f?.meta?.width || 1280) / 2); params.y = Math.round((f?.meta?.height || 800) / 2);
          frameId = f?.meta?.frame_id;
        }
        say(n + step.say);
      }

      ctx.status('acting');
      const startedAt = Date.now();
      const r = await ctx.propose(type, params, frameId ? { frameId } : {});
      if (step.kind === 'instant') ctx.usage?.({ instant: true });
      if (r.status !== 'executed') {
        say(`Stopped: that step was ${r.status}${r.detail ? ` (${r.detail})` : ''}.`);
        return { summary: `stopped: ${r.status}` };
      }
      if (point && recent) recent.point = point;
      if (type === 'scroll') {
        const scroll = { at: Date.now(), dx: params.dx || 0, dy: params.dy || 0 };
        if (recent) recent.scroll = scroll;
        else { ownScroll = scroll; onScroll?.(params); }
      }
      done.push(`${type} ${JSON.stringify(params).slice(0, 160)} -> executed`);
      lastActionAt = startedAt;
      if (type === 'open_app') mustBeFront = params.app;
      else if (type === 'open_url') mustBeFront = params.app || ANY_BROWSER;
      if (i < steps.length - 1) {
        const next = steps[i + 1];
        // A fresh Accessibility update already gates the next target or app.
        const verifiedNext = next.kind === 'target' || (mustBeFront && KEYBOARD.has(next.type));
        if (!verifiedNext) await sleep(delay);
        else lastActionAt = Date.now();
      }
    }
    return { summary: steps.length === 1 && steps[0].say ? `${steps[0].say} (executed)` : 'Done' };
  };
}
