// design.md §19.15：连接音乐源、选目录加入曲库并管理远程扫描。
// Google Drive 的入口 Windows 和 Android 都有：Windows 选 OAuth JSON 走浏览器
// 授权，Android 由 Google Play 服务弹授权页（§19.6），页面按
// AccountRepository.onDeviceGoogle 分叉；没有 Google Play 服务的机型不显示
// 入口（googleDriveSupportedProvider）。
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/account.dart';
import '../../core/models/library.dart';
import '../../features/library/providers.dart';
import '../../features/sources/account_repository.dart';
import '../../features/sources/gdrive_provider.dart';
import '../../features/sources/google_auth.dart';
import '../../features/sources/providers.dart';
import '../../features/sources/storage_provider.dart';
import '../../features/sync/providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';

class SourcesPage extends ConsumerStatefulWidget {
  const SourcesPage({super.key, required this.onBack});

  final VoidCallback onBack;
  @override
  ConsumerState<SourcesPage> createState() => _SourcesPageState();
}

class _SourcesPageState extends ConsumerState<SourcesPage> {
  String? _scanning;
  String? _scanMessage;
  bool _googleBusy = false;
  String? _googleError;

  void _notice(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  /// Google Drive 的入口只在有授权实现、且这台设备能走通时露出：Windows
  /// 恒可以；Android 要有 Google Play 服务（查完之前先不显示）。
  bool _googleSupported() =>
      ref.watch(googleDriveSupportedProvider).valueOrNull ?? Platform.isWindows;

  Future<void> _connect() async {
    final repo = ref.read(accountRepositoryProvider);
    final saved = await showDialog<bool>(
        context: context, builder: (_) => _ConnectDialog(repo));
    if (saved == true && mounted) ref.invalidate(storageAccountsProvider);
  }

  Future<void> _connectGoogle([StorageAccount? account]) async {
    if (_googleBusy) return;
    final repo = ref.read(accountRepositoryProvider);
    setState(() {
      _googleBusy = true;
      _googleError = null;
    });
    var step = '读取授权文件';
    Future<void> openBrowser(Uri uri) async {
      try {
        await const MethodChannel('yinxia/desktop')
            .invokeMethod<void>('openGoogleAuthorization', {'url': '$uri'});
      } on PlatformException catch (error) {
        final code = int.tryParse(error.message ?? '');
        throw StorageException(StorageErrorCode.authRequired,
            'Windows 无法打开默认浏览器${code == null ? '' : '（错误 $code）'}');
      }
    }

    try {
      if (repo.onDeviceGoogle) {
        // Android：Google Play 服务弹账号选择和授权页，不用选 JSON 文件。
        step = account == null ? 'Google 授权' : '重新授权';
        _notice('请在弹出的 Google 窗口中完成授权');
        await repo.connectGoogleOnDevice(reconnect: account);
      } else if (account != null) {
        step = '重新授权';
        await repo.reconnectGoogle(account, openBrowser);
      } else {
        final file = await openFile(acceptedTypeGroups: [
          const XTypeGroup(label: 'Google 桌面 OAuth JSON', extensions: ['json']),
        ]);
        if (file == null || !mounted) return;
        final GoogleClient client;
        try {
          client = googleDesktopClient(await file.readAsString());
        } on FormatException {
          _notice('请选择 Google Cloud 导出的桌面应用 OAuth JSON');
          return;
        }
        step = 'Google 授权';
        _notice('请在浏览器中完成 Google 授权');
        await repo.connectGoogle(client, openBrowser);
      }
      if (mounted) {
        ref.invalidate(storageAccountsProvider);
        _notice('Google Drive 已连接，可以添加音乐文件夹');
      }
    } on Object catch (error) {
      final message = switch (error) {
        StorageException() => error.message,
        FileSystemException() => '无法读取授权文件，请检查文件是否可访问',
        MissingPluginException() => '$step失败（系统接口不可用）',
        _ => '$step失败（${error.runtimeType}）',
      };
      if (mounted) setState(() => _googleError = message);
      _notice(message);
    } finally {
      if (mounted) setState(() => _googleBusy = false);
    }
  }

  Future<void> _addFolder(StorageAccount account) async {
    final accounts = ref.read(accountRepositoryProvider);
    final library = ref.read(libraryRepositoryProvider);
    try {
      final provider = await accounts.providerFor(account.id);
      if (!mounted) return;
      final folder = await showDialog<({String path, String? locator})>(
          context: context, builder: (_) => _FolderDialog(provider));
      if (folder == null || !mounted) return;
      final id = await accounts.addFolder(account, folder.path,
          locator: folder.locator);
      if (!mounted) return;
      ref.invalidate(libraryRootsProvider);
      final root = (await library.roots()).firstWhere((root) => root.id == id);
      if (mounted) await _scan(root);
    } on Object catch (e) {
      final message = e is StorageException &&
              e.code == StorageErrorCode.notFound &&
              account.kind == 'gdrive'
          ? '此 Google 账号无法打开该文件夹，请确认链接指向文件夹且该账号有访问权限'
          : '添加文件夹失败：$e';
      if (mounted) setState(() => _scanMessage = message);
      _notice(message);
    }
  }

  Future<void> _scan(LibraryRoot root) async {
    final account = root.accountId;
    if (account == null || _scanning != null) return;
    final accounts = ref.read(accountRepositoryProvider);
    final scanner = ref.read(remoteScannerProvider.future);
    setState(() {
      _scanning = root.id;
      _scanMessage = null;
    });
    try {
      final provider = await accounts.providerFor(account);
      final result = await (await scanner).scan(root, provider);
      final name = root.displayName ?? root.path;
      final message = switch (result['state']) {
        'cancelled' => '扫描已取消',
        'done' when result['audioFiles'] == 0 =>
          '「$name」扫描完成，浏览了 ${result['folders']} 个子目录、${result['files']} 个文件，没有找到支持的音频文件',
        'done' =>
          '「$name」扫描完成，找到 ${result['audioFiles']} 个音频文件，新增 ${result['added']} 首，更新 ${result['updated']} 首',
        _ => '扫描未完成，可重新扫描',
      };
      if (mounted) setState(() => _scanMessage = message);
      _notice(message);
    } on Object catch (e) {
      final message = '扫描失败：$e';
      if (mounted) setState(() => _scanMessage = message);
      _notice(message);
    } finally {
      if (mounted) {
        setState(() => _scanning = null);
        ref.invalidate(libraryRootsProvider);
      }
    }
  }

  Future<void> _remove(StorageAccount account) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('移除「${account.displayName}」？'),
        content: const Text('已入库的曲目会保留。重新授权后可以恢复播放。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('移除')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(accountRepositoryProvider).remove(account.id);
    } on Object catch (e) {
      _notice('移除失败：$e');
    } finally {
      if (mounted) {
        ref.invalidate(storageAccountsProvider);
        ref.invalidate(libraryRootsProvider);
      }
    }
  }

