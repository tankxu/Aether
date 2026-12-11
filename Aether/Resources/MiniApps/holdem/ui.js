// The table: seats, cards, chips, the action dock and the sheets. It plays an engine state's `events` as animation.
// A driver feeds it: local.js (bots in the page, the prototype) or session.js (the real table, cfg.net).
//
//   setHero(seat | null)             whose seat is at the bottom (null: watching)
//   setSeats(list, vacant)           who sits where; vacant: { seats, open } for the empty chairs
//   startHand / play / endHand       a hand from its first event on;  snap(st, no): straight to where the hand is now
//   promptHero(st, legal, time)      the player's turn -> the action, or null when the clock (the server's) ran out
//   retime / cancelPrompt            the server moved the clock / moved on
//   setActing / clearActing          someone else's clock
//   setRest / setLink / setVerify    the line in the dock between hands, the connection notice, the shuffle check
//   askBuyIn / confirm               sheets that resolve with the answer

import { evaluate } from './engine.js';
import { t, tf, catName } from './i18n.js';
import { equityKnown, rng } from './bots.js';
import { sfx, buzz, unlock, setSound } from './audio.js';
import { fmtUnits, parseUnits } from './money.js';
import { rulesBody, faqBody } from './rules.js';

const RANK = ['2', '3', '4', '5', '6', '7', '8', '9', '10', 'J', 'Q', 'K', 'A'];
const SUIT = [
  'M12 2.2c2.7 3.7 9.2 6.8 9.2 11.7 0 2.6-2 4.5-4.5 4.5-1.4 0-2.7-.6-3.6-1.6.2 1.8.9 3.3 2.2 5H8.7c1.3-1.7 2-3.2 2.2-5-.9 1-2.2 1.6-3.6 1.6-2.5 0-4.5-1.9-4.5-4.5C2.8 9 9.3 5.9 12 2.2z',
  'M12 21.2S4.3 16.5 1.9 11.7C.2 8.3 1.9 4.3 5.8 4.3c2.3 0 4.2 1.3 6.2 3.7 2-2.4 3.9-3.7 6.2-3.7 3.9 0 5.6 4 3.9 7.4C19.7 16.5 12 21.2 12 21.2z',
  'M12 1.8 20.4 12 12 22.2 3.6 12z',
  'M12 2.3a4.4 4.4 0 0 1 3.7 6.8 4.4 4.4 0 1 1-2.6 7.5c.2 1.9.9 3.3 2.2 5.2H8.7c1.3-1.9 2-3.3 2.2-5.2a4.4 4.4 0 1 1-2.6-7.5A4.4 4.4 0 0 1 12 2.3z',
];

// Slot 0 is the bottom of the table: the player's seat, or seat 0 for someone watching. Coordinates are percentages of the stage.
const LAYOUT = {
  portrait: {
    seat: [[19, 90], [12, 64], [12, 31], [50, 8], [88, 31], [88, 64]],
    hero: [57, 87],
    watch: { seat: [50, 85], btn: [40, 77] }, // seat 0 for someone watching: on the rim like the others (no hole cards beside it)
    bet: [[50, 69], [30, 60], [30, 35], [50, 23], [70, 35], [70, 60]],
    btn: [[34, 74], [27, 71], [27, 24], [64, 15], [73, 24], [73, 71]],
    pot: [50, 32], board: [50, 46],
  },
  landscape: {
    seat: [[31, 86], [8, 53], [25, 18], [50, 18], [75, 18], [92, 53]],
    hero: [45, 84],
    watch: { seat: [50, 86], btn: [42, 72] },
    bet: [[45, 69], [21, 53], [29, 37], [50, 36], [71, 37], [79, 53]],
    btn: [[37, 70], [17, 68], [33, 30], [58, 29], [67, 30], [83, 68]],
    pot: [50, 44], board: [50, 57],
  },
};

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
// What a playback that was cut short (rebuild, destroy) rejects with: the driver drops that playback and repaints.
export const HALT = Symbol('halt');

function h(tag, cls, html) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (html != null) e.innerHTML = html;
  return e;
}

const ICON = {
  ok: '<svg viewBox="0 0 16 16"><path d="M8 1.3l5.2 1.9v4.1c0 3.3-2.1 6-5.2 7.4-3.1-1.4-5.2-4.1-5.2-7.4V3.2z" fill="currentColor" opacity=".22"/><path d="M5.3 8.2l1.9 1.9 3.6-3.9" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  bad: '<svg viewBox="0 0 16 16"><path d="M8 1.6l6.6 11.8H1.4z" fill="currentColor" opacity=".22"/><path d="M8 6v3.6M8 11.6v.2" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/></svg>',
  part: '<svg viewBox="0 0 16 16"><circle cx="8" cy="8" r="6.2" fill="currentColor" opacity=".22"/><path d="M8 4.8v3.6l2.2 1.4" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  plus: '<svg viewBox="0 0 24 24"><path d="M12 6v12M6 12h12" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>',
};

export function cardEl(cls) {
  return h('div', 'hd-card ' + (cls || ''), '<div class="hd-card-in"><div class="hd-card-f"></div><div class="hd-card-b"></div></div>');
}

export function setFace(e, c) {
  e.dataset.c = c;
  e.dataset.s = c & 3;
  const r = RANK[c >> 2];
  e.querySelector('.hd-card-f').innerHTML =
    `<b${r === '10' ? ' class="hd-ten"' : ''}>${r}</b><svg class="hd-sm" viewBox="0 0 24 24"><path d="${SUIT[c & 3]}"/></svg><svg class="hd-lg" viewBox="0 0 24 24"><path d="${SUIT[c & 3]}"/></svg>`;
}

const HISTORY_MAX = 50; // hands in the history sheet

export class TableView {
  constructor(root, cfg) {
    this.root = root;
    this.cfg = cfg; // { sb, bb, maxSeats, heroSeat, decimals, net?, menu?, actions?, rules? }
    this.set = { fourColor: true, showBB: false, sound: true, haptic: true, ...(cfg.settings || {}) };
    this.hero = cfg.heroSeat ?? null;
    this.rot = this.hero ?? 0;
    this.rules = cfg.rules || null; // { pct, cap, rtp, voidMin }: the contract's rake and the declared RTP
    this.rest = { text: '', button: null, force: false };
    this.fast = false; // snap(): no pauses, no sounds
    this.naps = new Set(); // pauses of the playback under way
    this.live = false;
    this.vf = null;
    this.sitOut = false;
    this.autoTopUp = 0;
    this.topUpRequest = 0;
    this.pre = null;
    this.history = [];
    this.rand = rng(Date.now() & 0xffffffff);
    this.build();
    this.applySettings();
    this.ro = new ResizeObserver(() => this.relayout());
    this.ro.observe(root);
    this.relayout();
  }

  // Stops the playback under way: its pauses reject with HALT, so nothing of it runs on.
  halt() {
    for (const x of this.naps) { clearTimeout(x.timer); x.reject(HALT); }
    this.naps.clear();
  }

  destroy() {
    this.halt();
    this.cancelPrompt();
    this.clearActing();
    this.ro.disconnect();
    this.root.classList.remove('hd', 'hd-4c', 'hd-show', 'hd-live', 'hd-myturn', 'hd-snap', 'hd-real');
    this.root.innerHTML = '';
  }

