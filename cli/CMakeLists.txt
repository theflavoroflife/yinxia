add_executable(yinxia-convert
  main.cpp
  arg_parser.cpp
  ndjson_output.cpp
)
target_link_libraries(yinxia-convert PRIVATE yinxia_core_static)

# ffmpeg 不链接，作为外部进程调用（见 design.md §6.6、transcode.md §4）；
# 这里只需要能找到系统或随包分发的 ffmpeg 可执行文件，不需要 find_package(FFmpeg)。
