// 账号：邮箱验证码 / Google 登录（都可以注册），通行密钥只能登录已有账号。
// 会话用 HttpOnly Cookie，只发给控制台域名（aether.poplab.ai），用户应用的子域名拿不到
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { b64url, verifyRegistration, verifyAuthentication } from './webauthn.js';
import { sendLoginCode } from './email.js';

const DAY = 86_400_000;
const SESSION_TTL = 30 * DAY;
const CODE_TTL = 10 * 60_000;
const CHALLENGE_TTL = 5 * 60_000;
const EMAIL_RE = /^[^\s@]{1,64}@[^\s@]{1,255}\.[^\s@]{2,}$/;

const NOT_INVITED = '这个网站目前只对受邀账号开放';

export class AuthError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

export class Auth {
  challenges = new Map(); // challenge → { type, userId, expires }
  oauthStates = new Map(); // state → { verifier, nonce, returnTo, expires }

  constructor(db, dataDir, { origin, rpId, rpName = 'Aether' }) {
    this.db = db;
    this.origin = origin;
    this.rpId = rpId;
    this.rpName = rpName;
    this.secure = origin.startsWith('https:');
    this.cookieName = this.secure ? '__Host-aether_session' : 'aether_session';
    const emails = (v) => new Set((v ?? '').toLowerCase().split(',').map((s) => s.trim()).filter(Boolean));
    this.admins = emails(process.env.AETHER_ADMIN_EMAILS);
    // 只有这些邮箱能登录控制台（不填就是所有人）。不在名单里的不发验证码、Google 回调不建账号、已有会话也失效
    this.allowed = emails(process.env.AETHER_ALLOWED_EMAILS);
    // 验证码哈希用的密钥，存在数据目录（重启后没过期的验证码还能用）
    const keyFile = path.join(dataDir, 'auth-secret');
    if (!fs.existsSync(keyFile)) fs.writeFileSync(keyFile, crypto.randomBytes(32).toString('hex'), { mode: 0o600 });
    this.secret = fs.readFileSync(keyFile, 'utf8').trim();
    setInterval(() => this.cleanup(), 10 * 60_000).unref();
  }

  get providers() {
    return {
      email: Boolean(process.env.RESEND_API_KEY || process.env.AUTH_DEV_LOG_CODES === '1'),
      google: Boolean(process.env.GOOGLE_CLIENT_ID && process.env.GOOGLE_CLIENT_SECRET),
      passkey: true,
    };
  }

  cleanup() {
    const now = Date.now();
    for (const [k, v] of this.challenges) if (v.expires < now) this.challenges.delete(k);
    for (const [k, v] of this.oauthStates) if (v.expires < now) this.oauthStates.delete(k);
    this.db.prepare('DELETE FROM sessions WHERE expires_at < ?').run(now);
    this.db.prepare('DELETE FROM email_codes WHERE expires_at < ?').run(now);
    this.db.prepare('DELETE FROM rate_limits WHERE at < ?').run(now - DAY);
  }

  // MARK: - 用户和会话

  isAllowed(email) {
    return !this.allowed.size || this.allowed.has(String(email).toLowerCase());
  }

  isAdmin(user) {
    return Boolean(user && this.admins.has(user.email.toLowerCase()));
  }

  publicUser(user) {
    const passkeys = this.db.prepare('SELECT count(*) AS n FROM passkeys WHERE user_id = ?').get(user.id).n;
    const google = this.db.prepare("SELECT 1 FROM identities WHERE user_id = ? AND provider = 'google'").get(user.id);
    return {
      id: user.id, email: user.email, name: user.name, avatar: user.avatar, createdAt: user.created_at,
      passkeys, google: Boolean(google), admin: this.isAdmin(user),
    };
  }

  /** 请求里 Cookie 对应的用户；顺便滑动续期 */
  userFromRequest(req) {
    const token = parseCookies(req.headers.cookie)[this.cookieName];
    if (!token) return null;
    const hash = sha256(token);
    const row = this.db.prepare(`SELECT u.*, s.expires_at AS s_expires, s.last_seen_at AS s_seen FROM sessions s JOIN users u ON u.id = s.user_id
      WHERE s.token_hash = ? AND s.expires_at > ?`).get(hash, Date.now());
    if (!row || !this.isAllowed(row.email)) return null;
    if (Date.now() - row.s_seen > 60_000) {
      this.db.prepare('UPDATE sessions SET last_seen_at = ?, expires_at = ? WHERE token_hash = ?').run(Date.now(), Date.now() + SESSION_TTL, hash);
    }
    return row;
  }