  /// 「用作同步位置」开关（design.md §19.14）。位置变了，引擎（它拿到的位置
  /// 列表是建的时候取的）要重建；新勾的位置要尽快发一轮。
  Future<void> _setUseForSync(StorageAccount account, bool value) async {
    try {
      await ref.read(accountRepositoryProvider).setUseForSync(account, value);
    } on Object catch (e) {
      _notice('设置失败：$e');
      return;
    }
    if (!mounted) return;
    ref.invalidate(storageAccountsProvider);
    ref.invalidate(mailboxEngineProvider);
    ref.invalidate(mailboxPeersProvider);
    ref.invalidate(syncSchedulerProvider);
    if (value) ref.read(syncTriggerProvider).bump();
    _notice(value
        ? '「${account.displayName}」已设为同步位置'
        : '「${account.displayName}」不再用作同步位置');
  }

  Future<void> _removeFolder(LibraryRoot root) async {
    final name = _folderName(root);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('移除「$name」？'),
        content: Text('将此文件夹及其中的 ${root.trackCount} 首曲目移出音乐库。云端文件仍会保留。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('移除文件夹')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref
          .read(libraryRepositoryProvider)
          .removeRoot(root.id, deleteTracks: true);
      if (mounted) ref.invalidate(libraryRootsProvider);
    } on Object catch (error) {
      _notice('移除文件夹失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final accounts = ref.watch(storageAccountsProvider);
    final roots = ref.watch(libraryRootsProvider);
    final colors = YxColors.of(context);
    final textTheme = Theme.of(context).textTheme;
    final linked = accounts.valueOrNull ?? const <StorageAccount>[];
    final remote = (roots.valueOrNull ?? const <LibraryRoot>[])
        .where((root) => root.isRemote)
        .toList(growable: false);
    final accountById = {for (final account in linked) account.id: account};
    return ListView(
      key: const PageStorageKey('settings-music-sources'),
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 28),
      children: [
        Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1080),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    IconButton(
                      tooltip: '返回设置',
                      onPressed: widget.onBack,
                      icon: const Icon(Icons.arrow_back),
                    ),
                    const SizedBox(width: 8),
                    Expanded(child: Text('音乐源', style: textTheme.titleLarge)),
                  ],
                ),
                const SizedBox(height: 8),
                Text('连接云盘或 NAS，把远程文件夹里的歌曲加入音乐库。',
                    style: textTheme.bodyMedium
                        ?.copyWith(color: colors.textSecondary)),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    if (_googleSupported())
                      FilledButton.icon(
                        onPressed: _googleBusy ? null : () => _connectGoogle(),
                        icon: const Icon(Icons.cloud_outlined, size: 18),
                        label: Text(
                            _googleBusy ? '等待 Google 授权…' : '连接 Google Drive'),
                      ),
                    OutlinedButton.icon(
                      onPressed: _connect,
                      icon: const Icon(Icons.dns_outlined, size: 18),
                      label: const Text('连接 WebDAV'),
                    ),
                  ],
                ),
                if (_googleError case final message?)
                  _SourceNotice(message: message, error: true),
                const SizedBox(height: 24),
                _SourceSection(
                  title: '存储账号',
                  child: AsyncSectionView(
                    async: accounts,
                    onRetry: () => ref.invalidate(storageAccountsProvider),
                    data: (_) => linked.isEmpty
                        ? const _SourceEmpty(
                            icon: Icons.cloud_outlined,
                            message: '还没有连接存储账号。',
                          )
                        : Column(children: [
                            for (var i = 0; i < linked.length; i++) ...[
                              if (i > 0) const Divider(height: 1),
                              _accountRow(linked[i]),
                            ],
                          ]),
                  ),
                ),
                const SizedBox(height: 20),
                _SourceSection(
                  title: '远程文件夹',
                  child: AsyncSectionView(
                    async: roots,
                    onRetry: () => ref.invalidate(libraryRootsProvider),
                    data: (_) => remote.isEmpty
                        ? const _SourceEmpty(
                            icon: Icons.folder_outlined,
                            message: '连接账号后，点「添加文件夹」选择要扫描的目录。',
                          )
                        : Column(children: [
                            for (var i = 0; i < remote.length; i++) ...[
                              if (i > 0) const Divider(height: 1),
                              _folderRow(
                                  remote[i], accountById[remote[i].accountId]),
                            ],
                          ]),
                  ),
                ),
                if (_scanMessage case final message?)
                  _SourceNotice(message: message),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _accountRow(StorageAccount account) {
    final google = account.kind == 'gdrive';
    final endpoint =
        google ? account.identity : account.config['baseUrl'] as String? ?? '';
    final enabled = _scanning == null && !_googleBusy;
    return LayoutBuilder(builder: (context, constraints) {
      final add = enabled ? () => _addFolder(account) : null;
      return ListTile(
        leading: _SourceIcon(
            icon: google ? Icons.cloud_outlined : Icons.dns_outlined),
        title: Text(account.displayName,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
            [_sourceLabel(account.kind), if (endpoint.isNotEmpty) endpoint]
                .join(' · '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (constraints.maxWidth >= 530)
              OutlinedButton.icon(
                onPressed: add,
                icon: const Icon(Icons.create_new_folder_outlined, size: 17),
                label: const Text('添加文件夹'),
              )
            else
              IconButton(
                tooltip: '添加文件夹',
                onPressed: add,
                icon: const Icon(Icons.create_new_folder_outlined),
              ),
            PopupMenuButton<String>(
              tooltip: '账号操作',
              enabled: enabled,
              onSelected: (value) {
                if (value == 'reauth') {
                  _connectGoogle(account);
                } else if (value == 'remove') {
                  _remove(account);
                } else if (value == 'sync') {
                  _setUseForSync(account, !account.useForSync);
                }
              },
              itemBuilder: (_) => [
                if (_googleSupported() && google)
                  const PopupMenuItem(value: 'reauth', child: Text('重新授权')),
                // 「用作同步位置」（design.md §19.14）：只读的网盘（Google Drive
                // 只申请了 drive.readonly）先不能选。
                PopupMenuItem(
                  value: 'sync',
                  enabled: !google,
                  child: Text(google
                      ? '用作同步位置（这个网盘还不能写入）'
                      : account.useForSync
                          ? '不再用作同步位置'
                          : '用作同步位置'),
                ),
                const PopupMenuItem(value: 'remove', child: Text('移除账号')),
              ],
            ),
          ],
        ),
      );
    });
  }

  Widget _folderRow(LibraryRoot root, StorageAccount? account) {
    final scanning = _scanning == root.id;
    final status = switch (root.state) {
      'needs_auth' => '待授权',
      'removed_elsewhere' => '来源已移除',
      _ when !root.enabled => '已停用',
      _ when scanning => '正在扫描',
      _ when root.lastScanAt == 0 => '尚未扫描',
      _ => null,
    };
    return ListTile(
      leading: const _SourceIcon(icon: Icons.folder_outlined),
      title:
          Text(_folderName(root), maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
          [
            _sourceLabel(root.kind),
            if (account != null) account.displayName,
            '${root.trackCount} 首',
            if (status != null) status,
          ].join(' · '),
          maxLines: 2,
          overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: scanning ? '取消扫描' : '重新扫描',
            icon: Icon(scanning ? Icons.stop_circle_outlined : Icons.refresh),
            onPressed: scanning
                ? () => ref.read(libraryRepositoryProvider).cancelScan()
                : _scanning == null && root.state == 'ready' && root.enabled
                    ? () => _scan(root)
                    : null,
          ),
          PopupMenuButton<String>(
            tooltip: '文件夹操作',
            enabled: _scanning == null,
            onSelected: (_) => _removeFolder(root),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'remove', child: Text('移除文件夹')),
            ],
          ),
        ],
      ),
    );
  }
}

