// Amounts are integers of the smallest USD unit everywhere; these turn them into text and back. Pure.

// Display: at most two decimals, cut (never rounded up), grouped: 1234560000 -> "1,234.56", 10000 -> "0.01".
// Chips have no decimals (decimals 0): 12500 -> "12,500".
export function fmtUnits(a, decimals) {
  if (decimals <= 0) return Math.floor(Math.abs(a)).toLocaleString('en');
  const d = Math.min(2, decimals);
  const cent = 10 ** (decimals - d);
  const c = Math.floor(Math.abs(a) / cent);
  const f = c % 10 ** d;
  return Math.floor(c / 10 ** d).toLocaleString('en') + (f ? '.' + String(f).padStart(d, '0').replace(/0$/, '') : '');
}

// "1,234.5" (grouping commas allowed, as the store formats balances) -> units, or null when it is not an amount
// or does not fit a safe integer. Digits past `decimals` are cut.
export function parseUnits(text, decimals) {
  const m = /^(\d+)(?:\.(\d*))?$/.exec(String(text).replace(/,/g, '').trim());
  if (!m) return null;
  const n = BigInt(m[1]) * 10n ** BigInt(decimals) + BigInt((m[2] || '').slice(0, decimals).padEnd(decimals, '0') || '0');
  return n <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(n) : null;
}

// Units -> the plain decimal string sdk.call's `approve` takes: 12500000 -> "12.5".
export function plainUnits(a, decimals) {
  const s = String(a).padStart(decimals + 1, '0');
  const frac = s.slice(-decimals).replace(/0+$/, '');
  return s.slice(0, -decimals) + (frac ? '.' + frac : '');
}

// A chain integer (decimal string, bigint or number, as sdk.read returns them) as a safe Number, else null.
export function safeInt(v) {
  let n;
  try { n = BigInt(v); } catch { return null; }
  return n >= 0n && n <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(n) : null;
}
