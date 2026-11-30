#include "event_bus.h"

#include "c_string.h"

namespace yinxia::core {
namespace {

std::string throttleKey(std::string_view type, std::string_view taskId) {
  return std::string(type) + "\x1f" + std::string(taskId);
}

} // namespace

void EventBus::setCallback(yx_event_fn fn, void* userData) {
  std::lock_guard<std::mutex> lock(mutex_);
  callback_ = fn;
  userData_ = userData;
}

void EventBus::emitThrottled(std::string_view type, std::string_view taskId, Json payload) {
  Json toSend;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!callback_) return; // 没人听就连序列化都省了
    auto key = throttleKey(type, taskId);
    auto now = Clock::now();
    auto it = lastSent_.find(key);
    if (it != lastSent_.end() && now - it->second < interval_) return;
    // 暂停的下载不会有收尾 emit 来清它的条目，暂停/继续几轮就攒一条。
    // 攒多了顺手把过了节流窗口的扫掉——它们留着也不会再压住谁。
    if (lastSent_.size() >= 256) {
      for (auto old = lastSent_.begin(); old != lastSent_.end();) {
        old = now - old->second >= interval_ ? lastSent_.erase(old) : std::next(old);
      }
    }
    lastSent_[key] = now;

    payload["type"] = std::string(type);
    toSend = std::move(payload);
  }
  dispatch(toSend);
}

void EventBus::emit(std::string_view type, std::string_view taskId, Json payload) {
  Json toSend;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!callback_) return;
    // 任务收尾了，把这个 taskId 的所有节流记录清掉：一是防止下一个同 id 的
    // 任务被上一轮的时间戳压住，二是这些条目不清理会随任务数无限增长。
    // 比较的是 "\x1f"+taskId 整个后缀，不是裸 taskId——否则 taskId 为空时
    // 每个键都会"匹配"，一次 done 把别的任务的节流状态也一起清了。
    const std::string suffix = std::string("\x1f") + std::string(taskId);
    for (auto it = lastSent_.begin(); it != lastSent_.end();) {
      it = (it->first.size() >= suffix.size() &&
            it->first.compare(it->first.size() - suffix.size(), suffix.size(), suffix) == 0)
               ? lastSent_.erase(it)
               : std::next(it);
    }
    payload["type"] = std::string(type);
    toSend = std::move(payload);
  }
  dispatch(toSend);
}

void EventBus::dispatch(const Json& payload) {
  // 回调在锁外调用：它会一路走到 Dart 侧，持锁期间阻塞住的话，正在发事件的
  // 工作线程会互相卡住。读 callback_ 要加锁，调用不要。
  yx_event_fn fn = nullptr;
  void* userData = nullptr;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    fn = callback_;
    userData = userData_;
  }
  if (!fn) return;
  // 这块内存**交给回调**，由它 yx_string_free（契约写在 yx/ffi.h 的 typedef
  // 上）。不能传一个局部 std::string 的 c_str()：Dart 侧的 NativeCallable
  // .listener 是异步的，等它读这个指针的时候本函数早已返回。
  char* text = ffi::dupCString(dumpJson(payload));
  if (!text) return; // 内存都分配不出来了，丢掉一条事件是这里能做的最好的事
  fn(text, userData);
}

} // namespace yinxia::core
