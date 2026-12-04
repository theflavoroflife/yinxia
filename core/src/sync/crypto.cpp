#include "sync/crypto.h"

#include <algorithm>
#include <cstdio>
#include <cstring>

#include <mbedtls/ctr_drbg.h>
#include <mbedtls/entropy.h>
#include <mbedtls/gcm.h>
#include <mbedtls/pkcs5.h>

namespace yinxia::sync {
namespace {

std::string hexCode(int rc) {
  char buf[16];
  std::snprintf(buf, sizeof buf, "-0x%04X", -rc);
  return buf;
}

} // namespace

std::string fileAad(std::string_view libraryId, std::string_view author, std::string_view name) {
  std::string aad;
  aad.reserve(libraryId.size() + author.size() + name.size() + 2);
  aad.append(libraryId).push_back('\n');
  aad.append(author).push_back('\n');
  aad.append(name);
  return aad;
}

SyncKey deriveKey(std::string_view passphrase, const unsigned char* salt, size_t saltLen,
                  int64_t iterations) {
  if (iterations < 1 || iterations > UINT32_MAX) {
    throw std::runtime_error("invalid_arg: pbkdf2 iterations out of range");
  }
  SyncKey key{};
  // mbedtls 的迭代数是 unsigned int；口令里的 NUL 也算内容，所以传长度不传 C 串。
  const int rc = mbedtls_pkcs5_pbkdf2_hmac_ext(
      MBEDTLS_MD_SHA256, reinterpret_cast<const unsigned char*>(passphrase.data()),
      passphrase.size(), salt, saltLen, static_cast<unsigned int>(iterations),
      static_cast<uint32_t>(key.size()), key.data());
  if (rc != 0) throw std::runtime_error("internal: pbkdf2 failed " + hexCode(rc));
  return key;
}

void randomBytes(unsigned char* out, size_t len) {
  mbedtls_entropy_context entropy;
  mbedtls_ctr_drbg_context drbg;
  mbedtls_entropy_init(&entropy);
  mbedtls_ctr_drbg_init(&drbg);
  // 每次重新播种：调用频率是「每写一个文件一次」，不值得为省这点开销维护一个
  // 要加锁的全局上下文（线程支持只给了 mbedtls 自己的共享状态）。
  int rc = mbedtls_ctr_drbg_seed(&drbg, mbedtls_entropy_func, &entropy, nullptr, 0);
  if (rc == 0) rc = mbedtls_ctr_drbg_random(&drbg, out, len);
  mbedtls_ctr_drbg_free(&drbg);
  mbedtls_entropy_free(&entropy);
  if (rc != 0) throw std::runtime_error("internal: entropy source failed " + hexCode(rc));
}

std::string sealWithNonce(const SyncKey& key, std::string_view aad, std::string_view plaintext,
                          const unsigned char* nonce12) {
  std::string blob;
  blob.reserve(kYxsHeaderLen + plaintext.size() + kYxsTagLen);
  blob.append(kYxsMagic, kYxsMagicLen);
  blob.push_back('\0'); // flags
  blob.append(reinterpret_cast<const char*>(nonce12), kYxsNonceLen);
  const size_t ctAt = blob.size();
  blob.append(plaintext.size(), '\0');

  mbedtls_gcm_context gcm;
  mbedtls_gcm_init(&gcm);
  int rc = mbedtls_gcm_setkey(&gcm, MBEDTLS_CIPHER_ID_AES, key.data(), 256);
  if (rc == 0) {
    unsigned char tag[kYxsTagLen];
    rc = mbedtls_gcm_crypt_and_tag(&gcm, MBEDTLS_GCM_ENCRYPT, plaintext.size(), nonce12,
                                   kYxsNonceLen, reinterpret_cast<const unsigned char*>(aad.data()),
                                   aad.size(), reinterpret_cast<const unsigned char*>(plaintext.data()),
                                   reinterpret_cast<unsigned char*>(blob.data() + ctAt), kYxsTagLen, tag);
    if (rc == 0) blob.append(reinterpret_cast<const char*>(tag), kYxsTagLen);
  }
  mbedtls_gcm_free(&gcm);
  if (rc != 0) throw std::runtime_error("internal: gcm encrypt failed " + hexCode(rc));
  return blob;
}

std::string seal(const SyncKey& key, std::string_view aad, std::string_view plaintext) {
  unsigned char nonce[kYxsNonceLen];
  randomBytes(nonce, sizeof nonce);
  return sealWithNonce(key, aad, plaintext, nonce);
}

std::string open(const SyncKey& key, std::string_view aad, std::string_view blob) {
  if (blob.size() < kYxsHeaderLen + kYxsTagLen) {
    throw CryptoError(CryptoError::Reason::kBadFormat, "yxs blob too short");
  }
  if (blob.compare(0, kYxsMagicLen, kYxsMagic) != 0) {
    throw CryptoError(CryptoError::Reason::kBadFormat, "yxs magic mismatch");
  }
  if (blob[kYxsMagicLen] != '\0') {
    // 不认识的 flags 位：当坏文件跳过，不猜它的含义。
    throw CryptoError(CryptoError::Reason::kBadFormat, "yxs flags unsupported");
  }
  const unsigned char* nonce = reinterpret_cast<const unsigned char*>(blob.data()) + kYxsMagicLen + 1;
  const unsigned char* ct = nonce + kYxsNonceLen;
  const size_t ctLen = blob.size() - kYxsHeaderLen - kYxsTagLen;
  const unsigned char* tag = ct + ctLen;

  std::string plaintext(ctLen, '\0');
  mbedtls_gcm_context gcm;
  mbedtls_gcm_init(&gcm);
  int rc = mbedtls_gcm_setkey(&gcm, MBEDTLS_CIPHER_ID_AES, key.data(), 256);
  if (rc == 0) {
    rc = mbedtls_gcm_auth_decrypt(&gcm, ctLen, nonce, kYxsNonceLen,
                                  reinterpret_cast<const unsigned char*>(aad.data()), aad.size(), tag,
                                  kYxsTagLen, ct, reinterpret_cast<unsigned char*>(plaintext.data()));
  }
  mbedtls_gcm_free(&gcm);
  if (rc == MBEDTLS_ERR_GCM_AUTH_FAILED) {
    throw CryptoError(CryptoError::Reason::kTampered, "yxs authentication failed");
  }
  if (rc != 0) throw std::runtime_error("internal: gcm decrypt failed " + hexCode(rc));
  return plaintext;
}

} // namespace yinxia::sync
