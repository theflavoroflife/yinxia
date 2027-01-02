// §7.2 的「下载」页：队列、进度、速度、失败原因、任务操作（暂停/继续/
// 取消/移除），外加「按专辑分组 + 存储占用 + 按专辑删除」（album_groups.dart
// 管分组，删除走 download.removeAlbum）。单行的「删除记录」仍然是文件保留
// ——清任务和删歌是两件事（§6.5），连文件删的是专辑头上的那把扫帚。
//
// 列表最上面另有一节「已保存的曲目」：唱盘页对远程曲目点「下载」存下来的
// 文件（features/downloads/saved_downloads.dart 的账本）。它们没有任务记录、
// 核心不知道，所以在这一页单独列出——能导出到系统可见目录（FR-3.8，和专辑
// 组同一条链路，Android 上这是它们出现在文件管理器里的唯一途径），能连文件
// 一起删。
//
// iOS 上没有「导出」（design.md §20.2）：下载目录本来就在「文件」App 里（我的
// iPhone → 音匣 → Music），最上面那行直接写这个位置，三个导出按钮不出。
//
// 事件驱动是这一页的骨架（§15.7 陷阱 3）：进度/完成/失败事件经原生端口
// 消息回来，页开着时订阅三个流 → invalidate downloadsProvider 重查列表。
// 页关了也没漏状态：队列真相在 downloads 表里，重开一次 list() 拿全量。
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart' show appConfigProvider;
import '../../core/models/download.dart';
import '../../features/downloads/album_export.dart';
import '../../features/downloads/album_groups.dart';
import '../../features/downloads/providers.dart';
import '../../features/downloads/saved_downloads.dart';
import '../../features/sources/providers.dart'
    show
        cachedTrackIdsProvider,
        offlineCacheProvider,
        offlineCacheStatsProvider;
import '../../platform/ios_files.dart';
import '../../platform/yx_platform.dart';
import '../common/export_snackbar.dart';
import '../common/views.dart';
import '../shell/window_frame.dart'
    show aggregatorCaptionRouteName, qqDownloadCaptionRouteName;
import '../theme/theme.dart';
import 'aggregator_search_page.dart';
import 'qq_music_download_page.dart';
import 'qq_music_downloader_dialog.dart';

class DownloadsPage extends ConsumerStatefulWidget {
  const DownloadsPage({super.key});

