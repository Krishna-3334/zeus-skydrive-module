// Instant local commands: deterministic English grammar matched before any model call (~1 ms, 0 tokens).
// Adapted from Freefall's src/freefall/instant.py (MIT License, Copyright (c) 2026 Freefall contributors; see
// THIRD_PARTY_NOTICES.md). Every matched command still passes through ctx.propose -> Swift's safety gate & mode.

const REPEAT_WINDOW_MS = 15_000;
const NOTCH_PX = 120;
const DEFAULT_NOTCHES = 3;
const MAX_NOTCHES = 30;
const MAX_OPEN_CHARS = 80;
const MAX_TYPE_CHARS = 500;

const TASKY = /\b(and|then|in|into|on|onto|to|with|for|from|at|about|after|before|until|so|that|which|if)\b|[,;:!?]/i;
const ARTICLE = /^(a|an|the|my|some|this|that|new)\b/i;
const OPEN_NAME = /^[A-Za-z0-9 ._+()-]+$/;
const POLITE = /^(?:please\s+|hey\s+(?:skydrive|zeus|freefall)[,\s]+|(?:skydrive|zeus|freefall)[,\s]+|can you\s+|could you\s+)+/i;
const SCROLL_RE = /^scroll\s+(up|down)(?:\s+(?:by\s+)?(\d{1,3})(?:\s+(?:times|notches|steps|lines))?|\s+(a\s+(?:little\s+)?bit|a\s+little|a\s+lot|more))?$/i;
const TAB_RE = /^(?:(?:go|switch)\s+to\s+)?(?:the\s+)?(next|previous|prev)\s+tab$/i;
const NEW_TAB_RE = /^(?:open\s+(?:a\s+)?)?new\s+tab$/i;
const CLOSE_TAB_RE = /^close\s+(?:this\s+|the\s+)?tab$/i;
const NAV_RE = /^(?:go\s+(back|forward)|(?:refresh|reload)(?:\s+(?:the\s+)?page)?)$/i;
const CLIP_RE = /^(copy|paste)(?:\s+(?:that|this|it))?$/i;
const ZOOM_RE = /^zoom\s+(in|out)$/i;
const OPEN_IN_RE = /^(?:open|go\s+to|visit)\s+([^\s]+(?:\.[^\s]+)?)(?:\s+in\s+([A-Za-z0-9 ._+()-]+))?$/i;

// Only when the web is named: a plain "search for x" could mean the app in front.
const WEB_SEARCH_RE = /^(?:google|search\s+(google|youtube|the\s+web|online)\s+for)\s+(.+?)(?:\s+(?:in|using)\s+(chrome|google chrome|safari|firefox|arc|brave|edge))?$/i;

const KNOWN_SITES = {
  youtube: 'https://www.youtube.com',
  google: 'https://www.google.com',
  gmail: 'https://mail.google.com',
  github: 'https://github.com',
  chatgpt: 'https://chatgpt.com',
  reddit: 'https://www.reddit.com',
  wikipedia: 'https://www.wikipedia.org',
  linkedin: 'https://www.linkedin.com',
  netflix: 'https://www.netflix.com',
  amazon: 'https://www.amazon.com',
};
const BROWSER_ALIASES = {
  chrome: 'Google Chrome',
  'google chrome': 'Google Chrome',
  safari: 'Safari',
  firefox: 'Firefox',
  arc: 'Arc',
  brave: 'Brave Browser',
  'brave browser': 'Brave Browser',
  edge: 'Microsoft Edge',
  'microsoft edge': 'Microsoft Edge',
};

function resolveSiteUrl(raw) {
  const s = String(raw || '').trim();
  const low = s.toLowerCase();
  if (KNOWN_SITES[low]) return KNOWN_SITES[low];
  if (/^https?:\/\/[^\s]+$/i.test(s)) return s;
  if (/^[a-z0-9-]+(?:\.[a-z0-9-]+)+(?:\/[^\s]*)?$/i.test(s) && !/\.(?:app|txt|md|json|js|py|swift|pdf|png|jpg)$/i.test(s)) {
    return `https://${s}`;
  }
  return null;
}
const CLEAR_RE = /^(?:clear|hide|remove|erase)\s+(?:all\s+)?(?:drawings?|annotations?|highlights?|circles?|arrows?|overlay)$/i;
const REPEAT_RE = /^(?:(again|once\s+more|one\s+more\s+time|keep\s+going|keep\s+scrolling|scroll\s+more|more)|((?:a\s+)?(?:little|tiny|bit|wee)(?:\s+bit)?\s+more))$/i;

