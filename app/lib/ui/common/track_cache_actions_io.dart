// 缓存动作的原生那一支：原来 track_cells.dart 里的 _cacheTracks，原样搬过来的。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/track.dart';
import '../../features/sources/cached_ids.dart';
import '../../features/sources/providers.dart'
    show offlineCacheProvider, offlineCacheStatsProvider;
import 'track_cells.dart' show trackLocation;

const trackCacheSupported = true;

/// 缓存到本机（[remove] 为 false 时只缓存还没缓存的）/ 移除离线缓存（只移除
/// 已经缓存的）。缓存任务一首一首下；有失败的汇总成一条提示。
Future<void> cacheTracks(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks, {
  required bool remove,
}) async {
  final targets = <Track>[];
  for (final track in tracks) {
    final (:remote, :cached) = trackLocation(ref, track, watch: false);
    if (remote && cached == remove) targets.add(track);
  }
  if (targets.isEmpty) return;
  try {
    final cache = await ref.read(offlineCacheProvider.future);
    var failed = 0;
    Object? firstError;
    for (final track in targets) {
      try {
        if (remove) {
          await cache.remove(track.id);
        } else {
          // 返回 false 是「没缓存」（比如来源暂时不可用时的跳过），不算失败。
          await cache.download(track.id);
        }
      } on Object catch (error) {
        failed++;
        firstError ??= error;
      }
    }
    ref.invalidate(cachedTrackIdsProvider);
    ref.invalidate(offlineCacheStatsProvider);
    if (failed > 0 && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(targets.length == 1
            ? context.tr('缓存操作失败：{error}', {'error': firstError})
            : context.tr('{count} 首缓存操作失败', {'count': failed})),
      ));
    }
  } on Object catch (error) {
    // 拿不到缓存服务本身。
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.tr('缓存操作失败：{error}', {'error': error}))),
      );
    }
  }
}