  @override
  ConsumerState<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends ConsumerState<DownloadsPage> {
  StreamSubscription<DownloadProgress>? _progressSub;
  StreamSubscription<DownloadDone>? _doneSub;
  StreamSubscription<DownloadError>? _errorSub;

  /// 任务 id → 最近一条进度事件。速度（bps）只在事件里有，列表查询
  /// 拿不到——显示「3.2 MB/s」的来源就这张表。
  final _latest = <String, DownloadProgress>{};

  /// 任务 id → 失败原因的完整句子。列表里只存机器码（DownloadTask.errorCode
  /// 的注释），给人看的话从 download.error 事件里攒。
  final _failureText = <String, String>{};

  /// 分组按列表结果的身份缓存：进度事件的 setState 和真正的列表刷新
  /// 是两次重绘，前一次没必要重新分组、重新 stat（DownloadAlbum.usageBytes）。
  List<DownloadTask>? _groupedFrom;
  List<DownloadAlbum> _groups = const [];

  List<DownloadAlbum> _groupsOf(List<DownloadTask> items) {
    if (!identical(items, _groupedFrom)) {
      _groupedFrom = items;
      _groups = groupDownloads(items);
    }
    return _groups;
  }

  /// 已保存曲目的「文件还在不在」，同样按账本列表的身份缓存。
  List<SavedDownload>? _presentFrom;
  Set<String> _present = const {};

  Set<String> _presentOf(List<SavedDownload> items) {
    if (!identical(items, _presentFrom)) {
      _presentFrom = items;
      _present = {
        for (final item in items)
          if (item.exists) item.trackId,
      };
    }
    return _present;
  }

  @override
  void initState() {
    super.initState();
    // 事件只在页开着时消费（providers.dart 文件头的取舍）。progress 已被
    // 核心节流到 250ms 一条，直接 invalidate 不会刷出风暴。
    _progressSub = ref.read(downloadRepositoryProvider).progress.listen((e) {
      _latest[e.id] = e;
      _refresh();
    });
    _doneSub =
        ref.read(downloadRepositoryProvider).done.listen((_) => _refresh());
    _errorSub = ref.read(downloadRepositoryProvider).errors.listen((e) {
      _failureText[e.id] = e.message;
      _refresh();
    });
  }

  @override
  void dispose() {
    unawaited(_progressSub?.cancel());
    unawaited(_doneSub?.cancel());
    unawaited(_errorSub?.cancel());
    super.dispose();
  }

  void _refresh() {
    if (!mounted) return;
    setState(() {}); // 速度表/失败文案是本页自己的状态。
    ref.invalidate(downloadsProvider); // 列表落库状态走 provider 重查。
  }

  /// §7.2「按专辑删除」的确认 + 执行。对话框把将发生的事说全（几条记录、
  /// 几个文件、腾多少），SnackBar 拿核心返回的实际数报账——被占用没删掉的
  /// 文件核心不会计入，这里也不虚报。
  Future<void> _confirmDeleteAlbum(DownloadAlbum group) async {
    final usage = group.usageBytes;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(dialogContext.tr('删除专辑「{name}」？', {'name': group.name})),
        content: Text(
          group.doneCount > 0
              ? dialogContext.tr(
                  '将移除 {tasks} 条任务记录，并删除 {done} 个已下载文件（约 {size}）。此操作不可恢复。',
                  {
                    'tasks': group.tasks.length,
                    'done': group.doneCount,
                    'size': formatSize(usage),
                  },
                )
              : dialogContext.tr(
                  '将移除 {tasks} 条任务记录。此操作不可恢复。',
                  {'tasks': group.tasks.length},
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(dialogContext.tr('取消')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: YxColors.of(context).danger),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(dialogContext.tr('删除')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final result = await ref
        .read(downloadRepositoryProvider)
        .removeAlbum(group.artist, group.album);
    if (!mounted) return;
    // removeAlbum 不发任务事件（download_repository 的文档头），自己失效。
    // 墓碑的 library.changed 由库侧的 provider 联动收。
    ref.invalidate(downloadsProvider);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(
        result.filesDeleted > 0
            ? context.tr('已删除 {count} 个文件，释放约 {size}。', {
                'count': result.filesDeleted,
                'size': formatSize(result.bytesFreed),
              })
            : context.tr('已移除 {count} 条任务记录。', {'count': result.removed}),
      ),
    ));
  }

  /// FR-3.8「导出」：拷一份已下好的文件到系统可见的地方（album_export.dart
  /// 文件头）。提示那套在 export_snackbar.dart，专辑组和已保存的曲目共用。
  Future<void> _exportAlbum(DownloadAlbum group) => exportWithSnackBars(
        ScaffoldMessenger.of(context),
        ref,
        subject: context.tr('「{name}」', {'name': group.name}),
        run: (target) => exportAlbum(group, target),
      );

  /// 导出整节 / 单首已保存的曲目。
  Future<void> _exportSaved(List<SavedDownload> items, {String? single}) =>
      exportWithSnackBars(
        ScaffoldMessenger.of(context),
        ref,
        subject: single == null
            ? context.tr(' {count} 首', {'count': items.length})
            : context.tr('「{name}」', {'name': single}),
        run: (target) => exportSavedDownloads(items, target),
        emptyHint: context.tr('没有可导出的文件'),
      );

  /// 删一首已保存的曲目：连文件带账（和专辑组头那把扫帚同一个口径，只是
  /// 单曲）。文件删不掉（被占用、下载目录在没插的盘上）时账留着、行也留着，
  /// 用户知道还有这么个文件。
  Future<void> _confirmDeleteSaved(SavedDownload item) async {
    final exists = item.exists;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(dialogContext.tr('删除「{title}」？', {'title': item.title})),
        content: Text(
          exists
              ? dialogContext.tr(
                  '将删除已下载的文件（约 {size}）和这条记录。此操作不可恢复。',
                  {'size': formatSize(item.bytes)},
                )
              : dialogContext.tr('文件已不在，只移除这条记录。此操作不可恢复。'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(dialogContext.tr('取消')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: YxColors.of(context).danger),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(dialogContext.tr('删除')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    final l10n = context.l10n;
    try {
      final file = File(item.path);
      if (file.existsSync()) file.deleteSync();
      await ref.read(savedDownloadStoreProvider).remove(item.trackId);
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(
          content: Text(l10n.tr('没删掉「{title}」：{error}', {
        'title': item.title,
        'error': e,
      }))));
      return;
    }
    ref.invalidate(savedDownloadsProvider);
    messenger.showSnackBar(SnackBar(
        content: Text(l10n.tr('已删除「{title}」', {'title': item.title}))));
  }

  @override
  Widget build(BuildContext context) {
    final tasks = ref.watch(downloadsProvider);
    final downloadDir = ref.watch(downloadSettingsProvider).valueOrNull?.dir;
    final savedAsync = ref.watch(savedDownloadsProvider);
    final saved = savedAsync.valueOrNull ?? const <SavedDownload>[];

    return Column(
      children: [
        if (downloadDir != null && downloadDir.isNotEmpty)
          Card(
            margin: const EdgeInsets.fromLTRB(16, 12, 16, 6),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.folder_outlined,
                          size: 16, color: YxColors.of(context).primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          // iOS 的容器路径又长又没用（每次重装还变），说它在「文件」里的位置。
                          context.tr('下载到：{path}', {
                            'path': YxPlatform.isIOS
                                ? iosMusicInFiles
                                : downloadDir,
                          }),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: YxColors.of(context).textSecondary,
                                  ),
                        ),
                      ),
                    ],
                  ),
                  if (YxPlatform.isWindows ||
                      YxPlatform.isAndroid ||
                      YxPlatform.isIOS) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              settings: const RouteSettings(
                                name: aggregatorCaptionRouteName,
                              ),
                              builder: (_) => const AggregatorSearchPage(),
                            ),
                          ),
                          icon:
                              const Icon(Icons.manage_search_rounded, size: 16),
                          label: Text(context.tr('在线搜歌')),
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              settings: const RouteSettings(
                                name: qqDownloadCaptionRouteName,
                              ),
                              builder: (_) => const QqMusicDownloadPage(),
                            ),
                          ),
                          icon: const Icon(Icons.search_rounded, size: 16),
                          label: Text(context.tr('搜索下载')),
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                        ),
                        if (YxPlatform.isWindows)
                          IconButton(
                            tooltip: context.tr('QQ 音乐下载器'),
                            onPressed: () => showQqMusicDownloaderDialog(
                                context, downloadDir),
                            icon: const Icon(Icons.open_in_new, size: 16),
                            visualDensity: VisualDensity.compact,
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        const _OfflineCacheSummary(),
        Expanded(
          child: AsyncSectionView(
            async: tasks,
            onRetry: () => ref.invalidate(downloadsProvider),
            data: (context) {
              final items = tasks.requireValue;
              // 账本还在读：先转圈，别先闪一下「没有下载任务」再冒出一节。
              if (savedAsync.isLoading) return const LoadingView();
              if (items.isEmpty && saved.isEmpty) return const _EmptyView();
              return _AlbumList(
                groups: _groupsOf(items),
                saved: saved,
                present: _presentOf(saved),
                latest: _latest,
                failureText: _failureText,
                onDeleteAlbum: _confirmDeleteAlbum,
                onExportAlbum: _exportAlbum,
                onDeleteSaved: _confirmDeleteSaved,
                onExportSaved: _exportSaved,
              );
            },
          ),
        ),
      ],
    );
  }
}

