按 docs/design.md §16.5：这里放不走 FetchContent 的大依赖源码，理由是构建环境可能没网。

| 目录 | 状态 |
|---|---|
| `sqlite/` | 已 vendor。从 sqlite.org 下 amalgamation 包（sqlite3.c / sqlite3.h / sqlite3ext.h），解压放这里，不建 submodule。版本见 `SQLITE_VERSION.txt`。 |
| `taglib/` | 已 vendor（v2.3.2）。来源、上游 commit、以及快照裁掉了哪些东西，都记在 `taglib/VERSION` 里。 |
| `stb/` | 已 vendor。三个单头文件库（image / image_write / image_resize2）+ 我们自己写的 `stb_impl.cpp`。版本、抓取命令和安全提示见 `STB_VERSION.txt`。 |
| `curl/` | 已 vendor。下载（§14.6）用；版本见 `CURL_VERSION.txt`。TLS 后端 Windows 走系统 Schannel，Android 走下面的 Mbed TLS。 |
| `mbedtls/` | 已 vendor（3.6.8 LTS，**只在 Android 构建里用**，给 curl 当 TLS 后端，§18.9）。只留 `include/` + `library/` + LICENSE，target `yx_mbedtls` 在 `core/CMakeLists.txt` 里自己声明；唯一属于我们的是 `yx_mbedtls_config.h`（开线程安全）。来源、裁剪和升级步骤见 `MBEDTLS_VERSION.txt`。 |

升级 TagLib 时照着 `taglib/VERSION` 里的步骤重做一遍快照即可（clone 指定 tag → 带上 utfcpp 子模块 → 删 `tests/` 和 `.git`/`.gitignore`/`.github/`）。`core/CMakeLists.txt` 只认 `taglib/CMakeLists.txt` 是否存在：不存在就定义 `YINXIA_NO_TAGLIB` 并继续，核心照样编得过、跑得起来（标签读取退化成文件名兜底，见 §16.6）。

stb 的三个头文件是**原样拷贝**，唯一属于我们的是 `stb/stb_impl.cpp`——单头文件库要求
`*_IMPLEMENTATION` 恰好在一个翻译单元里定义，顺便在那里用 `STBI_ONLY_*` 把用不到的
解码器关掉。升级时只替换三个 `.h`，别动 `stb_impl.cpp`。注意 `stb_image_resize2.h`
已经不在 stb 主仓库了，见 `STB_VERSION.txt`。

> 版本记录文件不要起名叫 `VERSION` 的目录是 `sqlite/` 和 `stb/`——它们在 include path 上，而 Windows 文件系统大小写不敏感，`VERSION` 会被 `#include <version>` 抢先命中。所以那两边用 `SQLITE_VERSION.txt` / `STB_VERSION.txt`。`taglib/` 不在 include path 上（我们把头文件铺到了构建目录里），用 `VERSION` 没问题。
