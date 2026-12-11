// Agent 会话：一个应用一个会话，历史存在 <data>/agent/<id>.json。
// 同一时间每个会话最多跑一轮；运行中的事件带序号存在内存里，客户端断线重连时按序号续上
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { complete, availableModels, defaultModel, describeError } from './models.js';
import { TOOLS, runTool, phoneTools } from './tools.js';
import { SYSTEM_PROMPT, PHONE_PROMPT } from './prompt.js';
import { AppError, ID_PATTERN } from '../apps.js';
import { PhoneClient } from '../devices.js';

const MAX_STEPS = Number(process.env.AETHER_AGENT_MAX_STEPS ?? 60);
const MAX_EVENTS = 5000;

export class AgentSessions {
  /** id → { events: [], seq, listeners: Set, controller, running } */
  live = new Map();

  /** id → 手机最近一张截图 { mime, data }（预览用） */
  shots = new Map();

  constructor(dataDir, store, devices) {
    this.dir = path.join(dataDir, 'agent');
    this.store = store;
    this.devices = devices;
    fs.mkdirSync(this.dir, { recursive: true });
  }

  file(id) {
    if (!ID_PATTERN.test(id)) throw new AppError(`应用 id 只能用小写字母、数字和 -：${id}`);
    return path.join(this.dir, `${id}.json`);
  }

  load(id) {
    const f = this.file(id);
    if (!fs.existsSync(f)) return null;
    return JSON.parse(fs.readFileSync(f, 'utf8'));
  }

  save(session) {
    session.updatedAt = new Date().toISOString();
    const f = this.file(session.id);
    fs.writeFileSync(f + '.tmp', JSON.stringify(session));
    fs.renameSync(f + '.tmp', f);
  }

  list() {
    return fs.readdirSync(this.dir).filter((f) => f.endsWith('.json')).map((f) => {
      const s = JSON.parse(fs.readFileSync(path.join(this.dir, f), 'utf8'));
      const first = s.messages.find((m) => m.role === 'user');
      const manifest = this.store.exists(s.id) ? this.store.manifest(s.id) : {};
      return {
        id: s.id, name: s.phoneApp?.name ?? manifest.name ?? s.id, icon: s.phoneApp?.icon ?? manifest.icon, title: first?.text.slice(0, 80) ?? '',
        url: this.url(s), phone: !!s.phone, updatedAt: s.updatedAt, running: this.live.get(s.id)?.running ?? false, usage: s.usage,
      };
    }).sort((a, b) => (b.updatedAt ?? '').localeCompare(a.updatedAt ?? ''));
  }

  /** 本地小应用在手机上，用 aether-app:// 打开（只在 Aether 里能打开） */
  url(s) {
    return s.phone ? `aether-app://${s.id}/` : this.store.publicURL(s.id);
  }

  /** 给客户端看的历史：去掉模型私有的字段 */
  view(id) {
    const s = this.load(id);
    if (!s) throw new AppError(`没有这个会话：${id}`);
    const live = this.live.get(id);
    return {
      id, url: this.url(s), phone: !!s.phone, model: s.model, usage: s.usage, running: live?.running ?? false, seq: live?.seq ?? 0,
      // 正在跑时：界面先显示前 count 条，再从 seq 起重放这一轮的事件
      run: live?.running ? live.runStart : null,
      manifest: s.phone ? { name: s.phoneApp?.name, icon: s.phoneApp?.icon } : this.store.exists(id) ? this.store.manifest(id) : null,
      messages: s.messages.map((m) => m.role === 'assistant'
        ? {
          role: 'assistant', text: m.text, time: m.time, thinking: m.thinking?.slice(0, 20000), thinkingMs: m.thinkingMs,
          toolCalls: m.toolCalls?.map((c) => ({ id: c.id, name: c.name, input: summarize(c.input) })),
        }
        : m.role === 'tool' ? { role: 'tool', time: m.time, results: m.results.map((r) => ({ id: r.id, isError: r.isError, content: r.content.slice(0, 400) })) }
          : m),
    };
  }

  /** 新会话：没给 id 就生成一个 */
  create({ id } = {}) {
    id ??= `app-${crypto.randomBytes(3).toString('hex')}`;
    if (this.load(id)) throw new AppError(`会话已存在：${id}`);
    this.store.create(id);
    const session = { id, model: defaultModel()?.id, messages: [], usage: { input: 0, cached: 0, output: 0 }, createdAt: new Date().toISOString() };
    this.save(session);
    return session;
  }

