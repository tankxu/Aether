// 德州扑克：牌桌界面、规则引擎、机器人来自 Sunfair 德州扑克（ui.js、engine.js、bots.js 等原样拷贝），
// 这里只写驱动它的两种角色：
//   · 庄家：在 Aether 里打开（aether-app://）。牌局在这台手机上跑：没有客人时 1v1 对机器人；
//     点右上角的“邀请”在局域网开放，同一 Wi-Fi 的朋友扫码入座，机器人在这手牌结束后离开。
//   · 客人：浏览器打开（http://手机地址）。连 WebSocket，只收到自己能看的局面（别人的底牌在摊牌前不会发过来）。
// 消息：庄家 → 客人 welcome / seats / hand / st / turn / acting / end / snap，客人 → 庄家 join / act。

import { TableView, HALT } from './ui.js';
import { setLang } from './i18n.js';
import { createHand, legal, act } from './engine.js';
import { decide, rng } from './bots.js';
import { publicEngineState } from './view.js';

setLang('zh-Hant');
const SB = 50, BB = 100, SEATS = 6, START = 100 * BB;
const ACTION_MS = 20000;      // 真人的思考时间
const BOT_NAMES = ['Mika', 'Odin', 'Sora', 'Juno', 'Reza', 'Lena', 'Kato', 'Vera'];
const JOIN_ORDER = [3, 2, 4, 1, 5];  // 客人入座的顺序：先坐对面
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const avatar = (n) => `./art/a${n}.webp`;
const el = (tag, cls, html = '') => { const e = document.createElement(tag); if (cls) e.className = cls; e.innerHTML = html; return e; };
const root = document.getElementById('game-root');
const isHost = location.protocol === 'aether-app:';
const cfgBase = { sb: SB, bb: BB, maxSeats: SEATS, decimals: 2 };

function shuffled() {
  const d = Array.from({ length: 52 }, (_, i) => i);
  const r = new Uint32Array(52);
  crypto.getRandomValues(r);
  for (let i = 51; i > 0; i--) {
    const j = r[i] % (i + 1);
    [d[i], d[j]] = [d[j], d[i]];
  }
  return d;
}

// 加一个“邀请”按钮到顶栏右边
function addTopButton(view, label, fn) {
  const tools = view.top.querySelector('.hd-tools');
  const b = el('button', 'hd-ic lan-invite-btn', `<svg viewBox="0 0 24 24"><path d="M9 11a3.5 3.5 0 1 0 0-7 3.5 3.5 0 0 0 0 7zM2.5 20a6.5 6.5 0 0 1 13 0M18 8v6M15 11h6" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg>`);
  b.setAttribute('aria-label', label);
  b.addEventListener('click', fn);
  tools.prepend(b);
}

// ======================= 庄家 =======================

