#!/usr/bin/env bash
# tools/build-ios-core.sh —— 把 C++ 核心（core/）交叉编成 iOS 的静态库，给 app/ios 的
# Runner 链接（design.md §20.3）。只能在装了 Xcode 命令行工具的 macOS 上跑；开发机是
# Windows，所以平时是 .github/workflows/ios.yml 在 GitHub 的 macOS 机器上跑它。
#
#   bash tools/build-ios-core.sh             # 真机 + 模拟器两个切片
#   bash tools/build-ios-core.sh --tests     # 另外编出模拟器切片上的核心单测可执行文件
#   bash tools/build-ios-core.sh --simulator-only   # 只编模拟器切片（CI 里只有模拟器用得上它的那几档）
#
# 产物（不进仓库，app/ios/.gitignore 里挡掉了）：
#   app/ios/Frameworks/YinxiaCore/iphoneos/libyinxia_core.a        真机，arm64
#   app/ios/Frameworks/YinxiaCore/iphonesimulator/libyinxia_core.a 模拟器，arm64 + x86_64
# Runner 的三个构建配置用 $(PLATFORM_NAME) 选其中一份，以 -force_load 整个链进可执行
# 文件（原因见 app/ios/Podfile 的文件头）。中间产物在 app/ios/Frameworks/YinxiaCore/.build/
# 下，删掉那个目录就能从头重来。
#
# 为什么是「一个 .a」而不是 CMake 的 yinxia_core_static.a：静态库不会把它依赖的静态库
# （curl、Mbed TLS、TagLib、SQLite、stb、spdlog）收进来，真机链接时会缺一大片符号。这里
# 用 libtool 把构建目录里的这些档案合并成一份，Runner 那边只需要认一个文件。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/app/ios/Frameworks/YinxiaCore"
BUILD_TESTS=OFF
SLICES="iphoneos iphonesimulator"
for arg in "$@"; do
  case "$arg" in
    --tests) BUILD_TESTS=ON ;;
    --simulator-only) SLICES="iphonesimulator" ;;
    *) echo "不认识的参数：${arg}（只认 --tests、--simulator-only）" >&2; exit 2 ;;
  esac
done

if [ "$(uname -s)" != "Darwin" ]; then
  echo "这个脚本要在 macOS 上跑（需要 Xcode 的工具链）；当前是 $(uname -s)。" >&2
  exit 1
fi
command -v cmake >/dev/null || { echo "找不到 cmake（brew install cmake）。" >&2; exit 1; }
command -v xcrun >/dev/null || { echo "找不到 xcrun（先装 Xcode 命令行工具）。" >&2; exit 1; }

# 有 Ninja 就用（快），没有就用 Makefiles——macOS 自带 make，不强制多装东西。
GENERATOR="Unix Makefiles"
if command -v ninja >/dev/null; then GENERATOR="Ninja"; fi
JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}"

# build <切片名> <sysroot> <架构列表>。切片名就是 Xcode 里的 $(PLATFORM_NAME)。
build() {
  local slice="$1" sysroot="$2" archs="$3"
  local build="$OUT/.build/$slice"
  # 变量紧挨着中文时要写成 ${name}：macOS 上的 bash 会把后一个全角标点的首字节
  # 当成变量名的一部分，报「unbound variable」（2026-12-08 CI 首跑踩的）。
  echo "==> 配置 ${slice}（${sysroot}，${archs}）"
  # 配置这一步要联网拉依赖（FetchContent 克隆 nlohmann/json、spdlog、Catch2）。
  # 刚启动的 macOS 机器头几秒里 DNS 可能还没通（「Could not resolve host:
  # github.com」，2026-12-08 的 ipa 一档两次这样挂），CMake 自己重试是不等一下的，
  # 所以这里失败后歇几秒重来，最多三次。
  local attempt
  for attempt in 1 2 3; do
    if cmake -S "$ROOT" -B "$build" -G "$GENERATOR" \
      -DCMAKE_SYSTEM_NAME=iOS \
      -DCMAKE_OSX_SYSROOT="$sysroot" \
      -DCMAKE_OSX_ARCHITECTURES="$archs" \
      -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
      -DYINXIA_BUILD_TESTS="$BUILD_TESTS" \
      -DYINXIA_BUILD_CLI=OFF \
      -DYINXIA_BUILD_SERVER=OFF; then
      break
    fi
    if [ "$attempt" -lt 3 ]; then
      echo "==> 配置失败，15 秒后重试（第 ${attempt} 次）"
      sleep 15
    else
      echo "配置 ${slice} 三次都没成功。" >&2
      exit 1
    fi
  done
  echo "==> 编译 $slice"
  cmake --build "$build" --target yinxia_core_static --parallel "$JOBS"

  # 合并成一份档案。构建目录里除了 Catch2（只有 --tests 才有）就只有核心和它的依赖，
  # 所以「全部 .a」正好是要的清单；数量太少说明有依赖没编出来，宁可直接失败。
  local archives
  archives=$(find "$build" -name '*.a' -not -path '*/_deps/catch2-*' | sort)
  local count
  count=$(printf '%s\n' "$archives" | grep -c . || true)
  if [ "$count" -lt 6 ]; then
    echo "构建目录里只找到 $count 个静态库（预期至少 6 个：核心、curl、Mbed TLS、TagLib、SQLite、stb、spdlog）。" >&2
    exit 1
  fi
  mkdir -p "$OUT/$slice"
  # shellcheck disable=SC2086  # 这里就是要按空白拆成多个参数
  libtool -static -no_warning_for_no_symbols -o "$OUT/$slice/libyinxia_core.a" $archives
  echo "==> $slice 完成：$OUT/$slice/libyinxia_core.a（$(du -h "$OUT/$slice/libyinxia_core.a" | cut -f1)，由 $count 个档案合并）"
}

for slice in $SLICES; do
  case "$slice" in
    iphoneos) build iphoneos iphoneos arm64 ;;
    iphonesimulator) build iphonesimulator iphonesimulator "arm64;x86_64" ;;
  esac
done

if [ "$BUILD_TESTS" = ON ]; then
  # 单测只需要能在模拟器里跑；真机上没法从命令行起一个测试进程。
  echo "==> 编译模拟器切片上的核心单测"
  # 带上「接着编」：这台机器是单测第一次在 Apple 的编译器上过，默认的「错一个就停」
  # 要每轮 CI 才报出一个文件，一轮十几分钟。接着编能一次把编不过的文件都列出来
  # （最后整体仍然返回失败）。
  KEEP_GOING="-k"
  if [ "$GENERATOR" = Ninja ]; then KEEP_GOING="-k 0"; fi
  # shellcheck disable=SC2086  # KEEP_GOING 要拆成两个参数
  cmake --build "$OUT/.build/iphonesimulator" --target yinxia_core_tests --parallel "$JOBS" -- $KEEP_GOING
  # CMake 在 iOS 上会把可执行文件包成 .app，所以真正的文件在 .app 里面。
  TESTS_BIN="$OUT/.build/iphonesimulator/core/tests/yinxia_core_tests.app/yinxia_core_tests"
  echo "单测可执行文件：$TESTS_BIN"
  echo "在已启动的模拟器里这样跑（要绝对路径）：xcrun simctl spawn booted $TESTS_BIN"
fi