const KEY_ALIASES = {
  command: 'cmd', command_l: 'cmd', cmd: 'cmd',
  control: 'ctrl', ctrl: 'ctrl',
  option: 'alt', alt: 'alt',
  shift: 'shift',
  fn: 'fn',
  enter: 'return', return: 'return',
  esc: 'escape', escape: 'escape',
  del: 'delete', delete: 'delete', backspace: 'backspace',
  spacebar: 'space', space: 'space',
  tab: 'tab',
  up: 'up', down: 'down', left: 'left', right: 'right',
  home: 'home', end: 'end', pageup: 'pageup', pagedown: 'pagedown',
  plus: '=', equals: '=', minus: '-',
};
const NAMED_KEYS = new Set([
  'cmd', 'ctrl', 'alt', 'shift', 'fn', 'return', 'escape', 'delete', 'backspace', 'space', 'tab',
  'up', 'down', 'left', 'right', 'home', 'end', 'pageup', 'pagedown',
  'f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8', 'f9', 'f10', 'f11', 'f12',
]);
const SINGLE_CHAR_KEY = /^[a-z0-9=+\-[\];',./`\\]$/;

export function parseKeyChord(raw) {
  const words = String(raw || '').trim().toLowerCase().replace(/\+/g, ' ').split(/\s+/).filter(Boolean);
  if (!words.length || words.length > 5) return null;
  const out = [];
  for (const w of words) {
    const mapped = KEY_ALIASES[w] || w;
    if (!NAMED_KEYS.has(mapped) && !SINGLE_CHAR_KEY.test(mapped)) return null;
    out.push(mapped);
  }
  return out;
}

function clean(text) {
  return String(text || '')
    .trim()
    .replace(/’/g, "'")
    .replace(POLITE, '')
    .replace(/\s+please$/i, '')
    .replace(/[ .!]+$/, '')
    .trim();
}

function unquote(s) {
  const t = s.trim();
  if (t.length >= 2 && ((t[0] === '"' && t.at(-1) === '"') || (t[0] === "'" && t.at(-1) === "'") || (t[0] === '“' && t.at(-1) === '”'))) {
    return t.slice(1, -1);
  }
  return null;
}

/**
 * Match a simple, unambiguous user utterance to an instant local proposal.
 * Returns null if the utterance should go to the AI model instead.
 */
export function matchInstant(text, { lastScroll = null, now = Date.now() } = {}) {
  if (typeof text !== 'string' || text.trim().includes('\n') || text.length > MAX_TYPE_CHARS + 24) return null;
  const s = clean(text);
  if (!s) return null;
  const low = s.toLowerCase();
  const sp = s.indexOf(' ');
  const verb = (sp === -1 ? s : s.slice(0, sp)).toLowerCase();
  const rest = sp === -1 ? '' : s.slice(sp + 1).trim();

  if (CLEAR_RE.test(low)) {
    return { type: 'clear_annotations', params: {}, say: 'Cleared overlay drawings.' };
  }

  if (verb === 'type' && rest) {
    const q = unquote(rest);
    const body = q !== null ? q : rest;
    if (q === null && (ARTICLE.test(body) || TASKY.test(body))) return null;
    if (!body || body.length > MAX_TYPE_CHARS || /[\r\n]/.test(body)) return null;
    return { type: 'type_text', params: { text: body }, say: `Typing "${body.slice(0, 40)}".` };
  }

  if (NEW_TAB_RE.test(low)) return { type: 'key_press', params: { keys: ['cmd', 't'] }, say: 'Opening a new tab.' };
  if (CLOSE_TAB_RE.test(low)) return { type: 'key_press', params: { keys: ['cmd', 'w'] }, say: 'Closing tab.' };
  const nm = low.match(NAV_RE);
  if (nm) {
    if (nm[1] === 'back') return { type: 'key_press', params: { keys: ['cmd', '['] }, say: 'Going back.' };
    if (nm[1] === 'forward') return { type: 'key_press', params: { keys: ['cmd', ']'] }, say: 'Going forward.' };
    return { type: 'key_press', params: { keys: ['cmd', 'r'] }, say: 'Refreshing.' };
  }
  const cm = low.match(CLIP_RE);
  if (cm) {
    return cm[1] === 'copy'
      ? { type: 'key_press', params: { keys: ['cmd', 'c'] }, say: 'Copied.' }
      : { type: 'key_press', params: { keys: ['cmd', 'v'] }, say: 'Pasted.' };
  }

  const ws = s.match(WEB_SEARCH_RE);
  if (ws) {
    const q = unquote(ws[2]);
    const what = q ?? ws[2];
    if (q === null && /\b(?:and|then)\b|[;\n]/i.test(what)) return null; // may hold a second request
    const base = /youtube/i.test(ws[1] || '') ? 'https://www.youtube.com/results?search_query=' : 'https://www.google.com/search?q=';
    const app = ws[3] && BROWSER_ALIASES[ws[3].toLowerCase()];
    return { type: 'open_url', params: { url: base + encodeURIComponent(what), ...(app && { app }) }, say: `Searching ${/youtube/i.test(ws[1] || '') ? 'YouTube' : 'Google'} for "${what.slice(0, 60)}".` };
  }

  const om = s.match(OPEN_IN_RE);
  if (om) {
    const url = resolveSiteUrl(om[1]);
    if (url) {
      const rawApp = om[2]?.trim();
      const app = rawApp ? (BROWSER_ALIASES[rawApp.toLowerCase()] || rawApp) : undefined;
      if (!app || (OPEN_NAME.test(app) && !TASKY.test(app))) {
        return {
          type: 'open_url',
          params: app ? { url, app } : { url },
          say: app ? `Opening ${om[1]} in ${app}.` : `Opening ${om[1]}.`,
        };
      }
    }
  }

  if ((verb === 'open' || verb === 'close' || verb === 'quit') && rest) {
    if (/\bfolder\b|\btab\b|\bwindow\b/i.test(rest) || ARTICLE.test(rest)) return null;
    const name = rest.replace(/\s+(app|application)$/i, '').trim();
    if (!name || name.length > MAX_OPEN_CHARS || name.split(/\s+/).length > 4 || !OPEN_NAME.test(name) || ARTICLE.test(name) || TASKY.test(name)) {
      return null;
    }
    if (['tab', 'window', 'it', 'this', 'that', 'up', 'a new tab', 'new tab'].includes(name.toLowerCase())) return null;
    const app = BROWSER_ALIASES[name.toLowerCase()] || name;
    if (verb === 'open') return { type: 'open_app', params: { app }, say: `Opening ${name}.` };
    return { type: 'close_app', params: { app }, say: `Closing ${name}.` };
  }

  const sm = low.match(SCROLL_RE);
  if (sm) {
    const sign = sm[1] === 'down' ? 1 : -1;
    let notches = DEFAULT_NOTCHES;
    if (sm[2]) {
      notches = Number.parseInt(sm[2], 10);
      if (!(notches >= 1 && notches <= MAX_NOTCHES)) return null;
    } else if (sm[3]) {
      const w = sm[3];
      notches = w.includes('lot') ? 8 : w === 'more' ? DEFAULT_NOTCHES : 1;
    }
    return { type: 'scroll', params: { dx: 0, dy: sign * notches * NOTCH_PX }, say: `Scrolling ${sm[1]}.` };
  }

  const tm = low.match(TAB_RE);
  if (tm) {
    const keys = tm[1] === 'next' ? ['ctrl', 'tab'] : ['ctrl', 'shift', 'tab'];
    return { type: 'key_press', params: { keys }, say: `${tm[1] === 'next' ? 'Next' : 'Previous'} tab.` };
  }

  const zm = low.match(ZOOM_RE);
  if (zm) {
    const keys = zm[1] === 'in' ? ['cmd', '='] : ['cmd', '-'];
    return { type: 'key_press', params: { keys }, say: `Zooming ${zm[1]}.` };
  }

  if (verb === 'press' && rest) {
    const chord = rest.replace(/^the\s+/i, '').replace(/\s+(keys?)$/i, '').trim();
    const keys = parseKeyChord(chord);
    if (!keys) return null;
    return { type: 'key_press', params: { keys }, say: `Pressing ${keys.join('+')}.` };
  }

  const rm = low.match(REPEAT_RE);
  if (rm && lastScroll && now - lastScroll.at >= 0 && now - lastScroll.at <= REPEAT_WINDOW_MS && (lastScroll.dx || lastScroll.dy)) {
    const k = rm[2] ? 0.5 : 1.0;
    const scale = (v) => (v ? Math.trunc(Math.sign(v) * Math.max(40, Math.round(Math.abs(v) * k))) : 0);
    return { type: 'scroll', params: { dx: scale(lastScroll.dx), dy: scale(lastScroll.dy) }, say: rm[2] ? 'Scrolling a little more.' : 'Scrolling again.' };
  }

  return null;
}