  // The language changed: every label is drawn again. The driver then repaints seats and the hand (snap).
  rebuild() {
    this.halt();
    this.cancelPrompt();
    this.build();
    this.applySettings();
    this.L = null;
    this.relayout();
    this.setVerify(null, null);
  }

  nap(ms) {
    if (this.fast) return Promise.resolve();
    return new Promise((resolve, reject) => {
      const x = { reject, timer: setTimeout(() => { this.naps.delete(x); resolve(); }, ms) };
      this.naps.add(x);
    });
  }
  snd(name) { if (!this.fast) sfx[name](); }

  // ---------- formatting ----------

  fmt(a) {
    if (this.set.showBB) return tf('bbN', { n: (Math.round((a / this.cfg.bb) * 10) / 10).toLocaleString('en') });
    return fmtUnits(a, this.cfg.decimals);
  }

  vi(seat) { return (seat - this.rot + this.cfg.maxSeats) % this.cfg.maxSeats; }
  blinds() { return `${this.fmt(this.cfg.sb)} / ${this.fmt(this.cfg.bb)}`; }

  // ---------- DOM ----------

  build() {
    const r = this.root;
    r.classList.add('hd');
    r.classList.toggle('hd-real', !!this.cfg.net);
    r.innerHTML = '';
    // The way out is a button of its own at the left of the bar, under the store's capsule (which leaves the game
    // altogether): to the tables while watching, "Leave table" once seated (cfg.actions.exit decides what it does).
    this.top = h('div', 'hd-top', `<button class="hd-exit" data-a="exit" hidden><svg viewBox="0 0 24 24"><path d="M14.5 6l-6 6 6 6" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/></svg><span></span></button><div class="hd-title"><b></b><span><em></em><button class="hd-vf" data-a="fair" hidden></button></span></div><div class="hd-tools"><button class="hd-ic" data-a="history" aria-label="${t('history')}"><svg viewBox="0 0 24 24"><path d="M12 7v5l3 2M4 12a8 8 0 1 0 2.6-5.9M4 4v3.5h3.5" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg></button><button class="hd-ic" data-a="menu" aria-label="${t('menu')}"><svg viewBox="0 0 24 24"><path d="M5 7.5h14M5 12h14M5 16.5h14" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/></svg></button></div>`);
    this.stage = h('div', 'hd-stage');
    this.stage.append(h('div', 'hd-rail', '<div class="hd-felt"><div class="hd-mark"></div></div>'));
    this.potEl = h('div', 'hd-pot', `<span>${t('pot')}</span><b>0</b>`);
    this.sideEl = h('div', 'hd-side');
    this.boardEl = h('div', 'hd-board');
    this.boardCards = [0, 1, 2, 3, 4].map(() => cardEl('hd-bc'));
    this.boardEl.append(...this.boardCards);
    this.heroEl = h('div', 'hd-hero', '<div class="hd-hand"></div>');
    this.heroCards = [cardEl('hd-hc'), cardEl('hd-hc')];
    this.heroEl.prepend(...this.heroCards);
    this.handEl = this.heroEl.querySelector('.hd-hand');
    this.dbtn = h('div', 'hd-dbtn', 'D');
    this.stage.append(this.potEl, this.sideEl, this.boardEl, this.heroEl, this.dbtn);
    this.heroEl.hidden = this.hero == null;
    this.netEl = h('div', 'hd-net', '<i></i><span></span>');
    this.netEl.hidden = true;

    this.seats = [];
    this.bets = [];
    for (let i = 0; i < this.cfg.maxSeats; i++) {
      const s = h('div', 'hd-seat' + (i === 0 && this.hero != null ? ' hd-me' : ''), `
        <div class="hd-av"><img alt=""><svg class="hd-ring" viewBox="0 0 40 40"><circle cx="20" cy="20" r="18.5"/></svg></div>
        <div class="hd-hole"></div>
        <div class="hd-plate"><span class="hd-name"></span><b class="hd-stack"></b></div>
        <div class="hd-tag"></div><div class="hd-st"></div><div class="hd-eq"></div>
        <button class="hd-sit" type="button">${ICON.plus}<span></span></button>`);
      s.hidden = true;
      s.querySelector('.hd-sit').addEventListener('click', () => this.cfg.actions?.sit?.((i + this.rot) % this.cfg.maxSeats));
      const hole = [cardEl('hd-oc'), cardEl('hd-oc')];
      s.querySelector('.hd-hole').append(...hole);
      const bet = h('div', 'hd-bet', '<i></i><span></span>');
      this.stage.append(s, bet);
      this.seats.push({ el: s, hole, tag: s.querySelector('.hd-tag'), stack: s.querySelector('.hd-stack'), name: s.querySelector('.hd-name'), img: s.querySelector('img'), ring: s.querySelector('circle'), eq: s.querySelector('.hd-eq'), st: s.querySelector('.hd-st'), sit: s.querySelector('.hd-sit span') });
      this.bets.push(bet);
    }

    this.dock = h('div', 'hd-dock', `
      <div class="hd-timebar"><i></i></div>
      <div class="hd-turn" hidden>
        <div class="hd-size">
          <button class="hd-step" data-d="-1">−</button>
          <input class="hd-slider" type="range" min="0" max="1000" value="0">
          <button class="hd-step" data-d="1">+</button>
          <button class="hd-amt"></button>
        </div>
        <div class="hd-presets"></div>
        <div class="hd-btns">
          <button class="hd-b hd-fold"></button>
          <button class="hd-b hd-call"></button>
          <button class="hd-b hd-raise"></button>
        </div>
        <div class="hd-foldask" hidden><p></p><div><button data-a="keep"></button><button data-a="fold"></button></div></div>
      </div>
      <div class="hd-pre" hidden></div>
      <div class="hd-idle"><span></span><button hidden></button></div>`);
    this.sheetWrap = h('div', 'hd-sheetwrap');
    this.sheetWrap.hidden = true;
    r.append(h('div', 'hd-room'), this.top, this.stage, this.dock, this.netEl, this.sheetWrap);

    this.turnEl = this.dock.querySelector('.hd-turn');
    this.preEl = this.dock.querySelector('.hd-pre');
    this.idleEl = this.dock.querySelector('.hd-idle');
    this.timebar = this.dock.querySelector('.hd-timebar i');
    this.slider = this.dock.querySelector('.hd-slider');
    this.amtBtn = this.dock.querySelector('.hd-amt');
    this.presetsEl = this.dock.querySelector('.hd-presets');
    this.bFold = this.dock.querySelector('.hd-fold');
    this.bCall = this.dock.querySelector('.hd-call');
    this.bRaise = this.dock.querySelector('.hd-raise');
    this.foldAsk = this.dock.querySelector('.hd-foldask');

    this.top.addEventListener('click', (e) => {
      const a = e.target.closest('[data-a]')?.dataset.a;
      if (a === 'menu') this.openMenu();
      if (a === 'exit') this.cfg.actions?.exit?.();
      if (a === 'history') this.openHistory();
      if (a === 'fair') this.openHistory();
    });
    this.sheetWrap.addEventListener('click', (e) => { if (e.target === this.sheetWrap) this.closeSheet(); });
    this.idleEl.querySelector('button').addEventListener('click', () => { unlock(); this.idleBtn?.fn(); });
    this.bindTurn();
    this.setIdle(t('waiting'));
    this.top.querySelector('.hd-title b').textContent = this.blinds();
    if (this.handNo) this.top.querySelector('.hd-title em').textContent = `#${this.handNo}`;
  }

