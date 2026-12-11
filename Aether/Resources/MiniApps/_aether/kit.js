// Aether 小应用小工具：aether-app://<id>/_aether/kit.js
// h() 建元素、格式化时间、提示。没有框架依赖，单文件应用直接用。
(() => {
  const h = (tag, props, ...children) => {
    const el = document.createElement(tag);
    for (const [k, v] of Object.entries(props || {})) {
      if (v == null || v === false) continue;
      if (k === 'class') el.className = v;
      else if (k === 'style' && typeof v === 'object') Object.assign(el.style, v);
      else if (k.startsWith('on')) el.addEventListener(k.slice(2).toLowerCase(), v);
      else if (k === 'html') el.innerHTML = v;
      else el.setAttribute(k, v === true ? '' : v);
    }
    for (const c of children.flat(Infinity)) {
      if (c == null || c === false) continue;
      el.append(c instanceof Node ? c : document.createTextNode(String(c)));
    }
    return el;
  };

  const pad = (n) => String(n).padStart(2, '0');
  const fmt = {
    time: (ms) => { const d = new Date(ms); return `${pad(d.getHours())}:${pad(d.getMinutes())}`; },
    date: (ms) => { const d = new Date(ms); return `${d.getMonth() + 1}月${d.getDate()}日`; },
    ago(ms) {
      const s = Math.round((Date.now() - ms) / 1000);
      if (s < 60) return '刚刚';
      if (s < 3600) return `${Math.floor(s / 60)} 分钟前`;
      if (s < 86400) return `${Math.floor(s / 3600)} 小时前`;
      return `${Math.floor(s / 86400)} 天前`;
    },
    host(url) { try { return new URL(url).hostname.replace(/^www\.|^m\./, ''); } catch { return url; } },
    num: (n) => n.toLocaleString(),
  };

  const toast = (text) => {
    if (window.aether) { window.aether.ui.toast({ text }).catch(() => {}); return; }
    const el = h('div', { class: 'toast' }, text);
    document.body.append(el);
    setTimeout(() => el.remove(), 2300);
  };

  /// 不在 Aether 里打开时（例如电脑浏览器调试）给出提示
  const requireAether = (root = document.querySelector('.app')) => {
    if (window.aether) return true;
    root?.prepend(h('div', { class: 'banner' }, '需要在 Aether 浏览器里打开才能使用浏览器能力。'));
    return false;
  };

  const json = (value) => JSON.stringify(value, null, 2);

  /// 存数据用 localStorage（每个小应用是独立的源）。以前存在 aether.storage 里的，第一次读时搬过来
  const store = {
    async get(key) {
      const raw = localStorage.getItem(key);
      if (raw !== null) { try { return JSON.parse(raw); } catch { return null; } }
      const old = window.aether ? await window.aether.storage.get({ key }).catch(() => null) : null;
      if (old != null) store.set(key, old);
      return old;
    },
    set(key, value) {
      try { localStorage.setItem(key, JSON.stringify(value)); } catch {}
    },
  };

  window.kit = { h, fmt, toast, requireAether, json, store };
})();
