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
import { geminiVision, DEFAULT_GEMINI_MODEL } from './gemini-vision.js';
import { anthropicVision, DEFAULT_ANTHROPIC_MODEL } from './anthropic-vision.js';
import { openaiCompatibleVision } from './openai-compatible-vision.js';
import { checkBaseUrl } from './http.js';

const yes = (re) => (m) => re.test(m);
export const PROVIDERS = [
  { id: 'gemini', label: 'Google Gemini', adapter: 'gemini', status: 'implemented', needsKey: true, baseUrl: 'https://generativelanguage.googleapis.com/v1beta', defaultModel: DEFAULT_GEMINI_MODEL,
    vision: yes(/^gemini-/), nativeComputerUse: yes(/computer-use/), structured: true },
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
  { id: 'ollama', label: 'Ollama (this Mac)', adapter: 'openai', status: 'compatible', needsKey: false, baseUrl: 'http://localhost:11434/v1', defaultModel: '', jsonMode: false, local: true,
    vision: yes(/(llava|vision|-vl|qwen.*vl|gemma3|minicpm-v|moondream|bakllava)/i), structured: 'prompted' },
  { id: 'custom', label: 'Custom OpenAI-compatible', adapter: 'openai', status: 'compatible', needsKey: false, baseUrl: '', defaultModel: '', jsonMode: false, customEndpoint: true,
    vision: () => false, structured: 'prompted' },
];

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
    streaming: true,                              // the APIs stream; Zeus uses whole replies per planning step
    nativeComputerUse: Boolean(p.nativeComputerUse?.(model)), // offered by the vendor; NOT used by Zeus yet
    mode: 'vision-adapter',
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
  const baseUrl = checkBaseUrl(cfg.base_url || p.baseUrl || (() => { throw configError(`${p.label}: enter the endpoint URL in Settings › AI`); })());
  const caps = capabilities(p.id, model);
  if (caps.vision === false) throw configError(`${p.label} model "${model}" can't read images, and Zeus needs screenshots. Choose a vision model.`);
  if (caps.vision === 'unknown' && cfg.assume_vision !== true) {
    throw configError(`Zeus can't confirm that "${model}" accepts images. Choose a known vision model, or turn on "This model accepts images" for ${p.label} in Settings › AI.`);
  }
  const common = { apiKey: cfg.api_key || undefined, model, baseUrl, ...deps };
  let adapter;
  if (p.adapter === 'gemini') adapter = geminiVision(common);
  else if (p.adapter === 'anthropic') adapter = anthropicVision(common);
  else adapter = openaiCompatibleVision({ ...common, id: p.id, label: p.label, needsKey: p.needsKey, jsonMode: p.jsonMode });
  return Object.assign(adapter, { providerId: p.id, label: p.label, status: p.status, capabilities: caps });
}

/** Adapter for discovery/connection tests only: no model or vision requirement. */
export function createProbe(cfg, deps = {}) {
  const p = providerById(cfg?.provider);
  if (!p) throw configError(`Unknown AI provider "${String(cfg?.provider).slice(0, 40)}"`);
  if (p.needsKey && !cfg.api_key) throw configError(`${p.label}: no API key saved`);
  const baseUrl = checkBaseUrl(cfg.base_url || p.baseUrl || (() => { throw configError(`${p.label}: enter the endpoint URL`); })());
  const common = { apiKey: cfg.api_key || undefined, model: cfg.model || p.defaultModel || 'probe', baseUrl, ...deps };
  if (p.adapter === 'gemini') return geminiVision(common);
  if (p.adapter === 'anthropic') return anthropicVision(common);
  return openaiCompatibleVision({ ...common, id: p.id, label: p.label, needsKey: p.needsKey, jsonMode: p.jsonMode });
}