  place(el, p) { el.style.left = p[0] + '%'; el.style.top = p[1] + '%'; }
  // Where view seat i and its dealer button go: the bottom seat moves to the middle of the rim while nobody of ours sits there.
  // where a seat (on screen, 0 = bottom) sits among the six places of LAYOUT: a heads-up table puts the other player
  // straight across, at the top
  spot(i) { return this.cfg.maxSeats === 2 ? (i ? 3 : 0) : i % 6; }
  seatXY(i) { return this.spot(i) === 0 && this.hero == null ? this.L.watch.seat : this.L.seat[this.spot(i)]; }
  btnXY(i) { return this.spot(i) === 0 && this.hero == null ? this.L.watch.btn : this.L.btn[this.spot(i)]; }

  relayout() {
    const { width, height } = this.root.getBoundingClientRect();
    if (!width) return;
    const mode = width > height * 1.1 ? 'landscape' : 'portrait';
    if (this.root.dataset.mode === mode && this.L) return;
    this.root.dataset.mode = mode;
    this.L = LAYOUT[mode];
    this.seats.forEach((s, i) => { const p = this.seatXY(i); this.place(s.el, p); s.el.classList.toggle('hd-flip', p[0] > 60); });
    this.bets.forEach((b, i) => this.place(b, this.L.bet[this.spot(i)]));
    this.place(this.potEl, this.L.pot);
    this.place(this.sideEl, [this.L.pot[0], this.L.pot[1]]);
    this.place(this.boardEl, this.L.board);
    this.place(this.heroEl, this.L.hero);
    if (this.button != null) this.place(this.dbtn, this.btnXY(this.vi(this.button)));
  }

  /// The exit button's label (null hides it). `seated`: it stands for leaving a seat, not just the screen.
  setExit(label, seated = false) {
    this.exitLabel = { label, seated };
    const b = this.top.querySelector('.hd-exit');
    b.hidden = !label;
    b.classList.toggle('hd-seated', seated);
    b.querySelector('span').textContent = label || '';
  }

  applySettings() {
    this.root.classList.toggle('hd-4c', this.set.fourColor);
    setSound(this.set.sound);
  }

  // Puts `seat` (or seat 0, for someone watching) at the bottom. Whatever was on the table is cleared: the driver
  // repaints the seats and the hand.
  setHero(seat) {
    this.hero = seat;
    this.rot = seat ?? 0;
    this.seats[0].el.classList.toggle('hd-me', seat != null);
    this.heroEl.hidden = seat == null;
    if (this.L) this.place(this.seats[0].el, this.seatXY(0));
    this.resetTable();
  }

  // list: [{ seat, name, avatar, stack, hero, status }], status '' | 'wait' | 'out' | 'leave' | 'join'.
  // vacant: { seats: [...], open } draws the empty chairs; open ones can be tapped to sit down.
  setSeats(list, vacant) {
    this.info = {};
    this.seats.forEach((s) => { s.el.hidden = true; s.el.classList.remove('hd-vacant', 'hd-open'); });
    for (const p of list) {
      const s = this.seats[this.vi(p.seat)];
      this.info[p.seat] = p;
      s.el.hidden = false;
      s.name.textContent = p.hero ? t('you') : p.name;
      if (s.img.getAttribute('src') !== p.avatar) s.img.src = p.avatar;
      // During a hand the seats in it show the chips as the hand has moved them.
      if (!(this.live && this.disp && p.seat in this.disp.stack)) s.stack.textContent = this.fmt(p.stack);
      s.el.dataset.st = p.status || '';
      s.st.textContent = p.status ? t('st_' + p.status) : '';
    }
    for (const seat of vacant?.seats || []) {
      const s = this.seats[this.vi(seat)];
      s.el.hidden = false;
      s.el.dataset.st = '';
      s.el.classList.add('hd-vacant');
      s.el.classList.toggle('hd-open', !!vacant.open);
      s.sit.textContent = vacant.open ? t('sitHere') : '';
    }
  }

  // An empty table: no cards, no chips, nobody marked.
  resetTable() {
    this.cancelPrompt();
    this.clearActing();
    this.live = false;
    this.st = null;
    this.disp = null;
    this.board = [];
    this.revealed = null;
    this.root.classList.remove('hd-show', 'hd-live');
    this.boardCards.forEach((c) => { c.className = 'hd-card hd-bc'; });
    this.heroCards.forEach((c) => { c.className = 'hd-card hd-hc'; });
    this.handEl.textContent = '';
    this.sideEl.textContent = '';
    this.seats.forEach((s) => {
      s.el.classList.remove('hd-folded', 'hd-in', 'hd-winner', 'hd-shown', 'hd-acting', 'hd-bank');
      s.hole.forEach((c) => { c.className = 'hd-card hd-oc'; });
      s.tag.className = 'hd-tag';
      s.eq.textContent = '';
    });
    this.bets.forEach((b) => b.classList.remove('hd-on'));
    this.potEl.classList.remove('hd-on');
    this.dbtn.classList.remove('hd-on');
    this.hideControls();
    this.preEl.hidden = true;
    this.setIdle(t('waiting'));
  }

  // The hand as it stands, without replaying how it got there (arriving mid-hand, a reload, a hidden tab).
  async snap(st, handNo) {
    this.fast = true;
    this.root.classList.add('hd-snap');
    try {
      await this.startHand(st, handNo);
      await this.play(st);
    } finally {
      this.fast = false;
      setTimeout(() => this.root.classList.remove('hd-snap'), 60);
    }
  }

  // ---------- hand playback ----------

  async startHand(st, handNo) {
    this.st = st;
    this.ei = 0;
    this.board = [];
    this.pre = null;
    this.disp = { stack: {}, bet: {}, pot: 0 };
    // What each player sat down to this hand with, also when the state handed in is already further on.
    const won = {};
    for (const pot of st.result?.pots || []) for (const seat of pot.winners) won[seat] = (won[seat] || 0) + pot.shares[seat];
    for (const p of st.players) { this.disp.stack[p.seat] = p.stack + p.total + (p.dead || 0) - (won[p.seat] || 0); this.disp.bet[p.seat] = 0; }
    this.live = true;
    this.revealed = null;
    this.root.classList.add('hd-live');
    this.root.classList.remove('hd-show');
    this.boardCards.forEach((c) => { c.className = 'hd-card hd-bc'; });
    this.heroCards.forEach((c) => { c.className = 'hd-card hd-hc'; });
    this.handEl.textContent = '';
    this.sideEl.textContent = '';
    this.seats.forEach((s) => {
      s.el.classList.remove('hd-folded', 'hd-in', 'hd-winner', 'hd-shown', 'hd-acting', 'hd-bank');
      s.hole.forEach((c) => { c.className = 'hd-card hd-oc'; });
      s.tag.className = 'hd-tag';
      s.eq.textContent = '';
    });
    this.bets.forEach((b) => b.classList.remove('hd-on'));
    this.root.querySelectorAll('.hd-plus').forEach((e) => e.remove());
    this.button = st.button;
    this.place(this.dbtn, this.btnXY(this.vi(st.button)));
    this.dbtn.classList.add('hd-on');
    this.top.querySelector('.hd-title em').textContent = `#${handNo}`;
    this.handNo = handNo;
    this.inHand = st.players.some((p) => p.seat === this.hero);
    for (const p of st.players) this.seats[this.vi(p.seat)].el.classList.add('hd-in');
    this.refresh();
    await this.nap(250);
  }

