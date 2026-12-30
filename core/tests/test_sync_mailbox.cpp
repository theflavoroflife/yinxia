// 覆盖 core/src/sync/mailbox.h（design.md §19.10.5 / §19.10.6 / §19.10.8）和它对应的
// FFI（handlers_mailbox.h）：
//   1) 分段 build → ingest 往返；重复 ingest 幂等；游标之前的行跳过；
//   2) 快照 + 之后的分段 ≡ 从头收全部分段；
//   3) 仅本机歌单不进任何文件，detach 照发；残行（没有曲目 hint 的收藏等）不发布；
//   4) 整批回滚：有 failed 时游标不动、什么都不落；
//   5) 密钥不对 / 字节被改 / 作者或文件名对不上 → CryptoError；头不对 → invalid_arg；
//   6) device.yxs / cursors.yxs 的封装与核对；
//   7) 发布进度、对端台账、换设备 id；
//   8) FFI 走 base64 往返，错误码 tampered / invalid_arg，sync.status 的新字段。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "ffi_test_util.h"

#include <algorithm>
#include <chrono>
#include <optional>
#include <stdexcept>
#include <string>
#include <vector>

#include "db/migrations.h"
#include "db/repo_changelog.h"
#include "db/repo_favorites.h"
#include "db/repo_history.h"
#include "db/repo_meta.h"
#include "db/repo_playlists.h"
#include "db/repo_tracks.h"
#include "db/track_identity.h"
#include "sync/crypto.h"
#include "sync/mailbox.h"
#include "sync/pull.h"
#include "util/base64.h"

using yinxia::Json;
using namespace yinxia::db;
using namespace yinxia::sync;
using namespace yxtest;

namespace {

Database freshDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
  return db;
}

std::string addTrack(Database& db, const std::string& title) {
  ScanTrackInput in;
  in.rootId = "r1";
  in.path = title + ".flac";
  in.title = title;
  in.artist = "Artist";
  in.album = "Album";
  in.albumArtist = "Artist";
  in.durationMs = 180'000;
  in.size = 10;
  in.mtime = 10;
  auto txn = db.begin();
  auto id = upsertFromScan(db, in, 1, "dev-seed");
  txn.commit();
  return id;
}

int64_t count(Database& db, const std::string& sql) {
  auto st = db.prepare(sql);
  st.step();
  return st.columnInt64(0);
}

int64_t peerSeq(Database& db, const std::string& deviceId) {
  auto st = db.prepare("SELECT last_seq FROM sync_peers WHERE device_id = ?");
  st.bindText(1, deviceId);
  if (!st.step()) return -1;
  return st.columnInt64(0);
}

SyncKey testKey() {
  SyncKey k{};
  for (size_t i = 0; i < k.size(); ++i) k[i] = static_cast<unsigned char>(i * 7 + 3);
  return k;
}

Mailbox mailboxFor(const std::string& deviceId) {
  Mailbox mb;
  mb.key = testKey();
  mb.libraryId = "lib-1";
  mb.deviceId = deviceId;
  mb.appVersion = "0.2.0";
  return mb;
}

// 像 handlers_playback.cpp 那样写历史 / 进度并记一条同步行（这里不经过 FFI）。
void logHistory(Database& db, const std::string& trackId, int64_t playedAt) {
  auto ref = trackRefOf(db, trackId);
  auto id = appendHistory(db, std::string_view(trackId), std::nullopt, playedAt, 0, "dev-a");
  Json payload{{"trackId", trackId},
               {"trackRef", ref ? Json(*ref) : Json(nullptr)},
               {"playedAt", playedAt},
               {"positionMs", 0}};
  if (auto hint = trackHintOf(db, trackId)) payload["track"] = *hint;
  append(db, std::string(kEntityHistory), "h-" + std::to_string(id), ChangeOp::kUpsert, playedAt,
         playedAt, "dev-a", payload);
}

void logPlayState(Database& db, const std::string& trackId, int64_t positionMs, int64_t now) {
  auto ref = trackRefOf(db, trackId);
  savePlayState(db, trackId, positionMs, now, "dev-a");
  Json payload{{"trackId", trackId}, {"trackRef", ref ? Json(*ref) : Json(nullptr)},
               {"positionMs", positionMs}};
  if (auto hint = trackHintOf(db, trackId)) payload["track"] = *hint;
  append(db, std::string(kEntityPlayState), ref ? *ref : "track-" + trackId, ChangeOp::kUpsert, now,
         now, "dev-a", payload);
}

std::string openPlaintext(const Mailbox& mb,
                          const std::string& author,
                          const std::string& name,
                          const std::string& data) {
  return open(mb.key, fileAad(mb.libraryId, author, name), data);
}

// 手工造一份分段（绕过 buildSegment，为了塞进它一定会过滤掉的坏行）。
std::string craftSegment(const Mailbox& mb,
                         const std::string& author,
                         const std::string& name,
                         int64_t from,
                         int64_t to,
                         const Json& headerOverrides,
                         const std::vector<Json>& rows) {
  Json header{{"kind", "segment"}, {"author", author}, {"from", from}, {"to", to},
              {"createdAt", 1}, {"app", "test"}, {"schema", kMailboxSchema}};
  for (auto it = headerOverrides.begin(); it != headerOverrides.end(); ++it) header[it.key()] = it.value();
  std::string plain = header.dump() + "\n";
  for (const auto& r : rows) plain += r.dump() + "\n";
  return seal(mb.key, fileAad(mb.libraryId, author, name), plain);
}

Json playlistRow(const std::string& id, int64_t seq, const std::string& name) {
  return Json{{"seq", seq},
              {"entity", "playlists"},
              {"entityId", id},
              {"op", "upsert"},
              {"rev", 0},
              {"updatedAt", 1000 + seq},
              {"deviceId", "dev-a"},
              {"payload", {{"id", id}, {"name", name}, {"sortKey", "A0"}, {"createdAt", 1000}}}};
}