String _sourceLabel(String kind) => switch (kind) {
      'gdrive' => 'Google Drive',
      'webdav' => 'WebDAV',
      'baidu' => '百度网盘',
      _ => '远程音乐源',
    };

String _folderName(LibraryRoot root) {
  final name = root.displayName;
  if (name != null && name.isNotEmpty) return name;
  final locator = root.locator;
  return root.kind == 'webdav' && locator != null && locator.isNotEmpty
      ? locator.split('/').last
      : _sourceLabel(root.kind);
}

class _SourceSection extends StatelessWidget {
  const _SourceSection({required this.title, required this.child});
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(title, style: Theme.of(context).textTheme.titleMedium),
          ),
          Card(margin: EdgeInsets.zero, child: child),
        ],
      );
}

class _SourceIcon extends StatelessWidget {
  const _SourceIcon({required this.icon});
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.fill,
        borderRadius: BorderRadius.circular(8),
      ),
      child: SizedBox.square(
        dimension: 38,
        child: Icon(icon, color: colors.textSecondary, size: 20),
      ),
    );
  }
}

class _SourceEmpty extends StatelessWidget {
  const _SourceEmpty({required this.icon, required this.message});
  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) => ListTile(
        leading: _SourceIcon(icon: icon),
        title: Text(message),
      );
}