  refresh() {
    if (!this.disp) return;
    for (const seat in this.disp.stack) {
      const i = this.vi(+seat);
      this.seats[i].stack.textContent = this.fmt(this.disp.stack[seat]);
      const b = this.disp.bet[seat];
      const el = this.bets[i];
      el.classList.toggle('hd-on', b > 0);
      if (b > 0) {
        el.lastChild.textContent = this.fmt(b);
        const bbs = b / this.cfg.bb;
        el.dataset.k = bbs >= 50 ? 4 : bbs >= 15 ? 3 : bbs >= 4 ? 2 : bbs >= 1 ? 1 : 0;
      }
    }
    const total = this.disp.pot + Object.values(this.disp.bet).reduce((a, b) => a + b, 0);
    this.potEl.classList.toggle('hd-on', total > 0);
    this.potEl.lastChild.textContent = this.fmt(total);
  }

  tag(seat, text, kind) {
    const s = this.seats[this.vi(seat)];
    s.tag.textContent = text;
    s.tag.className = 'hd-tag hd-on hd-t-' + kind;
  }

  async play(st) {
    this.st = st;
    for (; this.ei < st.events.length; this.ei++) await this.playEvent(st.events[this.ei], st);
    this.updatePre();
  }

  async playEvent(ev, st) {
    const d = this.disp;
    switch (ev.type) {
      case 'post':
        d.stack[ev.seat] -= ev.amount;
        if (ev.kind === 'dead') d.pot += ev.amount; else d.bet[ev.seat] += ev.amount;
        if (ev.kind === 'sb' || ev.kind === 'bb') this.tag(ev.seat, t(ev.kind), 'blind');
        this.snd('chip');
        this.refresh();
        await this.nap(160);
        break;
      case 'deal':
        await this.deal(st);
        break;
      case 'action': {
        d.stack[ev.seat] -= ev.amount || 0;
        d.bet[ev.seat] += ev.amount || 0;
        const s = this.seats[this.vi(ev.seat)];
        if (ev.action === 'fold') {
          s.el.classList.add('hd-folded');
          if (ev.seat === this.hero) this.heroCards.forEach((c) => c.classList.add('hd-mucked'));
          this.tag(ev.seat, t('fold'), 'fold');
          this.snd('fold');
        } else if (ev.allIn) {
          this.tag(ev.seat, `${t('allin')} ${this.fmt(d.bet[ev.seat])}`, 'allin');
          this.snd('allin');
        } else if (ev.action === 'check') {
          this.tag(ev.seat, t('check'), 'check');
          this.snd('check');
        } else {
          this.tag(ev.seat, `${t(ev.action)} ${this.fmt(ev.action === 'call' ? ev.amount : ev.to)}`, ev.action === 'call' ? 'call' : 'raise');
          this.snd('chip');
        }
        this.refresh();
        await this.nap(ev.action === 'fold' ? 260 : 380);
        break;
      }
      case 'street': {
        await this.collect();
        this.seats.forEach((s) => { if (!s.tag.classList.contains('hd-t-allin')) s.tag.className = 'hd-tag'; });
        for (const c of ev.cards) {
          const el = this.boardCards[this.board.length];
          setFace(el, c);
          this.board.push(c);
          el.classList.add('hd-dealt');
          this.snd('card');
          await this.nap(ev.cards.length === 3 ? 110 : 60);
          el.classList.add('hd-up');
        }
        this.strength();
        await this.nap(520);
        this.updateEquity();
        if (this.revealed) await this.nap(900);
        break;
      }
      case 'return':
        if (d.bet[ev.seat] >= ev.amount) d.bet[ev.seat] -= ev.amount; else d.pot -= ev.amount;
        d.stack[ev.seat] += ev.amount;
        this.refresh();
        await this.nap(260);
        break;
      case 'reveal':
        await this.collect();
        this.revealed = ev.seats.slice();
        this.showHoles(ev.seats, st);
        await this.nap(650);
        this.updateEquity();
        await this.nap(700);
        break;
      case 'showdown':
        await this.collect();
        this.seats.forEach((s) => { s.eq.textContent = ''; });
        this.showHoles(ev.shown, st);
        for (const seat of ev.mucked || []) {
          this.seats[this.vi(seat)].el.classList.add('hd-folded');
          this.tag(seat, t('muck'), 'fold');
        }
        await this.nap(800);
        break;
      case 'pots':
        await this.collect();
        await this.award(ev.pots, st);
        break;
      default:
    }
  }

  async deal(st) {
    const order = st.players.map((p) => p.seat);
    for (let round = 0; round < 2; round++) {
      for (const seat of order) {
        const hero = seat === this.hero;
        const c = hero ? this.heroCards[round] : this.seats[this.vi(seat)].hole[round];
        c.classList.add('hd-dealt');
        this.snd('card');
        await this.nap(55);
      }
    }
    const me = st.players.find((p) => p.seat === this.hero);
    if (me?.hole?.length === 2) {
      await this.nap(180);
      me.hole.forEach((c, i) => { setFace(this.heroCards[i], c); this.heroCards[i].classList.add('hd-up'); });
      this.strength();
    }
    this.revealed = null;
    await this.nap(300);
  }

  strength() {
    const me = this.st.players.find((p) => p.seat === this.hero);
    if (!me || me.folded || me.hole?.length !== 2) { this.handEl.textContent = ''; return; }
    if (this.board.length >= 3) this.handEl.textContent = catName(evaluate(me.hole.concat(this.board)));
    else this.handEl.textContent = me.hole[0] >> 2 === me.hole[1] >> 2 ? t('cat')[1] : '';
  }

  async collect() {
    const d = this.disp;
    let any = false;
    for (const seat in d.bet) {
      if (d.bet[seat] > 0) {
        any = true;
        this.fly(this.L.bet[this.spot(this.vi(+seat))], this.L.pot, this.bets[this.vi(+seat)].dataset.k);
        d.pot += d.bet[seat];
        d.bet[seat] = 0;
      }
    }
    if (!any) return;
    this.bets.forEach((b) => b.classList.remove('hd-on'));
    this.snd('chip');
    await this.nap(330);
    this.refresh();
  }

  fly(from, to, k) {
    if (this.fast) return;
    const c = h('div', 'hd-fly');
    c.dataset.k = k || 1;
    this.place(c, from);
    this.stage.append(c);
    c.animate([{ left: from[0] + '%', top: from[1] + '%', opacity: 1 }, { left: to[0] + '%', top: to[1] + '%', opacity: 0.2 }], { duration: 340, easing: 'cubic-bezier(.3,.7,.3,1)' }).onfinish = () => c.remove();
  }

  showHoles(seats, st) {
    for (const seat of seats) {
      const p = st.players.find((x) => x.seat === seat);
      if (p?.hole?.length !== 2) continue;
      if (seat === this.hero) {
        // Already face up, unless this browser could not open its own cards.
        p.hole.forEach((c, i) => { setFace(this.heroCards[i], c); this.heroCards[i].classList.add('hd-dealt', 'hd-up'); });
        continue;
      }
      const s = this.seats[this.vi(seat)];
      s.el.classList.add('hd-shown');
      p.hole.forEach((c, i) => { setFace(s.hole[i], c); s.hole[i].classList.add('hd-dealt', 'hd-up'); });
    }
    this.snd('card');
  }

