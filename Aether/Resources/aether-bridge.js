// window.aether：小应用调用浏览器能力的入口。只在 aether-app:// 页面的主框架里出现，
// 原生一侧还会再校验来源和权限。用法：
//   await aether.tabs.list()
//   await aether.page.click({ text: '登录' })
//   await aether.call('history.list', { limit: 20 })
(() => {
  if (location.protocol !== 'aether-app:' || window.top !== window) return;
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.aetherAPI;
  if (!handler) return;

  const call = (method, params = {}) => handler.postMessage({ method, params: params ?? {} })
    .catch((e) => { throw new Error(typeof e === 'string' ? e : (e && e.message) || String(e)); });

  // aether.<命名空间>.<方法>(参数) → call('<命名空间>.<方法>', 参数)
  const namespace = (ns) => new Proxy({}, {
    get: (_, name) => (typeof name === 'string' && name !== 'then' ? (params) => call(`${ns}.${name}`, params) : undefined),
  });
  const cache = {};
  window.aether = new Proxy({ call, describe: () => call('aether.describe'), version: 1 }, {
    get: (target, name) => {
      if (name in target) return target[name];
      if (typeof name !== 'string' || name === 'then') return undefined;
      return (cache[name] ||= namespace(name));
    },
  });
  // console 输出同时交给原生，开发工具（miniapps.logs）能看到
  const format = (v) => {
    if (typeof v === 'string') return v;
    if (v instanceof Error) return v.stack ? `${v}\n${v.stack}` : String(v);
    try { return JSON.stringify(v); } catch { return String(v); }
  };
  const log = (level, text) => handler.postMessage({ method: '__console', params: { level, text } }).catch(() => {});
  for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
    const original = console[level].bind(console);
    console[level] = (...args) => { original(...args); log(level, args.map(format).join(' ')); };
  }
  window.addEventListener('error', (e) => log('error', `${e.message} (${e.filename}:${e.lineno})`));
  window.addEventListener('unhandledrejection', (e) => log('error', `Unhandled rejection: ${format(e.reason)}`));

  window.dispatchEvent(new Event('aetherready'));
})();
