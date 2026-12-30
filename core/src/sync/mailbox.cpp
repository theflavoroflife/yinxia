#include "sync/mailbox.h"

#include <algorithm>
#include <chrono>
#include <map>
#include <stdexcept>
#include <utility>

#include "db/repo_meta.h"
#include "util/uuidv7.h"

namespace yinxia::sync {

namespace {

int64_t systemNowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

void requireMailbox(const Mailbox& mb) {
  if (mb.libraryId.empty() || mb.deviceId.empty()) {
    throw std::invalid_argument("invalid_arg: mailbox needs a libraryId and a deviceId");
  }
}

// 和 pull.cpp 读 change_log 的列序一致。
constexpr const char* kChangeColumns =
    "seq, entity, entity_id, op, rev, updated_at, device_id, payload";

Change readChange(db::Statement& st) {
  Change c;
  c.seq = st.columnInt64(0);
  c.entity = st.columnText(1);
  c.entityId = st.columnText(2);
  c.op = st.columnText(3);
  c.rev = st.columnInt64(4);
  c.updatedAt = st.columnInt64(5);
  c.deviceId = st.columnText(6);
  if (!st.columnIsNull(7)) c.payload = Json::parse(st.columnText(7));
  return c;
}

std::string pad12(int64_t v) {
  std::string s = std::to_string(v);
  if (s.size() < 12) s.insert(0, 12 - s.size(), '0');
  return s;
}

// 同步实体减去调用方排除的；不认识的名字直接拒绝，免得拼进 SQL。
std::vector<std::string> entitiesMinus(const std::vector<std::string>& exclude) {
  std::vector<std::string> out;
  for (const auto& e : syncEntities()) {
    if (std::find(exclude.begin(), exclude.end(), e) == exclude.end()) out.push_back(e);
  }
  for (const auto& e : exclude) {
    if (!isSyncEntity(e)) throw std::invalid_argument("invalid_arg: unknown sync entity: " + e);
  }
  return out;
}

// §19.10.5 的「双保险」：仅本机歌单的 upsert / delete（detach 要留，别的设备靠它
// 知道这件事）和仅本机歌单下条目的变更即使在 change_log 里也不发布。正常情况下
// 这些行根本不会写进去（repo_playlists 挡了），这里挡的是老库、备份导入回声之类
// 的来路。两个子查询各自由 entity = ... 短路，按 seq 扫表时代价可以接受。
constexpr const char* kPublishable =
    " AND NOT (entity = 'playlists' AND op <> 'detach' AND EXISTS ("
    "SELECT 1 FROM playlists p WHERE p.id = change_log.entity_id AND p.local_only = 1))"
    " AND NOT (entity = 'playlist_items' AND EXISTS ("
    "SELECT 1 FROM playlist_items i JOIN playlists p ON p.id = i.playlist_id "
    "WHERE i.id = change_log.entity_id AND p.local_only = 1))"
    // 根只发布 kind≠local AND sync_enabled=1 的（§19.10.5 / §19.10.7）。按 roots 行
    // 当前的状态过滤，所以关掉同步之后，这个根以前的改名也不再出现在新的发布里。
    // delete 行放行：行已经删了，查不到；而且只有发布过的根才会记 delete。
    " AND NOT (entity = 'roots' AND op <> 'delete' AND NOT EXISTS ("
    "SELECT 1 FROM roots r WHERE r.id = change_log.entity_id AND r.kind <> 'local' "
    "AND r.sync_enabled = 1))";

std::string selectSql(const std::vector<std::string>& entities, const char* range) {
  std::string sql = std::string("SELECT ") + kChangeColumns + " FROM change_log WHERE " + range +
                    " AND entity IN (";
  for (size_t i = 0; i < entities.size(); ++i) sql += (i == 0 ? "?" : ", ?");
  sql += ")" + std::string(kPublishable) + " ORDER BY seq ASC";
  return sql;
}

db::Statement rangeQuery(Database& db,
                         const std::vector<std::string>& entities,
                         const char* range,
                         int64_t bound) {
  auto st = db.prepare(selectSql(entities, range));
  st.bindInt64(1, bound);
  int col = 2;
  for (const auto& e : entities) st.bindText(col++, e);
  return st;
}

// ---- 挑出「一定应用不了」的行 ----
//
// 接收方应用一条变更只有两种结局会拖累整批：kFailed（requireComplete 下整份回滚，
// 游标不进，这个作者就卡死在这一个文件上）。哪些行一定会 kFailed 不取决于接收方
// 有什么，只取决于行自己——apply.cpp 里报 failed 的分支：收藏 / 进度没有曲目 hint、
// 历史既没有 trackRef 也没有 hint、歌单 / 条目的 upsert 缺必填键。这些都是老库里
// 才有的残行，分段和快照都不带。

const Json* payloadOf(const Change& c) {
  if (!c.payload || !c.payload->is_object()) return nullptr;
  return &*c.payload;
}

bool hasString(const Json* p, const char* key) {
  return p && p->find(key) != p->end() && (*p)[key].is_string();
}

bool hasObject(const Json* p, const char* key) {
  return p && p->find(key) != p->end() && (*p)[key].is_object();
}

bool certainlyFails(const Change& c) {
  const Json* p = payloadOf(c);
  if (c.entity == kEntityFavorites || c.entity == kEntityPlayState) return !hasObject(p, "track");
  if (c.entity == kEntityHistory) return !hasString(p, "trackRef") && !hasObject(p, "track");
  if (c.op != "upsert") return false;
  if (c.entity == kEntityPlaylists) return !hasString(p, "name") || !hasString(p, "sortKey");
  if (c.entity == kEntityPlaylistItems) return !hasString(p, "playlistId") || !hasString(p, "sortKey");
  // 本地根的路径到了别的设备上没有意义，applyRoot 把它当形状不对。
  if (c.entity == kEntityRoots) {
    return !hasString(p, "kind") || !hasString(p, "path") || (*p)["kind"] == "local";
  }
  return false;
}

// 只在快照里再多丢一层「看接收方脸色」的行：接收方缺那首曲目就 kFailed 的。
// 快照是新设备进门的唯一通路，不能让它有机会整体回滚。
bool snapshotKeep(Database& db, const Change& c) {
  if (certainlyFails(c)) return false;
  // 历史靠 trackRef 兜底才落得下来（applyHistory）：hint 在接收方解析不出来、又没有
  // 引用串，就是 failed。
  if (c.entity == kEntityHistory && !hasString(payloadOf(c), "trackRef")) return false;
  // 条目所属的歌单在来源这边已经删了（歌单删除不逐条记条目）：接收方那边会报
  // playlist not found。歌单自己的 delete 行照常带，接收方把歌单标删就够了。
  if (c.entity == kEntityPlaylistItems && c.op == "upsert") {
    auto st = db.prepare(
        "SELECT 1 FROM playlist_items i JOIN playlists p ON p.id = i.playlist_id "
        "WHERE i.id = ? AND p.deleted_at IS NULL");
    st.bindText(1, c.entityId);
    if (!st.step()) return false;
  }
  return true;
}

// 头 + 每行一条变更，加密。dumpJson：曲目信息里混进坏字节也不能让发布整个失败。
std::string encode(const Mailbox& mb,
                   const Json& header,
                   const std::vector<Change>& rows,
                   std::string_view name) {
  std::string plain = yinxia::dumpJson(header);
  plain.push_back('\n');
  for (const auto& c : rows) {
    plain += yinxia::dumpJson(changeToJson(c));
    plain.push_back('\n');
  }
  return seal(mb.key, fileAad(mb.libraryId, mb.deviceId, name), plain);
}

int64_t requireHeaderInt(const Json& header, const char* key) {
  auto it = header.find(key);
  if (it == header.end() || !it->is_number_integer()) {
    throw std::runtime_error(std::string("invalid_arg: mailbox header.") + key +
                             " must be an integer");
  }
  return it->get<int64_t>();
}

std::string requireHeaderString(const Json& header, const char* key) {
  auto it = header.find(key);
  if (it == header.end() || !it->is_string()) {
    throw std::runtime_error(std::string("invalid_arg: mailbox header.") + key +
                             " must be a string");
  }
  return it->get<std::string>();
}

// 逐行解析 NDJSON；第一行是头，其余每行一个 Change。
void parseNdjson(const std::string& plain, Json& header, std::vector<Change>& changes) {
  bool sawHeader = false;
  size_t pos = 0;
  while (pos < plain.size()) {
    const size_t nl = plain.find('\n', pos);
    std::string line = plain.substr(pos, nl == std::string::npos ? nl : nl - pos);
    pos = nl == std::string::npos ? plain.size() : nl + 1;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty()) continue;
    Json j;
    try {
      j = Json::parse(line);
    } catch (const Json::exception&) {
      throw std::runtime_error("invalid_arg: mailbox file is not valid NDJSON");
    }
    if (!sawHeader) {
      if (!j.is_object()) throw std::runtime_error("invalid_arg: mailbox header must be an object");
      header = std::move(j);
      sawHeader = true;
      continue;
    }
    changes.push_back(changeFromJson(j));
  }
  if (!sawHeader) throw std::runtime_error("invalid_arg: mailbox file has no header");
}

// 解开一个文件并核对头：kind / author / schema。
struct Decoded {
  bool snapshot = false;
  int64_t from = 0;
  int64_t to = 0;
  std::vector<Change> changes;
};

Decoded decode(const Mailbox& mb, std::string_view author, std::string_view name, std::string_view blob) {
  requireMailbox(mb);
  if (author.empty()) throw std::invalid_argument("invalid_arg: author is required");
  if (name.empty()) throw std::invalid_argument("invalid_arg: name is required");
  // 认证失败抛 CryptoError（tampered），由 FFI 层翻码。
  const std::string plain = open(mb.key, fileAad(mb.libraryId, author, name), blob);
  Decoded out;
  Json header;
  parseNdjson(plain, header, out.changes);
  const auto kind = requireHeaderString(header, "kind");
  if (kind == "snapshot") {
    out.snapshot = true;
  } else if (kind != "segment") {
    throw std::runtime_error("invalid_arg: mailbox header.kind must be segment or snapshot");
  }
  // 作者用自己的密钥给别人的目录造文件——AAD 挡不住这种（密钥和目录名都对得上），
  // 只有头里的 author 能对出来。
  if (requireHeaderString(header, "author") != author) {
    throw std::runtime_error("invalid_arg: mailbox header.author does not match the directory");
  }
  const int64_t schema = requireHeaderInt(header, "schema");
  if (schema > kMailboxSchema) {
    throw std::runtime_error("unsupported: mailbox schema " + std::to_string(schema) +
                             " is newer than this build supports");
  }
  if (out.snapshot) {
    out.to = requireHeaderInt(header, "upTo");
  } else {
    out.from = requireHeaderInt(header, "from");
    out.to = requireHeaderInt(header, "to");
  }
  return out;
}

int64_t peerLastSeq(Database& db, std::string_view deviceId) {
  auto st = db.prepare("SELECT last_seq FROM sync_peers WHERE device_id = ?");
  st.bindText(1, deviceId);
  return st.step() ? st.columnInt64(0) : 0;
}

std::string metaKind(std::string_view name) {
  if (name == "device.yxs") return "device";
  if (name == "cursors.yxs") return "cursors";
  if (name == "catalog.yxs") return "catalog";
  throw std::invalid_argument("invalid_arg: unknown mailbox meta file: " + std::string(name));
}

// 快照里的应用顺序：歌单（含 detach / delete）→ 条目 → 其余。
int entityRank(std::string_view entity) {
  if (entity == kEntityPlaylists) return 0;
  if (entity == kEntityPlaylistItems) return 1;
  return 2;
}

Json metaHeader(const Mailbox& mb, std::string_view name) {
  return Json{{"kind", metaKind(name)},
              {"author", mb.deviceId},
              {"createdAt", systemNowMs()},
              {"app", mb.appVersion},
              {"schema", kMailboxSchema}};
}

// sync_peers.locations：账号 id 的 JSON 数组。写坏了（或老版本留下的别的形状）
// 一律当「不知道」——它只是给设置页的提示用的，不值得为它让读台账失败。
std::vector<std::string> parseLocations(std::string_view raw) {
  std::vector<std::string> out;
  if (raw.empty()) return out;
  try {
    Json arr = Json::parse(raw);
    if (!arr.is_array()) return out;
    for (const auto& v : arr) {
      if (v.is_string()) out.push_back(v.get<std::string>());
    }
  } catch (const Json::exception&) {
  }
  return out;
}

std::string dumpLocations(const std::vector<std::string>& locations) {
  Json arr = Json::array();
  for (const auto& id : locations) arr.push_back(id);
  return arr.dump();
}

} // namespace