  remove(id) {
    this.stop(id);
    fs.rmSync(this.file(id), { force: true });
    this.live.delete(id);
  }

  // MARK: - 事件

  liveState(id) {
    let l = this.live.get(id);
    if (!l) this.live.set(id, (l = { events: [], seq: 0, listeners: new Set(), running: false }));
    return l;
  }

  emit(id, event) {
    const l = this.liveState(id);
    const e = { seq: ++l.seq, time: Date.now(), ...event };
    l.events.push(e);
    if (l.events.length > MAX_EVENTS) l.events.splice(0, l.events.length - MAX_EVENTS);
    for (const fn of l.listeners) fn(e);
  }

  /** 订阅：先补发 after 之后的事件，再实时推送。返回取消函数 */
  subscribe(id, after, fn) {
    const l = this.liveState(id);
    for (const e of l.events) if (e.seq > after) fn(e);
    l.listeners.add(fn);
    return () => l.listeners.delete(fn);
  }

  // MARK: - 运行

  /** 用户发一条消息，开始一轮。返回时这一轮已经在后台跑了 */
  send(id, { text, model: modelID, userId }) {
    const session = this.load(id) ?? this.create({ id });
    const l = this.liveState(id);
    if (l.running) throw new AppError('上一轮还没结束');
    const model = availableModels().find((m) => m.id === (modelID ?? session.model)) ?? defaultModel();
    if (!model) throw new AppError('服务器没有配置任何模型的 API Key');
    if (!text?.trim()) throw new AppError('消息不能为空');
    session.model = model.id;
    session.messages.push({ role: 'user', text: text.trim(), time: new Date().toISOString() });
    this.save(session);

    l.running = true;
    l.controller = new AbortController();
    this.emit(id, { type: 'run_start', model: model.id, text: text.trim() });
    l.runStart = { seq: l.seq, count: session.messages.length - 1 };
    this.#run(session, model, l.controller.signal, userId)
      .catch((e) => this.emit(id, { type: 'error', message: describeError(e) }))
      .finally(() => {
        l.running = false;
        l.controller = null;
        this.emit(id, { type: 'run_end' });
      });
    return { id, seq: l.seq };
  }

  stop(id) {
    this.live.get(id)?.controller?.abort();
  }

  /** 手机上的小应用的截图：fresh 时让手机现拍一张（没打开就先打开） */
  async screenshot(id, userId, fresh) {
    const s = this.load(id);
    if (!s?.phone) throw new AppError('这个应用不在手机上');
    if (fresh) {
      const phone = new PhoneClient(this.devices, userId);
      const call = async (name, args) => {
        const r = await phone.rpc('tools/call', { name, arguments: args });
        const text = (r.content ?? []).filter((c) => c.type === 'text').map((c) => c.text).join('\n');
        if (r.isError) throw new AppError(text || '手机返回了错误');
        return r.content ?? [];
      };
      const tabs = JSON.parse((await call('tabs_list', {})).find((c) => c.type === 'text')?.text ?? '[]');
      let tab = tabs.find((t) => t.app === id)?.id;
      if (!tab) tab = JSON.parse((await call('miniapps_open', { id })).find((c) => c.type === 'text')?.text ?? '{}').id;
      const image = (await call('page_screenshot', { tab })).find((c) => c.type === 'image');
      if (image) this.shots.set(id, { mime: image.mimeType, data: image.data });
    }
    return this.shots.get(id) ?? null;
  }

