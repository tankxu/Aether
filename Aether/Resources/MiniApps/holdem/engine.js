// No-limit Texas hold'em cash-game rules engine. Pure, deterministic, zero dependencies.
// Rules reference: ../docs/RULES.md. Amounts are integers in the smallest currency unit.
// Cards are integers 0..51: rank = c >> 2 (0 = deuce .. 12 = ace), suit = c & 3.

export const RANKS = '23456789TJQKA';
export const SUITS = 'shdc';

function fail(msg) {
  throw new Error(msg);
}

const isInt = Number.isSafeInteger;

export function cardStr(c) {
  return RANKS[c >> 2] + SUITS[c & 3];
}

export function parseCard(s) {
  const r = typeof s === 'string' && s.length === 2 ? RANKS.indexOf(s[0].toUpperCase()) : -1;
  const u = r < 0 ? -1 : SUITS.indexOf(s[1].toLowerCase());
  if (r < 0 || u < 0) fail(`bad card: ${s}`);
  return r * 4 + u;
}

export function parseCards(s) {
  return s.split(/[\s,]+/).filter(Boolean).map(parseCard);
}

// ---------------------------------------------------------------- hand evaluation

// Highest card of a straight in a 13-bit rank mask, or -1. The wheel (A-2-3-4-5) reports 3 (the five).
function straightHigh(mask) {
  for (let h = 12; h >= 4; h--) if (((mask >> (h - 4)) & 31) === 31) return h;
  return (mask & 0x100f) === 0x100f ? 3 : -1;
}

function topRanks(mask, k, skipA = -1, skipB = -1) {
  const out = [];
  for (let r = 12; r >= 0 && out.length < k; r--) {
    if (r !== skipA && r !== skipB && (mask >> r) & 1) out.push(r);
  }
  return out;
}

// tiebreak holds rank indices (0..12) in comparison order; score packs cat + tiebreak in base 13.
export function evaluate(cards) {
  const n = Array.isArray(cards) ? cards.length : 0;
  if (n < 5 || n > 7) fail('evaluate needs 5 to 7 cards');
  const rc = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
  const sc = [0, 0, 0, 0];
  const sm = [0, 0, 0, 0];
  let rm = 0;
  for (let i = 0; i < n; i++) {
    const c = cards[i];
    if (!isInt(c) || c < 0 || c > 51) fail(`bad card: ${c}`);
    const r = c >> 2;
    const s = c & 3;
    rc[r]++;
    sc[s]++;
    sm[s] |= 1 << r;
    rm |= 1 << r;
  }
  let fs = -1;
  for (let s = 0; s < 4; s++) if (sc[s] >= 5) fs = s;
  let quad = -1;
  const trips = [];
  const pairs = [];
  for (let r = 12; r >= 0; r--) {
    if (rc[r] === 4) quad = r;
    else if (rc[r] === 3) trips.push(r);
    else if (rc[r] === 2) pairs.push(r);
  }

  let cat;
  let groups; // [rank, count] in order of importance
  let suit = -1;
  let high;
  const straightGroups = (h) => (h === 3 ? [3, 2, 1, 0, 12] : [h, h - 1, h - 2, h - 3, h - 4]).map((r) => [r, 1]);

  if (fs >= 0 && (high = straightHigh(sm[fs])) >= 0) {
    cat = 8;
    suit = fs;
    groups = straightGroups(high);
  } else if (quad >= 0) {
    cat = 7;
    groups = [[quad, 4], [topRanks(rm, 1, quad)[0], 1]];
  } else if (trips.length > 0 && trips.length + pairs.length > 1) {
    cat = 6;
    // A second set of trips can serve as the pair.
    const pair = Math.max(trips.length > 1 ? trips[1] : -1, pairs.length > 0 ? pairs[0] : -1);
    groups = [[trips[0], 3], [pair, 2]];
  } else if (fs >= 0) {
    cat = 5;
    suit = fs;
    groups = topRanks(sm[fs], 5).map((r) => [r, 1]);
  } else if ((high = straightHigh(rm)) >= 0) {
    cat = 4;
    groups = straightGroups(high);
  } else if (trips.length > 0) {
    cat = 3;
    groups = [[trips[0], 3], ...topRanks(rm, 2, trips[0]).map((r) => [r, 1])];
  } else if (pairs.length >= 2) {
    cat = 2;
    groups = [[pairs[0], 2], [pairs[1], 2], [topRanks(rm, 1, pairs[0], pairs[1])[0], 1]];
  } else if (pairs.length === 1) {
    cat = 1;
    groups = [[pairs[0], 2], ...topRanks(rm, 3, pairs[0]).map((r) => [r, 1])];
  } else {
    cat = 0;
    groups = topRanks(rm, 5).map((r) => [r, 1]);
  }

  const best = [];
  for (const [rank, count] of groups) {
    let k = count;
    for (let i = 0; i < n && k > 0; i++) {
      const c = cards[i];
      if (c >> 2 === rank && (suit < 0 || (c & 3) === suit)) {
        best.push(c);
        k--;
      }
    }
  }
  const tiebreak = cat === 8 || cat === 4 ? [high] : groups.map((g) => g[0]);
  let score = cat;
  for (let i = 0; i < 5; i++) score = score * 13 + (i < tiebreak.length ? tiebreak[i] : 0);
  return { cat, tiebreak, best, score };
}

