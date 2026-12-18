// 中文拼音搜索匹配（全拼、首字母简拼、混拼、多音字与多词跨字段匹配）。
// 与 core/src/util/pinyin.cpp 共享同一套码表（mozillazg/pinyin-data v0.16.2）与匹配规则，
// 纯 Dart 实现，零外部依赖，完整兼容 Flutter Web WASM。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'pinyin_table.dart';

Uint16List? _primaryTable;
Uint32List? _polyphoneTable;

Uint16List _ensurePrimary() {
  final cached = _primaryTable;
  if (cached != null) return cached;
  final bytes = base64Decode(kHanziPrimaryB64);
  final view = ByteData.sublistView(bytes);
  final out = Uint16List(kHanziCount);
  for (var i = 0; i < kHanziCount; i++) {
    out[i] = view.getUint16(i * 2, Endian.little);
  }
  return _primaryTable = out;
}

Uint32List _ensurePolyphones() {
  final cached = _polyphoneTable;
  if (cached != null) return cached;
  final bytes = base64Decode(kHanziPolyphonesB64);
  final view = ByteData.sublistView(bytes);
  final count = bytes.length ~/ 4;
  final out = Uint32List(count);
  for (var i = 0; i < count; i++) {
    out[i] = view.getUint32(i * 4, Endian.little);
  }
  return _polyphoneTable = out;
}

bool _isAsciiAlnum(int cp) =>
    (cp >= 0x30 && cp <= 0x39) ||
    (cp >= 0x41 && cp <= 0x5A) ||
    (cp >= 0x61 && cp <= 0x7A);

int _asciiLowerCode(int cp) => (cp >= 0x41 && cp <= 0x5A) ? cp + 32 : cp;

class _MatchUnit {
  const _MatchUnit.ascii(this.ascii)
      : isAscii = true,
        isHanzi = false,
        syls = const [];
  const _MatchUnit.hanzi(this.syls)
      : isAscii = false,
        isHanzi = true,
        ascii = 0;
  const _MatchUnit.other()
      : isAscii = false,
        isHanzi = false,
        ascii = 0,
        syls = const [];

  final bool isAscii;
  final bool isHanzi;
  final int ascii;
  final List<String> syls;
}

List<String> _hanziSyllables(int cp) {
  final primary = _ensurePrimary();
  final poly = _ensurePolyphones();
  final off = cp - kHanziStart;
  final out = <String>[];
  final pIdx = primary[off];
  if (pIdx != 0) out.add(kPinyinSyllables[pIdx]);

  final keyLo = off << 10;
  var lo = 0;
  var hi = poly.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (poly[mid] < keyLo) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  var idx = lo;
  while (idx < poly.length && (poly[idx] >> 10) == off && out.length < 8) {
    final sylIdx = poly[idx] & 0x3FF;
    if (sylIdx > 0) out.add(kPinyinSyllables[sylIdx]);
    idx++;
  }
  return out;
}

class _Budget {
  _Budget(this.left);
  int left;
}

bool _matchUnitsFrom(
  List<_MatchUnit> units,
  int uIdx,
  String token,
  int tPos,
  _Budget budget,
) {
  if (tPos >= token.length) return true;
  if (uIdx >= units.length) return false;
  if (budget.left-- <= 0) return false;

  final u = units[uIdx];
  if (u.isAscii) {
    if (token.codeUnitAt(tPos) == u.ascii) {
      return _matchUnitsFrom(units, uIdx + 1, token, tPos + 1, budget);
    }
    return false;
  }
  if (!u.isHanzi || u.syls.isEmpty) return false;

  final rem = token.length - tPos;
  for (final syl in u.syls) {
    if (syl.isEmpty) continue;
    // 1. 剩余查询词是当前音节的前缀（含完整匹配末字全拼或首字母）→ 命中。
    if (rem <= syl.length && token.startsWith(syl.substring(0, rem), tPos)) {
      return true;
    }
    // 2. 完整音节匹配，向下一字推进。
    if (rem > syl.length && token.startsWith(syl, tPos)) {
      if (_matchUnitsFrom(units, uIdx + 1, token, tPos + syl.length, budget)) {
        return true;
      }
    }
    // 3. 首字母简拼匹配，向下一字推进。
    if (syl.length > 1 && token.codeUnitAt(tPos) == syl.codeUnitAt(0)) {
      if (_matchUnitsFrom(units, uIdx + 1, token, tPos + 1, budget)) {
        return true;
      }
    }
  }
  return false;
}

/// 判断单段文本是否匹配单个查询词（先原文大小写不敏感子串，再拼音全拼/简拼/前缀匹配）。
bool matchesPinyinToken(String text, String token) {
  if (token.isEmpty) return true;
  if (text.isEmpty) return false;

  final lowerToken = token.toLowerCase();
  if (text.toLowerCase().contains(lowerToken)) return true;

  // 仅当查询词为纯 ASCII 字母/数字时启用拼音匹配。
  for (var i = 0; i < lowerToken.length; i++) {
    if (!_isAsciiAlnum(lowerToken.codeUnitAt(i))) return false;
  }

  final units = <_MatchUnit>[];
  var hasHanzi = false;
  for (var cp in text.runes) {
    if (cp >= 0xFF01 && cp <= 0xFF5E) cp -= 0xFEE0;
    if (cp >= kHanziStart && cp <= kHanziEnd) {
      final syls = _hanziSyllables(cp);
      if (syls.isNotEmpty) {
        hasHanzi = true;
        units.add(_MatchUnit.hanzi(syls));
      }
    } else if (_isAsciiAlnum(cp)) {
      units.add(_MatchUnit.ascii(_asciiLowerCode(cp)));
    } else if (cp > 0x7F &&
        !(cp >= 0x3000 && cp <= 0x303F) &&
        !(cp >= 0xFF00 && cp <= 0xFFEF) &&
        !(cp >= 0x2000 && cp <= 0x206F)) {
      units.add(const _MatchUnit.other());
    }
  }
  if (!hasHanzi || units.isEmpty) return false;

  for (var start = 0; start < units.length; start++) {
    if (_matchUnitsFrom(units, start, lowerToken, 0, _Budget(256))) {
      return true;
    }
  }
  return false;
}

/// 将 [query] 按空白分词，要求每个词至少匹配 [fields] 中的一个字段（跨字段 AND 匹配）。
/// 例如 `query = 'wf xws'` 可同时匹配 `artist = '王菲'` 与 `title = '笑忘书'`。
bool matchesSearchFields(List<String> fields, String query) {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return true;
  final tokens = trimmed.split(RegExp(r'\s+'));
  for (final token in tokens) {
    if (token.isEmpty) continue;
    var hit = false;
    for (final field in fields) {
      if (matchesPinyinToken(field, token)) {
        hit = true;
        break;
      }
    }
    if (!hit) return false;
  }
  return true;
}
