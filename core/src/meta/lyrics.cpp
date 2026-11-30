#include "meta/lyrics.h"

#include <algorithm>
#include <fstream>
#include <iterator>
#include <system_error>

#include "meta/encoding_fix.h"
#include "meta/tag_reader.h"

namespace yinxia::meta {
namespace {

namespace fs = std::filesystem;

bool isSpace(char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; }
bool isDigit(char c) { return c >= '0' && c <= '9'; }
bool isAlpha(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }

std::string_view trim(std::string_view s) {
  while (!s.empty() && isSpace(s.front())) s.remove_prefix(1);
  while (!s.empty() && isSpace(s.back())) s.remove_suffix(1);
  return s;
}

// 读一段连续数字，最多 maxDigits 位。一位都没有返回 nullopt。
std::optional<int64_t> takeDigits(std::string_view& s, size_t maxDigits, size_t* count = nullptr) {
  size_t n = 0;
  int64_t v = 0;
  while (n < s.size() && n < maxDigits && isDigit(s[n])) {
    v = v * 10 + (s[n] - '0');
    ++n;
  }
  if (n == 0) return std::nullopt;
  s.remove_prefix(n);
  if (count) *count = n;
  return v;
}

// `mm:ss`、`mm:ss.x`～`mm:ss.xxx`、`mm:ss:xx`（有的软件拿冒号当小数点）。
// 整个 inner 必须被吃完——`[00:12.00abc]` 不是时间戳。
std::optional<int64_t> parseTimestamp(std::string_view inner) {
  auto s = trim(inner);
  auto minutes = takeDigits(s, 3);
  if (!minutes || s.empty() || s.front() != ':') return std::nullopt;
  s.remove_prefix(1);
  auto seconds = takeDigits(s, 2);
  if (!seconds) return std::nullopt;
  int64_t ms = 0;
  if (!s.empty() && (s.front() == '.' || s.front() == ':')) {
    s.remove_prefix(1);
    size_t digits = 0;
    auto frac = takeDigits(s, 3, &digits);
    if (!frac) return std::nullopt;
    ms = digits == 1 ? *frac * 100 : digits == 2 ? *frac * 10 : *frac;
  }
  if (!s.empty()) return std::nullopt;
  return (*minutes * 60 + *seconds) * 1000 + ms;
}

// ID 标签：`[字母…:值]`。返回小写的键和原样的值。
std::optional<std::pair<std::string, std::string_view>> parseIdTag(std::string_view inner) {
  auto colon = inner.find(':');
  if (colon == std::string_view::npos || colon == 0) return std::nullopt;
  std::string key;
  for (char c : inner.substr(0, colon)) {
    if (!isAlpha(c)) return std::nullopt;
    key.push_back(static_cast<char>(c | 0x20));
  }
  return std::make_pair(std::move(key), trim(inner.substr(colon + 1)));
}

std::optional<int64_t> parseOffset(std::string_view value) {
  bool negative = false;
  if (!value.empty() && (value.front() == '+' || value.front() == '-')) {
    negative = value.front() == '-';
    value.remove_prefix(1);
  }
  auto v = takeDigits(value, 7); // 超过 2 个多小时的平移不是正经值
  if (!v || !trim(value).empty()) return std::nullopt;
  return negative ? -*v : *v;
}

// 增强型 LRC 的逐字时间（`<00:12.34>`）对逐行高亮没用，去掉。
std::string stripWordTimes(std::string_view s) {
  std::string out;
  out.reserve(s.size());
  size_t i = 0;
  while (i < s.size()) {
    if (s[i] == '<') {
      auto close = s.find('>', i + 1);
      if (close != std::string_view::npos && parseTimestamp(s.substr(i + 1, close - i - 1))) {
        i = close + 1;
        continue;
      }
    }
    out.push_back(s[i]);
    ++i;
  }
  return std::string(trim(out));
}

bool readFile(const fs::path& p, std::string& out) {
  std::ifstream in(p, std::ios::binary);
  if (!in) return false;
  out.assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
  return !in.bad();
}

std::optional<Lyrics> loadSidecar(const fs::path& audio) {
  std::vector<fs::path> candidates{fs::path(audio).replace_extension(".lrc")};
#ifndef _WIN32
  // 大小写敏感的文件系统（Android / Linux）上 `.LRC` 是另一个文件。
  candidates.push_back(fs::path(audio).replace_extension(".LRC"));
#endif
  for (const auto& p : candidates) {
    std::error_code ec;
    if (!fs::is_regular_file(p, ec) || ec) continue;
    const auto size = fs::file_size(p, ec);
    if (ec || size > kMaxLyricsFileBytes) continue;
    std::string bytes;
    if (!readFile(p, bytes)) continue;
    auto parsed = parseLrc(decodeTextBytes(bytes));
    if (!parsed.lines.empty()) return parsed;
  }
  return std::nullopt;
}

} // namespace

Lyrics parseLrc(std::string_view utf8) {
  struct Timed {
    int64_t timeMs;
    std::string text;
  };
  std::vector<Timed> timed;
  std::vector<std::string> plain;
  int64_t offset = 0;

  size_t start = 0;
  while (start <= utf8.size()) {
    auto end = utf8.find('\n', start);
    if (end == std::string_view::npos) end = utf8.size();
    auto rest = trim(utf8.substr(start, end - start));
    start = end + 1;

    std::vector<int64_t> times;
    bool tagLine = false;
    while (!rest.empty() && rest.front() == '[') {
      auto close = rest.find(']');
      if (close == std::string_view::npos) break;
      auto inner = rest.substr(1, close - 1);
      if (auto t = parseTimestamp(inner)) {
        times.push_back(*t);
        rest.remove_prefix(close + 1);
        continue;
      }
      // 时间戳后面再跟的方括号是歌词内容（"[00:10.00][合唱]…"），不是标签。
      if (times.empty()) {
        if (auto tag = parseIdTag(inner)) {
          if (tag->first == "offset") offset = parseOffset(tag->second).value_or(offset);
          tagLine = true;
        }
      }
      break;
    }
    if (tagLine) continue;

    auto text = stripWordTimes(rest);
    if (times.empty()) {
      plain.push_back(std::move(text));
      continue;
    }
    for (auto t : times) timed.push_back({t, text});
  }

  Lyrics out;
  if (!timed.empty()) {
    std::stable_sort(timed.begin(), timed.end(),
                     [](const Timed& a, const Timed& b) { return a.timeMs < b.timeMs; });
    out.synced = true;
    out.lines.reserve(timed.size());
    for (auto& t : timed) {
      out.lines.push_back({std::max<int64_t>(0, t.timeMs - offset), std::move(t.text)});
    }
    return out;
  }

  // 纯文本：首尾空行去掉，中间的空行是段落分隔，留着。
  auto first = std::find_if(plain.begin(), plain.end(), [](const auto& s) { return !s.empty(); });
  auto last = std::find_if(plain.rbegin(), plain.rend(), [](const auto& s) { return !s.empty(); });
  if (first == plain.end()) return out;
  for (auto it = first; it != last.base(); ++it) out.lines.push_back({std::nullopt, std::move(*it)});
  return out;
}

std::optional<LoadedLyrics> loadLyrics(const fs::path& audio) {
  if (auto sidecar = loadSidecar(audio)) return LoadedLyrics{"sidecar", std::move(*sidecar)};
  if (auto raw = readEmbeddedLyrics(audio)) {
    auto parsed = parseLrc(*raw);
    if (!parsed.lines.empty()) return LoadedLyrics{"embedded", std::move(parsed)};
  }
  return std::nullopt;
}

} // namespace yinxia::meta
