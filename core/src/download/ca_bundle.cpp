// ca_bundle.h 的实现。只有 iOS 真正需要这里的代码，其余平台这个编译单元是空的
// （Windows / Android 的证书来源见头文件）。根证书包本身是配置期嵌进来的
// （core/CMakeLists.txt），这里只是把它包成 std::string。
#include "download/ca_bundle.h"

#if defined(__APPLE__) && TARGET_OS_IPHONE

#include "generated/download/ca_bundle_pem.h"

namespace yinxia::download {

const std::string& bundledCaBundlePem() {
  static const std::string pem(kYinxiaCaBundlePem);
  return pem;
}

} // namespace yinxia::download

#endif // iOS