// 一份可比较的「用户资料状态」：歌单（id / 名字 / 条目曲目名）、收藏的曲目名、历史条数。
std::string describe(Database& db) {
  std::vector<std::string> lines;
  {
    auto st = db.prepare(
        "SELECT id, name, sort_key, local_only, deleted_at FROM playlists ORDER BY id");
    while (st.step()) {
      if (!st.columnIsNull(4)) continue; // 删掉的歌单用户看不见，不比
      std::string line = "playlist:" + st.columnText(0) + ":" + st.columnText(1) + ":" +
                         st.columnText(2) + ":local=" + std::to_string(st.columnInt64(3)) +
                         ":deleted=" + (st.columnIsNull(4) ? "0" : "1");
      auto items = db.prepare(
          "SELECT t.title FROM playlist_items i LEFT JOIN tracks t ON t.id = i.track_id "
          "WHERE i.playlist_id = ? AND i.deleted_at IS NULL ORDER BY i.sort_key");
      items.bindText(1, st.columnText(0));
      while (items.step()) line += "|" + items.columnText(0);
      lines.push_back(line);
    }
  }
  {
    auto st = db.prepare(
        "SELECT t.title FROM favorites f JOIN tracks t ON t.id = f.track_id "
        "WHERE f.deleted_at IS NULL ORDER BY t.title");
    while (st.step()) lines.push_back("fav:" + st.columnText(0));
  }
  lines.push_back("history:" + std::to_string(count(db, "SELECT COUNT(*) FROM play_history")));
  {
    auto st = db.prepare(
        "SELECT t.title, p.position_ms FROM play_state p JOIN tracks t ON t.id = p.track_id "
        "ORDER BY t.title");
    while (st.step()) {
      lines.push_back("state:" + st.columnText(0) + "=" + std::to_string(st.columnInt64(1)));
    }
  }
  std::sort(lines.begin(), lines.end());
  std::string out;
  for (const auto& l : lines) out += l + "\n";
  return out;
}

} // namespace

