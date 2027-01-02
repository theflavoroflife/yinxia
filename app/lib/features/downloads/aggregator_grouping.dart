// 在线搜歌「同曲合并 + 播放失败自动换源」纯 Dart 工具（桌面 / 手机 / 网页共用）。
library;

import '../lyrics/lyric_match.dart' show normalizeText;
import 'aggregator_client.dart';
import 'aggregator_models.dart';

/// 同一首录音在不同平台下的合并结果。
class AggregatorGroup {
  const AggregatorGroup({required this.tracks});

  /// 按音源优先级排序后的候选列表（首条为默认播放/展示源）。
  final List<AggregatorTrack> tracks;

  AggregatorTrack get primary => tracks.first;

  List<AggregatorSource> get sources => [
        for (final t in tracks) t.source,
      ];

  bool get hasAlternates => tracks.length > 1;
}

int _sourceRank(AggregatorSource s) => switch (s) {
      AggregatorSource.qq => 0,
      AggregatorSource.netease => 1,
      AggregatorSource.kugou => 2,
      AggregatorSource.kuwo => 3,
      AggregatorSource.yinyueku => 4,
      AggregatorSource.youtube => 5,
      AggregatorSource.bilibili => 6,
    };

/// 将聚合搜索结果按归一化 `(歌名 + 歌手 + 时长 ±5s)` 合并为同一首曲目组。
/// B站视频标题通常带修饰词（如「4K 现场…」「太美了！」），一般独立保留，不强行误并。
List<AggregatorGroup> groupAggregatorTracks(List<AggregatorTrack> tracks) {
  final groups = <List<AggregatorTrack>>[];
  final byKey = <String, List<int>>{};

  for (final track in tracks) {
    if (track.source == AggregatorSource.bilibili) {
      groups.add([track]);
      continue;
    }
    final titleKey = normalizeText(track.title);
    final artistKey = normalizeText(track.artist);
    final key = '$titleKey|$artistKey';
    final candidates = byKey[key];
    List<AggregatorTrack>? matched;
    if (titleKey.isNotEmpty && artistKey.isNotEmpty && candidates != null) {
      for (final idx in candidates) {
        final rep = groups[idx].first;
        final durOk = rep.durationSec <= 0 ||
            track.durationSec <= 0 ||
            (rep.durationSec - track.durationSec).abs() <= 5;
        if (durOk) {
          matched = groups[idx];
          break;
        }
      }
    }
    if (matched != null) {
      matched.add(track);
    } else {
      final idx = groups.length;
      groups.add([track]);
      if (titleKey.isNotEmpty && artistKey.isNotEmpty) {
        (byKey[key] ??= []).add(idx);
      }
    }
  }

  return [
    for (final list in groups)
      AggregatorGroup(
        tracks: list
          ..sort(
              (a, b) => _sourceRank(a.source).compareTo(_sourceRank(b.source))),
      ),
  ];
}

/// 按候选顺序尝试解析可播放直链；首源失败时自动换到同曲组里的下一个源。
Future<({AggregatorTrack track, AggregatorResolved resolved, bool switched})>
    resolveWithFallback(
  AggregatorClient client,
  List<AggregatorTrack> candidates,
) async {
  Object? lastError;
  for (var i = 0; i < candidates.length; i++) {
    final track = candidates[i];
    try {
      final resolved = await client.resolveUrl(track);
      return (track: track, resolved: resolved, switched: i > 0);
    } on Object catch (e) {
      lastError = e;
    }
  }
  if (lastError is AggregatorException) throw lastError;
  throw AggregatorException(
    lastError?.toString() ?? '未能获取播放直链',
  );
}
