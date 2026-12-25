// Gemini provider over REST (v1beta generateContent with function calling).
// Normalized message format used across providers:
//   {role:'user', text} | {role:'assistant', text, calls:[{id,name,args}], raw} | {role:'tool', results:[{id,name,result}]}
export function geminiProvider({ apiKey, model = 'gemini-3.5-flash', baseUrl = 'https://generativelanguage.googleapis.com/v1beta', timeoutMs = 30_000 }) {
  return {
    name: 'gemini',
    defaultModel: model,
    async generate({ system, messages, tools, model: m, signal }) {
      const contents = messages.map((msg) => {
        if (msg.role === 'user') return { role: 'user', parts: [{ text: msg.text || ' ' }] };
        if (msg.role === 'assistant') {
          if (msg.raw) return msg.raw; // echo back unchanged (keeps thought signatures)
          const parts = [];
          if (msg.text) parts.push({ text: msg.text });
          for (const c of msg.calls || []) parts.push({ functionCall: { name: c.name, args: c.args, ...(c.id ? { id: c.id } : {}) } });
          return { role: 'model', parts: parts.length ? parts : [{ text: ' ' }] };
        }
        return { role: 'user', parts: msg.results.map((r) => ({ functionResponse: { name: r.name, ...(r.id ? { id: r.id } : {}), response: { result: r.result } } })) };
      });
      const body = {
        systemInstruction: { parts: [{ text: system }] },
        contents,
        tools: tools.length ? [{ functionDeclarations: tools.map(({ name, description, parameters }) => ({ name, description, parameters })) }] : undefined,
      };
      const reqSignal = signal ? AbortSignal.any([signal, AbortSignal.timeout(timeoutMs)]) : AbortSignal.timeout(timeoutMs);
      const res = await fetch(`${baseUrl}/models/${encodeURIComponent(m || model)}:generateContent`, {
        method: 'POST', signal: reqSignal,
        headers: { 'content-type': 'application/json', 'x-goog-api-key': apiKey },
        body: JSON.stringify(body),
      });
      const json = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(`Gemini API ${res.status}: ${json?.error?.message || res.statusText}`);
      const content = json.candidates?.[0]?.content;
      if (!content) throw new Error(`Gemini returned no content (${json.candidates?.[0]?.finishReason || json.promptFeedback?.blockReason || 'unknown'})`);
      const parts = content.parts || [];
      return {
        text: parts.filter((p) => p.text && !p.thought).map((p) => p.text).join(''),
        calls: parts.filter((p) => p.functionCall).map((p) => ({ id: p.functionCall.id, name: p.functionCall.name, args: p.functionCall.args || {} })),
        raw: content,
      };
    },
  };
}