  findOrCreateUser(email, { name, avatar } = {}) {
    let user = this.db.prepare('SELECT * FROM users WHERE email = ?').get(email);
    if (user) return { user, isNew: false };
    const id = 'u_' + crypto.randomBytes(9).toString('base64url');
    this.db.prepare('INSERT INTO users (id, email, name, avatar, created_at) VALUES (?, ?, ?, ?, ?)').run(id, email, name ?? null, avatar ?? null, Date.now());
    user = this.db.prepare('SELECT * FROM users WHERE id = ?').get(id);
    return { user, isNew: true };
  }

  /** 登录成功：建会话、写 Cookie */
  startSession(req, res, user, method) {
    const token = crypto.randomBytes(32).toString('base64url');
    const now = Date.now();
    this.db.prepare(`INSERT INTO sessions (token_hash, user_id, created_at, last_seen_at, expires_at, method, user_agent, ip)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)`).run(sha256(token), user.id, now, now, now + SESSION_TTL, method,
      String(req.headers['user-agent'] ?? '').slice(0, 300), clientIP(req));
    this.db.prepare('UPDATE users SET last_login_at = ? WHERE id = ?').run(now, user.id);
    res.setHeader('Set-Cookie', this.cookie(token, SESSION_TTL / 1000));
  }

  cookie(value, maxAge) {
    return `${this.cookieName}=${value}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${maxAge}${this.secure ? '; Secure' : ''}`;
  }

  // MARK: - 路由

  /** 处理 /auth/*。返回 true 表示已处理 */
  async handle(req, res, url, readBody) {
    const p = url.pathname;
    const json = (status, value, headers = {}) => {
      res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', ...headers });
      res.end(JSON.stringify(value));
    };
    try {
      if (req.method === 'GET' && p === '/auth/google/start') return this.googleStart(req, res, url);
      if (req.method === 'GET' && p === '/auth/google/callback') return await this.googleCallback(req, res, url);

      if (req.method !== 'GET') this.checkOrigin(req);
      const body = req.method === 'POST' || req.method === 'PATCH' ? parseJSON(await readBody(req)) : {};
      const user = this.userFromRequest(req);

      if (req.method === 'GET' && p === '/auth/me') {
        return json(200, { user: user && this.publicUser(user), providers: this.providers });
      }
      if (req.method === 'POST' && p === '/auth/email/start') return json(200, await this.emailStart(req, body.email, body.lang));
      if (req.method === 'POST' && p === '/auth/email/verify') return json(200, this.emailVerify(req, res, body.email, body.code));
      if (req.method === 'POST' && p === '/auth/passkey/login/options') return json(200, this.loginOptions());
      if (req.method === 'POST' && p === '/auth/passkey/login/verify') return json(200, this.loginVerify(req, res, body.credential));
      if (req.method === 'POST' && p === '/auth/logout') {
        const token = parseCookies(req.headers.cookie)[this.cookieName];
        if (token) this.db.prepare('DELETE FROM sessions WHERE token_hash = ?').run(sha256(token));
        return json(200, { ok: true }, { 'Set-Cookie': this.cookie('', 0) });
      }

      // 以下需要登录
      if (!user) throw new AuthError(401, '请先登录');
      if (req.method === 'POST' && p === '/auth/passkey/register/options') return json(200, this.registerOptions(user));
      if (req.method === 'POST' && p === '/auth/passkey/register/verify') return json(200, this.registerVerify(user, body.credential, body.name, req));
      if (req.method === 'GET' && p === '/auth/passkeys') {
        return json(200, {
          passkeys: this.db.prepare('SELECT id, name, created_at AS createdAt, last_used_at AS lastUsedAt, backed_up AS backedUp FROM passkeys WHERE user_id = ? ORDER BY created_at')
            .all(user.id).map((k) => ({ ...k, backedUp: Boolean(k.backedUp) })),
        });
      }
      const pk = p.match(/^\/auth\/passkeys\/([\w-]+)$/);
      if (pk && req.method === 'DELETE') {
        const r = this.db.prepare('DELETE FROM passkeys WHERE id = ? AND user_id = ?').run(pk[1], user.id);
        if (!r.changes) throw new AuthError(404, '没有这个通行密钥');
        return json(200, { ok: true });
      }
      if (pk && req.method === 'PATCH') {
        const name = String(body.name ?? '').trim().slice(0, 60);
        if (!name) throw new AuthError(400, '名字不能为空');
        const r = this.db.prepare('UPDATE passkeys SET name = ? WHERE id = ? AND user_id = ?').run(name, pk[1], user.id);
        if (!r.changes) throw new AuthError(404, '没有这个通行密钥');
        return json(200, { ok: true });
      }
      if (req.method === 'POST' && p === '/auth/logout-others') {
        const token = parseCookies(req.headers.cookie)[this.cookieName];
        const r = this.db.prepare('DELETE FROM sessions WHERE user_id = ? AND token_hash != ?').run(user.id, sha256(token));
        return json(200, { loggedOut: r.changes });
      }
      throw new AuthError(404, '没有这个接口');
    } catch (e) {
      if (e instanceof AuthError) return json(e.status, { error: e.message });
      console.error('[auth]', e);
      return json(500, { error: '服务器出错' });
    }
  }

