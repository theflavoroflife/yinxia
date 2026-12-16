// §7.2 的「文件夹」页（桌面端）：先选 root，再展开目录树。
// trackCount 显示的是「含子目录共 N 首」（FolderNode.totalTrackCount），
// 只挂本层的那个数字用户会当成 bug。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../core/models/library.dart';
import '../../../features/library/providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import '../transcode/transcode_dialog.dart';

class FoldersPage extends ConsumerStatefulWidget {
  const FoldersPage({super.key});

  @override
  ConsumerState<FoldersPage> createState() => _FoldersPageState();
}

class _FoldersPageState extends ConsumerState<FoldersPage> {
  /// 正在浏览的 rootId。null = 还没选（只有一个 root 时自动选它）。
  String? _rootId;

  @override
  Widget build(BuildContext context) {
    final roots = ref.watch(libraryRootsProvider);
    return AsyncSectionView(
      async: roots,
      onRetry: () => ref.invalidate(libraryRootsProvider),
      data: (context) {
        final list = roots.requireValue;
        if (list.isEmpty) {
          return Center(
            child: Text(context.tr('还没有音乐目录'),
                style: TextStyle(color: YxColors.of(context).textSecondary)),
          );
        }
        // 只有一个 root 就不用让用户选了。
        final rootId = (_rootId != null && list.any((r) => r.id == _rootId))
            ? _rootId!
            : list.first.id;
        final tree = ref.watch(foldersProvider(rootId));
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: _RootSelector(
                  roots: list,
                  selected: rootId,
                  onSelect: (id) => setState(() => _rootId = id)),
            ),
            Expanded(
              child: AsyncSectionView(
                async: tree,
                onRetry: () => ref.invalidate(foldersProvider(rootId)),
                data: (context) => _FolderTreeView(
                    root: tree.requireValue,
                    rootPath: _localRootPath(list, rootId)),
              ),
            ),
          ],
        );
      },
    );
  }

  String? _localRootPath(List<LibraryRoot> list, String rootId) {
    final root = list.firstWhere((r) => r.id == rootId);
    return root.isRemote ? null : root.path;
  }
}

class _RootSelector extends StatelessWidget {
  const _RootSelector(
      {required this.roots, required this.selected, required this.onSelect});

  final List<LibraryRoot> roots;
  final String selected;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    if (roots.length == 1) {
      // 单 root 直接展示路径，不摆一个只有一个选项的下拉框。
      return Text(roots.single.displayName ?? roots.single.path,
          style: Theme.of(context).textTheme.bodySmall);
    }
    return DropdownButton<String>(
      value: selected,
      items: [
        for (final r in roots)
          DropdownMenuItem(value: r.id, child: Text(r.displayName ?? r.path)),
      ],
      onChanged: (id) {
        if (id != null) onSelect(id);
      },
    );
  }
}

class _FolderTreeView extends StatelessWidget {
  const _FolderTreeView({required this.root, required this.rootPath});

  /// 根节点：name/path 都是空串，children 是第一层目录。
  final FolderNode root;
  final String? rootPath;

  @override
  Widget build(BuildContext context) {
    if (root.children.isEmpty) {
      return Center(
        child: Text(context.tr('这个目录下没有子目录'),
            style: TextStyle(color: YxColors.of(context).textSecondary)),
      );
    }
    return ListView.builder(
      // 顶层不用缩进，子层由 _FolderNode 自己逐级加。
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: root.children.length,
      itemBuilder: (context, i) =>
          _FolderNode(node: root.children[i], depth: 0, rootPath: rootPath),
    );
  }
}

class _FolderNode extends StatefulWidget {
  const _FolderNode(
      {required this.node, required this.depth, required this.rootPath});

  final FolderNode node;

  /// 所属 root 的绝对路径。树节点的 path 是按 '/' 拼的相对路径
  /// （repo_library 的 descend），转码要绝对路径，由这一层拼回去。
  final String? rootPath;

  final int depth;

  @override
  State<_FolderNode> createState() => _FolderNodeState();
}

class _FolderNodeState extends State<_FolderNode> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasChildren = widget.node.children.isNotEmpty;
    return Column(
      children: [
        InkWell(
          onTap: () {}, // 「看这个文件夹里的曲目」：同样等聚合过滤口子。
          child: Padding(
            padding: EdgeInsets.only(
              left: 16.0 + widget.depth * 20,
              right: 16,
              top: 6,
              bottom: 6,
            ),
            child: Row(
              children: [
                if (hasChildren)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                        _expanded ? Icons.expand_more : Icons.chevron_right,
                        size: 20),
                    onPressed: () => setState(() => _expanded = !_expanded),
                    tooltip: _expanded ? context.tr('收起') : context.tr('展开'),
                  )
                else
                  const SizedBox(width: 40),
                Icon(Icons.folder_outlined,
                    size: 20, color: theme.colorScheme.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.node.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text(
                  context
                      .tr('{count} 首', {'count': widget.node.totalTrackCount}),
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: YxColors.of(context).textSecondary),
                ),
                // §6.6 的目录入口：整目录递归转码（含子目录）。
                if (transcodeAvailable && widget.rootPath != null)
                  IconButton(
                    icon: const Icon(Icons.output, size: 18),
                    tooltip: context.tr('转换这个文件夹…'),
                    onPressed: () => showTranscodeDialog(
                      context,
                      inputs: ['${widget.rootPath}/${widget.node.path}'],
                      title: widget.node.name,
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (_expanded)
          for (final child in widget.node.children)
            _FolderNode(
                node: child,
                depth: widget.depth + 1,
                rootPath: widget.rootPath),
      ],
    );
  }
}
