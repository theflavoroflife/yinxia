-- design.md §21.2：跨设备播放接力。每个设备一行，记它「此刻在播什么」。
-- 本机那一行每次播放进度落库时都写（nowplaying.set），每轮同步随本机的 device.yxs
-- （设备卡片）带出去；别的设备的行从它们的设备卡片读进来（nowplaying.merge）。
--
-- 不进 change_log、不进分段 / 快照：接力状态是「此刻」的，只在卡片里原地更新。
-- 已经发出去的 v0.3.0 读到不认识的实体会把整份分段判成应用失败、一直卡在那个
-- 作者上（它的 ingest 要求整份成功），所以这条不能走变更流。
--
--   captured_at  这一行在作者那边写入的时刻（逻辑时钟，sync/clock.h）。接收方拿它
--                判断新不新鲜、把播放位置往前推算；比已有行旧的卡片不采纳。
--   queue        从当前曲起的队列（曲目 hint 的 JSON 数组，最多 20 个）。
--   rate_permille 播放倍速的千倍。全库没有浮点列，这里也不开先例。
CREATE TABLE now_playing (
  device_id     TEXT PRIMARY KEY,
  name          TEXT NOT NULL DEFAULT '',
  track_ref     TEXT NOT NULL DEFAULT '',
  track_hint    TEXT NOT NULL,
  position_ms   INTEGER NOT NULL DEFAULT 0,
  playing       INTEGER NOT NULL DEFAULT 0,
  rate_permille INTEGER NOT NULL DEFAULT 1000,
  duration_ms   INTEGER NOT NULL DEFAULT 0,
  captured_at   INTEGER NOT NULL DEFAULT 0,
  queue         TEXT NOT NULL DEFAULT '[]'
);
