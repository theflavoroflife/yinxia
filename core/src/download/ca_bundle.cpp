// ca_bundle.h 的实现。只有 iOS 真正需要这里的代码，其余平台这个编译单元是空的
// （Windows / Android 的证书来源见头文件）。
#include "download/ca_bundle.h"

#if defined(__APPLE__) && TARGET_OS_IPHONE

#include <CoreFoundation/CoreFoundation.h>
#include <Security/SecTrust.h>
#include <string_view>

#include "util/base64.h"

namespace yinxia::download {

namespace {

// 一张 DER 证书转成 PEM：base64 每行 64 字符、首尾各一行标记（RFC 7468 §13）。
// mbed TLS 的解析器对行长不敏感，按规范写只是为了导出的东西能直接拿去看。
std::string derToPem(std::string_view der) {
  const std::string b64 = yinxia::util::base64Encode(der);
  std::string out = "-----BEGIN CERTIFICATE-----\n";
  for (size_t pos = 0; pos < b64.size(); pos += 64) {
    out += b64.substr(pos, 64);
    out += '\n';
  }
  out += "-----END CERTIFICATE-----\n";
  return out;
}

} // namespace

const std::string& systemCaBundlePem() {
  static const std::string pem = [] {
    std::string out;
    // SecTrustCopyAnchorCertificates 给的是系统信任库里的全部锚点（iOS 15 起）。
    // 用户自己装的描述文件证书不在其中——和 Android 只读 cacerts 目录的做法一致。
    CFArrayRef anchors = nullptr;
    if (SecTrustCopyAnchorCertificates(&anchors) != errSecSuccess || anchors == nullptr) {
      return out;
    }
    const CFIndex count = CFArrayGetCount(anchors);
    for (CFIndex i = 0; i < count; ++i) {
      // 数组里放的就是 SecCertificateRef；C 风格的强转是 Apple 自己示例的写法。
      CFDataRef der = SecCertificateCopyData(
          (SecCertificateRef)CFArrayGetValueAtIndex(anchors, i));
      if (der == nullptr) continue;
      out += derToPem(std::string_view(
          reinterpret_cast<const char*>(CFDataGetBytePtr(der)),
          static_cast<size_t>(CFDataGetLength(der))));
      CFRelease(der);
    }
    CFRelease(anchors);
    return out;
  }();
  return pem;
}

} // namespace yinxia::download

#endif // iOS