export function compareHands(a, b) {
  return a.score - b.score;
}

// ---------------------------------------------------------------- pots

export function sidePots(contribs) {
  const rem = contribs.map((c) => ({ seat: c.seat, left: c.total, folded: !!c.folded }));
  const pots = [];
  for (;;) {
    const live = rem.filter((r) => !r.folded && r.left > 0);
    if (live.length === 0) break;
    let level = live[0].left;
    for (const r of live) if (r.left < level) level = r.left;
    let amount = 0;
    for (const r of rem) {
      const take = r.left < level ? r.left : level;
      r.left -= take;
      amount += take;
    }
    pots.push({ amount, eligible: live.map((r) => r.seat) });
  }
  // Folded chips above every live contribution cannot occur after uncalled bets are returned; keep them in play anyway.
  let stray = 0;
  for (const r of rem) stray += r.left;
  if (stray > 0) {
    if (pots.length > 0) pots[pots.length - 1].amount += stray;
    else pots.push({ amount: stray, eligible: [] });
  }
  return pots;
}

// ---------------------------------------------------------------- table helpers

// Players in clockwise order starting at `from` (inclusive) or at the seat after it.
function ring(state, from, inclusive) {
  const m = state.maxSeats;
  const key = (p) => {
    const d = (((p.seat - from) % m) + m) % m;
    return d === 0 && !inclusive ? m : d;
  };
  return state.players.slice().sort((a, b) => key(a) - key(b));
}

function syncPot(state) {
  let pot = 0;
  for (const p of state.players) pot += p.total + p.dead;
  state.pot = pot;
}

function post(state, p, amount, kind) {
  const paid = Math.min(amount, p.stack);
  if (paid <= 0) return;
  p.stack -= paid;
  if (kind === 'dead') {
    p.dead += paid;
  } else {
    p.bet += paid;
    p.total += paid;
  }
  if (p.stack === 0) p.allIn = true;
  if (kind !== 'dead') p.lastAction = p.allIn ? 'allin' : kind === 'sb' ? 'sb' : 'bb';
  state.events.push({ type: 'post', seat: p.seat, amount: paid, kind });
}

// RULES 4.6: the part of the top bet nobody could match goes straight back.
function returnUncalled(state) {
  let top = null;
  let second = 0;
  for (const p of state.players) {
    if (top === null || p.bet > top.bet) {
      if (top !== null && top.bet > second) second = top.bet;
      top = p;
    } else if (p.bet > second) {
      second = p.bet;
    }
  }
  const excess = top.bet - second;
  if (excess <= 0 || top.folded) return;
  top.bet -= excess;
  top.total -= excess;
  top.stack += excess;
  top.allIn = false;
  state.events.push({ type: 'return', seat: top.seat, amount: excess });
}

