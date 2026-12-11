// Aether 服务端入口：按域名分发
//   aether.<域名>/mcp      → MCP（需要令牌），部署和调试小应用
//   <id>-app.<域名>/…      → 小应用（静态文件 + Workers 后端），原样转给它的 Miniflare
// 前面是 Cloudflare Tunnel，这里只听 HTTP
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import { AppStore, AppError, ID_PATTERN } from './apps.js';
import { makeTools, handleMCP } from './mcp.js';
import { handleAPI } from './api.js';
import { AgentSessions } from './agent/sessions.js';
import { openDatabase } from './db.js';
import { Auth } from './auth/index.js';
import { Devices, DEVICE_PATTERN } from './devices.js';

const PORT = Number(process.env.PORT ?? 8080);
const DATA = process.env.AETHER_DATA ?? '/data';
const DOMAIN = process.env.AETHER_DOMAIN ?? 'poplab.ai';
const CONTROL_HOST = process.env.AETHER_CONTROL_HOST ?? `aether.${DOMAIN}`;
const SCHEME = process.env.AETHER_PUBLIC_SCHEME ?? 'https';
const TOKEN = process.env.AETHER_TOKEN;
const MAX_BODY = 64 * 1024 * 1024;

const asset = (name) => fs.readFileSync(new URL(`../assets/${name}`, import.meta.url));
// 控制台的地址：通行密钥的 rpId 和 Cookie 都绑在这个域名上（本地测试可以用 AETHER_ORIGIN=http://localhost:18080 覆盖）
const ORIGIN = process.env.AETHER_ORIGIN ?? `${SCHEME}://${CONTROL_HOST}`;

// 每个应用的页面都注入 Aether 标识；文件在 /__aether/ 下，所有应用和控制台共用。
// 标识脚本还会把页面报错发给控制台的预览（只发给 ORIGIN），所以要尽早加载：放在 <head> 最前面
const BADGE_JS = Buffer.from(asset('badge.js').toString('utf8').replaceAll('__STUDIO_ORIGIN__', ORIGIN));
const SHARED_FILES = {
  '/__aether/badge.js': ['text/javascript; charset=utf-8', BADGE_JS],
  '/__aether/logo.png': ['image/png', asset('logo.png')],
  '/__aether/mark-light.png': ['image/png', asset('mark-light.png')],
  '/__aether/mark-dark.png': ['image/png', asset('mark-dark.png')],
  '/__aether/planet-dark.webp': ['image/webp', asset('planet-dark.webp')],
  '/__aether/planet-light.webp': ['image/webp', asset('planet-light.webp')],
  '/__aether/ring-dark.webp': ['image/webp', asset('ring-dark.webp')],
  '/__aether/ring-light.webp': ['image/webp', asset('ring-light.webp')],
  '/__aether/studio-i18n.js': ['text/javascript; charset=utf-8', asset('studio-i18n.js')],
};
const BADGE_TAG = `<script src="/__aether/badge.js?v=${crypto.createHash('sha256').update(BADGE_JS).digest('hex').slice(0, 10)}"></script>`;
const MAX_INJECT = 8 * 1024 * 1024;

if (!TOKEN || TOKEN.length < 16) {
  console.error('需要设置 AETHER_TOKEN（至少 16 个字符），MCP 用它鉴权');
  process.exit(1);
}

const store = new AppStore(DATA, (id) => `${SCHEME}://${id}-app.${DOMAIN}`);
const tools = makeTools(store);
const devices = new Devices();
const agent = new AgentSessions(DATA, store, devices);
const auth = new Auth(openDatabase(DATA), DATA, { origin: ORIGIN, rpId: new URL(ORIGIN).hostname });
// iOS App 用通行密钥需要的关联文件
const AASA = JSON.stringify({ webcredentials: { apps: [`${process.env.APPLE_TEAM_ID ?? 'S5R32HP6LZ'}.com.tankxu.aether`] } });
const STUDIO = asset('studio.html');

/** Host 头里的应用 id：第一段以 -app 结尾（todo-app.poplab.ai、本地测试用 todo-app.localhost） */
function appID(host) {
  const label = (host ?? '').split(':')[0].split('.')[0].toLowerCase();
  if (!label.endsWith('-app')) return null;
  const id = label.slice(0, -4);
  return ID_PATTERN.test(id) ? id : null;
}

function authorized(req) {
  const given = Buffer.from((req.headers.authorization ?? '').replace(/^Bearer\s+/i, ''));
  const expected = Buffer.from(TOKEN);
  return given.length === expected.length && crypto.timingSafeEqual(given, expected);
}

function send(res, status, body, headers = {}) {
  res.writeHead(status, { 'Content-Type': 'text/plain; charset=utf-8', ...headers });
  res.end(body);
}