std::string segmentName(int64_t from, int64_t to) {
  return "seg-" + pad12(from) + "-" + pad12(to) + ".yxs";
}

std::string snapshotName(int64_t upTo) {
  return "snap-" + pad12(upTo) + ".yxs";
}

Segment buildSegment(Database& db,
                     const Mailbox& mb,
                     int64_t afterSeq,
                     int64_t limit,
                     const std::vector<std::string>& excludeEntities) {
  requireMailbox(mb);
  if (afterSeq < 0) throw std::invalid_argument("invalid_arg: afterSeq must be >= 0");
  if (limit <= 0 || limit > kSegmentMax) {
    throw std::invalid_argument("invalid_arg: limit must be in [1, " + std::to_string(kSegmentMax) +
                                "]");
  }
  Segment out;
  const auto entities = entitiesMinus(excludeEntities);
  if (entities.empty()) return out;

  // limit 是「最多发多少条」：被丢掉的残行不占名额，所以不在 SQL 里 LIMIT，
  // 攒够了 limit 条就停止扫描（主键序扫描，停在哪就做到哪）。
  auto st = rangeQuery(db, entities, "seq > ?", afterSeq);
  std::vector<Change> rows;
  while (st.step() && static_cast<int64_t>(rows.size()) < limit) {
    Change c = readChange(st);
    if (!certainlyFails(c)) rows.push_back(std::move(c));
  }
  if (rows.empty()) return out;
  out.count = static_cast<int64_t>(rows.size());
  out.from = rows.front().seq;
  out.to = rows.back().seq;
  out.name = segmentName(out.from, out.to);
  out.data = encode(mb,
                    Json{{"kind", "segment"},
                         {"author", mb.deviceId},
                         {"from", out.from},
                         {"to", out.to},
                         {"createdAt", systemNowMs()},
                         {"app", mb.appVersion},
                         {"schema", kMailboxSchema}},
                    rows, out.name);
  return out;
}

