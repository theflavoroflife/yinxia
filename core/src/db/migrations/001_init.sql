-- design.md §5.2：初始 schema。PRAGMA journal_mode / foreign_keys / synchronous
-- 不放在这里——那些是每次连接都要设置的连接级参数，由 db/connection.cpp 的
-- Database::open() 统一处理，和"schema 版本"无关，混进迁移脚本反而会在未来
-- 升级 journal_mode 时产生歧义。这个文件只放会改变 user_version 的 DDL。

CREATE TABLE meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
); -- schema_version / device_id / library_uuid / abi_version

CREATE TABLE roots (
  id        TEXT PRIMARY KEY,
  path      TEXT NOT NULL UNIQUE,
  enabled   INTEGER NOT NULL DEFAULT 1,
  added_at  INTEGER NOT NULL
);

CREATE TABLE tracks (
  id            TEXT PRIMARY KEY,              -- UUIDv7
  root_id       TEXT NOT NULL REFERENCES roots(id) ON DELETE CASCADE,
  path          TEXT NOT NULL,                 -- 相对 root，统一 '/'
  content_id    TEXT,                          -- sha256，惰性
  title         TEXT NOT NULL,
  artist        TEXT NOT NULL DEFAULT '',
  album         TEXT NOT NULL DEFAULT '',
  album_artist  TEXT NOT NULL DEFAULT '',
  track_no      INTEGER,
  disc_no       INTEGER,
  year          INTEGER,
  genre         TEXT,
  duration_ms   INTEGER NOT NULL DEFAULT 0,
  bitrate       INTEGER,                       -- kbps
  sample_rate   INTEGER,
  channels      INTEGER,
  format        TEXT,                          -- flac / mp3 / ...
  size          INTEGER NOT NULL,
  mtime         INTEGER NOT NULL,              -- unix 秒
  cover_id      TEXT,                          -- sha1，封面缓存键
  source_id     TEXT,                          -- NULL = 本地导入
  remote_id     TEXT,
  added_at      INTEGER NOT NULL,
  rev           INTEGER NOT NULL DEFAULT 0,
  updated_at    INTEGER NOT NULL,
  device_id     TEXT NOT NULL,
  deleted_at    INTEGER
);
CREATE UNIQUE INDEX ux_tracks_root_path ON tracks(root_id, path);
CREATE INDEX ix_tracks_album  ON tracks(album_artist, album) WHERE deleted_at IS NULL;
CREATE INDEX ix_tracks_artist ON tracks(artist)              WHERE deleted_at IS NULL;
CREATE INDEX ix_tracks_mtime  ON tracks(root_id, mtime);
CREATE INDEX ix_tracks_cover  ON tracks(cover_id)            WHERE cover_id IS NOT NULL;
CREATE INDEX ix_tracks_content ON tracks(content_id)         WHERE content_id IS NOT NULL;

CREATE TABLE playlists (
  id         TEXT PRIMARY KEY,
  name       TEXT NOT NULL,
  sort_key   TEXT NOT NULL,                    -- 歌单列表排序（分数索引）
  created_at INTEGER NOT NULL,
  rev        INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL,
  device_id  TEXT NOT NULL,
  deleted_at INTEGER
);

CREATE TABLE playlist_items (
  id          TEXT PRIMARY KEY,
  playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
  track_id    TEXT REFERENCES tracks(id) ON DELETE SET NULL,
  track_ref   TEXT,                            -- content_id / source:remote_id / 指纹
  sort_key    TEXT NOT NULL,                   -- 分数索引
  added_at    INTEGER NOT NULL,
  rev         INTEGER NOT NULL DEFAULT 0,
  updated_at  INTEGER NOT NULL,
  device_id   TEXT NOT NULL,
  deleted_at  INTEGER
);
CREATE INDEX ix_items_playlist ON playlist_items(playlist_id, sort_key) WHERE deleted_at IS NULL;

CREATE TABLE favorites (
  track_id   TEXT PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  track_ref  TEXT,
  added_at   INTEGER NOT NULL,
  rev        INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL,
  device_id  TEXT NOT NULL,
  deleted_at INTEGER
);

CREATE TABLE play_history (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  track_id   TEXT REFERENCES tracks(id) ON DELETE CASCADE,
  track_ref  TEXT,
  played_at  INTEGER NOT NULL,
  position_ms INTEGER NOT NULL DEFAULT 0,
  device_id  TEXT NOT NULL
);
CREATE INDEX ix_history_played ON play_history(played_at DESC);

CREATE TABLE play_state (          -- 每首的"上次播放位置"
  track_id    TEXT PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  position_ms INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL,
  device_id   TEXT NOT NULL
);

CREATE TABLE sources (
  id        TEXT PRIMARY KEY,                 -- jamendo / archive / musopen
  kind      TEXT NOT NULL,
  enabled   INTEGER NOT NULL DEFAULT 1,
  priority  INTEGER NOT NULL DEFAULT 100,
  config    TEXT                              -- JSON
);

CREATE TABLE downloads (
  id          TEXT PRIMARY KEY,
  source_id   TEXT NOT NULL,
  remote_id   TEXT NOT NULL,
  title       TEXT NOT NULL,
  artist      TEXT NOT NULL DEFAULT '',
  album       TEXT NOT NULL DEFAULT '',
  url         TEXT NOT NULL,
  format      TEXT NOT NULL,
  quality     TEXT,
  bytes_total INTEGER,
  bytes_done  INTEGER NOT NULL DEFAULT 0,
  state       TEXT NOT NULL,                  -- queued|running|paused|done|failed|cancelled
  error_code  TEXT,
  license     TEXT,
  page_url    TEXT,
  cover_url   TEXT,
  file_path   TEXT,
  created_at  INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL,
  UNIQUE (source_id, remote_id)
);

CREATE TABLE change_log (          -- 同步流水（v1 写入，P1 读取）
  seq        INTEGER PRIMARY KEY AUTOINCREMENT,
  entity     TEXT NOT NULL,
  entity_id  TEXT NOT NULL,
  op         TEXT NOT NULL,                   -- upsert | delete
  rev        INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  device_id  TEXT NOT NULL,
  payload    TEXT
);
CREATE INDEX ix_changelog_entity ON change_log(entity, entity_id);
