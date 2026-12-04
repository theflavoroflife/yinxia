// 覆盖 core/src/sync/crypto.h 和 sync/library.h（design.md §19.10.4 / §19.10.5）：
//   1) PBKDF2-HMAC-SHA256 对 RFC 7914 §11 的向量（Mbed TLS 接得对不对）；
//   2) .yxs 封装对 McGrew & Viega 草案的 GCM 测试向量 13 / 14（AES-256、零密钥零
//      nonce——走 sealWithNonce 复现）；
//   3) 往返、换密钥 / 改 AAD / 翻转任意一个字节都解不开，坏格式报 kBadFormat；
//   4) library.json：建库 → 解锁得到同一把密钥；口令错 / keyCheck 被改 → nullopt；
//      字段缺失、算法名不对、版本不对 → invalid_arg；空口令拒绝。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "sync/crypto.h"
#include "sync/library.h"
#include "util/base64.h"

#include <array>
#include <chrono>
#include <optional>
#include <stdexcept>
#include <string>

#include <catch2/catch_test_macros.hpp>

using yinxia::Json;
using yinxia::sync::CryptoError;
using yinxia::sync::SyncKey;

namespace {

SyncKey zeroKey() {
  SyncKey k{};
  k.fill(0);
  return k;
}

std::string hex(std::string_view bytes) {
  static constexpr char kDigits[] = "0123456789abcdef";
  std::string out;
  for (unsigned char b : bytes) {
    out.push_back(kDigits[b >> 4]);
    out.push_back(kDigits[b & 15]);
  }
  return out;
}

int64_t systemMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

} // namespace

TEST_CASE("sync crypto: PBKDF2-HMAC-SHA256 matches RFC 7914 vectors", "[sync][crypto]") {
  // dkLen 我们固定 32 字节，所以只比向量的前 32 字节。
  auto k1 = yinxia::sync::deriveKey("passwd", reinterpret_cast<const unsigned char*>("salt"), 4, 1);
  CHECK(hex(std::string_view(reinterpret_cast<const char*>(k1.data()), k1.size())) ==
        "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc");

  // 口令里的 NUL 是内容的一部分：带 NUL 的口令和截断后的小写字母不是一回事。
  auto k2 = yinxia::sync::deriveKey(std::string("pass\0word", 8),
                                    reinterpret_cast<const unsigned char*>("salt"), 4, 1);
  CHECK(k2 != k1);

  // 80000 轮那条跑一遍（几百毫秒），确认轮数真的被用了。
  auto k3 = yinxia::sync::deriveKey("Password", reinterpret_cast<const unsigned char*>("NaCl"), 4,
                                    80000);
  CHECK(hex(std::string_view(reinterpret_cast<const char*>(k3.data()), k3.size())) ==
        "4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56");
  CHECK_THROWS_AS(yinxia::sync::deriveKey("x", nullptr, 0, 0), std::runtime_error);
}

TEST_CASE("sync crypto: yxs container matches AES-256-GCM test vectors 13 and 14",
          "[sync][crypto]") {
  const SyncKey key = zeroKey();
  const unsigned char nonce[12] = {};
  // 向量 13：空明文、空 AAD → 标签 530f8afb...
  std::string v13 = yinxia::sync::sealWithNonce(key, "", "", nonce);
  CHECK(v13.size() == yinxia::sync::kYxsHeaderLen + 16);
  CHECK(v13.compare(0, 4, "YXS1") == 0);
  CHECK(v13[4] == '\0');
  CHECK(hex(v13.substr(yinxia::sync::kYxsHeaderLen)) == "530f8afbc74536b9a963b4f1c4cb738b");

  // 向量 14：16 字节零明文 → 密文 cea7403d...，标签 d0d1c8a7...
  std::string v14 = yinxia::sync::sealWithNonce(key, "", std::string(16, '\0'), nonce);
  CHECK(hex(v14.substr(yinxia::sync::kYxsHeaderLen, 16)) == "cea7403d4d606b6e074ec5d3baf39d18");
  CHECK(hex(v14.substr(yinxia::sync::kYxsHeaderLen + 16)) == "d0d1c8a799996bf0265b98b5d48ab919");
}

