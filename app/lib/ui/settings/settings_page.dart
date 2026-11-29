// §7.2 的「设置」页，M2 范围：音乐目录（增删 root）+ 关于（app.info）。
// 其余条目（曲源、音质档位、转码参数、主题、同步、日志导出）跟着各自的
// 里程碑进来，这里不留「正在开发」的占位行——死设置项比没有更糟。
import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/models/library.dart';
import '../../../features/library/providers.dart';
import '../../../features/settings/providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final roots = ref.watch(libraryRootsProvider);
    final stats = ref.watch(libraryStatsProvider);
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        const _SectionTitle('音乐目录'),
        Card(
          child: Column(
            children: [
              AsyncSectionView(
                async: roots,
                onRetry: () => ref.invalidate(libraryRootsProvider),
                data: (context) => Column(
                  children: [
                    for (final root in roots.requireValue)
                      _RootRow(root: root),
                    if (roots.requireValue.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(16),
                        child: Text('还没有音乐目录。加一个，扫完就能听。',
                            style: TextStyle(color: YxColors.textSecondary)),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(
                          onPressed: () => _addRoot(context, ref),
                          icon: const Icon(Icons.create_new_folder_outlined),
                          label: const Text('添加音乐文件夹'),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        const _SectionTitle('曲库统计'),
        Card(
          child: stats.maybeWhen(
            data: (s) => Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '${s.tracks} 首歌曲 · ${s.albums} 张专辑 · ${s.artists} 位艺术家 · '
                '共 ${formatDuration(s.durationMs)} / ${formatSize(s.sizeBytes)}',
              ),
            ),
            orElse: () => const Padding(
              padding: EdgeInsets.all(16),
              child: Text('…', style: TextStyle(color: YxColors.textSecondary)),
            ),
          ),
        ),
        const SizedBox(height: 24),
        const _SectionTitle('关于'),
        const _AboutCard(),
      ],
    );
  }

  Future<void> _addRoot(BuildContext context, WidgetRef ref) async {
    final repo = ref.read(libraryRepositoryProvider);
    final path = await getDirectoryPath(confirmButtonText: '加入音乐库');
    if (path == null) return;
    try {
      await repo.addRoot(path);
      await repo.startScan();
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('加不进来：$e')));
      }
    }
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 8),
        child: Text(text, style: Theme.of(context).textTheme.titleMedium),
      );
}

class _RootRow extends ConsumerWidget {
  const _RootRow({required this.root});

  final LibraryRoot root;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ListTile(
      leading: const Icon(Icons.folder_outlined),
      title: Text(root.path,
          maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        root.enabled ? '${root.trackCount} 首' : '已停用 · ${root.trackCount} 首',
        style: const TextStyle(color: YxColors.textSecondary),
      ),
      trailing: IconButton(
        icon: const Icon(Icons.delete_outline),
        tooltip: '移除目录',
        onPressed: () => _confirmRemove(context, ref),
      ),
    );
  }

  Future<void> _confirmRemove(BuildContext context, WidgetRef ref) async {
    final deleteTracks = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除音乐目录'),
        content: Text(
          '「${root.path}」\n\n'
          '保留曲目：只是不再扫描这个目录，已入库的歌还在。\n'
          '删除曲目：连同它下面的 ${root.trackCount} 首一起移除。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('保留曲目'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: YxColors.danger,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除曲目'),
          ),
        ],
      ),
    );
    if (deleteTracks == null) return; // 取消。
    try {
      await ref
          .read(libraryRepositoryProvider)
          .removeRoot(root.id, deleteTracks: deleteTracks);
      // removeRoot 会发 library.changed，列表自己刷新。
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('移除失败：$e')));
      }
    }
  }
}

/// app.info 卡片。字段是核心实际返回的那四个（dispatch.cpp 的 handleAppInfo）。
class _AboutCard extends ConsumerWidget {
  const _AboutCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final info = ref.watch(appInfoProvider);
    final theme = Theme.of(context);
    return Card(
      child: info.when(
        loading: () => const Padding(
          padding: EdgeInsets.all(16),
          child: Text('…', style: TextStyle(color: YxColors.textSecondary)),
        ),
        error: (e, _) => Padding(
          padding: const EdgeInsets.all(16),
          child: Text('app.info 失败：$e',
              style: TextStyle(color: theme.colorScheme.error)),
        ),
        data: (data) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (label, value) in [
                ('应用', '音匣 1.0.0'),
                ('核心', data['name']?.toString() ?? '—'),
                ('ABI', data['abiVersion']?.toString() ?? '—'),
                ('数据目录', data['dataDir']?.toString() ?? '—'),
                ('数据库', data['dbPath']?.toString() ?? '—'),
              ])
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 72,
                        child: Text(label, style: theme.textTheme.bodySmall),
                      ),
                      Expanded(
                        child: Text(value, style: theme.textTheme.bodySmall),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
