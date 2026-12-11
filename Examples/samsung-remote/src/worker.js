// 电视的 REST 接口（:8001/api/v2/applications/<id>）不带跨域头，页面读不到，由后端代问。
// GET  /api/apps?ip=…        → 常用应用里电视上装了的 [{id, name, running}]
// POST /api/apps/<id>?ip=…   → 打开应用

// 常用应用在三星应用商店的 id（同一个应用不同地区、年份可能有好几个 id，都列上）
const CANDIDATES = [
  ['111299001912', 'YouTube'],
  ['3201907018807', 'Netflix'],
  ['3201910019365', 'Prime Video'], ['3201512006785', 'Prime Video'],
  ['3201901017640', 'Disney+'],
  ['3201807016597', 'Apple TV'],
  ['3201606009684', 'Spotify'],
  ['3202301029760', 'Max'],
  ['3201506003488', 'Twitch'],
  ['3201810017091', 'YouTube Kids'],
  ['3201909019175', 'Plex'],
];

/** 超时返回 null（不依赖 AbortSignal.timeout） */
const within = (ms, promise) => Promise.race([promise, new Promise((resolve) => setTimeout(() => resolve(null), ms))]);

const lan = (ip) => /^(10|192\.168|172\.(1[6-9]|2\d|3[01]))(\.\d{1,3}){2,3}$/.test(ip || '') ? ip : null;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (!url.pathname.startsWith('/api/')) return env.ASSETS.fetch(request);
    const ip = lan(url.searchParams.get('ip'));
    if (!ip) return Response.json({ error: 'ip 要是局域网地址' }, { status: 400 });
    const base = `http://${ip}:8001/api/v2/applications/`;

    if (url.pathname === '/api/apps' && request.method === 'GET') {
      // 电视的接口很慢（一个 1–6 秒），并发多了会全部卡住：最多同时问 3 个，每个最多等 15 秒（查一个要 6–8 秒）
      const check = async ([id, name]) => {
        const r = await within(15000, fetch(base + id));
        if (!r?.ok) return null;
        const info = await within(3000, r.json());
        return info?.id ? { id, name, running: !!info.running } : null;
      };
      const found = [];
      const queue = [...CANDIDATES];
      await Promise.all([0, 1, 2].map(async () => {
        while (queue.length) {
          const c = queue.shift();
          if (found.some((a) => a.name === c[1])) continue;
          const a = await check(c).catch(() => null);
          if (a) found.push(a);
        }
      }));
      found.sort((a, b) => CANDIDATES.findIndex((c) => c[0] === a.id) - CANDIDATES.findIndex((c) => c[0] === b.id));
      return Response.json(found);
    }

    const m = url.pathname.match(/^\/api\/apps\/([\w.]+)$/);
    if (m && request.method === 'POST') {
      const r = await within(10000, fetch(base + m[1], { method: 'POST' })).catch(() => null);
      return Response.json({ ok: !!r?.ok }, { status: r?.ok ? 200 : 502 });
    }
    return Response.json({ error: 'not found' }, { status: 404 });
  },
};