async function readBody(req) {
  const chunks = [];
  let size = 0;
  for await (const c of req) {
    size += c.length;
    if (size > MAX_BODY) throw new AppError('请求体太大');
    chunks.push(c);
  }
  return Buffer.concat(chunks).toString('utf8');
}

function publicURL(req) {
  return `${SCHEME}://${req.headers.host}${req.url}`;
}

/** 转发用的请求头：去掉逐跳头，加上 Miniflare 认的原始地址 */
function forwardHeaders(req, extra) {
  const headers = { ...req.headers, ...extra };
  for (const h of ['connection', 'keep-alive', 'proxy-connection', 'transfer-encoding', 'te', 'trailer']) {
    if (!(h === 'connection' && req.headers.upgrade)) delete headers[h];
  }
  return headers;
}

function injectBadge(html) {
  // 放在 <head> 后面；没写 head 就放在 doctype / <html> 后面（不能放到 doctype 前面，会进怪异模式）
  const at = /<head(?:\s[^>]*)?>/i.exec(html) ?? /<html(?:\s[^>]*)?>/i.exec(html) ?? /<!doctype[^>]*>/i.exec(html);
  const i = at ? at.index + at[0].length : 0;
  return html.slice(0, i) + BADGE_TAG + html.slice(i);
}

async function proxy(id, req, res) {
  const shared = SHARED_FILES[req.url.split('?')[0]];
  if (shared) return send(res, 200, shared[1], { 'Content-Type': shared[0], 'Cache-Control': 'public, max-age=86400' });
  // 页面请求不要压缩，方便注入水印（到访客那一段 Cloudflare 会再压缩）
  const wantsHTML = req.method === 'GET' && (req.headers.accept ?? '').includes('text/html');
  let target;
  try {
    target = await store.target(id, publicURL(req));
  } catch (e) {
    return send(res, e instanceof AppError && e.message.startsWith('没有这个应用') ? 404 : 502, e.message);
  }
  const upstream = http.request(target.url, {
    method: req.method,
    path: req.url,
    headers: forwardHeaders(req, { ...target.headers, ...(wantsHTML && { 'accept-encoding': 'identity' }) }),
  }, (r) => {
    const type = r.headers['content-type'] ?? '';
    const length = Number(r.headers['content-length'] ?? 0);
    if (!wantsHTML || r.statusCode !== 200 || !type.includes('text/html') || r.headers['content-encoding'] || length > MAX_INJECT) {
      res.writeHead(r.statusCode, r.statusMessage, r.rawHeaders);
      return r.pipe(res);
    }
    const chunks = [];
    r.on('data', (c) => chunks.push(c));
    r.on('error', () => res.destroy());
    r.on('end', () => {
      const body = Buffer.from(injectBadge(Buffer.concat(chunks).toString('utf8')));
      const headers = [];
      for (let i = 0; i < r.rawHeaders.length; i += 2) {
        if (!/^(content-length|transfer-encoding|etag)$/i.test(r.rawHeaders[i])) headers.push(r.rawHeaders[i], r.rawHeaders[i + 1]);
      }
      headers.push('Content-Length', String(body.length));
      res.writeHead(r.statusCode, r.statusMessage, headers);
      res.end(body);
    });
  });
  upstream.on('error', (e) => {
    store.logBuffer(id).add('error', `转发失败：${e.message}`);
    if (!res.headersSent) send(res, 502, '后端没有响应');
    else res.destroy();
  });
  req.pipe(upstream);
}

/** /mcp/device/<id>：MCP Streamable HTTP（只用 JSON 响应），每条消息转给手机 */
async function deviceMCP(req, res, deviceId) {
  const token = (req.headers.authorization ?? '').replace(/^Bearer\s+/i, '');
  if (!DEVICE_PATTERN.test(deviceId)) return send(res, 404, '没有这台设备');
  if (!token) return send(res, 401, '需要令牌：在手机上 Aether 设置 → 开发者连接里查看', { 'WWW-Authenticate': 'Bearer' });
  if (req.method === 'DELETE') return send(res, 200, '');
  if (req.method !== 'POST') return send(res, 405, '', { Allow: 'POST, DELETE' });
  let body;
  try {
    body = JSON.parse(await readBody(req));
  } catch {
    return send(res, 400, 'Parse error');
  }
  const forward = async (message) => {
    try {
      return await devices.call(deviceId, { from: 'token', token }, message);
    } catch (e) {
      return message.id === undefined ? null : { jsonrpc: '2.0', id: message.id, error: { code: -32000, message: e.message } };
    }
  };
  const replies = (await Promise.all((Array.isArray(body) ? body : [body]).map(forward))).filter(Boolean);
  if (!replies.length) return send(res, 202, '');
  const headers = { 'Content-Type': 'application/json' };
  if (!Array.isArray(body) && body.method === 'initialize') headers['Mcp-Session-Id'] = crypto.randomUUID();
  send(res, 200, JSON.stringify(Array.isArray(body) ? replies : replies[0]), headers);
}

