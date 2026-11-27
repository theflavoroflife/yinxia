#pragma once
#include <string>
#include <utility>
#include <variant>

namespace yinxia {

// design.md §14.8：核心内部跨层传播错误用 Result<T> 而不是裸异常，
// 只在 ffi 边界（ffi_api.cpp）把异常转成 JSON 错误体。
// 当前先给最小实现，repo_*/scan 等模块落地时如果发现用不顺手可以调整，
// 但"核心内部不直接用异常跨模块传播"这条边界不要破。
struct Error {
  std::string code;
  std::string message;
};

template <typename T>
class Result {
 public:
  static Result ok(T value) { return Result(std::move(value)); }
  static Result err(Error e) { return Result(std::move(e)); }

  bool isOk() const { return std::holds_alternative<T>(storage_); }
  const T& value() const { return std::get<T>(storage_); }
  const Error& error() const { return std::get<Error>(storage_); }

 private:
  explicit Result(T v) : storage_(std::move(v)) {}
  explicit Result(Error e) : storage_(std::move(e)) {}
  std::variant<T, Error> storage_;
};

} // namespace yinxia
