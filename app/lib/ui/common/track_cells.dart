// 歌曲行上的几个小件（§7.3 落地注，2026-12-02），歌曲页、播放栏、各曲目
// 列表共用：红心、行尾 ⋯ 菜单、「正在播放」的小音柱。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../../features/library/data/library_repository.dart' show absoluteTrackPath;
import '../../features/library/providers.dart';
import '../../features/playlist/providers.dart';
import '../library/tag_edit_dialog.dart';
import '../playlist/add_to_playlist_dialog.dart';
import '../theme/theme.dart';
import '../transcode/transcode_dialog.dart';

/// 红心：点亮 = 收藏，再点取消。favorite.set 幂等，连点无害；这组 FFI 不发
/// 事件（features/playlist/providers.dart 文件头），改完手动失效。
class FavoriteButton extends ConsumerWidget {
  const FavoriteButton({
    super.key,
    required this.trackId,
    this.size = 16,
    this.tooltip = true,
  });

  final String trackId;
  final double size;

  /// 列表行里每行一个红心，几十个 tooltip 一晃而过太吵；列表里关掉，
  /// 播放栏那种孤零零的一个留着。
  final bool tooltip;

  static Future<void> toggle(WidgetRef ref, String trackId) async {
    final favored =
        ref.read(favoriteIdsProvider).valueOrNull?.contains(trackId) ?? false;
    await ref.read(playlistRepositoryProvider).setFavorite(trackId, !favored);
    ref.invalidate(favoriteIdsProvider);
    ref.invalidate(favoriteTracksProvider);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final favored =
        ref.watch(favoriteIdsProvider).valueOrNull?.contains(trackId) ?? false;
    final colors = YxColors.of(context);
    return IconButton(
      tooltip: tooltip ? (favored ? '取消收藏' : '收藏') : null,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 32, height: 32),
      iconSize: size,
      icon: favored
          ? Icon(Icons.favorite, color: colors.primary)
          : Icon(Icons.favorite_outline,
              color: favored ? colors.primary : null),
      onPressed: () => toggle(ref, trackId),
    );
  }
}

/// 行尾 ⋯：「加入歌单」（M4）、「编辑标签…」（FR-1.9）和「转换格式…」
/// （M6，§6.6 的单文件入口）。多选批量、右键菜单留后续。
class TrackRowMenu extends ConsumerWidget {
  const TrackRowMenu({super.key, required this.track});

  final Track track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return PopupMenuButton<String>(
      icon: const Icon(Icons.more_vert, size: 18),
      tooltip: '更多',
      itemBuilder: (context) => [
        const PopupMenuItem(value: 'playlist', child: Text('加入歌单…')),
        const PopupMenuItem(value: 'tags', child: Text('编辑标签…')),
        if (transcodeAvailable)
          const PopupMenuItem(value: 'transcode', child: Text('转换格式…')),
      ],
      onSelected: (action) async {
        if (action == 'playlist') {
          await showAddToPlaylistDialog(context, ref, track.id);
        } else if (action == 'tags') {
          // FR-1.9：单曲编辑，文件和曲库一起改；改完核心发 library.changed 刷新。
          await showTagEditDialog(context, ref, tracks: [track]);
        } else if (action == 'transcode') {
          // Track.path 是相对 root 的：转码要绝对路径，得对回 root 拼接。
          final roots = ref.read(libraryRootsProvider).valueOrNull ??
              const <LibraryRoot>[];
          await showTranscodeDialog(context,
              inputs: [absoluteTrackPath(track, roots)], title: track.title);
        }
      },
    );
  }
}

/// 「正在播放」的小音柱：三根高低不齐的竖条。不做动画——列表里挂一个
/// 永不停的 Ticker，用例里的 pumpAndSettle 就再也停不下来（§15.7）。
class PlayingBars extends StatelessWidget {
  const PlayingBars({super.key, this.size = 14, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: Size.square(size),
        painter: _BarsPainter(color ?? YxColors.of(context).primary),
      );
}

class _BarsPainter extends CustomPainter {
  const _BarsPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const heights = [0.45, 1.0, 0.7];
    final barWidth = size.width / 5;
    final paint = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 3; i++) {
      final x = barWidth * (i * 2 + 0.5);
      final h = size.height * heights[i];
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, (size.height - h) / 2, barWidth, h),
          Radius.circular(barWidth / 2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_BarsPainter old) => old.color != color;
}