  updateEquity() {
    if (!this.revealed || this.board.length === 5) { this.seats.forEach((s) => { s.eq.textContent = ''; }); return; }
    const ps = this.revealed.map((seat) => this.st.players.find((p) => p.seat === seat));
    if (this.fast || ps.some((p) => p?.hole?.length !== 2)) return;
    const eq = equityKnown(ps.map((p) => p.hole), this.board, this.rand);
    ps.forEach((p, i) => { this.seats[this.vi(p.seat)].eq.textContent = Math.round(eq[i] * 100) + '%'; });
  }

  async award(pots, st) {
    const res = st.result;
    this.sideEl.textContent = '';
    for (let n = pots.length - 1; n >= 0; n--) {
      const pot = pots[n];
      const showdown = res && !res.wonWithoutShowdown;
      this.root.querySelectorAll('.hd-win').forEach((c) => c.classList.remove('hd-win'));
      this.seats.forEach((s) => s.el.classList.remove('hd-winner'));
      if (showdown) {
        this.root.classList.add('hd-show');
        const best = new Set();
        for (const seat of pot.winners) res.hands[seat]?.best.forEach((c) => best.add(String(c)));
        this.root.querySelectorAll('.hd-card.hd-up').forEach((c) => { if (best.has(c.dataset.c)) c.classList.add('hd-win'); });
        for (const seat of pot.winners) if (res.hands[seat]) this.tag(seat, catName(res.hands[seat]), 'win');
      }
      for (const seat of pot.winners) {
        const i = this.vi(seat);
        this.seats[i].el.classList.add('hd-winner');
        this.fly(this.L.pot, this.seatXY(i), 3);
        this.disp.stack[seat] += pot.shares[seat];
        if (this.fast) continue;
        const up = h('div', 'hd-plus', '+' + this.fmt(pot.shares[seat]));
        this.seats[i].el.append(up);
        setTimeout(() => up.remove(), 1900);
      }
      this.disp.pot -= pot.amount;
      if (pot.winners.includes(this.hero)) { this.snd('win'); if (this.set.haptic && !this.fast) buzz(40); } else this.snd('chip');
      await this.nap(360);
      this.refresh();
      await this.nap(showdown ? 1700 : 900);
    }
    // The table's rake (st.rake: { total, by: { seat: share } }, set by the driver) comes off what the winners took.
    if (st.rake?.total > 0) {
      for (const seat in st.rake.by) if (seat in this.disp.stack) this.disp.stack[seat] -= st.rake.by[seat];
      this.sideEl.textContent = tf('rakeLine', { a: this.fmt(st.rake.total) });
      this.refresh();
    }
  }

  /// The hands kept from earlier visits (cfg.actions.history is told every change, to keep them): they join the
  /// ones of this visit, newest first.
  setHistory(list) {
    const ok = (g) => g && Number.isSafeInteger(g.no) && Array.isArray(g.hole) && g.hole.length === 2 && Array.isArray(g.board) && Number.isFinite(g.net);
    for (const g of Array.isArray(list) ? list.filter(ok) : []) if (!this.history.some((x) => x.no === g.no)) this.history.push(g);
    this.history.sort((a, b) => b.no - a.no);
    this.history.length = Math.min(this.history.length, HISTORY_MAX);
  }

  // extra.net: the player's result as the server settled it (after rake); without it, what the engine paid.
  async endHand(st, extra = {}) {
    const me = st.players.find((p) => p.seat === this.hero);
    if (me && me.hole?.length === 2 && !this.history.some((g) => g.no === this.handNo)) {
      const paid = st.result?.payouts?.[me.seat] || 0;
      this.history.unshift({ no: this.handNo, hole: me.hole.slice(), board: this.board.slice(), net: extra.net ?? paid - me.total - (me.dead || 0), v: null });
      this.history.length = Math.min(this.history.length, HISTORY_MAX);
      this.cfg.actions?.history?.(this.history);
    }
    this.hideControls();
    this.clearActing();
    this.preEl.hidden = true;
    this.pre = null;
    this.live = false;
    this.root.classList.remove('hd-live');
    this.setIdle(t('waiting'));
    await this.nap(700);
    this.dbtn.classList.remove('hd-on');
  }

  // ---------- timers ----------

  // ms: time left; total: the length of the whole clock, so a clock joined late starts part-way round.
  setActing(seat, ms, { total = ms, bank = false } = {}) {
    this.clearActing();
    const s = this.seats[this.vi(seat)];
    s.el.classList.add('hd-acting');
    s.el.classList.toggle('hd-bank', bank);
    const from = total > 0 ? 116.3 * (1 - Math.min(1, ms / total)) : 116.3;
    this.ringAnim = s.ring.animate([{ strokeDashoffset: from }, { strokeDashoffset: 116.3 }], { duration: Math.max(0, ms), fill: 'forwards' });
  }

  clearActing() {
    this.ringAnim?.cancel();
    this.seats.forEach((s) => s.el.classList.remove('hd-acting', 'hd-bank'));
  }

  // ---------- the player's turn ----------

  bindTurn() {
    this.slider.addEventListener('input', () => {
      const p = this.slider.value / 1000;
      const { minRaiseTo: lo, maxRaiseTo: hi } = this.L0;
      this.setAmount(p >= 1 ? hi : lo + Math.round(((hi - lo) * p * p) / this.cfg.sb) * this.cfg.sb, true);
    });
    this.dock.querySelectorAll('.hd-step').forEach((b) => b.addEventListener('click', () => this.setAmount(this.amount + b.dataset.d * this.cfg.bb)));
    this.amtBtn.addEventListener('click', () => this.openKeypad());
    this.bFold.addEventListener('click', () => {
      if (this.L0.canCheck) {
        this.foldAsk.hidden = false;
        return;
      }
      this.answer?.({ type: 'fold' });
    });
    this.foldAsk.addEventListener('click', (e) => {
      const a = e.target.dataset.a;
      if (!a) return;
      this.foldAsk.hidden = true;
      if (a === 'fold') this.answer?.({ type: 'fold' });
    });
    this.bCall.addEventListener('click', () => this.answer?.({ type: this.L0.canCheck ? 'check' : 'call' }));
    this.bRaise.addEventListener('click', () => this.answer?.({ type: 'raise', to: this.amount }));
    this.presetsEl.addEventListener('click', (e) => {
      const b = e.target.closest('button');
      if (b && !b.disabled) this.setAmount(+b.dataset.to);
    });
    this.preEl.addEventListener('click', (e) => {
      const b = e.target.closest('button');
      if (!b) return;
      const same = this.pre && this.pre.kind === b.dataset.k;
      this.pre = same ? null : { kind: b.dataset.k, amount: +b.dataset.amt || 0 };
      this.updatePre();
    });
  }

  setAmount(v, fromSlider) {
    const { minRaiseTo: lo, maxRaiseTo: hi } = this.L0;
    this.amount = Math.max(lo, Math.min(hi, v));
    const all = this.amount === hi;
    this.amtBtn.textContent = this.fmt(this.amount);
    this.bRaise.innerHTML = `<small>${all ? t('allin') : t(this.L0.raiseIsBet ? 'bet' : 'raiseTo')}</small><b>${this.fmt(this.amount)}</b>`;
    this.bRaise.classList.toggle('hd-all', all);
    if (!fromSlider) this.slider.value = hi === lo ? 1000 : Math.round(Math.sqrt((this.amount - lo) / (hi - lo)) * 1000);
    this.presetsEl.querySelectorAll('button').forEach((b) => b.classList.toggle('hd-sel', +b.dataset.to === this.amount));
  }

