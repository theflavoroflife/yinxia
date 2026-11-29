// core/src/util/paths 的用例（§14.8）。三条腿：
//   1. 形式——前缀拼得对、门槛判得对、该透传的透传；
//   2. 枚举——listDirectory 在超长路径上列对目录（fs::directory_iterator 在
//      这里会静默列出当前工作目录的内容，这正是这个函数存在的理由）；
//   3. 功能——拼出来的路径真的能开。在 Windows 上，同一组调用不带前缀会
//      直接失败（这就是这个模块存在的全部理由）；在 Linux 上函数是恒等的，
//      这些用例照样过，只是不再证明什么。
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <string>
#include <system_error>
#include <vector>

#include "util/paths.h"

#ifndef YINXIA_NO_TAGLIB
#include "audio_fixture.h"
#include "meta/tag_reader.h"
#include "meta/tag_writer.h"
#endif

namespace fs = std::filesystem;
using yinxia::util::kLongPathThreshold;
using yinxia::util::listDirectory;
using yinxia::util::win32Extended;

namespace {

// 定义在下面；TempDir 的析构要用。
void removeTree(const fs::path& dir);

// 各测试文件自己有一份几乎一样的 TempDir；再抽一个共享头只会让 include 关系
// 变复杂（非 FFI 的用例不想背上 ffi_test_util.h 里的 db 头）。
struct TempDir {
  fs::path path;
  static int next() {
    static int counter = 0;
    return counter++;
  }
  TempDir() {
    path = fs::temp_directory_path() /
           ("yinxia-paths-" + std::to_string(next()) + "-" +
            std::to_string(reinterpret_cast<uintptr_t>(this)));
    // 上次运行崩掉的话这里可能留着 >260 的树，remove_all 会挂——用 removeTree。
    removeTree(path);
    std::error_code ec;
    fs::create_directories(path, ec);
  }
  TempDir(const TempDir&) = delete;
  TempDir& operator=(const TempDir&) = delete;
  ~TempDir() { removeTree(path); }
};

// 5 段 × 60 字符。叠在任何真实临时目录后面都稳超 kLongPathThreshold，
// 每段又远低于单个组件的字节上限（fs_name 的 200）。
std::vector<fs::path> deepLevelsUnder(const fs::path& base) {
  std::vector<fs::path> levels;
  fs::path cur = base;
  for (char c = 'a'; c <= 'e'; ++c) {
    cur /= std::string(60, c);
    levels.push_back(cur);
  }
  return levels;
}

// 递归删掉目录树。fs::remove_all 一律不碰：libstdc++（MinGW）的它对含
// >260 路径的树会死循环（哪怕树根本身是短的）；枚举也不能用
// fs::directory_iterator（超长前缀路径会静默枚举 CWD），走 listDirectory，
// 删除用 win32Extended 包一层——单文件操作在任何长度的前缀形式上都是好的。
void removeTree(const fs::path& dir) {
  std::error_code ec;
  for (const auto& entry : listDirectory(dir, ec)) {
    const fs::path child = dir / entry.name;
    if (entry.isDirectory) {
      removeTree(child);
    } else {
      fs::remove(win32Extended(child), ec);
    }
  }
  fs::remove(win32Extended(dir), ec);
}

} // namespace

TEST_CASE("relative and empty paths come back unchanged", "[util][paths]") {
  CHECK(win32Extended(fs::path()).empty());
  CHECK(win32Extended(fs::path("a/b.flac")) == fs::path("a/b.flac"));
  // `\\?\` 只收绝对路径；相对路径交还给调用方，这一层不替它选基准目录。
  CHECK(win32Extended(fs::path(std::string(300, 'x') + ".flac")) ==
        fs::path(std::string(300, 'x') + ".flac"));
}

#ifdef _WIN32

TEST_CASE("short absolute paths come back unchanged", "[util][paths]") {
  const fs::path p = fs::path(L"C:\\music\\a.flac");
  CHECK(win32Extended(p) == p);
}

