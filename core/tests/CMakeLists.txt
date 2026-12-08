include(FetchContent)

set(YINXIA_CATCH2_TAG v3.16.1)
FetchContent_Declare(Catch2
  GIT_REPOSITORY https://github.com/catchorg/Catch2.git
  GIT_TAG        ${YINXIA_CATCH2_TAG}
  GIT_SHALLOW    TRUE)
FetchContent_MakeAvailable(Catch2)

file(GLOB YINXIA_TEST_SOURCES CONFIGURE_DEPENDS *.cpp)
add_executable(yinxia_core_tests ${YINXIA_TEST_SOURCES})
target_link_libraries(yinxia_core_tests PRIVATE yinxia_core_static Catch2::Catch2WithMain)
# test_http_client.cpp 自己起本地 HTTP 服务器，直接碰 socket API。
if(WIN32)
  target_link_libraries(yinxia_core_tests PRIVATE ws2_32)
endif()

# 假的 ffmpeg / ffprobe，给 job_runner 的端到端用例用（fake/fake_ffmpeg.cpp 里
# 有行为约定）。两个目标同源，只是名字不同——ffprobeFor() 靠"同目录下的同名
# 兄弟"定位 ffprobe，这么编正好把那条规则也验了。
# 注意上面的 glob 是**非递归**的，所以 fake/ 不会被编进测试可执行文件里
# （它自带 main，会和 Catch2 的撞上）。
set(YINXIA_FAKE_BIN_DIR "${CMAKE_CURRENT_BINARY_DIR}/fakebin")
foreach(fake_name ffmpeg ffprobe)
  add_executable(yinxia_fake_${fake_name} fake/fake_ffmpeg.cpp)
  set_target_properties(yinxia_fake_${fake_name} PROPERTIES
    OUTPUT_NAME ${fake_name}
    RUNTIME_OUTPUT_DIRECTORY "${YINXIA_FAKE_BIN_DIR}")
  if(WIN32)
    # CommandLineToArgvW（宽字符命令行，见 fake_ffmpeg.cpp 文件头）。
    target_link_libraries(yinxia_fake_${fake_name} PRIVATE shell32)
  endif()
  if(IOS)
    # CMake 在 iOS 上缺省把可执行文件包成 .app（fakebin/ffmpeg.app/ffmpeg），这样
    # ffprobeFor() 按「同目录下的同名兄弟」找出来的是 ffmpeg.app/ffprobe，不存在，
    # 探测结果整段变成空的——标签读不到、有损源也不复制（iOS 模拟器第六轮 CI
    # 挂了三条用例，都是这个原因）。替身不需要包，关掉它，布局和别的平台一样。
    set_target_properties(yinxia_fake_${fake_name} PROPERTIES MACOSX_BUNDLE OFF)
  endif()
endforeach()
add_dependencies(yinxia_core_tests yinxia_fake_ffmpeg yinxia_fake_ffprobe)
target_compile_definitions(yinxia_core_tests PRIVATE
  YINXIA_FAKE_FFMPEG="$<TARGET_FILE:yinxia_fake_ffmpeg>")

list(APPEND CMAKE_MODULE_PATH ${Catch2_SOURCE_DIR}/extras)
include(Catch)

# MinGW 下测试可执行文件依赖编译器自带的运行时 DLL（libstdc++ / libgcc / libwinpthread）；
# catch_discover_tests 在构建期要运行一次该 exe 来枚举用例，拿不到这些 DLL 会直接
# 以 0xc0000139 (ENTRYPOINT_NOT_FOUND) 失败。DL_PATHS 同时作用于枚举期和 ctest 运行期。
get_filename_component(YINXIA_COMPILER_DIR "${CMAKE_CXX_COMPILER}" DIRECTORY)
if(IOS)
  # 缺省的 POST_BUILD 模式在编完那一刻到主机上运行一次测试程序来枚举用例，而 iOS
  # 模拟器的程序不能离开模拟器直接跑，构建会当场失败。iOS 上不走 ctest（CI 用
  # xcrun simctl spawn 直接运行整个程序，design.md §20.3），枚举挪到 ctest 运行期即可。
  set(CMAKE_CATCH_DISCOVER_TESTS_DISCOVERY_MODE PRE_TEST)
endif()
catch_discover_tests(yinxia_core_tests DL_PATHS "${YINXIA_COMPILER_DIR}")
