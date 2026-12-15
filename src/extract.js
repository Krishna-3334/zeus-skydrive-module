// Dependency-free text extraction for agent-readable documents.
// DOCX/XLSX: minimal ZIP central-directory reader + XML stripping. PDF: best-effort (Flate streams, Tj/TJ operators).
import { inflateRawSync, inflateSync } from 'node:zlib';
import { extname } from 'node:path';

const MAX = 200_000;

export function extractText(name, buf) {
  const e = extname(name).toLowerCase();
  try {
    if (e === '.docx') return clip(docx(buf));
    if (e === '.xlsx') return clip(xlsx(buf));
    if (e === '.pdf') return clip(pdf(buf));
  } catch (err) { return `[Could not parse ${e} file: ${err.message}]`; }
  if (isBinary(buf)) return `[Binary file ${name}, ${buf.length} bytes: content not readable as text]`;
  return clip(buf.toString('utf8'));
}

const clip = (s) => (s.length > MAX ? s.slice(0, MAX) + `\n…[truncated, ${s.length} chars total]` : s);
function isBinary(buf) { const n = Math.min(buf.length, 4096); for (let i = 0; i < n; i++) if (buf[i] === 0) return true; return false; }

export function unzip(buf) {
  let eocd = -1;
  for (let i = buf.length - 22; i >= Math.max(0, buf.length - 65557); i--) if (buf.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
  if (eocd < 0) throw new Error('not a zip archive');
  const count = buf.readUInt16LE(eocd + 10); let p = buf.readUInt32LE(eocd + 16);
  const files = {};
  for (let i = 0; i < count; i++) {
    if (buf.readUInt32LE(p) !== 0x02014b50) break;
    const method = buf.readUInt16LE(p + 10), csize = buf.readUInt32LE(p + 20);
    const nlen = buf.readUInt16LE(p + 28), xlen = buf.readUInt16LE(p + 30), clen = buf.readUInt16LE(p + 32);
    const off = buf.readUInt32LE(p + 42); const fname = buf.toString('utf8', p + 46, p + 46 + nlen);
    const lnlen = buf.readUInt16LE(off + 26), lxlen = buf.readUInt16LE(off + 28);
    const data = buf.subarray(off + 30 + lnlen + lxlen, off + 30 + lnlen + lxlen + csize);
    files[fname] = () => (method === 8 ? inflateRawSync(data) : data);
    p += 46 + nlen + xlen + clen;
  }
  return files;
}

const unxml = (s) => s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&amp;/g, '&');

function docx(buf) {
  const z = unzip(buf); if (!z['word/document.xml']) throw new Error('missing word/document.xml');
  const xml = z['word/document.xml']().toString('utf8');
  return unxml(xml.replace(/<w:tab\/>/g, '\t').replace(/<\/w:p>/g, '\n').replace(/<[^>]+>/g, '')).replace(/\n{3,}/g, '\n\n').trim();
}

function xlsx(buf) {
  const z = unzip(buf);
  const shared = z['xl/sharedStrings.xml'] ? [...z['xl/sharedStrings.xml']().toString('utf8').matchAll(/<si>([\s\S]*?)<\/si>/g)]
    .map((m) => unxml(m[1].replace(/<[^>]+>/g, ''))) : [];
  const sheets = Object.keys(z).filter((f) => /^xl\/worksheets\/sheet\d+\.xml$/.test(f)).sort();
  const out = [];
  for (const s of sheets) {
    out.push(`# ${s.replace('xl/worksheets/', '').replace('.xml', '')}`);
    const xml = z[s]().toString('utf8');
    for (const row of xml.matchAll(/<row[^>]*>([\s\S]*?)<\/row>/g)) {
      const cells = [...row[1].matchAll(/<c([^>]*?)(?:\/>|>([\s\S]*?)<\/c>)/g)].map((c) => {
        const t = /t="(\w+)"/.exec(c[1])?.[1]; const v = /<v>([\s\S]*?)<\/v>/.exec(c[2] || '')?.[1] ?? /<t[^>]*>([\s\S]*?)<\/t>/.exec(c[2] || '')?.[1] ?? '';
        return t === 's' ? shared[Number(v)] ?? '' : unxml(v);
      });
      out.push(cells.map(csvCell).join(','));
    }
  }
  return out.join('\n');
}
const csvCell = (v) => (/[",\n]/.test(v) ? `"${v.replace(/"/g, '""')}"` : v);

function pdf(buf) {
  const raw = buf.toString('latin1'); const chunks = [];
  const re = /stream\r?\n([\s\S]*?)\r?\nendstream/g; let m;
  while ((m = re.exec(raw))) {
    let body = Buffer.from(m[1], 'latin1');
    const dict = raw.slice(Math.max(0, m.index - 300), m.index);
    if (/FlateDecode/.test(dict)) { try { body = inflateSync(body); } catch { continue; } }
    const s = body.toString('latin1');
    for (const t of s.matchAll(/\[((?:[^\]\\]|\\.)*)\]\s*TJ|\(((?:[^)\\]|\\.)*)\)\s*Tj|(T\*|Td|TD|ET)/g)) {
      if (t[3]) { chunks.push(t[3] === 'ET' || t[3] === 'T*' ? '\n' : ' '); continue; }
      const str = t[1] != null ? [...t[1].matchAll(/\(((?:[^)\\]|\\.)*)\)/g)].map((x) => x[1]).join('') : t[2];
      chunks.push(str.replace(/\\([nrt()\\])/g, (_, c) => ({ n: '\n', r: '', t: '\t' }[c] ?? c)));
    }
  }
  const text = chunks.join('').replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
  return text || '[PDF contains no extractable text layer (scanned or encoded fonts). OCR is not implemented.]';
}
