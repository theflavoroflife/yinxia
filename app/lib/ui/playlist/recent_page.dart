// §7.2 的「最近播放」页：play_history 倒序、同曲折叠（展示策略，见
// features/playback/providers.dart 的注释）。清空走 history.clear
// （可选 before 时间戳，这里整页清）+ 显式 invalidate（history 不发事件）。
//
// 2026-12-02 起和别的曲目列表同一个样子（design.md §7.3 落地注）：头部 +
// 「▶ 播放全部」+「清空最近播放」，下面是共用的曲目表（track_table.dart），
// 行尾那一格是上次播放的时间（窄窗口是紧凑行，时间并进标题下的小字）。
// 页面自带头部，壳不再给它加标题。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../features/playback/providers.dart';
import '../../../playback/player_providers.dart';
import '../common/persistent_scroll.dart';
import '../common/track_selection.dart';
import '../common/track_table.dart';
import '../common/views.dart';
import '../theme/theme.dart';

/// 「上次播放时间」那一格的宽度。
const _playedAtWidth = 104.0;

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
        final view = [for (final p in items) p.track];
        return Column(
          children: [
            TrackListHeader(
              title: context.tr('最近播放'),
              icon: Icons.history,
              meta: context.tr('{n} 首', {'n': items.length}),
              actions: [
                PlayAllButton(
                  // 最近播放这个视图顺序入队，从头开始（§6.3）。
                  onPressed: () => unawaited(
                      playTrackList(ref, view, 0, skipUnavailable: true)),
                ),
                const SizedBox(width: 12),
                TextButton.icon(
                  onPressed: () => _clearAll(context, ref),
                  icon: const Icon(Icons.clear_all, size: 18),
                  label: Text(context.tr('清空最近播放')),
                ),
              ],
            ),
            TrackTableHeader(
              tailLabel: context.tr('上次播放'),
              tailWidth: _playedAtWidth,
            ),
            Expanded(
              // 多选和键盘（common/track_selection.dart）。
              child: PersistentScrollView(
                storageKey: 'recent',
                trackIds: [for (final t in view) t.id],
                itemExtent: trackRowExtent,
                builder: (context, controller, flushScroll) =>
                    SelectableTrackList(
                  tracks: view,
                  onPlay: (i) {
                    flushScroll();
                    unawaited(playTrackList(ref, view, i));
                  },
                  child: Scrollbar(
                    controller: controller,
                    child: ListView.builder(
                      controller: controller,
                      itemExtent: trackRowExtent,
                      padding: const EdgeInsets.only(bottom: 24),
                      itemCount: items.length,
                      itemBuilder: (context, i) => TrackRow(
                        track: items[i].track,
                        index: i,
                        tailText: formatPlayedAt(items[i].playedAt),
                        tailWidth: _playedAtWidth,
                        // 点行播放：最近播放这个视图顺序入队，从该行开始（§6.3）。
                        onTap: () {
                          flushScroll();
                          unawaited(playTrackList(ref, view, i));
                        },
                      ),
                    ),
                  ),
                ),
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
        title: Text(context.tr('清空最近播放')),
        content: Text(context.tr('播放记录会全部清掉，曲目本身不受影响。')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.tr('取消'))),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.tr('清空'))),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ref.read(playbackRepositoryProvider).clearHistory();
      ref.invalidate(recentPlaysProvider);
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('清不掉：{error}', {'error': e}))));
      }
    }
  }
}

/// 最近一次的播放时间。当年省年份（"11-29 14:05"），跨年补上。
String formatPlayedAt(int epochMs) {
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
          Text(context.tr('还没有播放记录'), style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            context.tr('听过一首记一首，最近听的歌都在这儿。'),
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
        ],
      ),
    );
  }
}
