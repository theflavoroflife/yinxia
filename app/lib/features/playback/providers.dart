// §15.6：PlaybackRepository（history.* / playstate.*）的 Riverpod 层。
// 目前只暴露「最近播放」页面要的东西；PlayerService（M3）落地时再补
// 播放状态相关的 provider。history.* 同样不发事件：清空后显式 invalidate。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/track.dart';
import '../library/providers.dart'
    show coreClientProvider, libraryRepositoryProvider;
import 'data/playback_repository.dart';

final playbackRepositoryProvider = Provider<PlaybackRepository>(
  (ref) => PlaybackRepository(ref.watch(coreClientProvider)),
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
  final entries =
      await ref.watch(playbackRepositoryProvider).history(limit: 500);
  final library = ref.watch(libraryRepositoryProvider);
  final plays = <RecentPlay>[];
  final seen = <String>{};
  for (final e in entries) {
    // entries 已按 played_at DESC；同曲第一遍出现就是最近那次。
    if (e.trackId == null || e.trackId!.isEmpty || !seen.add(e.trackId!)) {
      continue;
    }
    try {
      plays.add(RecentPlay(
        track: await library.getTrack(e.trackId!),
        playedAt: e.playedAt,
      ));
    } on Object {
      // 曲目删了、历史还在：跳过（history.clear 会一并清掉）。
    }
  }
  return plays;
});
