#pragma once
#include <chrono>
#include <cstdint>
#include <mutex>
#include <string>
#include <unordered_map>

#include "util/json.h"
#include "yx/ffi.h"

namespace yinxia::core {

// design.md §4.3：把内部事件序列化成一行 JSON 交给 yx_event_fn。
//
// 两条规则来自 §4.3：
//   - 同类进度事件节流到 250ms 一次（高频 JSON 解析会拖慢 Dart 侧）；
//   - `*.done` / `*.error` 必发且只发一次，不受节流影响。
// 节流键是 (type, taskId)：同一次扫描的 scan.progress 互相节流，两次并发扫描
// 之间互不影响。
//
// emit 可能被任意工作线程调用，所以内部自带锁；回调本身的线程安全由调用方
// 负责（Dart 侧用 NativeCallable.listener）。
class EventBus {
 public:
  using Clock = std::chrono::steady_clock;

  void setCallback(yx_event_fn fn, void* userData);

  // 节流事件。payload 必须是 object，函数会往里塞上 "type"。
  // taskId 为空表示该类事件全局共用一个节流窗口。
  void emitThrottled(std::string_view type, std::string_view taskId, Json payload);

  // 必发事件（done / error / 状态变更）。同时清掉对应 (type 前缀, taskId) 的
  // 节流记录，避免"任务结束后又补发一条迟到的 progress"。
  void emit(std::string_view type, std::string_view taskId, Json payload);

  // 节流窗口；测试会把它调小。
  void setThrottleInterval(std::chrono::milliseconds interval) {
    std::lock_guard<std::mutex> lock(mutex_);
    interval_ = interval;
  }

 private:
  void dispatch(const Json& payload);

  std::mutex mutex_;
  yx_event_fn callback_ = nullptr;
  void* userData_ = nullptr;
  std::chrono::milliseconds interval_{250};
  std::unordered_map<std::string, Clock::time_point> lastSent_;
};

} // namespace yinxia::core
