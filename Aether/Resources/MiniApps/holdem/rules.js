// The rules sheet, with a small drawing for each rule: the same cards the table uses, and a few shapes in CSS.
// One body for the lobby's sheet and the table's.

import { t, tf } from './i18n.js';
import { cardEl, setFace } from './ui.js';

const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
// engine.js cards: rank * 4 + suit, suits in the order spades, hearts, diamonds, clubs
const c = (s) => '23456789TJQKA'.indexOf(s[0]) * 4 + 'shdc'.indexOf(s[1]);
const cards = (list, dim = []) => {
  const row = el('span', 'hd-ra-cards');
  list.forEach((x, i) => { const e = cardEl('hd-xs hd-up' + (dim.includes(i) ? ' hd-kick' : '')); setFace(e, c(x)); row.append(e); });
  return row;
};
const group = (label, node) => { const g = el('span', 'hd-ra-group'); g.append(node, el('small', '', label)); return g; };
const chip = (label, cls = '') => el('span', `hd-ra-chip ${cls}`, label);
const arrow = () => el('i', 'hd-ra-arrow', '→');

/// rake: { pct, cap, rtp } as the contract has it, or null (the rake and RTP lines are then left out).
export function rulesBody(rake) {
  const body = el('div', 'hd-rules hd-rules-art');
  const texts = t('rulesBody');
  const heads = t('ruleH');
  const streets = t('streets');
  const section = (i, art, ...paras) => {
    const s = el('section');
    s.append(el('h4', '', heads[i]));
    if (art) { const a = el('div', 'hd-ra'); a.append(...[].concat(art)); s.append(a); }
    for (const p of paras) s.append(el('p', '', p));
    body.append(s);
  };

  // 1 the deal: two cards each, then five on the table in three steps
  section(0, [group(t('holeCards'), cards(['Kh', 'Qh'])), el('i', 'hd-ra-plus', '+'),
    group(streets[0], cards(['9h', '4h', '2s'])), group(streets[1], cards(['Ah'])), group(streets[2], cards(['3d']))], texts[0]);

  // 2 the best five of the seven
  section(1, [group(`${t('cat')[5]}`, cards(['Kh', 'Qh', '9h', '4h', '2s', 'Ah', '3d'], [4, 6]))], texts[1]);

  // 3 betting: a bet, the least a raise may be, everything
  section(2, [chip(`${t('bet')} 2`), arrow(), chip(`${t('raiseTo')} ${tf('atLeast', { a: 4 })}`, 'hd-ra-amber'), arrow(), chip(t('allin'), 'hd-ra-red')], texts[2]);

  // 4 all-in: the short stack can win only what it matched; the rest is a side pot
  const pots = el('div', 'hd-ra-pots');
  for (const [name, mainPart, sidePart] of [['A', 50, 0], ['B', 50, 50], ['C', 50, 50]]) {
    const col = el('span', 'hd-ra-col');
    const bar = el('span', 'hd-ra-bar');
    if (sidePart) bar.append(el('i', 'hd-ra-side', String(sidePart)));
    bar.append(el('i', 'hd-ra-main', String(mainPart)));
    col.append(bar, el('small', '', name === 'A' ? `A · ${t('allin')}` : name));
    pots.append(col);
  }
  const legend = el('span', 'hd-ra-legend');
  legend.append(el('span', 'hd-ra-key hd-ra-main', `${t('main')} 150 · A B C`), el('span', 'hd-ra-key hd-ra-side', `${t('side')} 100 · B C`));
  section(3, [pots, legend], texts[3]);

  // 5 a tie: the same hand, the pot in halves
  section(4, [cards(['As', 'Kd']), el('i', 'hd-ra-plus', '='), cards(['Ah', 'Kc']), arrow(), chip(t('eachGets'))], texts[4]);

  // 6 seats: the button, then the small blind and the big blind to its left
  const ring = el('div', 'hd-ra-ring');
  ring.append(el('i', 'hd-ra-felt'));
  const tags = { 0: ['D', 'hd-ra-d'], 1: [t('sb'), ''], 2: [t('bb'), 'hd-ra-amber'] };
  for (let i = 0; i < 6; i++) {
    const a = Math.PI / 2 + (i * 2 * Math.PI) / 6;
    const seat = el('i', 'hd-ra-seat' + (tags[i] ? ' hd-on' : ''));
    seat.style.left = `${50 + 46 * Math.cos(a)}%`;
    seat.style.top = `${50 + 44 * Math.sin(a)}%`;
    ring.append(seat);
    if (tags[i]) {
      const tag = el('b', `hd-ra-tag ${tags[i][1]}`, tags[i][0]);
      tag.style.left = `${50 + 46 * Math.cos(a)}%`;
      tag.style.top = `${50 + 44 * Math.sin(a)}%`;
      ring.append(tag);
    }
  }
  ring.append(el('em', 'hd-ra-turn', '↻'));
  section(5, [ring], t('rulesSeat'));

  // 7 the clock
  const clock = el('span', 'hd-ra-clock');
  clock.append(el('b', '', '15s'));
  section(6, [clock, el('i', 'hd-ra-plus', '+'), chip(`${t('timeBank')} 30s`, 'hd-ra-amber')], t('rulesTime'));

  // 8 the rake: a thin slice of the pot
  if (rake) {
    const pot = el('span', 'hd-ra-pot');
    const cut = el('i', '', `${rake.pct}%`);
    cut.style.flexBasis = `${Math.max(14, Number(rake.pct) * 3)}%`;
    pot.append(el('b', '', t('pot')), cut);
    section(7, [pot, chip(`≤ ${tf('bbN', { n: rake.cap })}`)], tf('rulesRake', rake), tf('rulesRtp', rake));
  }
  return body;
}