class _OfflineCacheSummary extends ConsumerWidget {
  const _OfflineCacheSummary();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final stats = ref.watch(offlineCacheStatsProvider).valueOrNull;
    final maxBytes = ref.watch(appConfigProvider).cacheMaxBytes;
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
      ),
      child: ListTile(
        dense: true,
        leading: Icon(Icons.offline_pin_outlined,
            color: YxColors.of(context).primary),
        title: Text(context.tr('离线缓存')),
        subtitle: Text(stats == null
            ? context.tr('正在读取缓存占用…')
            : context.tr('{count} 首 · {used} / {max}', {
                'count': stats.count,
                'used': _cacheSize(stats.bytes),
                'max': _cacheSize(maxBytes),
              })),
        trailing: TextButton(
          onPressed: stats == null || stats.count == 0
              ? null
              : () async {
                  final cache = await ref.read(offlineCacheProvider.future);
                  await cache.clearUnpinned();
                  ref.invalidate(cachedTrackIdsProvider);
                  ref.invalidate(offlineCacheStatsProvider);
                },
          child: Text(context.tr('清除未钉住')),
        ),
      ),
    );
  }

  static String _cacheSize(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}

/// 列表的一行：已保存曲目的节头（[savedHeader]）或一行（[saved] 非空）、
/// 专辑头（[album] 非空）或任务行（[task] 非空）。
class _Row {
  const _Row({this.album, this.task, this.saved, this.savedHeader = false});
  final DownloadAlbum? album;
  final DownloadTask? task;
  final SavedDownload? saved;
  final bool savedHeader;
}

