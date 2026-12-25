// Gemini Live session (REAL AI; streams the screen to Google while a request runs). One WebSocket stays open across all
// decisions of a request and receives a continuous stream of JPEG frames. This is NOT encoded video: the Live API takes
// "individual images ... max 1 frame per second".
// Checked against ai.google.dev (Live API: WebSocket guide, capabilities, tools, session management) on 2026-12-24.
// NOT exercised against Google's servers. Points taken from the docs that a real connection still has to confirm:
//   - setup.generationConfig.responseModalities (the guide also shows it directly under setup)
//   - turnCoverage: by default a turn holds only "activity", so frames sent between turns need the ALL_VIDEO setting
//   - native-audio models answer only with AUDIO; the spoken words are read from outputTranscription, the audio dropped
//   - audio+video sessions end after 2 minutes unless contextWindowCompression is on
// The documented way to authenticate this socket is `?key=` in the wss URL, so unlike the HTTP adapters the key is in the
// (encrypted) URL. The URL is never logged or put in an error.
// Session resumption is left off on purpose: it would keep the screen context on Google's side for up to 2 hours.
import WebSocket from 'ws';
import { b64, checkBaseUrl, makeRedactor } from './http.js';

/** Only the model whose documented behaviour (blocking function calls, no thinking level) this adapter follows. */
export const isGeminiLiveModel = (m) => /^gemini-3\.8-live$/.test(String(m));

export const LIVE_TOOLS = [{
  functionDeclarations: [
    {
      name: 'mac_action', behavior: 'BLOCKING',
      description: 'Propose ONE action on the Mac. The app checks it and may ask the user or refuse. Returns the result after the screen has been updated.',
      parameters: {
        type: 'OBJECT', required: ['type'],
        properties: {
          type: { type: 'STRING', enum: ['click', 'double_click', 'right_click', 'drag', 'scroll', 'type_text', 'key_press', 'open_app', 'close_app', 'open_url', 'wait', 'explain', 'highlight', 'draw_circle', 'draw_arrow', 'clear_annotations'] },
          x: { type: 'NUMBER' }, y: { type: 'NUMBER' }, from_x: { type: 'NUMBER' }, from_y: { type: 'NUMBER' },
          w: { type: 'NUMBER' }, h: { type: 'NUMBER' }, r: { type: 'NUMBER' }, dx: { type: 'NUMBER' }, dy: { type: 'NUMBER' }, ms: { type: 'NUMBER' },
          target: { type: 'STRING' }, label: { type: 'STRING' }, text: { type: 'STRING' }, app: { type: 'STRING' }, url: { type: 'STRING' },
          keys: { type: 'ARRAY', items: { type: 'STRING' } },
        },
      },
    },
    {
      name: 'finish', behavior: 'BLOCKING', description: 'Call when the request is finished, impossible, or needs an answer from the user.',
      parameters: { type: 'OBJECT', required: ['summary'], properties: { summary: { type: 'STRING' } } },
    },
  ],
}];

