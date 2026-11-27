按 docs/design.md §17.1：vendor cpp-httplib 的单头文件 httplib.h 到这里（MIT 协议，不用 FetchContent 联网拉取）。P1 阶段 server/ 开工时再引入，当前 YINXIA_BUILD_SERVER 默认关闭（见根 CMakeLists.txt）。
