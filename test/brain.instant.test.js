import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { matchInstant } from '../src/brain/instant.js';
import { visionPlanner, toProposal, formatElementsContext } from '../src/brain/planners/vision.js';
import { validateEnvelope, classifyRisk, PROTOCOL_VERSION } from '../src/brain/protocol.js';

describe('instant local commands (Freefall parity)', () => {
  it('matches deterministic scroll, tab, zoom, press, type, open, and clear commands', () => {
    assert.deepEqual(matchInstant('scroll down')?.params, { dx: 0, dy: 360 });
    assert.deepEqual(matchInstant('scroll up 5 notches')?.params, { dx: 0, dy: -600 });
    assert.deepEqual(matchInstant('please scroll down a lot!')?.params, { dx: 0, dy: 960 });
    assert.deepEqual(matchInstant('next tab')?.params, { keys: ['ctrl', 'tab'] });
    assert.deepEqual(matchInstant('previous tab')?.params, { keys: ['ctrl', 'shift', 'tab'] });
    assert.deepEqual(matchInstant('zoom in')?.params, { keys: ['cmd', '='] });
    assert.deepEqual(matchInstant('zoom out')?.params, { keys: ['cmd', '-'] });
    assert.deepEqual(matchInstant('press cmd+shift+t')?.params, { keys: ['cmd', 'shift', 't'] });
    assert.deepEqual(matchInstant('type "hello world"')?.params, { text: 'hello world' });
    assert.deepEqual(matchInstant('open Safari'), { type: 'open_app', params: { app: 'Safari' }, say: 'Opening Safari.' });
    assert.deepEqual(matchInstant('open youtube in google chrome'), {
      type: 'open_url',
      params: { url: 'https://www.youtube.com', app: 'Google Chrome' },
      say: 'Opening youtube in Google Chrome.',
    });
    assert.deepEqual(matchInstant('go to openai.com'), {
      type: 'open_url',
      params: { url: 'https://openai.com' },
      say: 'Opening openai.com.',
    });
    assert.deepEqual(matchInstant('close Safari'), { type: 'close_app', params: { app: 'Safari' }, say: 'Closing Safari.' });
    assert.deepEqual(matchInstant('new tab')?.params, { keys: ['cmd', 't'] });
    assert.deepEqual(matchInstant('close tab')?.params, { keys: ['cmd', 'w'] });
    assert.deepEqual(matchInstant('copy')?.params, { keys: ['cmd', 'c'] });
    assert.deepEqual(matchInstant('paste')?.params, { keys: ['cmd', 'v'] });
    assert.deepEqual(matchInstant('refresh')?.params, { keys: ['cmd', 'r'] });
    assert.deepEqual(matchInstant('go back')?.params, { keys: ['cmd', '['] });
    assert.equal(matchInstant('clear drawings')?.type, 'clear_annotations');
  });

  it('handles repeat scroll ("again" / "a little more") only within 15s', () => {
    const t0 = 10_000;
    const lastScroll = { at: t0, dx: 0, dy: 360 };
    assert.deepEqual(matchInstant('again', { lastScroll, now: t0 + 3000 })?.params, { dx: 0, dy: 360 });
    assert.deepEqual(matchInstant('a little more', { lastScroll, now: t0 + 5000 })?.params, { dx: 0, dy: 180 });
    assert.equal(matchInstant('again', { lastScroll, now: t0 + 20_000 }), null);
  });

  it('rejects multi-clause or ambiguous requests so the AI handles them', () => {
    assert.equal(matchInstant('open the settings and turn on dark mode'), null);
    assert.equal(matchInstant('type a reply to Anna'), null);
    assert.equal(matchInstant('open a new tab and go to github.com'), null);
    assert.equal(matchInstant('find Jev in Contacts'), null);
  });
});

