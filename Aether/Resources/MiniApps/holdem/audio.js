// Synthesised table sounds: no audio files to load.

let ctx = null;
let on = true;

export function setSound(v) { on = v; }

// Browsers only start audio from a tap.
export function unlock() {
  if (ctx) return;
  try { ctx = new (window.AudioContext || window.webkitAudioContext)(); } catch { ctx = null; }
}

function blip(freq, dur, gain, type = 'sine', when = 0) {
  if (!ctx || !on) return;
  const t0 = ctx.currentTime + when;
  const o = ctx.createOscillator();
  const g = ctx.createGain();
  o.type = type;
  o.frequency.setValueAtTime(freq, t0);
  g.gain.setValueAtTime(gain, t0);
  g.gain.exponentialRampToValueAtTime(0.0001, t0 + dur);
  o.connect(g).connect(ctx.destination);
  o.start(t0);
  o.stop(t0 + dur);
}

function hiss(dur, gain, cutoff, when = 0) {
  if (!ctx || !on) return;
  const n = Math.floor(ctx.sampleRate * dur);
  const buf = ctx.createBuffer(1, n, ctx.sampleRate);
  const d = buf.getChannelData(0);
  for (let i = 0; i < n; i++) d[i] = (Math.random() * 2 - 1) * (1 - i / n);
  const src = ctx.createBufferSource();
  src.buffer = buf;
  const f = ctx.createBiquadFilter();
  f.type = 'bandpass';
  f.frequency.value = cutoff;
  const g = ctx.createGain();
  g.gain.value = gain;
  src.connect(f).connect(g).connect(ctx.destination);
  src.start(ctx.currentTime + when);
}

export const sfx = {
  card: () => hiss(0.09, 0.25, 3200),
  chip: () => { blip(2100, 0.05, 0.12, 'triangle'); blip(2900, 0.04, 0.08, 'triangle', 0.035); },
  check: () => { blip(180, 0.07, 0.3, 'sine'); blip(160, 0.07, 0.25, 'sine', 0.11); },
  fold: () => hiss(0.16, 0.12, 1200),
  turn: () => { blip(660, 0.14, 0.18); blip(880, 0.2, 0.18, 'sine', 0.12); },
  hurry: () => blip(980, 0.08, 0.16, 'square'),
  win: () => [523, 659, 784, 1047].forEach((f, i) => blip(f, 0.22, 0.14, 'triangle', i * 0.09)),
  allin: () => { blip(220, 0.3, 0.2, 'sawtooth'); blip(330, 0.35, 0.16, 'sawtooth', 0.08); },
};

export function buzz(ms) {
  try { navigator.vibrate?.(ms); } catch { /* not available */ }
}
