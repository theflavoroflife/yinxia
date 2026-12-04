// §15.6：PlaybackRepository（history.* / playstate.*）的 Riverpod 层。
// 目前只暴露「最近播放」页面要的东西；PlayerService（M3）落地时再补
// 播放状态相关的 provider。history.* 同样不发事件：清空后显式 invalidate。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/track.dart';
import '../library/providers.dart'
    show coreClientProvider, libraryRepositoryProvider;
import '../sync/providers.dart' show syncTriggerProvider;
import 'data/playback_repository.dart';

final playbackRepositoryProvider = Provider<PlaybackRepository>(
  (ref) => PlaybackRepository(ref.watch(coreClientProvider),
      onLocalChange: () => ref.read(syncTriggerProvider).bump()),
);

/// 「最近播放」页面的一行：曲目详情 + 这次播放的时间。
class RecentPlay {
  const RecentPlay({required this.track, required this.playedAt});

  final Track track;
  final int playedAt; // epoch ms（§4.2 history.record 的缺省就是 nowMs）。
}

/// 最近播放（§7.2：`play_history` 倒序）。核心只追加不去重（repo_history
/// 的注释：折叠是展示策略），这里按展示层决策**同曲折叠**——一首歌连播
/// 五遍只占一行，位置取最近那次。已被移出库的条目跳过（不级联，同收藏）。
final recentPlaysProvider =
    FutureProvider.autoDispose<List<RecentPlay>>((ref) async {
  final library = ref.watch(libraryRepositoryProvider);
  final entries =
      await ref.watch(playbackRepositoryProvider).history(limit: 500);
  final playedAtById = <String, int>{};
  for (final entry in entries) {
    final id = entry.trackId;
    if (id != null && id.isNotEmpty) {
      playedAtById.putIfAbsent(id, () => entry.playedAt);
    }
  }
  final tracks = await library.getTracksById(playedAtById.keys);
  return [
    for (final entry in playedAtById.entries)
      if (tracks[entry.key] case final track?)
        RecentPlay(track: track, playedAt: entry.value),
  ];
});