/// 列表：最上面是「已保存的曲目」一节（有账才出），下面按专辑分组的队列。
/// 专辑头显示「专辑 · 艺术家 · N 首 · 存储占用」和整组删除按钮；组里每条
/// 仍是原来的任务行。
class _AlbumList extends StatelessWidget {
  const _AlbumList({
    required this.groups,
    required this.saved,
    required this.present,
    required this.latest,
    required this.failureText,
    required this.onDeleteAlbum,
    required this.onExportAlbum,
    required this.onDeleteSaved,
    required this.onExportSaved,
  });

  final List<DownloadAlbum> groups;
  final List<SavedDownload> saved;

  /// 文件还在盘上的那些条目的曲目 id（页面按列表身份 stat 一次）。
  final Set<String> present;
  final Map<String, DownloadProgress> latest;
  final Map<String, String> failureText;
  final ValueChanged<DownloadAlbum> onDeleteAlbum;
  final ValueChanged<DownloadAlbum> onExportAlbum;
  final ValueChanged<SavedDownload> onDeleteSaved;
  final void Function(List<SavedDownload> items, {String? single})
      onExportSaved;

  @override
  Widget build(BuildContext context) {
    // 头和自己组的任务交错：头 1、组 1 的任务、头 2、组 2 的任务……
    final rows = <_Row>[
      if (saved.isNotEmpty) ...[
        const _Row(savedHeader: true),
        for (final s in saved) _Row(saved: s),
      ],
      for (final g in groups) ...[
        _Row(album: g),
        for (final t in g.tasks) _Row(task: t),
      ],
    ];
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final row = rows[i];
        final album = row.album;
        if (album != null) {
          return _AlbumHeader(
            album: album,
            onDelete: () => onDeleteAlbum(album),
            onExport: () => onExportAlbum(album),
          );
        }
        if (row.savedHeader) {
          return _SavedHeader(
            count: saved.length,
            bytes: saved.fold(0, (sum, item) => sum + item.bytes),
            onExport: () => onExportSaved(saved),
          );
        }
        final item = row.saved;
        if (item != null) {
          return _SavedTile(
            item: item,
            exists: present.contains(item.trackId),
            onExport: () => onExportSaved([item], single: item.title),
            onDelete: () => onDeleteSaved(item),
          );
        }
        final task = row.task!;
        return _TaskTile(
          task: task,
          latest: latest[task.id],
          failureText: failureText[task.id],
        );
      },
    );
  }
}

/// 「已保存的曲目」的节头：标题 + 首数 + 占用，尾上整节导出。
class _SavedHeader extends StatelessWidget {
  const _SavedHeader({
    required this.count,
    required this.bytes,
    required this.onExport,
  });

  final int count;
  final int bytes;
  final VoidCallback onExport;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 0),
      child: Row(
        children: [
          Icon(Icons.save_alt_outlined,
              size: 20, color: YxColors.of(context).textSecondary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(context.tr('已保存的曲目'),
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600)),
                Text(
                  [
                    context.tr('唱盘页下载'),
                    context.tr('{count} 首', {'count': count}),
                    formatSize(bytes),
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: YxColors.of(context).textSecondary),
                ),
              ],
            ),
          ),
          if (YxPlatform.isIOS)
            // 文件已经在「文件」App 里了，没有「导出」这一步；写一句位置。
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Text(
                context.tr('在{path} 里', {'path': iosMusicInFiles}),
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: YxColors.of(context).textSecondary),
              ),
            )
          else
            IconButton(
              icon: const Icon(Icons.drive_file_move_outlined, size: 20),
              tooltip: YxPlatform.isAndroid
                  ? context.tr('导出到系统音乐目录')
                  : context.tr('导出到…'),
              onPressed: onExport,
            ),
        ],
      ),
    );
  }
}

