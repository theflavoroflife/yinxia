# yinxiad：design.md §17。路由 / 配对逻辑编成静态库 yinxiad_lib，main.cpp 只是
# 参数解析 + listen；用例（tests/）对着同一个库跑一个真的 httplib::Server。
# cpp-httplib 以单头文件 vendor 在 third_party/（MIT，见 HTTPLIB_VERSION.txt），
# 只有这个目录 include 它。
find_package(Threads REQUIRED)

# TLS（requirements §8.6）：httplib 的 SSL 要 OpenSSL。找到就带 HTTPS（`--tls`），
# 找不到照样出一个只能跑 http:// 的 yinxiad——个人自用、局域网内、用户自己接
# VPN 是允许的降级，但 main 会在 --tls 时明确拒绝。
find_package(OpenSSL QUIET)
option(YINXIA_SERVER_TLS "yinxiad 带 TLS（HTTPS + 自签证书，要 OpenSSL）" ON)
set(YINXIA_TLS_ON OFF)
if(YINXIA_SERVER_TLS AND OpenSSL_FOUND)
  set(YINXIA_TLS_ON ON)
  message(STATUS "yinxiad: TLS on (OpenSSL ${OPENSSL_VERSION})")
else()
  message(STATUS "yinxiad: TLS off (OpenSSL not found or YINXIA_SERVER_TLS=OFF)")
endif()

add_library(yinxiad_lib STATIC src/http_server.cpp src/pairing_store.cpp src/tls.cpp src/mdns.cpp)
target_include_directories(yinxiad_lib PUBLIC third_party src)
target_link_libraries(yinxiad_lib PUBLIC yinxia_core_static Threads::Threads)
if(WIN32)
  target_link_libraries(yinxiad_lib PUBLIC ws2_32 iphlpapi)
endif()
if(YINXIA_TLS_ON)
  # CPPHTTPLIB_OPENSSL_SUPPORT 改的是 httplib 的类长什么样，所有 include 它的
  # TU（lib / main / tests）必须看到同一套宏——PUBLIC。
  target_compile_definitions(yinxiad_lib PUBLIC YINXIA_HAVE_OPENSSL CPPHTTPLIB_OPENSSL_SUPPORT)
  target_link_libraries(yinxiad_lib PUBLIC OpenSSL::SSL OpenSSL::Crypto)
endif()

# 版本号唯一来源是 app/pubspec.yaml 的 + 前半段（AGENTS.md）。
file(READ ${CMAKE_SOURCE_DIR}/app/pubspec.yaml YINXIA_PUBSPEC)
string(REGEX MATCH "version: ([0-9]+\\.[0-9]+\\.[0-9]+)" _ "${YINXIA_PUBSPEC}")
set(YINXIA_VERSION "${CMAKE_MATCH_1}")

add_executable(yinxiad src/main.cpp)
target_link_libraries(yinxiad PRIVATE yinxiad_lib)
target_compile_definitions(yinxiad PRIVATE YINXIA_VERSION="${YINXIA_VERSION}")

# DS712+ 那种老 glibc（§6.8 / §12 风险表）：在老发行版容器里编，或干脆全静态。
option(YINXIA_SERVER_STATIC "静态链接 yinxiad（给老 glibc 的 NAS 用）" OFF)
if(YINXIA_SERVER_STATIC AND NOT WIN32)
  target_link_options(yinxiad PRIVATE -static)
endif()
# MinGW：运行时静态链进 exe，不然本机跑 / CI 枚举用例都要带三个 dll（同 core 的 dll）。
if(MINGW)
  target_link_options(yinxiad PRIVATE -static)
endif()

if(YINXIA_BUILD_TESTS)
  add_subdirectory(tests)
endif()
