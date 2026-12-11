// 模型接入：Claude 走官方 SDK，DeepSeek 等走 OpenAI 兼容接口。
// 对话历史用中立格式存，发请求时再转成各家的格式，所以同一个会话中途可以换模型：
//   { role: 'user', text }
//   { role: 'assistant', text, toolCalls: [{ id, name, input }], anthropic?: 原始 content（含 thinking 块，原样回传） }
//   { role: 'tool', results: [{ id, content, isError }] }
import Anthropic from '@anthropic-ai/sdk';

/** 可用的模型：有对应 Key 的才列出来 */
export function availableModels() {
  const models = [];
  if (process.env.ANTHROPIC_API_KEY) {
    models.push(
      { id: 'claude-opus-5-5', label: 'Claude Opus 5.5', provider: 'anthropic' },
      { id: 'claude-sonnet-5-5', label: 'Claude Sonnet 5.5', provider: 'anthropic' },
      { id: 'claude-haiku-5-5', label: 'Claude Haiku 5.5', provider: 'anthropic' },
    );
  }
  if (process.env.DEEPSEEK_API_KEY) {
    models.push({
      id: 'deepseek-chat', label: 'DeepSeek', provider: 'openai',
      baseURL: process.env.DEEPSEEK_BASE_URL ?? 'https://api.deepseek.com', apiKey: process.env.DEEPSEEK_API_KEY,
    });
  }
  // 其他 OpenAI 兼容的模型（Kimi、通义、GLM、本地测试用的假模型……）：
  // AETHER_EXTRA_MODELS='[{"id":"kimi-k2","label":"Kimi","baseURL":"https://api.moonshot.cn/v1","apiKeyEnv":"MOONSHOT_API_KEY"}]'
  for (const m of JSON.parse(process.env.AETHER_EXTRA_MODELS || '[]')) {
    models.push({ ...m, provider: 'openai', apiKey: m.apiKeyEnv ? process.env[m.apiKeyEnv] : m.apiKey });
  }
  return models;
}

export function defaultModel() {
  const models = availableModels();
  return models.find((m) => m.id === process.env.AETHER_DEFAULT_MODEL) ?? models[0];
}

/**
 * 跑一轮模型调用（流式）。返回 { text, thinking, thinkingMs, toolCalls, anthropic?, stop, usage }。
 * on: { text(delta), thinking(delta), toolPending(name) }
 */
export async function complete(model, { system, tools, messages, signal, on }) {
  return model.provider === 'anthropic'
    ? completeAnthropic(model, { system, tools, messages, signal, on })
    : completeOpenAI(model, { system, tools, messages, signal, on });
}

// MARK: - Claude

let anthropicClient;

async function completeAnthropic(model, { system, tools, messages, signal, on }) {
  anthropicClient ??= new Anthropic();
  const stream = anthropicClient.beta.messages.stream({
    model: model.id,
    max_tokens: 64000,
    system,
    tools: tools.map((t) => ({ name: t.name, description: t.description, input_schema: t.schema, eager_input_streaming: true })),
    messages: toAnthropic(messages),
    // 思考过程默认不返回文字，要 summarized 才能在界面上显示
    thinking: { type: 'adaptive', display: 'summarized' },
    output_config: { effort: process.env.AETHER_CLAUDE_EFFORT ?? 'medium' },
    // 整段对话自动缓存（系统提示词、工具、历史），每轮只付新增部分的全价
    cache_control: { type: 'ephemeral' },
    // 安全分类器拒绝时自动换一个模型重试
    betas: ['server-side-fallback-2026-07-01'],
    fallbacks: 'default',
  }, { signal });
  const think = thinkingTimer();
  stream.on('text', (d) => on.text?.(d));
  stream.on('streamEvent', (e) => {
    if (e.type === 'content_block_start' && e.content_block.type === 'tool_use') on.toolPending?.(e.content_block.name);
    if (e.type === 'content_block_delta' && e.delta.type === 'thinking_delta') {
      think.tick();
      on.thinking?.(e.delta.thinking);
    }
  });
  const message = await stream.finalMessage();
  const toolCalls = message.content.filter((b) => b.type === 'tool_use').map((b) => ({ id: b.id, name: b.name, input: b.input }));
  const text = message.content.filter((b) => b.type === 'text').map((b) => b.text).join('');
  const thinking = message.content.filter((b) => b.type === 'thinking').map((b) => b.thinking).join('\n\n');
  const u = message.usage;
  return {
    text, toolCalls, anthropic: message.content, thinking, thinkingMs: think.ms(),
    stop: { end_turn: 'end', tool_use: 'tools', max_tokens: 'length', refusal: 'refusal' }[message.stop_reason] ?? message.stop_reason,
    usage: {
      input: (u.input_tokens ?? 0) + (u.cache_read_input_tokens ?? 0) + (u.cache_creation_input_tokens ?? 0),
      cached: u.cache_read_input_tokens ?? 0, output: u.output_tokens ?? 0,
    },
  };
}