class _SourceNotice extends StatelessWidget {
  const _SourceNotice({required this.message, this.error = false});
  final String message;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(error ? Icons.error_outline : Icons.info_outline,
              size: 18, color: error ? colors.danger : colors.textSecondary),
          const SizedBox(width: 8),
          Expanded(child: SelectableText(message)),
        ],
      ),
    );
  }
}

class _ConnectDialog extends StatefulWidget {
  const _ConnectDialog(this.repo);
  final AccountRepository repo;
  @override
  State<_ConnectDialog> createState() => _ConnectDialogState();
}

class _ConnectDialogState extends State<_ConnectDialog> {
  final _address = TextEditingController();
  final _name = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _cleartext = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    for (final controller in [_address, _name, _username, _password]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.repo.connect(
          address: _address.text,
          name: _name.text,
          credential: (username: _username.text, password: _password.text),
          allowCleartext: _cleartext);
      if (mounted) Navigator.pop(context, true);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '连接失败：$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_busy,
        child: AlertDialog(
          title: const Text('连接 WebDAV'),
          content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                  child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                      controller: _address,
                      enabled: !_busy,
                      keyboardType: TextInputType.url,
                      decoration: const InputDecoration(labelText: '服务器地址')),
                  TextField(
                      controller: _name,
                      enabled: !_busy,
                      decoration: const InputDecoration(labelText: '名称（可选）')),
                  TextField(
                      controller: _username,
                      enabled: !_busy,
                      decoration: const InputDecoration(labelText: '用户名')),
                  TextField(
                      controller: _password,
                      enabled: !_busy,
                      obscureText: true,
                      decoration: const InputDecoration(labelText: '密码')),
                  CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: _cleartext,
                      onChanged: _busy
                          ? null
                          : (value) =>
                              setState(() => _cleartext = value ?? false),
                      title: const Text('允许明文 HTTP（仅在可信网络使用）')),
                  if (_error != null) Text(_error!),
                ],
              ))),
          actions: [
            TextButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                child: const Text('取消')),
            FilledButton(
                onPressed: _busy ? null : _save,
                child: Text(_busy ? '正在连接…' : '连接')),
          ],
        ),
      );
}

