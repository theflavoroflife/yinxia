#pragma once
#include <cstdint>
#include <optional>
#include <stdexcept>
#include <string>
#include <vector>

#include "util/json.h"

namespace yinxia::core::ffi {

// 各 handler 共用的参数解析/序列化小工具。放在头文件里 inline，而不是单开一个
// .cpp：这些函数都只有几行，内联掉比跨 TU 调用更省事，也避免 handlers_*.cpp
// 之间互相 include。
//
// 统一约定：参数类型不对时抛 "invalid_arg: ..."，由 ffi_api.cpp 翻成 §4.4 的
// 错误码。缺省值（键不存在或为 null）一律走 fallback，不报错——可选参数就该
// 是可选的。

// §4.5：默认页大小 200；上限 500——再大就该走"写临时文件返回路径"那条路，
// 而不是让单次 JSON 无限膨胀，所以超限直接按非法参数拒绝而不是悄悄截断。
inline constexpr int64_t kDefaultLimit = 200;
inline constexpr int64_t kMaxLimit = 500;

inline std::optional<std::string> optString(const Json& obj, const char* key) {
  if (!obj.is_object()) return std::nullopt;
  auto it = obj.find(key);
  if (it == obj.end() || it->is_null()) return std::nullopt;
  if (!it->is_string()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must be a string");
  }
  return it->get<std::string>();
}

// 必填字符串：缺失、为 null 或空串都算参数错误。
inline std::string requireString(const Json& obj, const char* key) {
  auto v = optString(obj, key);
  if (!v || v->empty()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " is required");
  }
  return *v;
}

inline int64_t intOr(const Json& obj, const char* key, int64_t fallback) {
  if (!obj.is_object()) return fallback;
  auto it = obj.find(key);
  if (it == obj.end() || it->is_null()) return fallback;
  if (!it->is_number_integer()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must be an integer");
  }
  return it->get<int64_t>();
}

inline std::optional<int64_t> optInt(const Json& obj, const char* key) {
  if (!obj.is_object()) return std::nullopt;
  auto it = obj.find(key);
  if (it == obj.end() || it->is_null()) return std::nullopt;
  if (!it->is_number_integer()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must be an integer");
  }
  return it->get<int64_t>();
}

// 必填整数：缺失或为 null 都算参数错误。
inline int64_t requireInt(const Json& obj, const char* key) {
  auto v = optInt(obj, key);
  if (!v) throw std::runtime_error(std::string("invalid_arg: ") + key + " is required");
  return *v;
}

inline bool boolOr(const Json& obj, const char* key, bool fallback) {
  if (!obj.is_object()) return fallback;
  auto it = obj.find(key);
  if (it == obj.end() || it->is_null()) return fallback;
  if (!it->is_boolean()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must be a boolean");
  }
  return it->get<bool>();
}

// 必填布尔：缺失或为 null 都算参数错误（「设为 X」这类方法不给缺省值，免得漏传
// 一个参数就悄悄改成别的状态）。
inline bool requireBool(const Json& obj, const char* key) {
  if (!obj.is_object()) throw std::runtime_error(std::string("invalid_arg: ") + key + " is required");
  auto it = obj.find(key);
  if (it == obj.end() || it->is_null()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " is required");
  }
  if (!it->is_boolean()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must be a boolean");
  }
  return it->get<bool>();
}

// 必填的非空字符串数组。
inline std::vector<std::string> requireStringArray(const Json& obj, const char* key) {
  if (!obj.is_object()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " is required");
  }
  auto it = obj.find(key);
  if (it == obj.end() || !it->is_array()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must be an array of strings");
  }
  std::vector<std::string> out;
  out.reserve(it->size());
  for (const auto& v : *it) {
    if (!v.is_string() || v.get<std::string>().empty()) {
      throw std::runtime_error(std::string("invalid_arg: ") + key + " must be an array of strings");
    }
    out.push_back(v.get<std::string>());
  }
  if (out.empty()) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must not be empty");
  }
  return out;
}

// offset/limit 的统一校验，分页接口都用它，省得每个 handler 各写一遍边界。
inline void parsePaging(const Json& args, int64_t& offset, int64_t& limit) {
  offset = intOr(args, "offset", 0);
  limit = intOr(args, "limit", kDefaultLimit);
  if (offset < 0) {
    throw std::runtime_error("invalid_arg: offset must be >= 0");
  }
  if (limit <= 0 || limit > kMaxLimit) {
    throw std::runtime_error("invalid_arg: limit must be in [1, " + std::to_string(kMaxLimit) + "]");
  }
}

// std::optional<T> -> JSON：空值落成 null，而不是省略这个键。前端拿到的记录
// 形状因此是固定的，不用对每个可选字段都写 containsKey 判断。
template <typename T>
Json optToJson(const std::optional<T>& v) {
  return v ? Json(*v) : Json(nullptr);
}

} // namespace yinxia::core::ffi
