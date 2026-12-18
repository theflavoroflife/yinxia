#include <catch2/catch_test_macros.hpp>

#include "db/connection.h"
#include "db/migrations.h"
#include "db/repo_library.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"
#include "util/pinyin.h"

using namespace yinxia;

TEST_CASE("pinyin search matches full pinyin, initials, mixed prefixes, traditional chars, polyphones and v/u", "[util][pinyin]") {
  // 全拼与简拼
  CHECK(util::matchesPinyinToken("笑忘书", "xiaowangshu"));
  CHECK(util::matchesPinyinToken("笑忘书", "xws"));
  CHECK(util::matchesPinyinToken("笑忘书", "xiaowang"));
  CHECK(util::matchesPinyinToken("笑忘书", "xiaowangsh"));
  CHECK(util::matchesPinyinToken("笑忘书", "xwshu"));
  CHECK(util::matchesPinyinToken("笑忘书", "wangshu"));
  CHECK(util::matchesPinyinToken("笑忘書", "xws")); // 繁体同样支持
  CHECK(util::matchesPinyinToken("王菲", "wangfei"));
  CHECK(util::matchesPinyinToken("王菲", "wf"));
  CHECK(util::matchesPinyinToken("周杰伦", "zjl"));
  CHECK(util::matchesPinyinToken("周杰伦", "zhoujielun"));
  CHECK(util::matchesPinyinToken("周杰伦", "ZJL")); // 大写输入

  // 多音字（乐=le/yue、重=zhong/chong、还=hai/huan、长=zhang/chang、绿=lv/lu）
  CHECK(util::matchesPinyinToken("飞儿乐团", "feieryuetuan"));
  CHECK(util::matchesPinyinToken("飞儿乐团", "feyt"));
  CHECK(util::matchesPinyinToken("飞儿乐团", "felt"));
  CHECK(util::matchesPinyinToken("快乐崇拜", "kuaile"));
  CHECK(util::matchesPinyinToken("重来", "chonglai"));
  CHECK(util::matchesPinyinToken("重来", "cl"));
  CHECK(util::matchesPinyinToken("还在流浪", "haizailiulang"));
  CHECK(util::matchesPinyinToken("还在流浪", "hzll"));
  CHECK(util::matchesPinyinToken("绿色", "lvse"));
  CHECK(util::matchesPinyinToken("绿色", "luse"));

  // 中英混排
  CHECK(util::matchesPinyinToken("暗涌 MTV版", "anyongmtv"));
  CHECK(util::matchesPinyinToken("暗涌 MTV版", "aymtv"));
  CHECK(util::matchesPinyinToken("Faye Wong", "faye"));

  // 负例：不跨字乱跳，不误匹配无关曲目
  CHECK_FALSE(util::matchesPinyinToken("笑忘书", "qingtian"));
  CHECK_FALSE(util::matchesPinyinToken("笑忘书", "xs")); // 跳过了中间的「忘」
  CHECK_FALSE(util::matchesPinyinToken("晴天", "wf"));

  // 跨字段多词 AND 匹配
  CHECK(util::matchesSearchFields({"笑忘书", "王菲", "寓言"}, "wf xws"));
  CHECK(util::matchesSearchFields({"笑忘书", "王菲", "寓言"}, "wangfei yuyan"));
  CHECK(util::matchesSearchFields({"笑忘书", "王菲", "寓言"}, "王菲 xws"));
  CHECK_FALSE(util::matchesSearchFields({"笑忘书", "王菲", "寓言"}, "zjl xws"));
}

TEST_CASE("SQLite track, album and artist queries support pinyin search via yx_match", "[db][pinyin]") {
  auto db = db::Database::open(":memory:");
  db::migrate(db);
  const auto rootId = db::addRoot(db, "/music", 1000);

  auto add = [&](const char* path, const char* title, const char* artist, const char* album) {
    db::ScanTrackInput in;
    in.rootId = rootId;
    in.path = path;
    in.title = title;
    in.artist = artist;
    in.album = album;
    in.albumArtist = artist;
    in.durationMs = 240000;
    in.size = 1024;
    in.mtime = 1000;
    db::upsertFromScan(db, in, 1000, "dev-1");
  };
  {
    auto txn = db.begin();
    add("01.flac", "笑忘书", "王菲", "寓言");
    add("02.flac", "晴天", "周杰伦", "叶惠美");
    add("03.flac", "还在流浪", "周杰伦", "最伟大的作品");
    txn.commit();
  }

  db::TrackFilter f1;
  f1.search = "xws";
  auto p1 = db::queryPage(db, f1, {}, 0, 50);
  REQUIRE(p1.total == 1);
  CHECK(p1.items[0].title == "笑忘书");

  db::TrackFilter f2;
  f2.search = "zjl qt";
  auto p2 = db::queryPage(db, f2, {}, 0, 50);
  REQUIRE(p2.total == 1);
  CHECK(p2.items[0].title == "晴天");

  db::TrackFilter f3;
  f3.search = "zhoujielun";
  auto p3 = db::queryPage(db, f3, {}, 0, 50);
  CHECK(p3.total == 2);

  auto albums = db::queryAlbums(db, "yhm", 0, 50);
  REQUIRE(albums.total == 1);
  CHECK(albums.items[0].album == "叶惠美");

  auto artists = db::queryArtists(db, "wf", 0, 50);
  REQUIRE(artists.total == 1);
  CHECK(artists.items[0].artist == "王菲");
}