/// 一首已保存的曲目。文件不在了（用户在文件管理器里删了、下载目录在没插的
/// 盘上）要在行上说清楚：导出会失败，删除只销账。
class _SavedTile extends StatelessWidget {
  const _SavedTile({
    required this.item,
    required this.exists,
    required this.onExport,
    required this.onDelete,
  });

  final SavedDownload item;
  final bool exists;
  final VoidCallback onExport;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      dense: true,
      leading: Icon(
        exists ? Icons.music_note_outlined : Icons.help_outline,
        size: 24,
        color: exists
            ? theme.colorScheme.onSurfaceVariant
            : theme.colorScheme.error,
      ),
      title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          if (item.artist.isNotEmpty) item.artist,
          if (exists) formatSize(item.bytes) else context.tr('文件不在了'),
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!YxPlatform.isIOS)
            IconButton(
              icon: const Icon(Icons.drive_file_move_outlined, size: 20),
              tooltip: YxPlatform.isAndroid
                  ? context.tr('导出到系统音乐目录')
                  : context.tr('导出到…'),
              onPressed: onExport,
            ),
          IconButton(
            icon: const Icon(Icons.delete_outline, size: 20),
            // 和任务行的「删除记录（文件保留）」区分开：这个连文件删。
            tooltip: context.tr('删除文件和记录'),
            onPressed: onDelete,
          ),
        ],
      ),
    );
  }
}

/// 专辑头：展示名（空 → 未知专辑）、艺术家、任务数、已完成文件的占用，
/// 尾上整组删除。占用只在有已下好的文件时显示——排队/失败的任务没有
/// 「占用」可言。
class _AlbumHeader extends StatelessWidget {
  const _AlbumHeader({
    required this.album,
    required this.onDelete,
    required this.onExport,
  });

  final DownloadAlbum album;
  final VoidCallback onDelete;
  final VoidCallback onExport;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final usage = album.usageBytes;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 0),
      child: Row(
        children: [
          Icon(Icons.album_outlined,
              size: 20, color: YxColors.of(context).textSecondary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(album.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600)),
                Text(
                  [
                    album.artistLabel,
                    context.tr('{count} 首', {'count': album.tasks.length}),
                    if (usage > 0) formatSize(usage),
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: YxColors.of(context).textSecondary),
                ),
              ],
            ),
          ),
          // FR-3.8：没有下好的文件就没东西可导；iOS 上文件本来就在「文件」App 里。
          if (album.doneCount > 0 && !YxPlatform.isIOS)
            IconButton(
              icon: const Icon(Icons.drive_file_move_outlined, size: 20),
              tooltip: YxPlatform.isAndroid
                  ? context.tr('导出到系统音乐目录')
                  : context.tr('导出到…'),
              onPressed: onExport,
            ),
          IconButton(
            icon: const Icon(Icons.delete_sweep_outlined, size: 20),
            // 和单行的 delete_outline（删记录，文件保留）区分开：这把扫帚
            // 连文件一起扫。
            tooltip: context.tr('删除整个专辑（连文件）'),
            onPressed: onDelete,
          ),
        ],
      ),
    );
  }
}

/// 空队列：既没有任务、也没有已保存的曲目。「去发现页」这半句在移动端
/// 导航重构（M5 收尾）之前只能算提示文案——桌面 rail 上发现页就在旁边。
class _EmptyView extends ConsumerWidget {
  const _EmptyView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.download_done_outlined,
              size: 72, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text(context.tr('没有下载任务'), style: theme.textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            context.tr('去发现页搜一首歌点下载，或在唱盘页下载远程曲目，都会出现在这里。'),
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
        ],
      ),
    );
  }
}

/// 一条任务。状态文案 + 进度条（总大小未知时上不确定的那种——
/// DownloadTask.progress 的注释：硬凑百分比只会让它卡住不动）+ 操作排。
class _TaskTile extends ConsumerWidget {
  const _TaskTile(
      {required this.task, required this.latest, required this.failureText});

  final DownloadTask task;
  final DownloadProgress? latest;
  final String? failureText;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final running = task.state == DownloadState.running;
    // widget 字段不做 null 提升：取局部变量再判空。
    final progress = latest;

