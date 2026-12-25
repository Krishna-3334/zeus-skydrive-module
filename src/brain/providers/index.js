// Provider registry: one place that knows every supported AI provider, how to build its adapter, and what its
// models can do. The vision planner only ever sees the common interface:
//   { name, model, decide({system, prompt, image, mimeType, signal}) -> JSON object, listModels() -> string[] }
// Providers never act on the Mac: they return JSON that the planner turns into action PROPOSALS, which Swift's
// safety gate validates (and may refuse or ask about) before anything happens.
//
// status:
//   implemented       adapter written for that vendor's own API and checked against its current official docs
//   compatible        uses the shared OpenAI-compatible adapter with a preset endpoint; the vendor's API was NOT
//                     checked or exercised separately, so treat it as unverified until a real request succeeds
// Zeus uses "vision adapter" mode for every provider (screenshot + task -> JSON action). Native computer-use tools
// (Anthropic computer use, OpenAI computer-use, Gemini computer-use models) are flagged in capabilities but NOT used yet.
import { codexVision } from './codex.js';
import { geminiVision, DEFAULT_GEMINI_MODEL } from './gemini-vision.js';
import { geminiLive, isGeminiLiveModel } from './gemini-live.js';
import { anthropicVision, DEFAULT_ANTHROPIC_MODEL } from './anthropic-vision.js';
import { openaiCompatibleVision } from './openai-compatible-vision.js';
import { checkBaseUrl } from './http.js';

const yes = (re) => (m) => re.test(m);
export const PROVIDERS = [
  { id: 'codex', label: 'ChatGPT via Codex', adapter: 'codex', status: 'implemented', needsKey: false, baseUrl: '', defaultModel: 'auto',
    vision: yes(/^(auto$|gpt-)/), structured: 'prompted' },
  { id: 'gemini', label: 'Google Gemini', adapter: 'gemini', status: 'implemented', needsKey: true, baseUrl: 'https://generativelanguage.googleapis.com/v1beta', defaultModel: DEFAULT_GEMINI_MODEL,
    vision: yes(/^gemini-/), live: isGeminiLiveModel, liveNamed: yes(/-live(-|$)/), nativeComputerUse: yes(/computer-use/), structured: true },
  { id: 'anthropic', label: 'Anthropic Claude', adapter: 'anthropic', status: 'implemented', needsKey: true, baseUrl: 'https://api.anthropic.com/v1', defaultModel: DEFAULT_ANTHROPIC_MODEL,
    vision: yes(/^claude-/), nativeComputerUse: yes(/^claude-/), structured: 'prompted' },
  { id: 'openai', label: 'OpenAI', adapter: 'openai', status: 'implemented', needsKey: true, baseUrl: 'https://api.openai.com/v1', defaultModel: 'gpt-6.2-astra', jsonMode: true,
    vision: yes(/^(gpt-4o|gpt-4\.1|gpt-5|gpt-6|o3|o4)/), nativeComputerUse: yes(/computer-use/), structured: true },
  { id: 'openrouter', label: 'OpenRouter', adapter: 'openai', status: 'compatible', needsKey: true, baseUrl: 'https://openrouter.ai/api/v1', defaultModel: '', jsonMode: false,
    vision: yes(/(gemini|claude|gpt-4o|gpt-4\.1|gpt-5|gpt-6|vision|-vl|pixtral|llama-4)/i), structured: 'prompted' },
  { id: 'groq', label: 'Groq', adapter: 'openai', status: 'compatible', needsKey: true, baseUrl: 'https://api.groq.com/openai/v1', defaultModel: '', jsonMode: false,
    vision: yes(/(llama-4|vision|-vl)/i), structured: 'prompted' },
  { id: 'xai', label: 'xAI Grok', adapter: 'openai', status: 'compatible', needsKey: true, baseUrl: 'https://api.x.ai/v1', defaultModel: '', jsonMode: false,
    vision: yes(/(vision|grok-4|grok-5)/i), structured: 'prompted' },
  { id: 'deepseek', label: 'DeepSeek', adapter: 'openai', status: 'compatible', needsKey: true, baseUrl: 'https://api.deepseek.com/v1', defaultModel: '', jsonMode: false,
    vision: yes(/(-vl|vision)/i), noVision: yes(/^deepseek-(chat|reasoner|coder)/), structured: 'prompted' },
  { id: 'mistral', label: 'Mistral', adapter: 'openai', status: 'compatible', needsKey: true, baseUrl: 'https://api.mistral.ai/v1', defaultModel: '', jsonMode: false,
    vision: yes(/(pixtral|vision)/i), structured: 'prompted' },
  { id: 'ollama', label: 'Ollama (this Mac)', adapter: 'openai', status: 'compatible', needsKey: false, baseUrl: 'http://localhost:11434/v1', defaultModel: '', jsonMode: true, local: true,
    // Local models are slow to load and to read an image; thinking is turned off because one step needs one short JSON.
    timeoutMs: 180_000, extraBody: { reasoning_effort: 'none', max_tokens: 200 }, compact: true,
    vision: yes(/(llava|vision|-vl|qwen.*vl|qwen3\.5|gemma3|minicpm-v|moondream|bakllava)/i), structured: 'prompted' },
  { id: 'custom', label: 'Custom OpenAI-compatible', adapter: 'openai', status: 'compatible', needsKey: false, baseUrl: '', defaultModel: '', jsonMode: false, customEndpoint: true,
    vision: () => false, structured: 'prompted' },
];