  presets(st, L) {
    const call = L.callAmount;
    const pot = st.pot;
    const snap = (v) => Math.round(v / this.cfg.sb) * this.cfg.sb;
    let list;
    if (st.street === 'preflop') list = [2.5, 3, 4].map((m) => [m + 'x', snap(st.currentBet * m)]);
    else list = [[33, 1 / 3], [50, 0.5], [75, 0.75], [100, 1]].map(([l, f]) => [l === 100 ? t('potBtn') : l + '%', snap(st.currentBet + f * (pot + call))]);
    list.push([t('allin'), L.maxRaiseTo]);
    this.presetsEl.innerHTML = '';
    list.forEach(([label, to], i) => {
      const b = h('button', i === list.length - 1 ? 'hd-pall' : '', label);
      const off = i < list.length - 1 && (to < L.minRaiseTo || to >= L.maxRaiseTo);
      b.disabled = off;
      b.dataset.to = to;
      this.presetsEl.append(b);
    });
  }

  // time: { base, bank } runs the clock here and answers a timeout itself (local.js). With time.server
  // ({ left, total, banking, bank }) the clock is the server's: when it runs out here the buttons go away and the
  // promise resolves null; what happened is in the next state.
  promptHero(st, L, time) {
    this.L0 = L;
    const done = (a) => { this.hideControls(); this.clearActing(); return { seat: L.seat, ...a }; };

    // A pre-selected action answers at once if it still applies.
    const pre = this.pre;
    this.pre = null;
    if (pre) {
      let a = null;
      if (pre.kind === 'cf') a = { type: L.canCheck ? 'check' : 'fold' };
      else if (pre.kind === 'check' && L.canCheck) a = { type: 'check' };
      else if (pre.kind === 'call' && !L.canCheck && L.callAmount === pre.amount) a = { type: 'call' };
      else if (pre.kind === 'any') a = { type: L.canCheck ? 'check' : 'call' };
      if (a) return sleep(350).then(() => done(a));
    }

    this.preEl.hidden = true;
    this.idleEl.hidden = true;
    this.turnEl.hidden = false;
    this.foldAsk.hidden = true;
    this.foldAsk.querySelector('p').textContent = t('foldFree');
    this.foldAsk.querySelector('[data-a=keep]').textContent = t('check');
    this.foldAsk.querySelector('[data-a=fold]').textContent = t('foldAnyway');
    this.bFold.textContent = t('fold');
    const callAll = !L.canCheck && !L.canRaise && L.callAmount > 0 && st.players.find((p) => p.seat === L.seat).stack === L.callAmount;
    this.bCall.innerHTML = L.canCheck ? `<b>${t('check')}</b>` : `<small>${callAll ? t('allin') : t('call')}</small><b>${this.fmt(L.callAmount)}</b>`;
    this.turnEl.classList.toggle('hd-noraise', !L.canRaise);
    if (L.canRaise) {
      this.presets(st, L);
      this.setAmount(L.minRaiseTo);
    }
    this.root.classList.add('hd-myturn');
    sfx.turn();
    if (this.set.haptic) buzz(25);

    return new Promise((resolve) => {
      const stop = () => { clearTimeout(this.t1); clearTimeout(this.t2); clearTimeout(this.t3); this.barAnim?.cancel(); };
      this.answer = (a) => {
        stop();
        this.answer = null;
        this.clock = null;
        if (a) return resolve(done(a));
        this.hideControls();
        this.clearActing();
        this.updatePre();
        resolve(null);
      };
      const run = (ms, total, bank) => {
        this.setActing(L.seat, ms, { total, bank });
        this.dock.classList.toggle('hd-bank', bank);
        this.barAnim?.cancel();
        this.barAnim = this.timebar.animate([{ transform: `scaleX(${total > 0 ? Math.min(1, ms / total) : 0})` }, { transform: 'scaleX(0)' }], { duration: Math.max(0, ms), fill: 'forwards' });
      };
      const hurry = (ms) => { this.t3 = setTimeout(() => { sfx.hurry(); if (this.set.haptic) buzz(60); }, ms); };
      if (time.server) {
        // The page's clock may run a little ahead of the server's: the buttons stay a moment past zero.
        const GRACE = 400;
        this.clock = (c) => {
          stop();
          if (c.banking) {
            run(c.left, Math.max(c.bank, c.left), true);
            this.t1 = setTimeout(() => this.answer?.(null), c.left + GRACE);
            return;
          }
          run(c.left, c.total, false);
          if (c.left > 5000) hurry(c.left - 5000);
          this.t1 = setTimeout(() => {
            if (c.bank <= 0) return this.answer?.(null);
            run(c.bank, c.bank, true);
            this.t2 = setTimeout(() => this.answer?.(null), c.bank + GRACE);
          }, c.left);
        };
        this.clock(time);
        return;
      }
      run(time.base, time.base, false);
      hurry(Math.max(0, time.base - 5000));
      this.t1 = setTimeout(() => {
        if (time.bank <= 0) return this.answer({ type: L.canCheck ? 'check' : 'fold', timeout: true });
        run(time.bank, time.bank, true);
        time.usedBank = true;
        this.t2 = setTimeout(() => this.answer({ type: L.canCheck ? 'check' : 'fold', timeout: true }), time.bank);
      }, time.base);
    });
  }

  // The server's clock for the open prompt changed (the time bank started).
  retime(time) { this.clock?.(time); }

  // The turn is over without an answer from here.
  cancelPrompt() { this.answer?.(null); }

  hideControls() {
    this.turnEl.hidden = true;
    this.root.classList.remove('hd-myturn');
    this.dock.classList.remove('hd-bank');
    this.closeSheet('keypad');
  }

  // What the dock says when there is nothing to do. On a real table the driver supplies the line (setRest): `text`
  // only says whether there is something to say ('' = the player is in the hand and waits for his turn).
  setIdle(text) {
    this.idleText = text;
    this.idleEl.hidden = false;
    this.preEl.hidden = true;
    let shown = text;
    let btn = null;
    if (this.cfg.net) {
      shown = text === '' && !this.rest.force ? '' : this.rest.text;
      btn = text === '' && !this.rest.force ? null : this.rest.button;
    } else if (this.sitOut) {
      shown = t('sittingOut');
      btn = { label: t('imBack'), fn: () => { this.sitOut = false; this.setIdle(t('waiting')); } };
    }
    this.idleEl.firstChild.textContent = shown;
    const b = this.idleEl.querySelector('button');
    this.idleBtn = btn;
    b.hidden = !btn;
    b.textContent = btn ? btn.label : '';
  }

  // force: say it even while the player is in a hand (he is away, or cannot act): it takes the place of the pre-actions.
  setRest(text, button = null, force = false) {
    this.rest = { text, button, force };
    if (!this.turnEl.hidden) return;
    if (this.live && this.st) this.updatePre();
    else this.setIdle(this.idleText);
  }

