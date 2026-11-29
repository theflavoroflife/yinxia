// design.md §4.3 的事件出口：节流 + 必发事件的行为约定。
#include <catch2/catch_test_macros.hpp>

#include <chrono>
#include <string>
#include <thread>
#include <vector>

#include <nlohmann/json.hpp>

#include "ffi/event_bus.h"

using nlohmann::json;
using yinxia::core::EventBus;

namespace {

struct Sink {
  std::vector<json> events;

  static void onEvent(const char* text, void* userData) {
    static_cast<Sink*>(userData)->events.push_back(json::parse(text));
    // 所有权转移，见 yx/ffi.h 的 yx_event_fn。
    yx_string_free(const_cast<char*>(text));
  }

  size_t size() const { return events.size(); }
};

// EventBus 带 mutex，不可拷贝也不可移动，所以只能原地构造后再初始化。
void initBus(EventBus& bus, Sink& sink, std::chrono::milliseconds interval) {
  bus.setCallback(&Sink::onEvent, &sink);
  bus.setThrottleInterval(interval);
}

} // namespace

TEST_CASE("event bus without callback is a no-op", "[event_bus]") {
  EventBus bus;
  // 没设回调时核心内部照样会 emit，这里只要求不崩、不抛。
  REQUIRE_NOTHROW(bus.emitThrottled("scan.progress", "t1", json{{"done", 1}}));
  REQUIRE_NOTHROW(bus.emit("scan.done", "t1", json{{"total", 1}}));
}

TEST_CASE("event bus injects type into payload", "[event_bus]") {
  Sink sink;
  EventBus bus;
  initBus(bus, sink, std::chrono::milliseconds(0));

  bus.emit("scan.done", "t1", json{{"total", 7}});

  REQUIRE(sink.size() == 1);
  CHECK(sink.events[0]["type"] == "scan.done");
  CHECK(sink.events[0]["total"] == 7);
}

TEST_CASE("event bus throttles repeated progress events", "[event_bus]") {
  Sink sink;
  EventBus bus;
  initBus(bus, sink, std::chrono::milliseconds(250));

  for (int i = 0; i < 5; ++i) {
    bus.emitThrottled("scan.progress", "t1", json{{"done", i}});
  }

  // 窗口内只放第一条过去，后面四条被压掉。
  REQUIRE(sink.size() == 1);
  CHECK(sink.events[0]["done"] == 0);
}

TEST_CASE("event bus lets a progress event through after the window", "[event_bus]") {
  Sink sink;
  EventBus bus;
  initBus(bus, sink, std::chrono::milliseconds(20));

  bus.emitThrottled("scan.progress", "t1", json{{"done", 1}});
  bus.emitThrottled("scan.progress", "t1", json{{"done", 2}});
  std::this_thread::sleep_for(std::chrono::milliseconds(40));
  bus.emitThrottled("scan.progress", "t1", json{{"done", 3}});

  REQUIRE(sink.size() == 2);
  CHECK(sink.events[0]["done"] == 1);
  CHECK(sink.events[1]["done"] == 3);
}

TEST_CASE("event bus throttles per task id", "[event_bus]") {
  Sink sink;
  EventBus bus;
  initBus(bus, sink, std::chrono::milliseconds(250));

  // 两次并发扫描各自有自己的节流窗口，不应该互相压制。
  bus.emitThrottled("scan.progress", "t1", json{{"done", 1}});
  bus.emitThrottled("scan.progress", "t2", json{{"done", 1}});
  bus.emitThrottled("scan.progress", "t1", json{{"done", 2}});

  REQUIRE(sink.size() == 2);
}

TEST_CASE("event bus throttles per type", "[event_bus]") {
  Sink sink;
  EventBus bus;
  initBus(bus, sink, std::chrono::milliseconds(250));

  bus.emitThrottled("scan.progress", "t1", json{{"done", 1}});
  bus.emitThrottled("download.progress", "t1", json{{"done", 1}});

  REQUIRE(sink.size() == 2);
}

