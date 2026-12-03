// design.md §19.15：连接音乐源、选目录加入曲库并管理远程扫描。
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
import '../common/views.dart';

class SourcesPage extends ConsumerStatefulWidget {
  const SourcesPage({super.key});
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
      if (account != null) {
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
        MissingPluginException() => '$step失败（Windows 接口不可用）',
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

  @override
  Widget build(BuildContext context) {
    final accounts = ref.watch(storageAccountsProvider);
    final roots = ref.watch(libraryRootsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('音乐源')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            onPressed: _connect,
            icon: const Icon(Icons.add),
            label: const Text('连接 WebDAV'),
          ),
        ),
        if (Platform.isWindows)
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              onPressed: _googleBusy ? null : () => _connectGoogle(),
              icon: const Icon(Icons.cloud_outlined),
              label: Text(_googleBusy ? '等待 Google 授权…' : '连接 Google Drive'),
            ),
          ),
        if (_googleError case final message?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SelectableText(message),
          ),
        AsyncSectionView(
          async: accounts,
          onRetry: () => ref.invalidate(storageAccountsProvider),
          data: (_) => Column(children: [
            for (final account in accounts.requireValue)
              ListTile(
                title: Text(account.displayName),
                subtitle: Text(account.kind == 'gdrive'
                    ? account.identity
                    : account.config['baseUrl'] as String? ?? account.kind),
                trailing: Wrap(children: [
                  if (Platform.isWindows && account.kind == 'gdrive')
                    IconButton(
                        tooltip: '重新授权 Google Drive',
                        onPressed: _googleBusy || _scanning != null
                            ? null
                            : () => _connectGoogle(account),
                        icon: const Icon(Icons.login)),
                  IconButton(
                      tooltip: '添加远程文件夹',
                      onPressed:
                          _scanning == null ? () => _addFolder(account) : null,
                      icon: const Icon(Icons.create_new_folder_outlined)),
                  IconButton(
                      tooltip: '移除账号',
                      onPressed:
                          _scanning == null ? () => _remove(account) : null,
                      icon: const Icon(Icons.link_off)),
                ]),
              ),
          ]),
        ),
        const Divider(),
        if (_scanMessage case final message?)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SelectableText(message),
          ),
        AsyncSectionView(
          async: roots,
          onRetry: () => ref.invalidate(libraryRootsProvider),
          data: (_) => Column(children: [
            for (final root
                in roots.requireValue.where((root) => root.isRemote))
              ListTile(
                title: Text(root.displayName ?? root.path),
                subtitle: Text(root.state == 'needs_auth'
                    ? '待授权 · ${root.trackCount} 首'
                    : '${root.trackCount} 首'),
                trailing: _scanning == root.id
                    ? IconButton(
                        tooltip: '取消扫描',
                        icon: const Icon(Icons.stop_circle_outlined),
                        onPressed: () =>
                            ref.read(libraryRepositoryProvider).cancelScan())
                    : IconButton(
                        tooltip: '重新扫描',
                        icon: const Icon(Icons.refresh),
                        onPressed: _scanning == null && root.state == 'ready'
                            ? () => _scan(root)
                            : null),
              ),
          ]),
        ),
      ]),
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
