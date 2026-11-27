# yinxia-convert：命令行契约见 docs/transcode.md §2。
# 实现分层：参数解析/任务编排/NDJSON 输出都在 core/src/transcode/（design.md §14.7），
# 这里只有进程入口，后续按 §14.7 补 arg_parser.cpp / ndjson_output.cpp 时再加进来。
add_executable(yinxia-convert main.cpp)
target_link_libraries(yinxia-convert PRIVATE yinxia_core_static)

# ffmpeg 不链接，作为外部进程调用（见 design.md §6.6、transcode.md §4）；
# 这里只需要能找到系统或随包分发的 ffmpeg 可执行文件，不需要 find_package(FFmpeg)。
