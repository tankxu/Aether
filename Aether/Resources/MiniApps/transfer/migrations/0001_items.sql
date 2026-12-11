-- 一条记录：一段文字或一个文件（文件本身在 /__aether/files/<file>）
CREATE TABLE items (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  kind TEXT NOT NULL,          -- text / file
  text TEXT,
  name TEXT,                   -- 文件原名
  file TEXT,                   -- /__aether/files/ 里的名字
  size INTEGER,
  type TEXT,
  device TEXT NOT NULL,        -- phone，或者 “Mac · 192.168.1.8”
  created INTEGER NOT NULL
);