    // 跑着的那行：已下 / 总大小 · 速度 · 剩余时间（FR-3.4）。总大小未知
    // （DownloadTask.progress 的注释）时至少把已下字节数给出来，速度和剩余
    // 时间只在事件里有（bps）——剩余 = 剩余字节 / 瞬时速度，前几秒会很跳，
    // 所以 10 秒以内不显示。
    final int? etaMs =
        (task.bytesTotal != null && progress != null && progress.bps > 0)
            ? ((task.bytesTotal! - task.bytesDone) * 1000 ~/ progress.bps)
            : null;
    final String runningText = [
      if (task.bytesTotal != null)
        '${formatSize(task.bytesDone)} / ${formatSize(task.bytesTotal!)}'
      else if (progress != null)
        formatSize(progress.bytes),
      if (progress != null && progress.bps > 0) '${formatSize(progress.bps)}/s',
      if (etaMs != null && etaMs >= 10000)
        context.tr('剩余 {duration}', {'duration': formatDuration(etaMs)}),
    ].join(' · ');

    final subtitle = switch (task.state) {
      DownloadState.queued => context.tr('排队中'),
      DownloadState.running => runningText,
      DownloadState.paused =>
        context.tr('已暂停 · {size}', {'size': formatSize(task.bytesDone)}),
      DownloadState.done => context.tr('已完成'),
      DownloadState.failed => context.tr('失败：{reason}', {
          'reason': failureText ?? task.errorCode ?? context.tr('未知原因'),
        }),
      DownloadState.cancelled => context.tr('已取消'),
    };

    return Column(
      children: [
        ListTile(
          dense: true,
          leading: Icon(
            switch (task.state) {
              DownloadState.done => Icons.check_circle_outline,
              DownloadState.failed => Icons.error_outline,
              DownloadState.cancelled => Icons.block,
              DownloadState.paused => Icons.pause_circle_outline,
              _ => Icons.download_outlined,
            },
            size: 24,
            color: switch (task.state) {
              DownloadState.done => theme.colorScheme.primary,
              DownloadState.failed => theme.colorScheme.error,
              _ => theme.colorScheme.onSurfaceVariant,
            },
          ),
          title: Text(task.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            task.artist.isEmpty ? subtitle : '${task.artist} · $subtitle',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
          trailing: _actions(context, ref),
        ),
        // 进度条只在跑着时画：排队没有可量的进度（画不确定的那种会永远
        // 动下去，pumpAndSettle 系的用例直接挂），终态（含暂停）不占地方。
        if (running)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: LinearProgressIndicator(
              // 总大小未知时上不确定的那种（DownloadTask.progress 的注释）。
              value: task.progress,
              minHeight: 3,
            ),
          ),
      ],
    );
  }

  /// 操作排按状态给：跑着→暂停；暂停/失败/取消→继续（done 除外，要重下
  /// 得回发现页再点一次下载）；排队→可取消；任何状态都可移除记录。
  Widget? _actions(BuildContext context, WidgetRef ref) {
    // pause/resume/remove **不发事件**（download_repository 的文档头），
    // 操作完自己失效列表，别等一个永远不来的事件把行卡在旧状态上。
    Future<void> act(Future<bool> Function() op) async {
      await op();
      ref.invalidate(downloadsProvider);
    }

    final repo = ref.read(downloadRepositoryProvider);
    final List<IconButton> buttons = [
      if (task.state == DownloadState.running)
        IconButton(
          icon: const Icon(Icons.pause, size: 20),
          tooltip: context.tr('暂停'),
          onPressed: () => act(() => repo.pause(task.id)),
        ),
      if (task.state.canResume)
        IconButton(
          icon: const Icon(Icons.play_arrow, size: 22),
          tooltip: task.state == DownloadState.failed
              ? context.tr('重试')
              : context.tr('继续'),
          onPressed: () => act(() => repo.resume(task.id)),
        ),
      if (task.state == DownloadState.queued ||
          task.state == DownloadState.running)
        IconButton(
          icon: const Icon(Icons.close, size: 20),
          tooltip: context.tr('取消（半截文件会删掉）'),
          onPressed: () => act(() => repo.cancel(task.id)),
        ),
      IconButton(
        icon: const Icon(Icons.delete_outline, size: 20),
        // 已完成的也走这里：删的是任务记录，文件不删（download_repository
        // 的 remove 注释——清任务和删歌是两件事）。
        tooltip: context.tr('删除记录（文件保留）'),
        onPressed: () => act(() => repo.remove(task.id)),
      ),
    ];
    return Row(mainAxisSize: MainAxisSize.min, children: buttons);
  }
}