  /** 改状态的请求必须来自控制台页面本身（防 CSRF） */
  checkOrigin(req) {
    const origin = req.headers.origin;
    if (origin && origin !== this.origin) throw new AuthError(403, '来源不对');
    if (!origin && req.headers['sec-fetch-site'] && req.headers['sec-fetch-site'] !== 'same-origin') throw new AuthError(403, '来源不对');
  }

  rateLimit(key, max, windowMs) {
    const now = Date.now();
    const n = this.db.prepare('SELECT count(*) AS n FROM rate_limits WHERE key = ? AND at > ?').get(key, now - windowMs).n;
    if (n >= max) return false;
    this.db.prepare('INSERT INTO rate_limits (key, at) VALUES (?, ?)').run(key, now);
    return true;
  }

  // MARK: - 邮箱验证码

  codeHash(email, code) {
    return crypto.createHmac('sha256', this.secret).update(`${email.toLowerCase()}:${code}`).digest('hex');
  }

  async emailStart(req, rawEmail, lang) {
    if (!this.providers.email) throw new AuthError(503, '邮箱登录还没有配置');
    const email = String(rawEmail ?? '').trim().toLowerCase();
    if (!EMAIL_RE.test(email)) throw new AuthError(400, '邮箱格式不对');
    if (!this.isAllowed(email)) throw new AuthError(403, NOT_INVITED);
    const ip = clientIP(req);
    const recent = this.db.prepare('SELECT sent_at FROM email_codes WHERE email = ?').get(email);
    if (recent && Date.now() - recent.sent_at < 60_000) throw new AuthError(429, '验证码刚发过，一分钟后再试');
    if (!this.rateLimit(`email:${email}`, 6, 3_600_000)) throw new AuthError(429, '这个邮箱发得太频繁了，一小时后再试');
    if (!this.rateLimit(`ip:${ip}`, 20, 3_600_000)) throw new AuthError(429, '请求太频繁了，稍后再试');

    const code = String(crypto.randomInt(0, 1_000_000)).padStart(6, '0');
    this.db.prepare(`INSERT INTO email_codes (email, code_hash, expires_at, attempts, sent_at) VALUES (?, ?, ?, 0, ?)
      ON CONFLICT(email) DO UPDATE SET code_hash = excluded.code_hash, expires_at = excluded.expires_at, attempts = 0, sent_at = excluded.sent_at`)
      .run(email, this.codeHash(email, code), Date.now() + CODE_TTL, Date.now());
    try {
      await sendLoginCode(email, code, lang);
    } catch (e) {
      this.db.prepare('DELETE FROM email_codes WHERE email = ?').run(email);
      console.error('[auth] 发验证码失败', e.message);
      throw new AuthError(502, '验证码邮件发送失败，稍后再试');
    }
    return { sent: true, expiresIn: CODE_TTL / 1000 };
  }

