// 记录列表的增删查。手机页面的请求没有 CF-Connecting-IP，局域网里电脑的请求有
const json = (data, status = 200) => Response.json(data, { status });

function device(request) {
  const ip = request.headers.get('CF-Connecting-IP');
  if (!ip) return 'phone';
  const ua = request.headers.get('User-Agent') || '';
  const os = /iPad/.test(ua) ? 'iPad' : /iPhone/.test(ua) ? 'iPhone' : /Android/.test(ua) ? 'Android'
    : /Windows/.test(ua) ? 'Windows' : /Macintosh/.test(ua) ? 'Mac' : /Linux/.test(ua) ? 'Linux' : '电脑';
  return `${os} · ${ip}`;
}

export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);
    const db = env.DB;

    if (pathname === '/api/items') {
      if (request.method === 'GET') {
        const { results } = await db.prepare('SELECT * FROM items ORDER BY id DESC LIMIT 300').all();
        // me：发请求的是哪台设备，页面用它区分“我发的”和“对方发的”
        return json({ items: results, me: device(request) });
      }
      if (request.method === 'POST') {
        const b = await request.json().catch(() => ({}));
        if (b.kind === 'text' && !(b.text || '').trim()) return json({ error: '内容是空的' }, 400);
        if (b.kind === 'file' && !b.file) return json({ error: '缺少 file' }, 400);
        if (b.kind !== 'text' && b.kind !== 'file') return json({ error: 'kind 只能是 text / file' }, 400);
        const row = await db.prepare(
          'INSERT INTO items (kind, text, name, file, size, type, device, created) VALUES (?, ?, ?, ?, ?, ?, ?, ?) RETURNING *',
        ).bind(b.kind, b.text ?? null, b.name ?? null, b.file ?? null, b.size ?? null, b.type ?? null, device(request), Date.now()).first();
        return json(row, 201);
      }
      if (request.method === 'DELETE') {
        const { results } = await db.prepare("SELECT file FROM items WHERE kind = 'file'").all();
        await db.exec('DELETE FROM items');
        return json({ files: results.map((r) => r.file) });
      }
    }

    const m = pathname.match(/^\/api\/items\/(\d+)$/);
    if (m && request.method === 'DELETE') {
      const row = await db.prepare('DELETE FROM items WHERE id = ? RETURNING file').bind(Number(m[1])).first();
      return json({ file: row?.file ?? null });
    }
    return json({ error: 'Not found' }, 404);
  },
};