const server = http.createServer(async (req, res) => {
  try {
    const host = (req.headers.host ?? '').split(':')[0].toLowerCase();
    const id = appID(host);
    if (id) return await proxy(id, req, res);

    const path = req.url.split('?')[0];
    if (path === '/healthz') return send(res, 200, 'ok');
    if (host === CONTROL_HOST || host === 'localhost' || host === '127.0.0.1') {
      const shared = SHARED_FILES[path];
      if (shared) return send(res, 200, shared[1], { 'Content-Type': shared[0], 'Cache-Control': 'public, max-age=3600' });
      if (path === '/.well-known/apple-app-site-association') return send(res, 200, AASA, { 'Content-Type': 'application/json' });
      if (path.startsWith('/auth/')) return await auth.handle(req, res, new URL(req.url, ORIGIN), readBody);
      // MCP 目前只给服务器管理员（AETHER_TOKEN）
      if (path === '/mcp') {
        if (!authorized(req)) return send(res, 401, '需要令牌', { 'WWW-Authenticate': 'Bearer' });
        const [status, headers, reply] = await handleMCP(tools, req.method, req.method === 'POST' ? await readBody(req) : '');
        return send(res, status, reply, headers);
      }
      // 用户自己的 Agent 经服务器连手机：令牌原样转给手机核对，服务器不认识也不保存它
      if (path.startsWith('/mcp/device/')) return await deviceMCP(req, res, path.slice('/mcp/device/'.length));
      // 工作台接口：登录用户（Cookie），或者带管理员令牌
      if (path.startsWith('/api/')) {
        let principal;
        if (req.headers.authorization) {
          if (!authorized(req)) return send(res, 401, '令牌不对', { 'WWW-Authenticate': 'Bearer' });
          principal = { admin: true, user: null };
        } else {
          const user = auth.userFromRequest(req);
          if (!user) return send(res, 401, '请先登录', { 'Content-Type': 'application/json; charset=utf-8' });
          if (req.method !== 'GET') {
            try {
              auth.checkOrigin(req);
            } catch {
              return send(res, 403, '来源不对');
            }
          }
          principal = { admin: auth.isAdmin(user), user };
        }
        const body = req.method === 'POST' ? await readBody(req) : '';
        return await handleAPI({ agent, store, auth, devices, principal }, req, res, body);
      }
      // 网页版工作台：令牌在页面里输入，存在本机
      if (path === '/' && req.method === 'GET') return send(res, 200, STUDIO, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-cache' });
      return send(res, 404, '没有这个页面');
    }
    send(res, 404, '没有这个应用');
  } catch (e) {
    console.error(e);
    if (!res.headersSent) send(res, 500, e instanceof AppError ? e.message : '服务器出错');
    else res.destroy();
  }
});

// WebSocket：握手转给应用的 Miniflare，之后双向直连
server.on('upgrade', async (req, socket, head) => {
  const id = appID(req.headers.host);
  if (!id) return socket.destroy();
  try {
    const target = await store.target(id, publicURL(req));
    const upstream = http.request(target.url, { method: req.method, path: req.url, headers: forwardHeaders(req, target.headers) });
    upstream.on('upgrade', (r, upSocket, upHead) => {
      let head101 = `HTTP/1.1 ${r.statusCode} ${r.statusMessage}\r\n`;
      for (let i = 0; i < r.rawHeaders.length; i += 2) head101 += `${r.rawHeaders[i]}: ${r.rawHeaders[i + 1]}\r\n`;
      socket.write(head101 + '\r\n');
      if (upHead.length) socket.write(upHead);
      if (head.length) upSocket.write(head);
      upSocket.pipe(socket).pipe(upSocket);
      upSocket.on('error', () => socket.destroy());
      socket.on('error', () => upSocket.destroy());
    });
    upstream.on('response', (r) => {
      socket.end(`HTTP/1.1 ${r.statusCode} ${r.statusMessage}\r\n\r\n`);
    });
    upstream.on('error', () => socket.destroy());
    upstream.end();
  } catch {
    socket.destroy();
  }
});

server.listen(PORT, () => console.log(`Aether Server 在 :${PORT}，控制台 ${CONTROL_HOST}，应用 <id>-app.${DOMAIN}，数据 ${DATA}`));

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, async () => {
    server.close();
    await store.stopAll();
    process.exit(0);
  });
}
