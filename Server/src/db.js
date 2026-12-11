// 账号数据：Node 自带的 SQLite，文件在 <data>/aether.db
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';

const MIGRATIONS = [
  `CREATE TABLE users (
     id TEXT PRIMARY KEY,
     email TEXT NOT NULL UNIQUE COLLATE NOCASE,
     name TEXT,
     avatar TEXT,
     created_at INTEGER NOT NULL,
     last_login_at INTEGER
   );
   -- 第三方登录（目前只有 google），subject 是对方的用户 id
   CREATE TABLE identities (
     provider TEXT NOT NULL,
     subject TEXT NOT NULL,
     user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
     email TEXT,
     created_at INTEGER NOT NULL,
     PRIMARY KEY (provider, subject)
   );
   -- 邮箱验证码：每个邮箱同时只有一个有效的，只存哈希
   CREATE TABLE email_codes (
     email TEXT PRIMARY KEY COLLATE NOCASE,
     code_hash TEXT NOT NULL,
     expires_at INTEGER NOT NULL,
     attempts INTEGER NOT NULL DEFAULT 0,
     sent_at INTEGER NOT NULL
   );
   -- 登录会话：只存令牌的哈希
   CREATE TABLE sessions (
     token_hash TEXT PRIMARY KEY,
     user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
     created_at INTEGER NOT NULL,
     last_seen_at INTEGER NOT NULL,
     expires_at INTEGER NOT NULL,
     method TEXT NOT NULL,
     user_agent TEXT,
     ip TEXT
   );
   CREATE INDEX sessions_user ON sessions(user_id);
   CREATE TABLE passkeys (
     id TEXT PRIMARY KEY,                -- credential id（base64url）
     user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
     public_key TEXT NOT NULL,           -- JWK
     algorithm INTEGER NOT NULL,         -- COSE 算法
     counter INTEGER NOT NULL DEFAULT 0,
     transports TEXT,
     backed_up INTEGER NOT NULL DEFAULT 0,
     name TEXT,
     created_at INTEGER NOT NULL,
     last_used_at INTEGER
   );
   CREATE INDEX passkeys_user ON passkeys(user_id);
   -- 应用归属（应用文件本身还在 apps/ 目录里）
   CREATE TABLE app_owners (
     app_id TEXT PRIMARY KEY,
     user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
     created_at INTEGER NOT NULL
   );
   CREATE INDEX app_owners_user ON app_owners(user_id);
   -- 发验证码的频率限制
   CREATE TABLE rate_limits (
     key TEXT NOT NULL,
     at INTEGER NOT NULL
   );
   CREATE INDEX rate_limits_key ON rate_limits(key, at);`,
];

export function openDatabase(dataDir) {
  const db = new DatabaseSync(path.join(dataDir, 'aether.db'));
  db.exec('PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 3000;');
  const version = db.prepare('PRAGMA user_version').get().user_version;
  for (let v = version; v < MIGRATIONS.length; v++) {
    db.exec('BEGIN');
    try {
      db.exec(MIGRATIONS[v]);
      db.exec(`PRAGMA user_version = ${v + 1}`);
      db.exec('COMMIT');
    } catch (e) {
      db.exec('ROLLBACK');
      throw e;
    }
  }
  return db;
}
