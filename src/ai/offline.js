// Offline, deterministic, rule-based provider. NOT a language model.
// It exists so every workflow (tool calls, plan cards, files, memory, routines) runs without an API key and in CI.
// It understands a fixed set of phrasings (see README "Offline provider"). Anything else gets an explanatory reply.
export function offlineProvider() {
  return {
    name: 'offline',
    defaultModel: 'offline-rules',
    async generate({ messages }) {
      const last = messages[messages.length - 1];
      if (last.role === 'tool') return { text: summarize(last.results), calls: [] };
      const text = (last.text || '').trim();
      const steps = text.split(/\s*(?:;|\band then\b|\bthen\b)\s*/i).filter(Boolean);
      const calls = steps.flatMap(intent);
      if (!calls.length) {
        return { text: `I'm running on the offline rule-based provider (no AI key configured), so I can only act on specific instructions such as:\n\n- \`save a file called notes.md: <content>\`\n- \`read report.csv\` / \`summarize contract.docx\`\n- \`list files\` / \`delete old.txt\`\n- \`remember that <fact>\` / \`forget <topic>\` / \`what do you remember about <topic>?\`\n- \`every weekday at 9:00 <task>\` / \`every 30 minutes <task>\` / \`remind me at 17:00 to <task>\`\n- \`list routines\` / \`post to feed: <title>\`\n\nSet \`GEMINI_API_KEY\` to enable full natural-language reasoning.`, calls: [] };
      }
      if (calls.length > 1) calls.unshift({ name: 'update_plan', args: { items: calls.map((c) => ({ text: describe(c), status: 'pending' })) } });
      return { text: '', calls: calls.map((c, i) => ({ ...c, id: `off_${Date.now()}_${i}` })) };
    },
  };
}

function intent(s) {
  let m;
  if ((m = /^(?:please\s+)?(?:save|write|create)\s+(?:a\s+)?(?:file|note|report|doc(?:ument)?)\s+(?:called|named)\s+(\S+?)\s*(?::|with)\s*([\s\S]+)$/i.exec(s)))
    return [{ name: 'write_file', args: { path: m[1], content: m[2] } }];
  if ((m = /^(?:please\s+)?(?:read|open|summari[sz]e|analy[sz]e|show)\s+(?:the\s+)?(?:file\s+)?([\w./ -]+\.\w{1,5})\b/i.exec(s)))
    return [{ name: 'read_file', args: { path: m[1].trim() } }];
  if (/^(?:please\s+)?(?:list|show)\s+(?:my\s+|the\s+|all\s+)?files|what files/i.test(s)) return [{ name: 'list_files', args: {} }];
  if ((m = /^(?:please\s+)?delete\s+(?:the\s+)?(?:file\s+)?(\S+\.\w{1,5})/i.exec(s))) return [{ name: 'delete_file', args: { path: m[1] } }];
  if ((m = /^(?:remember(?: that)?|going forward,?|from now on,?)\s+([\s\S]+)$/i.exec(s))) {
    const fact = m[1].replace(/\.$/, '');
    return [{ name: 'remember', args: { subject: 'feedback', key: slug(fact), content: fact } }];
  }
  if ((m = /^forget\s+(?:about\s+)?(?:the\s+)?([\s\S]+?)\.?$/i.exec(s))) return [{ name: 'forget', args: { query: m[1] } }];
  if ((m = /what do you (?:remember|know)(?: about)?\s*([\s\S]*?)\??$/i.exec(s))) return [{ name: 'recall', args: { query: m[1] || '' } }];
  if (/^(?:list|show)\s+(?:my\s+)?routines/i.test(s)) return [{ name: 'list_routines', args: {} }];
  if ((m = /^post (?:to (?:the )?feed|a card)\s*:?\s*([\s\S]+)$/i.exec(s))) return [{ name: 'post_to_feed', args: { title: m[1].slice(0, 80), body: m[1] } }];
  const r = parseSchedule(s); if (r) return [{ name: 'create_routine', args: r }];
  return [];
}

