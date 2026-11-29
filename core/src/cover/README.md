按 docs/design.md §14.5 实现，两个文件都已落地：

- `cover_extractor.h/.cpp`：内嵌图（TagLib 2.x 的 `complexProperties("PICTURE")`，不分容器格式）
  + 同目录 `cover.*` / `folder.*` / `album.*`。格式一律按魔数判，不信标签里声明的 mimeType。
- `cover_cache.h/.cpp`：sha1 去重 + `covers/{orig,160,320}/<前2位>/<sha1>` 分级缓存
  + 缩略图（stb_image / stb_image_resize2 / stb_image_write）。

§6.2 的封面优先级有四级，这里只管前两级；后两级（同专辑其他曲目 → 占位图）
要查库，属于 scan/ 和 handler 的职责。

接进扫描链路的方式（见 design.md §14.5 末尾）：缓存实例挂在 `CoreContext::covers()`
上（`<dataDir>/covers`，没有 dataDir 时是 **nullptr**，调用方必须判空），
提取动作在 `scan::ParsePool::parseOne` 里和标签解析同一批做完，结果填进
`BuildResult.input.coverId` 随同一次 upsert 落库。同目录的 sidecar 封面在
ParsePool 里按目录 memo 一次，内嵌图不能这么缓存（同目录可以每首歌各带各的）。
读出口是 `cover.get`（`handlers_library.cpp`）。

喂给 stb 的是不可信输入，三道防线（魔数预判 / 字节数上限 / 解码前先问尺寸）
写在 `cover_extractor.h` 和 `cover_cache.h` 的常量旁边，理由见 design.md §14.5。

Android 侧另见 §18.3：同样需要经 IFileAccessor 读取字节流。
