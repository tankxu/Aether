// 手机上的 Aether 经服务器中转接受 MCP 调用。
// 手机在家庭网络里，服务器连不进去：手机拿登录 Cookie 长轮询 /api/device/poll 取消息，执行完 POST /api/device/reply 交回。
// 两类调用方：
//   · Studio 的编程 Agent：from = 'studio'，手机只按“Aether Studio”授权执行（只能开发它自己新建的小应用）
//   · 用户自己的 Agent：POST /mcp/device/<设备 id>，带手机上生成的令牌，原样转给手机，由手机核对令牌和权限
// 权限检查全部在手机上，服务器只转发。
import crypto from 'node:crypto';
import { AppError } from './apps.js';

const POLL_MS = 25_000;
const CALL_MS = 120_000;
/** 超过这么久没来轮询就当不在线 */
const OFFLINE_MS = 45_000;
export const DEVICE_PATTERN = /^[a-z0-9]{8,32}$/;

export class Devices {
  /** id → { id, userId, name, lastSeen, queue, waiter, pending: Map(rid → { resolve, reject, timer }) } */
  devices = new Map();

  /** 手机来取消息：有就立刻返回，没有就挂住 25 秒 */
  poll(user, deviceId, name, req, res) {
    if (!DEVICE_PATTERN.test(deviceId ?? '')) throw new AppError('设备 id 不对');
    let d = this.devices.get(deviceId);
    if (d && d.userId !== user.id) {
      // 同一台手机换了账号：旧账号的调用全部作废
      this.#drop(d);
      d = null;
    }
    if (!d) {
      d = { id: deviceId, userId: user.id, queue: [], waiter: null, pending: new Map() };
      this.devices.set(deviceId, d);
    }
    d.name = String(name ?? '').slice(0, 60) || 'iPhone';
    d.lastSeen = Date.now();
    d.waiter?.flush();

    const send = (requests) => {
      if (res.writableEnded) return;
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify({ requests }));
    };
    if (d.queue.length) return send(d.queue.splice(0));
    const waiter = {
      flush: () => {
        clearTimeout(timer);
        if (d.waiter === waiter) d.waiter = null;
        d.lastSeen = Date.now();
        send(d.queue.splice(0));
      },
    };
    const timer = setTimeout(waiter.flush, POLL_MS);
    d.waiter = waiter;
    req.on('close', () => {
      clearTimeout(timer);
      if (d.waiter === waiter) d.waiter = null;
    });
  }

  reply(user, deviceId, rid, reply) {
    const d = this.devices.get(deviceId);
    if (!d || d.userId !== user.id) throw new AppError('没有这台设备');
    const p = d.pending.get(rid);
    if (!p) return; // 已经超时
    d.pending.delete(rid);
    clearTimeout(p.timer);
    p.resolve(reply);
  }

  isOnline(d) {
    return !!d && (d.waiter || Date.now() - d.lastSeen < OFFLINE_MS);
  }

  /** 用户在线的手机（最近轮询的在前） */
  online(userId) {
    return [...this.devices.values()].filter((d) => d.userId === userId && this.isOnline(d)).sort((a, b) => b.lastSeen - a.lastSeen);
  }

  /** 发一条 JSON-RPC 消息给手机，等它的回复（通知没有回复，返回 null） */
  call(deviceId, origin, message) {
    const d = this.devices.get(deviceId);
    if (!this.isOnline(d)) return Promise.reject(new AppError('手机不在线：在手机上打开 Aether，并在设置 → 开发者连接里打开对应的连接'));
    if (d.queue.length + d.pending.size > 64) return Promise.reject(new AppError('发给手机的请求太多，稍后再试'));
    const rid = crypto.randomBytes(9).toString('base64url');
    const entry = { rid, from: origin.from, message };
    if (origin.token) entry.token = origin.token;
    return new Promise((resolve, reject) => {
      if (message.id === undefined) {
        resolve(null);
      } else {
        const timer = setTimeout(() => {
          d.pending.delete(rid);
          reject(new AppError('手机没有在 2 分钟内回复（可能切到了后台或者锁屏了）'));
        }, CALL_MS);
        d.pending.set(rid, { resolve, reject, timer });
      }
      d.queue.push(entry);
      d.waiter?.flush();
    });
  }

  #drop(d) {
    d.waiter?.flush();
    for (const p of d.pending.values()) {
      clearTimeout(p.timer);
      p.reject(new AppError('手机已经换了账号'));
    }
    this.devices.delete(d.id);
  }
}

/** Studio 的 Agent 调手机：选这个用户最近在线的手机 */
export class PhoneClient {
  constructor(devices, userId) {
    this.devices = devices;
    this.userId = userId;
    this.nextId = 1;
  }

  get device() {
    return this.devices.online(this.userId)[0] ?? null;
  }

  async rpc(method, params = {}) {
    const d = this.device;
    if (!d) throw new AppError('手机不在线：在手机上打开 Aether（设置 → 开发者连接 → 允许 Aether Studio 在这台手机上开发）');
    const reply = await this.devices.call(d.id, { from: 'studio' }, { jsonrpc: '2.0', id: this.nextId++, method, params });
    if (reply?.error) throw new AppError(reply.error.message ?? '手机返回了错误');
    return reply?.result ?? {};
  }
}
