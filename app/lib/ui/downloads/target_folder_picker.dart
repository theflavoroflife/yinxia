// 统一存储目标选择器（docs/mobile-downloader-design.md §4.3）：
//  - Google Drive：快捷选择已有音乐源、浏览「我的云端硬盘」与「电脑 / 共享目录」、
//    按名称搜索已有目录、任意层级「新建文件夹」、以及自动加入音乐源开关；
//  - 本地目录：选择已有目录或在当前目录下新建子文件夹。
library;

import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import '../../core/models/account.dart';
import '../../core/models/library.dart';
import '../../features/downloads/download_destination.dart';
import '../../features/library/providers.dart';
import '../../features/sources/gdrive_provider.dart';
import '../../features/sources/providers.dart';
import '../../features/sources/storage_provider.dart';
import '../../platform/yx_platform.dart';
import '../theme/theme.dart';

/// 打开存储目标选择面板，返回用户选中的新目标（取消返回 null）。
Future<DownloadDestination?> showTargetFolderPicker(
  BuildContext context, {
  required DownloadDestination current,
  required String fallbackLocalDir,
}) {
  final wide = MediaQuery.of(context).size.width >= 640;
  if (wide) {
    return showDialog<DownloadDestination>(
      context: context,
      builder: (_) => Dialog(
        insetPadding: const EdgeInsets.all(24),
        child: SizedBox(
          width: 560,
          height: 600,
          child: _TargetFolderPickerBody(
            current: current,
            fallbackLocalDir: fallbackLocalDir,
            asDialog: true,
          ),
        ),
      ),
    );
  }
  return showModalBottomSheet<DownloadDestination>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => SizedBox(
      height: MediaQuery.of(context).size.height * 0.85,
      child: SafeArea(
        top: false,
        child: _TargetFolderPickerBody(
          current: current,
          fallbackLocalDir: fallbackLocalDir,
          asDialog: false,
        ),
      ),
    ),
  );
}

class _TargetFolderPickerBody extends ConsumerStatefulWidget {
  const _TargetFolderPickerBody({
    required this.current,
    required this.fallbackLocalDir,
    required this.asDialog,
  });

  final DownloadDestination current;
  final String fallbackLocalDir;
  final bool asDialog;

  @override
  ConsumerState<_TargetFolderPickerBody> createState() =>
      _TargetFolderPickerBodyState();
}

