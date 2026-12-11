// 读应用的 wrangler.jsonc / wrangler.json，和手机端 WranglerConfig.swift 一样只取我们支持的字段
import fs from 'node:fs';
import path from 'node:path';

/** 去掉 JSONC 的注释和结尾逗号（字符串里的不动） */
export function stripJSONC(text) {
  let out = '';
  let inString = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (inString) {
      out += c;
      if (c === '\\') out += text[++i] ?? '';
      else if (c === '"') inString = false;
    } else if (c === '"') {
      inString = true;
      out += c;
    } else if (c === '/' && text[i + 1] === '/') {
      while (i < text.length && text[i] !== '\n') i++;
      out += '\n';
    } else if (c === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < text.length && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i++;
    } else {
      out += c;
    }
  }
  return out.replace(/,(\s*[}\]])/g, '$1');
}

/** 没有 wrangler 配置时返回 null（普通小应用：根目录就是静态文件） */
export function loadWrangler(dir) {
  for (const file of ['wrangler.jsonc', 'wrangler.json']) {
    const p = path.join(dir, file);
    if (!fs.existsSync(p)) continue;
    let raw;
    try {
      raw = JSON.parse(stripJSONC(fs.readFileSync(p, 'utf8')));
    } catch (e) {
      throw new Error(`${file} 解析失败：${e.message}`);
    }
    const assets = raw.assets ?? {};
    return {
      file,
      name: raw.name,
      main: raw.main,
      compatibilityDate: raw.compatibility_date ?? '2025-01-01',
      compatibilityFlags: raw.compatibility_flags ?? [],
      assetsDirectory: assets.directory,
      assetsBinding: assets.binding,
      notFoundHandling: assets.not_found_handling,
      runWorkerFirst: assets.run_worker_first === true,
      d1: (raw.d1_databases ?? []).map((d) => ({
        binding: d.binding,
        databaseName: d.database_name ?? d.binding,
        migrationsDir: d.migrations_dir ?? 'migrations',
      })),
      kv: (raw.kv_namespaces ?? []).map((k) => k.binding),
      vars: raw.vars ?? {},
    };
  }
  return null;
}