const NEXT_STREET = { preflop: 'flop', flop: 'turn', turn: 'river' };

function dealStreet(state) {
  const street = NEXT_STREET[state.street];
  const base = 2 * state.players.length;
  const from = street === 'flop' ? base : street === 'turn' ? base + 3 : base + 4;
  const cards = state.deck.slice(from, from + (street === 'flop' ? 3 : 1));
  state.street = street;
  state.board.push(...cards);
  for (const p of state.players) {
    p.bet = 0;
    p.acted = false;
    p.lastAction = null;
  }
  state.currentBet = 0;
  state.lastRaiseSize = state.bb;
  state.lastAggressor = null;
  state.events.push({ type: 'street', street, cards });
}

function finish(state, pots, hands, shown, wonWithoutShowdown) {
  const payouts = {};
  for (const p of state.players) payouts[p.seat] = 0;
  for (const e of state.events) if (e.type === 'return') payouts[e.seat] += e.amount;
  for (const pot of pots) {
    for (const seat of pot.winners) {
      payouts[seat] += pot.shares[seat];
      state.players.find((p) => p.seat === seat).stack += pot.shares[seat];
    }
  }
  state.events.push({ type: 'pots', pots });
  state.events.push({ type: 'end', payouts });
  state.street = 'done';
  state.toAct = null;
  state.result = { pots, payouts, hands, shown, wonWithoutShowdown };
}

function winUncontested(state, winner) {
  returnUncalled(state);
  syncPot(state);
  const pots = [{ amount: state.pot, eligible: [winner.seat], winners: [winner.seat], shares: { [winner.seat]: state.pot } }];
  finish(state, pots, {}, [], true);
}

function showdown(state, revealed) {
  state.street = 'showdown';
  syncPot(state);
  const alive = ring(state, state.button, false).filter((p) => !p.folded);
  const hands = {};
  for (const p of alive) hands[p.seat] = evaluate(p.hole.concat(state.board));

  const pots = sidePots(state.players);
  let dead = 0;
  for (const p of state.players) dead += p.dead;
  if (dead > 0) pots[0].amount += dead;
  for (const pot of pots) {
    let bestScore = -1;
    for (const seat of pot.eligible) if (hands[seat].score > bestScore) bestScore = hands[seat].score;
    // Winners listed clockwise from the button's left, odd chips are handed out in this order (RULES 7.3).
    pot.winners = alive.filter((p) => pot.eligible.includes(p.seat) && hands[p.seat].score === bestScore).map((p) => p.seat);
    const share = Math.floor(pot.amount / pot.winners.length);
    pot.shares = {};
    for (const seat of pot.winners) pot.shares[seat] = share;
    // Odd units go one each, starting left of the button.
    const odd = pot.amount - share * pot.winners.length;
    for (let i = 0; i < odd; i++) pot.shares[pot.winners[i]] += 1;
  }

  const order = (state.lastAggressor === null ? alive : ring(state, state.lastAggressor, true).filter((p) => !p.folded)).map((p) => p.seat);
  const contested = pots.filter((pot) => pot.eligible.length > 1);
  const shown = [];
  const mucked = [];
  for (const seat of order) {
    // A later hand is shown only if it can still win or tie some contested pot against the hands already shown.
    const mustShow =
      revealed ||
      shown.length === 0 ||
      contested.some(
        (pot) => pot.eligible.includes(seat) && pot.eligible.every((o) => !shown.includes(o) || hands[o].score <= hands[seat].score),
      );
    (mustShow ? shown : mucked).push(seat);
  }
  state.events.push({ type: 'showdown', order, shown, mucked });
  finish(state, pots, hands, shown, false);
}

function endRound(state) {
  state.toAct = null;
  returnUncalled(state);
  syncPot(state);
  if (state.street === 'river') return showdown(state, false);
  const active = state.players.filter((p) => !p.folded && !p.allIn);
  if (active.length <= 1) {
    // RULES 8.2: betting is over with cards to come, so hands are tabled before the board runs out.
    const seats = ring(state, state.button, false).filter((p) => !p.folded).map((p) => p.seat);
    state.events.push({ type: 'reveal', seats });
    while (state.street !== 'river') dealStreet(state);
    return showdown(state, true);
  }
  dealStreet(state);
  state.toAct = ring(state, state.button, false).find((p) => !p.folded && !p.allIn).seat;
}

