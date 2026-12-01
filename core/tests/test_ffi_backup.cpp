// FFI 层的 backup.export / backup.import（FR-6.5）：走 yx_call 验两件事——
// handler 在 dispatch() 的锁里不再加锁（首版加过，一调就死锁），以及两头的 JSON
// 形状。合并规则在 test_backup.cpp。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "ffi_test_util.h"

#include <string>

using namespace yxtest;

TEST_CASE("backup.export / backup.import round-trip through yx_call", "[ffi][backup]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  data(ctx.ptr, "playlist.create", json{{"name", "Road"}}.dump());

  auto backup = data(ctx.ptr, "backup.export");
  REQUIRE(backup["format"] == "yinxia-backup");
  CHECK(backup["playlists"].size() == 1);
  CHECK(backup["deviceId"].is_string());
  CHECK(backup["exportedAt"].is_number());

  // 再导进同一个库：全是 duplicate，不多出歌单。
  auto report = data(ctx.ptr, "backup.import", json{{"backup", backup}}.dump());
  CHECK(report["playlists"] == 1);
  CHECK(report["duplicate"] == 1);
  CHECK(report["applied"] == 0);
  auto lists = data(ctx.ptr, "playlist.list");
  CHECK(lists["items"].size() == 1);

  CHECK(errorCode(ctx.ptr, "backup.import", json{{"backup", "nope"}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "backup.import",
                  json{{"backup", {{"format", "other"}}}}.dump()) == "invalid_arg");
}