TEST_CASE("the threshold counts utf-16 units, not utf-8 bytes", "[util][paths]") {
  // 130 个汉字 = 130 个码元、390 个 UTF-8 字节。按字节算它"超长"，按码元
  // （MAX_PATH 的口径）算没有——所以不该加前缀。
  const fs::path shortUnits = fs::path(L"C:\\") / std::wstring(130, L'\u4e00');
  CHECK(shortUnits.native().size() <= kLongPathThreshold);
  CHECK(win32Extended(shortUnits) == shortUnits);

  // 250 个汉字则两头都超，必须加前缀。
  const fs::path longUnits = fs::path(L"D:\\") / std::wstring(250, L'\u4e00');
  CHECK(win32Extended(longUnits).native().rfind(L"\\\\?\\D:\\", 0) == 0);
}

TEST_CASE("long drive paths get the prefix and lose forward slashes", "[util][paths]") {
  // 正斜杠混进去也得处理：内核对带前缀的路径不做规范化，`\\?\C:/a` 直接送
  // CreateFileW 是打不开的。
  std::wstring deep = L"C:/";
  for (int i = 0; i < 20; ++i) deep += L"aaaaaaaaaaaaaaaaaaaa/";
  deep += L"x.flac";
  const auto out = win32Extended(fs::path(deep));
  CHECK(out.native().rfind(L"\\\\?\\C:\\", 0) == 0);
  CHECK(out.native().find(L'/') == std::wstring::npos);
}

TEST_CASE("dot segments are resolved before prefixing", "[util][paths]") {
  std::wstring deep = L"C:\\";
  for (int i = 0; i < 20; ++i) deep += L"aaaaaaaaaaaaaaaaaaaa\\";
  deep += L"b\\..\\x.flac";
  const auto out = win32Extended(fs::path(deep));
  CHECK(out.native().rfind(L"\\\\?\\C:\\", 0) == 0);
  CHECK(out.native().find(L"..") == std::wstring::npos);
  CHECK(out.native().rfind(L"x.flac") == out.native().size() - 6);
}

TEST_CASE("already prefixed and device paths pass through", "[util][paths]") {
  const fs::path prefixed = fs::path(L"\\\\?\\C:\\whatever\\x.flac");
  CHECK(win32Extended(prefixed) == prefixed);
  const fs::path device = fs::path(L"\\\\.\\PhysicalDrive0");
  CHECK(win32Extended(device) == device);
}

TEST_CASE("unc paths convert only when long", "[util][paths]") {
  const fs::path shortUnc = fs::path(L"\\\\srv\\share\\a.flac");
  CHECK(win32Extended(shortUnc) == shortUnc);

  std::wstring longUnc = L"\\\\srv\\share\\";
  for (int i = 0; i < 20; ++i) longUnc += L"aaaaaaaaaaaaaaaaaaaa\\";
  longUnc += L"x.flac";
  // `\\server\share\...` → `\\?\UNC\server\share\...`（开头两个反斜杠换成
  // `\\?\UNC\`，净增一个前缀）。
  const auto out = win32Extended(fs::path(longUnc));
  CHECK(out.native().rfind(L"\\\\?\\UNC\\srv\\share\\", 0) == 0);
  CHECK(out.native().find(L'/') == std::wstring::npos);
}

#endif // _WIN32

TEST_CASE("listDirectory enumerates deep prefixed paths correctly", "[util][paths]") {
  // 回归用例：libstdc++（MinGW）的 fs::directory_iterator 对超过 ~260 码元的
  // 前缀路径不报错，而是静默列出**当前工作目录**的内容（实测 ≤232 正常、
  // ≥293 全错、ec 报"成功"）。listDirectory 走原生 FindFirstFileW，超长也
  // 必须列对这个目录自己的内容。
  TempDir dir;
  const auto levels = deepLevelsUnder(dir.path);
  const fs::path deep = levels.back();
  const fs::path file = deep / "song.flac";
  const fs::path nested = deep / std::string(30, 'z');

  std::error_code ec;
  REQUIRE(yinxia::util::createDirs(nested, ec));
  {
    std::ofstream out(win32Extended(file), std::ios::binary);
    REQUIRE(out);
    out << "yinxia";
  }

  std::error_code listEc;
  const auto entries = listDirectory(deep, listEc);
  REQUIRE(!listEc);
  REQUIRE(entries.size() == 2);
  std::vector<std::string> names;
  for (const auto& e : entries) names.push_back(e.name.string());
  std::sort(names.begin(), names.end());
  REQUIRE(names[0] == "song.flac");
  REQUIRE(names[1] == std::string(30, 'z'));
  for (const auto& e : entries) {
    if (e.name.string() == "song.flac") CHECK_FALSE(e.isDirectory);
    if (e.name.string() == std::string(30, 'z')) CHECK(e.isDirectory);
  }

  // 目录不存在时必须**报错**而不是列别的东西——这正是坏掉时的症状。
  std::error_code missingEc;
  const auto bad = listDirectory(deep / "no-such-dir", missingEc);
  CHECK(missingEc);
  CHECK(bad.empty());

  removeTree(dir.path);
}