describe('Skydive actions, protocol, and vision planner upgrades', () => {
  it('validates new Skydive actions, context.elements, session.config, and ai.usage', () => {
    const base = { v: PROTOCOL_VERSION, id: 'msg123456', ts: Date.now(), session: 'sess12345' };
    for (const [type, params] of [
      ['right_click', { x: 100, y: 200, target_label: 'File' }],
      ['drag', { from_x: 10, from_y: 20, x: 300, y: 400 }],
      ['open_app', { app: 'Notes' }],
      ['draw_circle', { x: 500, y: 500, r: 40, label: 'Look here' }],
      ['draw_arrow', { from_x: 100, from_y: 100, x: 400, y: 300, label: 'Click' }],
      ['clear_annotations', {}],
    ]) {
      const env = {
        ...base,
        type: 'action.propose',
        data: {
          action_id: 'act123456', instruction_id: 'ins123456', type, params,
          risk: classifyRisk(type, params), created_at: base.ts, expires_at: base.ts + 10_000,
        },
      };
      assert.equal(validateEnvelope(env, 'b2c'), null, `failed b2c validation for ${type}`);
    }

    assert.equal(validateEnvelope({
      ...base, type: 'context.elements',
      data: { frame_id: 'frm123456', app_name: 'Safari', elements: [{ id: 1, role: 'AXButton', label: 'Search', x: 200, y: 120, w: 80, h: 30 }] },
    }, 'c2b'), null);

    assert.equal(validateEnvelope({
      ...base, type: 'session.config',
      data: { custom_instructions: 'Prefer Safari', model_speed: 'fastest', step_delay_ms: 120, instant_commands: true },
    }, 'c2b'), null);

    assert.equal(validateEnvelope({
      ...base, type: 'ai.usage',
      data: { instruction_id: 'ins123456', prompt_tokens: 100, completion_tokens: 25, total_tokens: 125 },
    }, 'b2c'), null);

    assert.equal(classifyRisk('open_app', { app: 'Terminal' }).requires_confirmation, true);
    assert.equal(classifyRisk('open_app', { app: 'Notes' }).requires_confirmation, false);
    assert.equal(classifyRisk('open_url', { url: 'https://www.youtube.com', app: 'Google Chrome' }).requires_confirmation, false);
    assert.equal(classifyRisk('open_url', { url: 'file:///etc/passwd' }).requires_confirmation, true);
    assert.equal(classifyRisk('close_app', { app: 'Notes' }).requires_confirmation, false);
    assert.equal(classifyRisk('close_app', { app: 'Finder' }).requires_confirmation, true);
    assert.equal(classifyRisk('type_text', { text: 'rm -rf /tmp/test' }).requires_confirmation, true);
    assert.equal(classifyRisk('type_text', { text: 'weather in tokyo' }).requires_confirmation, false);
    assert.equal(classifyRisk('draw_circle', { x: 10, y: 10 }).requires_confirmation, false);
  });

  it('converts new action proposals from 0-1000 coords to frame pixels', () => {
    const frame = { meta: { frame_id: 'f1', width: 1000, height: 800 } };
    assert.deepEqual(toProposal({ type: 'draw_arrow', from_x: 100, from_y: 250, x: 500, y: 500, label: 'Here' }, frame), {
      type: 'draw_arrow',
      params: { from_x: 100, from_y: 200, x: 500, y: 400, label: 'Here' },
    });
    assert.deepEqual(toProposal({ type: 'drag', from_x: 200, from_y: 200, x: 600, y: 500 }, frame), {
      type: 'drag',
      params: { from_x: 200, from_y: 160, x: 600, y: 400 },
    });
    assert.deepEqual(toProposal({ type: 'open_app', app: 'Calculator' }, frame), {
      type: 'open_app',
      params: { app: 'Calculator' },
    });
  });

  it('executes instant commands with zero provider calls and passes AX elements + custom instructions to AI', async () => {
    let providerCalls = 0;
    let capturedPrompt = '';
    let capturedSystem = '';
    const provider = {
      async decide({ system, prompt, onUsage }) {
        providerCalls++;
        capturedSystem = system;
        capturedPrompt = prompt;
        onUsage?.({ prompt_tokens: 50, completion_tokens: 15, total_tokens: 65 });
        return { say: 'Circling button', action: { type: 'draw_circle', x: 500, y: 500, label: 'Click' }, done: false };
      },
    };
    const plan = visionPlanner(provider, { minStepMs: 0, settleMs: 0 });
    const proposed = [];
    const usages = [];
    const frame = { meta: { frame_id: 'frm123456', width: 1000, height: 800 }, image: Buffer.from('jpg'), receivedAt: 10 };

    // 1. Instant command: zero LLM calls
    const res1 = await plan({
      instruction: { id: 'i1', text: 'scroll down' },
      signal: new AbortController().signal,
      latestFrame: () => frame,
      latestElements: () => null,
      sessionConfig: () => ({ custom_instructions: 'Be concise', model_speed: 'fastest', instant_commands: true }),
      status: () => {},
      text: () => {},
      usage: (u) => usages.push(u),
      propose: async (type, params) => { proposed.push({ type, params }); return { status: 'executed' }; },
    });
    assert.equal(providerCalls, 0);
    assert.equal(proposed[0].type, 'scroll');
    assert.equal(usages[0].instant, true);
    assert.match(res1.summary, /Scrolling down/);

    // 2. Model call receives AX elements + custom instructions and reports token usage
    let stepCount = 0;
    const plan2 = visionPlanner({
      async decide(args) {
        stepCount++;
        if (stepCount === 1) return provider.decide(args);
        return { say: 'All done', action: null, done: true, summary: 'Circled Save' };
      },
    }, { minStepMs: 0, settleMs: 0 });
    let frameNow = frame;
    await plan2({
      instruction: { id: 'i2', text: 'show me the save button' },
      signal: new AbortController().signal,
      latestFrame: () => frameNow,
      latestElements: () => ({ frameId: 'frm123456', appName: 'TextEdit', elements: [{ id: 1, role: 'AXButton', label: 'Save', x: 500, y: 400, w: 80, h: 30 }] }),
      sessionConfig: () => ({ custom_instructions: 'Prefer keyboard shortcuts', model_speed: 'fastest', instant_commands: true }),
      status: () => {},
      text: () => {},
      usage: (u) => usages.push(u),
      propose: async (type, params) => {
        proposed.push({ type, params });
        frameNow = { ...frame, receivedAt: Date.now() + 100 };
        return { status: 'executed' };
      },
    });
    assert.match(capturedSystem, /Prefer keyboard shortcuts/);
    assert.match(capturedPrompt, /AXButton "Save" @\(500,500\)/);
    assert.equal(usages.at(-1).total_tokens, 65);
    assert.equal(proposed.at(-1).type, 'draw_circle');
    assert.match(formatElementsContext({ appName: 'Finder', elements: [{ id: 1, role: 'AXButton', label: 'New', x: 100, y: 100, w: 50, h: 20 }] }, frame), /Finder/);
  });

  it('normalizes uppercase keys, guards non-numeric highlight sizes, and truncates CJK text by UTF-8 bytes', () => {
    const frame = { meta: { frame_id: 'f1', width: 1280, height: 800 } };

    // Uppercase keys normalized to protocol-valid lowercase
    const kp = toProposal({ type: 'key_press', keys: ['Cmd', 'Return'] }, frame);
    assert.deepEqual(kp, { type: 'key_press', params: { keys: ['cmd', 'return'] } });
    assert.equal(toProposal({ type: 'key_press', keys: ['NotARealKey'] }, frame), null);

    // Non-numeric highlight w/h fall back to finite pixel sizes instead of NaN/null
    const hl = toProposal({ type: 'highlight', x: 500, y: 500, w: 'wide', h: NaN, label: 'Box' }, frame);
    assert.equal(Number.isFinite(hl.params.w) && hl.params.w > 0, true);
    assert.equal(Number.isFinite(hl.params.h) && hl.params.h > 0, true);

    // CJK text truncated to <= 2000 UTF-8 bytes without invalid envelopes
    const cjk = '漢'.repeat(900); // 2700 UTF-8 bytes
    const tt = toProposal({ type: 'type_text', text: cjk }, frame);
    assert.ok(Buffer.byteLength(tt.params.text, 'utf8') <= 2000);
    assert.equal(validateEnvelope({
      v: PROTOCOL_VERSION, type: 'action.propose', id: 'msg123456', ts: Date.now(), session: 'sess12345',
      data: { action_id: 'act123456', instruction_id: 'ins123456', type: tt.type, params: tt.params, risk: classifyRisk(tt.type, tt.params), created_at: Date.now(), expires_at: Date.now() + 10_000 },
    }, 'b2c'), null);
  });
});

