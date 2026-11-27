#pragma once
#include <string>

namespace yinxia::core {

struct Paths {
  std::string dataDir;
};

// design.md §14.1：持有一次 yx_init 的全部可变状态。
// 目前只有路径配置；db 连接池、线程池、EventBus 等随对应模块落地逐步补充进来，
// 但这个结构体的"核心生命周期容器"定位不要变——所有模块通过它拿到自己需要的资源，
// 不允许互相持有对方的全局单例。
struct CoreContext {
  Paths paths;
};

} // namespace yinxia::core
