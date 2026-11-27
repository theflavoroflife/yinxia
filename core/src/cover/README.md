按 docs/design.md §14.5 实现：cover_extractor.h/.cpp（内嵌图/同目录图片）、cover_cache.h/.cpp（sha1 去重 + 分级缓存 + 缩略图，用 stb_image/stb_image_resize2 单头文件库）。

Android 侧另见 §18.3：同样需要经 IFileAccessor 读取字节流。
