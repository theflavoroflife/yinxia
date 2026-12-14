include(FetchContent)

# Emscripten（design.md §22）：核心在它下面必须带线程和异常编，这两条不是可选项。
#   -pthread     yx_init 里就会起线程（下载队列的工作线程，ffi/context.cpp 的 openDatabase），
#                没有线程时 std::thread 抛异常、整个实例 abort；
#   -fexceptions Emscripten 缺省不生成 C++ 异常的 landing pad，核心里「参数不对」「io_error」
#                这些靠 throw 交给 yx_call 的 catch 去变成错误信封的路径（ffi_api.cpp）会让
#                整个实例 abort。
# 写在目录这一层，这之后建的 target（含下面 add_subdirectory 进来的 TagLib、tests/、wasm/）
# 都带上；只在 Emscripten 工具链下生效（EMSCRIPTEN 由它的工具链文件设置），别的平台不变。
# 编译那一次和链接那一次都要带：链接那一次由用到核心的可执行目标自己加（wasm/CMakeLists.txt）。
if(EMSCRIPTEN)
  add_compile_options(-pthread -fexceptions)
endif()

# 依赖版本在此集中锁定（docs/design.md §13.4）。升级时只改这里，
# 并同步更新 core/third_party/<名字>/ 下的版本说明文件
# （`SQLITE_VERSION.txt` / `STB_VERSION.txt` / `CURL_VERSION.txt` / taglib 的 `VERSION`）。
set(YINXIA_JSON_TAG   v3.12.0)
set(YINXIA_SPDLOG_TAG v1.17.0)

FetchContent_Declare(nlohmann_json
  GIT_REPOSITORY https://github.com/nlohmann/json.git
  GIT_TAG        ${YINXIA_JSON_TAG}
  GIT_SHALLOW    TRUE)
FetchContent_Declare(spdlog
  GIT_REPOSITORY https://github.com/gabime/spdlog.git
  GIT_TAG        ${YINXIA_SPDLOG_TAG}
  GIT_SHALLOW    TRUE)
FetchContent_MakeAvailable(nlohmann_json spdlog)

# Windows 上让 spdlog 用宽字符文件名。默认它走 `fopen(const char*)`，而那在
# Windows 上按 ANSI 代码页解释字节——我们传的是 UTF-8，于是中文用户名下的
# `%APPDATA%\Yinxia\logs` 根本打不开，日志静默消失（§14.8 / §8.1）。
# PUBLIC：spdlog 自己和所有使用方必须看到同一个 `spdlog::filename_t`，
# 否则就是 ODR 违背。`util/log.cpp` 按这个宏分支决定传窄串还是宽串。
if(WIN32)
  target_compile_definitions(spdlog PUBLIC SPDLOG_WCHAR_FILENAMES)
endif()

# SQLite：amalgamation 源码随仓库 vendored（third_party/sqlite/，版本见其 VERSION 文件），
# 不走 FetchContent，避免构建时的网络依赖（design.md §16.5）。
add_library(sqlite3 STATIC third_party/sqlite/sqlite3.c)
target_include_directories(sqlite3 PUBLIC third_party/sqlite)
target_compile_definitions(sqlite3 PUBLIC SQLITE_THREADSAFE=2 SQLITE_ENABLE_FTS5)

# stb：单头文件库，源码随仓库 vendored（third_party/stb/，版本见 STB_VERSION.txt）。
# 封面解码/缩放/编码（§14.5 cover_cache）。*_IMPLEMENTATION 只在 stb_impl.cpp 里
# 定义一次，编成独立 target，不和我们自己的源码共享编译选项。
add_library(stb STATIC third_party/stb/stb_impl.cpp)
target_include_directories(stb PUBLIC third_party/stb)
set_property(TARGET stb PROPERTY POSITION_INDEPENDENT_CODE ON)