Snapshot buildSnapshot(Database& db,
                       const Mailbox& mb,
                       int64_t upTo,
                       const std::vector<std::string>& excludeEntities) {
  requireMailbox(mb);
  if (upTo < 0) throw std::invalid_argument("invalid_arg: upTo must be >= 0");
  Snapshot snap;
  snap.upTo = upTo;
  snap.name = snapshotName(upTo);
  const auto entities = entitiesMinus(excludeEntities);
  std::vector<Change> kept;
  if (!entities.empty()) {
    auto st = rangeQuery(db, entities, "seq <= ?", upTo);
    // 按 seq 升序扫一遍，每个 (entity, entity_id) 留最后一次出现的。
    std::map<std::pair<std::string, std::string>, size_t> latest;
    while (st.step()) {
      Change c = readChange(st);
      if (!snapshotKeep(db, c)) continue;
      auto key = std::make_pair(c.entity, c.entityId);
      auto [it, inserted] = latest.emplace(key, kept.size());
      if (inserted) {
        kept.push_back(std::move(c));
      } else {
        kept[it->second] = std::move(c);
      }
    }
    // 替换过的行留在第一次出现的位置上，得按 seq 重排——歌单的 upsert 必须排在它的
    // 条目前面。
    std::stable_sort(kept.begin(), kept.end(),
                     [](const Change& a, const Change& b) { return a.seq < b.seq; });
  }

  // 从最新的往前数：历史超过 kSnapshotHistoryKeep 条的丢，删除超过
  // kSnapshotDeleteKeepMs 的丢（删了很久的东西没必要再让新设备删一遍）。
  const int64_t cutoff = systemNowMs() - kSnapshotDeleteKeepMs;
  std::vector<Change> rows;
  int64_t historySeen = 0;
  for (auto it = kept.rbegin(); it != kept.rend(); ++it) {
    if (it->entity == kEntityHistory && ++historySeen > kSnapshotHistoryKeep) continue;
    if (it->op == "delete" && it->updatedAt < cutoff) continue;
    rows.push_back(std::move(*it));
  }
  std::reverse(rows.begin(), rows.end());

  // 依赖顺序：歌单必须排在它的条目前面。按 seq 排做不到这一点——歌单「最后一次
  // 出现」的行（比如一次改名）完全可能比条目的行更晚。同一类里仍按 seq。
  std::stable_sort(rows.begin(), rows.end(), [](const Change& a, const Change& b) {
    return entityRank(a.entity) < entityRank(b.entity);
  });

  snap.count = static_cast<int64_t>(rows.size());
  snap.data = encode(mb,
                     Json{{"kind", "snapshot"},
                          {"author", mb.deviceId},
                          {"upTo", upTo},
                          {"createdAt", systemNowMs()},
                          {"app", mb.appVersion},
                          {"schema", kMailboxSchema}},
                     rows, snap.name);
  return snap;
}