  emailVerify(req, res, rawEmail, rawCode) {
    const email = String(rawEmail ?? '').trim().toLowerCase();
    const code = String(rawCode ?? '').replace(/\s/g, '');
    const row = this.db.prepare('SELECT * FROM email_codes WHERE email = ?').get(email);
    if (!row || row.expires_at < Date.now()) throw new AuthError(400, '验证码已过期，请重新获取');
    if (row.attempts >= 5) {
      this.db.prepare('DELETE FROM email_codes WHERE email = ?').run(email);
      throw new AuthError(400, '错误次数太多，请重新获取验证码');
    }
    const ok = /^\d{6}$/.test(code) && crypto.timingSafeEqual(Buffer.from(row.code_hash), Buffer.from(this.codeHash(email, code)));
    if (!ok) {
      this.db.prepare('UPDATE email_codes SET attempts = attempts + 1 WHERE email = ?').run(email);
      throw new AuthError(400, `验证码不对，还能试 ${4 - row.attempts} 次`);
    }
    this.db.prepare('DELETE FROM email_codes WHERE email = ?').run(email);
    const { user, isNew } = this.findOrCreateUser(email);
    this.startSession(req, res, user, 'email');
    return { user: this.publicUser(user), isNew };
  }

  // MARK: - Google

  googleRedirectURI() {
    return `${this.origin}/auth/google/callback`;
  }

  googleStart(req, res, url) {
    if (!this.providers.google) throw new AuthError(503, 'Google 登录还没有配置');
    const state = crypto.randomBytes(24).toString('base64url');
    const verifier = crypto.randomBytes(48).toString('base64url');
    const nonce = crypto.randomBytes(16).toString('base64url');
    const returnTo = safeReturn(url.searchParams.get('return'));
    this.oauthStates.set(state, { verifier, nonce, returnTo, expires: Date.now() + 10 * 60_000 });
    const params = new URLSearchParams({
      client_id: process.env.GOOGLE_CLIENT_ID,
      redirect_uri: this.googleRedirectURI(),
      response_type: 'code',
      scope: 'openid email profile',
      state, nonce,
      code_challenge: crypto.createHash('sha256').update(verifier).digest('base64url'),
      code_challenge_method: 'S256',
      prompt: 'select_account',
    });
    // state 同时放进 Cookie，回调时核对，防止别人把他的登录回调塞给你（登录 CSRF）
    res.writeHead(302, {
      Location: `https://accounts.google.com/o/oauth2/v2/auth?${params}`,
      'Set-Cookie': `aether_oauth=${state}; Path=/auth/google; HttpOnly; SameSite=Lax; Max-Age=600${this.secure ? '; Secure' : ''}`,
      'Cache-Control': 'no-store',
    });
    res.end();
  }

  async googleCallback(req, res, url) {
    const fail = (message) => {
      res.writeHead(302, { Location: `/?login_error=${encodeURIComponent(message)}`, 'Set-Cookie': 'aether_oauth=; Path=/auth/google; Max-Age=0' });
      res.end();
    };
    const state = url.searchParams.get('state');
    const saved = state && this.oauthStates.get(state);
    this.oauthStates.delete(state);
    if (url.searchParams.get('error')) return fail('Google 登录已取消');
    if (!saved || saved.expires < Date.now() || parseCookies(req.headers.cookie).aether_oauth !== state) return fail('登录已过期，请重试');

    let claims;
    try {
      const r = await fetch('https://oauth2.googleapis.com/token', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams({
          code: url.searchParams.get('code') ?? '', client_id: process.env.GOOGLE_CLIENT_ID, client_secret: process.env.GOOGLE_CLIENT_SECRET,
          redirect_uri: this.googleRedirectURI(), grant_type: 'authorization_code', code_verifier: saved.verifier,
        }),
      });
      const token = await r.json();
      if (!r.ok || !token.id_token) throw new Error(token.error_description ?? token.error ?? `HTTP ${r.status}`);
      // id_token 是直接从 Google 的令牌接口（TLS）拿到的，按 OpenID 规范可以不再验签，但要核对声明
      claims = JSON.parse(b64url.decode(token.id_token.split('.')[1]).toString('utf8'));
    } catch (e) {
      console.error('[auth] Google 换取令牌失败', e.message);
      return fail('Google 登录失败，请重试');
    }
    if (!['accounts.google.com', 'https://accounts.google.com'].includes(claims.iss) || claims.aud !== process.env.GOOGLE_CLIENT_ID
      || claims.exp * 1000 < Date.now() || claims.nonce !== saved.nonce) return fail('Google 登录校验失败');
    if (!claims.email || claims.email_verified !== true) return fail('这个 Google 账号的邮箱没有验证');

