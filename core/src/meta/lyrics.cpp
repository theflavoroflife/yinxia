#include "meta/lyrics.h"

#include <algorithm>
#include <fstream>
#include <iterator>
#include <system_error>
#include <utility>

#include "meta/encoding_fix.h"
#include "meta/tag_reader.h"

namespace yinxia::meta {
namespace {

namespace fs = std::filesystem;

bool isSpace(char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; }
bool isDigit(char c) { return c >= '0' && c <= '9'; }
bool isAlpha(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }

std::string_view trimLeft(std::string_view s) {
  while (!s.empty() && isSpace(s.front())) s.remove_prefix(1);
  return s;
}

std::string_view trimRight(std::string_view s) {
  while (!s.empty() && isSpace(s.back())) s.remove_suffix(1);
  return s;
}

std::string_view trim(std::string_view s) { return trimRight(trimLeft(s)); }

bool isBlank(std::string_view s) {
  return std::all_of(s.begin(), s.end(), isSpace);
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

// 逐码点走一遍 UTF-8，坏字节跳过。
template <typename F>
void forEachCodePoint(std::string_view s, F&& f) {
  for (size_t i = 0; i < s.size();) {
    const auto c = static_cast<unsigned char>(s[i]);
    uint32_t cp;
    size_t len;
    if (c < 0x80) {
      cp = c;
      len = 1;
    } else if ((c & 0xE0) == 0xC0) {
      cp = c & 0x1F;
      len = 2;
    } else if ((c & 0xF0) == 0xE0) {
      cp = c & 0x0F;
      len = 3;
    } else if ((c & 0xF8) == 0xF0) {
      cp = c & 0x07;
      len = 4;
    } else {
      ++i;
      continue;
    }
    if (i + len > s.size()) break;
    bool ok = true;
    for (size_t k = 1; k < len; ++k) {
      const auto cc = static_cast<unsigned char>(s[i + k]);
      if ((cc & 0xC0) != 0x80) {
        ok = false;
        break;
      }
      cp = (cp << 6) | (cc & 0x3F);
    }
    if (!ok) {
      ++i;
      continue;
    }
    f(cp);
    i += len;
  }
}

// 有没有中日韩文字：谚文、假名（含半角片假名）、汉字。只看文字，不看
// 全角标点——一行「……」不算。
bool hasCjk(std::string_view s) {
  bool found = false;
  forEachCodePoint(s, [&](uint32_t cp) {
    if (found) return;
    found = (cp >= 0x1100 && cp <= 0x11FF) || (cp >= 0x3130 && cp <= 0x318F) ||
            (cp >= 0x31C0 && cp <= 0x31FF) || (cp >= 0x3040 && cp <= 0x30FF) ||
            (cp >= 0x3400 && cp <= 0x4DBF) || (cp >= 0x4E00 && cp <= 0x9FFF) ||
            (cp >= 0xAC00 && cp <= 0xD7AF) || (cp >= 0xF900 && cp <= 0xFAFF) ||
            (cp >= 0xFF66 && cp <= 0xFF9D);
  });
  return found;
}

bool hasLatinLetter(std::string_view s) {
  bool found = false;
  forEachCodePoint(s, [&](uint32_t cp) {
    if (found) return;
    found = (cp >= 0x41 && cp <= 0x5A) || (cp >= 0x61 && cp <= 0x7A) || (cp >= 0xC0 && cp <= 0x24F);
  });
  return found;
}

// 原文 + 同一时刻的另一行，判断后者是音译还是译文：日文 / 韩文歌常见的
// 「原文 + 罗马音」——原文是中日韩文字、另一行只有拉丁字母。其余一律当译文
// （中日韩 → 中日韩、拉丁 → 拉丁、拉丁 → 中日韩都是）。
LyricKind classifySecondary(std::string_view original, std::string_view other) {
  if (hasCjk(original) && !hasCjk(other) && hasLatinLetter(other)) {
    return LyricKind::Transliteration;
  }
  return LyricKind::Translation;
}

// 时间戳之后的正文。逐字时间 `<mm:ss.xx>` 每出现一次开一个新词；第一个 `<`
// 之前的文字算第一个词，从行首时刻开始（timeMs 留给调用方填，这里是 nullopt）。
struct LineBody {
  std::string text;
  // [开始时刻（nullopt = 行首时刻）, 文字]
  std::vector<std::pair<std::optional<int64_t>, std::string>> words;
  bool wordTimed = false;
};

LineBody splitWords(std::string_view s) {
  LineBody body;
  std::string current;
  std::optional<int64_t> currentStart;
  size_t i = 0;
  while (i < s.size()) {
    if (s[i] == '<') {
      auto close = s.find('>', i + 1);
      auto tag = close == std::string_view::npos
                     ? std::nullopt
                     : parseTimestamp(s.substr(i + 1, close - i - 1));
      if (tag) {
        // 连着两个标记（`<00:01.00><00:01.20>`）之间没有文字：不建空词，后者生效。
        if (!current.empty()) {
          body.words.emplace_back(currentStart, std::move(current));
          current.clear();
        }
        currentStart = tag;
        body.wordTimed = true;
        i = close + 1;
        continue;
      }
    }
    current.push_back(s[i]);
    ++i;
  }
  if (!current.empty()) body.words.emplace_back(currentStart, std::move(current));

  if (!body.wordTimed) {
    body.words.clear();
    body.text = std::string(trim(s));
    return body;
  }
  // 两头的空白去掉：`<00:01.00>Hello <00:02.00>world ` 的第二个词是 "world"。
  while (!body.words.empty() && isBlank(body.words.front().second)) body.words.erase(body.words.begin());
  while (!body.words.empty() && isBlank(body.words.back().second)) body.words.pop_back();
  if (!body.words.empty()) {
    // 只修两头：第一个词去左空白、最后一个词去右空白，词与词之间的空白留着。
    body.words.front().second = std::string(trimLeft(body.words.front().second));
    body.words.back().second = std::string(trimRight(body.words.back().second));
  }
  size_t total = 0;
  for (const auto& w : body.words) total += w.second.size();
  body.text.reserve(total);
  for (const auto& w : body.words) body.text += w.second;
  // 只有标记没有文字（`[00:05.00]<00:05.00>`）就是间奏，不算逐字行。
  if (body.text.empty()) body.words.clear();
  return body;
}

// 一段文本逐行扫完的结果：带时间戳的行（多个时间戳已展开、offset 已扣）
// 按文件顺序排，和纯文本行。
struct ScannedText {
  std::vector<LyricLine> timed;
  std::vector<std::string> plain;
};

ScannedText scanText(std::string_view utf8) {
  struct Raw {
    std::vector<int64_t> times;
    std::string text;
    std::vector<std::pair<std::optional<int64_t>, std::string>> words;
    bool wordTimed = false;
  };
  std::vector<Raw> raws;
  ScannedText out;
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

    auto body = splitWords(rest);
    if (times.empty()) {
      out.plain.push_back(std::move(body.text));
      continue;
    }
    raws.push_back(Raw{std::move(times), std::move(body.text), std::move(body.words), body.wordTimed});
  }

  for (auto& raw : raws) {
    for (size_t k = 0; k < raw.times.size(); ++k) {
      // 同一句话在后面的时刻再出现一次：逐字时间整体后移。
      const int64_t shift = raw.times[k] - raw.times.front();
      LyricLine line;
      line.timeMs = raw.times[k];
      line.text = raw.text;
      if (raw.wordTimed) {
        line.words.reserve(raw.words.size());
        for (const auto& [wordStart, wordText] : raw.words) {
          // nullopt = 行首那段文字，从这一行的时刻开始。
          const int64_t t = (wordStart ? *wordStart : raw.times.front()) + shift;
          line.words.push_back(LyricWord{std::max<int64_t>(0, t - offset), wordText});
        }
      }
      line.timeMs = std::max<int64_t>(0, *line.timeMs - offset);
      out.timed.push_back(std::move(line));
    }
  }
  return out;
}

bool byTime(const LyricLine& a, const LyricLine& b) { return *a.timeMs < *b.timeMs; }

// 把另一段文本（译文 / 音译）里带时间戳的行挂到原文对应的那一组后面。
// 两边都已按时间排好，双指针走一遍。
void attach(std::vector<LyricLine>& lines, std::vector<LyricLine> extra, LyricKind kind) {
  std::stable_sort(extra.begin(), extra.end(), byTime);
  std::vector<LyricLine> out;
  out.reserve(lines.size() + extra.size());
  size_t j = 0;
  for (size_t i = 0; i < lines.size();) {
    // 一组 = 原文行 + 已经挂上去的译文 / 音译行，到下一行原文为止。
    const int64_t groupTime = *lines[i].timeMs;
    out.push_back(std::move(lines[i]));
    ++i;
    while (i < lines.size() && lines[i].kind != LyricKind::Original) {
      out.push_back(std::move(lines[i]));
      ++i;
    }
    while (j < extra.size() && *extra[j].timeMs < groupTime - kLyricGroupToleranceMs) ++j;
    while (j < extra.size() && *extra[j].timeMs <= groupTime + kLyricGroupToleranceMs) {
      LyricLine add = std::move(extra[j]);
      add.timeMs = groupTime;
      add.kind = kind;
      add.words.clear();
      out.push_back(std::move(add));
      ++j;
    }
  }
  lines = std::move(out);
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

Lyrics parseLrc(std::string_view utf8, std::string_view translationUtf8,
                std::string_view transliterationUtf8) {
  auto scanned = scanText(utf8);

  Lyrics out;
  if (scanned.timed.empty()) {
    // 纯文本：首尾空行去掉，中间的空行是段落分隔，留着。
    auto& plain = scanned.plain;
    auto first = std::find_if(plain.begin(), plain.end(), [](const auto& s) { return !s.empty(); });
    auto last = std::find_if(plain.rbegin(), plain.rend(), [](const auto& s) { return !s.empty(); });
    if (first == plain.end()) return out;
    for (auto it = first; it != last.base(); ++it) {
      out.lines.push_back(LyricLine{std::nullopt, std::move(*it)});
    }
    return out;
  }

  std::stable_sort(scanned.timed.begin(), scanned.timed.end(), byTime);
  out.synced = true;
  auto& lines = scanned.timed;

  // 同一时刻（相差不超过容差）的几行算一组：第一行是原文，其余是译文 / 音译，
  // 时间戳对齐到组首。
  for (size_t i = 1, groupStart = 0; i < lines.size(); ++i) {
    if (*lines[i].timeMs - *lines[groupStart].timeMs > kLyricGroupToleranceMs) {
      groupStart = i;
      continue;
    }
    lines[i].kind = classifySecondary(lines[groupStart].text, lines[i].text);
    lines[i].timeMs = lines[groupStart].timeMs;
    lines[i].words.clear(); // 逐字高亮只做原文
  }

  if (!translationUtf8.empty()) {
    auto trans = scanText(translationUtf8);
    attach(lines, std::move(trans.timed), LyricKind::Translation);
  }
  if (!transliterationUtf8.empty()) {
    auto roma = scanText(transliterationUtf8);
    attach(lines, std::move(roma.timed), LyricKind::Transliteration);
  }

  out.lines = std::move(lines);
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