export function geminiLive({ apiKey, model, baseUrl = 'https://generativelanguage.googleapis.com/v1beta', WebSocketImpl = WebSocket, connectTimeoutMs = 10_000 } = {}) {
  if (typeof apiKey !== 'string' || apiKey.length < 10) throw new Error('Gemini API key missing');
  const redact = makeRedactor(apiKey);
  const u = new URL(checkBaseUrl(baseUrl)); // https, or http to this Mac only
  const version = u.pathname.split('/').filter(Boolean).at(-1) || 'v1beta';
  const url = `${u.protocol === 'http:' ? 'ws' : 'wss'}://${u.host}/ws/google.ai.generativelanguage.${version}.GenerativeService.BidiGenerateContent?key=${encodeURIComponent(apiKey)}`;

  return {
    name: 'gemini-live', model,
    stream: { kind: 'frames', encodedVideo: false, maxFps: 1 },
    /** Opens a session. Resolves once the server accepted the setup. Events: call, cancel, text, turn_end, goaway, usage, closed. */
    connect({ system, signal, onEvent }) {
      return new Promise((resolve, reject) => {
        if (signal?.aborted) return reject(signal.reason);
        const ws = new WebSocketImpl(url, { perMessageDeflate: false, handshakeTimeout: connectTimeoutMs, maxPayload: 16 * 1024 * 1024 });
        let ready = false, over = false;
        const post = (m) => { if (!over && ws.readyState === 1) ws.send(JSON.stringify(m)); };
        const end = (why) => {
          if (over) return;
          over = true; clearTimeout(timer); signal?.removeEventListener('abort', onAbort);
          ws.terminate(); // at once: nothing still buffered may leave after Stop
          if (ready) onEvent({ type: 'closed', reason: why }); else reject(signal?.aborted ? signal.reason : new Error(why));
        };
        const onAbort = () => end('stopped');
        const timer = setTimeout(() => end('Gemini Live did not answer in time'), connectTimeoutMs);
        signal?.addEventListener('abort', onAbort, { once: true });
        const session = {
          sendFrame: (f) => post({ realtimeInput: { video: { data: b64(f.image), mimeType: `image/${f.meta.format === 'png' ? 'png' : 'jpeg'}` } } }),
          bufferedBytes: () => ws.bufferedAmount,
          ask: (text) => post({ realtimeInput: { text } }),
          respond: (list) => post({ toolResponse: { functionResponses: list.map(({ id, name, response }) => ({ id, name, response })) } }),
          close: () => end('closed'),
        };
        ws.on('open', () => post({ setup: {
          model: `models/${model}`,
          generationConfig: { responseModalities: ['AUDIO'] },
          systemInstruction: { parts: [{ text: system }] },
          tools: LIVE_TOOLS,
          realtimeInputConfig: { turnCoverage: 'TURN_INCLUDES_AUDIO_ACTIVITY_AND_ALL_VIDEO' },
          contextWindowCompression: { slidingWindow: {} },
          outputAudioTranscription: {},
        } }));
        ws.on('message', (data) => {
          if (over) return;
          let m; try { m = JSON.parse(data.toString('utf8')); } catch { return end('Gemini Live sent an unreadable message'); }
          if (m?.setupComplete && !ready) { ready = true; clearTimeout(timer); resolve(session); }
          if (!ready || !m) return;
          const c = m.serverContent; // one message can carry several of these
          if (typeof c?.outputTranscription?.text === 'string') onEvent({ type: 'text', text: c.outputTranscription.text });
          for (const p of c?.modelTurn?.parts || []) if (typeof p.text === 'string' && !p.thought) onEvent({ type: 'text', text: p.text });
          if (Array.isArray(m.toolCallCancellation?.ids)) onEvent({ type: 'cancel', ids: m.toolCallCancellation.ids });
          if (Array.isArray(m.toolCall?.functionCalls)) onEvent({ type: 'call', calls: m.toolCall.functionCalls.map((f) => ({ id: f.id, name: f.name, args: f.args || {} })) });
          if (m.usageMetadata) onEvent({ type: 'usage', prompt_tokens: Number(m.usageMetadata.promptTokenCount || 0), completion_tokens: Number(m.usageMetadata.responseTokenCount || 0), total_tokens: Number(m.usageMetadata.totalTokenCount || 0) });
          if (c?.turnComplete) onEvent({ type: 'turn_end' });
          if (m.goAway) onEvent({ type: 'goaway' });
        });
        ws.on('error', (e) => end(`Could not reach Gemini Live: ${redact(e.message).slice(0, 200)}`));
        ws.on('close', (code, reason) => end(`Gemini Live closed the session (${code}${reason?.length ? `: ${redact(reason.toString()).slice(0, 200)}` : ''})`));
      });
    },
  };
}
