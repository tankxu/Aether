// Agent 的工具：都作用在一个应用上（会话绑定的应用 id）
import vm from 'node:vm';

const MAX_RESULT = 30_000;

const str = (description) => ({ type: 'string', description });

export const TOOLS = [
  {
    name: 'list_files', description: '列出应用里的全部文件（路径和大小）',
    schema: { type: 'object', properties: {}, required: [] },
    run: (ctx) => ctx.store.files(ctx.id).map((f) => `${f.path}  ${f.size}B`).join('\n') || '（空）',
  },
  {
    name: 'read_file', description: '读一个文件的内容',
    schema: { type: 'object', properties: { path: str('应用里的相对路径') }, required: ['path'] },
    run: (ctx, a) => {
      const f = ctx.store.read(ctx.id, a.path);
      return f.text ?? `（二进制文件，${Buffer.from(f.base64, 'base64').length} 字节）`;
    },
  },
  {
    name: 'write_file', description: '写入整个文件（新建或覆盖）。改已有文件的一小部分时用 edit_file',
    schema: { type: 'object', properties: { path: str('应用里的相对路径'), content: str('完整的文件内容') }, required: ['path', 'content'] },
    run: async (ctx, a) => {
      await ctx.store.putFile(ctx.id, a.path, Buffer.from(a.content, 'utf8'));
      ctx.changed.add(a.path);
      return `已写入 ${a.path}（${Buffer.byteLength(a.content)} 字节）`;
    },
  },
  {
    name: 'edit_file',
    description: '把文件里的一段文字替换成新的。old_text 必须和文件里的内容完全一致（包括缩进），并且只出现一次（replace_all 时可以多次）',
    schema: {
      type: 'object',
      properties: {
        path: str('应用里的相对路径'), old_text: str('要替换的原文'), new_text: str('替换成'),
        replace_all: { type: 'boolean', description: '替换所有出现的地方' },
      },
      required: ['path', 'old_text', 'new_text'],
    },
    run: async (ctx, a) => {
      const f = ctx.store.read(ctx.id, a.path);
      if (f.text === undefined) throw new Error('二进制文件不能编辑');
      const count = f.text.split(a.old_text).length - 1;
      if (count === 0) throw new Error('old_text 在文件里没找到，先 read_file 看一下现在的内容');
      if (count > 1 && !a.replace_all) throw new Error(`old_text 出现了 ${count} 次，多带一点上下文让它唯一，或者设 replace_all`);
      const next = a.replace_all ? f.text.split(a.old_text).join(a.new_text) : f.text.replace(a.old_text, () => a.new_text);
      await ctx.store.putFile(ctx.id, a.path, Buffer.from(next, 'utf8'));
      ctx.changed.add(a.path);
      return `已修改 ${a.path}（替换 ${a.replace_all ? count : 1} 处）`;
    },
  },
  {
    name: 'delete_file', description: '删除一个文件或目录',
    schema: { type: 'object', properties: { path: str('应用里的相对路径') }, required: ['path'] },
    run: async (ctx, a) => {
      await ctx.store.removeFile(ctx.id, a.path);
      ctx.changed.add(a.path);
      return `已删除 ${a.path}`;
    },
  },
  {
    name: 'set_app_info', description: '设置应用的名字、简介、图标（显示在 Aether 的应用列表里）',
    schema: {
      type: 'object',
      properties: {
        name: str('名字，简短'), description: str('一句话简介'),
        icon: {
          type: 'object', description: '图标',
          properties: { symbol: str('SF Symbol 名，比如 checklist、cart、book'), colors: { type: 'array', items: { type: 'string' }, description: '两个 #RRGGBB 渐变色' } },
        },
      },
      required: [],
    },
    run: (ctx, a) => {
      const changes = {};
      for (const k of ['name', 'description', 'icon']) if (a[k] !== undefined) changes[k] = a[k];
      ctx.store.updateManifest(ctx.id, changes);
      ctx.changed.add('manifest.json');
      return '已更新应用信息';
    },
  },
  {
    name: 'http_request',
    description: '请求应用（和访客访问走同一套路由：静态文件 + 后端）。用来测后端接口、确认页面能打开。写过文件后第一次请求会重启后端并执行新的迁移',
    schema: {
      type: 'object',
      properties: {
        method: str('默认 GET'), path: str('比如 /api/items?x=1'),
        headers: { type: 'object', description: '请求头' }, body: str('请求体（JSON 写成字符串）'),
      },
      required: ['path'],
    },
    run: async (ctx, a) => {
      const headers = { ...(a.body && { 'content-type': 'application/json' }), ...a.headers };
      const r = await ctx.store.request(ctx.id, { method: a.method ?? 'GET', path: a.path, headers, body: a.body });
      const type = r.headers['content-type'] ?? '';
      return `HTTP ${r.status}  ${type}\n${r.body}`;
    },
  },
  {
    name: 'check_page',
    description: '检查一个页面：列出它引用的本地脚本、样式、图片能不能加载，并编译页面里的 JavaScript 找语法错误。写完前端后一定要跑一次',
    schema: { type: 'object', properties: { path: str('页面路径，默认 /') }, required: [] },
    run: (ctx, a) => checkPage(ctx, a.path ?? '/'),
  },
  {
    name: 'read_logs', description: '后端最近的 console 输出、报错、启动和迁移记录',
    schema: { type: 'object', properties: { clear: { type: 'boolean', description: '读完清空，方便看下一次操作的日志' } }, required: [] },
    run: (ctx, a) => {
      const b = ctx.store.logBuffer(ctx.id);
      const lines = b.entries.slice(-80).map((e) => `[${e.level}] ${e.text}`).join('\n');
      if (a.clear) b.entries = [];
      return lines || '（没有日志）';
    },
  },
  {
    name: 'run_sql', description: '在应用的 D1 数据库上执行一条 SQL（查数据、确认迁移结果）',
    schema: { type: 'object', properties: { sql: str('SQL'), params: { type: 'array', items: {}, description: '绑定参数' } }, required: ['sql'] },
    run: async (ctx, a) => JSON.stringify(await ctx.store.sql(ctx.id, { sql: a.sql, params: a.params ?? [] }), null, 1),
  },
];

