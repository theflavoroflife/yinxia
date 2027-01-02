// 纯本地个性化「每日推荐」算法（零网络、零隐私上传）：
// 根据用户的红心收藏、常听歌手与最近播放时间，按「当日日期种子」稳定生成 25 首
// 推荐曲目（同一天结果固定，次日自动轮换，避免把刚听过的歌反复排在最前）。
library;

import 'dart:math';

import '../../../core/models/track.dart';

/// 按本地自然日生成稳定整数种子（YYYYMMDD）。
int dailySeedOf(DateTime date) =>
    date.year * 10000 + date.month * 100 + date.day;

/// 生成 [limit] 首本地个性化每日推荐。
///
/// 权重规则：
/// - 优先排除群晖休眠曲目（当传入的候选已过滤时自动生效）；
/// - 喜欢过的歌手加分（鼓励同歌手冷门佳作浮出）；
/// - 最近刚听过的歌轻微降权（新鲜感）；
/// - 叠加当日伪随机抖动，确保同一天稳定、每天都有新惊喜。
List<Track> buildLocalDailyRecommendations({
  required List<Track> library,
  required Set<String> favoriteIds,
  Set<String> recentTrackIds = const {},
  DateTime? date,
  int limit = 25,
}) {
  if (library.isEmpty || limit <= 0) return const [];

  // 统计红心歌手出现次数，作为用户的口味画像。
  final favArtists = <String, int>{};
  for (final t in library) {
    if (!favoriteIds.contains(t.id)) continue;
    final a = t.displayArtist.trim().toLowerCase();
    if (a.isNotEmpty) favArtists[a] = (favArtists[a] ?? 0) + 1;
  }

  final rng = Random(dailySeedOf(date ?? DateTime.now()));
  final scored = <(Track track, double score)>[];
  for (final t in library) {
    var score = rng.nextDouble() * 1.0;
    final artistKey = t.displayArtist.trim().toLowerCase();
    if (favoriteIds.contains(t.id)) {
      score += 0.55;
    } else if (artistKey.isNotEmpty && favArtists.containsKey(artistKey)) {
      final freq = min(favArtists[artistKey]!, 5);
      score += 0.45 + freq * 0.08;
    }
    if (recentTrackIds.contains(t.id)) {
      score -= 0.35;
    }
    scored.add((t, score));
  }

  scored.sort((a, b) => b.$2.compareTo(a.$2));
  return [
    for (final entry in scored.take(limit)) entry.$1,
  ];
}