IngestResult ingest(Database& db,
                    const Mailbox& mb,
                    std::string_view author,
                    std::string_view name,
                    std::string_view blob) {
  Decoded file = decode(mb, author, name, blob);
  IngestResult out;
  out.from = file.from;
  out.to = file.to;
  out.total = static_cast<int64_t>(file.changes.size());

  // 只应用游标之后的行；results 里的 index 仍指文件里的行号，方便对着重放。
  const int64_t last = peerLastSeq(db, author);
  std::vector<Change> fresh;
  std::vector<size_t> fileIndex;
  for (size_t i = 0; i < file.changes.size(); ++i) {
    if (file.changes[i].seq > last) {
      fresh.push_back(std::move(file.changes[i]));
      fileIndex.push_back(i);
    }
  }
  out.skipped = out.total - static_cast<int64_t>(fresh.size());

  // 游标推到文件末尾（快照是 upTo）。applyChanges 的 MAX 语义保证不会往回走；
  // requireComplete：有 failed 就连游标一起回滚，下一轮从这个文件重来。
  ApplyOptions opts;
  opts.requireComplete = true;
  opts.peerCursor = ApplyOptions::PeerCursor{std::string(author), file.to};
  out.report = applyChanges(db, fresh, opts);
  for (auto& o : out.report.outcomes) o.index = fileIndex[static_cast<size_t>(o.index)];
  return out;
}

