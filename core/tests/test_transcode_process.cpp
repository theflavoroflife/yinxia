// 子进程启动（core/src/transcode/process.h）。
//
// 这一层的 bug 有两种：一种立刻就能看见（进程没起来），另一种只在特定路径上
// 出现——带空格的目录、结尾是反斜杠的目录、中文名。后一种在开发机上几乎永远
// 碰不到，所以这里专门拿 Windows 的引号规则开刀。
#include <catch2/catch_test_macros.hpp>

#include <string>
#include <vector>

#include "transcode/process.h"

using namespace yinxia::transcode;

TEST_CASE("a missing executable reports not launched", "[transcode][process]") {
  // 和"进程跑了但失败了"必须区分开：前者按 §2.3 是退出码 4（ffmpeg 未找到），
  // 后者才是转换失败。
  auto r = runProcess("Z:/definitely/not/here/nope.exe", {"--version"});
  CHECK_FALSE(r.launched);
  CHECK_FALSE(r.ok());
}

#ifdef _WIN32

TEST_CASE("plain arguments are not quoted", "[transcode][process]") {
  CHECK(quoteWindowsArg("-i") == "-i");
  CHECK(quoteWindowsArg("D:/Music/a.flac") == "D:/Music/a.flac");
}

TEST_CASE("arguments with spaces get quoted", "[transcode][process]") {
  CHECK(quoteWindowsArg("D:/My Music/a.flac") == "\"D:/My Music/a.flac\"");
}

TEST_CASE("an empty argument survives as an empty pair of quotes",
          "[transcode][process]") {
  // 不加引号的话这个参数会整个消失，后面所有参数的位置都错一位。
  CHECK(quoteWindowsArg("") == "\"\"");
}

TEST_CASE("a trailing backslash is doubled before the closing quote",
          "[transcode][process]") {
  // 这是最容易写错的一条：`D:\My Music\` 加完引号变成 `"D:\My Music\"`，
  // 收尾的引号被反斜杠转义掉，于是后面所有参数都被卷进这一个参数里。
  CHECK(quoteWindowsArg("D:\\My Music\\") == "\"D:\\My Music\\\\\"");
  // 没有引号包裹的情况下，反斜杠不需要翻倍。
  CHECK(quoteWindowsArg("D:\\Music\\") == "D:\\Music\\");
}

TEST_CASE("embedded quotes are escaped", "[transcode][process]") {
  CHECK(quoteWindowsArg("a\"b") == "\"a\\\"b\"");
  // 引号前的反斜杠要翻倍，再加一个转义引号本身。
  CHECK(quoteWindowsArg("a\\\"b") == "\"a\\\\\\\"b\"");
}

TEST_CASE("the real shell round trips a quoted path", "[transcode][process]") {
  // 上面几条钉的是字符串形状，这条钉的是"真的能用"：让 cmd 把一个带空格的
  // 参数原样回显出来。cmd 的 argv 解析和 MSVC 运行时的不完全一样，但对
  // 带空格的普通路径这一类是一致的，而这正是实际会遇到的情况。
  auto r = runProcess("C:/Windows/System32/cmd.exe", {"/c", "echo", "D:/My Music/a.flac"});
  if (!r.launched) return; // 不在标准 Windows 上就跳过
  CHECK(r.exitCode == 0);
  CHECK(r.out.find("D:/My Music/a.flac") != std::string::npos);
}

TEST_CASE("stdout and stderr come back separately", "[transcode][process]") {
  // stdout 上跑的是 NDJSON，ffmpeg 的报错混进去就会产生非 JSON 行
  // （transcode.md §3 明确禁止）。
  auto r = runProcess("C:/Windows/System32/cmd.exe", {"/c", "echo out& echo err 1>&2"});
  if (!r.launched) return;
  CHECK(r.out.find("out") != std::string::npos);
  CHECK(r.err.find("err") != std::string::npos);
  CHECK(r.out.find("err") == std::string::npos);
}

TEST_CASE("a nonzero exit code comes through", "[transcode][process]") {
  auto r = runProcess("C:/Windows/System32/cmd.exe", {"/c", "exit", "3"});
  if (!r.launched) return;
  CHECK(r.launched);
  CHECK(r.exitCode == 3);
  CHECK_FALSE(r.ok());
}

TEST_CASE("a lot of output does not deadlock", "[transcode][process]") {
  // 单线程轮流读两个管道时，子进程写满 stderr 缓冲区而我们还阻塞在 stdout 上，
  // 两边就一起停住。这条用例跑超时就是那个 bug 回来了。
  auto r = runProcess("C:/Windows/System32/cmd.exe",
                      {"/c", "for /l %i in (1,1,2000) do @echo 0123456789012345678901234567890123456789"});
  if (!r.launched) return;
  CHECK(r.exitCode == 0);
  CHECK(r.out.size() > 50000);
}

#else

TEST_CASE("stdout and stderr come back separately", "[transcode][process]") {
  auto r = runProcess("/bin/sh", {"-c", "echo out; echo err 1>&2"});
  if (!r.launched) return;
  CHECK(r.out.find("out") != std::string::npos);
  CHECK(r.err.find("err") != std::string::npos);
  CHECK(r.out.find("err") == std::string::npos);
}

TEST_CASE("a nonzero exit code comes through", "[transcode][process]") {
  auto r = runProcess("/bin/sh", {"-c", "exit 3"});
  if (!r.launched) return;
  CHECK(r.exitCode == 3);
  CHECK_FALSE(r.ok());
}

TEST_CASE("a lot of output does not deadlock", "[transcode][process]") {
  auto r = runProcess("/bin/sh", {"-c", "i=0; while [ $i -lt 2000 ]; do echo 0123456789012345678901234567890123456789; i=$((i+1)); done"});
  if (!r.launched) return;
  CHECK(r.exitCode == 0);
  CHECK(r.out.size() > 50000);
}

#endif
