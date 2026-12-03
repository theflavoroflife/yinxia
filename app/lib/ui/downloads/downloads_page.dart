// §7.2 的「下载」页：队列、进度、速度、失败原因、任务操作（暂停/继续/
// 取消/移除），外加「按专辑分组 + 存储占用 + 按专辑删除」（album_groups.dart
// 管分组，删除走 download.removeAlbum）。单行的「删除记录」仍然是文件保留
// ——清任务和删歌是两件事（§6.5），连文件删的是专辑头上的那把扫帚。
//
// 事件驱动是这一页的骨架（§15.7 陷阱 3）：进度/完成/失败事件经原生端口
// 消息回来，页开着时订阅三个流 → invalidate downloadsProvider 重查列表。
// 页关了也没漏状态：队列真相在 downloads 表里，重开一次 list() 拿全量。
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../config/providers.dart' show appConfigProvider;
import '../../core/models/download.dart';
import '../../features/downloads/album_export.dart';
import '../../features/downloads/album_groups.dart';
import '../../features/downloads/providers.dart';
import '../../features/sources/providers.dart'
    show
        cachedTrackIdsProvider,
        offlineCacheProvider,
        offlineCacheStatsProvider;
import '../common/views.dart';
import '../theme/theme.dart';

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
        title: Text('删除专辑「${group.name}」？'),
        content: Text(
          '将移除 ${group.tasks.length} 条任务记录'
          '${group.doneCount > 0 ? '，并删除 ${group.doneCount} 个已下载文件（约 ${formatSize(usage)}）' : ''}。'
          '此操作不可恢复。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: YxColors.of(context).danger),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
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
            ? '已删除 ${result.filesDeleted} 个文件，释放约 ${formatSize(result.bytesFreed)}。'
            : '已移除 ${result.removed} 条任务记录。',
      ),
    ));
  }

  /// FR-3.8「导出」：拷一份已下好的文件到系统可见的地方（album_export.dart
  /// 文件头）。结果用 SnackBar 报账。
  Future<void> _exportAlbum(DownloadAlbum group) async {
    final messenger = ScaffoldMessenger.of(context);
    final AlbumExportTarget? target;
    try {
      target = await ref.read(albumExportTargetProvider)();
    } on ExportTargetUnavailable catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
      return;
    }
    if (target == null || !mounted) return;
    messenger.showSnackBar(SnackBar(content: Text('正在导出「${group.name}」…')));
    final result = await exportAlbum(group, target);
    if (!mounted) return;
    messenger.hideCurrentSnackBar();
    final where =
        target is DirectoryExportTarget ? target.root : '系统「音乐/Yinxia」';
    messenger.showSnackBar(SnackBar(
      content: Text([
        if (result.exported > 0) '已导出 ${result.exported} 首到 $where',
        if (result.skipped > 0) '${result.skipped} 首已在目标里',
        if (result.failed > 0)
          '${result.failed} 首失败（${result.firstError ?? '未知原因'}）',
        if (result.exported + result.skipped + result.failed == 0)
          '这个专辑还没有下好的文件',
      ].join('，')),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final tasks = ref.watch(downloadsProvider);
    final settings = ref.watch(downloadSettingsProvider).valueOrNull;

    return Column(
      children: [
        if (settings != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Row(
              children: [
                Icon(Icons.folder_outlined,
                    size: 16, color: YxColors.of(context).textSecondary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '下载到：${settings.dir}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: YxColors.of(context).textSecondary),
                  ),
                ),
              ],
            ),
          ),
        const _OfflineCacheSummary(),
        Expanded(
          child: AsyncSectionView(
            async: tasks,
            onRetry: () => ref.invalidate(downloadsProvider),
            data: (context) {
              final items = tasks.requireValue;
              if (items.isEmpty) return const _EmptyView();
              return _AlbumList(
                groups: _groupsOf(items),
                latest: _latest,
                failureText: _failureText,
                onDeleteAlbum: _confirmDeleteAlbum,
                onExportAlbum: _exportAlbum,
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
    return ListTile(
      dense: true,
      leading:
          Icon(Icons.offline_pin_outlined, color: YxColors.of(context).primary),
      title: const Text('离线缓存'),
      subtitle: Text(stats == null
          ? '正在读取缓存占用…'
          : '${stats.count} 首 · ${_cacheSize(stats.bytes)} / ${_cacheSize(maxBytes)}'),
      trailing: TextButton(
        onPressed: stats == null || stats.count == 0
            ? null
            : () async {
                final cache = await ref.read(offlineCacheProvider.future);
                await cache.clearUnpinned();
                ref.invalidate(cachedTrackIdsProvider);
                ref.invalidate(offlineCacheStatsProvider);
              },
        child: const Text('清除未钉住'),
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

/// 列表的一行：专辑头（[album] 非空）或任务行（[task] 非空）。
class _Row {
  const _Row({this.album, this.task});
  final DownloadAlbum? album;
  final DownloadTask? task;
}

/// 按专辑分组渲染的队列列表。头显示「专辑 · 艺术家 · N 首 · 存储占用」和
/// 整组删除按钮；组里每条仍是原来的任务行。
class _AlbumList extends StatelessWidget {
  const _AlbumList({
    required this.groups,
    required this.latest,
    required this.failureText,
    required this.onDeleteAlbum,
    required this.onExportAlbum,
  });

  final List<DownloadAlbum> groups;
  final Map<String, DownloadProgress> latest;
  final Map<String, String> failureText;
  final ValueChanged<DownloadAlbum> onDeleteAlbum;
  final ValueChanged<DownloadAlbum> onExportAlbum;

  @override
  Widget build(BuildContext context) {
    // 头和自己组的任务交错：头 1、组 1 的任务、头 2、组 2 的任务……
    final rows = <_Row>[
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
                    '${album.tasks.length} 首',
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
          // FR-3.8：没有下好的文件就没东西可导。
          if (album.doneCount > 0)
            IconButton(
              icon: const Icon(Icons.drive_file_move_outlined, size: 20),
              tooltip: Platform.isAndroid ? '导出到系统音乐目录' : '导出到…',
              onPressed: onExport,
            ),
          IconButton(
            icon: const Icon(Icons.delete_sweep_outlined, size: 20),
            // 和单行的 delete_outline（删记录，文件保留）区分开：这把扫帚
            // 连文件一起扫。
            tooltip: '删除整个专辑（连文件）',
            onPressed: onDelete,
          ),
        ],
      ),
    );
  }
}

/// 空队列。「去发现页」这半句在移动端导航重构（M5 收尾）之前只能算提示
/// 文案——桌面 rail 上发现页就在旁边。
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
          Text('没有下载任务', style: theme.textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            '去发现页搜一首歌，点下载就会出现在这里。',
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
      if (etaMs != null && etaMs >= 10000) '剩余 ${formatDuration(etaMs)}',
    ].join(' · ');

    final subtitle = switch (task.state) {
      DownloadState.queued => '排队中',
      DownloadState.running => runningText,
      DownloadState.paused => '已暂停 · ${formatSize(task.bytesDone)}',
      DownloadState.done => '已完成',
      DownloadState.failed => '失败：${failureText ?? task.errorCode ?? '未知原因'}',
      DownloadState.cancelled => '已取消',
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
          trailing: _actions(ref),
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
  Widget? _actions(WidgetRef ref) {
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
          tooltip: '暂停',
          onPressed: () => act(() => repo.pause(task.id)),
        ),
      if (task.state.canResume)
        IconButton(
          icon: const Icon(Icons.play_arrow, size: 22),
          tooltip: task.state == DownloadState.failed ? '重试' : '继续',
          onPressed: () => act(() => repo.resume(task.id)),
        ),
      if (task.state == DownloadState.queued ||
          task.state == DownloadState.running)
        IconButton(
          icon: const Icon(Icons.close, size: 20),
          tooltip: '取消（半截文件会删掉）',
          onPressed: () => act(() => repo.cancel(task.id)),
        ),
      IconButton(
        icon: const Icon(Icons.delete_outline, size: 20),
        // 已完成的也走这里：删的是任务记录，文件不删（download_repository
        // 的 remove 注释——清任务和删歌是两件事）。
        tooltip: '删除记录（文件保留）',
        onPressed: () => act(() => repo.remove(task.id)),
      ),
    ];
    return Row(mainAxisSize: MainAxisSize.min, children: buttons);
  }
}
