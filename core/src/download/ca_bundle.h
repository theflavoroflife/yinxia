/* core/src/download/ca_bundle.h
 * HTTPS 用的根证书从哪来（design.md §16.6、§20.3）。文件头：这一对文件只回答
 * 一个问题——「这个平台上 curl 校验服务端证书时该信哪些根证书」。
 *
 *   Windows   不用管：curl 走 Schannel，证书在系统库里（core/CMakeLists.txt）。
 *   Android   不用管：运行时把 CURLOPT_CAPATH 指向系统的 cacerts 目录
 *             （http_client.cpp 的 androidCaPath）。
 *   iOS       没有可读的目录，也没有随包的 bundle：从 Security.framework 把系统
 *             信任的根证书导出来，拼成一个 PEM（本文件的 systemCaBundlePem），
 *             http_client.cpp 再经 CURLOPT_CAINFO_BLOB 交给 curl。
 */
#pragma once

#include <string>

namespace yinxia::download {

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

#if defined(__APPLE__) && TARGET_OS_IPHONE
// 系统信任的全部根证书，一张一段 `-----BEGIN CERTIFICATE-----` 的 PEM，进程内只
// 导出一次。导不出来（系统接口报错）返回空串，调用方按「没有证书」处理。
const std::string& systemCaBundlePem();
#endif

} // namespace yinxia::download
