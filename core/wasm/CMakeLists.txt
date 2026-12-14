# WASM 冒烟程序（design.md §22）。根 CMakeLists 只在 YINXIA_BUILD_WASM_SMOKE=ON 时进到这里；
# 核心自己在 Emscripten 下要带的 -pthread / -fexceptions 写在 ../CMakeLists.txt 的开头，
# 这里只管「把静态库链成一个能跑的 Emscripten 可执行文件」要补的那几项。
if(NOT EMSCRIPTEN)
  message(FATAL_ERROR "[yinxia] yx_wasm_smoke 只能用 Emscripten 工具链构建（design.md §22.1）")
endif()

add_executable(yx_wasm_smoke smoke.cpp)
target_compile_features(yx_wasm_smoke PRIVATE cxx_std_20)
target_include_directories(yx_wasm_smoke PRIVATE ..)
target_link_libraries(yx_wasm_smoke PRIVATE yinxia_core_static)

# 这个目标是根 CMakeLists 里 add_subdirectory 进来的，不在 core/ 的目录作用域里，
# ../CMakeLists.txt 那句 add_compile_options(-pthread -fexceptions) 管不到它，所以
# 这一个文件编译时要自己带；-pthread 在链接那一次也必须再给一次，否则链接器直接
# 报「-sPROXY_TO_PTHREAD requires -pthread to work!」。
target_compile_options(yx_wasm_smoke PRIVATE -pthread -fexceptions)

# 链接参数，每一条对应 design.md §22.3 的一条规矩：
#   -pthread                和编译时一致（规矩一）。
#   -fexceptions            核心靠 C++ 异常报错的路径不能让整个实例 abort（规矩三）。
#                           编译那一次在 ../CMakeLists.txt，链接这一次在这里。
#   PROXY_TO_PTHREAD        把 main() 挪到一条 pthread 上，把「主线程」的事件循环空出来：
#                           worker 线程上的文件 IO 要由主线程完成，主线程一阻塞等核心就死锁
#                           （规矩二）。浏览器里核心跑在 Web Worker 上，这里是它的替身。
#   PTHREAD_POOL_SIZE=8     预先起 8 条 worker 线程（核心的标签解析池最多 8 条）。
#   STACK_SIZE=1048576      1 MB 栈。
#   ALLOW_MEMORY_GROWTH=1   曲库大了内存要能长。
#   EXIT_RUNTIME=1          main() 返回之后进程就退出，CI 里 node 才会结束。
target_link_options(yx_wasm_smoke PRIVATE
  -pthread
  -fexceptions
  "SHELL:-s EXIT_RUNTIME=1"
  "SHELL:-s STACK_SIZE=1048576"
  "SHELL:-s PTHREAD_POOL_SIZE=8"
  "SHELL:-s ALLOW_MEMORY_GROWTH=1"
  "SHELL:-s PROXY_TO_PTHREAD=1")
