import { evaluate } from './engine.js';

// Small deterministic PRNG so bot play and equity sampling can be replayed from a seed.
export function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let x = Math.imul(a ^ (a >>> 15), 1 | a);
    x = (x + Math.imul(x ^ (x >>> 7), 61 | x)) ^ x;
    return ((x ^ (x >>> 14)) >>> 0) / 4294967296;
  };
}

function remaining(known) {
  const used = new Set(known);
  const d = [];
  for (let c = 0; c < 52; c++) if (!used.has(c)) d.push(c);
  return d;
}

function draw(deck, n, rand) {
  for (let i = 0; i < n; i++) {
    const j = i + Math.floor(rand() * (deck.length - i));
    [deck[i], deck[j]] = [deck[j], deck[i]];
  }
}

// Share of the pot `hole` expects against `opponents` random hands.
export function equityVsRandom(hole, board, opponents, iters, rand) {
  const deck = remaining([...hole, ...board]);
  const need = 5 - board.length;
  let won = 0;
  for (let i = 0; i < iters; i++) {
    draw(deck, need + opponents * 2, rand);
    const full = board.concat(deck.slice(0, need));
    const mine = evaluate(hole.concat(full)).score;
    let best = 0, ties = 1;
    for (let o = 0; o < opponents; o++) {
      const s = evaluate([deck[need + o * 2], deck[need + o * 2 + 1]].concat(full)).score;
      if (s > best) best = s;
      if (s === mine) ties++;
    }
    if (mine > best) won += 1;
    else if (mine === best) won += 1 / ties;
  }
  return won / iters;
}

// Pot share of each known hand once the board is complete. Exact when two or fewer cards are to come.
export function equityKnown(hands, board, rand) {
  const deck = remaining([...hands.flat(), ...board]);
  const need = 5 - board.length;
  const share = hands.map(() => 0);
  let n = 0;
  const tally = (full) => {
    const s = hands.map((h) => evaluate(h.concat(full)).score);
    const top = Math.max(...s);
    const k = s.filter((v) => v === top).length;
    s.forEach((v, i) => { if (v === top) share[i] += 1 / k; });
    n++;
  };
  if (need === 0) tally(board);
  else if (need === 1) for (const c of deck) tally(board.concat(c));
  else if (need === 2) {
    for (let i = 0; i < deck.length; i++) for (let j = i + 1; j < deck.length; j++) tally(board.concat(deck[i], deck[j]));
  } else {
    for (let i = 0; i < 1500; i++) { draw(deck, need, rand); tally(board.concat(deck.slice(0, need))); }
  }
  return share.map((v) => v / n);
}

export function decide(state, L, rand) {
  const me = state.players.find((p) => p.seat === L.seat);
  const opponents = state.players.filter((p) => !p.folded && p.seat !== L.seat).length;
  const eq = equityVsRandom(me.hole, state.board, opponents, 160, rand);
  const strength = eq * (opponents + 1); // 1 = average hand for this many players
  const call = L.callAmount;
  const pot = state.pot;
  const r = rand();
  const size = (frac) => {
    const to = state.currentBet + Math.round((frac * (pot + call)) / state.sb) * state.sb;
    return Math.max(L.minRaiseTo, Math.min(L.maxRaiseTo, to));
  };
  const raise = (frac) => ({ seat: L.seat, type: 'raise', to: size(frac) });

  if (call === 0) {
    if (L.canRaise && strength > 1.5 && r < 0.75) return raise(0.5 + rand() * 0.3);
    if (L.canRaise && r < 0.1) return raise(0.5);
    return { seat: L.seat, type: 'check' };
  }
  const odds = call / (pot + call);
  const cheap = call <= state.bb * 3;
  if (L.canRaise && strength > 1.9 && r < 0.6) return raise(0.8 + rand() * 0.4);
  if (L.canRaise && r < 0.03) return raise(1);
  if (eq > odds + 0.05 && (strength > 1.15 || (cheap && strength > 0.95))) return { seat: L.seat, type: 'call' };
  return { seat: L.seat, type: 'fold' };
}
