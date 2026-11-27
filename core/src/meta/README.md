按 docs/design.md §14.4 实现：tag_reader.h/.cpp（包一层 TagLib）、encoding_fix.h/.cpp（GBK/GB18030 回转 + mojibake 检测）、title_fallback.h/.cpp、track_builder.h/.cpp。

Android 侧另见 §18.3：tag_reader 需要基于 util/file_accessor.h 的 IFileAccessor 读取，而不是直接按路径 fopen。
