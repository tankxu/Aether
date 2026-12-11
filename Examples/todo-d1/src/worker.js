// 待办清单的后端：Cloudflare Workers 写法，env.DB 是 D1，env.KV 是 KV
import { json, error } from './http.js';

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const parts = url.pathname.split('/').filter(Boolean); // ['api', 'todos', '3']
    if (parts[0] !== 'api') return env.ASSETS.fetch(request);

    try {
      if (parts[1] === 'todos' && !parts[2]) {
        if (request.method === 'GET') {
          const { results } = await env.DB.prepare('SELECT * FROM todos ORDER BY done, id DESC').all();
          return json(results);
        }
        if (request.method === 'POST') {
          const { title } = await request.json();
          if (!title || !title.trim()) return error(400, '标题不能为空');
          const row = await env.DB.prepare('INSERT INTO todos (title) VALUES (?) RETURNING *').bind(title.trim()).first();
          ctx.waitUntil(env.KV.put('last-added', title.trim()));
          return json(row, 201);
        }
      }
      if (parts[1] === 'todos' && parts[2]) {
        const id = Number(parts[2]);
        if (request.method === 'PATCH') {
          const { done } = await request.json();
          await env.DB.prepare('UPDATE todos SET done = ? WHERE id = ?').bind(done ? 1 : 0, id).run();
          return json(await env.DB.prepare('SELECT * FROM todos WHERE id = ?').bind(id).first());
        }
        if (request.method === 'DELETE') {
          const { meta } = await env.DB.prepare('DELETE FROM todos WHERE id = ?').bind(id).run();
          return json({ deleted: meta.changes });
        }
      }
      if (parts[1] === 'stats') {
        const visits = Number((await env.KV.get('visits')) || 0) + 1;
        await env.KV.put('visits', String(visits));
        const [total, done] = await env.DB.batch([
          env.DB.prepare('SELECT count(*) AS n FROM todos'),
          env.DB.prepare('SELECT count(*) AS n FROM todos WHERE done = 1'),
        ]);
        return json({
          greeting: env.GREETING, visits, lastAdded: await env.KV.get('last-added'),
          total: total.results[0].n, done: done.results[0].n,
        });
      }
      if (parts[1] === 'quote') {
        // 后端访问外部网站，没有跨域限制
        const r = await fetch('https://httpbin.org/uuid');
        return json({ status: r.status, ...(await r.json()) });
      }
      return error(404, `没有这个接口：${request.method} ${url.pathname}`);
    } catch (e) {
      console.error('请求出错', request.method, url.pathname, e);
      return error(500, String(e.message || e));
    }
  },
};
