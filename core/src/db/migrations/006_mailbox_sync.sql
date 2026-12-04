-- design.md §19.11：仅本机歌单（决策 D12）。local_only = 1 的歌单不写 change_log，
-- 不进任何分段 / 快照；已经在同步中的歌单改成仅本机时写一条 op = 'detach' 的变更
-- （sync/change.h），别的设备收到后把它也标成仅本机，此后对这个歌单的任何入站变更
-- 都判 stale。
ALTER TABLE playlists ADD COLUMN local_only INTEGER NOT NULL DEFAULT 0;

-- design.md §19.10.6 / §19.10.7：投递箱同步里「别的设备」的台账。一行对应同步
-- 目录下一个设备目录，只有本机往里写。
--   last_seq     我读到了它那个目录里的第几条（它写的分段 / 快照的 to），只往前走；
--                解不开的分段不推进。
--   acked_seq    它读到了**我**的流水的第几条，来自它的 cursors.yxs。§19.2 #15 据此
--                判断我的哪些旧分段已经被所有还活跃的设备读过、可以删。
CREATE TABLE sync_peers (
  device_id    TEXT PRIMARY KEY,
  name         TEXT NOT NULL DEFAULT '',
  platform     TEXT NOT NULL DEFAULT '',
  last_seq     INTEGER NOT NULL DEFAULT 0,
  acked_seq    INTEGER NOT NULL DEFAULT 0,
  last_seen_at INTEGER NOT NULL DEFAULT 0,
  hidden       INTEGER NOT NULL DEFAULT 0
);
