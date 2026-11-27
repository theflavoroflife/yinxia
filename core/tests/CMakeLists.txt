include(FetchContent)

set(YINXIA_CATCH2_TAG v3.16.1)
FetchContent_Declare(Catch2
  GIT_REPOSITORY https://github.com/catchorg/Catch2.git
  GIT_TAG        ${YINXIA_CATCH2_TAG}
  GIT_SHALLOW    TRUE)
FetchContent_MakeAvailable(Catch2)

file(GLOB_RECURSE YINXIA_TEST_SOURCES CONFIGURE_DEPENDS *.cpp)
add_executable(yinxia_core_tests ${YINXIA_TEST_SOURCES})
target_link_libraries(yinxia_core_tests PRIVATE yinxia_core_static Catch2::Catch2WithMain)

list(APPEND CMAKE_MODULE_PATH ${Catch2_SOURCE_DIR}/extras)
include(Catch)

# MinGW 下测试可执行文件依赖编译器自带的运行时 DLL（libstdc++ / libgcc / libwinpthread）；
# catch_discover_tests 在构建期要运行一次该 exe 来枚举用例，拿不到这些 DLL 会直接
# 以 0xc0000139 (ENTRYPOINT_NOT_FOUND) 失败。DL_PATHS 同时作用于枚举期和 ctest 运行期。
get_filename_component(YINXIA_COMPILER_DIR "${CMAKE_CXX_COMPILER}" DIRECTORY)
catch_discover_tests(yinxia_core_tests DL_PATHS "${YINXIA_COMPILER_DIR}")
