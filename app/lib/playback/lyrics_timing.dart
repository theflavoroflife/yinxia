// 逐字时间 → 「唱到第几个字」（design.md §6.2「逐字」）。播放页的歌词和桌面
// 悬浮歌词（design.md §7.8）共用这一份：两边算出来的一样，字才会在同一时刻
// 变色。
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/core/models/lyrics.dart';

/// 最后一句没有「下一行」可参照时，每个字按这个速度唱完。
const kFallbackMsPerChar = 250;

/// [line] 里每个字开始的时刻，和 `line.text.characters` 一一对应。
///
/// 一个词的时间标记只给开头，词里每个字均分到下一个词（或 [lineEndMs]，
/// 下一句原文的时刻）为止的这段时间。
List<int> lyricCharStarts(LyricLine line, int? lineEndMs) {
  final starts = <int>[];
  final words = line.words;
  for (var w = 0; w < words.length; w++) {
    final chars = words[w].text.characters.length;
    if (chars == 0) continue;
    final next = w + 1 < words.length
        ? words[w + 1].timeMs
        : lineEndMs ?? words[w].timeMs + chars * kFallbackMsPerChar;
    final span = next > words[w].timeMs
        ? next - words[w].timeMs
        : chars * kFallbackMsPerChar;
    for (var i = 0; i < chars; i++) {
      starts.add(words[w].timeMs + span * i ~/ chars);
    }
  }
  return starts;
}

/// [positionMs] 时唱到第几个字：小数，0.5 = 第一个字唱了一半，`starts.length`
/// = 整行唱完。[starts] 来自 [lyricCharStarts]。
double lyricCharProgress(List<int> starts, int positionMs) {
  var k = 0;
  while (k < starts.length && starts[k] <= positionMs) {
    k++;
  }
  if (k == 0) return 0;
  if (k == starts.length) return starts.length.toDouble();
  final prev = starts[k - 1];
  final cur = starts[k];
  // 前 k-1 个字唱完了，第 k-1 个字正在唱。
  return (k - 1) + (positionMs - prev) / (cur - prev);
}

/// 把「唱到第几个字」换算成「唱到第几个 UTF-16 码元」的版本（同样是小数）。
/// 原生那边是按码元量文字位置的；[charProgress] 超出 [text] 的字数时返回
/// `text.length`。
double lyricProgressInCodeUnits(String text, double charProgress) {
  if (charProgress <= 0) return 0;
  final chars = text.characters;
  if (charProgress >= chars.length) return text.length.toDouble();
  final whole = charProgress.floor();
  final fraction = charProgress - whole;
  var units = 0;
  var i = 0;
  for (final c in chars) {
    if (i == whole) {
      return units + c.length * fraction;
    }
    units += c.length;
    i++;
  }
  return units.toDouble();
}
