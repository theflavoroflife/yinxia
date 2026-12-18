// 中文拼音搜索匹配（全拼、首字母简拼、混拼、多音字与多词跨字段匹配）。
// 与 app/lib/core/pinyin.dart 共享同一套码表（mozillazg/pinyin-data v0.16.2）与匹配规则，
// 保证 PC / Android / iOS / Web 四个平台搜索结果一致。
#pragma once

#include <string_view>
#include <vector>

namespace yinxia::util {

// 判断单段文本是否匹配单个查询词（先原文大小写不敏感子串，再拼音全拼/简拼/前缀匹配）。
bool matchesPinyinToken(std::string_view text, std::string_view token);

// 将 query 按空白分词，要求每个词至少匹配 fields 中的一个字段（跨字段 AND 匹配）。
// 例如 query="wf xws" 可同时匹配 artist="王菲" 与 title="笑忘书"。
bool matchesSearchFields(const std::vector<std::string_view>& fields, std::string_view query);

} // namespace yinxia::util
