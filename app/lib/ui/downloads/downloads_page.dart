// §7.2 的「下载」页：队列、进度、速度、失败原因、任务操作（暂停/继续/
// 取消/移除）。§7.2 还写了「存储占用/按专辑删除」——前者跟着设置页的
// 目录管理走，后者是批量操作，都列后续。
//
// 事件驱动是这一页的骨架（§15.7 陷阱 3）：进度/完成/失败事件经原生端口
// 消息回来，页开着时订阅三个流 → invalidate downloadsProvider 重查列表。
// 页关了也没漏状态：队列真相在 downloads 表里，重开一次 list() 拿全量。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/download.dart';
import '../../features/downloads/providers.dart';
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

  @override
  void initState() {
    super.initState();
    // 事件只在页开着时消费（providers.dart 文件头的取舍）。progress 已被
    // 核心节流到 250ms 一条，直接 invalidate 不会刷出风暴。
    _progressSub =
        ref.read(downloadRepositoryProvider).progress.listen((e) {
      _latest[e.id] = e;
      _refresh();
    });
    _doneSub = ref.read(downloadRepositoryProvider).done.listen((_) => _refresh());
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
                const Icon(Icons.folder_outlined,
                    size: 16, color: YxColors.textSecondary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '下载到：${settings.dir}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: YxColors.textSecondary),
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: AsyncSectionView(
            async: tasks,
            onRetry: () => ref.invalidate(downloadsProvider),
            data: (context) {
              final items = tasks.requireValue;
              if (items.isEmpty) return const _EmptyView();
              return ListView.builder(
                padding: const EdgeInsets.only(bottom: 24),
                itemCount: items.length,
                itemBuilder: (context, i) =>
                    _TaskTile(task: items[i], latest: _latest[items[i].id], failureText: _failureText[items[i].id]),
              );
            },
          ),
        ),
      ],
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
                ?.copyWith(color: YxColors.textSecondary),
          ),
        ],
      ),
    );
  }
}

/// 一条任务。状态文案 + 进度条（总大小未知时上不确定的那种——
/// DownloadTask.progress 的注释：硬凑百分比只会让它卡住不动）+ 操作排。
class _TaskTile extends ConsumerWidget {
  const _TaskTile({required this.task, required this.latest, required this.failureText});

  final DownloadTask task;
  final DownloadProgress? latest;
  final String? failureText;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final running = task.state == DownloadState.running;
    // widget 字段不做 null 提升：取局部变量再判空。
    final progress = latest;

    // 跑着的那行：已下 / 总大小 · 速度。总大小未知（DownloadTask.progress
    // 的注释）时至少把已下字节数给出来，速度只在事件里有（bps）。
    final String runningText = [
      if (task.bytesTotal != null)
        '${formatSize(task.bytesDone)} / ${formatSize(task.bytesTotal!)}'
      else if (progress != null)
        formatSize(progress.bytes),
      if (progress != null && progress.bps > 0) '${formatSize(progress.bps)}/s',
    ].join(' · ');

    final subtitle = switch (task.state) {
      DownloadState.queued => '排队中',
      DownloadState.running => runningText,
      DownloadState.paused => '已暂停 · ${formatSize(task.bytesDone)}',
      DownloadState.done => '已完成',
      DownloadState.failed =>
        '失败：${failureText ?? task.errorCode ?? '未知原因'}',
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
          title: Text(task.title,
              maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            task.artist.isEmpty ? subtitle : '${task.artist} · $subtitle',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: YxColors.textSecondary),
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
