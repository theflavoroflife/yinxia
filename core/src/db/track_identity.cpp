#include "db/track_identity.h"

#include <algorithm>
#include <array>
#include <stdexcept>
#include <vector>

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
  // 所在的根（design.md §19.10.7 的第零级身份）。远程根的文件不下载整首、不算
  // content_id，跨设备靠 root:<rootId>:<path> 认同一首歌——根的 id 两边一样。
  std::string rootId;
  std::string path;
  std::string rootKind = "local";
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
      "SELECT t.content_id, t.source_id, t.remote_id, t.title, t.artist, t.album, t.album_artist, "
      "t.duration_ms, t.root_id, t.path, r.kind "
      "FROM tracks t JOIN roots r ON r.id = t.root_id WHERE t.id = ? AND t.deleted_at IS NULL");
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
  in.rootId = st.columnText(8);
  in.path = st.columnText(9);
  in.rootKind = st.columnText(10);
  return in;
}

// 指纹用四舍五入到秒的时长：两台设备上同一份文件的 duration_ms 可能差几毫秒
// （解码器不同），比到毫秒永远对不上。匹配时再放 ±2s（design.md §5.1）。
int64_t roundSeconds(int64_t durationMs) {
  if (durationMs >= 0) return (durationMs + 500) / 1000;
  return (durationMs - 500) / 1000;
}

Json hintJson(const Identity& in) {
  Json h{
      {"contentId", in.contentId ? Json(*in.contentId) : Json(nullptr)},
      {"sourceId", in.sourceId ? Json(*in.sourceId) : Json(nullptr)},
      {"remoteId", in.remoteId ? Json(*in.remoteId) : Json(nullptr)},
      {"title", in.title},
      {"artist", in.artist},
      {"album", in.album},
      {"albumArtist", in.albumArtist},
      {"durationMs", in.durationMs},
  };
  // 只给远程根的曲目加这两个键：本地根的 hint 和以前一字不差，老库里的快照照常能比。
  if (in.rootKind != "local") {
    h["rootId"] = in.rootId;
    h["path"] = in.path;
  }
  return h;
}

std::optional<std::string> hintString(const Json& hint, const char* key) {
  auto it = hint.find(key);
  if (it == hint.end() || !it->is_string()) return std::nullopt;
  if (it->get<std::string>().empty()) return std::nullopt;
  return it->get<std::string>();
}

std::vector<uint32_t> decodeUtf8(std::string_view text) {
  std::vector<uint32_t> out;
  for (size_t i = 0; i < text.size();) {
    const auto b = static_cast<unsigned char>(text[i]);
    uint32_t cp = b;
    size_t n = 1;
    if ((b & 0xe0) == 0xc0) { cp = b & 0x1f; n = 2; }
    else if ((b & 0xf0) == 0xe0) { cp = b & 0x0f; n = 3; }
    else if ((b & 0xf8) == 0xf0) { cp = b & 0x07; n = 4; }
    if (i + n > text.size()) { out.push_back(b); ++i; continue; }
    bool valid = true;
    for (size_t j = 1; j < n; ++j) {
      const auto c = static_cast<unsigned char>(text[i + j]);
      if ((c & 0xc0) != 0x80) { valid = false; break; }
      cp = (cp << 6) | (c & 0x3f);
    }
    if (!valid || (n == 2 && cp < 0x80) || (n == 3 && cp < 0x800) ||
        (n == 4 && cp < 0x10000) || cp > 0x10ffff ||
        (cp >= 0xd800 && cp <= 0xdfff)) {
      out.push_back(b);
      ++i;
      continue;
    }
    out.push_back(cp);
    i += n;
  }
  return out;
}

void appendUtf8(std::string& out, uint32_t cp) {
  if (cp <= 0x7f) out.push_back(static_cast<char>(cp));
  else if (cp <= 0x7ff) {
    out.push_back(static_cast<char>(0xc0 | (cp >> 6)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3f)));
  } else if (cp <= 0xffff) {
    out.push_back(static_cast<char>(0xe0 | (cp >> 12)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3f)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3f)));
  } else {
    out.push_back(static_cast<char>(0xf0 | (cp >> 18)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3f)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3f)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3f)));
  }
}

bool unicodeSpace(uint32_t cp) {
  return (cp >= 0x09 && cp <= 0x0d) || cp == 0x20 || cp == 0x85 || cp == 0xa0 ||
         cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200a) || cp == 0x2028 ||
         cp == 0x2029 || cp == 0x202f || cp == 0x205f || cp == 0x3000;
}