TEST_CASE("files survive a round trip through extended paths", "[util][paths]") {
  TempDir dir;
  const auto levels = deepLevelsUnder(dir.path);
  const fs::path deep = levels.back();
  const fs::path file = deep / "song.flac";

  std::error_code ec;
  REQUIRE(yinxia::util::createDirs(deep, ec));
  REQUIRE(!ec);
  {
    std::ofstream out(win32Extended(file), std::ios::binary);
    REQUIRE(out);
    out << "yinxia";
  }
  REQUIRE(fs::exists(win32Extended(file), ec));
  CHECK(fs::file_size(win32Extended(file), ec) == 6);

  std::string got(6, '\0');
  {
    std::ifstream in(win32Extended(file), std::ios::binary);
    REQUIRE(in);
    in.read(got.data(), static_cast<std::streamsize>(got.size()));
  }
  CHECK(got == "yinxia");

  const fs::path renamed = deep / "song (2).flac";
  fs::rename(win32Extended(file), win32Extended(renamed), ec);
  REQUIRE(!ec);
  CHECK_FALSE(fs::exists(win32Extended(file), ec));
  CHECK(fs::exists(win32Extended(renamed), ec));

  fs::remove(win32Extended(renamed), ec);
  REQUIRE(!ec);
  CHECK_FALSE(fs::exists(win32Extended(renamed), ec));

  // 从 TempDir 的根清：只删最深层的话，中间那几段嵌套还在，且 >260 的树
  // 留给任何形式的"整树删除"都是坑（TempDir 析构走的就是这条路）。
  removeTree(dir.path);
}

#ifndef YINXIA_NO_TAGLIB

TEST_CASE("taglib reads and writes through long paths", "[util][paths]") {
  TempDir dir;
  const auto levels = deepLevelsUnder(dir.path);
  const fs::path deep = levels.back();
  const fs::path file = deep / "tagged.wav";

  // WAV 先在浅处造好再搬进去：fixture 里 ofstream 是普通形式开的，在 Windows
  // 上直接写 >260 的路径会失败——被测的是 tag_reader/tag_writer 的包装，
  // 不是 fixture。
  const fs::path staging = dir.path / "stage.wav";
  yxtest::writeWav(staging);
  std::error_code ec;
  REQUIRE(yinxia::util::createDirs(deep, ec));
  REQUIRE(!ec);
  fs::copy_file(win32Extended(staging), win32Extended(file), ec);
  REQUIRE(!ec);

  // 写：tag_writer 现在按长路径形式把路径交给 TagLib（其文件层是
  // CreateFileW，前缀原样通过）。写不进去这条用例在 Windows 上会直接红。
  yinxia::meta::TagEdit edit;
  edit.title = "long path";
  edit.artist = "音匣";
  const auto written = yinxia::meta::writeTags(file, edit);
  INFO(written.errorMessage);
  CHECK(written.outcome == yinxia::meta::WriteOutcome::Written);

  // 读：同一套包装的另一半。
  auto tags = yinxia::meta::readTags(file);
  REQUIRE(tags.has_value());
  CHECK(*tags->title == "long path");
  CHECK(*tags->artist == "音匣");

  // 同上：从根清，别把 >260 的树留给任何整树删除。
  removeTree(dir.path);
}

#endif // YINXIA_NO_TAGLIB