TEST_CASE("sync crypto: seal/open round trip binds key, AAD and every byte", "[sync][crypto]") {
  SyncKey key = zeroKey();
  key[0] = 0x2b;
  const std::string aad = yinxia::sync::fileAad("lib-1", "dev-A", "seg-000000000001-000000000500.yxs");
  CHECK(aad == "lib-1\ndev-A\nseg-000000000001-000000000500.yxs");
  const std::string plaintext =
      "{\"kind\":\"segment\",\"schema\":1}\n{\"entity\":\"favorites\",\"op\":\"upsert\"}\n";

  std::string blob = yinxia::sync::seal(key, aad, plaintext);
  CHECK(blob.size() == yinxia::sync::kYxsHeaderLen + plaintext.size() + 16);
  CHECK(yinxia::sync::open(key, aad, blob) == plaintext);

  // 同一密钥两次封装 nonce 不同 → 密文不同（随机源在干活）。
  CHECK(yinxia::sync::seal(key, aad, plaintext) != blob);

  // 换密钥、换 AAD（别的库 / 别的作者 / 改过文件名）都解不开，且是 kTampered。
  SyncKey other = key;
  other[31] ^= 1;
  CHECK_THROWS_AS(yinxia::sync::open(other, aad, blob), CryptoError);
  for (const std::string& bad : {yinxia::sync::fileAad("lib-2", "dev-A", "seg-000000000001-000000000500.yxs"),
                                 yinxia::sync::fileAad("lib-1", "dev-B", "seg-000000000001-000000000500.yxs"),
                                 yinxia::sync::fileAad("lib-1", "dev-A", "snap-000000000500.yxs"), std::string()}) {
    try {
      yinxia::sync::open(key, bad, blob);
      FAIL("open should have thrown");
    } catch (const CryptoError& e) {
      CHECK(e.reason() == CryptoError::Reason::kTampered);
    }
  }

  // nonce、密文、标签里任何一位翻掉都解不开。
  for (size_t i = 5; i < blob.size(); ++i) {
    std::string damaged = blob;
    damaged[i] = static_cast<char>(damaged[i] ^ 0x01);
    CHECK_THROWS_AS(yinxia::sync::open(key, aad, damaged), CryptoError);
  }

  // 坏格式：太短、magic 不对、flags 不认识——是 kBadFormat 不是 kTampered。
  auto reasonOf = [&](std::string_view bad) {
    try {
      yinxia::sync::open(key, aad, bad);
    } catch (const CryptoError& e) {
      return e.reason();
    }
    return CryptoError::Reason::kTampered; // 没抛就让它和下面的期望对不上
  };
  CHECK(reasonOf("") == CryptoError::Reason::kBadFormat);
  CHECK(reasonOf(std::string(yinxia::sync::kYxsHeaderLen + 15, '\0')) ==
        CryptoError::Reason::kBadFormat);
  std::string badMagic = blob;
  badMagic[3] = '2';
  CHECK(reasonOf(badMagic) == CryptoError::Reason::kBadFormat);
  std::string badFlags = blob;
  badFlags[4] = '\x01';
  CHECK(reasonOf(badFlags) == CryptoError::Reason::kBadFormat);

  // 空明文也要能往返。
  std::string empty = yinxia::sync::seal(key, "a\nb\nc", "");
  CHECK(yinxia::sync::open(key, "a\nb\nc", empty).empty());
}

TEST_CASE("sync crypto: randomBytes is fresh on every call", "[sync][crypto]") {
  std::array<unsigned char, 16> a{}, b{};
  yinxia::sync::randomBytes(a.data(), a.size());
  yinxia::sync::randomBytes(b.data(), b.size());
  CHECK(a != b);
  CHECK(a != std::array<unsigned char, 16>{});
}