/** 按 schema 粗查参数（流式传参时服务端不校验，可能被截断） */
export function validate(tool, input) {
  if (!input || typeof input !== 'object' || input.__invalid_json !== undefined) return '参数不是合法的 JSON';
  for (const key of tool.schema.required) if (input[key] === undefined) return `缺少参数 ${key}`;
  for (const [key, spec] of Object.entries(tool.schema.properties)) {
    const v = input[key];
    if (v === undefined || !spec.type) continue;
    const ok = spec.type === 'array' ? Array.isArray(v) : spec.type === 'object' ? v && typeof v === 'object' && !Array.isArray(v) : typeof v === spec.type;
    if (!ok) return `参数 ${key} 应该是 ${spec.type}`;
  }
  return null;
}

/**
 * 手机上的工具（手机按“Aether Studio”授权给的列表），名字加 phone_ 前缀。
 * 小应用 id 固定是会话的 id，从参数里拿掉，免得 Agent 填错；读文件可以另给 id 看内置例子的源码
 */
export function phoneTools(list) {
  return list.map((t) => {
    const schema = structuredClone(t.inputSchema ?? { type: 'object', properties: {} });
    schema.properties ??= {};
    schema.required = (schema.required ?? []).filter((k) => k !== 'id');
    const readable = t.name === 'miniapps_read' || t.name === 'miniapps_files';
    const appScoped = t.name.startsWith('miniapps_') && 'id' in schema.properties;
    if (appScoped) {
      if (readable) schema.properties.id = { type: 'string', description: '默认是这个会话的小应用；填 transfer、snake 等内置例子可以看它们的源码' };
      else delete schema.properties.id;
    }
    return {
      name: `phone_${t.name}`, description: `【手机】${t.description}`, schema, phone: t.name,
      run: async (ctx, a) => {
        const args = { ...a };
        // 只有读文件可以看别的（内置例子）；写、调试一律是这个会话的小应用
        if (appScoped && (!readable || !args.id)) args.id = ctx.id;
        const r = await ctx.phone.rpc('tools/call', { name: t.name, arguments: args });
        const text = (r.content ?? []).filter((c) => c.type === 'text').map((c) => c.text).join('\n');
        const images = (r.content ?? []).filter((c) => c.type === 'image').map((c) => ({ mime: c.mimeType, data: c.data }));
        if (r.isError) throw new Error(text || '手机返回了错误');
        if (t.name === 'miniapps_write') ctx.markPhone();
        if (images.length) ctx.screenshot(images.at(-1));
        return { text: text || '（完成）', images };
      },
    };
  });
}