/// The beginners' questions: each opens to its answer, a few with a drawing.
export function faqBody() {
  const body = el('div', 'hd-rules hd-faq');
  const list = t('faq');
  const btn = (label, cls) => el('span', `hd-ra-btn ${cls}`, label);
  // drawings by question number
  const art = {
    // check or call: what the middle button says with no bet, and with one
    0: () => [group(`${t('bet')} 0`, btn(t('check'), 'hd-ra-green')), el('i', 'hd-ra-plus', '/'), group(`${t('bet')} 2`, btn(`${t('call')} 2`, 'hd-ra-green'))],
    // the call grows with a raise
    1: () => [chip('2'), arrow(), chip(`${t('raiseTo')} 6`, 'hd-ra-amber'), arrow(), btn(`${t('call')} 4`, 'hd-ra-green')],
    // all-in for less: the part matched, and the side pot
    2: () => [chip(`${t('allin')} 5`, 'hd-ra-red'), el('i', 'hd-ra-plus', '<'), chip(`${t('bet')} 8`), arrow(), chip(`${t('side')} 3`)],
    // the least raise
    3: () => [chip(`${t('bet')} 2`), arrow(), chip(`${t('raiseTo')} ${tf('atLeast', { a: 4 })}`, 'hd-ra-amber'), el('i', 'hd-ra-plus', '·'), chip('2 → 6'), arrow(), chip(`${t('raiseTo')} ${tf('atLeast', { a: 10 })}`, 'hd-ra-amber')],
    // the same pair: the kicker decides
    10: () => [group('K', cards(['As', 'Ad', 'Kh'], [])), el('i', 'hd-ra-plus', '>'), group('9', cards(['Ah', 'Ac', '9s'], []))],
  };
  for (let i = 0; i < list.length; i += 2) {
    const d = el('details');
    d.append(el('summary', '', list[i]));
    const draw = art[i / 2];
    if (draw) { const a = el('div', 'hd-ra'); a.append(...draw()); d.append(a); }
    d.append(el('p', '', list[i + 1]));
    body.append(d);
  }
  if (body.firstChild) body.firstChild.open = true;
  return body;
}