class _FolderDialog extends StatefulWidget {
  const _FolderDialog(this.provider);
  final StorageProvider provider;
  @override
  State<_FolderDialog> createState() => _FolderDialogState();
}

class _FolderDialogState extends State<_FolderDialog> {
  final _trail = <RemoteEntry>[];
  String get _path => _trail.lastOrNull?.path ?? '';
  String? get _locator => _trail.lastOrNull?.locator;
  late var _entries = widget.provider.list(_path, dirLocator: _locator);

  void _browse(void Function() move) => setState(() {
        move();
        _entries = widget.provider.list(_path, dirLocator: _locator);
      });

  Future<void> _pasteDriveLink() async {
    final id = await showDialog<String>(
        context: context, builder: (_) => const _DriveFolderLinkDialog());
    if (id != null && mounted) {
      Navigator.pop(context, (path: '', locator: id));
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('选择远程文件夹'),
        content: SizedBox(
            width: 420,
            height: 320,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                    '${widget.provider.kind == 'gdrive' ? 'My Drive' : ''}/'
                    '${_trail.map((dir) => dir.name).join('/')}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis),
                if (_trail.isNotEmpty)
                  TextButton.icon(
                      onPressed: () => _browse(_trail.removeLast),
                      icon: const Icon(Icons.arrow_upward),
                      label: const Text('上一级')),
                Expanded(
                    child: FutureBuilder(
                  future: _entries,
                  builder: (context, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (snapshot.hasError) {
                      return TextButton(
                          onPressed: () => _browse(() {}),
                          child: const Text('打不开文件夹，重试'));
                    }
                    final dirs =
                        snapshot.requireData.where((e) => e.isDir).toList();
                    return ListView.builder(
                        itemCount: dirs.length,
                        itemBuilder: (context, i) {
                          final dir = dirs[i];
                          return ListTile(
                              leading: const Icon(Icons.folder_outlined),
                              title: Text(dir.name),
                              onTap: () => _browse(() => _trail.add(dir)));
                        });
                  },
                )),
              ],
            )),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          if (widget.provider.kind == 'gdrive')
            TextButton(
                onPressed: _pasteDriveLink,
                child: const Text('粘贴 Drive 文件夹链接')),
          FilledButton(
              onPressed: () =>
                  Navigator.pop(context, (path: _path, locator: _locator)),
              child: Text(_trail.isEmpty && widget.provider.kind == 'gdrive'
                  ? '添加整个 My Drive'
                  : '添加当前文件夹')),
        ],
      );
}

class _DriveFolderLinkDialog extends StatefulWidget {
  const _DriveFolderLinkDialog();

  @override
  State<_DriveFolderLinkDialog> createState() => _DriveFolderLinkDialogState();
}

class _DriveFolderLinkDialogState extends State<_DriveFolderLinkDialog> {
  String _link = '';
  String? _error;

  void _submit() {
    try {
      Navigator.pop(context, googleDriveFolderId(_link));
    } on FormatException catch (e) {
      setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('从链接添加 Google Drive 文件夹'),
        content: SizedBox(
          width: 420,
          child: TextField(
            autofocus: true,
            keyboardType: TextInputType.url,
            onChanged: (value) => setState(() {
              _link = value;
              _error = null;
            }),
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: '文件夹链接',
              hintText: 'https://drive.google.com/drive/folders/…',
              errorText: _error,
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
              onPressed: _link.trim().isEmpty ? null : _submit,
              child: const Text('添加并扫描')),
        ],
      );
}