    const email = claims.email.toLowerCase();
    if (!this.isAllowed(email)) return fail(NOT_INVITED);
    const identity = this.db.prepare("SELECT user_id FROM identities WHERE provider = 'google' AND subject = ?").get(claims.sub);
    let user;
    let isNew = false;
    if (identity) user = this.db.prepare('SELECT * FROM users WHERE id = ?').get(identity.user_id);
    else {
      // 同一个邮箱已经注册过就关联到同一个账号（Google 已验证过邮箱）
      ({ user, isNew } = this.findOrCreateUser(email, { name: claims.name, avatar: claims.picture }));
      this.db.prepare("INSERT INTO identities (provider, subject, user_id, email, created_at) VALUES ('google', ?, ?, ?, ?)").run(claims.sub, user.id, email, Date.now());
    }
    if (!user.name && claims.name) this.db.prepare('UPDATE users SET name = ?, avatar = coalesce(avatar, ?) WHERE id = ?').run(claims.name, claims.picture ?? null, user.id);
    this.startSession(req, res, user, 'google');
    const back = new URL(saved.returnTo, this.origin);
    if (isNew) back.searchParams.set('welcome', '1');
    res.setHeader('Set-Cookie', [res.getHeader('Set-Cookie'), 'aether_oauth=; Path=/auth/google; Max-Age=0']);
    res.writeHead(302, { Location: back.pathname + back.search + back.hash });
    res.end();
  }

  // MARK: - 通行密钥

  newChallenge(type, userId) {
    const challenge = crypto.randomBytes(32).toString('base64url');
    this.challenges.set(challenge, { type, userId, expires: Date.now() + CHALLENGE_TTL });
    return challenge;
  }

  takeChallenge(credential, type) {
    let challenge;
    try {
      challenge = JSON.parse(b64url.decode(credential?.response?.clientDataJSON).toString('utf8')).challenge;
    } catch {
      throw new AuthError(400, '通行密钥数据格式不对');
    }
    const saved = this.challenges.get(challenge);
    this.challenges.delete(challenge);
    if (!saved || saved.type !== type || saved.expires < Date.now()) throw new AuthError(400, '请求已过期，请重试');
    return { challenge, ...saved };
  }

  registerOptions(user) {
    const existing = this.db.prepare('SELECT id, transports FROM passkeys WHERE user_id = ?').all(user.id);
    return {
      challenge: this.newChallenge('register', user.id),
      rp: { id: this.rpId, name: this.rpName },
      user: { id: b64url.encode(Buffer.from(user.id)), name: user.email, displayName: user.name || user.email },
      pubKeyCredParams: [{ type: 'public-key', alg: -7 }, { type: 'public-key', alg: -8 }, { type: 'public-key', alg: -257 }],
      authenticatorSelection: { residentKey: 'required', requireResidentKey: true, userVerification: 'required' },
      attestation: 'none',
      timeout: CHALLENGE_TTL,
      excludeCredentials: existing.map((k) => ({ type: 'public-key', id: k.id, transports: JSON.parse(k.transports || '[]') })),
    };
  }

  registerVerify(user, credential, name, req) {
    const { challenge, userId } = this.takeChallenge(credential, 'register');
    if (userId !== user.id) throw new AuthError(400, '请求已过期，请重试');
    let cred;
    try {
      cred = verifyRegistration(credential, { challenge, origins: [this.origin], rpId: this.rpId });
    } catch (e) {
      throw new AuthError(400, `绑定失败：${e.message}`);
    }
    if (this.db.prepare('SELECT 1 FROM passkeys WHERE id = ?').get(cred.id)) throw new AuthError(409, '这个通行密钥已经绑定过了');
    const label = String(name ?? '').trim().slice(0, 60) || guessDevice(req.headers['user-agent']);
    this.db.prepare(`INSERT INTO passkeys (id, user_id, public_key, algorithm, counter, transports, backed_up, name, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`).run(cred.id, user.id, JSON.stringify(cred.publicKey), cred.algorithm, cred.counter,
      JSON.stringify(cred.transports), cred.backedUp ? 1 : 0, label, Date.now());
    return { ok: true, id: cred.id, name: label };
  }

  loginOptions() {
    // 不给 allowCredentials：让设备列出这个网站的全部通行密钥（可发现凭据）
    return { challenge: this.newChallenge('login'), rpId: this.rpId, userVerification: 'required', timeout: CHALLENGE_TTL };
  }

  loginVerify(req, res, credential) {
    const { challenge } = this.takeChallenge(credential, 'login');
    const stored = this.db.prepare('SELECT * FROM passkeys WHERE id = ?').get(String(credential?.id ?? ''));
    // 通行密钥只能登录，不能注册：没绑定过的一律拒绝
    if (!stored) throw new AuthError(404, '这个通行密钥没有绑定任何账号。请先用邮箱或 Google 登录，再在账号设置里绑定');
    const handle = credential.response?.userHandle;
    if (handle && b64url.decode(handle).toString('utf8') !== stored.user_id) throw new AuthError(400, '通行密钥和账号对不上');
    let result;
    try {
      result = verifyAuthentication(credential, { ...stored, publicKey: JSON.parse(stored.public_key) }, { challenge, origins: [this.origin], rpId: this.rpId });
    } catch (e) {
      throw new AuthError(400, `登录失败：${e.message}`);
    }
    this.db.prepare('UPDATE passkeys SET counter = ?, backed_up = ?, last_used_at = ? WHERE id = ?').run(result.counter, result.backedUp ? 1 : 0, Date.now(), stored.id);
    const user = this.db.prepare('SELECT * FROM users WHERE id = ?').get(stored.user_id);
    if (!this.isAllowed(user.email)) throw new AuthError(403, NOT_INVITED);
    this.startSession(req, res, user, 'passkey');
    return { user: this.publicUser(user), isNew: false };
  }

  // MARK: - 应用归属

  ownerOf(appId) {
    return this.db.prepare('SELECT user_id FROM app_owners WHERE app_id = ?').get(appId)?.user_id ?? null;
  }

  setOwner(appId, userId) {
    this.db.prepare('INSERT OR REPLACE INTO app_owners (app_id, user_id, created_at) VALUES (?, ?, ?)').run(appId, userId, Date.now());
  }

  appsOf(userId) {
    return new Set(this.db.prepare('SELECT app_id FROM app_owners WHERE user_id = ?').all(userId).map((r) => r.app_id));
  }
}

function sha256(s) {
  return crypto.createHash('sha256').update(s).digest('hex');
}

function parseCookies(header = '') {
  const out = {};
  for (const part of header.split(';')) {
    const i = part.indexOf('=');
    if (i > 0) out[part.slice(0, i).trim()] = part.slice(i + 1).trim();
  }
  return out;
}

function parseJSON(text) {
  if (!text) return {};
  try {
    return JSON.parse(text);
  } catch {
    throw new AuthError(400, '请求体不是合法的 JSON');
  }
}

export function clientIP(req) {
  return String(req.headers['cf-connecting-ip'] ?? req.socket.remoteAddress ?? '');
}

/** 登录后跳回的地址只能是本站路径 */
function safeReturn(value) {
  return value && value.startsWith('/') && !value.startsWith('//') ? value : '/';
}

function guessDevice(ua = '') {
  if (/iPhone/.test(ua)) return 'iPhone';
  if (/iPad/.test(ua)) return 'iPad';
  if (/Macintosh/.test(ua)) return 'Mac';
  if (/Android/.test(ua)) return 'Android';
  if (/Windows/.test(ua)) return 'Windows';
  return '通行密钥';
}
