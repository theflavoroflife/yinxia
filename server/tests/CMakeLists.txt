# yinxiad 的用例：起一个真的 httplib::Server 在回环地址的临时端口上，拿
# httplib::Client 打四条路由 + 鉴权。Catch2 来自 core/tests 的 FetchContent
# （根 CMakeLists 先 add_subdirectory(core)，所以 target 已经在）。
add_executable(yinxiad_tests test_yinxiad.cpp test_mdns.cpp)
target_link_libraries(yinxiad_tests PRIVATE yinxiad_lib Catch2::Catch2WithMain)
if(MINGW)
  target_link_options(yinxiad_tests PRIVATE -static)
endif()

list(APPEND CMAKE_MODULE_PATH ${Catch2_SOURCE_DIR}/extras)
include(Catch)
get_filename_component(YINXIA_COMPILER_DIR "${CMAKE_CXX_COMPILER}" DIRECTORY)
catch_discover_tests(yinxiad_tests DL_PATHS "${YINXIA_COMPILER_DIR}")
