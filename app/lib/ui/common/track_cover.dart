// 列表里的小封面（§7.3 落地注，2026-12-02）：歌曲行、播放栏用。
//
// 路径按 trackId 查（`cover.get` 的 trackId 分支）：核心会按 §6.2 的顺序找——
// 自己的封面 → 同专辑借一张；都没有、缓存缺文件 → null，这里画占位图。
// 用 trackId 而不是 Track.coverId 当 family 参数，是因为借来的封面曲目自己
// 身上没有 coverId；同一专辑的几十首各查一次也就是一次库查询，160 档缩略图
// 文件是同一份。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/library/providers.dart';
import '../theme/theme.dart';

/// 曲目封面（160 档）的文件路径。取不到（曲目刚被移出库之类）给 null。
final trackCoverPathProvider =
    FutureProvider.autoDispose.family<String?, String>((ref, trackId) async {
  try {
    return await ref
        .watch(libraryRepositoryProvider)
        .coverPath(trackId, px: 160);
  } on Object {
    return null;
  }
});

class TrackCover extends ConsumerWidget {
  const TrackCover({
    super.key,
    required this.trackId,
    this.size = 40,
    this.radius = YxRadii.coverSmall,
  });

  /// null = 在线试听（不进库，没有封面可查）。
  final String? trackId;
  final double size;
  final Radius radius;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final path = trackId == null
        ? null
        : ref.watch(trackCoverPathProvider(trackId!)).valueOrNull;
    if (path == null) {
      final colors = YxColors.of(context);
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: colors.fill,
          borderRadius: BorderRadius.all(radius),
        ),
        child: Icon(Icons.music_note,
            size: size * 0.5, color: colors.textTertiary),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.all(radius),
      child: Image.file(
        File(path),
        width: size,
        height: size,
        fit: BoxFit.cover,
        // 列表里几十张一起解码，按显示大小解，别按原图。
        cacheWidth: (size * 2).round(),
        errorBuilder: (_, __, ___) => Container(
          width: size,
          height: size,
          color: YxColors.of(context).fill,
        ),
      ),
    );
  }
}
