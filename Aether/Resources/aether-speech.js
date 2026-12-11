// Aether 网页语音（page world，主框架，document start）：下面两段分别是语音识别和朗读。
// 一、语音识别
// iOS 的 WKWebView 只在 HTTPS 页面里提供 SpeechRecognition，Safari 也一样。
// 页面没有这个接口时，用原生的 Apple 语音识别（WebSpeech.swift）补上标准的 Web Speech API，
// 局域网 http 页面（比如家里自己架的网页）也能用语音输入。权限按网站询问。
(() => {
  if (window.SpeechRecognition || window.webkitSpeechRecognition) return;
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.aetherSpeech;
  if (!handler) return;

  let active = null;
  let nextId = 1;

  class SpeechRecognitionAlternative {
    constructor(transcript, confidence) { this.transcript = transcript; this.confidence = confidence; }
  }

  class SpeechRecognitionResult {
    constructor(transcript, confidence, isFinal) {
      this[0] = new SpeechRecognitionAlternative(transcript, confidence);
      this.length = 1;
      this.isFinal = isFinal;
    }
    item(i) { return this[i] ?? null; }
  }

  class SpeechRecognitionResultList {
    constructor(results) { results.forEach((r, i) => { this[i] = r; }); this.length = results.length; }
    item(i) { return this[i] ?? null; }
    [Symbol.iterator]() { return Array.from({ length: this.length }, (_, i) => this[i])[Symbol.iterator](); }
  }

  class SpeechRecognition extends EventTarget {
    constructor() {
      super();
      this.lang = '';
      this.continuous = false;
      this.interimResults = false;
      this.maxAlternatives = 1;
      this.grammars = null;
      this._id = 0;
      this._finals = [];
    }

    start() {
      if (this._id) throw new DOMException('recognition has already started', 'InvalidStateError');
      if (active) active.abort();
      this._id = nextId++;
      this._finals = [];
      active = this;
      handler.postMessage({
        type: 'start', id: this._id,
        lang: this.lang || document.documentElement.lang || navigator.language,
        continuous: !!this.continuous,
      });
    }

    stop() { if (this._id) handler.postMessage({ type: 'stop', id: this._id }); }
    abort() { if (this._id) handler.postMessage({ type: 'abort', id: this._id }); }

    // 原生一侧送来的事件
    _receive(e) {
      switch (e.type) {
        case 'start':
          this._emit('start'); this._emit('audiostart');
          break;
        case 'result': {
          // 原生每次给出这一句到目前为止的完整文字；一句说完（isFinal）就固定下来，continuous 时接着听下一句
          if (!e.isFinal && !this.interimResults) break;
          const current = new SpeechRecognitionResult(e.transcript, e.confidence ?? 0, !!e.isFinal);
          const results = [...this._finals, current];
          if (e.isFinal) this._finals.push(current);
          const ev = new Event('result');
          ev.resultIndex = results.length - 1;
          ev.results = new SpeechRecognitionResultList(results);
          this._emit(ev);
          break;
        }
        case 'error': {
          const ev = new Event('error');
          ev.error = e.error;
          ev.message = e.message || '';
          this._emit(ev);
          break;
        }
        case 'end':
          this._id = 0;
          if (active === this) active = null;
          this._emit('audioend'); this._emit('end');
          break;
      }
    }

    _emit(ev) {
      if (typeof ev === 'string') ev = new Event(ev);
      const h = this['on' + ev.type];
      if (typeof h === 'function') { try { h.call(this, ev); } catch (err) { setTimeout(() => { throw err; }); } }
      this.dispatchEvent(ev);
    }
  }

  Object.defineProperty(window, '__aetherSpeechEvent', {
    value: (e) => { if (active && active._id === e.id) active._receive(e); },
  });
  window.SpeechRecognition = SpeechRecognition;
  window.webkitSpeechRecognition = SpeechRecognition;
  window.addEventListener('pagehide', () => { if (active) active.abort(); });
})();

// 二、朗读：WKWebView 只给网页最基础的语音（Safari 也一样，防指纹）。
// 这里接管 speechSynthesis.speak / cancel，改由原生用本机最好的语音朗读（WebTTS.swift），
// 网页照常收到 start / end 事件。
(() => {
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.aetherTTS;
  const synth = window.speechSynthesis;
  if (!handler || !synth) return;

  let current = null;
  let queue = [];
  let nextId = 1;

  const fire = (u, type) => {
    const ev = new Event(type);
    ev.utterance = u; ev.charIndex = 0; ev.elapsedTime = 0;
    u.dispatchEvent(ev);   // 也会触发 u.onstart / u.onend
  };

  function startNext() {
    if (current || !queue.length) return;
    current = queue.shift();
    current.__aetherId = nextId++;
    handler.postMessage({
      type: 'speak', id: current.__aetherId, text: String(current.text || ''),
      lang: current.lang || (current.voice && current.voice.lang) || document.documentElement.lang || navigator.language,
      rate: current.rate || 1, pitch: current.pitch || 1,
    });
  }

  Object.defineProperty(window, '__aetherTTSEvent', {
    value: (e) => {
      if (!current || current.__aetherId !== e.id) return;
      const u = current;
      if (e.type === 'start') { fire(u, 'start'); return; }
      current = null;
      fire(u, 'end');
      startNext();
    },
  });

  synth.speak = (u) => { queue.push(u); startNext(); };
  synth.cancel = () => {
    const u = current;
    queue = []; current = null;
    handler.postMessage({ type: 'cancel' });
    if (u) fire(u, 'end');
  };
  synth.pause = () => {};
  synth.resume = () => {};
  Object.defineProperty(synth, 'speaking', { get: () => !!current, configurable: true });
  Object.defineProperty(synth, 'pending', { get: () => queue.length > 0, configurable: true });
  window.addEventListener('pagehide', () => synth.cancel());
})();