  async #run(session, model, signal, userId) {
    const id = session.id;
    const ctx = {
      id, store: this.store, changed: new Set(),
      markPhone: () => { session.phone = true; },
      screenshot: (img) => { this.shots.set(id, img); this.emit(id, { type: 'screenshot' }); },
    };
    const runUsage = { input: 0, cached: 0, output: 0 };
    // 用户的手机在线：加上手机的工具和说明
    let tools = TOOLS, system = SYSTEM_PROMPT;
    const phone = userId && this.devices ? new PhoneClient(this.devices, userId) : null;
    if (phone?.device) {
      try {
        const init = await phone.rpc('initialize', { protocolVersion: '2025-06-18', clientInfo: { name: 'aether-studio' } });
        const list = await phone.rpc('tools/list');
        tools = [...TOOLS, ...phoneTools(list.tools ?? [])];
        system = SYSTEM_PROMPT + PHONE_PROMPT + (init.instructions ?? '');
        ctx.phone = phone;
      } catch (e) {
        if (session.phone) throw e;
      }
    }
    if (session.phone && !ctx.phone) {
      throw new AppError('这个应用在你的手机上：在手机上打开 Aether（设置 → 开发者连接 → 允许 Aether Studio 在这台手机上开发）再继续');
    }
    try {
      for (let step = 0; step < MAX_STEPS; step++) {
        const result = await complete(model, {
          system, tools, messages: session.messages, signal,
          on: {
            text: (delta) => this.emit(id, { type: 'text', delta }),
            thinking: (delta) => this.emit(id, { type: 'thinking', delta }),
            toolPending: (name) => this.emit(id, { type: 'tool_pending', name }),
          },
        });
        for (const k of Object.keys(runUsage)) {
          runUsage[k] += result.usage[k];
          session.usage[k] = (session.usage[k] ?? 0) + result.usage[k];
        }
        this.emit(id, { type: 'usage', run: runUsage, total: session.usage });

        if (result.stop === 'length' && result.toolCalls.length) {
          // 工具参数被截断了，不执行，让模型分几次写
          session.messages.push({ role: 'assistant', text: result.text, toolCalls: [] });
          session.messages.push({ role: 'user', text: '（系统提示：上一次输出太长被截断了，工具没有执行。把大文件拆成几个文件，或者先写骨架再用 edit_file 补充。）' });
          this.save(session);
          continue;
        }
        session.messages.push({
          role: 'assistant', text: result.text, toolCalls: result.toolCalls, anthropic: result.anthropic, model: model.id,
          thinking: result.thinking || undefined, thinkingMs: result.thinkingMs || undefined, time: new Date().toISOString(),
        });
        this.save(session);
        if (result.stop === 'refusal') {
          this.emit(id, { type: 'error', message: '模型拒绝了这个请求' });
          break;
        }
        if (!result.toolCalls.length) break;

        // 同一轮的多个工具调用按顺序执行（写文件之间可能有依赖），结果放在一条消息里返回
        const results = [];
        for (const call of result.toolCalls) {
          if (signal.aborted) {
            results.push({ id: call.id, content: '用户停止了', isError: true });
            continue;
          }
          this.emit(id, { type: 'tool_start', id: call.id, name: call.name, input: summarize(call.input) });
          const r = await runTool(ctx, call, tools);
          results.push({ id: call.id, ...r });
          if (call.name === 'phone_miniapps_write' && !r.isError) {
            // 名字、图标记在会话里（服务器上没有这个应用的 manifest）
            const a = call.input ?? {};
            if (a.name || a.icon) session.phoneApp = { ...session.phoneApp, ...(a.name && { name: a.name }), ...(a.icon && { icon: a.icon }) };
          }
          this.emit(id, { type: 'tool_end', id: call.id, name: call.name, isError: r.isError, content: r.content.slice(0, 600), phone: call.name.startsWith('phone_') || undefined });
        }
        session.messages.push({ role: 'tool', results, time: new Date().toISOString() });
        this.save(session);
        if (signal.aborted) throw Object.assign(new Error('已停止'), { name: 'AbortError' });
        if (step === MAX_STEPS - 1) this.emit(id, { type: 'error', message: `已经跑了 ${MAX_STEPS} 步，先停一下。可以让它继续。` });
      }
    } finally {
      // 停在一半时补齐工具结果，保证历史能接着用
      const last = session.messages.at(-1);
      if (last?.role === 'assistant' && last.toolCalls?.length) {
        session.messages.push({ role: 'tool', results: last.toolCalls.map((c) => ({ id: c.id, content: '用户停止了', isError: true })) });
      }
      this.save(session);
      if (ctx.changed.size) this.emit(id, { type: 'files_changed', paths: [...ctx.changed] });
    }
  }
}

/** 工具参数的简短版本（给界面显示，不带整个文件内容） */
function summarize(input) {
  if (!input || typeof input !== 'object') return input;
  // 改了多少行，界面上显示成 +12 −3
  const lines = (s) => (typeof s === 'string' && s ? s.split('\n').length : 0);
  const out = typeof input.content === 'string' ? { stats: { add: lines(input.content), del: 0 } }
    : typeof input.new_text === 'string' ? { stats: { add: lines(input.new_text), del: lines(input.old_text) } } : {};
  for (const [k, v] of Object.entries(input)) {
    out[k] = typeof v === 'string' && v.length > 200 ? `${v.slice(0, 200)}…（${v.length} 字符）` : v;
  }
  return out;
}
