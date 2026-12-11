// MCP 端点（Streamable HTTP，只用 JSON 响应），和手机上 DevServer 的协议一样。
// 编程 Agent 连上来把小应用推到服务器上，公网可以直接访问
import crypto from 'node:crypto';
import { AppError } from './apps.js';

const PROTOCOL_VERSIONS = ['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05'];

const p = (type, description, extra = {}) => ({ type, description, ...extra });

export function makeTools(store) {
  const tools = [
    {
      name: 'apps_list', description: '服务器上的全部小应用（名字、公网地址、是否有后端、是否在运行）',
      params: {}, run: () => store.list(),
    },
    {
      name: 'apps_write',
      description: '写入 / 删除小应用的部分文件（不存在时新建），写完重启后端并跑新的迁移，返回公网地址。'
        + '可以是普通小应用（index.html 在根目录），也可以是 Cloudflare Workers 项目（wrangler.jsonc + 静态文件目录 + main 后端）',
      params: {
        id: p('string', '小写字母、数字、-'),
        files: p('object', '路径 → 文本内容'),
        base64: p('object', '路径 → base64（图片等二进制文件）'),
        delete: p('array', '要删除的路径', { items: { type: 'string' } }),
        name: p('string', '名字'), description: p('string', '简介'),
        icon: p('object', '{symbol: SF Symbol 名, colors: [#RRGGBB, #RRGGBB]}'),
      },
      required: ['id'],
      run: (a) => store.write(a.id, { files: a.files, base64: a.base64, remove: a.delete ?? [], name: a.name, description: a.description, icon: a.icon }),
    },
    {
      name: 'apps_files', description: '小应用目录里的全部文件（路径、大小）',
      params: { id: p('string', '应用 id') }, required: ['id'], run: (a) => store.files(a.id),
    },
    {
      name: 'apps_read', description: '读小应用的一个文件（文本直接返回，二进制返回 base64）',
      params: { id: p('string', '应用 id'), path: p('string', '文件路径') }, required: ['id', 'path'],
      run: (a) => store.read(a.id, a.path),
    },
    {
      name: 'apps_logs', description: '后端最近的 console 输出、报错、启动和迁移记录（最多 500 条）',
      params: { id: p('string', '应用 id'), since: p('string', '只要这个时间（ISO）之后的'), clear: p('boolean', '读完清空') },
      required: ['id'],
      run: (a) => {
        const b = store.logBuffer(a.id);
        const entries = a.since ? b.entries.filter((e) => e.time > a.since) : [...b.entries];
        if (a.clear) b.entries = [];
        return entries;
      },
    },
    {
      name: 'apps_request', description: '直接请求小应用（和公网访问走同一套路由：静态文件 + 后端）',
      params: {
        id: p('string', '应用 id'), method: p('string', '默认 GET'), path: p('string', '比如 /api/todos?x=1'),
        headers: p('object', '请求头'), body: p('string', '请求体（对象会转成 JSON）'),
      },
      required: ['id', 'path'], run: (a) => store.request(a.id, a),
    },
    {
      name: 'apps_sql', description: '在小应用的 D1 数据库（服务器上的 SQLite）上执行一条 SQL',
      params: {
        id: p('string', '应用 id'), sql: p('string', 'SQL'), params: p('array', '绑定参数', { items: {} }),
        database: p('string', 'binding 或 database_name，默认第一个'),
      },
      required: ['id', 'sql'], run: (a) => store.sql(a.id, a),
    },
    {
      name: 'apps_backend', description: '后端状态，或者 restart（重启）/ reset（清空 D1 / KV 数据）/ stop',
      params: { id: p('string', '应用 id'), action: p('string', 'status / restart / reset / stop', { enum: ['status', 'restart', 'reset', 'stop'] }) },
      required: ['id'],
      run: async (a) => {
        if (!store.exists(a.id)) throw new AppError(`没有这个应用：${a.id}`);
        const action = a.action ?? 'status';
        if (action === 'stop') await store.stop(a.id);
        if (action === 'reset') await store.reset(a.id);
        if (action === 'restart') await store.stop(a.id);
        let migrations;
        if (action === 'restart' || action === 'reset') migrations = (await store.start(a.id)).migrations;
        return { id: a.id, running: store.running.has(a.id), url: store.publicURL(a.id), migrations };
      },
    },
    {
      name: 'apps_delete', description: '删除小应用（默认连数据一起删）',
      params: { id: p('string', '应用 id'), keepData: p('boolean', '保留 D1 / KV 数据') }, required: ['id'],
      run: async (a) => {
        await store.remove(a.id, { keepData: a.keepData });
        return { deleted: a.id };
      },
    },
  ];
  return new Map(tools.map((t) => [t.name, t]));
}

