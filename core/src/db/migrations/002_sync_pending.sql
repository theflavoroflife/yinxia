-- design.md §6.7：同步挂起队列（L1 同步，sync/apply.h）。
--
-- 接收方拿到一条收藏 / 歌单项变更，但本机库里还没有那首歌（另一台设备先收藏了
-- 刚下载的曲目、这边的扫描还没跑完，或那首歌根本不在本机），变更既不能丢，
-- 也不能让排在它后面的变更卡住——先记到这里，每次同步后、每次扫描完成后重试
-- 三级匹配（db/track_identity.h）。
--
-- 一行 = 一个实体的**最新**一条未解析变更（新来的按 LWW 合并进 payload），
-- 所以主键是 (entity, entity_id)，它是队列不是流水。payload 是完整的 Change
-- JSON（sync/change.h）。

CREATE TABLE sync_pending (
  entity     TEXT NOT NULL,
  entity_id  TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  device_id  TEXT NOT NULL,
  payload    TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (entity, entity_id)
);