std::string normalizeGroupPart(std::string_view text) {
  auto cps = decodeUtf8(text);
  std::string out;
  bool pendingSpace = false;
  for (auto cp : cps) {
    if (cp >= 0xff01 && cp <= 0xff5e) cp -= 0xfee0; // 全角 ASCII → 半角
    else if (cp == 0x3000) cp = 0x20;
    if (unicodeSpace(cp)) {
      if (!out.empty()) pendingSpace = true;
      continue;
    }
    if (pendingSpace) out.push_back(' ');
    pendingSpace = false;
    if (cp >= 'A' && cp <= 'Z') cp += 'a' - 'A';
    appendUtf8(out, cp);
  }
  return out;
}

} // namespace

std::optional<std::string> trackRefOf(Database& db, std::string_view trackId) {
  auto in = loadIdentity(db, trackId);
  if (!in) return std::nullopt;
  if (in->rootKind != "local") return "root:" + in->rootId + ":" + in->path;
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

  // 第零级（§19.10.7）：远程根的曲目按 (root_id, path) 精确找。根的 id 两边一样，
  // 找不到（这台设备还没扫描、或者没挂那个根）再走下面三级。
  if (auto rootId = hintString(hint, "rootId")) {
    if (auto path = hintString(hint, "path")) {
      auto st = db.prepare(
          "SELECT id FROM tracks WHERE root_id = ? AND path = ? AND deleted_at IS NULL LIMIT 1");
      st.bindText(1, *rootId);
      st.bindText(2, *path);
      if (st.step()) return st.columnText(0);
    }
  }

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

std::string groupKeyOf(std::optional<std::string_view> sourceId,
                       std::optional<std::string_view> remoteId,
                       std::optional<std::string_view> contentId,
                       std::string_view albumArtist,
                       std::string_view artist,
                       std::string_view album,
                       std::string_view title,
                       int64_t durationMs) {
  if (sourceId && remoteId && !sourceId->empty() && !remoteId->empty())
    return "src:" + std::string(*sourceId) + ":" + std::string(*remoteId);
  if (contentId && !contentId->empty()) return "cid:" + std::string(*contentId);
  const auto by = normalizeGroupPart(albumArtist.empty() ? artist : albumArtist);
  const auto albumKey = normalizeGroupPart(album);
  const auto titleKey = normalizeGroupPart(title);
  const auto bucket = durationMs >= 0 ? (durationMs + 1500) / 3000
                                      : (durationMs - 1500) / 3000;
  return "fp:" + by + "|" + albumKey + "|" + titleKey + "|" + std::to_string(bucket);
}

int64_t backfillGroupKeys(Database& db, int64_t batchSize) {
  if (batchSize <= 0) throw std::invalid_argument("batchSize must be positive");
  int64_t updated = 0;
  for (;;) {
    struct Row {
      std::string id, albumArtist, artist, album, title;
      std::optional<std::string> source, remote, content;
      int64_t duration = 0;
    };
    std::vector<Row> rows;
    {
      auto st = db.prepare(
          "SELECT id,source_id,remote_id,content_id,album_artist,artist,album,title,duration_ms "
          "FROM tracks WHERE group_key IS NULL LIMIT ?");
      st.bindInt64(1, batchSize);
      while (st.step()) {
        Row r;
        r.id = st.columnText(0);
        r.source = optText(st, 1); r.remote = optText(st, 2); r.content = optText(st, 3);
        r.albumArtist = st.columnText(4); r.artist = st.columnText(5);
        r.album = st.columnText(6); r.title = st.columnText(7);
        r.duration = st.columnInt64(8);
        rows.push_back(std::move(r));
      }
    }
    if (rows.empty()) break;
    auto tx = db.begin();
    auto upd = db.prepare("UPDATE tracks SET group_key=? WHERE id=? AND group_key IS NULL");
    for (const auto& r : rows) {
      const auto key = groupKeyOf(
          r.source ? std::optional<std::string_view>(*r.source) : std::nullopt,
          r.remote ? std::optional<std::string_view>(*r.remote) : std::nullopt,
          r.content ? std::optional<std::string_view>(*r.content) : std::nullopt,
          r.albumArtist, r.artist, r.album, r.title, r.duration);
      upd.bindText(1, key); upd.bindText(2, r.id); upd.step(); upd.reset();
      ++updated;
    }
    tx.commit();
  }
  return updated;
}

} // namespace yinxia::db
