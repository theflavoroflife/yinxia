#include "sync/change.h"

#include <algorithm>
#include <stdexcept>

namespace yinxia::sync {
namespace {

const std::vector<std::string>& entityList() {
  static const std::vector<std::string> kList = {
      std::string(kEntityFavorites),      std::string(kEntityPlaylists),
      std::string(kEntityPlaylistItems), std::string(kEntityHistory),
      std::string(kEntityPlayState),      std::string(kEntityRoots)}; // roots：§19.10.7
  return kList;
}

std::string requireString(const Json& j, const char* key) {
  auto it = j.find(key);
  if (it == j.end() || !it->is_string()) {
    throw std::runtime_error(std::string("invalid_arg: change.") + key + " must be a string");
  }
  return it->get<std::string>();
}

int64_t requireInt(const Json& j, const char* key) {
  auto it = j.find(key);
  if (it == j.end() || !it->is_number_integer()) {
    throw std::runtime_error(std::string("invalid_arg: change.") + key + " must be an integer");
  }
  return it->get<int64_t>();
}

} // namespace

const std::vector<std::string>& syncEntities() { return entityList(); }

bool isSyncEntity(std::string_view entity) {
  const auto& list = entityList();
  return std::find(list.begin(), list.end(), entity) != list.end();
}

Json changeToJson(const Change& c) {
  return Json{
      {"seq", c.seq},
      {"entity", c.entity},
      {"entityId", c.entityId},
      {"op", c.op},
      {"rev", c.rev},
      {"updatedAt", c.updatedAt},
      {"deviceId", c.deviceId},
      {"payload", c.payload ? *c.payload : Json(nullptr)},
  };
}

Change changeFromJson(const Json& j) {
  if (!j.is_object()) throw std::runtime_error("invalid_arg: change must be an object");
  Change c;
  if (auto it = j.find("seq"); it != j.end() && it->is_number_integer()) c.seq = it->get<int64_t>();
  c.entity = requireString(j, "entity");
  c.entityId = requireString(j, "entityId");
  c.op = requireString(j, "op");
  if (c.op != "upsert" && c.op != "delete" && c.op != kOpDetach) {
    throw std::runtime_error("invalid_arg: change.op must be upsert, delete or detach");
  }
  c.rev = requireInt(j, "rev");
  c.updatedAt = requireInt(j, "updatedAt");
  c.deviceId = requireString(j, "deviceId");
  if (auto it = j.find("payload"); it != j.end() && !it->is_null()) c.payload = *it;
  return c;
}

Verdict compareVersions(int64_t remoteAt,
                        std::string_view remoteDev,
                        int64_t localAt,
                        std::string_view localDev) {
  if (remoteAt != localAt) return remoteAt > localAt ? Verdict::kRemoteWins : Verdict::kLocalWins;
  int cmp = remoteDev.compare(localDev);
  if (cmp == 0) return Verdict::kSame;
  return cmp > 0 ? Verdict::kRemoteWins : Verdict::kLocalWins;
}

} // namespace yinxia::sync
