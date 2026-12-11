// 控制台的 HTTP 接口（都要令牌）：Agent 会话
//   GET    /api/models
//   GET    /api/sessions                  会话列表
//   POST   /api/sessions                  {id?} 新建
//   GET    /api/sessions/:id              历史
//   DELETE /api/sessions/:id?app=1        删除会话（app=1 连应用一起删）
//   POST   /api/sessions/:id/messages     {text, model?} 发消息，开始一轮
//   POST   /api/sessions/:id/stop
//   GET    /api/sessions/:id/events?after=N   SSE 事件流
//   GET    /api/sessions/:id/screenshot?fresh=1   手机上的小应用的截图（图片）
//   GET    /api/devices                   在线的手机
//   GET    /api/device/poll?device=&name= 手机长轮询取消息（见 devices.js）
//   POST   /api/device/reply              {device, rid, reply} 手机交回结果
import { availableModels, defaultModel } from './agent/models.js';
import { AppError } from './apps.js';

export async function handleAPI({ agent, store, auth, devices, principal }, req, res, body) {
  const url = new URL(req.url, 'http://x');
  const parts = url.pathname.split('/').filter(Boolean).slice(1); // 去掉 api
  const json = (status, value) => {
    res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify(value));
  };
  try {
    const input = body ? JSON.parse(body) : {};
    const [resource, id, action] = parts;
    // 普通用户只能看到、操作自己的应用；管理员（令牌或 AETHER_ADMIN_EMAILS）能看到全部
    const canAccess = (appId) => principal.admin || auth.ownerOf(appId) === principal.user?.id;
    if (resource === 'sessions' && id && !canAccess(id)) return json(404, { error: '没有这个会话' });
    if (resource === 'models' && req.method === 'GET') {
      return json(200, { models: availableModels().map(({ id, label, provider }) => ({ id, label, provider })), default: defaultModel()?.id ?? null });
    }
    if (resource === 'device' || resource === 'devices') {
      // 手机连接绑在账号上：管理员令牌没有账号，不能用
      if (!principal.user) return json(403, { error: '要用账号登录' });
      if (resource === 'devices' && req.method === 'GET') {
        return json(200, { devices: devices.online(principal.user.id).map((d) => ({ id: d.id, name: d.name })) });
      }
      if (id === 'poll' && req.method === 'GET') {
        return devices.poll(principal.user, url.searchParams.get('device'), url.searchParams.get('name'), req, res);
      }
      if (id === 'reply' && req.method === 'POST') {
        devices.reply(principal.user, input.device, input.rid, input.reply);
        return json(200, { ok: true });
      }
      return json(404, { error: '没有这个接口' });
    }
    if (resource !== 'sessions') return json(404, { error: '没有这个接口' });
    if (!id) {
      if (req.method === 'GET') {
        const mine = principal.admin ? null : auth.appsOf(principal.user.id);
        return json(200, { sessions: agent.list().filter((s) => !mine || mine.has(s.id)) });
      }
      if (req.method === 'POST') {
        // 自定义 id 只给管理员（防止普通用户抢占别人想要的子域名），普通用户用随机 id
        const session = agent.create({ id: principal.admin ? input.id : undefined });
        if (principal.user) auth.setOwner(session.id, principal.user.id);
        return json(201, agent.view(session.id));
      }
    } else if (!action) {
      if (req.method === 'GET') return json(200, agent.view(id));
      if (req.method === 'DELETE') {
        agent.remove(id);
        if (url.searchParams.get('app') === '1' && store.exists(id)) await store.remove(id);
        return json(200, { deleted: id });
      }
    } else if (action === 'messages' && req.method === 'POST') {
      return json(202, agent.send(id, { text: input.text, model: input.model, userId: principal.user?.id }));
    } else if (action === 'stop' && req.method === 'POST') {
      agent.stop(id);
      return json(200, { ok: true });
    } else if (action === 'screenshot' && req.method === 'GET') {
      const shot = await agent.screenshot(id, principal.user?.id, url.searchParams.get('fresh') === '1');
      if (!shot) return json(404, { error: '还没有截图' });
      res.writeHead(200, { 'Content-Type': shot.mime, 'Cache-Control': 'no-store' });
      return res.end(Buffer.from(shot.data, 'base64'));
    } else if (action === 'events' && req.method === 'GET') {
      return streamEvents(agent, id, Number(url.searchParams.get('after') ?? 0), req, res);
    }
    json(404, { error: '没有这个接口' });
  } catch (e) {
    if (e instanceof SyntaxError) return json(400, { error: '请求体不是合法的 JSON' });
    if (e instanceof AppError) return json(400, { error: e.message });
    console.error(e);
    json(500, { error: '服务器出错' });
  }
}

function streamEvents(agent, id, after, req, res) {
  agent.view(id); // 不存在时抛错
  res.writeHead(200, {
    'Content-Type': 'text/event-stream; charset=utf-8',
    'Cache-Control': 'no-cache, no-transform',
    'X-Accel-Buffering': 'no',
  });
  res.write(': connected\n\n');
  const unsubscribe = agent.subscribe(id, after, (e) => res.write(`id: ${e.seq}\ndata: ${JSON.stringify(e)}\n\n`));
  const ping = setInterval(() => res.write(': ping\n\n'), 15_000);
  req.on('close', () => {
    clearInterval(ping);
    unsubscribe();
  });
}
