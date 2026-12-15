// Provider registry. Add a provider by implementing { name, defaultModel, generate({system,messages,tools,model,signal}) }.
import { geminiProvider } from './gemini.js';
import { offlineProvider } from './offline.js';

export function createProvider(env = process.env) {
  const choice = (env.AI_PROVIDER || (env.GEMINI_API_KEY ? 'gemini' : 'offline')).toLowerCase();
  if (choice === 'gemini') {
    if (!env.GEMINI_API_KEY) throw new Error('AI_PROVIDER=gemini requires GEMINI_API_KEY');
    return geminiProvider({ apiKey: env.GEMINI_API_KEY, model: env.GEMINI_MODEL || 'gemini-3.5-flash' });
  }
  if (choice === 'offline') return offlineProvider();
  throw new Error(`Unknown AI_PROVIDER "${choice}" (supported: gemini, offline)`);
}
