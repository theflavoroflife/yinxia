#include "meta/title_fallback.h"

#include <cctype>

namespace yinxia::meta {
namespace {

bool isSpace(char c) { return c == ' ' || c == '\t'; }

std::string_view trim(std::string_view s) {
  while (!s.empty() && isSpace(s.front())) s.remove_prefix(1);
  while (!s.empty() && isSpace(s.back())) s.remove_suffix(1);
  return s;
}

bool isDigit(char c) { return c >= '0' && c <= '9'; }

} // namespace

std::string stripTrackNumberPrefix(std::string_view name) {
  auto trimmed = trim(name);
  size_t i = 0;
  while (i < trimmed.size() && i < 3 && isDigit(trimmed[i])) ++i;
  if (i == 0) return std::string(trimmed);
  // 第 4 位还是数字：多半是年份（"1984 ..."）而不是音轨号，别动。
  if (i < trimmed.size() && isDigit(trimmed[i])) return std::string(trimmed);

  auto rest = trimmed.substr(i);
  auto beforeSep = rest;
  while (!rest.empty() && isSpace(rest.front())) rest.remove_prefix(1);
  bool sawSeparator = false;
  if (!rest.empty() && (rest.front() == '.' || rest.front() == '-' || rest.front() == '_')) {
    rest.remove_prefix(1);
    sawSeparator = true;
  }
  // 只有空格分隔时要保守：仅认"两位数 + 空格"这种公认的音轨号写法，
  // 否则 "100 Years" 会被削成 "Years"。带 . - _ 的分隔符就没这个歧义。
  if (!sawSeparator && !(i == 2 && beforeSep.size() != rest.size())) {
    return std::string(trimmed);
  }

  rest = trim(rest);
  if (rest.empty()) return std::string(trimmed);
  return std::string(rest);
}

std::string titleFromPath(std::string_view relativePath) {
  auto slash = relativePath.find_last_of("/\\");
  auto name = slash == std::string_view::npos ? relativePath : relativePath.substr(slash + 1);

  auto dot = name.find_last_of('.');
  // 前导点的隐藏文件不当扩展名处理（".mp3" 整个就是文件名）。
  if (dot != std::string_view::npos && dot > 0) name = name.substr(0, dot);

  auto title = stripTrackNumberPrefix(name);
  if (title.empty()) return std::string(relativePath);
  return title;
}

std::string resolveTitle(const std::optional<std::string>& tagTitle,
                         std::string_view relativePath) {
  if (tagTitle.has_value()) {
    auto trimmed = trim(*tagTitle);
    if (!trimmed.empty()) return std::string(trimmed);
  }
  return titleFromPath(relativePath);
}

} // namespace yinxia::meta
