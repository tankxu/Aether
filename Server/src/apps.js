// 应用仓库：文件放 <data>/apps/<id>/，D1 / KV 数据放 <data>/state/<id>/。
// 每个应用一个 Miniflare（一个 workerd 进程），第一次访问时启动，空闲一段时间后关掉
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import readline from 'node:readline';
import { Miniflare, Log, LogLevel } from 'miniflare';
import { loadWrangler } from './wrangler.js';
import { splitSQL } from './sql.js';

export const ID_PATTERN = /^[a-z0-9](?:[a-z0-9-]{0,40}[a-z0-9])?$/;
const IDLE_MS = Number(process.env.AETHER_IDLE_MINUTES ?? 15) * 60_000;
const MAX_LOGS = 500;
const ASSETS_ONLY = 'export default { fetch: (request, env) => env.ASSETS.fetch(request) };';

export class AppError extends Error {}

/** 每个应用最近的日志（后端 console、启动错误、迁移） */
class LogBuffer {
  entries = [];
  constructor(root) {
    this.root = root + path.sep;
  }
  add(level, text) {
    // 路径只留应用里的相对部分
    text = String(text).replace(/\x1b\[[0-9;]*m/g, '').replaceAll('file://' + this.root, '').replaceAll(this.root, '').trimEnd();
    if (!text) return;
    this.entries.push({ time: new Date().toISOString(), level, text });
    if (this.entries.length > MAX_LOGS) this.entries.splice(0, this.entries.length - MAX_LOGS);
  }
}

class AppLog extends Log {
  constructor(buffer) {
    super(LogLevel.INFO);
    this.buffer = buffer;
  }
  logWithLevel(level, message) {
    this.buffer.add(LogLevel[level]?.toLowerCase() ?? 'info', message);
  }
}

export class AppStore {
  /** @type {Map<string, {mf: Miniflare, url: URL, lastUsed: number}>} */
  running = new Map();
  starting = new Map();
  logs = new Map();
  proxySecret = crypto.randomBytes(24).toString('hex');

  constructor(dataDir, publicURL) {
    this.appsDir = path.join(dataDir, 'apps');
    this.stateDir = path.join(dataDir, 'state');
    this.publicURL = publicURL; // id => 'https://<id>-app.poplab.ai'
    fs.mkdirSync(this.appsDir, { recursive: true });
    fs.mkdirSync(this.stateDir, { recursive: true });
    setInterval(() => this.reapIdle(), 60_000).unref();
  }

  dir(id) {
    if (!ID_PATTERN.test(id)) throw new AppError(`应用 id 只能用小写字母、数字和 -：${id}`);
    return path.join(this.appsDir, id);
  }

  exists(id) {
    return ID_PATTERN.test(id) && fs.existsSync(path.join(this.appsDir, id, 'manifest.json'));
  }

  logBuffer(id) {
    let b = this.logs.get(id);
    if (!b) this.logs.set(id, (b = new LogBuffer(this.dir(id))));
    return b;
  }

  list() {
    return fs.readdirSync(this.appsDir).filter((id) => this.exists(id)).map((id) => {
      const manifest = this.manifest(id);
      const wrangler = safe(() => loadWrangler(this.dir(id)));
      return {
        id, name: manifest.name, description: manifest.description, url: this.publicURL(id),
        backend: Boolean(wrangler?.main), running: this.running.has(id),
      };
    });
  }

  manifest(id) {
    return JSON.parse(fs.readFileSync(path.join(this.dir(id), 'manifest.json'), 'utf8'));
  }

  /** 应用里的文件路径，不允许跑出应用目录 */
  resolve(id, rel) {
    const root = this.dir(id);
    const p = path.resolve(root, rel);
    if (!rel || path.isAbsolute(rel) || !p.startsWith(root + path.sep)) throw new AppError(`不合法的路径：${rel}`);
    return p;
  }

  files(id) {
    const root = this.dir(id);
    if (!this.exists(id)) throw new AppError(`没有这个应用：${id}`);
    const out = [];
    const walk = (d) => {
      for (const e of fs.readdirSync(d, { withFileTypes: true })) {
        const p = path.join(d, e.name);
        if (e.isDirectory()) walk(p);
        else out.push({ path: path.relative(root, p), size: fs.statSync(p).size });
      }
    };
    walk(root);
    return out.sort((a, b) => a.path.localeCompare(b.path));
  }