class _TargetFolderPickerBodyState
    extends ConsumerState<_TargetFolderPickerBody>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  late String _localDir;
  late bool _autoAddSource;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(
      length: 2,
      vsync: this,
      initialIndex: widget.current.isGoogleDrive ? 0 : 1,
    );
    _localDir = (widget.current.localDir?.trim().isNotEmpty ?? false)
        ? widget.current.localDir!.trim()
        : widget.fallbackLocalDir;
    _autoAddSource = ref.read(appConfigProvider).qqAutoAddDriveSource;
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _setAutoAdd(bool value) async {
    setState(() => _autoAddSource = value);
    final cfg = ref.read(appConfigProvider);
    cfg.qqAutoAddDriveSource = value;
    await cfg.save();
  }

  Future<void> _pickLocalFolder() async {
    final picked = await getDirectoryPath(
      initialDirectory: _localDir.isEmpty ? null : _localDir,
    );
    if (picked != null && picked.trim().isNotEmpty && mounted) {
      setState(() => _localDir = picked.trim());
    }
  }

  Future<void> _createLocalSubfolder() async {
    final name = await _promptFolderName(
      context,
      title: context.tr('新建子文件夹'),
      hint: context.tr('例如：2026新歌'),
    );
    if (name == null || !mounted) return;
    final base = _localDir.isEmpty ? widget.fallbackLocalDir : _localDir;
    if (base.isEmpty) return;
    final sub = Directory('$base${YxPlatform.pathSeparator}$name');
    try {
      await sub.create(recursive: true);
      if (mounted) {
        setState(() => _localDir = sub.path);
      }
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(context.tr('创建文件夹失败：{error}', {'error': '$e'}))),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 10, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  context.tr('选择存储位置'),
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              IconButton(
                tooltip: context.tr('关闭'),
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close, size: 20),
              ),
            ],
          ),
        ),
        TabBar(
          controller: _tabs,
          tabs: [
            Tab(
              icon: const Icon(Icons.cloud_outlined, size: 18),
              text: context.tr('Google Drive'),
            ),
            Tab(
              icon: const Icon(Icons.folder_outlined, size: 18),
              text: context.tr('本地目录'),
            ),
          ],
        ),
        const Divider(height: 1),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              _GoogleDriveFolderTab(
                initialAccountId: widget.current.accountId,
                autoAddSource: _autoAddSource,
                onAutoAddChanged: _setAutoAdd,
                onSelected: (dest) => Navigator.pop(context, dest),
              ),
              Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: colors.fill,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            context.tr('当前本地目录'),
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: colors.textSecondary),
                          ),
                          const SizedBox(height: 6),
                          SelectableText(
                            _localDir.isEmpty
                                ? context.tr('尚未选择目录')
                                : _localDir,
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: _pickLocalFolder,
                          icon: const Icon(Icons.folder_open, size: 18),
                          label: Text(context.tr('选择已有目录…')),
                        ),
                        OutlinedButton.icon(
                          onPressed:
                              _localDir.isEmpty ? null : _createLocalSubfolder,
                          icon: const Icon(Icons.create_new_folder_outlined,
                              size: 18),
                          label: Text(context.tr('新建子文件夹')),
                        ),
                      ],
                    ),
                    const Spacer(),
                    FilledButton(
                      onPressed: () => Navigator.pop(
                        context,
                        DownloadDestination.local(_localDir),
                      ),
                      child: Text(context.tr('使用此本地目录')),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

typedef _DriveNode = ({String id, String name});

class _GoogleDriveFolderTab extends ConsumerStatefulWidget {
  const _GoogleDriveFolderTab({
    required this.initialAccountId,
    required this.autoAddSource,
    required this.onAutoAddChanged,
    required this.onSelected,
  });

  final String? initialAccountId;
  final bool autoAddSource;
  final ValueChanged<bool> onAutoAddChanged;
  final ValueChanged<DownloadDestination> onSelected;

  @override
  ConsumerState<_GoogleDriveFolderTab> createState() =>
      _GoogleDriveFolderTabState();
}

class _GoogleDriveFolderTabState extends ConsumerState<_GoogleDriveFolderTab> {
  String? _accountId;
  GoogleDriveProvider? _provider;
  final _breadcrumbs = <_DriveNode>[];
  List<RemoteEntry> _entries = const [];
  List<RemoteEntry> _otherRoots = const [];
  List<RemoteEntry>? _searchHits;
  final _searchCtrl = TextEditingController();
  bool _loading = false;
  bool _creating = false;
  String? _error;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _initAccount(List<StorageAccount> accounts) async {
    if (accounts.isEmpty) return;
    final chosen = accounts.where((a) => a.id == _accountId).firstOrNull ??
        accounts.where((a) => a.id == widget.initialAccountId).firstOrNull ??
        accounts.first;
    if (_accountId == chosen.id && _provider != null) return;
    _accountId = chosen.id;
    _breadcrumbs.clear();
    _searchCtrl.clear();
    _searchHits = null;
    await _loadFolder(root: true);
  }

  Future<GoogleDriveProvider> _ensureProvider() async {
    final p = await ref.read(accountRepositoryProvider).providerFor(_accountId!)
        as GoogleDriveProvider;
    await p.ensureAuthorized();
    _provider = p;
    return p;
  }

  Future<void> _loadFolder({bool root = false}) async {
    if (_accountId == null) return;
    setState(() {
      _loading = true;
      _error = null;
      _searchHits = null;
    });
    try {
      final p = await _ensureProvider();
      if (root) _breadcrumbs.clear();
      final currentId = _breadcrumbs.isEmpty ? '' : _breadcrumbs.last.id;
      final items = await p.list(currentId,
          dirLocator: currentId.isEmpty ? null : currentId);
      final dirs = items.where((e) => e.isDir).toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      var others = const <RemoteEntry>[];
      if (_breadcrumbs.isEmpty) {
        try {
          others = await p.listOtherRootFolders();
        } on Object {
          others = const [];
        }
      }
      if (!mounted) return;
      setState(() {
        _entries = dirs;
        _otherRoots = others;
        _loading = false;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _search() async {
    final q = _searchCtrl.text.trim();
    if (q.isEmpty) {
      await _loadFolder();
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final p = await _ensureProvider();
      final hits = await p.searchFolders(q);
      if (!mounted) return;
      setState(() {
        _searchHits = hits;
        _loading = false;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _createFolderHere() async {
    if (_accountId == null) return;
    final name = await _promptFolderName(
      context,
      title: context.tr('在 Google Drive 新建文件夹'),
      hint: context.tr('例如：2026新歌'),
    );
    if (name == null || !mounted) return;
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      final p = await _ensureProvider();
      final parentId = _breadcrumbs.isEmpty ? 'root' : _breadcrumbs.last.id;
      final res = await p.createUserFolder(parentId, name);
      if (!mounted) return;
      final id = res.entry.locator!;
      _breadcrumbs.add((id: id, name: res.entry.name));
      setState(() => _creating = false);
      if (res.existed) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('同名文件夹已存在，已直接进入'))),
        );
      }
      await _loadFolder();
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _creating = false;
        _error = e.toString();
      });
    }
  }

  void _selectFolder({
    required String id,
    required String name,
    String? displayPath,
  }) {
    final p = _provider;
    if (p != null && !p.canWriteDrive) {
      setState(() => _error = p.driveWriteBlocked!.message);
      return;
    }
    widget.onSelected(DownloadDestination.googleDrive(
      accountId: _accountId!,
      driveFolderId: id,
      driveFolderName: name,
      displayPath: displayPath ?? name,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final accountsAsync = ref.watch(storageAccountsProvider);
    final rootsAsync = ref.watch(libraryRootsProvider);
    final colors = YxColors.of(context);

    return accountsAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('$e')),
      data: (allAccounts) {
        final gdriveAccounts =
            allAccounts.where((a) => a.kind == 'gdrive').toList();
        if (gdriveAccounts.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                context.tr('还没有连接 Google Drive 账号，请先到「设置 → 音乐源」里连接。'),
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.textSecondary),
              ),
            ),
          );
        }
        if (_accountId == null ||
            gdriveAccounts.every((a) => a.id != _accountId)) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _initAccount(gdriveAccounts);
          });
        }

        final quickRoots = (rootsAsync.valueOrNull ?? const <LibraryRoot>[])
            .where((r) =>
                r.kind == 'gdrive' &&
                r.accountId == _accountId &&
                (r.locator?.isNotEmpty ?? false))
            .toList();

        final currentId = _breadcrumbs.isEmpty ? 'root' : _breadcrumbs.last.id;
        final currentName = _breadcrumbs.isEmpty
            ? context.tr('我的云端硬盘')
            : _breadcrumbs.last.name;
        final currentPath = _breadcrumbs.isEmpty
            ? context.tr('我的云端硬盘')
            : _breadcrumbs.map((e) => e.name).join(' / ');

        final showList = _searchHits ?? _entries;
        final writeBlocked = _provider != null && !_provider!.canWriteDrive;

        return Column(
          children: [
            if (gdriveAccounts.length > 1)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
                child: DropdownButtonFormField<String>(
                  initialValue: _accountId,
                  decoration: InputDecoration(
                    labelText: context.tr('Google Drive 账号'),
                    isDense: true,
                    border: const OutlineInputBorder(),
                  ),
                  items: [
                    for (final a in gdriveAccounts)
                      DropdownMenuItem(value: a.id, child: Text(a.displayName)),
                  ],
                  onChanged: (id) {
                    if (id == null) return;
                    setState(() {
                      _accountId = id;
                      _provider = null;
                    });
                    _initAccount(gdriveAccounts);
                  },
                ),
              ),
            if (writeBlocked)
              Container(
                margin: const EdgeInsets.fromLTRB(14, 10, 14, 0),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.primary.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  context.tr('当前账号仍是旧版只读授权，请先到「设置 → 音乐源」点「重新授权」以启用上传和新建文件夹权限。'),
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.primary),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _searchCtrl,
                      textInputAction: TextInputAction.search,
                      onSubmitted: (_) => _search(),
                      decoration: InputDecoration(
                        hintText: context.tr('搜索文件夹（含「电脑」/ 共享目录）'),
                        isDense: true,
                        prefixIcon: const Icon(Icons.search, size: 18),
                        border: const OutlineInputBorder(),
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.outlined(
                    tooltip: context.tr('新建文件夹'),
                    onPressed: (_loading || _creating || writeBlocked)
                        ? null
                        : _createFolderHere,
                    icon:
                        const Icon(Icons.create_new_folder_outlined, size: 19),
                  ),
                ],
              ),
            ),
            // 快捷音乐源与面包屑
            if (_breadcrumbs.isNotEmpty)
              SizedBox(
                height: 32,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  children: [
                    ActionChip(
                      label: Text(context.tr('根目录')),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _loadFolder(root: true),
                    ),
                    for (var i = 0; i < _breadcrumbs.length; i++) ...[
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 2),
                        child: Icon(Icons.chevron_right, size: 16),
                      ),
                      ActionChip(
                        label: Text(_breadcrumbs[i].name),
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          setState(() {
                            _breadcrumbs.removeRange(
                                i + 1, _breadcrumbs.length);
                          });
                          _loadFolder();
                        },
                      ),
                    ],
                  ],
                ),
              ),
            if (_error != null)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                child: Text(
                  _error!,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.primary),
                ),
              ),
            Expanded(
              child: (_loading || _creating)
                  ? const Center(child: CircularProgressIndicator())
                  : ListView(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      children: [
                        if (_searchHits == null &&
                            _breadcrumbs.isEmpty &&
                            quickRoots.isNotEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                            child: Text(
                              context.tr('已添加的音乐源'),
                              style: Theme.of(context)
                                  .textTheme
                                  .labelSmall
                                  ?.copyWith(color: colors.textSecondary),
                            ),
                          ),
                          for (final r in quickRoots)
                            ListTile(
                              dense: true,
                              leading: Icon(Icons.library_music_outlined,
                                  color: colors.primary),
                              title: Text(r.displayName ?? r.path),
                              trailing: TextButton(
                                onPressed: writeBlocked
                                    ? null
                                    : () => _selectFolder(
                                          id: r.locator!,
                                          name: r.displayName ?? r.path,
                                        ),
                                child: Text(context.tr('选择')),
                              ),
                              onTap: () {
                                _breadcrumbs
                                  ..clear()
                                  ..add((
                                    id: r.locator!,
                                    name: r.displayName ?? r.path
                                  ));
                                _loadFolder();
                              },
                            ),
                          const Divider(height: 8),
                        ],
                        if (_searchHits == null &&
                            _breadcrumbs.isEmpty &&
                            _otherRoots.isNotEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
                            child: Text(
                              context.tr('电脑同步 / 共享文件夹'),
                              style: Theme.of(context)
                                  .textTheme
                                  .labelSmall
                                  ?.copyWith(color: colors.textSecondary),
                            ),
                          ),
                          for (final dir in _otherRoots)
                            ListTile(
                              dense: true,
                              leading: const Icon(Icons.devices_outlined),
                              title: Text(dir.name),
                              trailing:
                                  const Icon(Icons.chevron_right, size: 18),
                              onTap: () {
                                final id = dir.locator;
                                if (id == null) return;
                                _breadcrumbs.add((id: id, name: dir.name));
                                _loadFolder();
                              },
                            ),
                          const Divider(height: 8),
                        ],
                        if (showList.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(24),
                            child: Center(
                              child: Text(
                                _searchHits != null
                                    ? context.tr('未找到匹配的文件夹')
                                    : context.tr('此目录下没有子文件夹，可直接选定或点右上角新建。'),
                                style: TextStyle(color: colors.textSecondary),
                              ),
                            ),
                          ),
                        for (final dir in showList)
                          ListTile(
                            dense: true,
                            leading: const Icon(Icons.folder_outlined),
                            title: Text(dir.name),
                            trailing: _searchHits != null
                                ? TextButton(
                                    onPressed:
                                        writeBlocked || dir.locator == null
                                            ? null
                                            : () => _selectFolder(
                                                  id: dir.locator!,
                                                  name: dir.name,
                                                ),
                                    child: Text(context.tr('选择')),
                                  )
                                : const Icon(Icons.chevron_right, size: 18),
                            onTap: () {
                              final id = dir.locator;
                              if (id == null) return;
                              _breadcrumbs.add((id: id, name: dir.name));
                              _loadFolder();
                            },
                          ),
                      ],
                    ),
            ),
            const Divider(height: 1),
            CheckboxListTile(
              dense: true,
              value: widget.autoAddSource,
              onChanged: (v) => widget.onAutoAddChanged(v ?? true),
              title: Text(context.tr('若目录不在音乐源中，自动加入曲库并扫描')),
              controlAffinity: ListTileControlAffinity.leading,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: writeBlocked
                      ? null
                      : () => _selectFolder(
                            id: currentId,
                            name: currentName,
                            displayPath: currentPath,
                          ),
                  child:
                      Text(context.tr('选定此目录：{name}', {'name': currentName})),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

Future<String?> _promptFolderName(
  BuildContext context, {
  required String title,
  required String hint,
}) {
  final ctrl = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: ctrl,
        autofocus: true,
        decoration: InputDecoration(
          hintText: hint,
          border: const OutlineInputBorder(),
          isDense: true,
        ),
        onSubmitted: (_) {
          final v = ctrl.text.trim();
          if (v.isNotEmpty) Navigator.pop(ctx, v);
        },
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(ctx.tr('取消')),
        ),
        FilledButton(
          onPressed: () {
            final v = ctrl.text.trim();
            if (v.isNotEmpty) Navigator.pop(ctx, v);
          },
          child: Text(ctx.tr('创建')),
        ),
      ],
    ),
  ).whenComplete(ctrl.dispose);
}
