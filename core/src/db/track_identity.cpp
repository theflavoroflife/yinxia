#include "db/track_identity.h"

namespace yinxia::db {
namespace {

struct Identity {
  std::optional<std::string> contentId;
  std::optional<std::string> sourceId;
  std::optional<std::string> remoteId;
  std::string title;
  std::string artist;
  std::string album;
  std::string albumArtist;
  int64_t durationMs = 0;
};

std::optional<std::string> optText(const Statement& stmt, int col) {
  if (stmt.columnIsNull(col)) return std::nullopt;
  std::string v = stmt.columnText(col);
  if (v.empty()) return std::nullopt;
  return v;
}

// 墓碑行不算：文件已经不在了，再把远端的收藏落到它头上只会让用户看到一个
// 点不动的条目。
std::optional<Identity> loadIdentity(Database& db, std::string_view trackId) {
  auto st = db.prepare(
      "SELECT content_id, source_id, remote_id, title, artist, album, album_artist, duration_ms "
      "FROM tracks WHERE id = ? AND deleted_at IS NULL");
  st.bindText(1, trackId);
  if (!st.step()) return std::nullopt;
  Identity in;
  in.contentId = optText(st, 0);
  in.sourceId = optText(st, 1);
  in.remoteId = optText(st, 2);
  in.title = st.columnText(3);
  in.artist = st.columnText(4);
  in.album = st.columnText(5);
  in.albumArtist = st.columnText(6);
  in.durationMs = st.columnInt64(7);
  return in;
}

// 指纹用四舍五入到秒的时长：两台设备上同一份文件的 duration_ms 可能差几毫秒
// （解码器不同），比到毫秒永远对不上。匹配时再放 ±2s（design.md §5.1）。
int64_t roundSeconds(int64_t durationMs) {
  if (durationMs >= 0) return (durationMs + 500) / 1000;
  return (durationMs - 500) / 1000;
}

Json hintJson(const Identity& in) {
  return Json{
      {"contentId", in.contentId ? Json(*in.contentId) : Json(nullptr)},
      {"sourceId", in.sourceId ? Json(*in.sourceId) : Json(nullptr)},
      {"remoteId", in.remoteId ? Json(*in.remoteId) : Json(nullptr)},
      {"title", in.title},
      {"artist", in.artist},
      {"album", in.album},
      {"albumArtist", in.albumArtist},
      {"durationMs", in.durationMs},
  };
}

std::optional<std::string> hintString(const Json& hint, const char* key) {
  auto it = hint.find(key);
  if (it == hint.end() || !it->is_string()) return std::nullopt;
  if (it->get<std::string>().empty()) return std::nullopt;
  return it->get<std::string>();
}

} // namespace

std::optional<std::string> trackRefOf(Database& db, std::string_view trackId) {
  auto in = loadIdentity(db, trackId);
  if (!in) return std::nullopt;
  if (in->contentId) return "cid:" + *in->contentId;
  if (in->sourceId && in->remoteId) return "src:" + *in->sourceId + ":" + *in->remoteId;
  return "fp:" + in->albumArtist + "|" + in->album + "|" + in->title + "|" +
         std::to_string(roundSeconds(in->durationMs));
}

std::optional<Json> trackHintOf(Database& db, std::string_view trackId) {
  auto in = loadIdentity(db, trackId);
  if (!in) return std::nullopt;
  return hintJson(*in);
}

std::optional<std::string> resolveTrack(Database& db, const Json& hint) {
  if (!hint.is_object()) return std::nullopt;

  if (auto cid = hintString(hint, "contentId")) {
    auto st = db.prepare(
        "SELECT id FROM tracks WHERE content_id = ? AND deleted_at IS NULL ORDER BY id LIMIT 1");
    st.bindText(1, *cid);
    if (st.step()) return st.columnText(0);
  }

  auto sourceId = hintString(hint, "sourceId");
  auto remoteId = hintString(hint, "remoteId");
  if (sourceId && remoteId) {
    auto st = db.prepare(
        "SELECT id FROM tracks WHERE source_id = ? AND remote_id = ? AND deleted_at IS NULL "
        "ORDER BY id LIMIT 1");
    st.bindText(1, *sourceId);
    st.bindText(2, *remoteId);
    if (st.step()) return st.columnText(0);
  }

  // 专辑 / 专辑艺术家为空的文件（没打标签的）也得能对上：只要标题非空，空的
  // 那两项按空串精确比——标题 + 时长 + 两项都空，撞上的概率很小。
  auto title = hintString(hint, "title");
  auto durationIt = hint.find("durationMs");
  if (title && durationIt != hint.end() && durationIt->is_number()) {
    auto st = db.prepare(
        "SELECT id FROM tracks WHERE deleted_at IS NULL AND album_artist = ? AND album = ? "
        "AND title = ? AND ABS(duration_ms / 1000 - ?) <= 2 ORDER BY id LIMIT 1");
    st.bindText(1, hintString(hint, "albumArtist").value_or(""));
    st.bindText(2, hintString(hint, "album").value_or(""));
    st.bindText(3, *title);
    st.bindInt64(4, roundSeconds(durationIt->get<int64_t>()));
    if (st.step()) return st.columnText(0);
  }
  return std::nullopt;
}

} // namespace yinxia::db