  read(id, rel) {
    const p = this.resolve(id, rel);
    if (!fs.existsSync(p)) throw new AppError(`没有这个文件：${rel}`);
    const data = fs.readFileSync(p);
    const text = data.toString('utf8');
    return text.includes('�') ? { path: rel, base64: data.toString('base64') } : { path: rel, text };
  }

  /** 增量写文件；写完重启后端（会跑新的迁移），返回启动结果 */
  async write(id, { files = {}, base64 = {}, remove = [], name, description, icon }) {
    const root = this.dir(id);
    const isNew = !this.exists(id);
    const writes = new Map();
    for (const [rel, text] of Object.entries(files)) writes.set(rel, Buffer.from(String(text), 'utf8'));
    for (const [rel, b64] of Object.entries(base64)) writes.set(rel, Buffer.from(String(b64), 'base64'));

    let manifest = isNew ? { id } : this.manifest(id);
    if (writes.has('manifest.json')) {
      try {
        manifest = JSON.parse(writes.get('manifest.json').toString('utf8'));
      } catch (e) {
        throw new AppError(`manifest.json 不是合法的 JSON：${e.message}`);
      }
      if (manifest.id !== id) throw new AppError(`manifest.json 里的 id（${manifest.id}）和 ${id} 不一致`);
    }
    if (name !== undefined) manifest.name = name;
    if (description !== undefined) manifest.description = description;
    if (icon !== undefined) manifest.icon = icon;
    if (!manifest.name) manifest.name = id;
    writes.set('manifest.json', Buffer.from(JSON.stringify(manifest, null, 2) + '\n'));

    for (const rel of remove) {
      if (rel === 'manifest.json') throw new AppError('不能删除 manifest.json');
      this.resolve(id, rel);
    }
    for (const rel of writes.keys()) this.resolve(id, rel);

    await this.stop(id);
    for (const rel of remove) fs.rmSync(this.resolve(id, rel), { recursive: true, force: true });
    for (const [rel, data] of writes) {
      const p = this.resolve(id, rel);
      fs.mkdirSync(path.dirname(p), { recursive: true });
      fs.writeFileSync(p, data);
    }
    const log = this.logBuffer(id);
    log.add('info', `${isNew ? '新建' : '更新'}：写入 ${writes.size} 个文件${remove.length ? `，删除 ${remove.length} 个` : ''}`);
    try {
      const { migrations } = await this.start(id);
      return { ok: true, url: this.publicURL(id), created: isNew, migrations };
    } catch (e) {
      return { ok: false, url: this.publicURL(id), created: isNew, error: e.message };
    }
  }

  /** 新建一个空应用（Agent 会话开始时） */
  create(id, manifest = {}) {
    if (this.exists(id)) return;
    const p = this.resolve(id, 'manifest.json');
    fs.mkdirSync(path.dirname(p), { recursive: true });
    fs.writeFileSync(p, JSON.stringify({ id, name: id, ...manifest }, null, 2) + '\n');
  }

  /** Agent 用：写单个文件，不立即重启后端（下次请求时按新文件启动） */
  async putFile(id, rel, data) {
    if (rel === 'manifest.json') throw new AppError('manifest.json 用 set_app_info 改');
    const p = this.resolve(id, rel);
    await this.stop(id);
    fs.mkdirSync(path.dirname(p), { recursive: true });
    fs.writeFileSync(p, data);
  }

  async removeFile(id, rel) {
    if (rel === 'manifest.json') throw new AppError('不能删除 manifest.json');
    const p = this.resolve(id, rel);
    if (!fs.existsSync(p)) throw new AppError(`没有这个文件：${rel}`);
    await this.stop(id);
    fs.rmSync(p, { recursive: true, force: true });
  }

  updateManifest(id, changes) {
    const manifest = { ...this.manifest(id), ...changes, id };
    fs.writeFileSync(path.join(this.dir(id), 'manifest.json'), JSON.stringify(manifest, null, 2) + '\n');
    return manifest;
  }

  async remove(id, { keepData = false } = {}) {
    if (!this.exists(id)) throw new AppError(`没有这个应用：${id}`);
    await this.stop(id);
    fs.rmSync(this.dir(id), { recursive: true, force: true });
    if (!keepData) fs.rmSync(path.join(this.stateDir, id), { recursive: true, force: true });
    this.logs.delete(id);
  }