export function parseSchedule(s) {
  let m;
  const hm = (t) => { const x = /(\d{1,2})(?::(\d{2}))?\s*(am|pm)?/i.exec(t); let h = +x[1]; if (x[3]?.toLowerCase() === 'pm' && h < 12) h += 12; if (x[3]?.toLowerCase() === 'am' && h === 12) h = 0; return `${String(h).padStart(2, '0')}:${x[2] || '00'}`; };
  if ((m = /^every (\d+) (minute|hour)s?,?\s+(?:to\s+)?([\s\S]+)$/i.exec(s)))
    return { title: m[3].slice(0, 60), instruction: m[3], kind: 'interval', minutes: +m[1] * (m[2].toLowerCase() === 'hour' ? 60 : 1) };
  if ((m = /^every (weekday|day|morning|monday|tuesday|wednesday|thursday|friday|saturday|sunday)s?(?: at ([\d:]+\s*(?:am|pm)?))?,?\s+(?:to\s+)?([\s\S]+)$/i.exec(s))) {
    const d = m[1].toLowerCase(); const time = m[2] ? hm(m[2]) : '09:00';
    const days = ['sunday', 'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday'];
    if (days.includes(d)) return { title: m[3].slice(0, 60), instruction: m[3], kind: 'weekly', day: days.indexOf(d), time };
    return { title: m[3].slice(0, 60), instruction: m[3], kind: d === 'weekday' ? 'weekdays' : 'daily', time };
  }
  if ((m = /^remind me at ([\d:]+\s*(?:am|pm)?) to ([\s\S]+)$/i.exec(s))) {
    const [h, mi] = hm(m[1]).split(':').map(Number); const at = new Date(); at.setHours(h, mi, 0, 0); if (at < new Date()) at.setDate(at.getDate() + 1);
    return { title: `Reminder: ${m[2].slice(0, 50)}`, instruction: `Remind the user to ${m[2]}`, kind: 'once', at: at.toISOString() };
  }
  return null;
}

const slug = (s) => s.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 48);
const describe = (c) => ({ write_file: `Save ${c.args.path}`, read_file: `Read ${c.args.path}`, list_files: 'List workspace files', delete_file: `Delete ${c.args.path}`, remember: 'Save to memory', forget: 'Update memory', recall: 'Check memory', create_routine: `Schedule "${c.args.title}"`, list_routines: 'List routines', post_to_feed: 'Post to feed' }[c.name] || c.name);

function summarize(results) {
  return results.filter((r) => r.name !== 'update_plan').map(({ name, result }) => {
    if (result?.error) return `⚠️ ${name} failed: ${result.error}`;
    switch (name) {
      case 'write_file': return `Saved **${result.path}** (${result.size} bytes) to the shared workspace.`;
      case 'delete_file': return `Deleted **${result.path}**.`;
      case 'list_files': return result.files.length ? `Files in the workspace:\n\n${result.files.map((f) => `- ${f.type === 'dir' ? '📁' : '📄'} ${f.path}${f.size != null ? ` (${f.size} B)` : ''}`).join('\n')}` : 'The workspace is empty.';
      case 'read_file': return describeDoc(result.path, result.content);
      case 'remember': return `Got it, I'll remember: "${result.content}".`;
      case 'forget': return result.removed.length ? `Forgot ${result.removed.length} memory item(s): ${result.removed.join(', ')}.` : 'I had nothing matching that in memory.';
      case 'recall': return result.memories.length ? `Here's what I remember:\n\n${result.memories.map((m) => `- **${m.subject}**: ${m.content}`).join('\n')}` : "I don't have anything in memory about that yet.";
      case 'create_routine': return `Routine created: **${result.title}**. Next run ${new Date(result.next_run_at).toLocaleString()}.`;
      case 'list_routines': return result.routines.length ? result.routines.map((r) => `- **${r.title}** (${r.status}), next: ${r.next_run_at ? new Date(r.next_run_at).toLocaleString() : 'n/a'}`).join('\n') : 'No routines yet.';
      case 'post_to_feed': return `Posted "${result.title}" to the feed.`;
      default: return `${name}: done.`;
    }
  }).join('\n\n');
}

function describeDoc(path, content) {
  const lines = content.split('\n'); const words = content.split(/\s+/).filter(Boolean).length;
  if (/\.(csv|xlsx)$/i.test(path)) {
    const rows = lines.filter((l) => l.trim() && !l.startsWith('# ')); const header = rows[0] || '';
    return `**${path}**: a table with ${Math.max(rows.length - 1, 0)} data rows and columns: ${header.split(',').map((c) => `\`${c.trim()}\``).join(', ')}.\n\nFirst rows:\n\n\`\`\`\n${rows.slice(0, 6).join('\n')}\n\`\`\``;
  }
  const preview = lines.filter((l) => l.trim()).slice(0, 5).join('\n');
  return `**${path}**: ${lines.length} lines, ${words} words.\n\nOpening:\n\n> ${preview.replace(/\n/g, '\n> ')}`;
}
