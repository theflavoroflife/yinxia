-- design.md §19.3：多源音乐库。accounts 只在本机（凭证不在这里，在系统安全存储）。
CREATE TABLE accounts (
  id           TEXT PRIMARY KEY,               -- UUIDv7
  kind         TEXT NOT NULL,                  -- webdav | gdrive | baidu
  display_name TEXT NOT NULL,
  identity     TEXT NOT NULL,                  -- webdav: 规范化 base URL + '|' + 用户名；gdrive: 邮箱；baidu: uk
  config       TEXT NOT NULL DEFAULT '{}',     -- JSON，非机密：baseUrl / certFingerprint / useProxy / syncHome ...
  use_for_sync INTEGER NOT NULL DEFAULT 1,
  created_at   INTEGER NOT NULL,
  UNIQUE (kind, identity)
);

ALTER TABLE roots ADD COLUMN kind         TEXT NOT NULL DEFAULT 'local';  -- local | webdav | gdrive | baidu
ALTER TABLE roots ADD COLUMN account_id   TEXT REFERENCES accounts(id) ON DELETE SET NULL;
ALTER TABLE roots ADD COLUMN display_name TEXT;
ALTER TABLE roots ADD COLUMN locator      TEXT;          -- 根文件夹在存储里的定位：webdav 路径 / Drive folderId / 百度绝对路径
ALTER TABLE roots ADD COLUMN priority     INTEGER NOT NULL DEFAULT 100;
ALTER TABLE roots ADD COLUMN sync_enabled INTEGER NOT NULL DEFAULT 0;   -- 根「定义」是否同步给其他设备；local 恒 0
ALTER TABLE roots ADD COLUMN state        TEXT NOT NULL DEFAULT 'ready';-- ready | needs_auth | removed_elsewhere
ALTER TABLE roots ADD COLUMN updated_at   INTEGER NOT NULL DEFAULT 0;   -- 根定义的 LWW
ALTER TABLE roots ADD COLUMN device_id    TEXT NOT NULL DEFAULT '';
ALTER TABLE roots ADD COLUMN last_scan_at INTEGER NOT NULL DEFAULT 0;
UPDATE roots SET priority = 10 WHERE kind = 'local';

ALTER TABLE tracks ADD COLUMN locator   TEXT;   -- 存储里的文件定位：Drive fileId / 百度 fs_id；webdav、local 为 NULL（用 path）
ALTER TABLE tracks ADD COLUMN group_key TEXT;   -- §19.9 曲目组；C++ 写，打开库时回填 NULL 的行
CREATE INDEX ix_tracks_group ON tracks(group_key) WHERE deleted_at IS NULL;

CREATE TABLE track_cache (                       -- §19.8.3 离线缓存
  track_id     TEXT PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  file         TEXT NOT NULL,                    -- 相对 <dataDir>/cache/audio/
  size         INTEGER NOT NULL,
  src_mtime    INTEGER NOT NULL,                 -- 缓存时远端的 mtime；≠ tracks.mtime 即作废
  cached_at    INTEGER NOT NULL,
  last_used_at INTEGER NOT NULL,
  pinned       INTEGER NOT NULL DEFAULT 0
);
