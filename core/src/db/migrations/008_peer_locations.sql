-- design.md §19.14「<设备> 只出现在 <位置>」：对端台账记下「本机在哪些同步位置上
-- 见过这台设备」——账号 id 的 JSON 数组，由 Dart 引擎每轮维护（这一轮读得到的位置上
-- 没有它就删掉，读不到的位置上原先记着的留着）。空数组 = 不知道。
-- 某台设备的目录只在某个本机现在读不到的位置上时，设置页据此提示收不到它的更新。
ALTER TABLE sync_peers ADD COLUMN locations TEXT NOT NULL DEFAULT '[]';