  // '' | 'down' | 'paused': a small notice under the top bar while the table cannot be reached.
  setLink(kind) {
    this.netEl.hidden = !kind;
    this.netEl.dataset.k = kind || '';
    this.netEl.lastChild.textContent = kind === 'paused' ? t('paused') : kind ? t('reconnecting') : '';
  }

  // The shuffle check of hand `no`: res from verify.js (null clears the mark). Shown by the hand number and kept
  // with the hand in the history; a mismatch also opens a warning. "Verified" only when nothing was left unchecked
  // (res.confirmed); a check that comes in again for an older hand (a retry) updates the history, not the mark of
  // a newer hand.
  setVerify(no, res) {
    if (res) {
      const kind = !res.ok ? 'bad' : res.confirmed ? 'ok' : 'part';
      const g = this.history.find((x) => x.no === no);
      if (g) { g.v = { kind, ...res }; this.cfg.actions?.history?.(this.history); }
      if (!this.vf || no >= this.vf.no || kind === 'bad') this.vf = { no, kind };
      if (kind === 'bad') {
        const body = h('div', 'hd-ask', `<p>${tf('vBadBody', { n: no })}</p>`);
        this.sheet('alert', t('vBadTitle'), body);
      }
    }
    const el = this.top.querySelector('.hd-vf');
    el.hidden = !this.vf;
    if (!this.vf) return;
    el.dataset.v = this.vf.kind;
    el.innerHTML = `${ICON[this.vf.kind]}<u>${t(this.vf.kind === 'ok' ? 'verified' : this.vf.kind === 'bad' ? 'verifyBad' : 'verifyPart')}</u>`;
  }

  updatePre() {
    const st = this.st;
    if (!st || !this.live) { this.preEl.hidden = true; return; }
    const me = st.players.find((p) => p.seat === this.hero);
    const away = !!this.cfg.net && this.rest.force;
    if (away) this.pre = null;
    const live = !away && me && !me.folded && !me.allIn && st.toAct != null && st.toAct !== me.seat && st.street !== 'done' && st.street !== 'showdown';
    if (!live) {
      this.preEl.hidden = true;
      if (this.turnEl.hidden) this.setIdle(me && !me.folded ? '' : t('waiting'));
      return;
    }
    const owe = Math.min(st.currentBet - me.bet, me.stack);
    if (this.pre && ((this.pre.kind === 'call' && this.pre.amount !== owe) || (this.pre.kind === 'check' && owe > 0))) this.pre = null;
    const items = [['cf', owe > 0 ? t('fold') : t('preCheckFold'), 0], owe > 0 ? ['call', `${t('preCall')} ${this.fmt(owe)}`, owe] : ['check', t('preCheck'), 0], ['any', t('preCallAny'), 0]];
    this.preEl.innerHTML = '';
    for (const [k, label, amt] of items) {
      const b = h('button', this.pre?.kind === k ? 'hd-sel' : '', `<i></i>${label}`);
      b.dataset.k = k;
      b.dataset.amt = amt;
      this.preEl.append(b);
    }
    this.idleEl.hidden = true;
    this.preEl.hidden = false;
  }

  // ---------- sheets ----------

  sheet(kind, title, body, onClose = null) {
    const prev = this.onSheetClose;
    this.onSheetClose = null;
    prev?.();
    this.onSheetClose = onClose;
    this.sheetWrap.innerHTML = '';
    const s = h('div', 'hd-sheet hd-s-' + kind, `<header><b>${title}</b><button class="hd-ic" aria-label="${t('close')}"><svg viewBox="0 0 24 24"><path d="M6.5 6.5l11 11M17.5 6.5l-11 11" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/></svg></button></header>`);
    s.querySelector('header button').addEventListener('click', () => this.closeSheet());
    s.append(body);
    this.sheetWrap.dataset.kind = kind;
    this.sheetWrap.append(s);
    this.sheetWrap.hidden = false;
    return s;
  }

  closeSheet(only) {
    if (only && this.sheetWrap.dataset.kind !== only) return;
    if (this.sheetWrap.dataset.kind === 'buyin' && !only && !this.cfg.net) return; // the prototype's first buy-in has to be answered
    this.sheetWrap.hidden = true;
    this.sheetWrap.dataset.kind = '';
    const fn = this.onSheetClose;
    this.onSheetClose = null;
    fn?.();
  }

  // A question with two answers -> true (ok) or false (cancel, or the sheet was closed).
  confirm(title, text, okLabel, cancelLabel = t('cancel'), danger = false) {
    return new Promise((resolve) => {
      const body = h('div', 'hd-ask', `<p></p><div><button class="hd-b hd-quiet" data-a="no"></button><button class="hd-b ${danger ? 'hd-fold' : 'hd-call'}" data-a="yes"></button></div>`);
      body.querySelector('p').textContent = text;
      body.querySelector('[data-a=no]').textContent = cancelLabel;
      body.querySelector('[data-a=yes]').textContent = okLabel;
      let answer = false;
      body.addEventListener('click', (e) => {
        const a = e.target.closest('[data-a]')?.dataset.a;
        if (!a) return;
        answer = a === 'yes';
        this.closeSheet();
      });
      this.sheet('ask', title, body, () => resolve(answer));
    });
  }

  toggleRow(label, key, obj, after) {
    const row = h('button', 'hd-row' + (obj[key] ? ' hd-on' : ''), `<span>${label}</span><i></i>`);
    row.addEventListener('click', () => { obj[key] = !obj[key]; row.classList.toggle('hd-on', !!obj[key]); after?.(); });
    return row;
  }

  openMenu() {
    const body = h('div', 'hd-list');
    const link = (label, fn, danger) => { const b = h('button', 'hd-row hd-link' + (danger ? ' hd-danger' : ''), `<span>${label}</span><em>›</em>`); b.addEventListener('click', fn); return b; };
    const title = () => { this.top.querySelector('.hd-title b').textContent = this.blinds(); };
    if (this.cfg.menu) {
      // The real table: what the menu offers depends on the seat (session.js).
      for (const it of this.cfg.menu()) {
        if (it.toggle) {
          const obj = { on: it.on };
          body.append(this.toggleRow(it.label, 'on', obj, () => { this.closeSheet(); it.toggle(obj.on); }));
        } else body.append(link(it.label, () => { this.closeSheet(); it.go(); }, it.danger));
      }
    } else {
      body.append(this.toggleRow(t('sitOutNext'), 'sitOut', this), link(t('topUp'), () => this.askBuyIn(true)));
    }
    const saved = () => this.cfg.actions?.settings?.(this.set);
    body.append(
      h('h4', '', t('settings')),
      this.toggleRow(t('fourColor'), 'fourColor', this.set, () => { this.applySettings(); saved(); }),
      this.toggleRow(t('showBB'), 'showBB', this.set, () => { if (this.disp) this.refresh(); title(); this.cfg.actions?.repaint?.(); saved(); }),
      this.toggleRow(t('sound'), 'sound', this.set, () => { this.applySettings(); saved(); }),
      this.toggleRow(t('haptic'), 'haptic', this.set, saved),
      link(t('faqTitle'), () => this.sheet('rules', t('faqTitle'), faqBody())),
      link(t('rules'), () => this.openRules()),
    );
    if (this.cfg.net) body.append(link(t('fairness'), () => this.openFairness()));
    this.sheet('menu', t('menu'), body);
  }

  openRules() {
    this.sheet('rules', t('rules'), rulesBody(this.rules));
  }

