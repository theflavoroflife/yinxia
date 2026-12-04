#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>

#include "sync/crypto.h"
#include "util/json.h"

namespace yinxia::sync {

// library.json（design.md §19.10.4）：同步库的「身份证」，明文放在 syncHome 根上。
// 里面只有派生密钥要用的东西——盐、轮数、库 id、校验块——**没有密钥**：
// 口令在用户的安全存储里（Dart 侧），密钥只在内存里。
//
//   {"format":"yinxia-sync","version":1,"libraryId":"<UUIDv7>","createdAt":<ms>,
//    "createdBy":"<deviceId>","kdf":{"alg":"pbkdf2-sha256","iterations":600000,
//                                   "salt":"<base64 16B>"},
//    "keyCheck":"<base64：用派生密钥把常量 yinxia-key-check 按 .yxs 封装>"}
//
// keyCheck 的用处是「解锁时知道口令对不对」：GCM 的标签就是校验。它的 AAD 固定
// 成 `<libraryId>\nkeycheck`，和文件 AAD（三段）不会撞。
//
// 字段顺序即 nlohmann::json 的默认字典序（fmt 输出是按 key 排序的），所以同一份
// header 在任何平台上 dump 出来的字节都一样——两台设备写出的 library.json 可以
// 直接逐字节比较。

inline constexpr std::string_view kLibraryFormat = "yinxia-sync";
inline constexpr int64_t kLibraryVersion = 1;
inline constexpr std::string_view kKdfAlg = "pbkdf2-sha256";
inline constexpr int64_t kDefaultKdfIterations = 600000;
inline constexpr size_t kSaltLen = 16;
inline constexpr char kKeyCheckPlaintext[] = "yinxia-key-check";

struct LibraryHeader {
  std::string libraryId;
  int64_t createdAt = 0;
  std::string createdBy;
  int64_t iterations = kDefaultKdfIterations;
  std::string saltBase64;
  std::string keyCheckBase64;
};

Json libraryToJson(const LibraryHeader& h);

/// 解析并校验 library.json 文本。任何不对都抛 invalid_arg（文件是从远端读来的，
/// 不能假定它完好）。
LibraryHeader parseLibraryJson(std::string_view text);

struct CreatedLibrary {
  LibraryHeader header;
  std::string json; // 落盘用的文本（libraryToJson(header).dump()）
  SyncKey key;
};

/// 新建一个库：生成 UUIDv7 库 id、随机盐，派生密钥并算出 keyCheck。
/// 口令为空直接拒绝——空口令的库等于谁都能解。
CreatedLibrary createLibrary(std::string_view passphrase, std::string_view deviceId);

/// 用口令解锁一个库：口令对返回密钥，不对返回 nullopt（keyCheck 解不开）。
/// library.json 本身坏了抛 invalid_arg。
std::optional<SyncKey> unlockLibrary(std::string_view text, std::string_view passphrase);

/// 派生密钥对应的 keyCheck（base64 的 .yxs 封装）。
std::string makeKeyCheck(const SyncKey& key, std::string_view libraryId);

} // namespace yinxia::sync
