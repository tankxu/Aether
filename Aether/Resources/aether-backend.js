// 小应用后端的运行环境：在一个隐藏的网页里模拟 Cloudflare Workers。
// 后端是 ES module，export default { async fetch(request, env, ctx) { … } }。
// env 里的 D1 / KV / ASSETS / vars 由原生一侧实现（SQLite、本地文件），接口和 Cloudflare 一致。
// 不再加新的 Workers 绑定。要联网、多设备同步的后端放到 Aether Server（Server/，同样的 Workers 格式）；
// 这里留给只在本机和局域网里用的应用（LANServer 把局域网请求转到这里）
(() => {
  const handler = window.webkit.messageHandlers.aetherBackend;
  const native = (op, args = {}) => handler.postMessage({ op, ...args })
    .catch((e) => { throw new Error(typeof e === 'string' ? e : (e && e.message) || String(e)); });

  // MARK: 编码
  const toBase64 = (bytes) => {
    let s = '';
    for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    return btoa(s);
  };
  const fromBase64 = (b64) => Uint8Array.from(atob(b64 || ''), (c) => c.charCodeAt(0));
  const bytesOf = async (value) => {
    if (value == null) return new Uint8Array();
    if (typeof value === 'string') return new TextEncoder().encode(value);
    if (value instanceof ArrayBuffer) return new Uint8Array(value);
    if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
    return new Uint8Array(await new Response(value).arrayBuffer());
  };

  // MARK: console → 原生日志
  const format = (v) => {
    if (typeof v === 'string') return v;
    if (v instanceof Error) return v.stack ? `${v}\n${v.stack}` : String(v);
    try { return JSON.stringify(v); } catch { return String(v); }
  };
  for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
    const original = console[level].bind(console);
    console[level] = (...args) => {
      original(...args);
      native('console', { level, text: args.map(format).join(' ') }).catch(() => {});
    };
  }

  // MARK: fetch：访问外部网站走原生（Workers 没有跨域限制，网页里的 fetch 有）
  const pageFetch = window.fetch.bind(window);
  window.fetch = async (input, init) => {
    const request = new Request(input, init);
    if (request.url.startsWith('aether-backend:')) return pageFetch(request);
    const body = ['GET', 'HEAD'].includes(request.method) ? null : toBase64(new Uint8Array(await request.arrayBuffer()));
    const r = await native('fetch', { url: request.url, method: request.method, headers: [...request.headers], body });
    const nullBody = [101, 204, 205, 304].includes(r.status) || request.method === 'HEAD';
    const response = new Response(nullBody ? null : fromBase64(r.body), { status: r.status, statusText: r.statusText, headers: r.headers });
    Object.defineProperty(response, 'url', { value: r.url });
    return response;
  };

  // MARK: D1
  const encodeParam = (v) => {
    if (v === undefined) throw new Error(`D1_TYPE_ERROR: Type 'undefined' not supported for value 'undefined'`);
    if (v === null || typeof v === 'number' || typeof v === 'string' || typeof v === 'boolean') return v;
    if (typeof v === 'bigint') return v.toString();
    if (v instanceof ArrayBuffer || ArrayBuffer.isView(v)) {
      const bytes = v instanceof ArrayBuffer ? new Uint8Array(v) : new Uint8Array(v.buffer, v.byteOffset, v.byteLength);
      return { $blob: toBase64(bytes) };
    }
    throw new Error(`D1_TYPE_ERROR: Type '${typeof v}' not supported for value '${v}'`);
  };

  class D1PreparedStatement {
    constructor(db, sql, params = []) { this.db = db; this.sql = sql; this.params = params; }
    bind(...values) { return new D1PreparedStatement(this.db, this.sql, values.map(encodeParam)); }
    all() { return native('d1', { db: this.db, sql: this.sql, params: this.params, mode: 'all' }); }
    run() { return native('d1', { db: this.db, sql: this.sql, params: this.params, mode: 'all' }); }
    async raw(options = {}) {
      const r = await native('d1', { db: this.db, sql: this.sql, params: this.params, mode: 'raw' });
      return options.columnNames ? [r.columns, ...r.rows] : r.rows;
    }
    async first(column) {
      const { results } = await this.all();
      const row = results[0];
      if (!row) return null;
      if (column === undefined) return row;
      if (!(column in row)) throw new Error(`D1_COLUMN_NOTFOUND: Column not found (${column})`);
      return row[column];
    }
  }

  class D1Database {
    constructor(binding) { this.binding = binding; }
    prepare(sql) { return new D1PreparedStatement(this.binding, sql); }
    batch(statements) {
      return native('d1.batch', { db: this.binding, statements: statements.map((s) => ({ sql: s.sql, params: s.params })) });
    }
    exec(sql) { return native('d1.exec', { db: this.binding, sql }); }
    withSession() { return Object.assign(Object.create(this), { getBookmark: () => null }); }
    dump() { throw new Error('dump() 在 Aether 本地不支持'); }
  }

  // MARK: KV
  const decodeKV = (b64, type) => {
    const bytes = fromBase64(b64);
    switch (type) {
      case 'json': return JSON.parse(new TextDecoder().decode(bytes));
      case 'arrayBuffer': return bytes.buffer;
      case 'stream': return new Response(bytes).body;
      default: return new TextDecoder().decode(bytes);
    }
  };

  class KVNamespace {
    constructor(binding) { this.binding = binding; }
    async get(key, options) {
      if (Array.isArray(key)) {
        const map = new Map();
        for (const k of key) map.set(k, await this.get(k, options));
        return map;
      }
      const type = typeof options === 'string' ? options : (options && options.type) || 'text';
      const r = await native('kv.get', { ns: this.binding, key: String(key) });
      return r == null ? null : decodeKV(r.value, type);
    }
    async getWithMetadata(key, options) {
      const type = typeof options === 'string' ? options : (options && options.type) || 'text';
      const r = await native('kv.get', { ns: this.binding, key: String(key) });
      if (r == null) return { value: null, metadata: null };
      return { value: decodeKV(r.value, type), metadata: r.metadata == null ? null : JSON.parse(r.metadata) };
    }
    async put(key, value, options = {}) {
      let expiration = options.expiration;
      if (options.expirationTtl) expiration = Math.floor(Date.now() / 1000) + Number(options.expirationTtl);
      await native('kv.put', {
        ns: this.binding, key: String(key), value: toBase64(await bytesOf(value)),
        expiration: expiration ?? null, metadata: options.metadata === undefined ? null : JSON.stringify(options.metadata),
      });
    }
    async delete(key) { await native('kv.delete', { ns: this.binding, key: String(key) }); }
    list(options = {}) {
      return native('kv.list', { ns: this.binding, prefix: options.prefix || '', limit: options.limit || 1000, cursor: options.cursor || null });
    }
  }

  // MARK: 静态文件
  const assets = {
    async fetch(input, init) {
      const request = new Request(input, init);
      const r = await native('assets', { url: request.url });
      return new Response(r.status === 304 ? null : fromBase64(r.body), { status: r.status, headers: r.headers });
    },
  };

  // MARK: 入口
  let worker = null;
  let env = null;

  window.__aetherBackend = {
    async load(main, config) {
      env = { ...config.vars };
      for (const b of config.d1) env[b] = new D1Database(b);
      for (const b of config.kv) env[b] = new KVNamespace(b);
      if (config.assets) env[config.assets] = assets;
      const mod = await import(main);
      worker = mod.default;
      if (!worker || typeof worker.fetch !== 'function') {
        throw new Error(`${main} 没有 export default { fetch }（只支持 ES module 写法）`);
      }
      return true;
    },

    // 原生把前端的请求交给后端：req = { url, method, headers: [[k, v]], body: base64 | null }
    async handle(req) {
      const waits = [];
      const ctx = {
        waitUntil: (p) => { waits.push(Promise.resolve(p).catch((e) => console.error('waitUntil:', e))); },
        passThroughOnException: () => {},
        props: {},
      };
      const hasBody = req.body != null && !['GET', 'HEAD'].includes(req.method);
      const request = new Request(req.url, { method: req.method, headers: req.headers, body: hasBody ? fromBase64(req.body) : null });
      let response;
      try {
        response = await worker.fetch(request, env, ctx);
      } catch (e) {
        console.error(e);
        return { status: 500, headers: [['content-type', 'text/plain; charset=utf-8']], body: toBase64(new TextEncoder().encode(`Worker threw exception: ${format(e)}`)) };
      }
      if (!(response instanceof Response)) {
        const text = `后端返回的不是 Response：${format(response)}`;
        console.error(text);
        return { status: 500, headers: [['content-type', 'text/plain; charset=utf-8']], body: toBase64(new TextEncoder().encode(text)) };
      }
      const body = new Uint8Array(await response.arrayBuffer());
      Promise.all(waits);
      return { status: response.status, headers: [...response.headers], body: toBase64(body) };
    },
  };

  window.addEventListener('error', (e) => native('console', { level: 'error', text: `${e.message} (${e.filename}:${e.lineno})` }).catch(() => {}));
  window.addEventListener('unhandledrejection', (e) => native('console', { level: 'error', text: `Unhandled rejection: ${format(e.reason)}` }).catch(() => {}));
})();