function progress(state, afterSeat) {
  const alive = state.players.filter((p) => !p.folded);
  if (alive.length === 1) return winUncontested(state, alive[0]);
  const active = alive.filter((p) => !p.allIn);
  let next = null;
  if (active.length === 1) {
    // The only player with chips left acts only if a real opponent has more in than he does.
    const p = active[0];
    if (alive.some((q) => q !== p && q.bet > p.bet)) next = p;
  } else {
    next = ring(state, afterSeat, false).find((p) => !p.folded && !p.allIn && (!p.acted || p.bet < state.currentBet)) || null;
  }
  if (next === null) return endRound(state);
  state.toAct = next.seat;
}

// ---------------------------------------------------------------- public API

export function createHand(cfg) {
  const { handId, sb, bb, button, maxSeats, bbSeat } = cfg;
  const sbSeat = cfg.sbSeat === undefined ? null : cfg.sbSeat;
  if (!isInt(bb) || bb <= 0) fail('bb must be a positive integer');
  if (!isInt(sb) || sb < 0) fail('sb must be a non-negative integer');
  if (!isInt(maxSeats) || maxSeats < 2) fail('bad maxSeats');
  if (!isInt(button) || button < 0 || button >= maxSeats) fail('bad button seat');
  if (!Array.isArray(cfg.seats) || cfg.seats.length < 2) fail('need at least two players');
  if (cfg.seats.length * 2 + 5 > 52) fail('too many players');
  if (!Array.isArray(cfg.deck) || cfg.deck.length !== 52) fail('deck must have 52 cards');
  const seen = new Array(52).fill(false);
  for (const c of cfg.deck) {
    if (!isInt(c) || c < 0 || c > 51 || seen[c]) fail('deck must be a permutation of 0..51');
    seen[c] = true;
  }

  const players = cfg.seats.map((s, i) => {
    if (!isInt(s.seat) || s.seat < 0 || s.seat >= maxSeats) fail(`bad seat: ${s.seat}`);
    if (i > 0 && s.seat <= cfg.seats[i - 1].seat) fail('seats must be in ascending order');
    if (!isInt(s.stack) || s.stack <= 0) fail(`seat ${s.seat}: stack must be a positive integer`);
    return { seat: s.seat, stack: s.stack, bet: 0, total: 0, dead: 0, folded: false, allIn: false, hole: [], acted: false, lastAction: null };
  });
  const bySeat = (seat) => players.find((p) => p.seat === seat);
  if (!bySeat(bbSeat)) fail('bbSeat must be a seated player');
  if (sbSeat !== null && !bySeat(sbSeat)) fail('sbSeat must be a seated player or null');
  if (sbSeat === bbSeat) fail('sbSeat and bbSeat must differ');
  if (button === bbSeat) fail('the button cannot be the big blind');

  const state = {
    handId, sb, bb, button, sbSeat, bbSeat, maxSeats,
    street: 'preflop',
    board: [],
    deck: cfg.deck.slice(),
    players,
    toAct: null,
    currentBet: bb, // a short big blind still sets the full price (RULES 2.4)
    lastRaiseSize: bb,
    lastAggressor: null,
    pot: 0,
    events: [],
    result: null,
  };

  if (sbSeat !== null) post(state, bySeat(sbSeat), sb, 'sb');
  post(state, bySeat(bbSeat), bb, 'bb');
  for (const s of cfg.seats) {
    if (!s.post) continue;
    const live = s.post.live || 0;
    const dead = s.post.dead || 0;
    if (!isInt(live) || live < 0 || live > bb || !isInt(dead) || dead < 0) fail(`seat ${s.seat}: bad post`);
    // RULES 2.5: no posting in the blinds or on the button.
    if (s.seat === sbSeat || s.seat === bbSeat || s.seat === button) fail(`seat ${s.seat}: cannot post from the blinds or the button`);
    post(state, bySeat(s.seat), live, 'live');
    post(state, bySeat(s.seat), dead, 'dead');
  }

  // Hole cards go out by ascending seat number, one each, twice: deck[0..n-1] are the first cards, deck[n..2n-1] the
  // second, whoever has the button. The order of the deck is random, so this is as fair as dealing from the
  // button's left, and which card belongs to which seat follows from the seats in the hand alone (the mask the
  // contract recorded), not from a button position only the server reports (RULES 2.3, PROTOCOL 2).
  const n = players.length;
  players.forEach((p, i) => {
    p.hole = [state.deck[i], state.deck[n + i]];
  });
  state.events.push({ type: 'deal' });

  syncPot(state);
  progress(state, bbSeat);
  return state;
}

