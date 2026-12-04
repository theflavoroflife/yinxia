-- design.md §19.10.7：远程根的定义（kind / path / locator / 显示名 / 优先级 / 账号提示）
-- 进 change_log 同步给别的设备。
--
-- roots 和别的同步实体一样要带 rev（本机单调递增），接收方合并远端变更时用
-- max(本地, 远端) + 1。本地根永远不发布，这一列对它恒为 0。
ALTER TABLE roots ADD COLUMN rev INTEGER NOT NULL DEFAULT 0;

-- roots 行是物理删除的（path 带 UNIQUE，留着删掉的行会让同一个文件夹没法再挂），
-- 所以「这个根已经删了」要另外记一笔，挡住别的设备更早的改名把它复活——和
-- playlists / favorites 的 deleted_at 墓碑同一个作用。根很少，这张表不清理。
CREATE TABLE sync_root_tombstones (
  root_id     TEXT PRIMARY KEY,
  updated_at  INTEGER NOT NULL,
  device_id   TEXT NOT NULL,
  rev         INTEGER NOT NULL
);