  /** 清空 D1 / KV 数据（下次启动重新跑迁移） */
  async reset(id) {
    this.dir(id);
    await this.stop(id);
    fs.rmSync(path.join(this.stateDir, id), { recursive: true, force: true });
    this.logBuffer(id).add('info', '数据已清空');
  }

  async stop(id) {
    const pending = this.starting.get(id);
    if (pending) await pending.catch(() => {});
    const r = this.running.get(id);
    this.running.delete(id);
    if (r) await r.mf.dispose().catch(() => {});
  }

  async reapIdle() {
    const now = Date.now();
    for (const [id, r] of this.running) if (now - r.lastUsed > IDLE_MS) await this.stop(id);
  }

  async stopAll() {
    await Promise.all([...this.running.keys()].map((id) => this.stop(id)));
  }

  /** 正在跑的实例，没跑就启动 */
  async runtime(id) {
    const r = this.running.get(id);
    if (r) {
      r.lastUsed = Date.now();
      return r;
    }
    if (!this.exists(id)) throw new AppError(`没有这个应用：${id}`);
    return (await this.start(id)).runtime;
  }

  start(id) {
    let p = this.starting.get(id);
    if (!p) {
      p = this.#start(id).finally(() => this.starting.delete(id));
      this.starting.set(id, p);
    }
    return p;
  }

  async #start(id) {
    const root = this.dir(id);
    const log = this.logBuffer(id);
    const state = path.join(this.stateDir, id);
    let mf;
    try {
      const options = this.#options(id, root, state, log);
      mf = new Miniflare(options);
      const url = await mf.ready;
      const migrations = await this.#migrate(mf, root, loadWrangler(root), log);
      const runtime = { mf, url, lastUsed: Date.now(), config: options.__config };
      this.running.set(id, runtime);
      return { runtime, migrations };
    } catch (e) {
      await mf?.dispose().catch(() => {});
      log.add('error', `启动失败：${e.message}`);
      throw new AppError(`启动失败：${e.message}`);
    }
  }

  #options(id, root, state, log) {
    const cfg = loadWrangler(root);
    const assetsDir = cfg ? (cfg.assetsDirectory && path.resolve(root, cfg.assetsDirectory)) : root;
    if (assetsDir && !assetsDir.startsWith(root)) throw new AppError('assets.directory 不能指到应用目录外面');
    const hasWorker = Boolean(cfg?.main);
    if (!hasWorker && !assetsDir) throw new AppError(`${cfg.file} 里既没有 main 也没有 assets.directory`);
    if (assetsDir && !fs.existsSync(assetsDir)) throw new AppError(`静态文件目录不存在：${path.relative(root, assetsDir) || '.'}`);