export function legal(state) {
  if (state.toAct === null || state.toAct === undefined) return null;
  const p = state.players.find((q) => q.seat === state.toAct);
  const owed = state.currentBet - p.bet;
  const maxRaiseTo = p.bet + p.stack;
  // Someone who already acted may raise again only when facing at least one full raise (RULES 4.4, cumulative).
  // A raise needs someone left who could answer it.
  const rivals = state.players.some((o) => o !== p && !o.folded && !o.allIn);
  const canRaise = rivals && maxRaiseTo > state.currentBet && (!p.acted || owed >= state.lastRaiseSize);
  return {
    seat: p.seat,
    canFold: true,
    canCheck: owed === 0,
    callAmount: Math.min(owed, p.stack),
    canRaise,
    minRaiseTo: canRaise ? Math.min(state.currentBet + state.lastRaiseSize, maxRaiseTo) : null,
    maxRaiseTo: canRaise ? maxRaiseTo : null,
    raiseIsBet: state.currentBet === 0,
  };
}

// RULES 4.7: on timeout, check when possible, otherwise fold.
export function timeoutAction(state) {
  const l = legal(state);
  return l === null ? null : { seat: l.seat, type: l.canCheck ? 'check' : 'fold' };
}

export function act(state, action) {
  const l = legal(state);
  if (l === null) fail('hand is over');
  if (!action || action.seat !== l.seat) fail(`not this seat's turn (to act: ${l.seat})`);

  const s = {
    ...state,
    board: state.board.slice(),
    players: state.players.map((p) => ({ ...p, hole: p.hole.slice() })),
    events: state.events.slice(),
  };
  const p = s.players.find((q) => q.seat === l.seat);
  let name = action.type;
  let added = 0;

  if (action.type === 'fold') {
    p.folded = true;
  } else if (action.type === 'check') {
    if (!l.canCheck) fail('cannot check when facing a bet');
  } else if (action.type === 'call') {
    if (l.canCheck) fail('nothing to call');
    added = l.callAmount;
  } else if (action.type === 'raise') {
    if (!l.canRaise) fail('raising is not allowed here');
    const to = action.to;
    if (!isInt(to) || to < l.minRaiseTo || to > l.maxRaiseTo) fail(`raise must be to ${l.minRaiseTo}..${l.maxRaiseTo}`);
    name = l.raiseIsBet ? 'bet' : 'raise';
    added = to - p.bet;
    const size = to - s.currentBet;
    // Only a full bet or raise sets the new minimum increment and reopens the action.
    if (size >= s.lastRaiseSize) {
      s.lastRaiseSize = size;
      for (const q of s.players) q.acted = false;
    }
    s.currentBet = to;
    s.lastAggressor = p.seat;
  } else {
    fail(`unknown action type: ${action.type}`);
  }

  p.stack -= added;
  p.bet += added;
  p.total += added;
  p.acted = true;
  if (added > 0 && p.stack === 0) p.allIn = true;
  p.lastAction = p.allIn ? 'allin' : name;
  s.events.push({ type: 'action', seat: p.seat, action: name, amount: added, to: p.bet, allIn: p.allIn });
  syncPot(s);
  progress(s, p.seat);
  return s;
}
