-- design.md §6.7 / requirements §8.4：L2 文件同步复用下载队列（队列、续传、进度、
-- 下载页的 UI 都是现成的），所以 downloads 表要能表达「这一条是从 NAS 拉的文件」：
--   kind    'source'（缺省：在线曲源的下载）| 'l2'（从同步服务器拉的本地文件）
--   headers JSON 对象，随每次 HTTP 请求带的额外头（L2 要 Authorization: Bearer）
-- l2 的行落盘后不写标签 / 不嵌封面 / 不写许可 sidecar（文件本来就是我们自己的），
-- 入库时 source_id / remote_id 原样记（'yinxia-l2' + 服务器上的曲目 id），下载页
-- 和 removeAlbum 都按这个分组。
ALTER TABLE downloads ADD COLUMN kind TEXT NOT NULL DEFAULT 'source';
ALTER TABLE downloads ADD COLUMN headers TEXT;
