// 原生那一支：2026-12-14 从 player_page.dart 原样挪过来（design.md §23.8
// 第 5 步）——「下载中」的小圈原先是播放页自己的状态，现在归这个按钮。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../../features/downloads/album_export.dart' show exportSavedDownloads;
import '../../features/downloads/providers.dart'
    show libraryTrackDownloadProvider, savedDownloadStoreProvider;
import '../../features/library/providers.dart';
import '../../platform/ios_files.dart' show iosMusicInFiles;
import '../../platform/yx_platform.dart';
import '../common/export_snackbar.dart' show exportWithSnackBars;

/// 远程音乐源上的歌：下载到本机的按钮（下载中换成小圈）。本机上的歌不出。
class PlayerDownloadButton extends ConsumerStatefulWidget {
  const PlayerDownloadButton({super.key, required this.track});

  final Track track;

  @override
  ConsumerState<PlayerDownloadButton> createState() =>
      _PlayerDownloadButtonState();
}

class _PlayerDownloadButtonState extends ConsumerState<PlayerDownloadButton> {
  final _downloading = <String>{};

  @override
  Widget build(BuildContext context) {
    final track = widget.track;
    final root = ref
        .watch(libraryRootsProvider)
        .valueOrNull
        ?.where((root) => root.id == track.rootId)
        .firstOrNull;
    final busy = _downloading.contains(track.id);
    return IconButton(
      tooltip: busy
          ? context.tr('正在下载')
          : (root?.isRemote == false ? context.tr('已在本机') : context.tr('下载')),
      icon: busy
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.file_download_outlined),
      onPressed: !busy && root != null && root.isRemote
          ? () => _downloadTrack(track, root)
          : null,
    );
  }

  /// 下载结果通过提示显示。Android 的下载目录是 App 私有的（§18.8），提示里
  /// 直接给「导出到系统音乐目录」的入口（FR-3.8）——和下载页「已保存的曲目」
  /// 走同一条链路（export_snackbar.dart）。iOS 的下载目录在「文件」App 里
  /// （design.md §20.2），提示里只说它在哪。
  Future<void> _downloadTrack(Track track, LibraryRoot root) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _downloading.add(track.id));
    String message;
    SnackBarAction? action;
    try {
      final file =
          await ref.read(libraryTrackDownloadProvider).save(track, root);
      if (YxPlatform.isAndroid) {
        message = yxTr('已下载：{target}', {'target': file.uri.pathSegments.last});
        final saved = await ref.read(savedDownloadStoreProvider).find(track.id);
        if (saved != null) {
          action = SnackBarAction(
            label: yxTr('导出'),
            onPressed: () {
              if (!mounted) return;
              exportWithSnackBars(
                messenger,
                ref,
                subject: yxTr('「{title}」', {'title': track.title}),
                run: (target) => exportSavedDownloads([saved], target),
                emptyHint: yxTr('没有可导出的文件'),
              );
            },
          );
        }
      } else if (YxPlatform.isIOS) {
        // iOS 的下载目录在「文件」App 里（design.md §20.2）；容器路径又长又没用。
        message = yxTr('已下载：{name}（在{location} 里）', {
          'name': file.uri.pathSegments.last,
          'location': iosMusicInFiles,
        });
      } else {
        // 桌面的下载目录用户够得着，给全路径。
        message = yxTr('已下载：{target}', {'target': file.path});
      }
    } on Object catch (error) {
      message = yxTr('下载失败：{error}', {'error': error});
    } finally {
      if (mounted) setState(() => _downloading.remove(track.id));
    }
    if (messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(message), action: action));
    }
  }
}