TEST_CASE("mailbox: segments round trip, re-ingest is idempotent and honors the peer cursor",
          "[sync][mailbox]") {
  auto a = freshDb();
  auto b = freshDb();
  auto song = addTrack(a, "Song");
  auto other = addTrack(a, "Other");
  addTrack(b, "Song");
  addTrack(b, "Other");
  const Mailbox ma = mailboxFor("dev-a");
  const Mailbox mbx = mailboxFor("dev-b");

  std::string playlist;
  {
    auto txn = a.begin();
    addFavorite(a, song, trackRefOf(a, song), 1000, "dev-a");
    playlist = createPlaylist(a, "Mix", "A0", 1100, "dev-a");
    addItem(a, playlist, song, trackRefOf(a, song), "A0", 1200, "dev-a");
    addItem(a, playlist, other, trackRefOf(a, other), "A1", 1300, "dev-a");
    logHistory(a, song, 1400);
    logPlayState(a, song, 42'000, 1500);
    txn.commit();
  }

  auto seg = buildSegment(a, ma, 0, kSegmentDefault);
  REQUIRE(seg.count == 6); // 两个 tracks 行不是同步实体
  CHECK(seg.from == seg.to - 5);
  CHECK(seg.name == segmentName(seg.from, seg.to));
  CHECK(seg.data.size() > kYxsHeaderLen + kYxsTagLen);
  CHECK_FALSE(seg.data.empty());

  auto result = ingest(b, mbx, "dev-a", seg.name, seg.data);
  CHECK(result.total == 6);
  CHECK(result.skipped == 0);
  CHECK(result.report.applied == 6);
  CHECK(result.report.failed == 0);
  CHECK(result.from == seg.from);
  CHECK(result.to == seg.to);
  CHECK(peerSeq(b, "dev-a") == seg.to);
  REQUIRE(getPlaylistById(b, playlist).has_value());
  CHECK(listItems(b, playlist).size() == 2);
  REQUIRE(isFavorite(b, [&] {
    auto st = b.prepare("SELECT id FROM tracks WHERE title = 'Song'");
    st.step();
    return st.columnText(0);
  }()));
  CHECK(count(b, "SELECT COUNT(*) FROM play_history") == 1);
  CHECK(describe(a) == describe(b));

  // 同一份再来：全部跳过，什么都不改。
  auto again = ingest(b, mbx, "dev-a", seg.name, seg.data);
  CHECK(again.skipped == 6);
  CHECK(again.report.applied + again.report.stale + again.report.duplicate +
            again.report.unresolved + again.report.failed ==
        0);
  CHECK(peerSeq(b, "dev-a") == seg.to);

  // a 上再有改动：只发游标之后的。
  {
    auto txn = a.begin();
    renamePlaylist(a, playlist, "Road trip", 2000, "dev-a");
    txn.commit();
  }
  auto empty = buildSegment(a, ma, latestSeq(a), kSegmentDefault);
  CHECK(empty.count == 0);
  CHECK(empty.name.empty());
  auto next = buildSegment(a, ma, seg.to, kSegmentDefault);
  REQUIRE(next.count == 1);
  CHECK(next.from > seg.to);
  auto third = ingest(b, mbx, "dev-a", next.name, next.data);
  CHECK(third.report.applied == 1);
  CHECK(peerSeq(b, "dev-a") == next.to);
  CHECK(getPlaylistById(b, playlist)->name == "Road trip");
  CHECK(describe(a) == describe(b));

  // limit 截断；排除实体；不认识的名字拒绝。
  CHECK(buildSegment(a, ma, 0, 2).count == 2);
  auto noHistory = buildSegment(a, ma, 0, kSegmentDefault, {"history"});
  CHECK(noHistory.count == latestSeq(a) - 2 /* tracks */ - 1 /* history */);
  try {
    buildSegment(a, ma, 0, kSegmentDefault, {"tracks"});
    FAIL("unknown entities must be rejected");
  } catch (const std::invalid_argument& e) {
    CHECK(std::string(e.what()).find("unknown sync entity") != std::string::npos);
  }
  try {
    buildSegment(a, ma, 0, kSegmentMax + 1);
    FAIL("limit above the maximum must be rejected");
  } catch (const std::invalid_argument&) {
  }
  try {
    buildSegment(a, ma, -1, kSegmentDefault);
    FAIL("negative afterSeq must be rejected");
  } catch (const std::invalid_argument&) {
  }
}

TEST_CASE("mailbox: a snapshot plus later segments equals receiving every segment",
          "[sync][mailbox]") {
  auto a = freshDb();
  auto song = addTrack(a, "Song");
  auto other = addTrack(a, "Other");
  const Mailbox ma = mailboxFor("dev-a");
  // 时间戳用真实量级：快照会丢掉 180 天前的删除。
  const int64_t base = std::chrono::duration_cast<std::chrono::milliseconds>(
                           std::chrono::system_clock::now().time_since_epoch())
                           .count() -
                       3'600'000;
  std::string playlist;
  std::string gone;
  std::string ancient;
  {
    auto txn = a.begin();
    playlist = createPlaylist(a, "Mix", "A0", base + 100, "dev-a");
    addItem(a, playlist, song, trackRefOf(a, song), "A0", base + 200, "dev-a");
    addItem(a, playlist, other, trackRefOf(a, other), "A1", base + 300, "dev-a");
    // 歌单「最后一次出现」的行比条目的晚：快照必须仍然把歌单排在条目前面。
    renamePlaylist(a, playlist, "Road trip", base + 400, "dev-a");
    addFavorite(a, song, trackRefOf(a, song), base + 500, "dev-a");
    addFavorite(a, other, trackRefOf(a, other), base + 600, "dev-a");
    removeFavorite(a, other, base + 700, "dev-a");
    gone = createPlaylist(a, "Gone", "B0", base + 800, "dev-a");
    addItem(a, gone, song, trackRefOf(a, song), "A0", base + 900, "dev-a");
    deletePlaylist(a, gone, base + 1000, "dev-a");
    // 删了很久的歌单：整份不进快照（新设备没必要再删一遍）。
    ancient = createPlaylist(a, "Ancient", "C0", base - 200LL * 24 * 3600 * 1000, "dev-a");
    deletePlaylist(a, ancient, base - 199LL * 24 * 3600 * 1000, "dev-a");
    logHistory(a, song, base + 1100);
    logPlayState(a, song, 5'000, base + 1200);
    txn.commit();
  }
  const int64_t upTo = latestSeq(a);

  auto snap = buildSnapshot(a, ma, upTo);
  // 最终状态：歌单 1 + 条目 2 + 收藏 2（一首加、一首删）+ 删除的歌单 1 + 历史 1 + 进度 1。
  // 「Gone」的条目不进快照（它的歌单已经删了，接收方会报 playlist not found）；
  // 「Ancient」的删除太久，歌单和删除一起不进。
  CHECK(snap.count == 8);
  CHECK(snap.name == snapshotName(upTo));
  const auto plain = openPlaintext(ma, "dev-a", snap.name, snap.data);
  CHECK(plain.find("\"Road trip\"") != std::string::npos);
  // 「Gone」自己的 delete 行带着名字（接收方要靠它落墓碑），但它下面那条条目不能在。
  CHECK(plain.find("\"playlistId\":\"" + gone + "\"") == std::string::npos);
  CHECK(plain.find("Ancient") == std::string::npos);
  // 歌单排在条目前面。
  CHECK(plain.find("\"entity\":\"playlists\"") < plain.find("\"entity\":\"playlist_items\""));

  // 新设备 b1 只收快照；b2 从头收全部分段。两者的最终状态必须一致。
  auto b1 = freshDb();
  addTrack(b1, "Song");
  addTrack(b1, "Other");
  auto b2 = freshDb();
  addTrack(b2, "Song");
  addTrack(b2, "Other");
  const Mailbox receiver = mailboxFor("dev-b");
  auto fromSnap = ingest(b1, receiver, "dev-a", snap.name, snap.data);
  CHECK(fromSnap.report.applied == 8);
  CHECK(fromSnap.report.failed == 0);
  CHECK(peerSeq(b1, "dev-a") == upTo);
  REQUIRE(getPlaylistById(b1, gone).has_value()); // 墓碑
  CHECK(getPlaylistById(b1, gone)->deletedAt.has_value());
  CHECK_FALSE(getPlaylistById(b1, ancient).has_value());

  int64_t cursor = 0;
  int64_t segments = 0;
  while (true) {
    auto seg = buildSegment(a, ma, cursor, 3);
    if (seg.count == 0) break;
    auto r = ingest(b2, receiver, "dev-a", seg.name, seg.data);
    REQUIRE(r.report.failed == 0);
    cursor = seg.to;
    ++segments;
  }
  CHECK(segments >= 3);
  REQUIRE(describe(b1) == describe(b2));
  CHECK(describe(b1) == describe(a));
  CHECK(peerSeq(b2, "dev-a") == upTo);

  // 之后 a 再改：两边各收下一段，仍然一致。
  {
    auto txn = a.begin();
    addItem(a, playlist, other, trackRefOf(a, other), "A2", base + 2000, "dev-a");
    removeFavorite(a, song, base + 2100, "dev-a");
    logHistory(a, other, base + 2200);
    txn.commit();
  }
  auto tail = buildSegment(a, ma, upTo, kSegmentDefault);
  REQUIRE(tail.count == 3);
  REQUIRE(ingest(b1, receiver, "dev-a", tail.name, tail.data).report.applied == 3);
  REQUIRE(ingest(b2, receiver, "dev-a", tail.name, tail.data).report.applied == 3);
  CHECK(describe(b1) == describe(b2));
  CHECK(describe(b1) == describe(a));
}

TEST_CASE("mailbox: local only playlists never leave the device and detach still travels",
          "[sync][mailbox]") {
  auto a = freshDb();
  auto b = freshDb();
  auto song = addTrack(a, "Song");
  addTrack(b, "Song");
  const Mailbox ma = mailboxFor("dev-a");
  std::string synced;
  std::string privateId;
  {
    auto txn = a.begin();
    synced = createPlaylist(a, "Mix", "A0", 1000, "dev-a");
    addItem(a, synced, song, trackRefOf(a, song), "A0", 1100, "dev-a");
    privateId = createPlaylist(a, "Secret", "B0", 1200, "dev-a", /*localOnly=*/true);
    addItem(a, privateId, song, trackRefOf(a, song), "A0", 1300, "dev-a");
    txn.commit();
  }
  auto first = buildSegment(a, ma, 0, kSegmentDefault);
  REQUIRE(first.count == 2);
  CHECK(openPlaintext(ma, "dev-a", first.name, first.data).find("Secret") == std::string::npos);
  REQUIRE(ingest(b, mailboxFor("dev-b"), "dev-a", first.name, first.data).report.applied == 2);
  CHECK_FALSE(getPlaylistById(b, privateId).has_value());

  // 同步中的歌单改成仅本机：之后它的改动不进任何文件，但 detach 要发出去。
  {
    auto txn = a.begin();
    setPlaylistLocalOnly(a, synced, true, 2000, "dev-a");
    renamePlaylist(a, synced, "Renamed in private", 2100, "dev-a");
    txn.commit();
  }
  auto detach = buildSegment(a, ma, first.to, kSegmentDefault);
  REQUIRE(detach.count == 1);
  REQUIRE(ingest(b, mailboxFor("dev-b"), "dev-a", detach.name, detach.data).report.applied == 1);
  auto onB = getPlaylistById(b, synced);
  REQUIRE(onB.has_value());
  CHECK(onB->localOnly);
  CHECK(onB->name == "Mix");
  CHECK(openPlaintext(ma, "dev-a", detach.name, detach.data).find("Renamed in private") ==
        std::string::npos);

  // 快照同样不带仅本机歌单，但带着 detach。
  auto snap = buildSnapshot(a, ma, latestSeq(a));
  auto plain = openPlaintext(ma, "dev-a", snap.name, snap.data);
  CHECK(plain.find("Secret") == std::string::npos);
  CHECK(plain.find("Renamed in private") == std::string::npos);
  CHECK(plain.find("\"detach\"") != std::string::npos);
  auto c = freshDb();
  addTrack(c, "Song");
  REQUIRE(ingest(c, mailboxFor("dev-c"), "dev-a", snap.name, snap.data).report.failed == 0);
  CHECK_FALSE(getPlaylistById(c, privateId).has_value());

  // 老库里才有的残行：没有曲目 hint 的收藏。分段和快照都不带它，别的行照发。
  {
    auto txn = a.begin();
    append(a, std::string(kEntityFavorites), "legacy-track", ChangeOp::kUpsert, 1, 2200, "dev-a",
           Json{{"trackRef", "fp:x"}, {"addedAt", 2200}});
    addFavorite(a, song, trackRefOf(a, song), 2300, "dev-a");
    txn.commit();
  }
  auto after = buildSegment(a, ma, detach.to, kSegmentDefault);
  REQUIRE(after.count == 1);
  CHECK(openPlaintext(ma, "dev-a", after.name, after.data).find("legacy-track") == std::string::npos);
  // 残行不占 limit 的名额：limit 1 仍然是那条好行。
  CHECK(buildSegment(a, ma, detach.to, 1).count == 1);
  auto snap2 = buildSnapshot(a, ma, latestSeq(a));
  CHECK(openPlaintext(ma, "dev-a", snap2.name, snap2.data).find("legacy-track") == std::string::npos);
  // 全部排除时快照仍然是一份合法的空文件（接收方靠它对齐游标）。
  auto none = buildSnapshot(a, ma, latestSeq(a), {"favorites", "playlists", "playlist_items", "history", "playstate"});
  CHECK(none.count == 0);
  auto d = freshDb();
  auto aligned = ingest(d, mailboxFor("dev-d"), "dev-a", none.name, none.data);
  CHECK(aligned.report.applied == 0);
  CHECK(peerSeq(d, "dev-a") == latestSeq(a));
}

TEST_CASE("mailbox: ingest rolls back the whole file and the cursor when a row fails",
          "[sync][mailbox]") {
  auto b = freshDb();
  addTrack(b, "Song");
  const Mailbox mbx = mailboxFor("dev-b");
  const Mailbox author = mailboxFor("dev-a");
  const std::string good = "p-good";
  const std::string newer = "p-newer";

  // 一份正常文件先把游标推到 10。
  auto first = craftSegment(author, "dev-a", segmentName(1, 10), 1, 10, Json::object(),
                            {playlistRow(good, 2, "Good")});
  REQUIRE(ingest(b, mbx, "dev-a", segmentName(1, 10), first).report.applied == 1);
  CHECK(peerSeq(b, "dev-a") == 10);

  // 第二份里有一行一定失败（歌单 upsert 没有 name）：整份回滚，游标停在 10。
  Json bad = playlistRow("p-bad", 12, "Bad");
  bad["payload"] = Json{{"id", "p-bad"}};
  auto second = craftSegment(author, "dev-a", segmentName(11, 14), 11, 14, Json::object(),
                             {playlistRow(newer, 11, "Newer"), bad});
  auto failed = ingest(b, mbx, "dev-a", segmentName(11, 14), second);
  CHECK(failed.report.applied == 1);
  CHECK(failed.report.failed == 1);
  REQUIRE(failed.report.outcomes.size() == 2);
  CHECK(failed.report.outcomes[1].index == 1);
  CHECK(failed.report.outcomes[1].error == "playlist upsert without name/sortKey payload");
  CHECK(peerSeq(b, "dev-a") == 10);
  CHECK_FALSE(getPlaylistById(b, newer).has_value());

  // 重来一份没有坏行的：游标之前的行（seq 9）跳过，只应用新的。
  auto third = craftSegment(author, "dev-a", segmentName(9, 15), 9, 15, Json::object(),
                            {playlistRow(good, 9, "Good again"), playlistRow(newer, 13, "Newer")});
  auto ok = ingest(b, mbx, "dev-a", segmentName(9, 15), third);
  CHECK(ok.total == 2);
  CHECK(ok.skipped == 1);
  CHECK(ok.report.applied == 1);
  CHECK(ok.report.outcomes[0].index == 1); // 文件里的行号，不是过滤后的
  CHECK(peerSeq(b, "dev-a") == 15);
  CHECK(getPlaylistById(b, newer)->name == "Newer");
  CHECK(getPlaylistById(b, good)->name == "Good"); // 被跳过的那行没改它
}

TEST_CASE("mailbox: wrong keys, tampered bytes and mismatched author or name are rejected",
          "[sync][mailbox]") {
  auto a = freshDb();
  auto song = addTrack(a, "Song");
  {
    auto txn = a.begin();
    addFavorite(a, song, trackRefOf(a, song), 1000, "dev-a");
    txn.commit();
  }
  const Mailbox ma = mailboxFor("dev-a");
  auto seg = buildSegment(a, ma, 0, kSegmentDefault);
  REQUIRE(seg.count == 1);

  auto tampered = [&](const Mailbox& reader, const std::string& author, const std::string& name,
                      const std::string& data) -> std::string {
    Database readerDb = freshDb();
    try {
      ingest(readerDb, reader, author, name, data);
      return "no error";
    } catch (const CryptoError& e) {
      return e.reason() == CryptoError::Reason::kTampered ? "tampered" : "bad_format";
    } catch (const std::runtime_error& e) {
      return e.what();
    }
  };
  // 换一把密钥、改一个字节、放到别的作者目录下、改文件名：都是认证失败。
  Mailbox other = ma;
  other.key = testKey();
  other.key[31] ^= 0xFF;
  CHECK(tampered(other, "dev-a", seg.name, seg.data) == "tampered");
  std::string flipped = seg.data;
  flipped[kYxsHeaderLen] ^= 0x01;
  CHECK(tampered(ma, "dev-a", seg.name, flipped) == "tampered");
  CHECK(tampered(ma, "dev-b", seg.name, seg.data) == "tampered");
  CHECK(tampered(ma, "dev-a", segmentName(0, 1), seg.data) == "tampered");
  // 根本不是 .yxs：bad_format。
  CHECK(tampered(ma, "dev-a", seg.name, "not a yxs file at all") == "bad_format");
  CHECK(tampered(ma, "dev-a", seg.name, std::string(40, '\0')) == "bad_format");

  // 头不对：作者和目录对不上、schema 比本机新、kind 不认识——这些是 invalid_arg /
  // unsupported，不是 tampered。
  auto headerError = [&](const Json& overrides, const std::string& author, const std::string& name) -> std::string {
    Database readerDb = freshDb();
    try {
      ingest(readerDb, ma, author, name,
             craftSegment(ma, author, name, 1, 2, overrides, {playlistRow("p", 1, "P")}));
      return std::string("no error");
    } catch (const std::runtime_error& e) {
      return e.what();
    }
  };
  CHECK(headerError(Json{{"author", "dev-z"}}, "dev-a", segmentName(1, 2)).rfind("invalid_arg", 0) == 0);
  CHECK(headerError(Json{{"schema", kMailboxSchema + 1}}, "dev-a", segmentName(1, 2)).rfind("unsupported", 0) == 0);
  CHECK(headerError(Json{{"kind", "other"}}, "dev-a", segmentName(1, 2)).rfind("invalid_arg", 0) == 0);
  CHECK(headerError(Json{{"to", nullptr}}, "dev-a", segmentName(1, 2)).rfind("invalid_arg", 0) == 0);
  // 明文不是 NDJSON / 行不是 Change。
  {
    const std::string name = segmentName(1, 2);
    Database readerDb = freshDb();
    const std::string garbage = seal(ma.key, fileAad(ma.libraryId, "dev-a", name), "{\"kind\":\"segment\"\nnot json\n");
    try {
      ingest(readerDb, ma, "dev-a", name, garbage);
      FAIL("garbage rows must be rejected");
    } catch (const std::runtime_error& e) {
      CHECK(std::string(e.what()).rfind("invalid_arg", 0) == 0);
    }
    const std::string badRow = seal(ma.key, fileAad(ma.libraryId, "dev-a", name),
                                    Json{{"kind", "segment"}, {"author", "dev-a"}, {"from", 1},
                                         {"to", 2}, {"schema", kMailboxSchema}}
                                        .dump() +
                                        "\n" + Json{{"entity", "playlists"}}.dump() + "\n");
    try {
      ingest(readerDb, ma, "dev-a", name, badRow);
      FAIL("malformed change rows must be rejected");
    } catch (const std::runtime_error& e) {
      CHECK(std::string(e.what()).rfind("invalid_arg", 0) == 0);
    }
  }
  try {
    buildSegment(a, ma, 0, kSegmentDefault);
  } catch (const std::invalid_argument&) {
    FAIL("a complete mailbox must be accepted");
  }
  Mailbox noKey = ma;
  noKey.libraryId.clear();
  try {
    buildSegment(a, noKey, 0, kSegmentDefault);
    FAIL("a mailbox without library id must be rejected");
  } catch (const std::invalid_argument&) {
  }
}

TEST_CASE("mailbox: device and cursors meta files seal and open with kind and author checks",
          "[sync][mailbox]") {
  const Mailbox ma = mailboxFor("dev-a");
  const Json device{{"name", "Studio PC"}, {"platform", "windows"}, {"lastSeenAt", 1234}, {"app", "0.2.0"}};
  const Json cursors{{"peers", Json{{"dev-b", 40}, {"dev-c", 12}}}, {"updatedAt", 5678}};

  auto deviceBlob = sealMeta(ma, "device.yxs", device);
  auto cursorsBlob = sealMeta(ma, "cursors.yxs", cursors);
  const Json catalog{{"version", 1}, {"roots", Json::array()}, {"tracks", Json::array()}};
  auto catalogBlob = sealMeta(ma, "catalog.yxs", catalog);
  CHECK(openMeta(ma, "dev-a", "device.yxs", deviceBlob) == device);
  CHECK(openMeta(ma, "dev-a", "cursors.yxs", cursorsBlob) == cursors);
  CHECK(openMeta(ma, "dev-a", "catalog.yxs", catalogBlob) == catalog);
  CHECK(openMeta(mailboxFor("dev-b"), "dev-a", "device.yxs", deviceBlob) == device); // 别的设备读
  CHECK(openMeta(mailboxFor("dev-b"), "dev-a", "catalog.yxs", catalogBlob) == catalog);

  auto metaError = [&](const Mailbox& reader, const std::string& author, const std::string& name,
                       const std::string& blob) -> std::string {
    try {
      openMeta(reader, author, name, blob);
      return std::string("no error");
    } catch (const CryptoError& e) {
      return e.reason() == CryptoError::Reason::kTampered ? "tampered" : "bad_format";
    } catch (const std::invalid_argument& e) {
      return std::string("invalid_arg: ") + e.what();
    } catch (const std::runtime_error& e) {
      return e.what();
    }
  };
  // 文件名决定 kind 和 AAD：拿 device.yxs 当 cursors.yxs 读、放到别的目录下读，都不行。
  CHECK(metaError(ma, "dev-a", "cursors.yxs", deviceBlob) == "tampered");
  CHECK(metaError(ma, "dev-b", "device.yxs", deviceBlob) == "tampered");
  CHECK(metaError(ma, "dev-a", "snap-000000000001.yxs", deviceBlob).rfind("invalid_arg", 0) == 0);
  // 头里的 kind 和文件名对不上：用正确的 AAD 手工封装一份。
  {
    const std::string plain = Json{{"kind", "cursors"}, {"author", "dev-a"}, {"schema", kMailboxSchema}}.dump() +
                             "\n" + cursors.dump() + "\n";
    const std::string blob = seal(ma.key, fileAad(ma.libraryId, "dev-a", "device.yxs"), plain);
    CHECK(metaError(ma, "dev-a", "device.yxs", blob).rfind("invalid_arg", 0) == 0);
  }
  try {
    sealMeta(ma, "device.yxs", Json::array());
    FAIL("meta body must be an object");
  } catch (const std::invalid_argument&) {
  }
  // 头之后没有正文。
  {
    const std::string blob = seal(ma.key, fileAad(ma.libraryId, "dev-a", "device.yxs"),
                                  Json{{"kind", "device"}, {"author", "dev-a"}, {"schema", kMailboxSchema}}.dump() + "\n");
    CHECK(metaError(ma, "dev-a", "device.yxs", blob).rfind("invalid_arg", 0) == 0);
  }
}

TEST_CASE("mailbox: publish cursors, peer ledger and device id rotation", "[sync][mailbox]") {
  auto db = freshDb();
  CHECK(getPublishCursor(db, "acct-1") == 0);
  setPublishCursor(db, "acct-1", 42);
  setPublishCursor(db, "acct-2", 7);
  CHECK(getPublishCursor(db, "acct-1") == 42);
  CHECK(getPublishCursor(db, "acct-2") == 7);
  CHECK(syncLogRows(db) == 0); // tracks 行不算
  auto song = addTrack(db, "Song");
  {
    auto txn = db.begin();
    addFavorite(db, song, trackRefOf(db, song), 1000, "dev-a");
    txn.commit();
  }
  CHECK(syncLogRows(db) == 1);

  CHECK(listPeers(db).empty());
  touchPeer(db, PeerInfo{"dev-b", std::string("Phone"), std::string("android"), 500, 40});
  touchPeer(db, PeerInfo{"dev-c", std::nullopt, std::nullopt, std::nullopt, std::nullopt});
  touchPeer(db, PeerInfo{"dev-b", std::string("Pixel"), std::nullopt, 900, std::nullopt});
  touchPeer(db, PeerInfo{"dev-b", std::nullopt, std::nullopt, std::nullopt, 10}); // 只增不减
  auto peers = listPeers(db);
  REQUIRE(peers.size() == 2);
  CHECK(peers[0].deviceId == "dev-b");
  CHECK(peers[0].name == "Pixel");      // 覆盖
  CHECK(peers[0].platform == "android"); // 没给值的不动
  CHECK(peers[0].lastSeenAt == 900);
  CHECK(peers[0].ackedSeq == 40);
  CHECK(peers[0].lastSeq == 0); // touch 不碰本机读到的进度
  CHECK(peers[1].deviceId == "dev-c");
  CHECK(peers[1].name.empty());
  setPeerHidden(db, "dev-c", true);
  CHECK(listPeers(db)[1].hidden);
  setPeerHidden(db, "dev-c", false);
  CHECK_FALSE(listPeers(db)[1].hidden);
  removePeer(db, "dev-c");
  REQUIRE(listPeers(db).size() == 1);
  CHECK(listPeers(db)[0].deviceId == "dev-b");

  // locations（§19.14）：给了就整份替换，没给不动；空数组是「不知道」。
  CHECK(listPeers(db)[0].locations.empty());
  touchPeer(db, PeerInfo{"dev-b", std::nullopt, std::nullopt, std::nullopt, std::nullopt,
                         std::vector<std::string>{"acct-nas", "acct-drive"}});
  CHECK(listPeers(db)[0].locations == std::vector<std::string>{"acct-nas", "acct-drive"});
  touchPeer(db, PeerInfo{"dev-b", std::string("Pixel 2"), std::nullopt, std::nullopt, std::nullopt});
  CHECK(listPeers(db)[0].locations == std::vector<std::string>{"acct-nas", "acct-drive"});
  CHECK(listPeers(db)[0].name == "Pixel 2");
  touchPeer(db, PeerInfo{"dev-b", std::nullopt, std::nullopt, std::nullopt, std::nullopt,
                         std::vector<std::string>{}});
  CHECK(listPeers(db)[0].locations.empty());
  // 列里的内容坏了（不是 JSON 数组）也不抛：当「不知道」。
  db.prepare("UPDATE sync_peers SET locations = '{oops' WHERE device_id = 'dev-b'").step();
  CHECK(listPeers(db)[0].locations.empty());
  db.prepare("UPDATE sync_peers SET locations = '[1, \"x\"]' WHERE device_id = 'dev-b'").step();
  CHECK(listPeers(db)[0].locations == std::vector<std::string>{"x"});

  // 换设备 id：旧 id 进退役清单、发布进度清零、对端台账不动。
  {
    auto txn = db.begin();
    ensureDeviceId(db);
    txn.commit();
  }
  const std::string old = getMeta(db, kMetaDeviceId).value_or("none");
  setPublishCursor(db, "acct-1", 43);
  RotatedDevice rotated = rotateDeviceId(db);
  CHECK(rotated.previous == old);
  CHECK_FALSE(rotated.deviceId.empty());
  CHECK(rotated.deviceId != rotated.previous);
  CHECK(getMeta(db, kMetaDeviceId) == std::optional<std::string>(rotated.deviceId));
  REQUIRE(retiredDeviceIds(db).size() == 1);
  CHECK(retiredDeviceIds(db)[0] == old);
  CHECK(getPublishCursor(db, "acct-1") == 0);
  CHECK(getPublishCursor(db, "acct-2") == 0);
  CHECK(listPeers(db).size() == 1);
  // 再换一次：清单追加、不重复。
  rotateDeviceId(db);
  rotateDeviceId(db);
  CHECK(retiredDeviceIds(db).size() == 3);
  CHECK(clearPublishCursors(db) == 0);
}

TEST_CASE("ffi: sync library, key and mailbox round trip through base64", "[ffi][sync][mailbox]") {
  TempDir dirA;
  auto idsA = seedTracks(dirA, {"A"});
  TempDir dirB;
  auto idsB = seedTracks(dirB, {"A"});
  Ctx a;
  openCtx(a, dirA);
  Ctx b;
  openCtx(b, dirB);

  // 没设密钥：mailbox 方法报 invalid_arg。
  CHECK(errorCode(a.ptr, "sync.mailbox.build", json{{"afterSeq", 0}}.dump()) == "invalid_arg");
  CHECK(data(a.ptr, "sync.status")["hasKey"] == false);

  auto created = data(a.ptr, "sync.library.create", json{{"passphrase", "correct horse"}}.dump());
  REQUIRE(created["libraryJson"].is_string());
  REQUIRE(created["key"].is_string());
  const std::string libraryId = created["libraryId"];
  CHECK_FALSE(libraryId.empty());
  auto unlocked = data(a.ptr, "sync.library.unlock",
                       json{{"libraryJson", created["libraryJson"]}, {"passphrase", "correct horse"}}.dump());
  CHECK(unlocked["ok"] == true);
  CHECK(unlocked["key"] == created["key"]);
  CHECK(unlocked["libraryId"] == libraryId);
  auto wrong = data(a.ptr, "sync.library.unlock",
                    json{{"libraryJson", created["libraryJson"]}, {"passphrase", "nope"}}.dump());
  CHECK(wrong["ok"] == false);
  CHECK(wrong["key"].is_null());
  CHECK(errorCode(a.ptr, "sync.library.unlock",
                  json{{"libraryJson", "{bad"}, {"passphrase", "x"}}.dump()) == "invalid_arg");
  CHECK(errorCode(a.ptr, "sync.library.create", json{{"passphrase", ""}}.dump()) == "invalid_arg");

  // 设密钥；status 报出来。
  auto set = data(a.ptr, "sync.key.set",
                  json{{"key", created["key"]}, {"libraryId", libraryId}, {"appVersion", "0.2.0"}}.dump());
  CHECK(set["ok"] == true);
  auto status = data(a.ptr, "sync.status");
  CHECK(status["hasKey"] == true);
  CHECK(status["libraryId"] == libraryId);
  CHECK(status["retiredDeviceIds"].empty());
  const std::string devA = status["deviceId"];
  CHECK(errorCode(a.ptr, "sync.key.set",
                  json{{"key", "AAAA"}, {"libraryId", libraryId}}.dump()) == "invalid_arg");
  CHECK(errorCode(a.ptr, "sync.key.set",
                  json{{"key", created["key"]}, {"libraryId", ""}}.dump()) == "invalid_arg");

  // a 上做点改动，打一段；发布进度从 0 起。
  data(a.ptr, "favorite.set", json{{"trackId", idsA[0]}, {"value", true}}.dump());
  auto created2 = data(a.ptr, "playlist.create", json{{"name", "Mix"}}.dump());
  data(a.ptr, "playlist.addItems",
       json{{"id", created2["id"]}, {"trackIds", json::array({idsA[0]})}}.dump());
  auto cursor = data(a.ptr, "sync.pubCursor", json{{"accountId", "nas"}}.dump());
  CHECK(cursor["seq"] == 0);
  CHECK(cursor["logRows"] == 3);
  CHECK(cursor["latestSeq"] == cursor["logRows"].get<int64_t>() + 1 /* seed 的 tracks 行 */);
  auto seg = data(a.ptr, "sync.mailbox.build", json{{"afterSeq", 0}}.dump());
  REQUIRE(seg["count"] == 3);
  CHECK(seg["name"] == "seg-000000000002-000000000004.yxs");
  CHECK(seg["data"].get<std::string>().size() > 0);
  CHECK(data(a.ptr, "sync.mailbox.build", json{{"afterSeq", 4}}.dump())["count"] == 0);
  CHECK(errorCode(a.ptr, "sync.mailbox.build", json{{"afterSeq", 0}, {"limit", 501}}.dump()) ==
        "invalid_arg");
  CHECK(errorCode(a.ptr, "sync.mailbox.build",
                  json{{"afterSeq", 0}, {"excludeEntities", json::array({"bogus"})}}.dump()) ==
        "invalid_arg");
  data(a.ptr, "sync.pubCursor.set", json{{"accountId", "nas"}, {"seq", seg["to"]}}.dump());
  CHECK(data(a.ptr, "sync.pubCursor", json{{"accountId", "nas"}}.dump())["seq"] == seg["to"]);
  auto snap = data(a.ptr, "sync.mailbox.snapshot");
  CHECK(snap["name"] == "snap-000000000004.yxs");
  CHECK(snap["count"] == 3);

  // b 用同一个库的密钥收下；再收一次全部跳过。
  data(b.ptr, "sync.key.set", json{{"key", unlocked["key"]}, {"libraryId", libraryId}}.dump());
  const std::string devB = data(b.ptr, "sync.status")["deviceId"];
  auto ingested = data(b.ptr, "sync.mailbox.ingest",
                       json{{"author", devA}, {"name", seg["name"]}, {"data", seg["data"]}}.dump());
  CHECK(ingested["applied"] == 3);
  CHECK(ingested["failed"] == 0);
  CHECK(ingested["total"] == 3);
  CHECK(ingested["skipped"] == 0);
  CHECK(ingested["from"] == 2);
  CHECK(ingested["to"] == 4);
  REQUIRE(data(b.ptr, "playlist.list")["items"].size() == 1);
  auto twice = data(b.ptr, "sync.mailbox.ingest",
                    json{{"author", devA}, {"name", seg["name"]}, {"data", seg["data"]}}.dump());
  CHECK(twice["skipped"] == 3);
  CHECK(twice["applied"] == 0);
  auto peers = data(b.ptr, "sync.peers.list");
  REQUIRE(peers["items"].size() == 1);
  CHECK(peers["items"][0]["deviceId"] == devA);
  CHECK(peers["items"][0]["lastSeq"] == 4);
  CHECK(peers["items"][0]["hidden"] == false);

  // 解不开（认证失败、根本不是 .yxs）→ tampered；不是 base64 / 参数缺失 → invalid_arg。
  std::string bytes = yinxia::util::base64Decode(seg["data"].get<std::string>()).value();
  bytes[yinxia::sync::kYxsHeaderLen] ^= 0x01;
  const std::string flipped = yinxia::util::base64Encode(bytes);
  CHECK(errorCode(b.ptr, "sync.mailbox.ingest",
                  json{{"author", devB}, {"name", seg["name"]}, {"data", seg["data"]}}.dump()) ==
        "tampered");
  CHECK(errorCode(b.ptr, "sync.mailbox.ingest",
                  json{{"author", devA}, {"name", seg["name"]}, {"data", flipped}}.dump()) ==
        "tampered");
  CHECK(errorCode(b.ptr, "sync.mailbox.ingest",
                  json{{"author", devA}, {"name", seg["name"]}, {"data", "!!!not base64"}}.dump()) ==
        "invalid_arg");
  CHECK(errorCode(b.ptr, "sync.mailbox.ingest", json{{"author", devA}}.dump()) == "invalid_arg");
  CHECK(errorCode(b.ptr, "sync.mailbox.ingest",
                  json{{"author", devA}, {"name", seg["name"]},
                       {"data", yinxia::util::base64Encode("garbage")}}.dump()) == "tampered");

  // 元信息文件：b 封装自己的 device.yxs，a 能读；换目录读不行。
  const json body{{"name", "Phone"}, {"platform", "android"}, {"lastSeenAt", 1}, {"app", "0.2.0"}};
  auto sealed = data(b.ptr, "sync.mailbox.sealMeta", json{{"name", "device.yxs"}, {"body", body}}.dump());
  CHECK(data(a.ptr, "sync.mailbox.openMeta",
             json{{"author", devB}, {"name", "device.yxs"}, {"data", sealed["data"]}}.dump())["body"] ==
        body);
  CHECK(errorCode(a.ptr, "sync.mailbox.openMeta",
                  json{{"author", devA}, {"name", "device.yxs"}, {"data", sealed["data"]}}.dump()) ==
        "tampered");
  CHECK(errorCode(a.ptr, "sync.mailbox.sealMeta",
                  json{{"name", "other.yxs"}, {"body", body}}.dump()) == "invalid_arg");
  CHECK(errorCode(a.ptr, "sync.mailbox.sealMeta", json{{"name", "device.yxs"}}.dump()) ==
        "invalid_arg");

  // 对端台账与换设备 id。
  data(b.ptr, "sync.peers.touch",
       json{{"deviceId", devA}, {"name", "Studio"}, {"platform", "windows"}, {"ackedSeq", 2}}.dump());
  CHECK(data(b.ptr, "sync.peers.list")["items"][0]["name"] == "Studio");
  data(b.ptr, "sync.peers.hide", json{{"deviceId", devA}, {"hidden", true}}.dump());
  CHECK(data(b.ptr, "sync.peers.list")["items"][0]["hidden"] == true);
  CHECK(errorCode(b.ptr, "sync.peers.hide", json{{"deviceId", devA}}.dump()) == "invalid_arg");
  CHECK(errorCode(b.ptr, "sync.peers.touch", json{{"name", "x"}}.dump()) == "invalid_arg");
  // locations：数组里的账号 id 原样存取；形状不对是 invalid_arg；空数组清掉。
  CHECK(data(b.ptr, "sync.peers.list")["items"][0]["locations"].empty());
  data(b.ptr, "sync.peers.touch",
       json{{"deviceId", devA}, {"locations", {"acct-nas", "acct-drive"}}}.dump());
  CHECK(data(b.ptr, "sync.peers.list")["items"][0]["locations"] == json({"acct-nas", "acct-drive"}));
  data(b.ptr, "sync.peers.touch", json{{"deviceId", devA}, {"name", "Studio"}}.dump());
  CHECK(data(b.ptr, "sync.peers.list")["items"][0]["locations"] == json({"acct-nas", "acct-drive"}));
  CHECK(errorCode(b.ptr, "sync.peers.touch",
                  json{{"deviceId", devA}, {"locations", "acct-nas"}}.dump()) == "invalid_arg");
  CHECK(errorCode(b.ptr, "sync.peers.touch",
                  json{{"deviceId", devA}, {"locations", {"acct-nas", ""}}}.dump()) == "invalid_arg");
  CHECK(errorCode(b.ptr, "sync.peers.touch",
                  json{{"deviceId", devA}, {"locations", {1, 2}}}.dump()) == "invalid_arg");
  data(b.ptr, "sync.peers.touch", json{{"deviceId", devA}, {"locations", json::array()}}.dump());
  CHECK(data(b.ptr, "sync.peers.list")["items"][0]["locations"].empty());
  data(a.ptr, "sync.pubCursor.set", json{{"accountId", "nas"}, {"seq", 5}}.dump());
  auto rotated = data(a.ptr, "sync.rotateDeviceId");
  CHECK(rotated["previous"] == devA);
  CHECK(rotated["deviceId"] != devA);
  auto after = data(a.ptr, "sync.status");
  CHECK(after["deviceId"] == rotated["deviceId"]);
  REQUIRE(after["retiredDeviceIds"].size() == 1);
  CHECK(after["retiredDeviceIds"][0] == devA);
  CHECK(data(a.ptr, "sync.pubCursor", json{{"accountId", "nas"}}.dump())["seq"] == 0);
  // 换设备 id 之后打出来的文件，作者是新 id。
  data(a.ptr, "favorite.set", json{{"trackId", idsA[0]}, {"value", false}}.dump());
  auto seg2 = data(a.ptr, "sync.mailbox.build", json{{"afterSeq", 4}}.dump());
  REQUIRE(seg2["count"] == 1);
  CHECK(data(b.ptr, "sync.mailbox.ingest",
             json{{"author", rotated["deviceId"]}, {"name", seg2["name"]}, {"data", seg2["data"]}}.dump())["applied"] ==
        1);

  // 换库：发布进度和对端台账清零。清密钥后 mailbox 方法又回到 invalid_arg。
  data(b.ptr, "sync.key.set",
       json{{"key", created["key"]}, {"libraryId", "another-library"}}.dump());
  CHECK(data(b.ptr, "sync.peers.list")["items"].empty());
  data(b.ptr, "sync.key.clear");
  CHECK(data(b.ptr, "sync.status")["hasKey"] == false);
  CHECK(errorCode(b.ptr, "sync.mailbox.snapshot", "{}") == "invalid_arg");
  CHECK(data(a.ptr, "sync.pubCursor.clear")["removed"] == 0);
  data(a.ptr, "sync.pubCursor.set", json{{"accountId", "x"}, {"seq", 1}}.dump());
  data(a.ptr, "sync.pubCursor.set", json{{"accountId", "y"}, {"seq", 2}}.dump());
  CHECK(data(a.ptr, "sync.pubCursor.clear")["removed"] == 2);
}
