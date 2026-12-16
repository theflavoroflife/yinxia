// 「随身携带」开关（L2 文件同步）的原生那一支：原来 playlist_detail_page.dart
// 里的 _CarryButton，原样搬过来的；同步引擎（l2SyncProvider）改由它自己看，歌单
// 详情页不用再知道它。自己做状态：AppConfig 是可变对象、appConfigProvider 是值
// provider，改了它这个图标不会自己翻。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../config/providers.dart';
import '../../../core/models/track.dart';
import '../../../features/library/providers.dart' show libraryRootsProvider;
import '../../../features/playlist/providers.dart';
import '../../../features/sources/providers.dart'
    show cachedTrackIdsProvider, offlineCacheProvider;
import '../../../features/sync/providers.dart' show l2SyncProvider;

class CarryButton extends ConsumerStatefulWidget {
  const CarryButton({
    super.key,
    required this.playlistId,
    required this.rows,
    required this.remote,
  });

  final String playlistId;
  final List<PlaylistTrackRow> rows;

  /// 歌单里有没有远程音乐源上的歌（页面算好的）。没有、又没开同步时整个
  /// 不显示。
  final bool remote;

  @override
  ConsumerState<CarryButton> createState() => _CarryButtonState();
}

class _CarryButtonState extends ConsumerState<CarryButton> {
  late bool _carried = ref
      .read(appConfigProvider)
      .syncCarryPlaylists
      .contains(widget.playlistId);

  Future<void> _toggle() async {
    final messenger = ScaffoldMessenger.of(context);
    final container = ProviderScope.containerOf(context, listen: false);
    final config = ref.read(appConfigProvider);
    final l2 = ref.read(l2SyncProvider);
    final roots = ref.read(libraryRootsProvider).valueOrNull ?? const [];
    final remoteIds = widget.rows
        .map((row) => row.track)
        .whereType<Track>()
        .where((track) =>
            roots.any((root) => root.id == track.rootId && root.isRemote))
        .map((track) => track.id)
        .toList();
    final on = config.toggleCarryPlaylist(widget.playlistId);
    await config.save();
    if (mounted) setState(() => _carried = on);
    // 桌面上可以在下载期间换歌单，缓存任务继续由应用的容器管理。
    var skipped = 0;
    if (remoteIds.isNotEmpty && on) {
      final cache = await container.read(offlineCacheProvider.future);
      final results = await Future.wait(remoteIds.map((id) async {
        try {
          return await cache.download(id, pinned: true);
        } on Object {
          return false;
        }
      }));
      skipped = results.where((stored) => !stored).length;
    } else if (remoteIds.isNotEmpty) {
      final cache = await container.read(offlineCacheProvider.future);
      await cache.pin(remoteIds, false);
    }
    if (remoteIds.isNotEmpty) container.invalidate(cachedTrackIdsProvider);
    if (l2 != null) {
      final report = await l2.plan();
      if (messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(report.summary())));
      }
    } else if (messenger.mounted) {
      messenger.showSnackBar(SnackBar(
          content:
              Text(on ? yxTr('已开始缓存歌单中的远程歌曲') : yxTr('已取消钉住，缓存将按空间规则清理'))));
      if (skipped > 0) {
        messenger.showSnackBar(SnackBar(
            content:
                Text(yxTr('{n} 首未能缓存，检查网络和“仅 Wi-Fi 下载”设置', {'n': skipped}))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l2 = ref.watch(l2SyncProvider);
    if (!widget.remote && l2 == null) return const SizedBox.shrink();
    return IconButton(
      icon: Icon(_carried
          ? Icons.download_for_offline
          : Icons.download_for_offline_outlined),
      tooltip: _carried
          ? context.tr('取消随身携带')
          : l2 != null
              ? context.tr('随身携带（从同步服务器拉到本机）')
              : context.tr('随身携带（缓存歌单中的远程歌曲）'),
      onPressed: _toggle,
    );
  }
}
