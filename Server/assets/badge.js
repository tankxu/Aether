// 托管在 Aether 上的页面角落里的标识。Shadow DOM 隔离样式，只有标识本身能点。
//   默认在右下角，自动抬到底部固定的 tab 栏 / 按钮上面；往下滚动时让开，过几秒收成一个小星球。
//   页面可以在 <head> 里写 <meta name="aether-badge" content="bottom-left | top-right | top-left"> 换位置。
// 在 Aether Studio 的预览里打开时，还把页面报错（脚本异常、资源加载失败、接口 5xx）发给 Studio，方便一键让 Agent 修
(() => {
  if (window.__aetherBadge) return;
  window.__aetherBadge = true;
  const STUDIO = '__STUDIO_ORIGIN__';

  // MARK: - 报错转给 Studio 预览

  if (window.parent !== window) {
    const post = (kind, message) => {
      try {
        parent.postMessage({ aether: 'error', kind, message: String(message ?? '').slice(0, 800), path: location.pathname }, STUDIO);
      } catch {}
    };
    const describe = (x) => {
      if (x instanceof Error) return x.stack?.split('\n').slice(0, 4).join('\n') || `${x.name}: ${x.message}`;
      if (typeof x === 'object') { try { return JSON.stringify(x); } catch { return String(x); } }
      return String(x);
    };
    try { parent.postMessage({ aether: 'ready', path: location.pathname }, STUDIO); } catch {}
    addEventListener('error', (e) => {
      const t = e.target;
      if (t && t !== window && (t.src || t.href)) post('resource', t.src || t.href);
      else post('error', e.error ? describe(e.error) : `${e.message} (${(e.filename || '').split('/').pop()}:${e.lineno})`);
    }, true);
    addEventListener('unhandledrejection', (e) => post('promise', describe(e.reason)));
    const consoleError = console.error;
    console.error = function (...args) {
      post('console', args.map(describe).join(' '));
      return consoleError.apply(this, args);
    };
    const realFetch = window.fetch;
    if (realFetch) {
      window.fetch = async function (input, init) {
        const method = (init?.method || input?.method || 'GET').toUpperCase();
        const url = String(input?.url ?? input);
        try {
          const res = await realFetch.apply(this, arguments);
          if (res.status >= 500) post('network', `${method} ${url} → ${res.status}`);
          return res;
        } catch (err) {
          if (err?.name !== 'AbortError') post('network', `${method} ${url} → ${err?.message || err}`);
          throw err;
        }
      };
    }
  }

  // MARK: - 标识

  // 和 App 图标同一个带环星球；胶囊是深色的，所以用深色底那一版
  const PLANET = '<img src="/__aether/mark-dark.png?v=5" width="29" height="14" alt="">';

  const mount = () => {
    const where = (document.querySelector('meta[name="aether-badge"]')?.content || 'bottom-right').trim();
    const top = where.startsWith('top');
    const left = where.endsWith('left');
    const host = document.createElement('div');
    host.id = 'aether-badge';
    host.style.cssText = `all:initial;position:fixed;z-index:2147483647;pointer-events:none;${left ? 'left' : 'right'}:calc(12px + env(safe-area-inset-${left ? 'left' : 'right'}, 0px));`
      + `${top ? 'top' : 'bottom'}:calc(12px + env(safe-area-inset-${top ? 'top' : 'bottom'}, 0px));transition:transform .35s cubic-bezier(.2,.8,.2,1)`;
    const root = host.attachShadow({ mode: 'closed' });
    root.innerHTML = `
<style>
  a {
    pointer-events: auto; display: flex; align-items: center; gap: 0; height: 32px; padding: 0 3px; border-radius: 999px;
    background: rgba(18, 18, 22, .78); -webkit-backdrop-filter: blur(12px) saturate(150%); backdrop-filter: blur(12px) saturate(150%);
    box-shadow: 0 4px 16px rgba(0, 0, 0, .18);
    font: 500 12px/1 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", system-ui, sans-serif;
    color: rgba(255, 255, 255, .86); text-decoration: none; white-space: nowrap; -webkit-tap-highlight-color: transparent;
    opacity: 0; transform: translateY(${top ? -8 : 8}px) scale(.9);
    transition: opacity .3s, transform .35s cubic-bezier(.2, .8, .2, 1), background .2s;
  }
  a.in { opacity: 1; transform: none; }
  a.away { opacity: 0; transform: translateY(${top ? -12 : 12}px) scale(.9); pointer-events: none; }
  a:hover { background: rgba(18, 18, 22, .9); }
  img { flex: none; display: block; width: 29px; height: 14px; }
  .label { display: block; max-width: 0; overflow: hidden; opacity: 0; transition: max-width .4s cubic-bezier(.2, .8, .2, 1), opacity .25s, margin .4s; margin: 0; }
  a.open .label, a:hover .label, a:focus-visible .label { max-width: 140px; opacity: 1; margin: 0 7px 0 6px; }
  b { font-weight: 650; color: #fff; }
  @media (prefers-reduced-motion: reduce) { a, .label { transition: none; } }
  @media print { a { display: none; } }
</style>
<a href="${STUDIO}" target="_blank" rel="noopener" class="open" aria-label="Made with Aether">${PLANET}<span class="label">Made with <b>Aether</b></span></a>`;
    document.documentElement.appendChild(host);
    const badge = root.querySelector('a');
    requestAnimationFrame(() => requestAnimationFrame(() => badge.classList.add('in')));
    setTimeout(() => badge.classList.remove('open'), 4000);

    // 底部有固定的 tab 栏、按钮、输入栏时抬到它上面。
    // 找法：在标识所在的角落取几个点，看最上层的元素；往上找贴着屏幕底边、不超过 40% 屏高的那一块（就是“底栏”）。
    // 只认 fixed / sticky 的，或者整页不滚动（App 式布局）时里面有可点东西的，避免滚动正文时跟着乱跳
    const fixedish = (n) => {
      for (; n && n !== document.documentElement; n = n.parentElement) {
        const p = getComputedStyle(n).position;
        if (p === 'fixed' || p === 'sticky') return true;
      }
      return false;
    };
    const measure = () => {
      if (top) return 0;
      const W = innerWidth, H = innerHeight;
      const pageScrolls = (document.scrollingElement?.scrollHeight ?? 0) > H + 1;
      let barTop = H;
      for (const x of left ? [18, 60] : [W - 18, W - 60]) {
        for (const y of [H - 3, H - 22]) {
          const hit = document.elementsFromPoint(x, y).find((el) => el !== host && el !== document.documentElement && el !== document.body);
          let bar = null;
          for (let n = hit; n && n !== document.body && n !== document.documentElement; n = n.parentElement) {
            const r = n.getBoundingClientRect();
            if (r.height > H * 0.4 || r.bottom < H - 2 || r.bottom > H + 1) break;
            bar = n;
          }
          if (!bar) continue;
          const real = fixedish(bar) || (!pageScrolls && bar.querySelector('a, button, input, textarea, select, [role="tab"], [role="button"], [onclick]'));
          if (real) barTop = Math.min(barTop, bar.getBoundingClientRect().top);
        }
      }
      return barTop < H ? Math.round(H - barTop) : 0;
    };
    let lift = 0;
    let queued = false;
    const place = () => {
      if (queued) return;
      queued = true;
      requestAnimationFrame(() => {
        queued = false;
        const next = measure();
        if (next === lift) return;
        lift = next;
        // 抬起来时底栏一般已经让过了安全区，所以去掉安全区，只留 8px 间距
        host.style.transform = lift ? `translateY(calc(-${lift}px + 4px + env(safe-area-inset-bottom, 0px)))` : '';
      });
    };
    place();
    addEventListener('resize', place);
    addEventListener('load', place);
    let mutationTimer;
    new MutationObserver(() => { clearTimeout(mutationTimer); mutationTimer = setTimeout(place, 150); })
      .observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style', 'hidden'] });

    // 往下滚时让开，往上滚或停下来一会儿再出现。页面自己的滚动容器也算
    const last = new WeakMap();
    let idle;
    addEventListener('scroll', (e) => {
      const el = e.target === document ? document.scrollingElement : e.target;
      if (!el || el === host) return;
      const y = el.scrollTop, prev = last.get(el) ?? y;
      last.set(el, y);
      if (y - prev > 6) badge.classList.add('away');
      else if (prev - y > 6) badge.classList.remove('away');
      clearTimeout(idle);
      idle = setTimeout(() => { badge.classList.remove('away'); place(); }, 1200);
      place();
    }, { capture: true, passive: true });
  };
  document.body ? mount() : document.addEventListener('DOMContentLoaded', mount);
})();
