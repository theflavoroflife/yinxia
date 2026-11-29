# yinxia-convert：命令行契约见 docs/transcode.md §2。
# 实现分层都在 core/src/transcode/（design.md §14.7）：options 解析、plan 规划、
# encode 命令行拼装、process 进程启动、probe 探测、job_runner 编排、
# ndjson_writer 事件输出。这里只有进程入口与退出码映射。
add_executable(yinxia-convert main.cpp)
target_link_libraries(yinxia-convert PRIVATE yinxia_core_static)

# ffmpeg 不链接，作为外部进程调用（见 design.md §6.6、transcode.md §4）；
# 这里只需要能找到系统或随包分发的 ffmpeg 可执行文件，不需要 find_package(FFmpeg)。