function toAnthropic(messages) {
  const out = [];
  const push = (role, content) => {
    const last = out.at(-1);
    if (last?.role === role && role === 'user') last.content.push(...content);
    else out.push({ role, content });
  };
  for (const m of messages) {
    if (m.role === 'user') push('user', [{ type: 'text', text: m.text }]);
    else if (m.role === 'tool') {
      // 手机截图跟着工具结果一起给模型看（一直带着，历史前缀不变才能命中缓存）
      push('user', m.results.map((r) => ({
        type: 'tool_result', tool_use_id: r.id, is_error: r.isError || undefined,
        content: r.images?.length
          ? [{ type: 'text', text: r.content }, ...r.images.map((i) => ({ type: 'image', source: { type: 'base64', media_type: i.mime, data: i.data } }))]
          : r.content,
      })));
    } else if (m.anthropic) push('assistant', m.anthropic);
    else {
      const content = [];
      if (m.text) content.push({ type: 'text', text: m.text });
      for (const c of m.toolCalls ?? []) content.push({ type: 'tool_use', id: c.id, name: c.name, input: c.input });
      push('assistant', content.length ? content : [{ type: 'text', text: '…' }]);
    }
  }
  return out;
}

// MARK: - OpenAI 兼容（DeepSeek、Kimi、通义、GLM……）

async function completeOpenAI(model, { system, tools, messages, signal, on }) {
  const res = await fetch(model.baseURL.replace(/\/$/, '') + '/chat/completions', {
    method: 'POST',
    signal,
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${model.apiKey}` },
    body: JSON.stringify({
      model: model.model ?? model.id,
      stream: true,
      stream_options: { include_usage: true },
      max_tokens: model.maxTokens ?? 8192,
      messages: [{ role: 'system', content: system }, ...toOpenAI(messages)],
      tools: tools.map((t) => ({ type: 'function', function: { name: t.name, description: t.description, parameters: t.schema } })),
    }),
  });
  if (!res.ok) throw new Error(`${model.label} 返回 ${res.status}：${(await res.text()).slice(0, 500)}`);

  let text = '';
  let thinking = '';
  const think = thinkingTimer();
  let finish;
  let usage = {};
  const calls = [];
  const decoder = new TextDecoder();
  let buffer = '';
  for await (const chunk of res.body) {
    buffer += decoder.decode(chunk, { stream: true });
    let nl;
    while ((nl = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, nl).trim();
      buffer = buffer.slice(nl + 1);
      if (!line.startsWith('data:')) continue;
      const data = line.slice(5).trim();
      if (data === '[DONE]') continue;
      const event = JSON.parse(data);
      if (event.usage) usage = event.usage;
      const choice = event.choices?.[0];
      if (!choice) continue;
      // DeepSeek 推理模型等：思考过程在 reasoning_content 里
      const reasoning = choice.delta?.reasoning_content ?? choice.delta?.reasoning;
      if (reasoning) {
        thinking += reasoning;
        think.tick();
        on.thinking?.(reasoning);
      }
      if (choice.delta?.content) {
        text += choice.delta.content;
        on.text?.(choice.delta.content);
      }
      for (const d of choice.delta?.tool_calls ?? []) {
        const c = (calls[d.index ?? 0] ??= { id: '', name: '', args: '' });
        if (d.id) c.id = d.id;
        if (d.function?.name) {
          c.name += d.function.name;
          on.toolPending?.(c.name);
        }
        if (d.function?.arguments) c.args += d.function.arguments;
      }
      if (choice.finish_reason) finish = choice.finish_reason;
    }
  }
  const toolCalls = calls.filter(Boolean).map((c, i) => {
    let input;
    try {
      input = c.args ? JSON.parse(c.args) : {};
    } catch {
      input = { __invalid_json: c.args };
    }
    return { id: c.id || `call_${Date.now()}_${i}`, name: c.name, input };
  });
  return {
    text, toolCalls, thinking, thinkingMs: think.ms(),
    stop: toolCalls.length ? 'tools' : { stop: 'end', length: 'length', content_filter: 'refusal' }[finish] ?? 'end',
    usage: {
      input: usage.prompt_tokens ?? 0,
      cached: usage.prompt_cache_hit_tokens ?? usage.prompt_tokens_details?.cached_tokens ?? 0,
      output: usage.completion_tokens ?? 0,
    },
  };
}

function toOpenAI(messages) {
  const out = [];
  for (const m of messages) {
    if (m.role === 'user') out.push({ role: 'user', content: m.text });
    else if (m.role === 'tool') for (const r of m.results) out.push({ role: 'tool', tool_call_id: r.id, content: r.content });
    else {
      out.push({
        role: 'assistant',
        content: m.text || null,
        ...(m.toolCalls?.length && {
          tool_calls: m.toolCalls.map((c) => ({ id: c.id, type: 'function', function: { name: c.name, arguments: JSON.stringify(c.input) } })),
        }),
      });
    }
  }
  return out;
}

/** 思考用了多久：第一段到最后一段思考文字之间 */
function thinkingTimer() {
  let first = 0, last = 0;
  return {
    tick() { last = Date.now(); first ||= last; },
    ms: () => (first ? Math.max(last - first, 1000) : 0),
  };
}

/** API 错误转成给人看的一句话 */
export function describeError(e) {
  if (e instanceof Anthropic.APIUserAbortError || e?.name === 'AbortError') return '已停止';
  if (e instanceof Anthropic.AuthenticationError) return 'Claude 的 API Key 无效';
  if (e instanceof Anthropic.RateLimitError) return 'Claude 限流了，稍后再试';
  if (e instanceof Anthropic.APIError) return `Claude 出错（${e.status ?? '网络'}）：${e.message}`;
  return e?.message ?? String(e);
}
