// §7.2 的「最近播放」页：play_history 倒序、同曲折叠（展示策略，见
// features/playback/providers.dart 的注释）。清空走 history.clear
// （可选 before 时间戳，这里整页清）+ 显式 invalidate（history 不发事件）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../features/playback/providers.dart';
import '../../../playback/player_providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';

class RecentPage extends ConsumerWidget {
  const RecentPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plays = ref.watch(recentPlaysProvider);
    return AsyncSectionView(
      async: plays,
      onRetry: () => ref.invalidate(recentPlaysProvider),
      data: (context) {
        final items = plays.requireValue;
        if (items.isEmpty) return const _NoRecentView();
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => _clearAll(context, ref),
                  icon: const Icon(Icons.clear_all, size: 18),
                  label: const Text('清空最近播放'),
                ),
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemExtent: 56,
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: items.length,
                itemBuilder: (context, i) =>
                    _RecentTile(play: items[i], view: items, index: i),
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _clearAll(BuildContext context, WidgetRef ref) async {
    // 历史只是「听过什么」的记录，清了不可恢复但也不影响任何曲目，
    // 一句话确认即可（和删歌单一个级别）。
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空最近播放'),
        content: const Text('播放记录会全部清掉，曲目本身不受影响。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('清空')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ref.read(playbackRepositoryProvider).clearHistory();
      ref.invalidate(recentPlaysProvider);
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('清不掉：$e')));
      }
    }
  }
}

class _RecentTile extends ConsumerWidget {
  const _RecentTile(
      {required this.play, required this.view, required this.index});

  final RecentPlay play;

  /// 整个视图（点行播放要整体入队）。
  final List<RecentPlay> view;
  final int index;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final track = play.track;
    return ListTile(
      dense: true,
      title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '${track.displayArtist} · ${formatDuration(track.durationMs)}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
      trailing: Text(
        _formatPlayedAt(play.playedAt),
        style: theme.textTheme.bodySmall
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
      // 点行播放：最近播放这个视图顺序入队，从该行开始（§6.3）。
      onTap: () => playTrackList(ref, [for (final p in view) p.track], index),
    );
  }
}

/// 最近一次的播放时间。当年省年份（"11-29 14:05"），跨年补上。
String _formatPlayedAt(int epochMs) {
  final t = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final now = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final hm = '${two(t.hour)}:${two(t.minute)}';
  if (t.year == now.year) return '${two(t.month)}-${two(t.day)} $hm';
  return '${t.year}-${two(t.month)}-${two(t.day)}';
}

class _NoRecentView extends StatelessWidget {
  const _NoRecentView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.history, size: 56, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text('还没有播放记录', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            '听过一首记一首，最近听的歌都在这儿。',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
        ],
      ),
    );
  }
}
