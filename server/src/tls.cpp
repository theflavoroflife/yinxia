#include "tls.h"

#include <fstream>
#include <functional>
#include <memory>
#include <sstream>
#include <vector>

#ifdef YINXIA_HAVE_OPENSSL
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#endif

namespace yinxia::server {
namespace {

// 用 ifstream 读：filesystem::path 在 Windows 上认宽字符路径，OpenSSL 的
// BIO_new_file 走 fopen(narrow)，中文数据目录会打不开。
std::optional<std::string> readAll(const std::filesystem::path& p) {
  std::ifstream in(p, std::ios::binary);
  if (!in) return std::nullopt;
  std::ostringstream ss;
  ss << in.rdbuf();
  return ss.str();
}

bool writeAll(const std::filesystem::path& p, const std::string& content) {
  std::ofstream out(p, std::ios::binary | std::ios::trunc);
  if (!out) return false;
  out << content;
  return static_cast<bool>(out);
}

#ifdef YINXIA_HAVE_OPENSSL
std::string opensslError() {
  unsigned long e = ERR_get_error();
  return e ? ERR_error_string(e, nullptr) : "unknown openssl error";
}

struct BioDeleter {
  void operator()(BIO* b) const { BIO_free(b); }
};
struct X509Deleter {
  void operator()(X509* x) const { X509_free(x); }
};
struct PkeyDeleter {
  void operator()(EVP_PKEY* k) const { EVP_PKEY_free(k); }
};

std::optional<std::string> toPem(const std::function<bool(BIO*)>& writer) {
  std::unique_ptr<BIO, BioDeleter> bio(BIO_new(BIO_s_mem()));
  if (!bio || !writer(bio.get())) return std::nullopt;
  char* data = nullptr;
  long len = BIO_get_mem_data(bio.get(), &data);
  return std::string(data, static_cast<size_t>(len));
}
#endif

} // namespace

bool tlsAvailable() {
#ifdef YINXIA_HAVE_OPENSSL
  return true;
#else
  return false;
#endif
}

bool ensureSelfSignedCert(const std::filesystem::path& certPath,
                          const std::filesystem::path& keyPath,
                          std::string& error) {
#ifdef YINXIA_HAVE_OPENSSL
  std::error_code ec;
  if (std::filesystem::exists(certPath, ec) && std::filesystem::exists(keyPath, ec)) return true;

  // 只剩一个文件（上次写到一半断电）：全部重生成，别拿新 key 配旧证书。
  std::unique_ptr<EVP_PKEY, PkeyDeleter> pkey(EVP_PKEY_Q_keygen(nullptr, nullptr, "EC", "P-256"));
  if (!pkey) {
    error = opensslError();
    return false;
  }
  std::unique_ptr<X509, X509Deleter> x(X509_new());
  if (!x) {
    error = opensslError();
    return false;
  }
  X509_set_version(x.get(), 2);
  ASN1_INTEGER_set(X509_get_serialNumber(x.get()), 1);
  X509_gmtime_adj(X509_getm_notBefore(x.get()), -60 * 60); // 时钟差一小时内也生效
  X509_gmtime_adj(X509_getm_notAfter(x.get()), 10L * 365 * 24 * 60 * 60);
  X509_set_pubkey(x.get(), pkey.get());
  // OpenSSL 3 的 X509_get_subject_name 返回 const，不能往里加项：名字单独建，
  // X509_set_subject_name / set_issuer_name 会各拷一份。
  std::unique_ptr<X509_NAME, decltype(&X509_NAME_free)> name(X509_NAME_new(), &X509_NAME_free);
  if (!name ||
      !X509_NAME_add_entry_by_txt(name.get(), "CN", MBSTRING_ASC,
                                  reinterpret_cast<const unsigned char*>("yinxiad"), -1, -1,
                                  0) ||
      !X509_set_subject_name(x.get(), name.get()) ||
      !X509_set_issuer_name(x.get(), name.get())) {
    error = opensslError();
    return false;
  }
  // 客户端靠指纹固定而不是主机名（NAS 没有域名），SAN 只是让别的工具看着顺眼。
  if (X509_EXTENSION* ext = X509V3_EXT_conf_nid(nullptr, nullptr, NID_subject_alt_name,
                                                 "DNS:localhost,IP:127.0.0.1")) {
    X509_add_ext(x.get(), ext, -1);
    X509_EXTENSION_free(ext);
  }
  if (!X509_sign(x.get(), pkey.get(), EVP_sha256())) {
    error = opensslError();
    return false;
  }

  X509* rawCert = x.get();
  EVP_PKEY* rawKey = pkey.get();
  auto certPem = toPem([rawCert](BIO* b) { return PEM_write_bio_X509(b, rawCert) == 1; });
  auto keyPem = toPem([rawKey](BIO* b) {
    return PEM_write_bio_PrivateKey(b, rawKey, nullptr, nullptr, 0, nullptr, nullptr) == 1;
  });
  if (!certPem || !keyPem) {
    error = "serialize certificate failed";
    return false;
  }
  std::filesystem::create_directories(certPath.parent_path(), ec);
  if (!writeAll(keyPath, *keyPem) || !writeAll(certPath, *certPem)) {
    error = "cannot write " + certPath.string();
    return false;
  }
  return true;
#else
  (void)certPath;
  (void)keyPath;
  error = "this build has no TLS (OpenSSL not found at build time)";
  return false;
#endif
}

std::optional<std::string> certificateFingerprint(const std::filesystem::path& certPath) {
#ifdef YINXIA_HAVE_OPENSSL
  auto pem = readAll(certPath);
  if (!pem) return std::nullopt;
  std::unique_ptr<BIO, BioDeleter> bio(BIO_new_mem_buf(pem->data(), static_cast<int>(pem->size())));
  std::unique_ptr<X509, X509Deleter> x(PEM_read_bio_X509(bio.get(), nullptr, nullptr, nullptr));
  if (!x) return std::nullopt;
  unsigned char* der = nullptr;
  int derLen = i2d_X509(x.get(), &der);
  if (derLen <= 0) return std::nullopt;
  unsigned char md[EVP_MAX_MD_SIZE];
  unsigned int mdLen = 0;
  bool ok = EVP_Digest(der, static_cast<size_t>(derLen), md, &mdLen, EVP_sha256(), nullptr) == 1;
  OPENSSL_free(der);
  if (!ok) return std::nullopt;
  static const char* kHex = "0123456789ABCDEF";
  std::string out;
  for (unsigned int i = 0; i < mdLen; ++i) {
    if (i) out += ':';
    out += kHex[md[i] >> 4];
    out += kHex[md[i] & 0xf];
  }
  return out;
#else
  (void)certPath;
  return std::nullopt;
#endif
}

} // namespace yinxia::server