std::string sealMeta(const Mailbox& mb, std::string_view name, const Json& body) {
  requireMailbox(mb);
  if (!body.is_object()) throw std::invalid_argument("invalid_arg: meta body must be an object");
  const std::string plain = yinxia::dumpJson(metaHeader(mb, name)) + "\n" + yinxia::dumpJson(body) + "\n";
  return seal(mb.key, fileAad(mb.libraryId, mb.deviceId, name), plain);
}

Json openMeta(const Mailbox& mb, std::string_view author, std::string_view name, std::string_view blob) {
  requireMailbox(mb);
  if (author.empty()) throw std::invalid_argument("invalid_arg: author is required");
  const std::string kind = metaKind(name);
  const std::string plain = open(mb.key, fileAad(mb.libraryId, author, name), blob);
  // 头和正文各一行；正文是任意对象，不能走 parseNdjson（它会把第二行当 Change 校验）。
  const size_t nl = plain.find('\n');
  if (nl == std::string::npos) throw std::runtime_error("invalid_arg: mailbox meta file has no body");
  Json header;
  Json body;
  try {
    header = Json::parse(plain.substr(0, nl));
    body = Json::parse(plain.substr(nl + 1));
  } catch (const Json::exception&) {
    throw std::runtime_error("invalid_arg: mailbox meta file is not valid NDJSON");
  }
  if (!header.is_object() || !body.is_object()) {
    throw std::runtime_error("invalid_arg: mailbox meta file header and body must be objects");
  }
  if (requireHeaderString(header, "kind") != kind) {
    throw std::runtime_error("invalid_arg: mailbox header.kind does not match the file name");
  }
  if (requireHeaderString(header, "author") != author) {
    throw std::runtime_error("invalid_arg: mailbox header.author does not match the directory");
  }
  return body;
}