// Reply format for local models, matching COMPACT_PROMPT. Without it qwen3.5:2b leaves out `target`, so the safety gate
// can't tell what a click is for and has to ask every time.
const INT = { type: 'integer' }, STR = { type: 'string' };
const step = (types, props) => ({ type: 'object', properties: { type: { enum: types }, ...props }, required: ['type', ...Object.keys(props)] });
const COMPACT_REPLY = { anyOf: [
  { type: 'object', required: ['action', 'last'], properties: { action: { anyOf: [
    step(['click', 'double_click', 'right_click', 'draw_circle'], { target: { type: 'string', minLength: 1 }, x: INT, y: INT }),
    step(['type_text'], { text: STR }), step(['key_press'], { keys: { type: 'array', items: STR } }), step(['scroll'], { x: INT, y: INT, dy: INT }),
    step(['open_app'], { app: STR }), step(['open_url'], { url: STR }), step(['wait'], { ms: INT }),
  ] }, last: { type: 'boolean' } } }, // action first: the model writes fields in this order, and with `last` first it only talks
  { type: 'object', required: ['say', 'done'], properties: { say: STR, done: { const: true } } },
] };

export const providerById = (id) => PROVIDERS.find((p) => p.id === id);

/**
 * What a model can do. `vision` is true (known image model), false (known text-only) or 'unknown' (not in Zeus's
 * table, e.g. a custom id); the planner needs vision, so 'unknown' needs the user's explicit "accepts images".
 * These are name-based rules, not a live check against the vendor.
 */
export function capabilities(providerId, model) {
  const p = providerById(providerId);
  if (!p || !model) return null;
  const vision = p.noVision?.(model) ? false : p.vision(model) ? true : 'unknown';
  return {
    text: true,
    vision,
    structuredOutput: p.structured,               // true = JSON response mode; 'prompted' = enforced by Zeus's parser
    toolCalling: p.adapter !== 'openai' || p.status === 'implemented' ? true : 'unknown',
    // 'frames': a persistent session fed with separate images. No supported provider here takes encoded video live.
    livePerception: p.live?.(model) ? 'frames' : false,
    streaming: true,                              // the APIs stream; Zeus uses whole replies per planning step
    nativeComputerUse: Boolean(p.nativeComputerUse?.(model)), // offered by the vendor; NOT used by Zeus yet
    mode: p.live?.(model) ? 'live-frames' : 'vision-adapter',
  };
}

export const catalog = () => PROVIDERS.map((p) => ({
  id: p.id, label: p.label, status: p.status, needs_key: p.needsKey, base_url: p.baseUrl, default_model: p.defaultModel,
  local: Boolean(p.local), custom_endpoint: Boolean(p.customEndpoint),
}));

