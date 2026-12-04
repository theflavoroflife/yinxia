#pragma once
#include <array>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <string_view>

namespace yinxia::sync {

// 投递箱同步的加密原语（design.md §19.10.4）。后端是 vendored 的 Mbed TLS 3.6 LTS
// （third_party/mbedtls，各平台都编，见 CMakeLists）：
//   · 口令 → 密钥：PBKDF2-HMAC-SHA256，轮数和盐写在 library.json 里（sync/library.h）；
//   · 文件加密：AES-256-GCM，密钥只放在内存（CoreContext），落盘的只有密文。
//
// .yxs 文件的字节布局（§19.10.5）：
//   "YXS1"(4) | flags(1，恒 0) | nonce(12) | AES-256-GCM 密文(n) | tag(16)
// AAD = 库 id + "\n" + 作者设备 id + "\n" + 文件名。把 AAD 绑进认证标签，等于
// 「把 A 设备的分段改名成 B 设备的」或「把别的库的文件挪进来」都会解不开——
// 这正是投递箱模型要防的事：目录名就是身份，没有服务器替你核对。
//
// 解不开只有两种原因，对上层来说是两种处置：格式根本不对（kBadFormat，当坏文件
// 跳过）和密钥不对 / 字节被改过（kTampered，跳过并且**不**推进该作者的游标）。
// 投递箱没有重传，能做的就只有「别被它带偏」。

using SyncKey = std::array<unsigned char, 32>;

inline constexpr char kYxsMagic[] = "YXS1"; // 4 字节，不含结尾的 0
inline constexpr size_t kYxsMagicLen = 4;
inline constexpr size_t kYxsNonceLen = 12;
inline constexpr size_t kYxsTagLen = 16;
inline constexpr size_t kYxsHeaderLen = kYxsMagicLen + 1 + kYxsNonceLen; // magic + flags + nonce

class CryptoError : public std::runtime_error {
 public:
  enum class Reason { kBadFormat, kTampered };
  CryptoError(Reason reason, const std::string& what) : std::runtime_error(what), reason_(reason) {}
  Reason reason() const noexcept { return reason_; }

 private:
  Reason reason_;
};

/// 文件的 AAD。三段之间用换行分隔——设备 id 和文件名里都不会有换行，所以不需要
/// 转义；keyCheck 用的固定 AAD 见 library.h。
std::string fileAad(std::string_view libraryId, std::string_view author, std::string_view name);

/// PBKDF2-HMAC-SHA256。[iterations] 来自 library.json，不在这里写死——将来调高
/// 轮数时旧库还解得开。
SyncKey deriveKey(std::string_view passphrase, const unsigned char* salt, size_t saltLen,
                  int64_t iterations);

/// 加密并封装成 .yxs；nonce 每次随机。[aad] 为空串也合法（GCM 允许无 AAD），
/// 但投递箱的调用方永远会传。
std::string seal(const SyncKey& key, std::string_view aad, std::string_view plaintext);

/// 同上，nonce 由调用方给——只给单测用（要复现固定向量）。
std::string sealWithNonce(const SyncKey& key, std::string_view aad, std::string_view plaintext,
                          const unsigned char* nonce12);

/// 解开 .yxs。magic / 长度 / flags 不对抛 kBadFormat；认证失败抛 kTampered。
std::string open(const SyncKey& key, std::string_view aad, std::string_view blob);

/// 系统熵（CTR_DRBG 每次重新播种）：给盐和 nonce 用。
void randomBytes(unsigned char* out, size_t len);

} // namespace yinxia::sync