int64_t getPublishCursor(Database& db, std::string_view accountId) {
  auto v = db::getMeta(db, std::string(kMetaPubCursorPrefix) + std::string(accountId));
  if (!v) return 0;
  try {
    return std::stoll(*v);
  } catch (const std::exception&) {
    return 0;
  }
}

void setPublishCursor(Database& db, std::string_view accountId, int64_t seq) {
  db::setMeta(db, std::string(kMetaPubCursorPrefix) + std::string(accountId), std::to_string(seq));
}

int64_t clearPublishCursors(Database& db) {
  auto st = db.prepare("DELETE FROM meta WHERE key LIKE 'sync_pub_cursor:%'");
  st.step();
  return db.changes();
}

std::vector<PeerRecord> listPeers(Database& db) {
  auto st = db.prepare(
      "SELECT device_id, name, platform, last_seq, acked_seq, last_seen_at, hidden, locations "
      "FROM sync_peers ORDER BY device_id ASC");
  std::vector<PeerRecord> out;
  while (st.step()) {
    PeerRecord r;
    r.deviceId = st.columnText(0);
    r.name = st.columnText(1);
    r.platform = st.columnText(2);
    r.lastSeq = st.columnInt64(3);
    r.ackedSeq = st.columnInt64(4);
    r.lastSeenAt = st.columnInt64(5);
    r.hidden = st.columnInt64(6) != 0;
    r.locations = parseLocations(st.columnText(7));
    out.push_back(std::move(r));
  }
  return out;
}

void touchPeer(Database& db, const PeerInfo& info) {
  if (info.deviceId.empty()) throw std::invalid_argument("invalid_arg: deviceId is required");
  // 先试插入，再按给了值的字段更新——SQL 里没法在一条 UPSERT 里表达「这个字段
  // 有值才覆盖」，分两步反而最直白。
  {
    auto ins = db.prepare("INSERT OR IGNORE INTO sync_peers (device_id) VALUES (?)");
    ins.bindText(1, info.deviceId);
    ins.step();
  }
  std::string sets;
  auto add = [&](const std::string& col) { sets += sets.empty() ? "" : ", "; sets += col; };
  if (info.name) add("name = ?");
  if (info.platform) add("platform = ?");
  if (info.lastSeenAt) add("last_seen_at = ?");
  if (info.ackedSeq) add("acked_seq = MAX(acked_seq, ?)"); // 它读到的进度只增不减
  if (info.locations) add("locations = ?");
  if (sets.empty()) return;
  auto upd = db.prepare("UPDATE sync_peers SET " + sets + " WHERE device_id = ?");
  int col = 1;
  if (info.name) upd.bindText(col++, *info.name);
  if (info.platform) upd.bindText(col++, *info.platform);
  if (info.lastSeenAt) upd.bindInt64(col++, *info.lastSeenAt);
  if (info.ackedSeq) upd.bindInt64(col++, *info.ackedSeq);
  if (info.locations) upd.bindText(col++, dumpLocations(*info.locations));
  upd.bindText(col++, info.deviceId);
  upd.step();
}