TEST_CASE("event bus never throttles must-send events", "[event_bus]") {
  Sink sink;
  EventBus bus;
  initBus(bus, sink, std::chrono::milliseconds(250));

  bus.emit("scan.done", "t1", json{{"n", 1}});
  bus.emit("scan.done", "t1", json{{"n", 2}});
  bus.emit("scan.error", "t1", json{{"n", 3}});

  REQUIRE(sink.size() == 3);
}

TEST_CASE("must-send event clears throttle state for its task", "[event_bus]") {
  Sink sink;
  EventBus bus;
  initBus(bus, sink, std::chrono::milliseconds(250));

  bus.emitThrottled("scan.progress", "t1", json{{"done", 1}});
  bus.emitThrottled("scan.progress", "t2", json{{"done", 1}});
  REQUIRE(sink.size() == 2);

  // t1 收尾：t1 的节流记录清掉，t2 的保留。
  bus.emit("scan.done", "t1", json{{"total", 1}});
  bus.emitThrottled("scan.progress", "t1", json{{"done", 2}});
  bus.emitThrottled("scan.progress", "t2", json{{"done", 2}});

  REQUIRE(sink.size() == 4);
  CHECK(sink.events[2]["type"] == "scan.done");
  CHECK(sink.events[3]["type"] == "scan.progress");
  CHECK(sink.events[3]["done"] == 2);
}

TEST_CASE("empty task id does not clear other tasks throttle state", "[event_bus]") {
  Sink sink;
  EventBus bus;
  initBus(bus, sink, std::chrono::milliseconds(250));

  bus.emitThrottled("scan.progress", "t1", json{{"done", 1}});
  REQUIRE(sink.size() == 1);

  // 不带 taskId 的全局事件（比如 library.changed）不该把别的任务的窗口清空。
  bus.emit("library.changed", "", json::object());
  bus.emitThrottled("scan.progress", "t1", json{{"done", 2}});

  REQUIRE(sink.size() == 2);
  CHECK(sink.events[1]["type"] == "library.changed");
}

TEST_CASE("event bus stops delivering after the callback is cleared", "[event_bus]") {
  Sink sink;
  EventBus bus;
  initBus(bus, sink, std::chrono::milliseconds(0));

  bus.emit("scan.done", "t1", json::object());
  REQUIRE(sink.size() == 1);

  bus.setCallback(nullptr, nullptr);
  bus.emit("scan.done", "t1", json::object());
  CHECK(sink.size() == 1);
}

// —— event_json 的所有权（yx/ffi.h 的 yx_event_fn 契约）————————————

namespace {

// 把拿到的指针原样攒着、**回调返回之后**再读。Dart 侧的
// NativeCallable.listener 就是这个时序：回调体在核心的调用栈返回之后才跑。
// 如果 EventBus 传的是某个局部 std::string 的 c_str()，这里读到的就是
// 已经析构掉的内存。
struct DeferredSink {
  std::vector<char*> raw;

  static void onEvent(const char* text, void* userData) {
    static_cast<DeferredSink*>(userData)->raw.push_back(const_cast<char*>(text));
  }

  ~DeferredSink() {
    for (char* p : raw) yx_string_free(p);
  }
};

} // namespace

TEST_CASE("event json outlives the dispatch call", "[event_bus]") {
  DeferredSink sink;
  EventBus bus;
  bus.setCallback(&DeferredSink::onEvent, &sink);
  bus.setThrottleInterval(std::chrono::milliseconds(0));

  // 发几条，让后面的 emit 有机会复用前面那条本该已经失效的栈/堆内存。
  bus.emit("scan.done", "t1", json{{"added", 1}});
  bus.emit("scan.done", "t2", json{{"added", 2}});
  bus.emit("scan.done", "t3", json{{"added", 3}});
  REQUIRE(sink.raw.size() == 3);

  // 全部 emit 完了才解析：每条都还得是自己那份内容。
  for (int i = 0; i < 3; ++i) {
    INFO(i);
    auto parsed = json::parse(sink.raw[i]);
    CHECK(parsed["type"] == "scan.done");
    CHECK(parsed["added"] == i + 1);
  }
}
