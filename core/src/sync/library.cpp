#include "sync/library.h"

#include <array>
#include <chrono>
#include <stdexcept>

#include "util/base64.h"
#include "util/uuidv7.h"

namespace yinxia::sync {
namespace {

int64_t nowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

std::string keyCheckAad(std::string_view libraryId) {
  std::string aad(libraryId);
  aad += "\nkeycheck";
  return aad;
}

} // namespace

Json libraryToJson(const LibraryHeader& h) {
  return Json{{"format", kLibraryFormat},
              {"version", kLibraryVersion},
              {"libraryId", h.libraryId},
              {"createdAt", h.createdAt},
              {"createdBy", h.createdBy},
              {"kdf", Json{{"alg", kKdfAlg}, {"iterations", h.iterations}, {"salt", h.saltBase64}}},
              {"keyCheck", h.keyCheckBase64}};
}

LibraryHeader parseLibraryJson(std::string_view text) {
  Json j = Json::parse(text, nullptr, false);
  if (j.is_discarded() || !j.is_object()) {
    throw std::runtime_error("invalid_arg: library.json is not a JSON object");
  }
  auto str = [&](const char* key) -> std::string {
    auto it = j.find(key);
    if (it == j.end() || !it->is_string() || it->get_ref<const std::string&>().empty()) {
      throw std::runtime_error(std::string("invalid_arg: library.json missing ") + key);
    }
    return it->get<std::string>();
  };
  if (str("format") != kLibraryFormat) {
    throw std::runtime_error("invalid_arg: library.json format mismatch");
  }
  if (!j.contains("version") || !j["version"].is_number_integer() ||
      j["version"].get<int64_t>() != kLibraryVersion) {
    throw std::runtime_error("invalid_arg: unsupported library.json version");
  }
  LibraryHeader h;
  h.libraryId = str("libraryId");
  h.createdAt = j.value("createdAt", int64_t{0});
  h.createdBy = j.value("createdBy", std::string{});
  const auto kdf = j.find("kdf");
  if (kdf == j.end() || !kdf->is_object() || kdf->value("alg", std::string{}) != kKdfAlg) {
    throw std::runtime_error("invalid_arg: library.json kdf must be " + std::string(kKdfAlg));
  }
  h.iterations = kdf->value("iterations", int64_t{0});
  if (h.iterations < 1) {
    throw std::runtime_error("invalid_arg: library.json kdf iterations missing");
  }
  h.saltBase64 = kdf->value("salt", std::string{});
  auto salt = util::base64Decode(h.saltBase64);
  if (!salt || salt->size() < 8) {
    throw std::runtime_error("invalid_arg: library.json kdf salt invalid");
  }
  h.keyCheckBase64 = str("keyCheck");
  if (!util::base64Decode(h.keyCheckBase64)) {
    throw std::runtime_error("invalid_arg: library.json keyCheck is not base64");
  }
  return h;
}

std::string makeKeyCheck(const SyncKey& key, std::string_view libraryId) {
  return util::base64Encode(seal(key, keyCheckAad(libraryId), kKeyCheckPlaintext));
}

CreatedLibrary createLibrary(std::string_view passphrase, std::string_view deviceId) {
  if (passphrase.empty()) throw std::runtime_error("invalid_arg: passphrase must not be empty");
  CreatedLibrary made;
  made.header.libraryId = util::uuidv7();
  made.header.createdAt = nowMs();
  made.header.createdBy = deviceId;
  made.header.iterations = kDefaultKdfIterations;
  std::array<unsigned char, kSaltLen> salt{};
  randomBytes(salt.data(), salt.size());
  made.header.saltBase64 = util::base64Encode(
      std::string_view(reinterpret_cast<const char*>(salt.data()), salt.size()));
  made.key = deriveKey(passphrase, salt.data(), salt.size(), made.header.iterations);
  made.header.keyCheckBase64 = makeKeyCheck(made.key, made.header.libraryId);
  made.json = libraryToJson(made.header).dump();
  return made;
}

std::optional<SyncKey> unlockLibrary(std::string_view text, std::string_view passphrase) {
  const LibraryHeader h = parseLibraryJson(text);
  const auto salt = *util::base64Decode(h.saltBase64); // parse 已校验过
  const auto key = deriveKey(passphrase, reinterpret_cast<const unsigned char*>(salt.data()),
                             salt.size(), h.iterations);
  const auto check = *util::base64Decode(h.keyCheckBase64);
  try {
    open(key, keyCheckAad(h.libraryId), check);
  } catch (const CryptoError&) {
    return std::nullopt; // 口令不对（或文件坏了）：对调用方都是「解不开」
  }
  return key;
}

} // namespace yinxia::sync
