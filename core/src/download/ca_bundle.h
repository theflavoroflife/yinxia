/* core/src/download/ca_bundle.h
 * HTTPS 用的根证书从哪来（design.md §16.6、§20.3）。文件头：这一对文件只回答
 * 一个问题——「这个平台上 curl 校验服务端证书时该信哪些根证书」。
 *
 *   Windows   不用管：curl 走 Schannel，证书在系统库里（core/CMakeLists.txt）。
 *   Android   不用管：运行时把 CURLOPT_CAPATH 指向系统的 cacerts 目录
 *             （http_client.cpp 的 androidCaPath）。
 *   iOS       读不到系统 CA 目录，也没有公开接口能枚举系统信任库
 *             （SecTrustCopyAnchorCertificates 只有 macOS 有），所以用编译期嵌进
 *             核心的 Mozilla 根证书包（third_party/cacert/cacert.pem，经
 *             generated/download/ca_bundle_pem.h 进来），http_client.cpp 再经
 *             CURLOPT_CAINFO_BLOB 交给 curl。
 */
#pragma once

#include <string>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

namespace yinxia::download {

#if defined(__APPLE__) && TARGET_OS_IPHONE
// 编译期嵌入的根证书包（PEM，一张一段 `-----BEGIN CERTIFICATE-----`）。
// 第三方签发的网站（Jamendo、Internet Archive、Google、百度……）都在这包里；
// 用户自己装的描述文件证书不在——和 Android 只读 cacerts 目录的做法一致。
const std::string& bundledCaBundlePem();
#endif

} // namespace yinxia::download