function configError(message) { return Object.assign(new Error(message), { kind: 'config' }); }

/**
 * Validates a provider config from the app and builds the adapter.
 * cfg: { provider, model, api_key?, base_url?, assume_vision? }. Throws a plain explanation when unsupported.
 */
export function createProvider(cfg, deps = {}) {
  const p = providerById(cfg?.provider);
  if (!p) throw configError(`Unknown AI provider "${String(cfg?.provider).slice(0, 40)}"`);
  const model = String(cfg.model || p.defaultModel || '').trim();
  if (!model) throw configError(`${p.label}: choose a model in Settings › AI`);
  if (p.needsKey && !cfg.api_key) throw configError(`${p.label}: no API key saved. Add one in Settings › AI`);
  const baseUrl = p.id === 'codex' ? '' : checkBaseUrl(cfg.base_url || p.baseUrl || (() => { throw configError(`${p.label}: enter the endpoint URL in Settings › AI`); })());
  const caps = capabilities(p.id, model);
  if (caps.vision === false) throw configError(`${p.label} model "${model}" can't read images, and Zeus needs screenshots. Choose a vision model.`);
  if (caps.vision === 'unknown' && cfg.assume_vision !== true) {
    throw configError(`Zeus can't confirm that "${model}" accepts images. Choose a known vision model, or turn on "This model accepts images" for ${p.label} in Settings › AI.`);
  }
  const common = { apiKey: cfg.api_key || undefined, model, baseUrl, ...deps };
  let adapter;
  if (p.liveNamed?.(model) && !p.live(model)) throw configError(`Zeus does not support the live model "${model}". Use gemini-3.8-live, or a model without "live" in its name.`);
  if (p.id === 'codex') adapter = codexVision(common);
  else if (p.live?.(model)) adapter = geminiLive(common);
  else if (p.adapter === 'gemini') adapter = geminiVision(common);
  else if (p.adapter === 'anthropic') adapter = anthropicVision(common);
  else adapter = openaiCompatibleVision({ ...common, id: p.id, label: p.label, needsKey: p.needsKey, jsonMode: p.jsonMode,
    ...(p.compact ? { replySchema: COMPACT_REPLY } : {}), ...(p.timeoutMs ? { timeoutMs: p.timeoutMs } : {}), extraBody: p.extraBody, ...deps });
  if (p.id === 'anthropic' && cfg.fallback === 'codex') {
    const primary = adapter.decide.bind(adapter);
    adapter.decide = async step => {
      try { return await primary(step); }
      catch (error) {
        if (step.signal?.aborted || !['timeout', 'network', 'server', 'rate_limit'].includes(error.kind)) throw error;
        step.onFallback?.();
        return codexVision({ execute: deps.execute }).decide(step);
      }
    };
  }
  return Object.assign(adapter, { providerId: p.id, label: p.label, status: p.status, capabilities: caps, compact: Boolean(p.compact) });
}

/** Adapter for discovery/connection tests only: no model or vision requirement. */
export function createProbe(cfg, deps = {}) {
  const p = providerById(cfg?.provider);
  if (!p) throw configError(`Unknown AI provider "${String(cfg?.provider).slice(0, 40)}"`);
  if (p.needsKey && !cfg.api_key) throw configError(`${p.label}: no API key saved`);
  const baseUrl = p.id === 'codex' ? '' : checkBaseUrl(cfg.base_url || p.baseUrl || (() => { throw configError(`${p.label}: enter the endpoint URL`); })());
  const common = { apiKey: cfg.api_key || undefined, model: cfg.model || p.defaultModel || 'probe', baseUrl, ...deps };
  if (p.id === 'codex') return codexVision(common);
  if (p.adapter === 'gemini') return geminiVision(common);
  if (p.adapter === 'anthropic') return anthropicVision(common);
  return openaiCompatibleVision({ ...common, id: p.id, label: p.label, needsKey: p.needsKey, jsonMode: p.jsonMode });
}