function host() {
  const seats = Array(SEATS).fill(null); // seat → { seat, name, avatar, stack, kind: host / bot / guest, sock, gone, waiting }
  const bySock = new Map();
  const used = new Set();
  const pickAvatar = () => { const free = [...Array(16).keys()].filter((i) => !used.has(i)); const n = free[Math.floor(Math.random() * free.length)] ?? 0; used.add(n); return n; };
  let lan = null;          // lan.start 的结果
  let hand = null;         // { no, st }：进行中的一手
  let pending = null;      // 等客人出手 { seat, no, resolve, timer }
  const rand = rng((Date.now() ^ 0x5eed) >>> 0);

  const view = new TableView(root, {
    ...cfgBase, heroSeat: 0,
    menu: () => [
      { label: '邀请朋友（局域网）', go: invite },
      { label: '下一手暂离', toggle: (on) => { view.sitOut = on; }, on: view.sitOut },
    ],
  });
  addTopButton(view, '邀请朋友', invite);

  const name = localStorage.getItem('holdem.name') || '庄家';
  const sit = (seat, p) => { seats[seat] = { seat, stack: START, ...p }; };
  const n0 = pickAvatar();
  sit(0, { name, avatar: avatar(n0), kind: 'host' });
  const addBot = () => {
    const seat = [3, ...JOIN_ORDER].find((i) => !seats[i]);
    if (seat == null) return;
    const n = pickAvatar();
    sit(seat, { name: BOT_NAMES[n % BOT_NAMES.length], avatar: avatar(n), kind: 'bot', avatarNo: n });
  };
  addBot();

  const humans = () => seats.filter((s) => s?.kind === 'guest' && !s.gone);
  const send = (sock, m) => aether.lan.send({ to: sock, data: JSON.stringify(m) }).catch(() => {});
  const seatList = (me) => seats.filter(Boolean).map((s) => ({
    seat: s.seat, name: s.name, avatar: s.avatar, stack: s.stack, hero: s.seat === me,
    status: s.gone ? 'leave' : s.waiting ? 'join' : '',
  }));
  // 每个人只拿到自己能看的局面：公开部分 + 自己的底牌
  const personal = (st, seat) => {
    const p = publicEngineState(st);
    const me = p.players.find((x) => x.seat === seat);
    const real = st.players.find((x) => x.seat === seat);
    if (me && real) me.hole = real.hole.slice();
    return p;
  };
  const toGuests = (fn) => { for (const s of humans()) { const m = fn(s); if (m) send(s.sock, m); } };
  let lastSeats = '';
  const pushSeats = () => {
    const key = JSON.stringify(seatList(0));
    if (key === lastSeats) return;
    lastSeats = key;
    view.setSeats(seatList(0));
    toGuests((s) => ({ t: 'seats', list: seatList(s.seat) }));
  };

  // ---- 局域网 ----
  let inviteOpen = false;
  async function invite() {
    if (!lan) {
      try {
        lan = await aether.lan.start({ qr: true });
        await aether.lan.close(); // 页面刷新过：旧连接上的客人重新加入
      } catch (e) {
        if (e.message !== '用户没有同意') view.sheet('ask', '没能开放', el('p', 'lan-note', e.message));
        return;
      }
    } else {
      lan = await aether.lan.status({ qr: true }).catch(() => lan);
    }
    const urls = (lan.urls || []).slice().sort((a, b) => (b.label === 'Wi-Fi') - (a.label === 'Wi-Fi'));
    const url = urls[0];
    const body = el('div', 'lan-invite');
    if (url) {
      body.append(el('div', 'lan-qr', `<img src="${url.qr}" alt="">`));
      body.append(Object.assign(el('div', 'lan-addr'), { textContent: url.url.replace(/^http:\/\//, '').replace(/\/$/, '') }));
      const pin = el('div', 'lan-pin');
      for (const d of lan.pin) pin.append(Object.assign(el('span'), { textContent: d }));
      body.append(pin);
      body.append(el('p', 'lan-note', '同一个 Wi-Fi 下，手机相机扫码直接入座；<br>电脑浏览器输入地址和配对码。有朋友入座后，机器人这手打完就离开。'));
    } else {
      body.append(el('p', 'lan-note', '手机没有连上 Wi-Fi 或个人热点，朋友连不过来。'));
    }
    const who = el('div', 'lan-who');
    for (const s of seats.filter(Boolean)) who.append(Object.assign(el('span'), { textContent: s.kind === 'host' ? `${s.name}（你）` : s.kind === 'bot' ? `${s.name}（机器人）` : s.name }));
    body.append(who);
    view.sheet('invite', '邀请朋友入座', body, () => { inviteOpen = false; });
    inviteOpen = true;
  }

  function onJoin(sock, msg) {
    if (bySock.has(sock)) return;
    const free = JOIN_ORDER.find((i) => !seats[i] || (seats[i].kind === 'bot' && !hand));
    const seatNo = free ?? JOIN_ORDER.find((i) => !seats[i]);
    const nm = String(msg.name || '').trim().slice(0, 12) || '玩家';
    if (seatNo == null) { send(sock, { t: 'full' }); return; }
    if (seats[seatNo]?.kind === 'bot') { used.delete(seats[seatNo].avatarNo); seats[seatNo] = null; }
    const n = pickAvatar();
    sit(seatNo, { name: nm, avatar: avatar(n), avatarNo: n, kind: 'guest', sock, waiting: !!hand });
    bySock.set(sock, seatNo);
    send(sock, { t: 'welcome', seat: seatNo });
    pushSeats();
    if (hand) send(sock, { t: 'snap', no: hand.no, st: personal(hand.st, seatNo) });
    if (inviteOpen) invite();
  }

  function onLeave(sock) {
    const seatNo = bySock.get(sock);
    if (seatNo == null) return;
    bySock.delete(sock);
    const s = seats[seatNo];
    if (!s) return;
    s.gone = true;
    if (pending?.seat === seatNo) pending.resolve(null);
    if (!hand || !hand.st.players.some((p) => p.seat === seatNo)) { used.delete(s.avatarNo); seats[seatNo] = null; }
    pushSeats();
    if (inviteOpen) invite();
  }

  function onAct(sock, msg) {
    const seatNo = bySock.get(sock);
    if (!pending || pending.seat !== seatNo || pending.no !== msg.no) return;
    pending.resolve({ seat: seatNo, type: String(msg.type), to: Number(msg.to) || undefined });
  }

  addEventListener('aetherlan', (e) => {
    const d = e.detail || {};
    if (d.type === 'ws.message') {
      let m;
      try { m = JSON.parse(d.data); } catch { return; }
      if (m.t === 'join') onJoin(d.id, m);
      else if (m.t === 'act') onAct(d.id, m);
    } else if (d.type === 'ws.close') onLeave(d.id);
  });

  // 等客人出手：超时自动过牌 / 弃牌
  function remoteTurn(seat, no, st, L) {
    const s = seats[seat];
    if (!s || s.gone) return Promise.resolve(null);
    return new Promise((resolve) => {
      const done = (a) => { clearTimeout(pending?.timer); pending = null; resolve(a); };
      pending = { seat, no, resolve: done, timer: setTimeout(() => done(null), ACTION_MS + 3000) };
      send(s.sock, { t: 'turn', no, L, ms: ACTION_MS });
    });
  }

  const acting = (seat, ms) => {
    view.setActing(seat, ms);
    toGuests((s) => (s.seat === seat ? null : { t: 'acting', seat, ms }));
  };

  // ---- 牌局 ----
  async function loop() {
    let button = 0;
    let bank = 30000;
    for (let no = 1; ; ) {
      // 两手之间：离开的人起身；在打的真人不到 2 个就让机器人陪打，够了机器人就离开；输光的补满
      for (const s of seats) if (s?.gone) { used.delete(s.avatarNo); seats[s.seat] = null; }
      const active = (view.sitOut ? 0 : 1) + humans().length;
      const bot = seats.find((s) => s?.kind === 'bot');
      if (active >= 2 && bot) { used.delete(bot.avatarNo); seats[bot.seat] = null; }
      if (active < 2 && !bot) addBot();
      for (const s of seats) if (s) { s.waiting = false; if (s.stack < BB) s.stack = START; }
      pushSeats();

      const playing = seats.filter((s) => s && !(s.kind === 'host' && view.sitOut));
      if (playing.length < 2) { await sleep(800); continue; }
      const after = (from) => {
        for (let i = 1; i <= SEATS; i++) { const s = seats[(from + i) % SEATS]; if (playing.includes(s)) return s.seat; }
        return from;
      };
      button = after(button);
      const sbSeat = playing.length === 2 ? button : after(button);
      const bbSeat = after(sbSeat);
      let st = createHand({
        handId: no, sb: SB, bb: BB, button, sbSeat, bbSeat, maxSeats: SEATS, deck: shuffled(),
        seats: playing.map((s) => ({ seat: s.seat, stack: s.stack })),
      });
      hand = { no, st };
      toGuests((s) => ({ t: 'hand', no, st: personal(st, s.seat) }));
      await view.startHand(st, no);
      await view.play(st);

      for (let L; (L = legal(st)); ) {
        const s = seats[L.seat];
        let a = null;
        if (s?.kind === 'host') {
          toGuests(() => ({ t: 'acting', seat: L.seat, ms: 15000 }));
          const time = { base: 15000, bank };
          a = await view.promptHero(st, L, time);
          if (time.usedBank) bank = 0;
          if (a?.timeout) view.sitOut = true;
        } else if (s?.kind === 'guest') {
          acting(L.seat, ACTION_MS);
          a = await remoteTurn(L.seat, no, st, L);
          view.clearActing();
        } else {
          acting(L.seat, 15000);
          await sleep(600 + rand() * 1400);
          view.clearActing();
          a = decide(st, L, rand);
        }
        try {
          if (!a) throw new Error('timeout');
          st = act(st, { seat: L.seat, type: a.type, to: a.to });
        } catch {
          st = act(st, { seat: L.seat, type: L.canCheck ? 'check' : 'fold' });
        }
        hand.st = st;
        toGuests((g) => ({ t: 'st', no, st: personal(st, g.seat) }));
        await view.play(st);
      }

      for (const p of st.players) if (seats[p.seat]) seats[p.seat].stack = p.stack;
      if (no % 10 === 0) bank = Math.min(30000, bank + 5000);
      toGuests((g) => ({ t: 'end', no, st: personal(st, g.seat) }));
      await view.endHand(st);
      hand = null;
      no++;
      await sleep(900);
    }
  }

  pushSeats();
  loop().catch((e) => { if (e !== HALT) console.error(e); });
}

// ======================= 客人 =======================

function guest() {
  let view = new TableView(root, { ...cfgBase, heroSeat: null, menu: () => [] });
  let ws = null;
  let me = null;
  let queue = Promise.resolve();
  // 局面按顺序播放（动画是异步的）
  const run = (fn) => { queue = queue.then(fn).catch((e) => { if (e !== HALT) console.error(e); }); };
  const send = (m) => ws?.readyState === 1 && ws.send(JSON.stringify(m));

  function askName() {
    const body = el('div', 'lan-join');
    const input = el('input');
    input.placeholder = '你的名字';
    input.maxLength = 12;
    input.value = localStorage.getItem('holdem.name') || '';
    const go = el('button', 'hd-b hd-raise hd-ok', '<b>入座</b>');
    const join = () => {
      const name = input.value.trim() || '玩家';
      localStorage.setItem('holdem.name', name);
      view.closeSheet();
      connect(name);
    };
    go.addEventListener('click', join);
    input.addEventListener('keydown', (e) => { if (e.key === 'Enter') join(); });
    body.append(el('p', 'lan-note', '你正在加入朋友手机上开的德州牌桌。'), input, go);
    view.sheet('join', '德州扑克', body);
  }

  function connect(name) {
    view.setLink('');
    ws = new WebSocket(`ws://${location.host}/__aether/ws`);
    ws.onopen = () => send({ t: 'join', name });
    ws.onmessage = (e) => {
      const m = JSON.parse(e.data);
      switch (m.t) {
        case 'welcome':
          me = m.seat;
          view.halt();
          queue = Promise.resolve();
          view.setHero(me);
          break;
        case 'full':
          view.sheet('ask', '牌桌满了', el('p', 'lan-note', '6 个座位都有人了，等有人离开再试。'));
          break;
        case 'seats':
          view.setSeats(m.list);
          break;
        case 'snap':
          run(() => view.snap(m.st, m.no));
          break;
        case 'hand':
          run(async () => { await view.startHand(m.st, m.no); await view.play(m.st); });
          break;
        case 'st':
          run(() => view.play(m.st));
          break;
        case 'acting':
          run(() => view.setActing(m.seat, m.ms));
          break;
        case 'turn':
          run(async () => {
            const a = await view.promptHero(view.st, m.L, { base: m.ms - 500, bank: 0 });
            if (a) send({ t: 'act', no: m.no, type: a.type, to: a.to });
          });
          break;
        case 'end':
          run(async () => { await view.play(m.st); await view.endHand(m.st); });
          break;
      }
    };
    ws.onclose = async () => {
      // 配对失效（手机重开了 Aether）：刷新回到配对页
      const r = await fetch('/__aether/files/').catch(() => null);
      if (r?.status === 401) return location.reload();
      view.setLink('down');
      setTimeout(() => connect(name), 1500);
    };
  }

  askName();
}

if (isHost) host(); else guest();
