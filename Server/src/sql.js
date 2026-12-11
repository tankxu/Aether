// 把迁移文件拆成一条条语句（D1 的 batch 一次只吃一条）。
// 认识字符串、引号标识符、-- 和 /* */ 注释；CREATE TRIGGER ... BEGIN ... END 整体算一条
export function splitSQL(text) {
  const statements = [];
  let current = '';
  let depth = 0; // BEGIN ... END 嵌套
  let i = 0;
  const flush = () => {
    const s = current.trim();
    if (s) statements.push(s);
    current = '';
  };
  while (i < text.length) {
    const c = text[i];
    if (c === "'" || c === '"' || c === '`' || c === '[') {
      const close = c === '[' ? ']' : c;
      let j = i + 1;
      while (j < text.length) {
        if (text[j] === close) {
          if (text[j + 1] === close && close !== ']') { j += 2; continue; }
          break;
        }
        j++;
      }
      current += text.slice(i, j + 1);
      i = j + 1;
    } else if (c === '-' && text[i + 1] === '-') {
      while (i < text.length && text[i] !== '\n') i++;
    } else if (c === '/' && text[i + 1] === '*') {
      const end = text.indexOf('*/', i + 2);
      i = end < 0 ? text.length : end + 2;
    } else if (/[A-Za-z_]/.test(c)) {
      let j = i;
      while (j < text.length && /\w/.test(text[j])) j++;
      const word = text.slice(i, j).toUpperCase();
      if (word === 'BEGIN' && /\bTRIGGER\b/i.test(current)) depth++;
      else if (word === 'END' && depth > 0) depth--;
      current += text.slice(i, j);
      i = j;
    } else if (c === ';' && depth === 0) {
      flush();
      i++;
    } else {
      current += c;
      i++;
    }
  }
  flush();
  return statements;
}