TEST_CASE("library.json: create, parse and unlock with the right passphrase", "[sync][crypto]") {
  auto made = yinxia::sync::createLibrary("correct horse battery staple", "dev-A");
  CHECK(made.header.libraryId.size() == 36);
  CHECK(made.header.iterations == yinxia::sync::kDefaultKdfIterations);
  CHECK(made.header.createdBy == "dev-A");
  CHECK(made.header.createdAt <= systemMs() + 1000);

  Json j = Json::parse(made.json, nullptr, false);
  REQUIRE(j.is_object());
  CHECK(j["format"] == "yinxia-sync");
  CHECK(j["version"] == 1);
  CHECK(j["libraryId"] == made.header.libraryId);
  CHECK(j["kdf"]["alg"] == "pbkdf2-sha256");
  CHECK(j["kdf"]["salt"].get<std::string>().size() == 24); // 16 字节 → 24 个字符
  CHECK_FALSE(j.contains("key"));

  // 重新解析得到同一份 header；dump 是稳定的（两台设备写出的文件逐字节相同）。
  auto parsed = yinxia::sync::parseLibraryJson(made.json);
  CHECK(parsed.libraryId == made.header.libraryId);
  CHECK(parsed.saltBase64 == made.header.saltBase64);
  CHECK(yinxia::sync::libraryToJson(parsed).dump() == made.json);

  // 同一个口令解锁得到同一把密钥；keyCheck 用它解得开、解出来是那个常量。
  auto key = yinxia::sync::unlockLibrary(made.json, "correct horse battery staple");
  REQUIRE(key.has_value());
  CHECK(*key == made.key);
  const auto check = *yinxia::util::base64Decode(made.header.keyCheckBase64);
  const std::string checkAad = made.header.libraryId + "\nkeycheck";
  CHECK(yinxia::sync::open(*key, checkAad, check) == yinxia::sync::kKeyCheckPlaintext);
  // nonce 每次随机：同一把密钥再算一次 keyCheck，密文不同但照样解得开。
  const std::string again = yinxia::sync::makeKeyCheck(*key, made.header.libraryId);
  CHECK(again != made.header.keyCheckBase64);
  CHECK(yinxia::sync::open(*key, checkAad, *yinxia::util::base64Decode(again)) ==
        yinxia::sync::kKeyCheckPlaintext);

  // 口令错 → nullopt，不抛。
  CHECK_FALSE(yinxia::sync::unlockLibrary(made.json, "wrong").has_value());
  CHECK_FALSE(yinxia::sync::unlockLibrary(made.json, "").has_value());

  // keyCheck 被改一个字节（解不开）→ nullopt：当作口令不对，而不是崩。
  std::string damaged = made.json;
  damaged[damaged.find("keyCheck") + 13] = damaged[damaged.find("keyCheck") + 13] == 'A' ? 'B' : 'A';
  CHECK_FALSE(yinxia::sync::unlockLibrary(damaged, "correct horse battery staple").has_value());

  // 两个库同样的口令，盐不同 → 密钥不同。
  auto other = yinxia::sync::createLibrary("correct horse battery staple", "dev-B");
  CHECK(other.key != made.key);
  CHECK(other.header.libraryId != made.header.libraryId);
}

TEST_CASE("library.json: malformed files are rejected with invalid_arg", "[sync][crypto]") {
  auto made = yinxia::sync::createLibrary("pw", "dev-A");
  auto reject = [&](const std::string& text) {
    try {
      yinxia::sync::parseLibraryJson(text);
    } catch (const std::runtime_error& e) {
      CHECK(std::string(e.what()).rfind("invalid_arg:", 0) == 0);
      return true;
    }
    return false;
  };
  CHECK(reject(""));
  CHECK(reject("not json"));
  CHECK(reject("[]"));
  Json j = Json::parse(made.json);
  auto bad = j;
  bad["format"] = "something-else";
  CHECK(reject(bad.dump()));
  bad = j;
  bad["version"] = 2;
  CHECK(reject(bad.dump()));
  bad = j;
  bad["kdf"]["alg"] = "argon2id";
  CHECK(reject(bad.dump()));
  bad = j;
  bad["kdf"]["iterations"] = 0;
  CHECK(reject(bad.dump()));
  bad = j;
  bad["kdf"]["salt"] = "not base64!";
  CHECK(reject(bad.dump()));
  bad = j;
  bad["keyCheck"] = "***";
  CHECK(reject(bad.dump()));
  bad = j;
  bad.erase("libraryId");
  CHECK(reject(bad.dump()));

  CHECK_THROWS_AS(yinxia::sync::createLibrary("", "dev-A"), std::runtime_error);
}
