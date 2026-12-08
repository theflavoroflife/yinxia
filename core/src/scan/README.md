按 docs/design.md §14.3 实现：scanner.h/.cpp（编排 §6.1 四段流水线）、walker.h/.cpp（递归枚举，桌面路径用）、diff.h/.cpp（新增/变更/删除三个列表）、parse_pool.h/.cpp（线程池分发 meta::parseFile）。

parse_pool 顺手把 §6.2 的封面也取了（`cover::extractEmbedded` / `cover::findSidecar`
+ `cover::CoverCache::put`），因为 `tracks.cover_id` 和曲目本身是同一次 upsert。
缓存从 `CoreContext::covers()` 来，可能是 nullptr。细节见 §14.5。

`CoverCache::put` 会被几个 worker 同时调用：同一张封面只让先到的那个线程解码落盘，
其余的等它写完直接拿结果；parse_pool 派活时按所在目录交错（`processingOrder`），
同时开工的几个文件才多半来自不同目录。原因和实测数字见 §14.5 落地注
「同一张封面只让一个 worker 写」。

Android 侧另见 §18.3：不走 walker，而是消费 Dart/Kotlin 传入的 scanManifest 清单，最终汇入同一条 diff.cpp 逻辑。