void setPeerHidden(Database& db, std::string_view deviceId, bool hidden) {
  if (deviceId.empty()) throw std::invalid_argument("invalid_arg: deviceId is required");
  auto st = db.prepare("UPDATE sync_peers SET hidden = ? WHERE device_id = ?");
  st.bindInt64(1, hidden ? 1 : 0);
  st.bindText(2, deviceId);
  st.step();
}

void removePeer(Database& db, std::string_view deviceId) {
  if (deviceId.empty()) throw std::invalid_argument("invalid_arg: deviceId is required");
  auto st = db.prepare("DELETE FROM sync_peers WHERE device_id = ?");
  st.bindText(1, deviceId);
  st.step();
}

// meta 键 sync_retired_devices：JSON 数组，换下来的旧设备 id。
inline constexpr std::string_view kMetaRetiredDevices = "sync_retired_devices";

RotatedDevice rotateDeviceId(Database& db) {
  RotatedDevice out;
  out.previous = db::getMeta(db, db::kMetaDeviceId).value_or("");
  out.deviceId = util::uuidv7();
  db::setMeta(db, db::kMetaDeviceId, out.deviceId);
  if (!out.previous.empty() && out.previous != out.deviceId) {
    Json retired = Json::array();
    if (auto old = db::getMeta(db, kMetaRetiredDevices)) {
      try {
        Json parsed = Json::parse(*old);
        if (parsed.is_array()) retired = std::move(parsed);
      } catch (const Json::exception&) {
        // 坏了就当没有：这个清单只是给 UI 过滤用的，不值得为它让换 id 失败。
      }
    }
    if (std::find(retired.begin(), retired.end(), Json(out.previous)) == retired.end()) {
      retired.push_back(out.previous);
    }
    db::setMeta(db, kMetaRetiredDevices, retired.dump());
  }
  // 旧身份的接力行（§21.2）留着会被当成「另一台设备」，删掉；新身份下一次
  // nowplaying.set 会重新建行。
  if (!out.previous.empty()) {
    auto del = db.prepare("DELETE FROM now_playing WHERE device_id = ?");
    del.bindText(1, out.previous);
    del.step();
  }
  clearPublishCursors(db);
  return out;
}

std::vector<std::string> retiredDeviceIds(Database& db) {
  std::vector<std::string> out;
  auto raw = db::getMeta(db, kMetaRetiredDevices);
  if (!raw) return out;
  try {
    Json arr = Json::parse(*raw);
    if (!arr.is_array()) return out;
    for (const auto& v : arr) {
      if (v.is_string()) out.push_back(v.get<std::string>());
    }
  } catch (const Json::exception&) {
    // 同上：清单坏了当没有。
  }
  return out;
}

int64_t syncLogRows(Database& db) {
  const auto& list = syncEntities();
  if (list.empty()) return 0;
  std::string sql = "SELECT COUNT(*) FROM change_log WHERE entity IN (";
  for (size_t i = 0; i < list.size(); ++i) sql += (i == 0 ? "?" : ", ?");
  sql += ")";
  auto st = db.prepare(sql);
  int col = 1;
  for (const auto& e : list) st.bindText(col++, e);
  st.step();
  return st.columnInt64(0);
}

} // namespace yinxia::sync
