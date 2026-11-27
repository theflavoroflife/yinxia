按 docs/design.md §14.7 实现：encode_flac/encode_mp3/encode_aac（经 process_launcher 调 ffmpeg 子进程，不直接链接 libavcodec）、job_runner.h/.cpp（§6.6 任务编排）、ndjson_writer.h/.cpp（按 docs/transcode.md §3 的字段约定）。

cli/（yinxia-convert）与核心共用这里的实现，cli/ 只负责参数解析与入口。
