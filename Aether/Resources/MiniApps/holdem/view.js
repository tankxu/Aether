// 从 Sunfair 德州的 server/view.mjs 移植：一手牌给大家看的样子（别人没亮的底牌拿不到）。纯函数。
// What a hand looks like to everyone (docs/PROTOCOL.md section 5, "公开状态"). Pure.
//
// Built field by field from a whitelist, never by deleting from a copy: the deck, the seed, the drand signature
// (before settlement) and hole cards that were not tabled must not be reachable from anything returned here.
// A hole is public only when the engine tabled it: the seat is in a "reveal" event (all-in runout, RULES 8.2) or in
// result.shown (showdown). result.hands (which lists the best five cards) is cut down to the same seats.

const PLAYER_FIELDS = ['seat', 'stack', 'bet', 'total', 'dead', 'folded', 'allIn', 'acted', 'lastAction'];

function publicEvent(e) {
  switch (e.type) {
    case 'post': return { type: e.type, seat: e.seat, amount: e.amount, kind: e.kind };
    case 'deal': return { type: e.type };
    case 'action': return { type: e.type, seat: e.seat, action: e.action, amount: e.amount, to: e.to, allIn: e.allIn };
    case 'return': return { type: e.type, seat: e.seat, amount: e.amount };
    case 'street': return { type: e.type, street: e.street, cards: e.cards.slice() }; // board cards
    case 'reveal': return { type: e.type, seats: e.seats.slice() };
    case 'showdown': return { type: e.type, order: e.order.slice(), shown: e.shown.slice(), mucked: e.mucked.slice() };
    case 'pots': return { type: e.type, pots: e.pots.map(publicPot) };
    case 'end': return { type: e.type, payouts: { ...e.payouts } };
    default: return { type: e.type };
  }
}

function publicPot(p) {
  return { amount: p.amount, eligible: p.eligible.slice(), winners: (p.winners ?? []).slice(), shares: { ...(p.shares ?? {}) } };
}

/// Seats whose hole cards the engine has turned face up.
export function tabled(state) {
  const seats = new Set();
  for (const e of state.events) if (e.type === 'reveal') for (const s of e.seats) seats.add(s);
  if (state.result) for (const s of state.result.shown) seats.add(s);
  return seats;
}

/// The engine state without anything hidden.
export function publicEngineState(state) {
  const up = tabled(state);
  const out = {
    handId: state.handId, sb: state.sb, bb: state.bb, button: state.button, sbSeat: state.sbSeat, bbSeat: state.bbSeat,
    maxSeats: state.maxSeats, street: state.street, board: state.board.slice(), toAct: state.toAct,
    currentBet: state.currentBet, lastRaiseSize: state.lastRaiseSize, lastAggressor: state.lastAggressor, pot: state.pot,
    players: state.players.map((p) => {
      const q = {};
      for (const k of PLAYER_FIELDS) q[k] = p[k];
      if (up.has(p.seat)) q.hole = p.hole.slice();
      return q;
    }),
    events: state.events.map(publicEvent),
    result: null,
  };
  if (state.result) {
    const hands = {};
    for (const s of state.result.shown) {
      const h = state.result.hands[s];
      if (h) hands[s] = { cat: h.cat, tiebreak: h.tiebreak.slice(), best: h.best.slice(), score: h.score };
    }
    out.result = {
      pots: state.result.pots.map(publicPot), payouts: { ...state.result.payouts }, hands,
      shown: state.result.shown.slice(), wonWithoutShowdown: state.result.wonWithoutShowdown,
    };
  }
  return out;
}