# Mbed TLS 3.6 LTS：源码随仓库 vendored（third_party/mbedtls，版本见
# MBEDTLS_VERSION.txt）。各平台都要编——投递箱同步的加密（§19.10.4：PBKDF2 口令
# 派生 + AES-256-GCM，sync/crypto.cpp）只有它一个后端，不像 curl 有 Schannel
# 可退。Android 上它另兼 curl 的 TLS 后端（§18.9，见下面 curl 那一段）。
# 只取 library/*.c 自己声明 target，不走它上游那套 CMake（要 framework/
# 子模块和 Python）。
file(GLOB _yx_mbedtls_sources CONFIGURE_DEPENDS
     ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls/library/*.c)
add_library(yx_mbedtls STATIC ${_yx_mbedtls_sources})
target_include_directories(yx_mbedtls
  PUBLIC  ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls/include
          ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls
  PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls/library)
# PUBLIC：配置决定结构体布局，curl 那边必须看到同一份（线程支持）。
target_compile_definitions(yx_mbedtls PUBLIC
  "MBEDTLS_USER_CONFIG_FILE=\"yx_mbedtls_config.h\"")
set_property(TARGET yx_mbedtls PROPERTY POSITION_INDEPENDENT_CODE ON)
if(WIN32)
  # entropy_poll.c 在 Windows 上取系统熵走 BCryptGenRandom（bcrypt.dll）。
  target_link_libraries(yx_mbedtls PRIVATE bcrypt)
endif()

# db/migrations：把 §5.2 的建表 SQL 在编译期嵌入成 C++ 常量，而不是运行时去读
# .sql 文件——core 是要打进 Android/iOS 等平台共享库的，不能假设 .sql 会随
# App 一起分发到一个可预测的文件系统路径。migrations/0xx_*.sql 仍然是唯一
# 真相（供人读、供 review），这一步只是把它的内容搬进生成的头文件。
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/src/db/migrations/001_init.sql YINXIA_MIGRATION_001_SQL)
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/src/db/migrations/002_sync_pending.sql YINXIA_MIGRATION_002_SQL)
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/src/db/migrations/003_backfill_changelog.sql YINXIA_MIGRATION_003_SQL)
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/src/db/migrations/004_downloads_kind.sql YINXIA_MIGRATION_004_SQL)
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/src/db/migrations/005_storage_sources.sql YINXIA_MIGRATION_005_SQL)
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/src/db/migrations/006_mailbox_sync.sql YINXIA_MIGRATION_006_SQL)
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/src/db/migrations/007_roots_rev.sql YINXIA_MIGRATION_007_SQL)
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/src/db/migrations/008_peer_locations.sql YINXIA_MIGRATION_008_SQL)
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/src/db/migrations/009_now_playing.sql YINXIA_MIGRATION_009_SQL)
configure_file(src/db/migrations/migrations_data.h.in generated/db/migrations_data.h @ONLY)

# iOS 的 HTTPS 根证书（§20.3）：iOS 读不到系统 CA 目录，也没有公开接口能枚举系统
# 信任库，所以把 Mozilla 的根证书包（third_party/cacert/cacert.pem，MPL 2.0）在
# 配置期嵌进核心，http_client.cpp 再经 CURLOPT_CAINFO_BLOB 交给 curl。做法同上。
# 换行统一成 LF：Windows 上 autocrlf 会把这个文件检出成 CRLF。所有平台都生成——
# 运行时只有 iOS 读它，但验它的用例在 Windows 的 ctest 里也要跑。
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/third_party/cacert/cacert.pem YINXIA_CA_PEM)
string(REPLACE "\r\n" "\n" YINXIA_CA_PEM "${YINXIA_CA_PEM}")
configure_file(src/download/ca_bundle_pem.h.in generated/download/ca_bundle_pem.h @ONLY)

# ---- 可选依赖 ----
# TagLib（标签读写，§14.4）与 libcurl（下载，§14.6）都已 vendor
# （third_party/taglib、third_party/curl）。
# 两者都做成"有就链上、没有就跳过并定义一个宏"，让骨架在依赖齐备之前也能编译通过。
set(YINXIA_OPTIONAL_LIBS "")

# §16.6 的降级分支不是写完就不管的：关掉这个开关跑一遍，才能证明
# YINXIA_NO_TAGLIB 那一支还编得过、测试还全绿。
option(YINXIA_WITH_TAGLIB "链接 vendored 的 TagLib（关掉则走 §16.6 的降级分支）" ON)

if(YINXIA_WITH_TAGLIB AND EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/third_party/taglib/CMakeLists.txt)
  # 全部用**普通变量**而不是 CACHE ... FORCE：CMP0077（根 CMakeLists 要求 3.24，
  # 策略为 NEW）下 option() 会让位于已存在的同名普通变量，于是这些开关只在
  # TagLib 这棵子树里生效，不会把用户在命令行上设的 cache 值改掉。
  set(BUILD_SHARED_LIBS OFF)  # libtag 静态链进 yinxia_core，不单独分发一个 dll
  set(BUILD_BINDINGS    OFF)  # C 绑定（tag_c）用不上
  set(BUILD_EXAMPLES    OFF)
  set(WITH_ZLIB         OFF)  # 只影响压缩过的 ID3v2 帧，极罕见，不值得再拖一个依赖
  set(VISIBILITY_HIDDEN ON)   # TagLib 的符号不要从 yinxia_core.so/.dll 里漏出去
  # 根 CMakeLists 的 include(CTest) 会把 BUILD_TESTING 置成 ON，TagLib 见了会去找
  # CppUnit 然后 message(WARNING)。这里用普通变量遮一下，出了这棵子树再撤掉，
  # 免得把我们自己的 ctest 也关了。
  set(BUILD_TESTING OFF)
  add_subdirectory(third_party/taglib EXCLUDE_FROM_ALL)
  unset(BUILD_TESTING)
  # TagLib 通过 add_subdirectory 引入时，tag 这个 target 只声明了 INSTALL_INTERFACE
  # 的头文件路径；源码树里头文件又是按 toolkit/ mpeg/ ogg/ 分散放的，上层谁都
  # include 不到。这里照它自己的 PUBLIC_HEADER 清单，把公开头文件铺成「安装后」
  # 的扁平布局 <binary>/taglib_include/taglib/*.h，于是 #include <taglib/tstring.h>
  # 照常可用——将来换成系统装的 TagLib 或 find_package，meta/ 一行都不用改。
  get_target_property(YINXIA_TAGLIB_HEADERS tag PUBLIC_HEADER)
  set(YINXIA_TAGLIB_HEADER_PATHS "")
  foreach(hdr IN LISTS YINXIA_TAGLIB_HEADERS)
    if(IS_ABSOLUTE ${hdr})
      list(APPEND YINXIA_TAGLIB_HEADER_PATHS ${hdr}) # 生成出来的 taglib_config.h
    else()
      list(APPEND YINXIA_TAGLIB_HEADER_PATHS
        ${CMAKE_CURRENT_SOURCE_DIR}/third_party/taglib/taglib/${hdr})
    endif()
  endforeach()
  file(COPY ${YINXIA_TAGLIB_HEADER_PATHS}
       DESTINATION ${CMAKE_CURRENT_BINARY_DIR}/taglib_include/taglib)
  # 必须包在 BUILD_INTERFACE 里：tag 是个会被 install(EXPORT) 导出的 target，
  # 直接往它的 INTERFACE_INCLUDE_DIRECTORIES 塞构建目录路径会让 generate 失败。
  target_include_directories(tag INTERFACE
    $<BUILD_INTERFACE:${CMAKE_CURRENT_BINARY_DIR}/taglib_include>)
  # yinxia_core 是 SHARED 的，链进去的静态库必须是 PIC（Windows 上无所谓，
  # Linux/Android 上不加这句直接链接失败）。
  set_property(TARGET tag PROPERTY POSITION_INDEPENDENT_CODE ON)
  list(APPEND YINXIA_OPTIONAL_LIBS tag)
else()
  message(STATUS "[yinxia] 不链接 TagLib（未 vendor 或 -DYINXIA_WITH_TAGLIB=OFF），"
                 "meta/ 的标签读写走降级分支，标题回退到文件名（design.md §16.6）")
  add_compile_definitions(YINXIA_NO_TAGLIB)
endif()

# libcurl：优先用 vendored 源码（third_party/curl，版本见 CURL_VERSION.txt），
# 其次系统里装了的（find_package），都没有才走 §16.6 的降级分支。
option(YINXIA_WITH_CURL "链接 vendored 的 libcurl（关掉则走 §16.6 的降级分支）" ON)

if(YINXIA_WITH_CURL AND EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/third_party/curl/CMakeLists.txt)
  # 和 TagLib 同一套规矩：普通变量而不是 CACHE FORCE（CMP0077），开关只在
  # curl 这棵子树里生效。BUILD_TESTING 同样要遮一下再还原。
  set(BUILD_SHARED_LIBS OFF)   # 静态链进 yinxia_core，不分发单独的 dll
  set(BUILD_CURL_EXE OFF)      # curl 命令行工具不编
  set(CURL_DISABLE_INSTALL ON) # 不 install curl 的任何东西
  set(ENABLE_MANUAL OFF)       # 手册（docs/ 已裁掉，见其空壳 CMakeLists）
  set(BUILD_MISC_DOCS OFF)
  set(BUILD_LIBCURL_DOCS OFF)
  set(BUILD_EXAMPLES OFF)
  set(BUILD_TESTING OFF)
  # curl 的"picky warnings"清单按最新 GCC 写，里面三个开关 GCC 15 还不认识
  # （-Wleading-whitespace 等， unrecognized option 直接编译失败）。第三方
  # 代码的警告政策也不该跟我们的绑在一起。
  set(PICKY_COMPILER OFF)
  # 协议只留 HTTP(S)：其余的编了也永远走不到，白拖构建时间和符号体积。
  set(CURL_DISABLE_FTP ON)
  set(CURL_DISABLE_LDAP ON)    # LDAPS 默认跟随 LDAP
  set(CURL_DISABLE_TELNET ON)
  set(CURL_DISABLE_DICT ON)
  set(CURL_DISABLE_FILE ON)
  set(CURL_DISABLE_SMTP ON)
  set(CURL_DISABLE_POP3 ON)
  set(CURL_DISABLE_IMAP ON)
  set(CURL_DISABLE_MQTT ON)
  set(CURL_DISABLE_RTSP ON)
  set(CURL_DISABLE_TFTP ON)
  set(CURL_DISABLE_GOPHER ON)
  # 可选的外部压缩/IDN/SSH 一概不捡：少一个依赖比省那点流量重要——转码前
  # 下载的本来就是音频文件本体，Content-Encoding 压缩走不了没有实际影响。
  #
  # 坑（2026-11-30 CI 安装包冒烟才暴露）：这三个不是 option() 而是 curl 的
  # curl_dependency_option，内部是 `set(CURL_ZLIB "AUTO" CACHE STRING ...)`。
  # curl 声明的是 cmake_minimum_required(3.18)，CMP0126（3.21）因此是 OLD：
  # cache 项第一次创建时会把同名**普通变量删掉**，我们设的 OFF 就这么没了，
  # 回落成 AUTO——开发机没装 zlib 看不出来，CI 的 MSYS2 有 zlib/brotli/zstd，
  # 核心 dll 于是多导入一个 libz-1.dll，安装包里没有它，启动时 LoadLibrary
  # 126。下面把 CMP0126 的默认值设成 NEW（只影响没被 cmake_minimum_required
  # 显式设过的策略，正好是这一条），普通变量就能挺过 set(CACHE)；
  # add_subdirectory 之后还有一道守卫，再捡到就在配置期直接报错。
  set(CMAKE_POLICY_DEFAULT_CMP0126 NEW)
  set(CURL_ZLIB OFF)
  set(CURL_BROTLI OFF)
  set(CURL_ZSTD OFF)
  set(USE_LIBIDN2 OFF)
  set(CURL_USE_LIBSSH2 OFF)
  set(CURL_USE_LIBPSL OFF)   # cookie 的公共后缀列表，另一个"默认要找"的可选依赖
  # HTTP/2 同理：curl 默认 USE_NGHTTP2=ON 且是「找到就用」——开发机上没装所以
  # 一直没事，CI 的 MSYS2 装 cmake 时顺带装了 nghttp2，curl 捡起来就成了
  # 动态导入（__imp_nghttp2_*）→ 链接失败（2026-11-30 首跑踩的）。下载走
  # HTTP/1.1 足够；可选依赖都显式关，构建结果才不随机器上装了什么变。
  set(USE_NGHTTP2 OFF)
  if(WIN32)
    # TLS 走系统自带的 Schannel：证书也在系统库里，不拖 OpenSSL，也不需要
    # 随包分发 CA bundle（§16.6 的降级测试机没装任何 SSL 开发库也照常可用）。
    set(CURL_USE_SCHANNEL ON)
    set(CURL_USE_OPENSSL OFF)
  elseif(ANDROID OR IOS)
    # Android（§18.9）：NDK 里没有能链的 TLS 库（系统的 BoringSSL 不对 App
    # 公开），上面编好的 yx_mbedtls 给 curl 当 TLS 后端。证书用系统的 CA
    # 目录，运行时在 http_client.cpp 里按 CURLOPT_CAPATH 指过去。
    # iOS（§20.3）同理用 yx_mbedtls：这份 vendored 的 curl 8.23 已经没有
    # Secure Transport 后端，CURL_CA_FALLBACK 又只支持 OpenSSL、随仓库的
    # ca bundle 也裁掉了。证书另走一条路——iOS 没有可读的系统 CA 目录，也没有
    # 公开接口能枚举系统信任库，所以用配置期嵌进来的 Mozilla 根证书包（见本文件
    # 「iOS 的 HTTPS 根证书」那一段），http_client.cpp 经 CURLOPT_CAINFO_BLOB 交给 curl。
    set(CURL_USE_MBEDTLS ON)
    set(CURL_USE_OPENSSL OFF)
    # curl 的 FindMbedTLS：四个变量预先给定就不去搜，库名直接写 target 名。
    set(MBEDTLS_INCLUDE_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls/include
        CACHE PATH "vendored Mbed TLS" FORCE)
    set(MBEDTLS_LIBRARY yx_mbedtls CACHE STRING "vendored Mbed TLS" FORCE)
    set(MBEDX509_LIBRARY yx_mbedtls CACHE STRING "vendored Mbed TLS" FORCE)
    set(MBEDCRYPTO_LIBRARY yx_mbedtls CACHE STRING "vendored Mbed TLS" FORCE)
    # 它随后会拿 CURL::mbedtls 去 try_compile 探 DES（只给 NTLM 用），项目内
    # 的 target 进不了 try_compile。我们不要 NTLM，直接预填「没有」。
    set(HAVE_MBEDTLS_DES_CRYPT_ECB 0)
    # CURL_CA_BUNDLE / CURL_CA_PATH 别碰：交叉编译时 curl 本来就不探测，
    # 留空正好（运行时指 CAPATH，见上）。设成普通变量 none 反而会被当成
    # 文件名编进去（CMP0126 NEW 下它挺过了 curl 的 unset CACHE，踩过）。
  endif()
  add_subdirectory(third_party/curl EXCLUDE_FROM_ALL)
  unset(BUILD_TESTING)
  unset(CMAKE_POLICY_DEFAULT_CMP0126)
  # 守卫：curl 子树里最终的 HAVE_* 才是真相（见上面 CMP0126 那段）。任何一个
  # 外部依赖被捡起来都意味着核心 dll 会多一个随包分发不了的导入。
  foreach(_yx_dep HAVE_LIBZ HAVE_BROTLI HAVE_ZSTD USE_NGHTTP2 HAVE_LIBIDN2 USE_LIBSSH2 USE_LIBPSL)
    get_directory_property(_yx_val DIRECTORY third_party/curl DEFINITION ${_yx_dep})
    if(_yx_val)
      message(FATAL_ERROR "[yinxia] vendored curl 捡到了外部依赖 ${_yx_dep}=${_yx_val}——"
                          "核心 dll 会多一个随包分发不了的导入（见本文件 CMP0126 注释）")
    endif()
  endforeach()
  # yinxia_core 是 SHARED 的，链进去的静态 curl 必须 PIC（Linux/Android 上
  # 不加直接链接失败；Windows 上无所谓）。
  set_property(TARGET libcurl_static PROPERTY POSITION_INDEPENDENT_CODE ON)
  # curl.h 里 CURL_STATICLIB 不定义时，函数声明全带 dllimport——静态链的
  # 使用方在 MinGW 上会满屏 undefined reference。curl 的 target 只给自己的
  # 编译单元定义它，这里补成 INTERFACE 传给我们。
  if(WIN32)
    target_compile_definitions(libcurl_static INTERFACE CURL_STATICLIB)
  endif()
  list(APPEND YINXIA_OPTIONAL_LIBS CURL::libcurl)
else()
  find_package(CURL QUIET)
  if(CURL_FOUND)
    list(APPEND YINXIA_OPTIONAL_LIBS CURL::libcurl)
  else()
    message(STATUS "[yinxia] 未找到 libcurl（未 vendor、系统里也没有），"
                   "download/ 与在线曲源走降级分支（design.md §16.6）")
    add_compile_definitions(YINXIA_NO_CURL)
  endif()
endif()

file(GLOB_RECURSE YINXIA_CORE_SOURCES CONFIGURE_DEPENDS src/*.cpp)

# 先编成 OBJECT 库，静态/动态两个目标共享同一份编译产物，避免重复编译。
add_library(yinxia_core_obj OBJECT ${YINXIA_CORE_SOURCES})
target_include_directories(yinxia_core_obj PUBLIC include src ${CMAKE_CURRENT_BINARY_DIR})
target_link_libraries(yinxia_core_obj PUBLIC
  nlohmann_json::nlohmann_json spdlog::spdlog sqlite3 stb yx_mbedtls ${YINXIA_OPTIONAL_LIBS})

# 静态库：供 cli/ 与 tests/ 链接（不需要走 FFI ABI）。
add_library(yinxia_core_static STATIC $<TARGET_OBJECTS:yinxia_core_obj>)
target_link_libraries(yinxia_core_static PUBLIC yinxia_core_obj)

# 动态库：Flutter dart:ffi 只能加载共享库，这是真正打进 App 的产物。
add_library(yinxia_core SHARED $<TARGET_OBJECTS:yinxia_core_obj>)
target_link_libraries(yinxia_core PUBLIC yinxia_core_obj)
set_target_properties(yinxia_core PROPERTIES OUTPUT_NAME "yinxia_core")
# MinGW：把 libgcc / libstdc++ / winpthread 静态链进 dll，否则它还要带
# libgcc_s_seh-1.dll 等三个运行时 dll 才加载得起来（§9.2 Windows 打包只拷
# 这一个 dll）。只动共享库：tests/cli 链的是静态库，和 FFI 边界无关——
# 边界上只有 C ABI，dll 里自带一份 C++ 运行时不会和谁冲突。
if(MINGW)
  target_link_options(yinxia_core PRIVATE -static $<$<CONFIG:Release,MinSizeRel>:-s>)
endif()

if(YINXIA_BUILD_TESTS)
  add_subdirectory(tests)
endif()