    const options = {
      name: id,
      host: '127.0.0.1',
      port: 0,
      cf: false,
      log: new AppLog(log),
      handleRuntimeStdio: (stdout, stderr) => {
        readline.createInterface({ input: stdout }).on('line', (l) => log.add('log', l));
        readline.createInterface({ input: stderr }).on('line', (l) => log.add('error', l));
      },
      unsafeProxySharedSecret: this.proxySecret,
      compatibilityDate: cfg?.compatibilityDate ?? '2025-01-01',
      compatibilityFlags: cfg?.compatibilityFlags ?? [],
      bindings: cfg?.vars ?? {},
      d1Databases: Object.fromEntries((cfg?.d1 ?? []).map((d) => [d.binding, d.databaseName])),
      kvNamespaces: Object.fromEntries((cfg?.kv ?? []).map((b) => [b, b])),
      d1Persist: path.join(state, 'd1'),
      kvPersist: path.join(state, 'kv'),
      cachePersist: path.join(state, 'cache'),
      // 后端只能访问公网，碰不到 NAS 所在的内网
      outboundService: { network: { allow: ['public'], tlsOptions: { trustBrowserCas: true } } },
    };
    if (hasWorker) {
      const main = path.resolve(root, cfg.main);
      if (!main.startsWith(root + path.sep) || !fs.existsSync(main)) throw new AppError(`找不到后端入口 main：${cfg.main}`);
      // 包一层：未捕获的异常记进日志，访客只看到 500（和 Cloudflare 线上一样，不暴露调用栈）
      const rel = './' + path.relative(root, main).split(path.sep).join('/');
      const entry = `import worker from ${JSON.stringify(rel)};
export * from ${JSON.stringify(rel)};
export default {
  ...worker,
  async fetch(request, env, ctx) {
    try {
      return await worker.fetch(request, env, ctx);
    } catch (e) {
      console.error('未捕获的异常 ' + request.method + ' ' + new URL(request.url).pathname + '\\n' + (e && e.stack || e));
      return new Response('Worker threw exception', { status: 500 });
    }
  },
};`;
      Object.assign(options, {
        modules: true, script: entry, scriptPath: path.join(root, '__aether_entry.js'), modulesRoot: root,
        modulesRules: [{ type: 'ESModule', include: ['**/*.js', '**/*.mjs'] }],
      });
    } else {
      Object.assign(options, { modules: true, script: ASSETS_ONLY });
    }
    if (assetsDir) {
      options.assets = {
        directory: assetsDir,
        binding: cfg?.assetsBinding ?? (hasWorker ? undefined : 'ASSETS'),
        routerConfig: { has_user_worker: hasWorker, invoke_user_worker_ahead_of_assets: cfg?.runWorkerFirst ?? false },
        assetConfig: {
          html_handling: 'auto-trailing-slash',
          not_found_handling: cfg?.notFoundHandling ?? 'none',
        },
      };
    }
    return options;
  }

  /** 和 wrangler d1 migrations apply 一样：按文件名顺序，记在 d1_migrations 表里 */
  async #migrate(mf, root, cfg, log) {
    const applied = [];
    for (const d of cfg?.d1 ?? []) {
      const dir = path.resolve(root, d.migrationsDir);
      if (!dir.startsWith(root) || !fs.existsSync(dir)) continue;
      const db = await mf.getD1Database(d.binding);
      await db.prepare(`CREATE TABLE IF NOT EXISTS d1_migrations (
        id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE, applied_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP)`).run();
      const done = new Set((await db.prepare('SELECT name FROM d1_migrations').all()).results.map((r) => r.name));
      for (const file of fs.readdirSync(dir).filter((f) => f.endsWith('.sql')).sort()) {
        if (done.has(file)) continue;
        const statements = splitSQL(fs.readFileSync(path.join(dir, file), 'utf8')).map((s) => db.prepare(s));
        statements.push(db.prepare('INSERT INTO d1_migrations (name) VALUES (?)').bind(file));
        try {
          await db.batch(statements);
        } catch (e) {
          throw new Error(`迁移 ${d.binding}/${file} 失败：${e.message}`);
        }
        log.add('info', `迁移 ${d.binding}：${file}`);
        applied.push(`${d.binding}/${file}`);
      }
    }
    return applied;
  }

  /** 把请求转给应用；originalURL 是公网地址（后端看到的 request.url） */
  async target(id, originalURL) {
    const r = await this.runtime(id);
    return {
      url: r.url,
      headers: {
        'MF-Original-URL': originalURL,
        'MF-Proxy-Shared-Secret': this.proxySecret,
        'MF-Disable-Pretty-Error': 'true',
      },
    };
  }

  /** MCP 调试用：直接请求后端 */
  async request(id, { method = 'GET', path: p = '/', headers = {}, body }) {
    const r = await this.runtime(id);
    const res = await r.mf.dispatchFetch(new URL(p, this.publicURL(id)), {
      method, headers: { 'MF-Disable-Pretty-Error': 'true', ...headers },
      body: body === undefined || method === 'GET' || method === 'HEAD' ? undefined
        : typeof body === 'string' ? body : JSON.stringify(body),
      redirect: 'manual',
    });
    const text = await res.text();
    return { status: res.status, headers: Object.fromEntries(res.headers), body: text.length > 20000 ? text.slice(0, 20000) + '…（截断）' : text };
  }

  async sql(id, { sql, params = [], database }) {
    const r = await this.runtime(id);
    const cfg = loadWrangler(this.dir(id));
    const d1 = cfg?.d1 ?? [];
    if (!d1.length) throw new AppError('这个应用没有配置 D1 数据库');
    const binding = database ?? d1[0].binding;
    if (!d1.some((d) => d.binding === binding || d.databaseName === binding)) throw new AppError(`没有这个数据库：${binding}`);
    const db = await r.mf.getD1Database(d1.find((d) => d.databaseName === binding)?.binding ?? binding);
    const res = await db.prepare(sql).bind(...params).all();
    return { results: res.results, meta: { changes: res.meta.changes, last_row_id: res.meta.last_row_id, rows_read: res.meta.rows_read } };
  }
}

function safe(f) {
  try {
    return f();
  } catch {
    return null;
  }
}