export async function runTool(ctx, call, tools = TOOLS) {
  const tool = tools.find((t) => t.name === call.name);
  if (!tool) return { content: `没有这个工具：${call.name}`, isError: true };
  const invalid = validate(tool, call.input);
  if (invalid) return { content: invalid, isError: true };
  try {
    const out = await tool.run(ctx, call.input);
    let content = typeof out === 'object' && out !== null ? out.text : String(out);
    if (content.length > MAX_RESULT) content = content.slice(0, MAX_RESULT) + `\n…（截断，共 ${content.length} 字符）`;
    return { content, isError: false, ...(out?.images?.length && { images: out.images }) };
  } catch (e) {
    return { content: e.message || String(e), isError: true };
  }
}

async function checkPage(ctx, path) {
  const page = await ctx.store.request(ctx.id, { path });
  const out = [`${path} → HTTP ${page.status}`];
  if (page.status !== 200 || !(page.headers['content-type'] ?? '').includes('html')) return out.concat(page.body.slice(0, 2000)).join('\n');
  const html = page.body;
  const base = new URL(path, 'https://app.local/');

  // 引用的本地资源
  const refs = new Set();
  for (const m of html.matchAll(/<(?:script|img|source|link)\b[^>]*?\s(?:src|href)\s*=\s*["']([^"']+)["']/gi)) refs.add(m[1]);
  const problems = [];
  for (const ref of refs) {
    if (/^(https?:)?\/\//.test(ref) || /^(data|blob|mailto|tel|javascript):/.test(ref) || ref.startsWith('#')) continue;
    const url = new URL(ref, base);
    const r = await ctx.store.request(ctx.id, { path: url.pathname + url.search });
    if (r.status >= 400) problems.push(`引用的 ${ref} → HTTP ${r.status}`);
    else if (/\.m?js$/.test(url.pathname)) {
      const err = compile(r.body, /type\s*=\s*["']module["']/i.test(html) ? 'module' : 'classic');
      if (err) problems.push(`${ref} 语法错误：${err}`);
    }
  }

  // 页面里的内联脚本
  let i = 0;
  for (const m of html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)) {
    i++;
    const attrs = m[1];
    if (/\bsrc\s*=/.test(attrs) || !m[2].trim()) continue;
    const type = (attrs.match(/type\s*=\s*["']([^"']+)["']/i) ?? [])[1];
    if (type && !/^(module|text\/javascript|application\/javascript)$/i.test(type)) continue;
    const err = compile(m[2], type === 'module' ? 'module' : 'classic');
    if (err) problems.push(`第 ${i} 个 <script> 语法错误：${err}`);
  }

  out.push(`引用资源 ${refs.size} 个，内联脚本 ${i} 个`);
  out.push(problems.length ? problems.join('\n') : '没发现问题（只检查了加载和语法，运行时错误要看页面本身）');
  return out.join('\n');
}

/** 只编译不运行，返回语法错误 */
function compile(code, kind) {
  try {
    if (kind === 'module') {
      // import / export 换成空行再按脚本编译（保留行号）；顶层 await 包进 async 函数
      const body = code.replace(/^\s*(import\s[^;]*?from\s*['"][^'"]+['"]|import\s*['"][^'"]+['"])\s*;?/gm, (s) => s.replace(/[^\n]/g, ' '))
        .replace(/^(\s*)export\s+(default\s+)?/gm, '$1');
      new vm.Script(`(async () => {\n${body}\n})`, { filename: 'page.js', lineOffset: -1 });
    } else {
      new vm.Script(code, { filename: 'page.js' });
    }
    return null;
  } catch (e) {
    const where = (e.stack ?? '').split('\n')[0];
    return `${e.message}${where.includes(':') ? `（${where}）` : ''}`;
  }
}