export const INSTRUCTIONS = `你连接的是 Aether 服务器，可以把“小应用”部署上去，每个应用在公网有自己的地址 https://<id>-app.<域名>/。
小应用的格式和手机上的 Aether 一样（miniapps_write 对应这里的 apps_write），同一个目录也可以原样 wrangler deploy 到 Cloudflare。

两种结构：
1. 纯前端：根目录 index.html + 资源，原样作为静态网站提供。
2. 带后端（Cloudflare Workers 项目）：
   wrangler.jsonc：{"name": "todo", "main": "src/worker.js", "compatibility_date": "2025-01-01",
     "assets": {"directory": "./public", "binding": "ASSETS"},
     "d1_databases": [{"binding": "DB", "database_name": "todo", "database_id": "<部署到 Cloudflare 时填>"}],
     "kv_namespaces": [{"binding": "KV", "id": "<部署时填>"}], "vars": {}}
   src/worker.js 是 ES module：export default { async fetch(request, env, ctx) { … } }
   运行时就是 Cloudflare 开源的 workerd（经 Miniflare），D1 / KV / ASSETS / vars 的行为和 Cloudflare 一致，数据在服务器的 SQLite 里。
   migrations/0001_xxx.sql 按文件名顺序自动执行（和 wrangler d1 migrations 一样），每次 apps_write 后检查。
   可以 import 同目录里的相对模块，但没有打包：不能 import npm 包（需要的话先在本地打包成一个文件再推）。
   后端只能访问公网，不能访问服务器所在的内网。不支持 Durable Objects、Queues、Cron。
工作流程：apps_write → apps_request 测接口 → apps_logs 看 console 输出和报错 → apps_sql 查数据库，apps_backend 重启 / 清空数据。
注意：应用是公开的，任何人拿到地址都能访问，需要登录的话自己在后端实现。`;

/** 处理 /mcp 请求；返回 [status, headers, body] */
export async function handleMCP(tools, method, bodyText) {
  if (method === 'DELETE') return [200, {}, ''];
  if (method !== 'POST') return [405, { Allow: 'POST, DELETE' }, ''];
  let json;
  try {
    json = JSON.parse(bodyText);
  } catch {
    return reply(rpcError(null, -32700, 'Parse error'));
  }
  const session = { id: undefined };
  if (Array.isArray(json)) {
    const replies = (await Promise.all(json.map((m) => handle(tools, m, session)))).filter(Boolean);
    return replies.length ? reply(replies, session.id) : [202, {}, ''];
  }
  const r = await handle(tools, json, session);
  return r ? reply(r, session.id) : [202, {}, ''];
}

function reply(obj, session) {
  const headers = { 'Content-Type': 'application/json' };
  if (session) headers['Mcp-Session-Id'] = session;
  return [200, headers, JSON.stringify(obj)];
}

const result = (id, r) => ({ jsonrpc: '2.0', id, result: r });
const rpcError = (id, code, message) => ({ jsonrpc: '2.0', id, error: { code, message } });

async function handle(tools, message, session) {
  const { id, method, params = {} } = message ?? {};
  if (id === undefined || id === null) return null; // 通知
  switch (method) {
    case 'initialize':
      session.id = crypto.randomUUID();
      return result(id, {
        protocolVersion: PROTOCOL_VERSIONS.includes(params.protocolVersion) ? params.protocolVersion : PROTOCOL_VERSIONS[1],
        capabilities: { tools: { listChanged: false } },
        serverInfo: { name: 'aether-server', title: 'Aether Server', version: '0.1.0' },
        instructions: INSTRUCTIONS,
      });
    case 'ping':
      return result(id, {});
    case 'tools/list':
      return result(id, {
        tools: [...tools.values()].map((t) => ({
          name: t.name, description: t.description,
          inputSchema: { type: 'object', properties: t.params, required: t.required ?? [] },
        })),
      });
    case 'tools/call':
      return result(id, await callTool(tools, params.name, params.arguments ?? {}));
    case 'resources/list':
      return result(id, { resources: [] });
    case 'prompts/list':
      return result(id, { prompts: [] });
    default:
      return rpcError(id, -32601, `Method not found: ${method}`);
  }
}

async function callTool(tools, name, args) {
  const tool = tools.get(name);
  const text = (t, isError = false) => ({ content: [{ type: 'text', text: t }], isError });
  if (!tool) return text(`没有这个工具：${name}`, true);
  const missing = (tool.required ?? []).filter((k) => args[k] === undefined || args[k] === null || args[k] === '');
  if (missing.length) return text(`缺少必填参数：${missing.join(', ')}`, true);
  try {
    const value = await tool.run(args);
    const isError = value && typeof value === 'object' && value.ok === false;
    return text(typeof value === 'string' ? value : JSON.stringify(value ?? null, null, 2), isError);
  } catch (e) {
    if (!(e instanceof AppError)) console.error(`[${name}]`, e);
    return text(e.message || String(e), true);
  }
}
