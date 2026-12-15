// design.md §24.3：纯 Dart LRC 歌词解析器，供静态网页端（无 C++ 核心）解析
// Google Drive 同目录 `.lrc` 和 LRCLIB 返回的同步 / 纯文本歌词。
//
// 支持：
//   · `[mm:ss.xx]` / `[mm:ss.xxx]` / `[mm:ss]`，一行多个时间戳自动展开；
//   · `[offset:±ms]` 整体偏移；
//   · 增强型逐字时间戳 `<mm:ss.xx>` → `LyricWord`；
//   · 同一时间戳的多行中，首行标 original，后续标 translation（译文跟随高亮）。
library;

import '../models/lyrics.dart';

final _lineTag = RegExp(r'\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]');
final _wordTag = RegExp(r'<(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>');
final _offsetTag =
    RegExp(r'^\[offset\s*:\s*([+-]?\d+)\s*\]$', caseSensitive: false);
final _metaTag = RegExp(r'^\[[a-zA-Z]{2,}:[^\]]*\]$');

int _parseMs(String minStr, String secStr, String? fracStr) {
  final min = int.parse(minStr);
  final sec = int.parse(secStr);
  var ms = 0;
  if (fracStr != null && fracStr.isNotEmpty) {
    if (fracStr.length == 1) {
      ms = int.parse(fracStr) * 100;
    } else if (fracStr.length == 2) {
      ms = int.parse(fracStr) * 10;
    } else {
      ms = int.parse(fracStr.substring(0, 3));
    }
  }
  return (min * 60 + sec) * 1000 + ms;
}

/// 解析一段 LRC 或纯文本歌词。空文本返回 [Lyrics.none]。
Lyrics parseLrc(
  String raw, {
  String source = 'sidecar',
  String? provider,
  String? providerName,
}) {
  final cleaned = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
  if (cleaned.trim().isEmpty) return Lyrics.none;

  var offsetMs = 0;
  final timed =
      <({int timeMs, int order, String text, List<LyricWord> words})>[];
  final plainLines = <String>[];
  var order = 0;

  for (final rawLine in cleaned.split(RegExp(r'\r\n|\r|\n'))) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty) continue;
    final off = _offsetTag.firstMatch(trimmed);
    if (off != null) {
      offsetMs = int.tryParse(off.group(1)!) ?? 0;
      continue;
    }
    final matches = _lineTag.allMatches(trimmed).toList();
    if (matches.isEmpty) {
      if (!_metaTag.hasMatch(trimmed)) {
        plainLines.add(trimmed);
      }
      continue;
    }
    // 去掉开头的全部时间戳，剩下的是歌词正文（可能含 <mm:ss.xx> 逐字标记）。
    final content = trimmed.replaceAll(_lineTag, '').trim();
    final (plainText, words) = _extractWords(content, offsetMs);
    for (final m in matches) {
      final t = (_parseMs(m.group(1)!, m.group(2)!, m.group(3)) - offsetMs)
          .clamp(0, 1 << 31);
      timed.add((timeMs: t, order: order++, text: plainText, words: words));
    }
  }

  if (timed.isEmpty) {
    if (plainLines.isEmpty) return Lyrics.none;
    return Lyrics(
      source: source,
      synced: false,
      provider: provider,
      providerName: providerName,
      lines: [
        for (final text in plainLines) LyricLine(timeMs: null, text: text),
      ],
    );
  }

  timed.sort((a, b) {
    final byTime = a.timeMs.compareTo(b.timeMs);
    return byTime != 0 ? byTime : a.order.compareTo(b.order);
  });

  final result = <LyricLine>[];
  int? lastTime;
  for (final item in timed) {
    final isDup = lastTime != null && item.timeMs == lastTime;
    lastTime = item.timeMs;
    result.add(LyricLine(
      timeMs: item.timeMs,
      text: item.text,
      kind: isDup ? LyricKind.translation : LyricKind.original,
      words: isDup ? const [] : item.words,
    ));
  }

  return Lyrics(
    source: source,
    synced: true,
    provider: provider,
    providerName: providerName,
    lines: result,
  );
}

(String, List<LyricWord>) _extractWords(String content, int offsetMs) {
  final matches = _wordTag.allMatches(content).toList();
  if (matches.isEmpty) return (content, const []);
  final buf = StringBuffer();
  final words = <LyricWord>[];
  for (var i = 0; i < matches.length; i++) {
    final m = matches[i];
    final start = m.end;
    final end = i + 1 < matches.length ? matches[i + 1].start : content.length;
    final piece = content.substring(start, end);
    if (piece.isEmpty) continue;
    final t = (_parseMs(m.group(1)!, m.group(2)!, m.group(3)) - offsetMs)
        .clamp(0, 1 << 31);
    words.add(LyricWord(timeMs: t, text: piece));
    buf.write(piece);
  }
  return (buf.toString(), words);
}
