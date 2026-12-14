import { randomBytes, timingSafeEqual } from 'node:crypto';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { deflateSync } from 'node:zlib';

export const project = {
  name: 'Field Notes',
  description: 'A small Mac app for organizing research.',
  facts: [
    'Version 1.2 is due Thursday.',
    'Offline search and PDF export are ready to announce.',
    'Shared folders are still in testing and should stay out of the announcement.'
  ]
};

// A small deterministic landscape: no external service or arbitrary drawing code.
export function drawCover(palette = 'dusk') {
  const palettes = {
    dusk: [[239, 177, 130], [242, 205, 164], [93, 110, 117], [38, 69, 71]],
    forest: [[188, 213, 192], [226, 227, 181], [91, 135, 111], [30, 78, 64]]
  };
  if (!Object.hasOwn(palettes, palette)) throw new RangeError('Choose dusk or forest.');
  const [sky, sun, hills, foreground] = palettes[palette], width = 480, height = 300;
  const rows = Buffer.alloc((width * 3 + 1) * height);
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
    const ridge = 175 + 27 * Math.sin(x / 77) + 10 * Math.sin(x / 31);
    const front = 235 + 18 * Math.sin(x / 105 + 1);
    const color = y > front ? foreground : y > ridge ? hills : (x - 340) ** 2 + (y - 85) ** 2 < 38 ** 2 ? sun : sky;
    const offset = y * (width * 3 + 1) + 1 + x * 3;
    for (let c = 0; c < 3; c++) rows[offset + c] = color[c];
  }
  const chunk = (type, data) => {
    const name = Buffer.from(type), length = Buffer.alloc(4), crc = Buffer.alloc(4);
    length.writeUInt32BE(data.length);
    let value = 0xffffffff;
    for (const byte of Buffer.concat([name, data])) {
      value ^= byte;
      for (let n = 0; n < 8; n++) value = (value >>> 1) ^ (0xedb88320 & -(value & 1));
    }
    crc.writeUInt32BE((value ^ 0xffffffff) >>> 0);
    return Buffer.concat([length, name, data, crc]);
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0); header.writeUInt32BE(height, 4); header[8] = 8; header[9] = 2;
  return Buffer.concat([Buffer.from('89504e470d0a1a0a', 'hex'), chunk('IHDR', header),
    chunk('IDAT', deflateSync(rows)), chunk('IEND', Buffer.alloc(0))]);
}

const tools = [
  {
    name: 'draw_cover',
    description: 'Draw a deterministic landscape cover for Field Notes in the dusk or forest palette.',
    inputSchema: { type: 'object', properties: { palette: { type: 'string', enum: ['dusk', 'forest'] } }, additionalProperties: false }
  },
  {
    name: 'read_project_brief',
    description: 'Read the current project facts before answering a question or drafting a note.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false }
  },
  {
    name: 'propose_note',
    description: 'Stage a draft note for human review in Project Chat. Only the user can save it.',
    inputSchema: {
      type: 'object',
      properties: { text: { type: 'string', minLength: 1, maxLength: 600 } },
      required: ['text'],
      additionalProperties: false
    }
  }
];

const content = (text) => ({ content: [{ type: 'text', text }] });
const maxBodyBytes = 16 * 1024;

// One stateless Streamable HTTP endpoint and a fresh bearer per ACP session.
export async function startProjectTools({ readBrief, stageNote }) {
  const token = randomBytes(32).toString('base64url');
  const expected = Buffer.from(`Bearer ${token}`);
  const server = createServer({ requestTimeout: 10_000, headersTimeout: 5000 }, async (req, res) => {
    const end = (status) => res.writeHead(status).end();
    const supplied = Buffer.from(req.headers.authorization ?? '');
    if (req.headers.origin !== undefined || req.headers.host !== `127.0.0.1:${server.address()?.port}`) return end(403);
    if (supplied.length !== expected.length || !timingSafeEqual(supplied, expected)) return end(401);
    if (req.url !== '/mcp') return end(404);
    if (req.method !== 'POST') return res.writeHead(405, { Allow: 'POST' }).end();

    const chunks = [];
    let size = 0;
    let json;
    try {
      for await (const chunk of req) {
        size += chunk.length;
        if (size <= maxBodyBytes) chunks.push(chunk);
        else {
          res.writeHead(413, { Connection: 'close' }).end();
          return;
        }
      }
      json = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    } catch {
      return end(400);
    }

    if (json?.jsonrpc !== '2.0' || typeof json.method !== 'string') return end(400);
    if (!Object.hasOwn(json, 'id')) return end(202);
    if (typeof json.id !== 'string' && !Number.isSafeInteger(json.id)) return end(400);
    const envelope = { jsonrpc: '2.0', id: json.id };
    const reply = (body) => res.writeHead(200, { 'Content-Type': 'application/json' })
      .end(JSON.stringify({ ...envelope, ...body }));

    switch (json.method) {
      case 'initialize': {
        const supported = ['2025-03-26', '2025-06-18', '2025-11-25'];
        const requested = json.params?.protocolVersion;
        return reply({ result: {
          protocolVersion: supported.includes(requested) ? requested : '2025-11-25',
          capabilities: { tools: {} },
          serverInfo: { name: 'project-chat', version: '0.1.0' }
        } });
      }
      case 'ping':
        return reply({ result: {} });
      case 'tools/list':
        return reply({ result: { tools } });
      case 'tools/call': {
        const { name, arguments: args = {} } = json.params ?? {};
        if (name === 'draw_cover') {
          if (!args || typeof args !== 'object' || Array.isArray(args) || Object.keys(args).some(key => key !== 'palette') ||
              (args.palette !== undefined && !['dusk', 'forest'].includes(args.palette))) {
            return reply({ result: { ...content('Choose the dusk or forest palette.'), isError: true } });
          }
          const palette = args.palette ?? 'dusk';
          return reply({ result: { content: [
            { type: 'text', text: `Field Notes landscape cover (${palette}).` },
            { type: 'image', mimeType: 'image/png', data: drawCover(palette).toString('base64') }
          ] } });
        }
        if (name === 'read_project_brief') {
          readBrief();
          return reply({ result: content([project.name, project.description, ...project.facts].join('\n')) });
        }
        if (name !== 'propose_note') return reply({ error: { code: -32602, message: 'Unknown project tool' } });
        const text = typeof args?.text === 'string' ? args.text.trim() : '';
        if (!text || text.length > 600) return reply({ result: { ...content('Send a note of 1 to 600 characters.'), isError: true } });
        if (!stageNote(text)) return reply({ result: {
          ...content('The app cannot accept a draft right now. Leave any existing proposal for the user to review.'),
          isError: true
        } });
        return reply({ result: content('Draft staged for the user to review. It has not been saved.') });
      }
      default:
        return reply({ error: { code: -32601, message: 'Method not supported by Project Chat' } });
    }
  });

  // Port 0 lets macOS select a free port for every chat.
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return {
    registration: {
      type: 'http',
      name: 'project',
      url: `http://127.0.0.1:${server.address().port}/mcp`,
      headers: [{ name: 'Authorization', value: `Bearer ${token}` }]
    },
    close() {
      server.close();
      server.closeAllConnections();
    }
  };
}
