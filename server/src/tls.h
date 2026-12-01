#pragma once
#include <filesystem>
#include <optional>
#include <string>

namespace yinxia::server {

// yinxiad 的 TLS（requirements §8.6 / design.md §6.7「安全」）：编译时找到 OpenSSL
// 才有（CMake 的 YINXIA_SERVER_TLS），否则下面三个都是「没带 TLS」的空实现。

// 这个构建带不带 TLS。
bool tlsAvailable();

// 自签证书：[certPath] / [keyPath] 两个都在就直接用；缺一个就生成一对新的
// （EC P-256，CN=yinxiad，10 年）。失败返回 false，[error] 给人看。
bool ensureSelfSignedCert(const std::filesystem::path& certPath,
                          const std::filesystem::path& keyPath,
                          std::string& error);

// 证书的 SHA-256 指纹（对 DER 算），冒号分隔的大写十六进制——和
// `openssl x509 -fingerprint -sha256` 一个格式。客户端配对时固定它。读不了返回 nullopt。
std::optional<std::string> certificateFingerprint(const std::filesystem::path& certPath);

} // namespace yinxia::server