  openFairness() {
    const body = h('div', 'hd-rules');
    const vars = { min: this.rules?.voidMin ?? 30 };
    body.append(h('h4', '', t('fairHow')));
    for (const p of t('fairBody')) body.appendChild(h('p', '')).textContent = String(p).replace('{min}', vars.min);
    body.append(h('h4', '', t('fairTrust')));
    const ul = body.appendChild(h('ul', ''));
    for (const p of t('fairTrustBody')) ul.appendChild(h('li', '')).textContent = String(p).replace('{min}', vars.min);
    this.sheet('rules', t('fairness'), body);
  }

  openHistory() {
    const body = h('div', 'hd-hist');
    if (!this.history.length) body.append(h('p', 'hd-empty', t('noHands')));
    for (const g of this.history) {
      const row = h(g.v ? 'button' : 'div', 'hd-hrow', `<span>#${g.no}</span><div class="hd-hcards"></div><i class="hd-hv"></i><b class="${g.net > 0 ? 'hd-up2' : g.net < 0 ? 'hd-dn' : ''}">${g.net > 0 ? '+' : g.net < 0 ? '−' : ''}${this.fmt(Math.abs(g.net))}</b>`);
      const box = row.querySelector('.hd-hcards');
      const cards = (to, list) => list.forEach((c) => { const e = cardEl('hd-xs hd-up'); setFace(e, c); to.append(e); });
      cards(box, g.hole);
      box.append(h('i'));
      cards(box, g.board);
      body.append(row);
      if (!g.v) continue;
      // The shuffle check of this hand: tap for the seed, the random round and the board it gives.
      const mark = row.querySelector('.hd-hv');
      mark.dataset.v = g.v.kind;
      mark.innerHTML = ICON[g.v.kind];
      const more = h('div', 'hd-hmore', `<p></p><dl><dt>${t('vRound')}</dt><dd></dd><dt>${t('vSeed')}</dt><dd class="hd-mono"></dd><dt>${t('vBoard')}</dt><dd class="hd-hcards"></dd></dl>`);
      more.hidden = true;
      more.dataset.v = g.v.kind;
      more.querySelector('p').textContent = t(g.v.kind === 'ok' ? 'vOkText' : g.v.kind === 'bad' ? 'vBadText' : 'vPartText');
      const dd = more.querySelectorAll('dd');
      dd[0].textContent = String(g.v.drandRound);
      dd[1].textContent = g.v.seed;
      cards(dd[2], g.v.board);
      row.addEventListener('click', () => { more.hidden = !more.hidden; });
      body.append(more);
    }
    this.sheet('history', t('history'), body);
  }

  openKeypad() {
    const L = this.L0;
    let s = '';
    const body = h('div', 'hd-pad', `<div class="hd-padv"><b></b><span>${t('min')} ${this.fmt(L.minRaiseTo)} · ${t('allin')} ${this.fmt(L.maxRaiseTo)}</span></div><div class="hd-keys"></div>`);
    const out = body.querySelector('b');
    const show = () => { out.textContent = s || '0'; };
    const keys = body.querySelector('.hd-keys');
    for (const k of ['1', '2', '3', '4', '5', '6', '7', '8', '9', '.', '0', '⌫']) {
      const b = h('button', '', k);
      b.addEventListener('click', () => {
        if (k === '⌫') s = s.slice(0, -1);
        else if (k === '.' ? !s.includes('.') : !/\.\d\d$/.test(s) && s.length < 9) s += k;
        show();
      });
      keys.append(b);
    }
    const ok = h('button', 'hd-b hd-raise hd-ok', `<b>${t('confirm')}</b>`);
    ok.addEventListener('click', () => {
      // Whatever is typed lands on a multiple of the small blind (setAmount keeps it within the legal range).
      const units = this.set.showBB ? Math.round(parseFloat(s) * this.cfg.bb) : parseUnits(s.replace(/\.$/, ''), this.cfg.decimals);
      if (units > 0) this.setAmount(Math.round(units / this.cfg.sb) * this.cfg.sb || this.cfg.sb);
      this.closeSheet('keypad');
    });
    body.append(ok);
    show();
    this.sheet('keypad', t(L.raiseIsBet ? 'bet' : 'raiseTo'), body);
  }

  // Resolves with the chips to bring (null when the sheet was closed). `add` = topping up from the menu.
  // o: { min, max, def, balance, note } in units; the prototype's table has 40 to 100 big blinds.
  askBuyIn(add, o = {}) {
    const { bb, sb, decimals } = this.cfg;
    const lo = o.min ?? 40 * bb;
    const hi = Math.max(lo, o.max ?? 100 * bb);
    const unit = this.cfg.net ? sb : bb;
    const snap = (v) => (v >= hi ? hi : Math.max(lo, Math.min(hi, lo + Math.round((v - lo) / unit) * unit)));
    const round = hi - lo >= 40 * bb ? 10 * bb : bb; // the middle button lands on a round number
    const mid = snap(Math.round((lo + hi) / 2 / round) * round);
    const bbs = (v) => tf('bbN', { n: Math.round((v / bb) * 10) / 10 });
    return new Promise((resolve) => {
      let v = snap(o.def ?? Math.min(hi, 100 * bb));
      const body = h('div', 'hd-buy', `
        <p>${t('buyInSub')}</p>
        <div class="hd-buyv"><b></b><span></span></div>
        <input class="hd-slider" type="range" min="0" max="1000" value="0">
        <div class="hd-buyq"><button data-v="${lo}">${bbs(lo)}</button><button data-v="${mid}">${bbs(mid)}</button><button data-v="${hi}">${bbs(hi)}</button></div>`);
      const slider = body.querySelector('input');
      const out = body.querySelector('.hd-buyv b');
      const sub = body.querySelector('.hd-buyv span');
      const show = (fromSlider) => {
        out.textContent = fmtUnits(v, decimals);
        sub.textContent = bbs(v);
        if (!fromSlider) slider.value = hi === lo ? 1000 : Math.round(((v - lo) / (hi - lo)) * 1000);
      };
      slider.disabled = hi === lo;
      slider.addEventListener('input', () => { v = snap(lo + ((hi - lo) * slider.value) / 1000); show(true); });
      body.querySelector('.hd-buyq').addEventListener('click', (e) => { if (e.target.dataset.v) { v = +e.target.dataset.v; show(); } });
      if (o.balance != null) body.append(h('div', 'hd-bal', `<span>${t('balance')}</span><b>${fmtUnits(o.balance, decimals)}</b>`));
      const auto = { on: this.autoTopUp > 0 };
      if (!this.cfg.net) body.append(this.toggleRow(t('autoTopUp'), 'on', auto));
      const ok = h('button', 'hd-b hd-raise hd-ok', `<b>${add ? t('topUp') : t('sit')}</b>`);
      let answered = false;
      ok.addEventListener('click', () => {
        unlock();
        this.autoTopUp = auto.on ? v : 0;
        answered = true;
        this.sheetWrap.dataset.kind = '';
        this.closeSheet();
        if (add) this.topUpRequest = v;
        resolve(v);
      });
      if (o.note) body.appendChild(h('p', 'hd-note', '')).textContent = o.note;
      if (add) body.append(h('p', 'hd-note', t('topUpNext')));
      body.append(ok);
      show();
      this.sheet(add ? 'topup' : 'buyin', add ? t('topUp') : t('buyIn'), body, () => { if (!answered) resolve(null); });
    });
  }
}
