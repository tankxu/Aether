// Aether 网页驱动：读取网页结构、模拟点击和输入。
// 跑在独立的 content world（aether-driver）里：网页脚本看不到它、也改不了它用到的原生方法。
// DOM 事件是跨 world 的，网页（包括 React / Vue）照常收到这些事件。
(() => {
  if (window.__aetherDriver) return;

  const INTERACTIVE = [
    'a[href]', 'button', 'input:not([type=hidden])', 'select', 'textarea', 'summary', 'label[for]',
    '[role=button]', '[role=link]', '[role=checkbox]', '[role=radio]', '[role=switch]', '[role=tab]',
    '[role=menuitem]', '[role=option]', '[role=textbox]', '[role=searchbox]', '[role=combobox]',
    '[contenteditable=""]', '[contenteditable=true]', '[onclick]', '[tabindex]:not([tabindex="-1"])',
  ].join(',');

  // 元素编号：同一个元素多次快照编号不变；元素被移除后编号失效
  const refs = new Map();
  const ids = new WeakMap();
  let nextRef = 1;
  const refOf = (el) => {
    let id = ids.get(el);
    if (!id) {
      id = nextRef++;
      ids.set(el, id);
      refs.set(id, new WeakRef(el));
    }
    return id;
  };

  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();

  const visible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width < 1 || r.height < 1) return false;
    const s = getComputedStyle(el);
    return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity) > 0.05;
  };

  const roleOf = (el) => {
    const explicit = el.getAttribute('role');
    if (explicit) return explicit;
    if (el.isContentEditable) return 'textbox';
    switch (el.tagName) {
      case 'A': return 'link';
      case 'BUTTON': case 'SUMMARY': return 'button';
      case 'SELECT': return 'combobox';
      case 'TEXTAREA': return 'textbox';
      case 'LABEL': return 'label';
      case 'INPUT':
        return ({ checkbox: 'checkbox', radio: 'radio', submit: 'button', button: 'button', reset: 'button',
          image: 'button', range: 'slider', search: 'searchbox' })[el.type] || 'textbox';
      default: return 'generic';
    }
  };

  const nameOf = (el) => {
    const label = el.labels && el.labels[0] ? el.labels[0].innerText : '';
    const buttonValue = el.tagName === 'INPUT' && ['button', 'submit', 'reset'].includes(el.type) ? el.value : '';
    const labelledBy = el.getAttribute('aria-labelledby');
    const byId = labelledBy ? labelledBy.split(/\s+/).map((id) => document.getElementById(id)?.innerText || '').join(' ') : '';
    const img = el.querySelector && el.querySelector('img[alt]');
    return clean(el.getAttribute('aria-label') || byId || label || buttonValue || el.getAttribute('placeholder')
      || el.getAttribute('title') || el.innerText || el.getAttribute('alt') || (img && img.alt) || el.getAttribute('name') || '').slice(0, 100);
  };

  const describe = (el) => {
    const r = el.getBoundingClientRect();
    const d = {
      ref: refOf(el),
      role: roleOf(el),
      name: nameOf(el),
      tag: el.tagName.toLowerCase(),
      inView: r.bottom > 0 && r.top < innerHeight && r.right > 0 && r.left < innerWidth,
      rect: [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)],
    };
    if (['INPUT', 'TEXTAREA', 'SELECT'].includes(el.tagName) && !['checkbox', 'radio', 'submit', 'button'].includes(el.type)) {
      d.value = el.type === 'password' ? '•'.repeat(el.value.length) : String(el.value).slice(0, 200);
    }
    if (el.type === 'checkbox' || el.type === 'radio') d.checked = el.checked;
    if (el.getAttribute('aria-checked')) d.checked = el.getAttribute('aria-checked') === 'true';
    if (el.disabled || el.getAttribute('aria-disabled') === 'true') d.disabled = true;
    if (el.tagName === 'A') d.href = el.href;
    if (el.tagName === 'SELECT') d.options = [...el.options].slice(0, 40).map((o) => o.text);
    return d;
  };

  const interactive = () => [...document.querySelectorAll(INTERACTIVE)].filter(visible);

  // 找元素：ref（快照里的编号）> selector > text（按可见文字 / 名字匹配，先精确后包含）
  const find = (t = {}) => {
    if (t.ref != null) {
      const el = refs.get(Number(t.ref))?.deref();
      if (!el || !el.isConnected) throw new Error(`元素 #${t.ref} 已经不在页面上，请重新获取快照`);
      return el;
    }
    if (t.selector) {
      const all = [...document.querySelectorAll(t.selector)];
      const el = all.find(visible) || all[0];
      if (!el) throw new Error(`找不到元素：${t.selector}`);
      return el;
    }
    if (t.text != null) {
      const want = clean(String(t.text)).toLowerCase();
      let pool = interactive();
      if (t.role) pool = pool.filter((el) => roleOf(el) === t.role);
      const exact = pool.find((el) => nameOf(el).toLowerCase() === want);
      if (exact) return exact;
      const partial = pool.find((el) => nameOf(el).toLowerCase().includes(want));
      if (partial) return partial;
      // 不是可交互元素也行（例如带点击事件的 div）：找文字最贴合的那个
      const leaf = [...document.body.querySelectorAll('*')].filter((el) => visible(el)
        && clean(el.innerText).toLowerCase().includes(want))
        .sort((a, b) => a.innerText.length - b.innerText.length)[0];
      if (leaf) return leaf;
      throw new Error(`页面上找不到“${t.text}”`);
    }
    throw new Error('需要 ref、selector 或 text 之一来指定元素');
  };

  // 滚到中间，返回元素中心点（视口坐标）和视口信息，原生据此画点击涟漪
  const aim = (el) => {
    el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'auto' });
    const r = el.getBoundingClientRect();
    const x = r.left + r.width / 2;
    const y = r.top + r.height / 2;
    const v = window.visualViewport;
    return { x, y, viewport: { left: v ? v.offsetLeft : 0, top: v ? v.offsetTop : 0, width: v ? v.width : innerWidth } };
  };

  const fire = (el, type, x, y, Ctor = MouseEvent) => el.dispatchEvent(new Ctor(type, {
    bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y,
    button: 0, buttons: type.endsWith('down') ? 1 : 0, pointerId: 1, pointerType: 'touch', isPrimary: true, detail: 1,
  }));

  async function click(target) {
    const el = find(target);
    if (el.disabled) throw new Error(`“${nameOf(el)}”不可点击（disabled）`);
    const at = aim(el);
    // 实际落点上的元素（可能是按钮里的图标）
    const top = document.elementFromPoint(at.x, at.y);
    const hit = top && (top === el || el.contains(top)) ? top : el;
    fire(hit, 'pointerdown', at.x, at.y, PointerEvent);
    fire(hit, 'mousedown', at.x, at.y);
    if (typeof el.focus === 'function') el.focus({ preventScroll: true });
    fire(hit, 'pointerup', at.x, at.y, PointerEvent);
    fire(hit, 'mouseup', at.x, at.y);
    // click 事件会触发默认行为：跟随链接、勾选、提交表单
    fire(hit, 'click', at.x, at.y);
    return { ...describe(el), ...at };
  }

  // 用原生 setter 赋值：React 等框架靠比较“实际值”和自己记录的值来发 onChange
  const setValue = (el, value) => {
    const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype
      : el instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
    Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, value);
  };

  const key = (el, type, k) => el.dispatchEvent(new KeyboardEvent(type, {
    key: k, code: k.length === 1 ? `Key${k.toUpperCase()}` : k, bubbles: true, cancelable: true, composed: true,
  }));

  async function type(target, { text = '', clear = true, delay = 25, submit = false } = {}) {
    const el = find(target);
    const at = aim(el);
    el.focus();
    if (el.isContentEditable) {
      if (clear) document.execCommand('selectAll', false);
      for (const ch of String(text)) {
        key(el, 'keydown', ch);
        document.execCommand('insertText', false, ch);
        key(el, 'keyup', ch);
        if (delay) await sleep(delay);
      }
    } else {
      if (!('value' in el)) throw new Error(`“${nameOf(el)}”不是输入框`);
      if (clear && el.value) {
        setValue(el, '');
        el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'deleteContentBackward' }));
      }
      for (const ch of String(text)) {
        key(el, 'keydown', ch);
        setValue(el, el.value + ch);
        el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: ch }));
        key(el, 'keyup', ch);
        if (delay) await sleep(delay);
      }
      el.dispatchEvent(new Event('change', { bubbles: true }));
    }
    if (submit) await press({ key: 'Enter' });
    return { ...describe(el), ...at };
  }

  async function press({ key: k = 'Enter' } = {}) {
    const el = document.activeElement || document.body;
    const down = key(el, 'keydown', k);
    if (k === 'Enter') key(el, 'keypress', k);
    key(el, 'keyup', k);
    // 合成的 Enter 不会自动提交表单，补上（网页 preventDefault 了就不提交）
    if (down && k === 'Enter' && el.form && el.tagName === 'INPUT') {
      if (el.form.requestSubmit) el.form.requestSubmit(); else el.form.submit();
    }
    return { key: k, target: el === document.body ? null : describe(el) };
  }

  async function select(target, { value } = {}) {
    const el = find(target);
    if (!(el instanceof HTMLSelectElement)) throw new Error(`“${nameOf(el)}”不是下拉框`);
    const want = String(value);
    const option = [...el.options].find((o) => o.value === want) || [...el.options].find((o) => clean(o.text) === want)
      || [...el.options].find((o) => clean(o.text).includes(want));
    if (!option) throw new Error(`下拉框里没有“${value}”`);
    const at = aim(el);
    setValue(el, option.value);
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return { ...describe(el), ...at };
  }

  function scroll({ to, dy, ref, selector, text } = {}) {
    if (ref != null || selector || text) find({ ref, selector, text }).scrollIntoView({ block: 'center', behavior: 'smooth' });
    else if (to === 'top') scrollTo({ top: 0, behavior: 'smooth' });
    else if (to === 'bottom') scrollTo({ top: document.documentElement.scrollHeight, behavior: 'smooth' });
    else scrollBy({ top: dy ?? innerHeight * 0.8, behavior: 'smooth' });
    return { scrollY: Math.round(scrollY), scrollHeight: document.documentElement.scrollHeight };
  }

  const pageHasText = (t) => clean(document.body ? document.body.innerText : '').toLowerCase().includes(clean(t).toLowerCase());

  async function waitFor({ text, selector, gone = false, timeout = 8000 } = {}) {
    const start = Date.now();
    const present = () => (selector ? [...document.querySelectorAll(selector)].some(visible) : pageHasText(text));
    while (Date.now() - start < timeout) {
      if (present() !== gone) return { ok: true, ms: Date.now() - start };
      await sleep(120);
    }
    throw new Error(`等待超时（${timeout}ms）：${gone ? '仍然有' : '没有出现'}${selector || `“${text}”`}`);
  }

  // 断言：页面有某段文字 / 元素数量 / 输入框的值 / 勾选状态
  function check({ text, notText, selector, count, value, checked } = {}) {
    if (text != null && !pageHasText(text)) throw new Error(`页面上没有“${text}”`);
    if (notText != null && pageHasText(notText)) throw new Error(`页面上不应该有“${notText}”`);
    if (selector) {
      const all = [...document.querySelectorAll(selector)].filter(visible);
      if (count != null && all.length !== count) throw new Error(`${selector} 有 ${all.length} 个，期望 ${count} 个`);
      if (count == null && !all.length) throw new Error(`找不到 ${selector}`);
      if (value != null && all[0].value !== String(value)) throw new Error(`${selector} 的值是“${all[0].value}”，期望“${value}”`);
      if (checked != null && !!all[0].checked !== checked) throw new Error(`${selector} ${checked ? '没有' : '不应该'}被勾选`);
    }
    return { ok: true };
  }

  function snapshot({ limit = 150, inViewOnly = false } = {}) {
    const all = interactive();
    const elements = [];
    for (const el of all) {
      const d = describe(el);
      if (inViewOnly && !d.inView) continue;
      elements.push(d);
      if (elements.length >= limit) break;
    }
    const headings = [...document.querySelectorAll('h1,h2,h3')].filter(visible).slice(0, 30)
      .map((h) => ({ level: Number(h.tagName[1]), text: clean(h.innerText).slice(0, 120) }));
    return {
      url: location.href, title: document.title, lang: document.documentElement.lang || '',
      viewport: { width: innerWidth, height: innerHeight, scrollY: Math.round(scrollY), scrollHeight: document.documentElement.scrollHeight },
      headings, elements, total: all.length,
      focused: document.activeElement && document.activeElement !== document.body ? describe(document.activeElement) : null,
    };
  }

  function text({ max = 12000 } = {}) {
    const raw = document.body ? document.body.innerText : '';
    const t = raw.replace(/[ \t]+/g, ' ').replace(/\n\s*\n+/g, '\n\n').trim();
    return { url: location.href, title: document.title, text: t.slice(0, max), length: t.length, truncated: t.length > max };
  }

  function query({ selector, limit = 50 } = {}) {
    return [...document.querySelectorAll(selector)].slice(0, limit).map((el) => ({ ...describe(el), text: clean(el.innerText).slice(0, 300) }));
  }

  window.__aetherDriver = { snapshot, text, query, click, type, press, select, scroll, waitFor, check };
})();
