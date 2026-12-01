-- design.md §6.7：给同步落地（2026-12-01）之前写的 change_log 行补快照。
--
-- 那之前收藏 / 歌单 / 歌单项的 change_log 行只记了「谁、何时、改了哪个 id」，
-- 没存整行快照（payload 为 NULL），同步的接收方拿到也合不进去：upsert 不知道
-- 名字和位置，收藏的 delete 找不到本机对应的那首歌。按**当前还在的行**补一份，
-- 形状和 repo_favorites / repo_playlists 现在写的一致：
--   · playlists / playlist_items：整行业务列；
--   · favorites：trackId / trackRef / addedAt + track hint（接收方靠 hint 三级匹配）；
--   · 行已经不在的（随 root 级联删掉的收藏）补不了，留着 NULL——接收方对这种
--     行报 failed，不卡住别的变更。
-- 纯 SQL 一次性跑完（SQLite 3.38+ 自带 json_object），比在 C++ 里逐行搬省事。
-- 曲目已被物理删掉（track_id 被外键置空）的条目，track 落 NULL，和 C++ 的
-- itemSnapshot 不写 track 键等价（接收方都当作没有 hint）。

UPDATE change_log
SET payload = (SELECT json_object('id', p.id, 'name', p.name, 'sortKey', p.sort_key,
                                  'createdAt', p.created_at)
               FROM playlists p WHERE p.id = change_log.entity_id)
WHERE entity = 'playlists' AND payload IS NULL
  AND EXISTS (SELECT 1 FROM playlists p WHERE p.id = change_log.entity_id);

UPDATE change_log
SET payload = (SELECT json_object('id', i.id, 'playlistId', i.playlist_id, 'trackId', i.track_id,
                                  'trackRef', i.track_ref, 'sortKey', i.sort_key, 'addedAt', i.added_at,
                                  'track', CASE WHEN t.id IS NULL THEN NULL ELSE json_object(
                                      'contentId', t.content_id, 'sourceId', t.source_id,
                                      'remoteId', t.remote_id, 'title', t.title, 'artist', t.artist,
                                      'album', t.album, 'albumArtist', t.album_artist,
                                      'durationMs', t.duration_ms) END)
               FROM playlist_items i LEFT JOIN tracks t ON t.id = i.track_id
               WHERE i.id = change_log.entity_id)
WHERE entity = 'playlist_items' AND payload IS NULL
  AND EXISTS (SELECT 1 FROM playlist_items i WHERE i.id = change_log.entity_id);

UPDATE change_log
SET payload = (SELECT json_object('trackId', f.track_id, 'trackRef', f.track_ref, 'addedAt', f.added_at,
                                  'track', CASE WHEN t.id IS NULL THEN NULL ELSE json_object(
                                      'contentId', t.content_id, 'sourceId', t.source_id,
                                      'remoteId', t.remote_id, 'title', t.title, 'artist', t.artist,
                                      'album', t.album, 'albumArtist', t.album_artist,
                                      'durationMs', t.duration_ms) END)
               FROM favorites f LEFT JOIN tracks t ON t.id = f.track_id
               WHERE f.track_id = change_log.entity_id)
WHERE entity = 'favorites' AND payload IS NULL
  AND EXISTS (SELECT 1 FROM favorites f WHERE f.track_id = change_log.entity_id);
